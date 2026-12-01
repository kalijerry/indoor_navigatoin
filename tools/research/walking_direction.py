"""Aggregate-only IMU walking-course replay against an external ARKit survey.

Run with Python + NumPy. ARKit is used for a single shared frame alignment and
scoring only; neither IMU pipeline gets pose, pose velocity, nor compass updates.
"""

import argparse
import csv
import json
import math
from collections import Counter, deque
from pathlib import Path

import numpy as np


G = 9.80665
PI = math.pi


def wrap(x):
    return (x + PI) % (2 * PI) - PI


def unit(v):
    return v / np.linalg.norm(v)


def read(path, columns):
    with path.open(encoding="utf-8-sig", newline="") as f:
        return np.array([[float(r[c]) for c in columns] for r in csv.DictReader(f)])


class Attitude:
    def __init__(self):
        self.axis = np.array([0, 1, 0])
        self.bias = np.zeros(3)
        self.theta = 0
        self.still = 0
        self.up = None

    def update(self, a, gyro, grav, dt):
        an = np.linalg.norm(a)
        stationary = abs(an - G) < .35 and np.linalg.norm(gyro) < .08
        self.still = self.still + 1 if stationary else 0
        if self.still >= 25:
            self.bias += .02 * (gyro - self.bias)
        w = gyro - self.bias
        if self.up is None:
            self.up = unit(a) if an > 1 else np.array([0., 0., 1.])
        if 5 < np.linalg.norm(grav) < 15:
            self.up = unit(grav)
        else:
            self.up = unit(self.up - np.cross(w, self.up) * dt)
            if abs(an - G) / G < .25:
                self.up = unit((1-dt)*self.up + dt*unit(a))
        u = self.up
        axis = np.array([0, 1, 0]) if abs(u[1]) < .866 else np.array([0, 0, -1])
        if np.any(axis != self.axis):
            old, new = (v - (v @ u)*u for v in (self.axis, axis))
            if min(np.linalg.norm(old), np.linalg.norm(new)) > .2:
                self.theta += math.atan2(np.cross(old, new) @ u, old @ new)
            self.axis = axis
        rate = w @ u
        self.theta = wrap(self.theta + rate*dt)
        return u, axis, w, rate


class StepDetector:
    """Port of the adaptive/default step detector and its smoothed step length."""

    def __init__(self):
        self.fast = self.slow = None
        self.window = deque(maxlen=150)
        self.last = self.period = None
        self.recent = self.hi = self.lo = 0.
        self.peak = self.armed = False
        self.length = .65
        self.motion = deque(maxlen=50)

    def update(self, t, a, dt, adaptive=True):
        n = np.linalg.norm(a)
        if self.fast is None:
            self.fast = self.slow = n
        dt = max(dt, .001)
        self.fast += (n - self.fast)*dt/(.04 + dt)
        self.slow += (self.fast - self.slow)*dt/(1 + dt)
        d = self.fast - self.slow
        self.window.append(d)
        self.motion.append(d)
        since = (t - self.last)/1000 if self.last is not None else math.inf
        if since > 2:
            self.recent, self.period = 0., None
        high = min(2.5, max(.7, .5*np.std(self.window), .35*self.recent)) if adaptive else 1.
        self.lo = min(self.lo, d)
        self.armed |= d <= -.6*high
        if not self.peak:
            if d > high:
                self.peak, self.hi = True, d
            return False
        self.hi = max(self.hi, d)
        if d >= .6*high:
            return False
        locked = adaptive and self.period is not None and since < min(.6*self.period, .45)
        event = self.armed and since >= .25 and not locked
        if event:
            if adaptive and .35 <= since <= 1.5:
                self.period = since if self.period is None else .7*self.period + .3*since
            span = self.hi - self.lo
            raw = min(1., max(.30, .45*span**.25 if span > .5 else self.length))
            self.length = raw if self.last is None else self.length + .4*(raw-self.length)
            self.recent = .7*self.recent + .3*span if self.recent > 0 else span
            self.last = t
        self.peak = self.armed = False
        self.hi = self.lo = d
        return event


class Carry:
    """Port of v4-gravity classifier with no proximity sensor (survey replay)."""

    def __init__(self):
        self.rows, self.hist = deque(), deque()
        self.active = self.current = self.candidate = "unknown"
        self.tick = self.since = self.freq = 0
        self.handled = self.clear = self.fast = -math.inf
        self.handling = False

    def update(self, t, a, grav, up, w):
        lin = a - (grav if np.linalg.norm(grav) > 1 else G*up)
        wn = np.linalg.norm(w)
        self.rows.append((t, math.degrees(math.acos(up[2])), math.degrees(math.acos(up[1])),
                          *w, w @ up, np.linalg.norm(lin), lin @ up))
        self.hist.append((t, *up, wn))
        for buf, horizon in ((self.rows, 2000), (self.hist, 5000)):
            while t - buf[0][0] > horizon:
                buf.popleft()
        stride = int(1000*max(.9, min(1.5, 2/self.freq))) if self.freq else 1000
        start = t - 2*stride - 1000
        if t-self.handled >= 1500 and start >= self.clear and self.hist[0][0] <= start+40:
            hist = np.array(self.hist)
            ht = hist[:, 0]
            pre = hist[(ht >= start) & (ht < t-stride-1000)]
            move = hist[(ht >= t-stride-1000) & (ht < t-stride)]
            post = hist[ht >= t-stride]
            if len(pre) >= 5 and len(post) >= 5 and len(move):
                peak = move[np.argmax(move[:, 4])]
                if peak[4] >= max(2.5, 1.5*np.sqrt(np.mean(pre[:, 4]**2))):
                    if unit(pre[:, 1:4].sum(axis=0)) @ unit(post[:, 1:4].sum(axis=0)) <= math.cos(math.radians(40)):
                        self.handled, self.handling = t, True
                        self.clear = max(t, peak[0]+1200)
                        self.fast = self.clear+4000
        if self.handling and t >= self.clear:
            while self.rows and self.rows[0][0] < self.clear:
                self.rows.popleft()
            self.handling, self.candidate, self.since = False, "unknown", t
        self.tick += 1
        if self.tick >= 5 or len(self.rows) < 5:
            self.tick = 0
            if len(self.rows) < 2:
                self.freq = 0
                return self.active
            rows = np.array(self.rows)
            elapsed = (t - rows[0, 0])/1000
            tz, ty = rows[:, 1:3].mean(axis=0)
            power = (rows[:, 3:6]**2).sum(axis=0)
            gyro = math.sqrt(power.sum()/len(rows))
            acc = rows[:, 7].std()
            vertical = rows[:, 8]
            f = sum((vertical[:-1] < 0) & (vertical[1:] >= 0))/elapsed if elapsed > .5 and vertical.std() > .5 else 0
            self.freq = f if 1 <= f <= 3.5 else 0
            is_vertical = 65 <= tz <= 120
            if self.handling:
                return self.active
            if elapsed < (1 if t < self.fast else 1.8):
                now = "unknown"
            elif acc < .25 and gyro < .15:
                now = "still"
            elif gyro >= .9:
                ratio = 0
                if self.freq and ty >= 110:
                    phase = PI*self.freq*(rows[:, 0]-rows[0, 0])/1000
                    yaw = rows[:, 6]
                    ratio = abs(yaw @ np.exp(1j*phase))**2 / max(1e-9, abs(yaw @ np.exp(2j*phase))**2)
                if gyro >= 1.3 and max(power)/power.sum() >= .8 and (is_vertical or ty >= 110):
                    now = "pocket"
                else:
                    now = "swinging" if gyro >= 1.6 or ratio >= 3 else "bag"
            elif acc >= 3:
                now = "bag"
            elif tz < 65:
                now = "texting"
            elif is_vertical and ty <= 30 and self.active in ("texting", "upright", "calling"):
                now = "upright"
            else:
                now = "calling" if is_vertical and 30 < ty <= 75 else "bag"
            if now != self.candidate:
                self.candidate, self.since = now, t
            if now != "unknown" and (self.current == "unknown" or t-self.since >= (500 if t < self.fast else 1500)):
                self.current = now
                if now != "still":
                    self.active = now
        return self.active


class LegacyCourse:
    def __init__(self, theta):
        self.theta, self.signed, self.absolute = theta, 0., 0.

    def update(self, theta, rate, dt, stride):
        alpha = dt / (.12 + dt)
        self.signed += alpha * (rate - self.signed)
        self.absolute += alpha * (abs(rate) - self.absolute)
        turning = abs(self.signed) >= PI/4 and abs(self.signed) >= .8*self.absolute
        tau = .06 if turning else (stride or .06)
        limit = (abs(rate) + PI/2)*dt
        self.theta = wrap(self.theta + np.clip(wrap(theta - self.theta)*dt/(tau+dt), -limit, limit))
        return self.theta


class PureGaitCourse:
    """Frozen WIP estimator, kept as the offline regression comparator."""

    def __init__(self):
        self.north = self.yaw = self.offset = self.course = self.seed = None
        self.sigma = math.radians(100)
        self.last_step = self.last_good = self.pending = None
        self.samples = deque()
        self.gyro = self.abs_gyro = 0.
        self.previous = None

    def update(self, t, dt, a, up, w, forward, theta, step):
        f = unit(forward - (forward @ up)*up)
        if self.north is None:
            self.north = f*math.cos(theta) - np.cross(up, f)*math.sin(theta)
            self.seed = theta
        else:
            length = np.linalg.norm(w)
            if length > 1e-8:
                axis, rot = w/length, -length*dt
                n = self.north
                self.north = n*math.cos(rot) + np.cross(axis, n)*math.sin(rot) + axis*(axis @ n)*(1-math.cos(rot))
            self.north = unit(self.north - (self.north @ up)*up)
        east = np.cross(up, self.north)
        yaw = math.atan2(f @ east, f @ self.north)
        if self.yaw is not None and self.course is not None:
            self.offset = wrap(self.offset - wrap(yaw-self.yaw))
        self.yaw = yaw
        rotation = (w @ up)*dt
        self.gyro += rotation
        self.abs_gyro += abs(rotation)
        self.samples.append((t, a @ east, a @ self.north, a @ up))
        while t-self.samples[0][0] > 1300:
            self.samples.popleft()
        if step:
            observed, mean, span = self.observe(t)
            self.last_step = t
            if self.course is None:
                if observed is not None:
                    obs, quality = observed
                    repeated = self.pending is not None and abs(wrap(obs-self.pending)) < math.radians(40)
                    if repeated:
                        self.accept(t, self.pending + .5*wrap(obs-self.pending), quality)
                    else:
                        self.pending = obs
                else:
                    self.pending = None
            else:
                self.track(t, observed, mean, span)
            self.gyro = self.abs_gyro = 0.
        stale = (t-self.last_good)/1000 if self.last_good is not None else math.inf
        self.uncertainty = min(math.radians(100), self.sigma + math.radians(30)*max(0, stale-.6))
        if self.pending is not None:
            self.uncertainty = max(self.uncertainty, math.radians(55))
        if abs(self.gyro) >= math.radians(20) and abs(self.gyro) >= .7*self.abs_gyro:
            self.uncertainty = max(self.uncertainty, math.radians(40))
        return wrap(yaw+self.offset) if self.offset is not None else self.seed

    def accept(self, t, obs, quality):
        self.course, self.last_good, self.pending = wrap(obs), t, None
        self.offset = wrap(self.course-self.yaw)
        self.sigma = math.radians(8 + 25*(1-quality))

    def track(self, t, observed, mean, span):
        rotation = self.gyro
        delta = wrap(observed[0]-self.course) if observed is not None else 0
        mid = self.course + .5*rotation
        midpoint_error = wrap(delta-.5*rotation)
        gait_turn = (observed is not None and abs(delta) >= math.radians(10)
                     and delta*rotation > 0 and abs(midpoint_error) < min(.75*abs(delta), math.radians(35)))
        straight_gait = observed is not None and observed[1] >= .55 and abs(delta) <= math.radians(15)
        # A real curved path also accelerates inward; yaw-only handling typically
        # has no sustained inward acceleration in the transported frame.
        inward = (mean[0]*math.cos(mid)-mean[1]*math.sin(mid))*math.copysign(1, rotation)
        turning = (span > 0 and math.radians(12) <= abs(rotation) <= math.radians(135)
                   and abs(rotation) >= .70*self.abs_gyro
                   and (gait_turn or (not straight_gait and inward >= max(.30, .30*abs(rotation)/span))))
        if turning:
            self.accept(t, self.course + rotation + (.15*midpoint_error if gait_turn else 0),
                        observed[1] if gait_turn else .20)
        elif observed is None:
            self.pending = None
        elif abs(delta) <= math.radians(45):
            self.accept(t, self.course+.22*delta, observed[1])
        elif self.pending is not None and abs(wrap(observed[0]-self.pending)) < math.radians(40):
            self.accept(t, self.course+.75*delta, observed[1])
        else:
            self.pending = observed[0]

    def observe(self, t):
        prev = self.last_step
        current = None
        mean = np.zeros(2)
        if prev is not None and 280 <= t-prev <= 1200:
            a = np.array([r for r in self.samples if prev < r[0] <= t])
            if len(a) >= 9 and a[0, 0]-prev <= 100 and max(np.diff(a[:, 0])) <= 100:
                p = 2*PI*(a[:, 0]-prev)/(t-prev)
                average = a[:, 1:].mean(axis=0)
                mean = average[:2]
                centered = a[:, 1:] - average
                current = np.array([np.cos(p) @ centered, np.sin(p) @ centered])*2/len(a)
        previous, self.previous = self.previous, current
        if current is None:
            return None, mean, 0

        def directed(m):
            c, s = m
            xx, yy, xy = c[0]**2+s[0]**2, c[1]**2+s[1]**2, c[0]*c[1]+s[0]*s[1]
            theta = .5*math.atan2(2*xy, yy-xx)
            axis = np.array([math.sin(theta), math.cos(theta)])
            ratio = math.hypot(yy-xx, 2*xy) / max(1e-9, xx+yy)
            phase = (s[2]*c[:2]-c[2]*s[:2]) / max(1e-9, math.hypot(c[2], s[2])*np.linalg.norm(m[:, :2]))
            signed = phase @ axis
            if xx+yy < .16 or ratio < .35 or abs(signed) < .16:
                return None
            # The quadrature vector suppresses components in phase with the vertical
            # motion (including gravity leakage); PCA still checks its agreement.
            axial = wrap(theta + (PI if signed < 0 else 0))
            phase_angle = math.atan2(phase[0], phase[1])
            error = wrap(phase_angle-axial)
            if abs(error) > math.radians(50):
                return None
            return (wrap(axial + .8*error),
                    min(1, ratio*abs(signed)))
        now, old = directed(current), directed(previous) if previous is not None else None
        if now is not None and old is not None:
            diff = wrap(now[0]-old[0])
            if abs(diff) <= math.radians(35):
                now = (wrap(now[0]-.35*diff), (now[1]+old[1])/2)
        return now, mean, (t-prev)/1000


class LegacyHybridCourse:
    """Port of PR #110's original detector, without particle carry priors."""

    def __init__(self):
        self.north = self.last_step = self.before = self.rotation = self.heading = self.last_yaw = None
        self.samples = deque(maxlen=256)
        self.anchor = self.trim = self.offset = self.uncertainty = 0.
        self.confirmed = 0
        self.detections = 0
        self.widenings = self.widenings_without_pre = 0
        self.widened_angles, self.detected_angles, self.applied_offsets, self.nudges = [], [], [], []

    @staticmethod
    def axis_delta(angle, ref):
        return .5 * wrap(2 * (angle-ref))

    def observe(self, t):
        start = self.last_step
        if start is None or not 280 <= t-start <= 1200:
            return None
        rows = np.array([r for r in self.samples if start < r[0] <= t])
        if len(rows) < 9 or max(np.diff(rows[:, 0], prepend=start)) > 100:
            return None
        phase = 2*PI*(rows[:, 0]-start)/(t-start)
        a = rows[:, 1:]
        mean = a.mean(axis=0)
        c, s = (np.cos(phase) @ (a-mean))*2/len(a), (np.sin(phase) @ (a-mean))*2/len(a)
        xx, yy, xy = c[0]**2+s[0]**2, c[1]**2+s[1]**2, c[0]*c[1]+s[0]*s[1]
        power = xx+yy
        quality = math.hypot(yy-xx, 2*xy)/power if power >= .16 else 0
        axis = .5*math.atan2(2*xy, yy-xx) if quality >= .35 else None
        return (t, t-start, axis, quality, mean)

    def record(self, t, dt, a, up, w, forward, raw_yaw):
        if self.north is None:
            f = unit(forward - (forward @ up)*up)
            self.north = f*math.cos(raw_yaw) - np.cross(up, f)*math.sin(raw_yaw)
        else:
            speed = np.linalg.norm(w)
            if speed > 1e-8:
                axis, turn = w/speed, -speed*dt
                n = self.north
                self.north = n*math.cos(turn) + np.cross(axis, n)*math.sin(turn) + axis*(axis @ n)*(1-math.cos(turn))
            self.north = unit(self.north - (self.north @ up)*up)
        self.samples.append((t, a @ np.cross(up, self.north), a @ self.north))
        while t-self.samples[0][0] > 1300:
            self.samples.popleft()

    def update(self, t, dt, a, up, w, forward, raw_yaw, yaw, mode, step):
        rad = math.radians
        previous_yaw = yaw if self.last_yaw is None else self.last_yaw
        self.last_yaw = yaw
        if self.samples and t-self.samples[-1][0] > 100:
            self.rotation = self.before = self.last_step = self.north = None
            self.samples.clear()
        rate = w @ up
        can_observe = self.last_step is not None and t-self.last_step <= 1200
        if not can_observe:
            self.rotation = None
        if self.rotation is None and can_observe and abs(rate) >= 1.30:
            pre = self.before
            if (pre is None or t-pre[0] > 750 or pre[3] < .70
                    or abs(self.axis_delta(pre[2], previous_yaw+self.anchor+self.trim)) > rad(15)):
                pre = None
            self.rotation = dict(start=t, yaw=previous_yaw,
                                 pre=pre, sign=math.copysign(1, rate), last=t,
                                 angle=0., confirmed=False, body=False, widened=False)
        r = self.rotation
        if r is not None:
            if r["sign"]*rate >= .35:
                r["angle"] += rate*dt
                r["last"] = t
            elif r["sign"]*rate <= -.35:
                self.rotation = r = None

        self.record(t, dt, a, up, w, forward, raw_yaw)

        if step:
            now = self.observe(t)
            self.last_step = t
            if now is not None and self.before is not None and min(now[3], self.before[3]) >= .55:
                _, duration, axis, quality, mean = now
                consistency = max(0., 1-abs(self.axis_delta(axis, self.before[2]))/rad(15))
                innovation = self.axis_delta(axis, yaw+self.anchor+self.trim)
                if r is None and abs(innovation) <= rad(25):
                    correction = min(rad(.25), .015*consistency*min(quality, self.before[3])
                                     * max(0., abs(innovation)-rad(3)))
                    limit = rad(1 if mode in ("texting", "upright", "unknown") else 5)
                    old_trim = self.trim
                    self.trim = float(np.clip(self.trim+math.copysign(correction, innovation), -limit, limit))
                    if self.trim != old_trim:
                        self.nudges.append(abs(self.trim-old_trim))
                if r is not None and r["pre"] is not None and t-r["start"] >= 180:
                    pre = r["pre"]
                    change = abs(self.axis_delta(axis, pre[2]))
                    midpoint = r["yaw"] + self.anchor + self.trim + .5*wrap(yaw-r["yaw"])
                    inward = r["sign"] * (mean[0]*math.cos(midpoint) - mean[1]*math.sin(midpoint))
                    timing = abs(duration-pre[1])/pre[1]
                    if change >= rad(18) or inward >= .30 or timing >= .25:
                        r["body"] = True
                    if (not r["body"] and abs(r["angle"]) >= rad(22) and quality >= .70
                            and change <= rad(9) and inward < .18 and timing <= .15):
                        if not r["confirmed"]:
                            self.detections += 1
                            self.detected_angles.append(abs(r["angle"]))
                        r["confirmed"] = True
            self.before = now

        self.offset = self.anchor + self.trim
        self.uncertainty = 0.
        if r is not None:
            change = wrap(yaw-r["yaw"])
            finished = t-r["last"] >= 320 or t-r["start"] >= 1400
            if r["confirmed"] and not r["body"]:
                self.offset -= change
                if finished:
                    self.anchor = wrap(self.anchor-change)
                    self.confirmed += 1
                    self.applied_offsets.append(abs(change))
            elif not r["body"] and not finished and abs(r["angle"]) >= rad(12):
                if not r["widened"]:
                    self.widenings += 1
                    self.widenings_without_pre += r["pre"] is None
                    self.widened_angles.append(abs(r["angle"]))
                    r["widened"] = True
                half = 0 if r["pre"] is None else .5*change
                self.uncertainty = min(rad(100), max(rad(40), abs(change-half)))
                self.heading = wrap(yaw+self.offset-half)
                return self.heading
            if finished:
                self.rotation = None
        self.heading = wrap(yaw+self.offset)
        return self.heading


class HybridCourse(LegacyHybridCourse):
    """Conservative Swift detector port; no carry offsets or particle scoring."""

    def __init__(self):
        super().__init__()
        self.recent = deque(maxlen=4)
        self.last_fast = None
        self.fast_starts = self.candidates = 0
        self.vetoes = Counter()

    def stable(self, rows, ref):
        return len(rows) == 4 and all(
            q >= .70 and axis is not None and abs(self.axis_delta(axis, ref)) <= math.radians(9)
            and abs(self.axis_delta(axis, rows[0][2])) <= math.radians(9) for _, _, axis, q, _ in rows)

    def update(self, t, dt, a, up, w, forward, raw_yaw, yaw, mode, step):
        rad = math.radians
        py = yaw if self.last_yaw is None else self.last_yaw
        self.last_yaw = yaw
        if self.samples and t-self.samples[-1][0] > 100:
            self.rotation = self.last_step = self.north = None
            self.samples.clear()
            self.recent.clear()
        rate = w @ up
        can_observe = self.last_step is not None and t-self.last_step <= 1200
        if not can_observe:
            self.rotation = None
        course = py+self.anchor+self.trim
        if self.rotation is None and can_observe and abs(rate) >= 1.30:
            # Count rising edges rather than every above-threshold sample.
            if self.last_fast is None or t-self.last_fast > 100:
                self.fast_starts += 1
            if self.recent:
                end, _, axis, _, _ = self.recent[-1]
                start = self.recent[0][0]-self.recent[0][1]
                if ((self.last_fast is None or self.last_fast <= start) and t-end <= 750
                        and axis is not None and abs(self.axis_delta(axis, course)) <= rad(15)
                        and self.stable(self.recent, axis)):
                    duration = sum(row[1] for row in self.recent)/len(self.recent)
                    self.rotation = dict(start=t, last=t, yaw=py, course=course, axis=axis,
                                         duration=duration, sign=math.copysign(1, rate), angle=0., post=[], settled=False)
                    self.candidates += 1
        if abs(rate) >= 1.30:
            self.last_fast = t
        r = self.rotation
        veto = None
        if r is not None:
            if r["settled"]:
                if abs(rate) >= 1.30 or t-r["last"] > 4800:
                    veto = "second turn or timeout"
            elif r["sign"]*rate >= .35 and t-r["start"] <= 1000:
                r["angle"] += rate*dt
                r["last"] = t
                if abs(r["angle"]) > rad(135):
                    veto = "over 135 deg"
            elif abs(rate) >= .35:
                veto = "reversal or too slow"
            elif t-r["last"] >= 160:
                if abs(r["angle"]) >= rad(45):
                    r["settled"] = True
                else:
                    veto = "under 45 deg"
        if veto is not None:
            self.vetoes[veto] += 1
            self.rotation = r = None

        self.record(t, dt, a, up, w, forward, raw_yaw)
        if step:
            now = self.observe(t)
            self.last_step = t
            if r is None and mode == "pocket" and now and self.recent:
                prev = self.recent[-1]
                if min(now[3], prev[3]) >= .55:
                    consistency = max(0., 1-abs(self.axis_delta(now[2], prev[2]))/rad(15))
                    innovation = self.axis_delta(now[2], yaw+self.anchor+self.trim)
                    if abs(innovation) <= rad(25):
                        correction = min(rad(.25), .015*consistency*min(now[3], prev[3])
                                         * max(0., abs(innovation)-rad(3)))
                        old_trim = self.trim
                        self.trim = float(np.clip(self.trim+math.copysign(correction, innovation), -rad(5), rad(5)))
                        if self.trim != old_trim:
                            self.nudges.append(abs(self.trim-old_trim))
            if r is not None and t > r["start"]:
                if now is None:
                    veto = "invalid interval"
                else:
                    _, duration, axis, q, (mx, my) = now
                    if abs(mx*math.cos(r["course"])-my*math.sin(r["course"])) >= .18:
                        veto = "lateral acceleration"
                    elif r["settled"] and t-duration >= r["last"]:
                        timing = abs(duration-r["duration"])/r["duration"]
                        if axis is None or q < .70 or timing > .15 or abs(self.axis_delta(axis, r["axis"])) > rad(9):
                            veto = "unstable post-gait"
                        else:
                            r["post"].append(now)
                            if len(r["post"]) == 4:
                                change = wrap(yaw-r["yaw"])
                                if (self.stable(r["post"], r["axis"]) and r["sign"]*change >= rad(45)
                                        and abs(change-r["angle"]) <= rad(15)):
                                    self.anchor = wrap(self.anchor-change)
                                    self.detections += 1
                                    self.detected_angles.append(abs(r["angle"]))
                                    self.confirmed += 1
                                    self.applied_offsets.append(abs(change))
                                    self.rotation = None
                                else:
                                    veto = "post-gait or yaw mismatch"
                if veto is not None:
                    self.vetoes[veto] += 1
                    self.rotation = None
            if now is None:
                self.recent.clear()
            else:
                self.recent.append(now)
        self.offset = self.anchor+self.trim
        self.heading = yaw if self.offset == 0 else wrap(yaw+self.offset)
        return self.heading


def camera_axis(q, axis):
    # Quaternion is ARKit camera -> world (x, y, z, w), not the IMU quaternion.
    v = q[:3]
    return axis + 2*np.cross(v, np.cross(v, axis) + q[3]*axis)


def course(v):
    return math.atan2(-v[0], -v[2])


def score(survey):
    imu = read(survey/"imu.csv", "t_ms ax ay az gx gy gz gvx gvy gvz".split())
    pose = read(survey/"arkit_pose.csv", "t_ms x_m y_m z_m qx qy qz qw tracking".split())
    pt, it = pose[:, 0], imu[:, 0]
    print("IMU rows:", len(imu), "pose rows:", len(pose), "tracking:", dict(sorted(Counter(map(int, pose[:, -1])).items())))
    normal = pose[:, -1] == 2
    if not np.any(normal):
        raise ValueError("No normal ARKit tracking poses")
    # Select the recording's camera-to-device in-plane orientation from up vectors
    # only (no trajectory or yaw). The screen normal is the shared +z.
    valid = np.where(normal & (pt >= it[0]) & (pt <= it[-1]))[0][::10]
    idx = np.minimum(np.searchsorted(it, pt[valid]), len(it)-1)
    basis = np.array([[0, 1, 0], [1, 0, 0], [0, -1, 0], [-1, 0, 0]])
    up_dev = np.array([unit(g) for g in imu[idx, 7:10]])
    def gravity_mismatch(top):
        rot = np.array([np.cross(top, [0, 0, 1]), top, [0, 0, 1]]).T
        return np.median([np.linalg.norm(camera_axis(unit(pose[j, 4:8]), rot @ u)-[0, 1, 0])
                          for j, u in zip(valid, up_dev)])
    top = min(basis, key=gravity_mismatch)
    print("Camera device +y:", top.tolist(), "gravity mismatch:", f"{gravity_mismatch(top):.3f}")
    seed = int(valid[0])
    seed_t = pt[seed]
    det, att, carry_state, pure, hybrid = StepDetector(), Attitude(), Carry(), PureGaitCourse(), HybridCourse()
    last = None
    old = None
    last_step = None
    step_period = .6
    first_t = None
    results = []
    labels = Counter()
    for t, *xyz in imu:
        a, g, gr = np.array(xyz).reshape(3, 3)
        dt = .02 if last is None else min(.2, max(0, (t-last)/1000))
        last = t
        if dt <= 0:
            continue
        u, axis, w, rate = att.update(a, g, gr, dt)
        mode = carry_state.update(t, a, gr, u, g)
        step = det.update(t, a, dt)
        if t < seed_t:
            continue
        if old is None:
            seed_axis = top if axis[1] else np.array([0, 0, -1])
            att.theta = course(camera_axis(unit(pose[seed, 4:8]), seed_axis))
            old = LegacyCourse(att.theta)
            first_t = t
        old_h = old.update(att.theta, rate, dt, step_period if mode in ("pocket", "swinging") else None)
        pure_h = pure.update(t, dt, a, u, w, axis, att.theta, step)
        hybrid_h = hybrid.update(t, dt, a, u, w, axis, att.theta, old_h, mode, step)
        if not step:
            continue
        if last_step is not None:
            step_period = float(np.clip((t-last_step)/1000, .3, 1.2))
        last_step = t
        # Centred 1 s ARKit velocity centred on the step detector's event timestamp.
        lo, mid, hi = np.searchsorted(pt, [t-500, t, t+500])
        if lo == 0 or hi >= len(pose) or not np.all(normal[lo-1:hi+1]) or max(np.diff(pt[lo-1:hi+1])) > 150:
            continue
        if t-first_t < 2000:
            continue
        dx, dz = [np.interp(t+500, pt[lo-1:hi+1], p[lo-1:hi+1])
                  - np.interp(t-500, pt[lo-1:hi+1], p[lo-1:hi+1])
                  for p in (pose[:, 1], pose[:, 3])]
        if math.hypot(dx, dz) < .35:
            continue
        truth = course((dx, 0, dz))
        if pt[mid]-t > t-pt[mid-1]:
            mid -= 1
        current_axis = top if axis[1] else np.array([0, 0, -1])
        phone = course(camera_axis(unit(pose[mid, 4:8]), current_axis))
        labels[mode] += 1
        results.append(np.degrees(np.abs([wrap(h-truth) for h in (phone, old_h, pure_h, hybrid_h)])))
    print("Legacy carry labels:", dict(sorted(labels.items())))
    if not results:
        raise ValueError("No comparable moving steps")
    r = np.array(results)
    normal_walk = r[r[:, 0] < 20]
    for label, pts in (("all", r), ("normal (<20 deg)", normal_walk), ("phone offset >=20 deg", r[r[:, 0] >= 20]),
                       ("phone offset >=30 deg", r[r[:, 0] >= 30]),
                       ("phone offset >=60 deg", r[r[:, 0] >= 60])):
        print(f"{label}: n={len(pts)}", end="")
        if len(pts):
            qp = np.percentile(pts, [50, 90], axis=0)
            for name, (p50, p90) in zip(("phone", "legacy", "pure-gait", "hybrid"), qp.T):
                print(f"; {name}={p50:.1f}/{p90:.1f} deg", end="")
        print()
    print(f"Confirmed phone-only rotations: {hybrid.confirmed}")
    gate = all(len(rows) > 0 and np.all(np.percentile(rows[:, 3], [50, 90])
                                       <= np.percentile(rows[:, 1], [50, 90]) + 1)
               for rows in (normal_walk, r))
    print("Normal-walking gate (both median/P90, +1 deg max):", "PASS" if gate else "FAIL")
    return gate


def session_totals(detector):
    return dict(
        phone_only_rotations=detector.detections,
        committed_rotations=detector.confirmed,
        total_offset_change_deg=round(math.degrees(sum(detector.applied_offsets)+sum(detector.nudges)), 3),
        ambiguity_widenings=detector.widenings,
        widenings_without_pre_axis=detector.widenings_without_pre,
        widenings_started_below_45_deg=sum(bool(a < math.radians(45)) for a in detector.widened_angles),
        detection_angles_deg=[round(math.degrees(a), 1) for a in detector.detected_angles],
        pca_nudges=len(detector.nudges),
        mean_pca_nudge_deg=round(math.degrees(sum(detector.nudges)/len(detector.nudges)), 3) if detector.nudges else 0,
    )


def replay_sessions(roots):
    """IMU-only comparisons on exported navigation sessions; never use the map or UI tracks."""
    for root in roots:
        paths = sorted(root.glob("mag*_files/**/imu.csv"))
        if not paths:
            raise ValueError(f"No extracted navigation IMU files under {root}")
        for ordinal, path in enumerate(paths, 1):
            meta = json.loads(path.with_name("meta.json").read_text(encoding="utf-8-sig"))
            carry_enabled = meta.get("carry_motion", True)
            imu = read(path, "t_ms ax ay az gx gy gz gvx gvy gvz".split())
            att, det, carry = Attitude(), StepDetector(), Carry()
            legacy, before, after = LegacyCourse(0), LegacyHybridCourse(), HybridCourse()
            last = last_step = None
            period, max_error = .6, 0.
            steps = Counter()
            for t, *xyz in imu:
                a, g, gr = np.array(xyz).reshape(3, 3)
                dt = .02 if last is None else min(.2, max(0, (t-last)/1000))
                last = t
                if dt <= 0:
                    continue
                u, f, w, rate = att.update(a, g, gr if carry_enabled else np.zeros(3), dt)
                mode = carry.update(t, a, gr, u, g) if carry_enabled else "unknown"
                step = det.update(t, a, dt, adaptive=carry_enabled)
                h = legacy.update(att.theta, rate, dt, period if mode in ("pocket", "swinging") else None)
                detector_up = unit(gr) if 5 < np.linalg.norm(gr) < 15 else u
                before.update(t, dt, a, detector_up, w, f, att.theta, h, mode, step)
                new = after.update(t, dt, a, detector_up, w, f, att.theta, h, mode, step)
                max_error = max(max_error, abs(wrap(new-h)))
                if step:
                    steps[mode] += 1
                    if last_step is not None:
                        period = min(1.2, max(.3, (t-last_step)/1000))
                    last_step = t
            print(json.dumps(dict(
                cohort=root.name, session=ordinal, duration_s=round((imu[-1, 0]-imu[0, 0])/1000, 1),
                step_modes=dict(steps), original=session_totals(before), revised=session_totals(after),
                fast_starts=after.fast_starts, candidates=after.candidates, vetoes=dict(after.vetoes),
                revised_max_delta_from_109_deg=round(math.degrees(max_error), 3),
            ), sort_keys=True))


def synthetic(scenario, model):
    """Same input as WalkingDirectionTests, with a port of step interpolation."""
    angle = PI/2 if scenario == "sideways" else 0
    att, legacy, pure, hybrid, det = Attitude(), LegacyCourse(angle), PureGaitCourse(), HybridCourse(), StepDetector()
    att.theta = angle
    pos = np.zeros(2)
    pos_at = {}
    previous_step = None
    carried, length, period = 0., 0., .6
    widened = False
    n = 0
    for i in range(651):
        t = i*.02
        turn_duration = .25 if scenario == "small-turn" else .8
        turn_angle = math.radians(30) if scenario == "small-turn" else PI/2
        turn = turn_angle * min(1, max(0, (t-5.2)/turn_duration))
        rate = turn_angle/turn_duration if 5.2 <= t <= 5.2+turn_duration else 0
        body = turn if scenario == "turn-body" else 0
        phone = PI/2 if scenario == "sideways" else turn
        if scenario == "sway":
            omega, amp = 2*PI/.9, math.radians(10)
            phone = amp*math.sin(omega*t)
            rate = (phone-amp*math.sin(omega*(t-.02)))/.02 if i else 0
        phase = 2*PI*t/.60
        forward = (-.03 if scenario == "ambiguous" else -1.6) * math.sin(phase)
        inward = 1.1*rate if scenario in ("turn-body", "lateral-turn") else 0
        wx = -math.sin(body)*forward-math.cos(body)*inward
        wy = math.cos(body)*forward-math.sin(body)*inward
        wz = G + 2.5*math.cos(phase)
        x = math.cos(phone)*wx + math.sin(phone)*wy
        y = -math.sin(phone)*wx + math.cos(phone)*wy
        p = PI/5 if scenario == "sideways" else 0
        sn, cs = math.sin(p), math.cos(p)
        a = np.array([x, cs*y+sn*wz, -sn*y+cs*wz])
        gyro = np.array([0, sn*rate, cs*rate]) if scenario != "sideways" else np.zeros(3)
        u, f, w, omega = att.update(a, gyro, np.array([0, sn*G, cs*G]), .02)
        event = det.update(i*20, a, .02, adaptive=False)
        h = legacy.update(att.theta, omega, .02, None)
        if model == "pure-gait":
            h = pure.update(i*20, .02, a, u, w, f, att.theta, event)
        elif model == "hybrid":
            h = hybrid.update(i*20, .02, a, u, w, f, att.theta, h, "unknown", event)
        direction = np.array([math.sin(h), math.cos(h)])
        walk = hybrid if model == "hybrid" else pure
        if model != "legacy" and 5.2 < t < 6.1 and walk.uncertainty >= math.radians(40):
            widened = True
        if previous_step is not None and t-previous_step <= 2 and np.var(det.motion) > .2:
            advance = max(0., min(length/period*.02, .95*length-carried))
            pos += 100*advance*direction
            carried += advance
        if event:
            n += 1
            length = det.length
            pos += 100*max(0, length-carried)*direction
            carried = 0.
            if previous_step is not None:
                period = min(1.2, max(.3, t-previous_step))
            previous_step = t
        if i in (150, 225, 375, 460):
            pos_at[i] = pos.copy()
    pivot = {"sideways": 150, "turn-body": 375, "sway": 150}.get(scenario, 225)
    x, y = pos - pos_at[pivot]
    late_x, late_y = pos-pos_at[460]
    return x, y, n, widened, hybrid.confirmed, hybrid.offset, late_x, late_y


def run_synthetic():
    ok = True
    for scenario in ("rotate-phone", "sideways", "turn-body", "sway", "small-turn", "ambiguous", "lateral-turn"):
        results = {}
        for model in ("legacy", "pure-gait", "hybrid"):
            x, y, n, widened, rotations, offset, late_x, late_y = synthetic(scenario, model)
            results[model] = x, y, n, widened, rotations, offset, late_x, late_y
            print(f"{scenario} ({model}): dx={x:.1f} cm; dy={y:.1f} cm; steps={n}; "
                  f"spread_widened={widened}"
                  + (f"; confirmed={rotations}; final_offset={math.degrees(offset):.1f} deg; "
                     f"after 9.2s dx={late_x:.1f} cm; dy={late_y:.1f} cm"
                     if model == "hybrid" else ""))
        old_x, old_y, *_ = results["legacy"]
        x, y, n, widened, rotations, offset, late_x, late_y = results["hybrid"]
        if scenario == "rotate-phone":
            # Do not guess while waiting for two complete post-gesture strides.
            passed = old_x > 750 and abs(x) < old_x / 2 and abs(late_x) < 25 and late_y > 350 and not widened and rotations == 1
        elif scenario == "sideways":
            # Kept unchanged for comparison; exactly ±90° is indistinguishable
            # without a carry/map prior. This is not a sideways accuracy pass.
            passed = abs(x - old_x) < 1 and abs(y - old_y) < 1 and rotations == 0
        elif scenario == "sway":
            passed = x == old_x and y == old_y and y > 900 and not widened and rotations == 0
        else:
            passed = x == old_x and y == old_y and not widened and rotations == 0
        passed = passed and n >= 12
        print(f"{scenario} check: {'PASS' if passed else 'FAIL'}"
              + (" (no arbitrary sign; sideways tracking not recovered)" if scenario == "sideways" else ""))
        ok &= passed
    return ok


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("survey", type=Path, nargs="?", help="External survey directory containing v4 IMU and ARKit CSVs")
    parser.add_argument("--synthetic", action="store_true", help="Run the synthetic IMU regression cases")
    parser.add_argument("--sessions", type=Path, nargs="+", default=[], help="Roots of extracted IMU navigation sessions (aggregate-only JSONL)")
    args = parser.parse_args()
    synthetic_ok = not args.synthetic or run_synthetic()
    survey_ok = args.survey is None or score(args.survey)
    replay_sessions(args.sessions)
    if not args.synthetic and args.survey is None and not args.sessions:
        parser.error("provide an external survey directory, --sessions, or --synthetic")
    raise SystemExit(0 if synthetic_ok and survey_ok else 1)
