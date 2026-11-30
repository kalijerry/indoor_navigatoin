"""Aggregate-only heading diagnostics for an external office capture bundle."""

import argparse
import bisect
import csv
import json
import math
import statistics as st
import struct
import zlib
from pathlib import Path


def read(path):
    with path.open(encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def values(row, *keys):
    return tuple(float(row[key]) for key in keys)


def wrap(deg):
    return (deg + 180) % 360 - 180


def heading(x, y):
    return math.degrees(math.atan2(x, y))


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def cross(a, b):
    x, y, z = a
    u, v, w = b
    return (y*w-z*v, z*u-x*w, x*v-y*u)


def quantile(xs, p):
    ys = sorted(xs)
    return ys[round((len(ys) - 1) * p)] if ys else math.nan


def fmt(xs):
    return "/".join(f"{x:.1f}" for x in xs)


def gyro(rows, declination=None):
    """FusionAttitude relative and optional compass branch with v4 gravity, no EKF."""
    time, angular, axial, stationary, axes = [], [], [], [], []
    bias = (0, 0, 0)
    previous_axis = (0, 1, 0)
    n = 0
    turn = 0
    pause = []
    theta = 0
    init = []
    ready = False
    magnetic = []
    for r in rows:
        t = int(r["t_ms"])
        dt = min(.2, max(0, (t-time[-1])/1000)) if time else .02
        g = values(r, "gx", "gy", "gz")
        a = values(r, "ax", "ay", "az")
        u = values(r, "gvx", "gvy", "gvz")
        u = tuple(x/math.hypot(*u) for x in u)
        if abs(math.hypot(*a)-9.80665) < .35 and math.hypot(*g) < .08:
            pause.append(dot(g, u))
            n += 1
        else:
            if len(pause) >= 50:
                stationary.append(math.degrees(st.mean(pause)))
            pause = []
            n = 0
        if n >= 25:
            bias = tuple(.98*b+.02*w for b, w in zip(bias, g))
        axis = (0, 1, 0) if abs(u[1]) < .866 else (0, 0, -1)
        shift = 0
        if axis != previous_axis:
            a2, b2 = [tuple(v-d*u0 for v, u0 in zip(k, u))
                      for k in (previous_axis, axis) for d in [dot(k, u)]]
            if min(math.hypot(*a2), math.hypot(*b2)) > .2:
                shift = math.degrees(math.atan2(dot(cross(a2, b2), u), dot(a2, b2)))
            previous_axis = axis
        rate = dot(tuple(w-b for w, b in zip(g, bias)), u)
        turn += math.degrees(rate*dt)
        time.append(t)
        axial.append(turn)
        angular.append((angular[-1] if angular else 0) + shift
                       + turn - (axial[-2] if len(axial) > 1 else 0))
        axes.append(axis)
        if declination is not None:
            theta += shift + math.degrees(rate*dt)
            m = values(r,"mx","my","mz")
            mh, fh = [tuple(v-d*u0 for v,u0 in zip(k,u))
                      for k in (m,axis) for d in [dot(k,u)]]
            if 25 <= math.hypot(*m) <= 70 and math.hypot(*mh) > 2 and math.hypot(*fh) > .2:
                bearing = math.degrees(-math.atan2(dot(cross(mh,fh),u),dot(mh,fh)))
                if ready:
                    theta += (.005 if abs(rate) > .35 else .1)*dt*wrap(declination-bearing-theta)
                else:
                    init.append(math.radians(bearing))
                    if len(init) == 20:
                        theta = declination-heading(sum(map(math.sin,init)),sum(map(math.cos,init)))
                        ready = True
            if not ready and len(time) >= 150:
                theta = 0
                ready = True
            magnetic.append(theta if ready else math.nan)
    if len(pause) >= 50:
        stationary.append(math.degrees(st.mean(pause)))
    return time, angular, axial, stationary, axes, magnetic


def nearest(times, t):
    i = bisect.bisect_left(times, t)
    return min(range(max(0, i-1), min(len(times), i+1)), key=lambda j: abs(times[j]-t))


def slope(ts, ys):
    return st.linear_regression([(t-ts[0])/1000 for t in ts], ys).slope


def straight(ts, points):
    """Non-overlapping 2 m chords, at most 5 s, mostly straight by arc/chord."""
    i = 0
    while i < len(points)-1:
        arc = 0
        found = False
        for j in range(i+1, len(points)):
            if ts[j]-ts[i] > 5000:
                break
            arc += math.dist(points[j-1], points[j])
            dx, dy = (b-a for a, b in zip(points[i], points[j]))
            chord = math.hypot(dx, dy)
            if chord >= 200 and chord/arc >= .97:
                yield i, j, heading(dx, dy)
                i = j
                found = True
                break
        if not found:
            i += 1


def live(directory, axes, declination):
    track = read(directory / "track.csv")
    imu = read(directory / "imu.csv")
    t, g, axial, still, forward, mag = gyro(imu, declination)
    ts = [int(r["t_ms"]) for r in track]
    ii = [nearest(t, p) for p in ts]
    h = [float(r["heading_deg"]) for r in track]
    residual = [wrap(a-h[0]-g[k]+g[ii[0]]) for a, k in zip(h, ii)]
    axial_error = [wrap(a-h[0]-axial[k]+axial[ii[0]]) for a, k in zip(h, ii)]
    mag_error = [abs(wrap(a-mag[k])) for a,k in zip(h,ii) if mag and math.isfinite(mag[k])]
    # A logged category change is not the underlying, unlogged handled event.
    changes = [i for i in range(1, len(track)) if track[i]["carry_auto"] != track[i-1]["carry_auto"]]
    switch = [i for i in range(1, len(track)) if abs(wrap(
        g[ii[i]]-g[ii[i-1]]-axial[ii[i]]+axial[ii[i-1]])) >= 15]
    points = [values(r, "pdr_x", "pdr_y") for r in track]
    def axis_error(h):
        return min(abs(wrap(h-a-b)) for a in axes for b in (0, 90, 180, 270))
    segments = list(straight(ts, points))
    errors = [axis_error(h) for _, _, h in segments]
    course_error = [abs(wrap(course-h[(i+j)//2])) for i, j, course in segments]
    meta = json.loads((directory / "meta.json").read_bytes())
    print(f"{directory.name.split('_')[-2]} {meta['attitude_frame']} "
          f"imu_heading_unavailable={sum(float(r['heading_deg']) < 0 for r in imu)}/{len(imu)} "
          f"h0={h[0]:.1f} n={len(errors)} axis={'/'.join(f'{e:.1f}' for e in errors)} "
          f"course-v-track-p50={quantile(course_error, .5):.1f} "
          f"abs_track-gyro(p50/p90/max)={fmt([quantile([abs(x) for x in residual], p) for p in (.5,.9,1)])} "
          f"raw_axis_removed_p90={quantile([abs(x) for x in axial_error],.9):.1f} "
          f"compass_model_abs_p50_p90={fmt([quantile(mag_error,p) for p in (.5,.9)])} "
          f"residual_slope={slope(ts,residual):+.2f} "
          f"still_gyro_deg_s={','.join(f'{x:+.2f}' for x in still) or '-'} "
          f"carry_changes={len(changes)} "
          f"forward_axis_switches={sum(a != b for a,b in zip(forward,forward[1:]))} "
          f"forward_axis_net_changes_ge_15={len(switch)} "
          f"largest_carry_change_deg={max((abs(wrap(h[i]-h[i-1])) for i in changes),default=0):.1f}")
    return errors


def survey(directory, axes):
    imu = read(directory / "imu.csv")
    pose = [r for r in read(directory / "arkit_pose.csv") if r["tracking"] == "2"]
    anchors = read(directory / "anchors.csv")
    h = next(r for r in anchors if r["kind"] == "heading")
    ts = [int(r["t_ms"]) for r in pose]
    points = [tuple(100*x for x in values(r, "x_m", "z_m")) for r in pose]
    i = bisect.bisect_left(ts, int(h["t_ms"]))
    j = next(j for j in range(i+1, len(points)) if math.dist(points[i],points[j]) >= 150)
    rotation = wrap(math.degrees(float(h["heading_rad"]))
                    - heading(*(b-a for a,b in zip(points[i], points[j]))))
    t, g, _, still, forward, _ = gyro(imu)
    comp = read(directory / "heading.csv")
    ct = [int(r["t_ms"]) for r in comp]
    out = []
    for i,j,course in straight(ts, points):
        mid = (ts[i]+ts[j])//2
        a,b,k = [nearest(t, v) for v in (ts[i],ts[j],mid)]
        c = comp[nearest(ct,mid)]
        # ARKit local camera axes +y/-z, rotated into gravity-aligned AR world.
        # atan2(x,z) in world gives same positive yaw as gyro about +world Y.
        def ar_heading(index, axis):
            # Camera-local axes from this capture: CoreMotion +Y = camera -X.
            # Matched with the gravity vector from the simultaneous camera quaternion.
            axis = (-axis[1], axis[0], axis[2])
            r = pose[index]
            q = values(r,"qx","qy","qz")
            w = float(r["qw"])
            u = cross(q,axis)
            v = cross(q,u)
            x, _, z = [p+2*(w*d+e) for p,d,e in zip(axis,u,v)]
            return heading(x,z), math.hypot(x,z)
        ar0,p0 = ar_heading(i,forward[a])
        ar1,p1 = ar_heading(j,forward[b])
        arm,pm = ar_heading(nearest(ts,mid),forward[k])
        ac = course  # course and phone orientation are in the same AR axes
        platform = wrap(float(imu[b]["heading_deg"])-float(imu[a]["heading_deg"]))
        dg = (wrap(g[b]-g[a]-ar1+ar0) if min(p0,p1)>.35 else math.nan)
        err = min(abs(wrap(course+rotation-x-d)) for x in axes for d in (0,90,180,270))
        out.append((err, abs(wrap(ac-arm)) if pm>.35 else math.nan,
                    dg, dg*1000/(ts[j]-ts[i]), wrap(-platform-ar1+ar0),
                    float(c["accuracy_deg"])))
    print(f"survey axis_rotation={rotation:+.1f} n={len(out)} "
          "rows=axisError/phoneVsCourseAbs/gyroMinusARdelta/gyroMinusARdegPerS/iOSMinusARdelta/CLAccuracy")
    print(" ".join(fmt(row) for row in out))
    print("survey still_gyro_deg_s=" + (",".join(f"{x:+.2f}" for x in still) or "-"))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("external_directory", type=Path)
    args = ap.parse_args()
    root = args.external_directory
    geometry = json.loads(next(root.glob("map_*.json")).read_bytes())
    walls = [r for r in geometry["mapElementList"] if r["shapeType"] == "MapWall" and r["width"] >= 200]
    # Length-weighted principal rectilinear axis modulo 90 degrees.
    x = sum(w["width"]*math.sin(math.radians(4*w["rotation"])) for w in walls)
    y = sum(w["width"]*math.cos(math.radians(4*w["rotation"])) for w in walls)
    axes = [90-heading(x,y)/4]
    print(f"wall_axis_mod_90={axes[0] % 90:.2f} walls={len(walls)} coherence={math.hypot(x,y)/sum(w['width'] for w in walls):.3f}")
    raw = zlib.decompress(next(root.glob("package_*.bin")).read_bytes(), -15)
    if raw[:6] != b"HPMP\x01\x00":
        raise ValueError("unrecognized map package")
    length, = struct.unpack_from("<I", raw, 6)
    package = json.loads(raw[10:10+length])
    bearing = package.get("mapUpBearingDeg")
    declination = (bearing + 180) % 360 if bearing is not None else None
    print(f"available_package_declination={declination}")
    errors = []
    for csv_path in sorted(root.glob("mag_*/*/track.csv")):
        errors.extend(live(csv_path.parent, axes, declination))
    if errors:
        print(f"all live segments={len(errors)} axis_median={st.median(errors):.1f} "
              f"axis_max={max(errors):.1f} axis_ge_20={sum(x >= 20 for x in errors)}")
    survey(next(root.glob("ios_survey_*/*/arkit_pose.csv")).parent, axes)


if __name__ == "__main__":
    main()
