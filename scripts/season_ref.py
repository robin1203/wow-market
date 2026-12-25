"""Season-start reference for the addon (stays on this PC).

For every tracked item: the price in the first ~6 weeks of the last season, and that price ÷ the price in
the late-season month before now. Taken from the first of these that has enough data:

    source 4  market: Undermine Exchange daily prices for the KR region (median of each window)
    source 1  your own TSM trades (average you traded at, auction house only)
    source 2  the category's median multiplier (no early-season price of its own)
    source 3  the overall median multiplier

Writes Season.lua straight into the installed addon. The numbers come from private trades and from an API
that allows personal/research use only, so neither the data nor anything computed from it may go into this
repo, the data branch, the website or GitHub Actions. Do not hand Season.lua to others either.

    python scripts/season_ref.py --dry-run      # show the result and the comparison, write nothing
    python scripts/season_ref.py                # back up the old Season.lua and write the new one
    python scripts/season_ref.py --probe 237359 236761 243734   # request only these, check the unit
    python scripts/season_ref.py --no-market    # TSM trades only

API key: environment variable UNDERMINE_API_KEY, or %LOCALAPPDATA%/WowMarket/undermine_key.txt.
Without a key, or when the API fails, items without market data fall through to the sources below it.
API docs: https://undermine.exchange/api.html

What a market price means: "the price when the most units were listed that day". That is neither the day's
lowest nor its average price, and not the same measure as the usual price (평소가) shown elsewhere, which is
the 14-day median of the lowest listing.

Keep the windows in sync with SEASON_REF in assets/app.js (the website keeps using TSM trades only).
"""
import argparse
import csv
import glob
import gzip
import io
import json
import os
import re
import shutil
import statistics
import subprocess
import time
import urllib.error
import urllib.request
from datetime import date, datetime, timedelta, timezone

KST = timezone(timedelta(hours=9))
LABEL = "시즌 2"
PEAK = (datetime(2026, 8, 20, tzinfo=KST), datetime(2026, 10, 1, tzinfo=KST))   # season start, ~6 weeks
BASE = (datetime(2026, 11, 1, tzinfo=KST), datetime(2026, 12, 1, tzinfo=KST))   # late season (like now)
MIN_TRADES = 2
# Market data needs at least this share of a window's days. With half the days present, the median of the
# days we have always lies between the 25th and 75th percentile of the full window, whatever the missing
# days were; with fewer, a few odd days can decide the result.
MIN_DAY_SHARE = 0.5
MARKET, OWN, CATEGORY, OVERALL = 4, 1, 2, 3
SOURCE_NAME = {MARKET: "시장 시세", OWN: "내 거래", CATEGORY: "분류 중앙값", OVERALL: "전체 중앙값"}

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PAT = re.compile(r'\["r@[^"@]+@internalData@(csvSales|csvBuys)"\]\s*=\s*"((?:[^"\\]|\\.)*)"')

API = "https://api.undermine.exchange/v1/region/kr/commodities/{}/daily.json"
API_DELAY = 2.0      # seconds between requests; 3 points each, 3,000 points per hour
UNIT_MIN_ITEMS = 3
UNIT_MIN_PAIRS = 30
UNIT_TOLERANCE = 1.25  # API ÷ our copper price must be within this factor of 1


# ---- your TSM trades ---------------------------------------------------------------------------

def windows(paths, tracked):
    pf, pt = (d.timestamp() for d in PEAK)
    bf, bt = (d.timestamp() for d in BASE)
    acc = {}  # id -> {"p": [q, v, n], "b": [q, v, n]}
    for path in paths:
        text = open(path, encoding="utf-8", errors="replace").read()
        for m in PAT.finditer(text):
            lines = m.group(2).split("\\n")
            head = lines[0].split(",")
            for line in lines[1:]:
                d = dict(zip(head, line.split(",")))
                if d.get("source", "Auction") != "Auction":
                    continue
                im = re.match(r"i:(\d+)$", d.get("itemString", ""))
                if not im or int(im.group(1)) not in tracked:
                    continue
                try:
                    t, q, p = int(d["time"]), int(d["quantity"]), int(d["price"])
                except (KeyError, ValueError):
                    continue
                w = "p" if pf <= t < pt else "b" if bf <= t < bt else None
                if w and q > 0 and p > 0:
                    a = acc.setdefault(int(im.group(1)), {"p": [0, 0, 0], "b": [0, 0, 0]})[w]
                    a[0] += q
                    a[1] += q * p
                    a[2] += 1
    return acc


def own_refs(acc):
    """{id: (multiplier, early-season copper price)} for items traded often enough in both windows."""
    out = {}
    for iid, a in acc.items():
        p, b = a["p"], a["b"]
        if p[2] >= MIN_TRADES and b[2] >= MIN_TRADES:
            out[iid] = ((p[1] / p[0]) / (b[1] / b[0]), round(p[1] / p[0]))
    return out


# ---- market prices -----------------------------------------------------------------------------

def window_prices(daily, window):
    """Prices of the days inside [start, end) that had something listed (one per day)."""
    lo, hi = window[0].date().isoformat(), window[1].date().isoformat()
    days = {d["day"]: d["price"] for d in daily
            if lo <= d["day"] < hi and d.get("price", 0) > 0 and d.get("quantity", 0) > 0}
    return list(days.values())


def min_days(window):
    n = (window[1] - window[0]).days
    return -int(-n * MIN_DAY_SHARE // 1)  # round up


def market_ref(daily):
    """(multiplier, early-season copper price), or None when either window has too few days."""
    p, b = window_prices(daily, PEAK), window_prices(daily, BASE)
    if len(p) < min_days(PEAK) or len(b) < min_days(BASE):
        return None
    peak = statistics.median(p)
    return peak / statistics.median(b), round(peak)


def choose(items, market, own):
    """{id: (multiplier, source, price or None)}: market -> own trades -> category -> overall median."""
    direct = {}
    for it in items:
        iid = it["id"]
        if iid in market:
            direct[iid] = (market[iid][0], MARKET, market[iid][1])
        elif iid in own:
            direct[iid] = (own[iid][0], OWN, own[iid][1])
    by_cat = {}
    for it in items:
        if it["id"] in direct:
            by_cat.setdefault(it["category"], []).append(direct[it["id"]][0])
    cat = {c: statistics.median_low(v) for c, v in by_cat.items()}
    overall = statistics.median_low([d[0] for d in direct.values()]) if direct else None
    out = {}
    for it in items:
        iid = it["id"]
        if iid in direct:
            out[iid] = direct[iid]
        elif it["category"] in cat:
            out[iid] = (cat[it["category"]], CATEGORY, None)
        elif overall is not None:
            out[iid] = (overall, OVERALL, None)
    return out


class ApiStop(Exception):
    """The API refused or failed: make no further requests in this run."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # never carry the key to another address
        return None


def store_dir():
    base = os.environ.get("LOCALAPPDATA")
    if not base:
        raise SystemExit("LOCALAPPDATA 환경 변수가 없습니다.")
    return os.path.join(base, "WowMarket")


def read_key():
    """The API key, or None. Never print it, not even in part."""
    key = os.environ.get("UNDERMINE_API_KEY", "").strip()
    if not key:
        try:
            with open(os.path.join(store_dir(), "undermine_key.txt"), encoding="utf-8-sig") as f:
                key = f.read().strip()
        except (OSError, UnicodeDecodeError):
            return None
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        if key:
            print("API 키 형식이 이상합니다 (공백이나 줄바꿈 없이 키만 한 줄로 저장하세요).")
        return None
    return key


def valid_payload(data, iid):
    try:
        return (data["request"]["itemId"] == iid and data["request"]["region"] == "kr"
                and all(isinstance(d["day"], str) and isinstance(d["price"], (int, float))
                        and isinstance(d["quantity"], int) for d in data["result"]["daily"]))
    except (KeyError, TypeError):
        return False


def fetch_daily(iid, key):
    req = urllib.request.Request(API.format(iid), headers={
        "Authorization": "ApiKey " + key, "Accept-Encoding": "gzip", "User-Agent": "season-ref/1.0"})
    problem = None
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=30) as res:
            body = res.read()
            if res.headers.get("Content-Encoding", "").lower() == "gzip":
                body = gzip.decompress(body)
        data = json.loads(body)
    except urllib.error.HTTPError as e:
        if e.code == 404:  # not known as a commodity: no market data for this item
            return {"request": {"region": "kr", "itemId": iid}, "result": {"daily": []}}
        problem = {401: "인증 오류 (HTTP 401)", 403: "인증 오류 (HTTP 403)",
                   429: "사용량 한도 초과 (HTTP 429)"}.get(e.code, f"HTTP {e.code}")
    except (OSError, EOFError, ValueError) as e:
        problem = f"연결 또는 응답 오류 ({type(e).__name__})"
    if problem:  # raised outside the handler so no request details hang on to the message
        raise ApiStop(problem)
    if not valid_payload(data, iid):
        raise ApiStop("응답 형식이 문서와 다릅니다")
    return data


def cache_path(iid):
    return os.path.join(store_dir(), "undermine", f"kr-{iid}.json")


def read_cache(iid):
    try:
        with open(cache_path(iid), encoding="utf-8") as f:
            c = json.load(f)
    except (OSError, ValueError):
        return None
    # past windows do not change, so a copy taken after they ended stays good for ever
    if not valid_payload(c.get("data"), iid) or c.get("fetched", 0) < BASE[1].timestamp():
        return None
    return c["data"]


def write_cache(iid, data):
    path = cache_path(iid)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump({"fetched": int(time.time()), "data": data}, f)
    os.replace(path + ".tmp", path)


def load_market(ids):
    """{id: daily rows}. Cached items are never requested again; the first error ends all requests."""
    out, missing = {}, []
    for iid in ids:
        data = read_cache(iid)
        if data is None:
            missing.append(iid)
        else:
            out[iid] = data["result"]["daily"]
    print(f"시장 시세: 저장해 둔 품목 {len(out)}개, 새로 요청할 품목 {len(missing)}개")
    if not missing:
        return out
    key = read_key()
    if not key:
        print("  API 키가 없어 요청하지 않습니다.")
        return out
    for n, iid in enumerate(missing):
        if n:
            time.sleep(API_DELAY)
        try:
            data = fetch_daily(iid, key)
        except ApiStop as e:
            print(f"  요청 중단: {e}. {n}개를 받았고 나머지 {len(missing) - n}개는 다음 우선순위로 넘깁니다.")
            break
        write_cache(iid, data)
        out[iid] = data["result"]["daily"]
    return out


# ---- unit check against our own collector (data branch, copper) ----------------------------------

def git_show(path):
    r = subprocess.run(["git", "-C", ROOT, "show", f"origin/data:{path}"], capture_output=True)
    return r.stdout.decode("utf-8") if r.returncode == 0 else None


def our_daily():
    """{(id, day): average lowest price} from daily/*.csv."""
    out = {}
    d = BASE[0].date()
    while d <= date.today():
        text = git_show(f"daily/{d:%Y-%m}.csv")
        for row in csv.DictReader(io.StringIO(text or "")):
            if row["min"]:
                out[int(row["id"]), row["date"]] = float(row["min"])
        d = (d.replace(day=1) + timedelta(days=32)).replace(day=1)
    return out


def our_snapshots(days):
    """[(ts, id, lowest price, quantity)] from hourly/*.csv."""
    out = []
    for day in days:
        for row in csv.DictReader(io.StringIO(git_show(f"hourly/{day}.csv") or "")):
            if row["min"] and row["qty"]:
                out.append((int(row["ts"]), int(row["id"]), float(row["min"]), int(row["qty"])))
    return out


def at_max_quantity(snapshots, tz):
    """{(id, day): lowest price at the snapshot with the most units}: the API's own definition."""
    best = {}
    for ts, iid, price, qty in snapshots:
        k = iid, datetime.fromtimestamp(ts, tz).date().isoformat()
        if k not in best or qty > best[k][1]:
            best[k] = price, qty
    return {k: v[0] for k, v in best.items()}


def price_ratios(market, ours, skip_days=()):
    """API price ÷ our price for every item and day both have."""
    return [d["price"] / ours[iid, d["day"]] for iid, daily in market.items() for d in daily
            if d["quantity"] > 0 and d["price"] > 0 and d["day"] not in skip_days and ours.get((iid, d["day"]))]


def unit_verdict(ratios, n_items):
    """True = copper, False = some other unit, None = not enough data to tell."""
    if n_items < UNIT_MIN_ITEMS or len(ratios) < UNIT_MIN_PAIRS:
        return None
    return 1 / UNIT_TOLERANCE <= statistics.median(ratios) <= UNIT_TOLERANCE


def check_unit(market):
    ours = our_daily()
    days = sorted({day for _, day in ours})
    if not days:
        print("단위 확인: origin/data 에 비교할 기록이 없습니다. git fetch origin data 후 다시 실행하세요.")
        return None
    snaps = our_snapshots(days)
    # the first and last day are cut off in at least one time zone
    edge = (days[0], days[-1])
    tests = [("일별 CSV 최저가 평균", ours, ()),
             ("수량 최대 시점 최저가, 한국 날짜", at_max_quantity(snaps, KST), edge),
             ("수량 최대 시점 최저가, UTC 날짜", at_max_quantity(snaps, timezone.utc), edge)]
    print(f"단위 확인 ({days[0]}~{days[-1]}, 우리 기록은 코퍼):")
    verdicts = []
    for name, ref, skip in tests:
        r = price_ratios(market, ref, skip)
        n = sum(1 for iid in market if price_ratios({iid: market[iid]}, ref, skip))
        verdicts.append(unit_verdict(r, n))
        if r:
            off = [abs(x - 1) * 100 for x in r]
            same = sum(1 for x in off if x < 0.5) / len(off) * 100
            print(f"  {name}: 품목 {n}개 {len(r)}쌍, API÷우리 중앙값 {statistics.median(r):.4f}, "
                  f"차이 중앙값 {statistics.median(off):.1f}%, 0.5% 안 {same:.0f}%")
        else:
            print(f"  {name}: 겹치는 날짜 없음")
    if False in verdicts:
        return False
    return None if None in verdicts else True


# ---- output ------------------------------------------------------------------------------------

def season_lua(refs, made):
    lines = [
        "-- generated by scripts/season_ref.py on this PC; not part of the repo, do not share",
        "-- [itemID] = { multiplier, source, early-season price in copper }",
        "-- source: 1 = your trades (price = what you traded at early last season), 2 = category median multiplier,",
        "-- 3 = overall median multiplier, 4 = market (price = median of the daily prices early last season)",
        "WowMarketSeason = {",
        f'  label = "{LABEL}", made = {made},',
        f'  peak = "{PEAK[0]:%m/%d}~{PEAK[1] - timedelta(days=1):%m/%d}", base = "{BASE[0]:%m월}",',
        "  items = {",
    ]
    for iid, (ratio, src, price) in refs.items():
        lines.append(f"    [{iid}] = {{ {ratio:.3f}, {src}{f', {price}' if price else ''} }},")
    return "\n".join(lines + ["  },", "}", ""])


def parse_season_lua(text):
    return {int(m[1]): (float(m[2]), int(m[3]), int(m[4]) if m[4] else None)
            for m in re.finditer(r"\[(\d+)\] = \{ ([\d.]+), (\d)(?:, (\d+))? \}", text)}


def estimate(ref, usual):
    """The addon's season-start guess: the early-season price itself, else usual price × multiplier."""
    if ref is None:
        return None
    return ref[2] or (usual * ref[0] if usual else None)


def usual_prices():
    """{id: usual price} (14-day median of the lowest listing), as the addon has it."""
    sig = json.loads(git_show("signals.json") or "{}")
    return {int(i): s["bands"]["min"]["med"] for i, s in sig.get("items", {}).items()
            if s.get("bands", {}).get("min")}


def gold(c):
    return "-" if c is None else f"{c / 10000:,.1f}g"


def compare(items, old, new, usual, own, market_rows, top):
    rows = []
    for it in items:
        iid = it["id"]
        a, b = estimate(old.get(iid), usual.get(iid)), estimate(new.get(iid), usual.get(iid))
        if a and b:
            rows.append((abs(b / a - 1) if b > a else abs(a / b - 1), it, a, b))
    rows.sort(key=lambda r: -r[0])
    print(f"\n기존 Season.lua와 비교 ({len(rows)}개, 차이가 큰 {min(top, len(rows))}개):")
    for _, it, a, b in rows[:top]:
        iid = it["id"]
        o, n = old[iid], new[iid]
        print(f"  {it['name']} R{it.get('rank') or '-'} [{it['category']}] {iid}: {gold(a)} ({SOURCE_NAME[o[1]]}) → "
              f"{gold(b)} ({SOURCE_NAME[n[1]]}), {(b / a - 1) * 100:+.0f}% · 배수 {o[0]:.2f} → {n[0]:.2f} · "
              f"평소가 {gold(usual.get(iid))}")
        daily = market_rows.get(iid)
        if daily:
            p, q = window_prices(daily, PEAK), window_prices(daily, BASE)
            if p and q:
                print(f"      시장: 시즌 초 {len(p)}일 {gold(min(p))}~{gold(max(p))} 중앙 {gold(statistics.median(p))}"
                      f" / 11월 {len(q)}일 중앙 {gold(statistics.median(q))}")
        if iid in own:
            print(f"      내 거래: 시즌 초 평균 {gold(own[iid][1])}, 배수 {own[iid][0]:.2f}")
    if rows:
        d = [abs(b / a - 1) * 100 for _, _, a, b in rows]
        print(f"  전체 차이 중앙값 {statistics.median(d):.0f}%, 20% 넘게 바뀐 품목 {sum(x > 20 for x in d)}개")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tsm", action="append", help="TradeSkillMaster.lua (default: every account's)")
    ap.add_argument("--wow", default=r"C:\Program Files (x86)\World of Warcraft\_retail_")
    ap.add_argument("--dry-run", action="store_true", help="show the result, do not write Season.lua")
    ap.add_argument("--no-market", action="store_true", help="skip market prices (TSM trades only)")
    ap.add_argument("--probe", type=int, nargs="+", metavar="ID", help="request only these items and check the unit")
    ap.add_argument("--top", type=int, default=10, help="how many of the largest changes to list")
    args = ap.parse_args()
    items = json.load(open(os.path.join(ROOT, "items.json"), encoding="utf-8-sig"))["items"]
    tracked = {it["id"]: it for it in items}

    if args.probe:
        rows = load_market(args.probe)
        for iid, daily in rows.items():
            print(f"  {iid} {tracked.get(iid, {}).get('name', '?')}: {len(daily)}일"
                  + (f" ({daily[0]['day']}~{daily[-1]['day']}), 시즌 초 {len(window_prices(daily, PEAK))}일,"
                     f" 11월 {len(window_prices(daily, BASE))}일, 마지막 {daily[-1]}" if daily else ""))
        verdict = check_unit(rows)
        print("결과:", {True: "코퍼로 확인", False: "코퍼가 아님", None: "판단할 자료 부족"}[verdict])
        return

    paths = args.tsm or glob.glob(os.path.join(args.wow, "WTF", "Account", "*", "SavedVariables", "TradeSkillMaster.lua"))
    own = own_refs(windows(paths, tracked))
    if not paths:
        print("TradeSkillMaster.lua 를 찾지 못했습니다. --tsm 으로 지정할 수 있습니다.")

    rows = {} if args.no_market else load_market([it["id"] for it in items])
    if 0 < len(rows) < UNIT_MIN_ITEMS:
        print("받은 품목이 너무 적어 단위를 확인할 수 없으므로 시장 시세를 쓰지 않습니다.")
        rows = {}
    if rows and check_unit(rows) is not True:
        raise SystemExit("시장 시세의 단위가 코퍼인지 확인하지 못해 멈춥니다. Season.lua는 그대로입니다. "
                         "(--no-market 으로 TSM 거래만 쓸 수 있습니다)")
    market = {iid: r for iid, daily in rows.items() if (r := market_ref(daily))}
    if rows:
        few = [iid for iid in rows if iid not in market]
        print(f"기록 부족(시즌 초 {min_days(PEAK)}일, 11월 {min_days(BASE)}일 미만)으로 시장 시세를 쓰지 않는 품목 {len(few)}개"
              + "".join(f"\n  {tracked[i]['name']} {i}: 시즌 초 {len(window_prices(rows[i], PEAK))}일, "
                        f"11월 {len(window_prices(rows[i], BASE))}일" for i in few))

    refs = choose(items, market, own)
    if not refs:
        raise SystemExit("시장 시세도 내 거래도 없어 만들 값이 없습니다. Season.lua는 그대로입니다.")
    print("\n품목 {}개: ".format(len(refs)) + ", ".join(
        f"{SOURCE_NAME[s]} {sum(r[1] == s for r in refs.values())}개" for s in (MARKET, OWN, CATEGORY, OVERALL)))

    dest = os.path.join(args.wow, "Interface", "AddOns", "WowMarket", "Season.lua")
    old_text = open(dest, encoding="utf-8").read() if os.path.isfile(dest) else ""
    old = parse_season_lua(old_text)
    if old:
        compare(items, old, refs, usual_prices(), own, rows, args.top)
    if args.dry_run:
        print("\n--dry-run: Season.lua를 쓰지 않았습니다.")
        return

    if not os.path.isdir(os.path.dirname(dest)):
        raise SystemExit(f"애드온 폴더가 없습니다: {os.path.dirname(dest)}")
    if old:
        backup = os.path.join(store_dir(), "backup", f"Season-{datetime.now():%Y%m%d-%H%M%S}.lua")
        os.makedirs(os.path.dirname(backup), exist_ok=True)
        shutil.copy2(dest, backup)
        print(f"\n백업: {backup}")
    with open(dest, "w", encoding="utf-8", newline="\n") as f:
        f.write(season_lua(refs, int(time.time())))
    print(f"저장: {dest}")


if __name__ == "__main__":
    main()
