"""Aggregate-only IMU walking-course replay against an external ARKit survey.

Run with Python + NumPy. ARKit is used for a single shared frame alignment and
scoring only; neither IMU pipeline gets pose, pose velocity, nor compass updates.
"""

import argparse
import csv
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
    """Event-only port of the adaptive/default carry path (no step length)."""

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


class WalkingCourse:
    """Python counterpart of WalkingDirectionEstimator (angles in radians)."""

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
    det, att, carry_state, new = StepDetector(), Attitude(), Carry(), WalkingCourse()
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
        new_h = new.update(t, dt, a, u, w, axis, att.theta, step)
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
        results.append(np.degrees(np.abs([wrap(phone-truth), wrap(old_h-truth), wrap(new_h-truth)]))
                       .tolist() + [math.degrees(new.uncertainty)])
    print("Legacy carry labels:", dict(sorted(labels.items())))
    if not results:
        raise ValueError("No comparable moving steps")
    r = np.array(results)
    for label, pts in (("all", r), ("phone offset >=20 deg", r[r[:, 0] >= 20]),
                       ("phone offset >=30 deg", r[r[:, 0] >= 30]),
                       ("phone offset >=60 deg", r[r[:, 0] >= 60]),
                       ("new uncertainty <=30 deg", r[r[:, 3] <= 30])):
        print(f"{label}: n={len(pts)}", end="")
        if len(pts):
            qp = np.percentile(pts[:, :3], [50, 90], axis=0)
            for name, (p50, p90) in zip(("phone", "legacy", "new"), qp.T):
                print(f"; {name}={p50:.1f}/{p90:.1f} deg", end="")
        print()


def synthetic(scenario, enabled):
    """Same input as WalkingDirectionTests, with a port of step interpolation."""
    angle = PI/2 if scenario == "sideways" else 0
    att, legacy, walk, det = Attitude(), LegacyCourse(angle), WalkingCourse(), StepDetector()
    att.theta = angle
    pos = np.zeros(2)
    pos_at = {}
    previous_step = None
    carried, length, period = 0., 0., .6
    widened = False
    n = 0
    for i in range(651):
        t = i*.02
        turn = PI/2 * min(1, max(0, (t-5.2)/.8))
        rate = PI/1.6 if 5.2 <= t <= 6.0 else 0
        body = turn if scenario == "turn-body" else 0
        phone = PI/2 if scenario == "sideways" else turn
        phase = 2*PI*t/.60
        forward = -1.6 * math.sin(phase)
        inward = 1.1*rate if scenario == "turn-body" else 0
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
        h = (walk.update(i*20, .02, a, u, w, f, att.theta, event) if enabled
             else legacy.update(att.theta, omega, .02, None))
        direction = np.array([math.sin(h), math.cos(h)])
        if 5.2 < t < 6.1 and enabled and walk.uncertainty >= math.radians(40):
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
        if i in (150, 225, 375):
            pos_at[i] = pos.copy()
    pivot = {"rotate-phone": 225, "sideways": 150, "turn-body": 375}[scenario]
    x, y = pos - pos_at[pivot]
    return x, y, n, widened


def run_synthetic():
    for scenario in ("rotate-phone", "sideways", "turn-body"):
        x, y, n, widened = synthetic(scenario, True)
        print(f"{scenario}: dx={x:.1f} cm; dy={y:.1f} cm; steps={n}; spread_widened={widened}")
        assert n >= 12
        if scenario == "rotate-phone":
            assert y > 450 and abs(x) < 30 and widened
        elif scenario == "sideways":
            assert y > 550 and abs(x) < 30
        else:
            assert x > 350 and abs(y) < 80
    x, y, n, _ = synthetic("rotate-phone", False)
    print(f"rotate-phone (legacy): dx={x:.1f} cm; dy={y:.1f} cm; steps={n}")
    assert x > 350


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("survey", type=Path, nargs="?", help="External survey directory containing v4 IMU and ARKit CSVs")
    parser.add_argument("--synthetic", action="store_true", help="Run the three synthetic IMU cases")
    args = parser.parse_args()
    if args.synthetic:
        run_synthetic()
    if args.survey:
        score(args.survey)
    if not args.synthetic and args.survey is None:
        parser.error("provide an external survey directory or --synthetic")
