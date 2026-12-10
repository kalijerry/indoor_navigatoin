"""Offline saved-bias replay. Inputs are local; only the named December cases and office-v1 dev are read."""
import argparse
import io
import json
import math
import zipfile
from pathlib import Path

import numpy as np


DEC = [f"mag_20261210_{t}_files" for t in ("171922", "172015", "174919", "175121")]
ALLOWLIST = Path(__file__).resolve().parents[2] / "docs/datasets/office-v1.json"
# Supplied office deployment limits, already expanded. Do not open a cloud map package.
LOW, HIGH = 12.80, 93.04


def capture(root, name):
    folder = root / name
    if (folder / name / "meta.json").is_file():
        folder = folder / name
    if (folder / "meta.json").is_file():
        return tuple((folder / f).read_bytes() for f in ("meta.json", "mag_raw.csv", "imu.csv"))
    with zipfile.ZipFile(root / (name + ".zip")) as z:
        paths = {Path(p).name: p for p in z.namelist() if not p.startswith("__MACOSX/")}
        return tuple(z.read(paths[f]) for f in ("meta.json", "mag_raw.csv", "imu.csv"))


def vectors(rows, names):
    return np.column_stack([rows[k] for k in names])


def rotation(q):
    """Normalized wxyz, device -> world. Columns are the rotated device basis."""
    w, axis = q[:, :1], q[:, 1:]
    cols = []
    for v in np.eye(3):
        cross = 2 * np.cross(axis, v)
        cols.append(v + w * cross + np.cross(axis, cross))
    return np.stack(cols, axis=2)


def turns(t, q, r):
    anchor = 0
    pairs = []
    for j in range(1, len(t)):
        if t[j] - t[anchor] > 500 or t[j] - t[j-1] > 100:
            anchor = j
            continue
        dot = abs(q[anchor] @ q[j])
        if dot <= math.cos(math.radians(7.5)):
            pairs.append((anchor, j, 2 * math.sqrt(1 - dot*dot)))
            anchor = j
    a, j, chord = np.array(pairs).reshape(-1, 3).T
    a, j = a.astype(int), j.astype(int)
    R = rotation(q)
    world = (R @ r[:, :, None])[:, :, 0]
    return R[j]-R[a], world[j]-world[a], chord, t[j]


class Window:
    def __init__(self, root, name):
        meta, mag, imu = capture(root, name)
        self.meta = json.loads(meta)
        def table(b):
            return np.genfromtxt(io.BytesIO(b), delimiter=",", names=True, ndmin=1)
        mag, imu = table(mag), table(imu)
        raw = vectors(mag, ("mx", "my", "mz"))
        valid = np.isfinite(raw).all(axis=1)
        raw, rt = raw[valid], mag["t_ms"][valid]
        if not len(rt) or np.any(np.diff(rt) < 0):
            raise ValueError(f"{name}: missing or unordered raw data")
        count = np.arange(1, len(rt)+1)
        ready = np.flatnonzero((count >= 40) & ((rt-rt[0] >= 15000) | (count >= 160)))
        if not len(ready):
            raise ValueError(f"{name}: insufficient raw opening window")
        self.raw, self.map_time = raw[:ready[0]+1], rt[ready[0]]
        t = imu["t_ms"]
        # Reconstruct the latest preceding raw callback, not a future nearest-neighbour.
        idx = np.searchsorted(rt, t, side="right")-1
        q = vectors(imu, ("qw", "qx", "qy", "qz"))
        qn = np.linalg.norm(q, axis=1)
        good = (idx >= 0) & (t-rt[idx] <= 30) & (abs(qn-1) <= .05)
        ii = np.flatnonzero(good)
        ii = ii[np.r_[True, np.diff(idx[ii]) > 0]] if len(ii) else ii
        assert np.all(np.diff(t[ii]) > 0)
        def segments(i):
            return turns(t[i], q[i]/qn[i, None], raw[idx[i]])
        self.opening = segments(ii[t[ii]-rt[0] <= 15000])
        self.tail = segments(ii[t[ii]-rt[0] > 15000])

        self.ref, self.origin = self.meta.get("mag_bias_ut"), "stored"
        genuine = (self.meta.get("mag_calibration") == "ios" or
                   (self.meta.get("survey") and self.meta.get("attitude_frame") == "xMagneticNorthZVertical"))
        if self.ref is None and genuine:
            ios = vectors(imu, ("mx", "my", "mz"))
            use = ii[(imu["mag_acc"][ii] >= 2) & (np.linalg.norm(ios[ii], axis=1) > 1)]
            if len(use) >= 40:
                self.ref, self.origin = np.median(raw[idx[use]]-ios[use], axis=0), "ios"

    def check(self, b, original=False):
        D, y, chord, times = (x[:4] for x in self.opening)
        norms = np.sort(np.linalg.norm(self.raw-b, axis=1))
        median = norms[len(norms)//2]
        outside = not LOW <= median <= HIGH
        # A map veto terminates validation immediately, even if later turns would be informative.
        n = int(np.sum(times <= self.map_time)) if outside else len(times)
        score = None
        if n == 4 and not original:
            score = np.sort(np.linalg.norm(y-D@b, axis=1) / chord)[1]
        verdict = "map" if outside else ("rotation" if score is not None and score > 25 else "keep")
        return median, score, verdict

    def tail_center(self):
        # Independent of both candidate centers. Huber-weighted local rotation constraints
        # beyond the startup interval; not a calibrated physical ground truth.
        D, y, _, _ = self.tail
        weights = np.ones(len(y))
        for _ in range(10):
            center, _, rank, _ = np.linalg.lstsq((D*weights[:, None, None]).reshape(-1, 3),
                                                  (y*weights[:, None]).ravel(), rcond=None)
            if rank < 3:
                raise ValueError("tail rotations do not constrain all axes")
            weights = np.sqrt(np.minimum(1, 3/np.maximum(.001, np.linalg.norm(D@center-y, axis=1))))
        return center


def simulate(cases, original):
    # Equal-area Fibonacci directions in device coordinates, identical for every session/magnitude.
    i = np.arange(256)
    z, phi = 1-2*(i+.5)/len(i), i*math.pi*(3-math.sqrt(5))
    ring = np.sqrt(1-z*z)
    directions = np.column_stack((ring*np.cos(phi), ring*np.sin(phi), z))
    for offset in (0, 20, 40, 60, 90):
        counts = dict(keep=0, map=0, rotation=0)
        for win, ref in cases:
            for d in directions if offset else directions[:1]:
                counts[win.check(ref+offset*d, original)[2]] += 1
        hits, total = counts["map"]+counts["rotation"], sum(counts.values())
        print(f"{offset:2} uT: {hits}/{total} ({hits/total:.1%}); map={counts['map']} rotation={counts['rotation']}")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("dec_sessions", type=Path)
    p.add_argument("office_v1_dev", type=Path)
    p.add_argument("--original", action="store_true", help="replay #146 before the rotation check")
    args = p.parse_args()
    dec = [Window(args.dec_sessions, name) for name in DEC]
    A, B = [np.array(w.ref) for w in dec[:2]]
    dev = json.loads(ALLOWLIST.read_bytes())["sets"]["dev"]
    assert all("20261112_" in row["name"] for row in dev)
    hist = [(row["name"], Window(args.office_v1_dev, row["name"])) for row in dev]
    def fmt(w, b):
        m, s, result = w.check(b, args.original)
        return f"{m:.2f}/{s:.2f}/{result}" if s is not None else f"{m:.2f}/-/{result}"
    print("session: A and B = upper median / turn score (uT) / decision; historical reference last")
    for name, w in list(zip(DEC, dec))+hist:
        print(name, fmt(w, A), fmt(w, B), end="; ")
        if name in DEC:
            center = w.tail_center()
            print(f"tail center distances to A/B: {np.linalg.norm(center-A):.1f}/{np.linalg.norm(center-B):.1f}")
        elif w.ref is not None:
            print(w.origin, fmt(w, w.ref))
        else:
            print("no reference")
    print("December (B reference)")
    simulate([(w, B) for w in dec], args.original)
    print("office-v1 dev (session-specific reference where available)")
    simulate([(w, np.array(w.ref)) for _, w in hist if w.ref is not None], args.original)


if __name__ == "__main__":
    main()
