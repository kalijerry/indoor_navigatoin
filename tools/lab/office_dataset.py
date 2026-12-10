"""Frozen office-v1 survey contract shared by the Lab fetcher and the HPMP receipt."""
import re


def approved_surveys(doc):
    if (doc["id"], doc["status"]) != ("office-v1", "approved"):
        raise ValueError("dataset not approved")
    mid = doc["map"]["map_id"]
    dev = doc["sets"]["dev"]
    rows = [r for r in dev if r["map_id"] == mid and r["kind"] == "survey"
            and r["reference"] == "survey_anchor_registered"]
    names = sorted(r["name"] for r in rows)
    blocked = {n for r in doc["sets"]["holdout"] + doc["excluded"]
               for n in (r["name"], r.get("file", "").removesuffix(".zip"))}
    if (mid != "room_20261109_140938" or len(names) != 7 or len(set(names)) != 7
            or len({r["name"] for r in dev}) != len(dev) or blocked.intersection(names)
            or not all(re.fullmatch(r"ios_survey_20261112_[0-9]{6}", n) for n in names)
            or not all(r["file"] == r["name"] + ".zip" for r in rows)):
        raise ValueError("unexpected frozen dev survey list")
    return mid, names
