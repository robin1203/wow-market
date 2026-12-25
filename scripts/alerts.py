"""Discord alert when items newly enter the buy zone.

Grades prices like the site (assets/app.js signalFor) and the addon (Core.lua judgeBuy), with
usual = median * min(1, 7d/28d trend):
  매수      price <= usual * 0.95 / 1.10
  적극 매수  price <= usual * 0.95 / 1.20
When to notify is a separate choice, so that alerts stay rare:
  strong = 매수 or better, and also among the cheapest 10% of the last 14 days
  buy    = any 매수

Environment (all optional; without DISCORD_WEBHOOK_URL nothing is sent):
  DISCORD_WEBHOOK_URL   Discord channel webhook
  ALERT_SIZE            min | p500 | p1000 | p5000      (default p1000)
  ALERT_LEVELS          comma list of strong,buy        (default strong)
State (which items were already announced) lives in alerts.json on the data branch.
"""
import json
import os
import urllib.request

AH_CUT = 0.05
BUY_NET = 0.10
STRONG_NET = 0.20
SIZE_LABEL = {"min": "최저가", "p500": "500개 평균", "p1000": "1,000개 평균", "p5000": "5,000개 평균"}
GRADE_LABEL = {"strong": "🟢 적극 매수", "buy": "🟩 매수"}


def classify(band, price, trend):
    """(alert level, 적극 매수 cap, 매수 cap)"""
    adj = min(1, trend) if trend is not None else 1
    net = band["med"] * adj * (1 - AH_CUT)
    strong, buy = net / (1 + STRONG_NET), net / (1 + BUY_NET)
    if price <= min(band["p10"] * adj, buy):
        key = "strong"
    elif price <= buy:
        key = "buy"
    elif price <= band["p75"]:
        key = "hold"
    elif price >= band["p90"]:
        key = "sell"
    else:
        key = "high"
    return key, round(strong), round(buy)


def gold(c):
    g = c / 10000
    if g >= 1000:
        return f"{g:,.0f}g"
    if g >= 100:
        return f"{g:.1f}g"
    if g >= 1:
        return f"{g:.2f}g"
    return f"{c / 100:.0f}s"


def build_alerts(items, signals, latest, prev_state, size="p1000", levels=("strong",)):
    """Returns (list of alert dicts for items that newly entered `levels`, new state)."""
    fields = latest.get("fields") or ["min", "p500", "qty", "n"]
    names = {int(it["id"]): it for it in items}
    state, fresh = {}, []
    for sid, sg in (signals or {}).get("items", {}).items():
        band = sg.get("bands", {}).get(size)
        row = (latest.get("items") or {}).get(sid)
        if not band or not row:
            continue
        cur = dict(zip(fields, row))
        price = cur.get(size)
        if price is None:
            continue
        key, strong, buy = classify(band, price, sg.get("trend"))
        if key in levels:
            state[sid] = key
            if prev_state.get(sid) not in levels:
                it = names.get(int(sid), {})
                fresh.append({
                    "id": int(sid), "name": it.get("name", sid), "rank": it.get("rank"),
                    "grade": "strong" if price <= strong else "buy",
                    "price": price, "med": band["med"], "strong": strong, "buy": buy,
                    "vs": price / band["med"] - 1,
                })
    fresh.sort(key=lambda a: a["vs"])
    return fresh, state


def format_message(alerts, size, site_url=None):
    lines = [f"**시세판 매수 알림** · {SIZE_LABEL.get(size, size)} 기준"]
    for a in alerts[:15]:
        q = f" {'◆' * a['rank']}" if a.get("rank") else ""
        lines.append(f"{GRADE_LABEL[a['grade']]} **{a['name']}{q}** {gold(a['price'])} "
                     f"(평소 {gold(a['med'])}, {a['vs'] * 100:+.1f}%) · 매수 ≤ {gold(a['buy'])}")
    if len(alerts) > 15:
        lines.append(f"…외 {len(alerts) - 15}개")
    if site_url:
        lines.append(site_url)
    return "\n".join(lines)


def send_discord(webhook, content, repo=""):
    body = json.dumps({"content": content[:1990], "allowed_mentions": {"parse": []}}).encode("utf-8")
    req = urllib.request.Request(webhook, data=body, headers={
        "Content-Type": "application/json",
        # Discord rejects the default urllib user agent
        "User-Agent": f"DiscordBot (https://github.com/{repo or 'wow-market'}, 1.0)",
    })
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.status


def run(data_dir, items, signals, latest):
    """Called by collect.py after a new snapshot. Never raises: alerts must not break collection."""
    path = os.path.join(data_dir, "alerts.json")
    try:
        with open(path, encoding="utf-8") as f:
            prev = json.load(f)
    except (FileNotFoundError, ValueError):
        prev = {}
    size = os.environ.get("ALERT_SIZE") or "p1000"
    levels = tuple(x.strip() for x in (os.environ.get("ALERT_LEVELS") or "strong").split(",") if x.strip())
    fresh, state = build_alerts(items, signals, latest, prev.get("state", {}), size, levels)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump({"size": size, "levels": list(levels), "state": state}, f, ensure_ascii=False, indent=1)
        f.write("\n")
    webhook = os.environ.get("DISCORD_WEBHOOK_URL")
    if not fresh:
        return 0
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    site = f"https://{repo.split('/')[0]}.github.io/{repo.split('/')[1]}/" if "/" in repo else None
    msg = format_message(fresh, size, site)
    print(f"새 매수 신호 {len(fresh)}개: {', '.join(a['name'] for a in fresh[:5])}")
    if not webhook:
        return len(fresh)
    try:
        send_discord(webhook, msg, repo)
        print("디스코드 알림 전송")
    except Exception as e:  # noqa: BLE001
        print(f"디스코드 알림 실패: {e}")
    return len(fresh)
