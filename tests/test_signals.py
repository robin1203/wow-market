"""Usual price in collect.build_signals (made-up numbers)."""
import csv
import os
import sys
import tempfile
import unittest
from datetime import datetime

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
import collect  # noqa: E402

NOW = 1_800_000_000
DAY = 86400


def usual(price_at, days=28):
    """Usual lowest price after `days` of hourly snapshots; price_at(days ago) -> price."""
    with tempfile.TemporaryDirectory() as root:
        os.makedirs(os.path.join(root, "hourly"))
        rows = {}
        for ts in range(NOW - days * DAY + 3600, NOW + 1, 3600):
            name = datetime.fromtimestamp(ts, collect.KST).strftime("%Y-%m-%d")
            rows.setdefault(name, []).append({"ts": ts, "id": 1, "min": price_at((NOW - ts) / DAY)})
        for name, day_rows in rows.items():
            with open(os.path.join(root, "hourly", name + ".csv"), "w", encoding="utf-8", newline="") as f:
                w = csv.DictWriter(f, ["ts", "id", "min"])
                w.writeheader()
                w.writerows(day_rows)
        return collect.build_signals(root, NOW)["items"]["1"]["bands"]["min"]["med"]


class UsualPrice(unittest.TestCase):
    def test_recent_spike_is_not_usual(self):
        self.assertEqual(usual(lambda ago: 150 if 3 < ago < 12 else 80), 80)

    def test_recent_drop_counts_at_once(self):
        self.assertEqual(usual(lambda ago: 60 if ago < 13 else 100), 60)

    def test_steady_price(self):
        self.assertEqual(usual(lambda ago: 90), 90)

    def test_short_history(self):
        self.assertEqual(usual(lambda ago: 70, days=5), 70)


if __name__ == "__main__":
    unittest.main()
