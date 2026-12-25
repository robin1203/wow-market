"""python -m unittest discover tests      (all prices here are made up)"""
import contextlib
import io
import os
import sys
import tempfile
import unittest
import urllib.error
from datetime import datetime, timedelta, timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
import season_ref as sr


def days(start, n, price, quantity=10):
    return [{"day": f"{start + timedelta(days=i):%Y-%m-%d}", "price": price, "quantity": quantity} for i in range(n)]


def payload(iid, daily=()):
    return {"request": {"region": "kr", "itemId": iid}, "result": {"daily": list(daily)}}


PEAK, BASE = sr.PEAK[0], sr.BASE[0]


class MarketRef(unittest.TestCase):
    def test_median_ignores_spikes(self):
        daily = days(PEAK, 40, 300) + days(PEAK + timedelta(days=40), 2, 99999) + days(BASE, 30, 200)
        self.assertEqual(sr.market_ref(daily), (1.5, 300))

    def test_window_edges(self):
        daily = (days(PEAK - timedelta(days=1), 1, 1) + days(PEAK, 42, 300) + days(sr.PEAK[1], 1, 2)
                 + days(BASE, 30, 200) + days(sr.BASE[1], 1, 3))
        self.assertEqual(set(sr.window_prices(daily, sr.PEAK)), {300})
        self.assertEqual(set(sr.window_prices(daily, sr.BASE)), {200})

    def test_day_threshold(self):
        self.assertEqual((sr.min_days(sr.PEAK), sr.min_days(sr.BASE)), (21, 15))
        self.assertIsNotNone(sr.market_ref(days(PEAK, 21, 300) + days(BASE, 15, 200)))
        self.assertIsNone(sr.market_ref(days(PEAK, 20, 300) + days(BASE, 30, 200)))
        self.assertIsNone(sr.market_ref(days(PEAK, 42, 300) + days(BASE, 14, 200)))

    def test_days_without_listings_do_not_count(self):
        self.assertIsNone(sr.market_ref(days(PEAK, 42, 300, quantity=0) + days(BASE, 30, 200)))


class Choose(unittest.TestCase):
    items = [{"id": i, "category": c} for i, c in ((1, "A"), (2, "A"), (3, "A"), (4, "B"))]

    def test_priority(self):
        out = sr.choose(self.items, {1: (2.0, 500)}, {1: (9.0, 900), 2: (3.0, 700)})
        self.assertEqual(out, {1: (2.0, 4, 500), 2: (3.0, 1, 700), 3: (2.0, 2, None), 4: (2.0, 3, None)})

    def test_without_market_same_as_before(self):
        self.assertEqual(sr.choose(self.items, {}, {2: (3.0, 700)})[2], (3.0, 1, 700))

    def test_nothing(self):
        self.assertEqual(sr.choose(self.items, {}, {}), {})

    def test_own_needs_two_trades_each(self):
        acc = {1: {"p": [10, 3000, 2], "b": [10, 2000, 2]}, 2: {"p": [10, 3000, 1], "b": [10, 2000, 5]}}
        self.assertEqual(sr.own_refs(acc), {1: (1.5, 300)})


class Unit(unittest.TestCase):
    def test_verdict(self):
        self.assertTrue(sr.unit_verdict([1.02] * 30, 3))
        self.assertIs(sr.unit_verdict([0.01] * 30, 3), False)
        self.assertIs(sr.unit_verdict([100.0] * 30, 3), False)
        self.assertIsNone(sr.unit_verdict([1.0] * 29, 3))
        self.assertIsNone(sr.unit_verdict([1.0] * 30, 2))

    def test_price_at_max_quantity_by_time_zone(self):
        noon = int(datetime(2030, 1, 1, 12, tzinfo=timezone.utc).timestamp())
        snaps = [(noon, 1, 50.0, 5), (noon + 3600, 1, 70.0, 9), (noon + 4 * 3600, 1, 90.0, 20)]
        self.assertEqual(sr.at_max_quantity(snaps, timezone.utc), {(1, "2030-01-01"): 90.0})
        self.assertEqual(sr.at_max_quantity(snaps, sr.KST), {(1, "2030-01-01"): 70.0, (1, "2030-01-02"): 90.0})


class SeasonFile(unittest.TestCase):
    def test_round_trip(self):
        refs = {1: (1.5, 4, 300), 2: (1.25, 1, 700), 3: (1.5, 2, None), 4: (1.5, 3, None)}
        self.assertEqual(sr.parse_season_lua(sr.season_lua(refs, 0)), refs)

    def test_estimate(self):
        self.assertEqual(sr.estimate((1.5, 4, 300), 1000), 300)
        self.assertEqual(sr.estimate((1.5, 2, None), 1000), 1500)
        self.assertIsNone(sr.estimate((1.5, 2, None), None))


class Requests(unittest.TestCase):
    """No network: fetch_daily or the opener is replaced."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = mock.patch.dict(os.environ, {"LOCALAPPDATA": tmp.name, "UNDERMINE_API_KEY": "fake-key-for-test"})
        env.start()
        self.addCleanup(env.stop)
        delay = mock.patch.object(sr, "API_DELAY", 0)
        delay.start()
        self.addCleanup(delay.stop)
        self.out = io.StringIO()

    def load(self, ids):
        with contextlib.redirect_stdout(self.out):
            return sr.load_market(ids)

    def test_cached_items_are_not_requested_again(self):
        with mock.patch.object(sr, "fetch_daily", side_effect=lambda i, k: payload(i)) as f:
            self.load([1, 2])
            self.load([1, 2, 3])
        self.assertEqual([c.args[0] for c in f.call_args_list], [1, 2, 3])

    def test_stops_at_first_error_and_keeps_the_rest(self):
        with mock.patch.object(sr, "fetch_daily", side_effect=[payload(1), sr.ApiStop("HTTP 429")]) as f:
            self.assertEqual(self.load([1, 2, 3]), {1: []})
        self.assertEqual(f.call_count, 2)

    def test_no_key_no_request(self):
        os.environ["UNDERMINE_API_KEY"] = ""
        with mock.patch.object(sr, "fetch_daily") as f:
            self.assertEqual(self.load([1]), {})
        f.assert_not_called()

    def test_error_never_shows_the_key(self):
        err = urllib.error.HTTPError("https://example.invalid", 401, "fake-key-for-test", {}, None)
        opener = mock.Mock()
        opener.open.side_effect = err
        with mock.patch("urllib.request.build_opener", return_value=opener):
            self.assertEqual(self.load([1, 2]), {})
        self.assertEqual(opener.open.call_count, 1)
        self.assertIn("401", self.out.getvalue())
        self.assertNotIn("fake-key-for-test", self.out.getvalue())


if __name__ == "__main__":
    unittest.main()
