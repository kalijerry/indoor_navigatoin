#!/usr/bin/env python3
"""Score causal predictions against the public IPIN 2025 Track 3 checkpoints."""

import argparse
from bisect import bisect_right
import csv
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
import io
import json
import math
from pathlib import Path
import sys
import zipfile


TRIALS = ("03", "04")
ZIP_PREFIX = "2025_IPIN_Competition_Track03/03 Evaluation/GT"
TSV_HEADER = ["trial", "app_seconds", "lon_deg", "lat_deg", "floor", "published"]
DEFAULT_MAX_AGE_S = "0.75"
EARTH_RADIUS_M = 6_371_008.8


class InputError(ValueError):
    """An input error safe for diagnostic logs."""


@dataclass(frozen=True)
class Position:
    lon: float
    lat: float
    floor: int


@dataclass(frozen=True)
class Row:
    time: Decimal
    position: Position | None


def number(value: str) -> Decimal:
    result = Decimal(value)
    if not result.is_finite():
        raise ValueError
    return result


def time_value(value: str) -> Decimal:
    result = number(value)
    if result < 0:
        raise ValueError
    return result


def integer(value: str) -> int:
    result = number(value)
    if result != result.to_integral_value() or abs(result) > 10_000:
        raise ValueError
    return int(result)


def position(lon: str, lat: str, floor: str) -> Position:
    x, y = number(lon), number(lat)
    if not -180 <= x <= 180 or not -90 <= y <= 90:
        raise ValueError
    return Position(float(x), float(y), integer(floor))


def load_checkpoints(archive: Path) -> dict[str, list[Row]]:
    result: dict[str, list[Row]] = {}
    try:
        with zipfile.ZipFile(archive) as bundle:
            for trial in TRIALS:
                member = f"{ZIP_PREFIX}/GT_IPIN2025_T3_ScoringTrial{trial}.csv"
                info = bundle.getinfo(member)
                if info.file_size > 128 * 1024:
                    raise ValueError
                with bundle.open(info) as raw, io.TextIOWrapper(raw, encoding="utf-8-sig", newline="") as stream:
                    tracks = []
                    for row in csv.reader(stream, strict=True):
                        if not row:
                            continue
                        time, lon, lat, floor, eval_id = row
                        if integer(eval_id) > 0:
                            tracks.append(Row(time_value(time), position(lon, lat, floor)))
                if not tracks or any(a.time >= b.time for a, b in zip(tracks, tracks[1:])):
                    raise ValueError
                result[trial] = tracks
    except (OSError, KeyError, RuntimeError, ValueError, InvalidOperation, csv.Error, zipfile.BadZipFile):
        raise InputError("Invalid public checkpoint archive or checkpoint schema.") from None
    return result


def load_predictions(path: Path) -> dict[str, list[Row]]:
    result: dict[str, list[Row]] = {trial: [] for trial in TRIALS}
    try:
        with path.open(encoding="utf-8-sig", newline="") as stream:
            reader = csv.reader(stream, delimiter="\t", strict=True)
            if next(reader, None) != TSV_HEADER:
                raise InputError("Invalid prediction TSV header.")
            for row in reader:
                try:
                    trial, timestamp, lon, lat, floor, status = row
                    track = result[trial]
                    time = time_value(timestamp)
                    if track and track[-1].time >= time:
                        raise ValueError
                    if status == "1":
                        point = position(lon, lat, floor)
                    elif status == "0" and not (lon or lat or floor):
                        point = None
                    else:
                        raise ValueError
                    track.append(Row(time, point))
                except (InvalidOperation, KeyError, ValueError):
                    raise InputError(f"Invalid prediction row {reader.line_num}.") from None
    except (OSError, UnicodeError, csv.Error):
        raise InputError("Cannot read prediction TSV.") from None
    return result


def distance_m(a: Position, b: Position) -> float:
    p1, p2 = math.radians(a.lat), math.radians(b.lat)
    dl = math.radians(b.lon - a.lon)
    h = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * EARTH_RADIUS_M * math.asin(math.sqrt(min(1, max(0, h))))


def nearest_rank(values: list[float], percentile: int) -> float | None:
    if not values:
        return None
    rank = (len(values) * percentile + 99) // 100
    return round(sorted(values)[rank - 1], 6)


def score(checkpoints: list[Row], predictions: list[Row], max_age: Decimal) -> dict:
    times = [row.time for row in predictions]
    errors, penalized = [], []
    correct_floor = 0
    for checkpoint in checkpoints:
        index = bisect_right(times, checkpoint.time) - 1
        if index < 0:
            continue
        prediction = predictions[index]
        if prediction.position is None or checkpoint.time - prediction.time > max_age:
            continue
        assert checkpoint.position is not None
        error = distance_m(checkpoint.position, prediction.position)
        diff = abs(checkpoint.position.floor - prediction.position.floor)
        errors.append(error)
        penalized.append(error + 15 * diff)
        correct_floor += diff == 0
    return {
        "checkpoints": len(checkpoints),
        "covered_checkpoints": len(errors),
        "coverage": round(len(errors) / len(checkpoints), 6),
        "horizontal_p50_m": nearest_rank(errors, 50),
        "horizontal_p90_m": nearest_rank(errors, 90),
        "floor_correct_checkpoints": correct_floor,
        "floor_accuracy_on_covered": round(correct_floor / len(errors), 6) if errors else None,
        "floor_accuracy_all": round(correct_floor / len(checkpoints), 6),
        "floor_penalized_p75_m": nearest_rank(penalized, 75),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="Local official public ZIP (not extracted).")
    parser.add_argument("--predictions", type=Path, required=True, help="Causal predictions in the documented TSV format.")
    parser.add_argument("--max-age-s", default=DEFAULT_MAX_AGE_S, help="Maximum age of the most recent output in seconds.")
    args = parser.parse_args(argv)
    try:
        try:
            max_age = time_value(args.max_age_s)
            if max_age > 3600:
                raise ValueError
        except (InvalidOperation, ValueError):
            raise InputError("Maximum age must be a finite number from 0 to 3600 seconds.") from None
        truth = load_checkpoints(args.archive)
        predictions = load_predictions(args.predictions)
    except InputError as error:
        print(error, file=sys.stderr)
        return 2
    report = {
        "scorer": "ipin-2025-track-3-causal-v1",
        "max_age_s": float(max_age),
        "trials": {trial: score(truth[trial], predictions[trial], max_age) for trial in TRIALS},
    }
    print(json.dumps(report, allow_nan=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
