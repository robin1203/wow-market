"""Collect one commodity-auction snapshot for the tracked items.

Writes into the data directory (the `data` branch in GitHub):
  hourly/YYYY-MM-DD.csv   one row per item per snapshot (KST date), columns = HOURLY_HEADER
  daily/YYYY-MM.csv       one row per item per finished day, columns = DAILY_HEADER
  latest.json             latest snapshot + recent snapshot times
  meta.json               item icons / names fetched from the API

And outside the data branch (kept between runs by the Actions cache):
  --state-file            the previous snapshot's order book for tracked items, used to
                          estimate how many units sold / were newly listed between snapshots

Prices are in copper (1g = 10000c).

Columns
  min        cheapest unit price
  p100..p5000  average unit price when buying the cheapest N units (blank if fewer than N listed;
             p500 falls back to "everything listed" for backwards compatibility)
  mv         market value: robust average of the cheapest 15-30% of supply (similar idea to TSM)
  qty / n    total units listed / number of listings
  w5 / w10   units listed within +5% / +10% of the cheapest price ("the wall")
  sold       estimated units bought since the previous snapshot (see estimate_flow)
  add        units in listings that are new since the previous snapshot
  gone       units in listings that disappeared (sold + cancelled + expired)
"""
import argparse
import csv
import gzip
import json
import math
import os
import sys
from collections import defaultdict
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

KST = timezone(timedelta(hours=9))
DEPTHS = (100, 500, 1000, 5000)
HOURLY_HEADER = ["ts", "id", "min", "p500", "qty", "n",
                 "mv", "p100", "p1000", "p5000", "w5", "w10", "sold", "add", "gone"]
DAILY_HEADER = ["date", "id", "low", "high", "min", "p500", "mv", "qty", "w5",
                "sold", "add", "snaps", "flow_snaps"]
# A previous book older than this is not compared (too many expiries / relists in between).
MAX_FLOW_GAP = 6 * 3600


# ---------------------------------------------------------------- io helpers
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


def load_state(path):
    if not path or not os.path.exists(path):
        return None
    try:
        with gzip.open(path, "rt", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save_state(path, ts, books):
    if not path:
        return
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    data = {"ts": ts, "books": {str(i): {str(a): [p, q] for a, (p, q) in b.items()} for i, b in books.items()}}
    with gzip.open(path, "wt", encoding="utf-8") as f:
        json.dump(data, f, separators=(",", ":"))


def ensure_header(path, header):
    """Rewrite an existing CSV with a newer header (old rows get blank new columns)."""
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8") as f:
        first = f.readline().strip().split(",")
    if first == header:
        return
    with open(path, encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    with open(path, "w", encoding="utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        for r in rows:
            w.writerow([r.get(h, "") or "" for h in header])


def append_rows(path, header, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    ensure_header(path, header)
    new = not os.path.exists(path)
    with open(path, "a", encoding="utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        if new:
            w.writerow(header)
        for r in rows:
            w.writerow(["" if r.get(h) is None else r.get(h) for h in header])


# ---------------------------------------------------------------- metrics
def group_books(auctions, tracked):
    """{item_id: {auction_id: (unit_price, quantity)}} for tracked items."""
    books = defaultdict(dict)
    for a in auctions:
        iid = a.get("item", {}).get("id")
        price = a.get("unit_price")
        if iid in tracked and price:
            books[iid][a.get("id")] = (price, a.get("quantity", 0))
    return books


def depth_price(lots, n):
    """Average unit price for buying the cheapest n units, or None if fewer are listed."""
    need, cost = n, 0
    for price, q in lots:
        take = min(q, need)
        cost += take * price
        need -= take
        if need <= 0:
            return round(cost / n)
    return None


def market_value(lots):
    """Robust 'typical cheap price': cheapest 15-30% of supply, stop at a >20% price jump,
    drop points beyond 1.5 standard deviations, quantity-weighted mean of the rest."""
    total = sum(q for _, q in lots)
    if total <= 0:
        return None
    lo, hi = math.ceil(total * 0.15), math.floor(total * 0.30)
    picked, cum, prev = [], 0, None
    for price, q in lots:
        if cum >= lo and (cum >= hi or (prev is not None and price > prev * 1.2)):
            break
        picked.append((price, q))
        cum += q
        prev = price
    w = sum(q for _, q in picked)
    mean = sum(p * q for p, q in picked) / w
    sd = math.sqrt(sum(q * (p - mean) ** 2 for p, q in picked) / w)
    kept = [(p, q) for p, q in picked if abs(p - mean) <= 1.5 * sd] or picked
    return round(sum(p * q for p, q in kept) / sum(q for _, q in kept))


def summarize_book(book):
    lots = sorted(book.values())
    mn = lots[0][0]
    qty = sum(q for _, q in lots)
    s = {
        "min": mn,
        "qty": qty,
        "n": len(lots),
        "mv": market_value(lots),
        "w5": sum(q for p, q in lots if p <= mn * 1.05),
        "w10": sum(q for p, q in lots if p <= mn * 1.10),
    }
    for d in DEPTHS:
        s[f"p{d}"] = depth_price(lots, d)
    if s["p500"] is None:  # thin market: average of everything listed
        s["p500"] = round(sum(p * q for p, q in lots) / qty) if qty else mn
    return s


def estimate_flow(prev, cur):
    """Estimate units bought between two snapshots of one item's listings.

    Commodity buyers always take the cheapest listings first, so:
      - a listing whose quantity went down was partly bought            -> sold
      - a listing that vanished while priced at/below today's cheapest
        price was almost certainly bought (nobody cancels the best price) -> sold
      - a listing that vanished while priced above today's cheapest
        was most likely cancelled (undercut) or expired                 -> not counted
    """
    cur_min = min((p for p, _ in cur.values()), default=math.inf)
    sold = gone = add = 0
    for aid, (p, q) in prev.items():
        now = cur.get(aid)
        if now is None:
            gone += q
            if p <= cur_min:
                sold += q
        elif now[1] < q:
            sold += q - now[1]
    for aid, (p, q) in cur.items():
        if aid not in prev:
            add += q
    return sold, add, gone


def summarize(auctions, tracked, prev_books=None):
    """Per tracked item summary. prev_books (same shape as group_books) enables sold/add/gone."""
    books = group_books(auctions, tracked)
    out = {}
    for iid, book in books.items():
        s = summarize_book(book)
        if prev_books is not None:
            prev = prev_books.get(iid)
            if prev is not None:
                s["sold"], s["add"], s["gone"] = estimate_flow(prev, book)
        out[iid] = s
    if prev_books is not None:
        # tracked item that sold out completely since last time
        for iid, prev in prev_books.items():
            if iid in tracked and iid not in out and prev:
                sold, _, gone = estimate_flow(prev, {})
                out[iid] = {"min": None, "qty": 0, "n": 0, "sold": sold, "add": 0, "gone": gone}
    return out, books


# ---------------------------------------------------------------- files
def append_hourly(data_dir, ts, summary):
    day = datetime.fromtimestamp(ts, KST).strftime("%Y-%m-%d")
    path = os.path.join(data_dir, "hourly", f"{day}.csv")
    rows = []
    for iid in sorted(summary):
        s = summary[iid]
        if s.get("min") is None:  # nothing listed: no price row (the site shows a gap)
            continue
        rows.append({"ts": ts, "id": iid, **s})
    append_rows(path, HOURLY_HEADER, rows)
    return path


def _num(v):
    return int(v) if v not in (None, "") else None


def build_daily(data_dir, today):
    """Summarize every finished day (KST) that is not yet in daily/YYYY-MM.csv."""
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
        acc = defaultdict(lambda: defaultdict(list))
        with open(os.path.join(hourly_dir, f"{day}.csv"), encoding="utf-8") as f:
            for row in csv.DictReader(f):
                a = acc[int(row["id"])]
                for k in ("min", "p500", "mv", "qty", "w5", "sold", "add"):
                    v = _num(row.get(k))
                    if v is not None:
                        a[k].append(v)
        avg = lambda xs: round(sum(xs) / len(xs)) if xs else None  # noqa: E731
        rows = []
        for iid in sorted(acc):
            a = acc[iid]
            if not a["min"]:
                continue
            rows.append({
                "date": day, "id": iid,
                "low": min(a["min"]), "high": max(a["min"]),
                "min": avg(a["min"]), "p500": avg(a["p500"]), "mv": avg(a["mv"]),
                "qty": avg(a["qty"]), "w5": avg(a["w5"]),
                "sold": sum(a["sold"]) if a["sold"] else None,
                "add": sum(a["add"]) if a["add"] else None,
                "snaps": len(a["min"]), "flow_snaps": len(a["sold"]),
            })
        append_rows(mpath, DAILY_HEADER, rows)
        done_cache[month].add(day)
        written.append(day)
    return written


SIGNAL_KEYS = ("min", "p500", "p1000", "p5000")
SIGNAL_WINDOW_DAYS = 14
TREND_LONG_DAYS = 28
MIN_SIGNAL_SNAPS = 48  # ~2 days of hourly snapshots before percentiles mean anything


def percentile(sorted_vals, q):
    """Linear-interpolated percentile of an already sorted list."""
    if not sorted_vals:
        return None
    pos = (len(sorted_vals) - 1) * q
    lo = math.floor(pos)
    hi = min(lo + 1, len(sorted_vals) - 1)
    return round(sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (pos - lo))


def build_signals(data_dir, now_ts):
    """Price bands per item and purchase size, shared by the site and an in-game addon.

    For each price measure (min and the cost of buying 500/1000/5000 units) over the last
    14 days: the 10/25/75/90th percentiles, plus the usual price `med` = the lower of the 14-day and
    28-day medians, so that a price spike of a week or so does not pass for the usual price. The buy
    thresholds are derived from these in the site so the rules can change without re-collecting.
    Trend = 7-day median / 28-day median of p500 (below 1 = prices drifting down).
    """
    hourly_dir = os.path.join(data_dir, "hourly")
    if not os.path.isdir(hourly_dir):
        return None
    since_long = now_ts - TREND_LONG_DAYS * 86400
    since_win = now_ts - SIGNAL_WINDOW_DAYS * 86400
    since_7 = now_ts - 7 * 86400
    first_day = datetime.fromtimestamp(since_long, KST).strftime("%Y-%m-%d")
    series = defaultdict(lambda: defaultdict(list))  # id -> key -> [(ts, value)]
    flow = defaultdict(lambda: [0, 0])  # id -> [sold units, seconds covered] over 7 days
    last_ts = {}
    for name in sorted(os.listdir(hourly_dir)):
        if not name.endswith(".csv") or name[:-4] < first_day:
            continue
        with open(os.path.join(hourly_dir, name), encoding="utf-8") as f:
            for row in csv.DictReader(f):
                ts, iid = int(row["ts"]), int(row["id"])
                if ts < since_long or ts > now_ts:
                    continue
                for k in SIGNAL_KEYS:
                    v = _num(row.get(k))
                    if v is not None:
                        series[iid][k].append((ts, v))
                sold = _num(row.get("sold"))
                if ts >= since_7 and sold is not None and iid in last_ts:
                    flow[iid][0] += sold
                    flow[iid][1] += ts - last_ts[iid]
                last_ts[iid] = ts
    items = {}
    for iid, by_key in series.items():
        entry = {"bands": {}}
        for k, pts in by_key.items():
            win = sorted(v for t, v in pts if t >= since_win)
            if len(win) < MIN_SIGNAL_SNAPS:
                continue
            usual = min(percentile(win, 0.50), percentile(sorted(v for _, v in pts), 0.50))
            entry["bands"][k] = {
                "p10": percentile(win, 0.10), "p25": percentile(win, 0.25),
                "med": usual,
                "p75": percentile(win, 0.75), "p90": percentile(win, 0.90),
                "n": len(win),
            }
        p500 = by_key.get("p500", [])
        recent = sorted(v for t, v in p500 if t >= since_7)
        longer = sorted(v for t, v in p500)
        span_days = (p500[-1][0] - p500[0][0]) / 86400 if len(p500) > 1 else 0
        if recent and longer and span_days >= 10:
            entry["trend"] = round(percentile(recent, 0.5) / percentile(longer, 0.5), 3)
        sold, secs = flow[iid]
        if secs >= 12 * 3600:
            entry["sold_day"] = round(sold / secs * 86400)
        if entry["bands"]:
            items[str(iid)] = entry
    return {"ts": now_ts, "window_days": SIGNAL_WINDOW_DAYS, "items": items}


def _lua_str(s):
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def write_addon_data(data_dir, items, signals, latest):
    """addon/WowMarketData.lua: the in-game addon's copy of names, price bands and latest prices.

    An addon cannot download anything itself, so a small local script copies this file into
    Interface/AddOns/WowMarket/Data.lua (see addon/update-data.ps1)."""
    fields = latest.get("fields") or ["min", "p500", "qty", "n"]
    lines = [
        "-- generated by scripts/collect.py; do not edit",
        "WowMarketData = {",
        f"  ts = {int(latest.get('ts') or 0)},",
        f"  window = {int((signals or {}).get('window_days') or SIGNAL_WINDOW_DAYS)},",
        "  items = {",
    ]
    sig_items = (signals or {}).get("items", {})
    for it in items:
        iid = int(it["id"])
        parts = [f"n={_lua_str(it.get('name', ''))}", f"c={_lua_str(it.get('category', ''))}"]
        if it.get("rank"):
            parts.append(f"r={int(it['rank'])}")
        sg = sig_items.get(str(iid), {})
        if sg.get("trend") is not None:
            parts.append(f"t={sg['trend']}")
        if sg.get("sold_day") is not None:
            parts.append(f"sd={int(sg['sold_day'])}")
        bands = []
        for k, b in sg.get("bands", {}).items():
            bands.append(f"{k}={{{b['p10']},{b['p25']},{b['med']},{b['p75']},{b['p90']}}}")
        if bands:
            parts.append("b={" + ",".join(bands) + "}")
        row = (latest.get("items") or {}).get(str(iid))
        if row:
            cur = dict(zip(fields, row))
            vals = [f"{k}={int(cur[k])}" for k in ("min", "p500", "p1000", "p5000", "qty") if cur.get(k) is not None]
            parts.append("cur={" + ",".join(vals) + "}")
        lines.append(f"    [{iid}]={{{','.join(parts)}}},")
    lines += ["  },", "}", ""]
    path = os.path.join(data_dir, "addon", "WowMarketData.lua")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))
    return path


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


# ---------------------------------------------------------------- main
LATEST_FIELDS = ["min", "p500", "qty", "n", "mv", "p100", "p1000", "p5000", "w5", "w10", "sold", "add", "gone"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default="data")
    ap.add_argument("--items", default="items.json")
    ap.add_argument("--state-file", default=".state/book.json.gz",
                    help="이전 스냅샷 호가 저장 위치 (판매량 추정용, 저장소에는 올리지 않음)")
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
    is_new = latest.get("ts") != ts
    if not is_new:
        print("새 스냅샷이 아닙니다 (이미 저장됨). 건너뜀.")
    else:
        state = load_state(args.state_file)
        prev_books = None
        if state and 0 < ts - state.get("ts", 0) <= MAX_FLOW_GAP:
            prev_books = {int(i): {int(a): tuple(v) for a, v in b.items()}
                          for i, b in state.get("books", {}).items()}
            print(f"이전 스냅샷({(ts - state['ts']) // 60}분 전)과 비교해 판매량 추정")
        elif state:
            print("이전 스냅샷이 너무 오래됐거나 없어서 이번에는 판매량을 추정하지 않습니다.")
        else:
            print("이전 스냅샷 기록이 없습니다 (첫 실행). 다음 실행부터 판매량을 추정합니다.")

        summary, books = summarize(auctions, tracked, prev_books)
        path = append_hourly(args.data_dir, ts, summary)
        print(f"{sum(1 for s in summary.values() if s.get('min'))}개 품목 기록 → {path}")
        runs = [t for t in latest.get("runs", []) if t > ts - 7 * 86400] + [ts]
        save_json(latest_path, {
            "ts": ts,
            "collected_at": int(datetime.now(timezone.utc).timestamp()),
            "runs": runs,
            "fields": LATEST_FIELDS,
            "items": {str(i): [s.get(k) for k in LATEST_FIELDS]
                      for i, s in summary.items() if s.get("min") is not None},
        })
        save_state(args.state_file, ts, books)

    today = datetime.fromtimestamp(ts, KST).strftime("%Y-%m-%d")
    written = build_daily(args.data_dir, today)
    if written:
        print(f"일별 요약 추가: {', '.join(written)}")

    signals = build_signals(args.data_dir, ts)
    if signals is not None:
        save_json(os.path.join(args.data_dir, "signals.json"), signals)
        print(f"매수 기준 계산: {len(signals['items'])}개 품목")
    write_addon_data(args.data_dir, items, signals, load_json(latest_path, {}))
    if is_new and signals is not None:
        import alerts

        alerts.run(args.data_dir, items, signals, load_json(latest_path, {}))

    if not args.commodities_file:
        n = update_meta(args.data_dir, sorted(tracked))
        if n:
            print(f"아이콘/이름 정보 {n}개 갱신")


if __name__ == "__main__":
    main()
