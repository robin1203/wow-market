"""Generate fake price history into ./data so the page can be tried locally without API keys.

  python scripts/dev_mock.py          # 45 days of hourly fake snapshots
  python -m http.server 8000          # then open http://localhost:8000
"""
import json
import math
import os
import random
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import collect  # noqa: E402

DAYS = 45


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    data_dir = os.path.join(root, "data")
    shutil.rmtree(data_dir, ignore_errors=True)
    with open(os.path.join(root, "items.json"), encoding="utf-8") as f:
        items = json.load(f)["items"]
    rnd = random.Random(7)
    base = {it["id"]: rnd.choice([1, 3, 8, 20, 35, 150]) * 10000 * (1.3 if it.get("rank") == 2 else 1) for it in items}
    now = int(time.time()) // 3600 * 3600
    start = now - DAYS * 86400
    runs = []
    for ts in range(start, now + 1, 3600):
        if rnd.random() < 0.03:  # occasional missed snapshot
            continue
        auctions = []
        for it in items:
            iid = it["id"]
            if iid == 242285 and ts > now - 3 * 86400:  # one item with no listings lately
                continue
            drift = 1 + 0.25 * math.sin((ts - start) / 86400 / 6 + iid % 7)
            p = base[iid] * drift
            for _ in range(rnd.randint(3, 12)):
                auctions.append({
                    "item": {"id": iid},
                    "unit_price": int(p * rnd.uniform(0.95, 1.4) // 100 * 100),
                    "quantity": rnd.randint(1, 400),
                })
        summary = collect.summarize(auctions, {it["id"] for it in items})
        collect.append_hourly(data_dir, ts, summary)
        runs.append(ts)
        last_summary, last_ts = summary, ts
    collect.save_json(os.path.join(data_dir, "latest.json"), {
        "ts": last_ts,
        "collected_at": last_ts,
        "runs": [t for t in runs if t > last_ts - 7 * 86400],
        "items": {str(i): [s["min"], s["p500"], s["qty"], s["n"]] for i, s in last_summary.items()},
    })
    from datetime import datetime
    today = datetime.fromtimestamp(last_ts, collect.KST).strftime("%Y-%m-%d")
    collect.build_daily(data_dir, today)
    collect.save_json(os.path.join(data_dir, "meta.json"), {})
    print(f"가짜 데이터 생성 완료: {data_dir}")


if __name__ == "__main__":
    main()
