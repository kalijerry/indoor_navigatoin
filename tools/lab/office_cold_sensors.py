"""Sensor adapters for the office-v1 blind experiments. Time in ms, distances in cm.

Only the training adapter reads camera poses. The query path accepts a sanitized
sensor window and PDR positions. It does not use calibrated compass heading,
IMU yaw, reference positions or the particle filter's direction estimate.
"""
from bisect import bisect_left
from collections import defaultdict
import csv
import math

from blind_vector_sequence import LocalVectorStream, training_vector
from magnetic_distinctiveness import Observation
from office_dev_cold import initial_phi, registered_reference, survey


def components(row, keys):
    return tuple(float(row[k]) for k in keys)


def imu_samples(path):
    """The registered dev captures include gravity and a calibrated field in imu.csv."""
    last = None
    with path.open(encoding="utf-8-sig", newline="") as stream:
        for row in csv.DictReader(stream):
            t = int(row["t_ms"])
            if last is not None and t <= last:
                continue
            last = t
            up = components(row, ("gvx", "gvy", "gvz"))
            gyro = components(row, ("gx", "gy", "gz"))
            mag = components(row, ("mx", "my", "mz"))
            if not 5 < math.hypot(*up) < 15 or not all(map(math.isfinite, gyro)):
                continue
            yield t, up, gyro, mag if 10 <= math.hypot(*mag) <= 150 else None


def orientation(t, times, poses):
    """Interpolate the short arc between verified training poses, never across a dropout."""
    i = bisect_left(times, t)
    if not 0 < i < len(times) or not 0 < times[i] - times[i-1] <= 80:
        return None
    a, b = poses[i-1], poses[i]
    if not (int(a["tracking"]) == int(b["tracking"]) == 2):
        return None
    keys = ("qx", "qy", "qz", "qw")
    qa, qb = components(a, keys), components(b, keys)
    if not all(abs(math.hypot(*q) - 1) <= .05 for q in (qa, qb)):
        return None
    fraction = (t - times[i-1]) / (times[i] - times[i-1])
    sign = -1 if sum(x*y for x, y in zip(qa, qb)) < 0 else 1
    return tuple((1-fraction)*x + fraction*sign*y for x, y in zip(qa, qb))


def training_session(directory, row, origin):
    """Preserve the original cell index input, including the order of samples."""
    return [sample for track in training_tracks(directory, row, origin) for sample in track]


def training_tracks(directory, row, origin):
    """Separate excluded spans and missing readings. Adjacent registration edits
    already share map coordinates. Spatial discontinuities are split by the trace index.
    """
    if directory.name != row["name"]:
        raise ValueError("unexpected training survey")
    files = survey.local_inputs(directory.parent, row)
    references = registered_reference(row, files, origin)  # entire map, no evaluation mask
    poses = survey.csv_rows(files["arkit_pose.csv"])
    pose = survey.parse_poses(poses, round(row["arkit_time_shift_s"] * 1000))
    phi = initial_phi(survey.parse_anchors(files["anchors.csv"]), pose)
    edits = row["registration_segments"]
    sensors = list(imu_samples(directory / "imu.csv"))
    times = [s[0] for s in sensors]
    tracks = []
    count = attempts = edit = 0
    for ref in references:
        previous = None
        for t, (x, y) in zip(ref.times, ref.points, strict=True):
            while edit + 1 < len(edits) and t >= edits[edit+1]["t0Ms"]:
                edit += 1
            j = bisect_left(times, t)
            if not times:
                continue
            j = min(range(max(0, j-1), min(len(times), j+1)), key=lambda k: abs(t-times[k]))
            stamp, up, _, mag = sensors[j]
            if abs(stamp-t) > 25 or mag is None:
                continue
            q = orientation(t, pose.t, poses)
            if q is None:
                continue
            attempts += 1
            m = training_vector(mag, up, q, phi + math.radians(edits[edit]["rotDeg"]))
            if m is not None:
                if previous is None or t - previous > 200:
                    tracks.append([])
                tracks[-1].append((x, y, *m))
                count += 1
                previous = t
    # The intensity-only arm still runs if camera/device axes cannot be verified.
    return tracks if count >= max(10, .8*attempts) else []


def odometry(path):
    """Strictly causal PDR only. The arbitrary initial frame is translated to the origin."""
    result = defaultdict(list)
    origins = {}
    with path.open(encoding="utf-8-sig", newline="") as stream:
        for row in csv.DictReader(stream):
            if row["ref_x"] or row["ref_y"]:
                raise ValueError("unexpected reference in blind PDR stream")
            key = row["session"], int(row["run"])
            x, y = components(row, ("odo_x", "odo_y"))
            t = int(row["t_ms"])
            steps = result[key]
            if not all(map(math.isfinite, (x, y))) or (steps and t <= steps[-1][0]):
                raise ValueError("invalid blind PDR stream")
            x0, y0 = origins.setdefault(key, (x, y))
            steps.append((t, x - x0, y - y0))
    return result


def query_samples(imu, steps):
    """Read only measured fields at or before each PDR update.

    Match the 100 ms feature smoother, with a one-second reset. Do not pair
    fields sampled later during a held PDR position with that earlier position.
    The relative-gyro arm needs every IMU update, including those without a field.
    """
    local = LocalVectorStream()
    scalar, vectors = [], []
    i = 0
    last = delivered = None
    for tick, x, y in steps:
        while i < len(imu) and imu[i][0] <= tick:
            t, up, gyro, mag = imu[i]
            i += 1
            vector = local.update(t, up, gyro, mag)
            if vector is not None:
                vectors.append(vector)
            if mag is None:
                continue
            z = sum(v*g for v, g in zip(mag, up)) / math.hypot(*up)
            h = math.sqrt(max(0., math.hypot(*mag)**2 - z**2))
            if last is not None and 0 < t - last <= 1000:
                alpha = (t - last) / (100 + t - last)
                z = vertical + alpha * (z - vertical)
                h = horizontal + alpha * (h - horizontal)
            vertical, horizontal, last = z, h, t
        if last is not None and last != delivered and tick - last <= 250:
            # Available only at this PDR tick. Never expose a future position to an earlier query.
            scalar.append(Observation(tick, x, y, vertical, horizontal, measured_ms=last))
            delivered = last
    return scalar, vectors
