"""Tests for the brand name checker's English token boundaries."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import brand_check  # noqa: E402


class BrandCheckTests(unittest.TestCase):
    def test_ascii_brand_tokens_are_case_insensitive(self):
        pattern = brand_check._pattern()
        for brand in filter(str.isascii, brand_check.BRANDS):
            with self.subTest(brand=brand):
                token = brand.swapcase()
                self.assertIsNotNone(pattern.search(f"docs/{token}-benchmark.md"))
                self.assertIsNotNone(pattern.search(f"参考{token}的做法"))
                self.assertIsNotNone(pattern.search(f"metric_{token}_median"))

    def test_substrings_in_unrelated_identifiers_are_allowed(self):
        pattern = brand_check._pattern()
        for text in ("MagneticWaypointRepeatabilityTests", "waypointRepeat", "calDirs"):
            with self.subTest(text=text):
                self.assertIsNone(pattern.search(text))
