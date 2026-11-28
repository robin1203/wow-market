"""Add / remove / search tracked items (run by the "품목 추가/삭제" workflow).

  python scripts/manage_items.py --action add --query "마나 백합" --category 약초
  python scripts/manage_items.py --action add --query "236778, 236779" --category 약초
  python scripts/manage_items.py --action remove --query 236778
  python scripts/manage_items.py --action search --query "영약"

Name searches only add items that are currently listed on the KR commodity auction house,
so you don't end up tracking quest items or old-expansion copies with the same name.
"""
import argparse
import json
import os
import re
import sys
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wowapi  # noqa: E402

MAX_NAME_MATCHES = 12


def gold(c):
    return f"{c / 10000:,.2f}g" if c is not None else "-"


def report(lines):
    text = "\n".join(lines)
    print(text)
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def parse_ids(query):
    parts = [p for p in re.split(r"[,\s]+", query.strip()) if p]
    if parts and all(p.isdigit() for p in parts):
        return [int(p) for p in parts]
    return None


def wowhead_tier(item_id):
    """Crafting quality (1/2) from the Wowhead item page; None if unknown."""
    try:
        req = urllib.request.Request(
            f"https://www.wowhead.com/item={item_id}", headers={"User-Agent": "Mozilla/5.0"}
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            html = r.read().decode("utf-8", "ignore")
        m = re.search(r"professions-chaticon-quality-\d+-tier(\d)", html)
        return int(m.group(1)) if m else None
    except Exception:  # noqa: BLE001
        return None


def commodity_prices():
    auctions, _ = wowapi.fetch_commodities()
    best = {}
    for a in auctions:
        iid = a.get("item", {}).get("id")
        p = a.get("unit_price")
        if iid and p and (iid not in best or p < best[iid]):
            best[iid] = p
    return best


def assign_ranks(new_items, all_items):
    """Same-name pairs are crafting quality 1/2. Ask Wowhead, fall back to item level."""
    by_name = {}
    for it in all_items:
        by_name.setdefault(it["name"], []).append(it)
    for it in new_items:
        group = by_name.get(it["name"], [])
        if len(group) < 2:
            continue
        tier = wowhead_tier(it["id"])
        if tier:
            it["rank"] = tier
    for name, group in by_name.items():
        if len(group) == 2 and any("rank" not in g for g in group):
            lv = [g.get("_level", 0) for g in group]
            if lv[0] != lv[1]:
                lo, hi = sorted(group, key=lambda g: g.get("_level", 0))
                lo.setdefault("rank", 1)
                hi.setdefault("rank", 2)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--action", choices=["add", "remove", "search"], required=True)
    ap.add_argument("--query", required=True)
    ap.add_argument("--category", default="기타")
    ap.add_argument("--items", default="items.json")
    args = ap.parse_args()

    with open(args.items, encoding="utf-8-sig") as f:
        cfg = json.load(f)
    items = cfg["items"]
    existing = {it["id"]: it for it in items}
    query = args.query.strip()
    ids = parse_ids(query)

    if args.action == "remove":
        if ids:
            targets = [existing[i] for i in ids if i in existing]
        else:
            targets = [it for it in items if it["name"] == query]
        if not targets:
            report([f"## 삭제할 품목을 찾지 못했습니다: `{query}`", "", "정확한 이름이나 item ID를 입력하세요."])
            return
        cfg["items"] = [it for it in items if it not in targets]
        save(args.items, cfg)
        report(["## 삭제 완료", ""] + [f"- {t['name']} (`{t['id']}`)" for t in targets])
        return

    prices = commodity_prices()

    if ids:
        candidates = []
        for iid in ids:
            try:
                d = wowapi.fetch_item(iid)
            except Exception as e:  # noqa: BLE001
                report([f"- `{iid}`: 아이템 정보를 가져오지 못했습니다 ({e})"])
                continue
            candidates.append({"id": iid, "name": wowapi.localized(d.get("name")), "_level": d.get("level", 0)})
    else:
        results = wowapi.search_items(query)
        candidates = [
            {"id": r["id"], "name": wowapi.localized(r.get("name")), "_level": r.get("level", 0)}
            for r in results
            if query.replace(" ", "") in wowapi.localized(r.get("name")).replace(" ", "")
        ]
        # name search: only things that actually trade as commodities right now
        candidates = [c for c in candidates if c["id"] in prices]

    lines = [f"## 검색 결과: `{query}`", "", "| item ID | 이름 | 현재 최저가 | 상태 |", "|---|---|---|---|"]
    for c in candidates:
        state = "이미 추적 중" if c["id"] in existing else ("거래소에 있음" if c["id"] in prices else "현재 매물 없음")
        lines.append(f"| {c['id']} | {c['name']} | {gold(prices.get(c['id']))} | {state} |")
    if not candidates:
        lines.append("| - | 거래소에서 일치하는 품목이 없습니다 | | |")

    if args.action == "search":
        report(lines)
        return

    to_add = [c for c in candidates if c["id"] not in existing]
    if not ids and len(to_add) > MAX_NAME_MATCHES:
        lines += ["", f"**{len(to_add)}개가 일치해서 추가하지 않았습니다.** 이름을 더 구체적으로 쓰거나 item ID로 입력하세요."]
        report(lines)
        return
    if not to_add:
        lines += ["", "추가할 새 품목이 없습니다."]
        report(lines)
        return

    category = args.category.strip() or "기타"
    for c in to_add:
        c["category"] = category
    assign_ranks(to_add, items + to_add)
    for c in to_add:
        c.pop("_level", None)
        entry = {"id": c["id"], "name": c["name"], "category": category}
        if "rank" in c:
            entry["rank"] = c["rank"]
        items.append(entry)
    if category not in cfg.setdefault("categories", []):
        cfg["categories"].append(category)
    save(args.items, cfg)
    lines += ["", f"### {len(to_add)}개 추가 ({category})", ""]
    lines += [f"- {c['name']}{' (품질 ' + str(c['rank']) + ')' if 'rank' in c else ''} `{c['id']}`" for c in to_add]
    lines += ["", "다음 수집(최대 30분 이내)부터 그래프에 나타납니다."]
    report(lines)


def save(path, cfg):
    """Keep items.json readable: one item per line."""
    out = ["{", f'  "categories": {json.dumps(cfg.get("categories", []), ensure_ascii=False)},', '  "items": [']
    rows = [json.dumps(it, ensure_ascii=False) for it in cfg["items"]]
    out.append(",\n".join("    " + r for r in rows))
    out += ["  ]", "}", ""]
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out))


if __name__ == "__main__":
    main()
