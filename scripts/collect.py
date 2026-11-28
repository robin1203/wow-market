"""Collect one commodity-auction snapshot for the tracked items.

Writes into the data directory (the `data` branch in GitHub):
  hourly/YYYY-MM-DD.csv   ts,id,min,p500,qty,n          (one row per item per snapshot, KST date)
  daily/YYYY-MM.csv       date,id,low,min,p500,qty      (averages of finished days, for long ranges)
  latest.json             latest snapshot + recent snapshot times
  meta.json               item icons / names fetched from the API

Prices are in copper (1g = 10000c).
"""
import argparse
import csv
import json
import os
import sys
from collections import defaultdict
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

KST = timezone(timedelta(hours=9))
BUY_QTY = 500  # "500개 살 때 평균 단가"
HOURLY_HEADER = ["ts", "id", "min", "p500", "qty", "n"]
DAILY_HEADER = ["date", "id", "low", "min", "p500", "qty"]


def load_json(path, default):
    try:
        with open(path, encoding="utf-8-sig") as f:  # tolerate a BOM from Windows editors
            return json.load(f)
    except FileNotFoundError:
        return default


def save_json(path, obj, compact=True):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        if compact:
            json.dump(obj, f, ensure_ascii=False, separators=(",", ":"))
        else:
            json.dump(obj, f, ensure_ascii=False, indent=1)
        f.write("\n")


def summarize(auctions, tracked):
    """Per tracked item: min price, avg price for the cheapest 500, total qty, listing count."""
    by_item = defaultdict(list)
    for a in auctions:
        iid = a.get("item", {}).get("id")
        if iid in tracked and a.get("unit_price"):
            by_item[iid].append((a["unit_price"], a.get("quantity", 0)))
    out = {}
    for iid, lots in by_item.items():
        lots.sort()
        need, cost, got = BUY_QTY, 0, 0
        for price, q in lots:
            take = min(q, need)
            cost += take * price
            got += take
            need -= take
            if need <= 0:
                break
        out[iid] = {
            "min": lots[0][0],
            "p500": round(cost / got) if got else lots[0][0],
            "qty": sum(q for _, q in lots),
            "n": len(lots),
        }
    return out


def append_hourly(data_dir, ts, summary):
    day = datetime.fromtimestamp(ts, KST).strftime("%Y-%m-%d")
    path = os.path.join(data_dir, "hourly", f"{day}.csv")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    new = not os.path.exists(path)
    with open(path, "a", encoding="utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        if new:
            w.writerow(HOURLY_HEADER)
        for iid in sorted(summary):
            s = summary[iid]
            w.writerow([ts, iid, s["min"], s["p500"], s["qty"], s["n"]])
    return path


def build_daily(data_dir, today):
    """Average every finished day (KST) that is not yet in daily/YYYY-MM.csv."""
    hourly_dir = os.path.join(data_dir, "hourly")
    if not os.path.isdir(hourly_dir):
        return []
    days = sorted(f[:-4] for f in os.listdir(hourly_dir) if f.endswith(".csv") and f[:-4] < today)
    done_cache = {}
    written = []
    for day in days:
        month = day[:7]
        mpath = os.path.join(data_dir, "daily", f"{month}.csv")
        if month not in done_cache:
            done = set()
            if os.path.exists(mpath):
                with open(mpath, encoding="utf-8") as f:
                    done = {row["date"] for row in csv.DictReader(f)}
            done_cache[month] = done
        if day in done_cache[month]:
            continue
        acc = defaultdict(lambda: {"low": None, "min": [], "p500": [], "qty": []})
        with open(os.path.join(hourly_dir, f"{day}.csv"), encoding="utf-8") as f:
            for row in csv.DictReader(f):
                a = acc[int(row["id"])]
                mn = int(row["min"])
                a["low"] = mn if a["low"] is None else min(a["low"], mn)
                a["min"].append(mn)
                a["p500"].append(int(row["p500"]))
                a["qty"].append(int(row["qty"]))
        os.makedirs(os.path.dirname(mpath), exist_ok=True)
        new = not os.path.exists(mpath)
        with open(mpath, "a", encoding="utf-8", newline="") as f:
            w = csv.writer(f, lineterminator="\n")
            if new:
                w.writerow(DAILY_HEADER)
            for iid in sorted(acc):
                a = acc[iid]
                avg = lambda xs: round(sum(xs) / len(xs))
                w.writerow([day, iid, a["low"], avg(a["min"]), avg(a["p500"]), avg(a["qty"])])
        done_cache[month].add(day)
        written.append(day)
    return written


def update_meta(data_dir, tracked_ids, limit=40):
    """Fetch icon + official name for tracked items we have not seen yet."""
    import wowapi

    path = os.path.join(data_dir, "meta.json")
    meta = load_json(path, {})
    missing = [i for i in tracked_ids if str(i) not in meta][:limit]
    for iid in missing:
        entry = {}
        try:
            item = wowapi.fetch_item(iid)
            entry["name"] = wowapi.localized(item.get("name"))
            entry["quality"] = (item.get("quality") or {}).get("type")
        except Exception as e:  # noqa: BLE001 - one bad item must not stop collection
            print(f"  meta: item {iid} 실패: {e}")
            continue
        entry["icon"] = wowapi.fetch_icon(iid)
        meta[str(iid)] = entry
    if missing:
        save_json(path, meta, compact=False)
    return len(missing)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default="data")
    ap.add_argument("--items", default="items.json")
    ap.add_argument("--commodities-file", help="테스트용: API 대신 이 JSON 파일을 사용")
    args = ap.parse_args()

    items = load_json(args.items, {"items": []})["items"]
    tracked = {int(it["id"]) for it in items}
    print(f"추적 품목 {len(tracked)}개")

    if args.commodities_file:
        raw = load_json(args.commodities_file, {})
        auctions, ts = raw.get("auctions", []), int(raw.get("ts", datetime.now().timestamp()))
    else:
        import wowapi

        auctions, ts = wowapi.fetch_commodities()
    print(f"경매 {len(auctions):,}건, 스냅샷 {datetime.fromtimestamp(ts, KST):%Y-%m-%d %H:%M} KST")

    latest_path = os.path.join(args.data_dir, "latest.json")
    latest = load_json(latest_path, {})
    if latest.get("ts") == ts:
        print("새 스냅샷이 아닙니다 (이미 저장됨). 건너뜀.")
    else:
        summary = summarize(auctions, tracked)
        path = append_hourly(args.data_dir, ts, summary)
        print(f"{len(summary)}개 품목 기록 → {path}")
        runs = [t for t in latest.get("runs", []) if t > ts - 7 * 86400] + [ts]
        save_json(latest_path, {
            "ts": ts,
            "collected_at": int(datetime.now(timezone.utc).timestamp()),
            "runs": runs,
            "items": {str(i): [s["min"], s["p500"], s["qty"], s["n"]] for i, s in summary.items()},
        })

    today = datetime.fromtimestamp(ts, KST).strftime("%Y-%m-%d")
    written = build_daily(args.data_dir, today)
    if written:
        print(f"일별 요약 추가: {', '.join(written)}")

    if not args.commodities_file:
        n = update_meta(args.data_dir, sorted(tracked))
        if n:
            print(f"아이콘/이름 정보 {n}개 갱신")


if __name__ == "__main__":
    main()
