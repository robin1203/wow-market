"""Generate fake price history into ./data so the page can be tried locally without API keys.

  python scripts/dev_mock.py          # 45 days of hourly fake snapshots
  python -m http.server 8000          # then open http://localhost:8000

Simulates a real order book per item: buyers sweep the cheapest listings, sellers list near a
drifting fair price, some sellers cancel undercut listings and relist cheaper. The true number of
units bought is printed at the end next to the collector's estimate, as a sanity check.
"""
import json
import math
import os
import random
import shutil
import sys
import time
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import collect  # noqa: E402

DAYS = 45


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    data_dir = os.path.join(root, "data")
    shutil.rmtree(data_dir, ignore_errors=True)
    with open(os.path.join(root, "items.json"), encoding="utf-8-sig") as f:
        items = json.load(f)["items"]
    tracked = {it["id"] for it in items}
    rnd = random.Random(7)
    base = {it["id"]: rnd.choice([1, 3, 8, 20, 35, 150]) * 10000 * (1.3 if it.get("rank") == 2 else 1) for it in items}
    demand = {it["id"]: rnd.choice([40, 150, 600, 2500]) for it in items}
    books = {iid: {} for iid in tracked}
    next_id = [1]

    def list_auction(iid, price, q):
        books[iid][next_id[0]] = (max(100, int(price) // 100 * 100), q)
        next_id[0] += 1

    now = int(time.time()) // 3600 * 3600
    start = now - DAYS * 86400
    true_sold = est_sold = 0
    prev_books, runs, last = None, [], None
    for ts in range(start, now + 1, 3600):
        hour = datetime.fromtimestamp(ts, collect.KST).hour
        evening = 1.8 if 19 <= hour <= 23 else (0.4 if 3 <= hour <= 9 else 1.0)
        for iid in tracked:
            fair = base[iid] * (1 + 0.25 * math.sin((ts - start) / 86400 / 6 + iid % 7))
            book = books[iid]
            # sellers: new listings around fair value
            for _ in range(rnd.randint(1, 6)):
                list_auction(iid, fair * rnd.uniform(0.9, 1.35), rnd.randint(5, demand[iid] // 3 + 10))
            # some undercut sellers cancel and relist just under the cheapest
            if book and rnd.random() < 0.3:
                cheapest = min(p for p, _ in book.values())
                victim = max(book, key=lambda a: book[a][0])
                p, q = book.pop(victim)
                list_auction(iid, cheapest - 100, q)
            # old expensive listings expire
            for aid in [a for a, (p, _) in book.items() if p > fair * 1.6]:
                book.pop(aid)
            # buyers sweep the cheapest units
            want = int(demand[iid] * evening * rnd.uniform(0.3, 1.7))
            if iid == 242285 and ts > now - 3 * 86400:  # one item sold out lately
                want = 10 ** 9
            for aid in sorted(book, key=lambda a: book[a][0]):
                if want <= 0:
                    break
                p, q = book[aid]
                take = min(q, want)
                want -= take
                true_sold += take if prev_books is not None else 0
                if take == q:
                    book.pop(aid)
                else:
                    book[aid] = (p, q - take)
        if rnd.random() < 0.03:  # occasional missed snapshot
            prev_books = None
            continue
        auctions = [{"id": a, "item": {"id": iid}, "unit_price": p, "quantity": q}
                    for iid, b in books.items() for a, (p, q) in b.items()]
        summary, cur_books = collect.summarize(auctions, tracked, prev_books)
        est_sold += sum(s.get("sold") or 0 for s in summary.values())
        collect.append_hourly(data_dir, ts, summary)
        prev_books = {i: dict(b) for i, b in cur_books.items()}
        runs.append(ts)
        last = (ts, summary)

    ts, summary = last
    collect.save_json(os.path.join(data_dir, "latest.json"), {
        "ts": ts, "collected_at": ts,
        "runs": [t for t in runs if t > ts - 7 * 86400],
        "fields": collect.LATEST_FIELDS,
        "items": {str(i): [s.get(k) for k in collect.LATEST_FIELDS]
                  for i, s in summary.items() if s.get("min") is not None},
    })
    collect.build_daily(data_dir, datetime.fromtimestamp(ts, collect.KST).strftime("%Y-%m-%d"))
    signals = collect.build_signals(data_dir, ts)
    collect.save_json(os.path.join(data_dir, "signals.json"), signals)
    collect.write_addon_data(data_dir, items, signals, collect.load_json(os.path.join(data_dir, "latest.json"), {}))
    collect.save_json(os.path.join(data_dir, "meta.json"), {})
    print(f"가짜 데이터 생성 완료: {data_dir}")
    print(f"판매량 검증: 실제 {true_sold:,}개 / 추정 {est_sold:,}개 ({est_sold / max(true_sold, 1):.1%})")


if __name__ == "__main__":
    main()
