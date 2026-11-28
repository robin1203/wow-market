"""Blizzard Battle.net API helpers (standard library only).

Credentials come from environment variables BLIZZARD_CLIENT_ID / BLIZZARD_CLIENT_SECRET.
"""
import base64
import gzip
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from email.utils import parsedate_to_datetime

REGION = os.environ.get("WOW_REGION", "kr")
LOCALE = os.environ.get("WOW_LOCALE", "ko_KR")
API_HOST = f"https://{REGION}.api.blizzard.com"
TOKEN_URL = "https://oauth.battle.net/token"
USER_AGENT = "wow-market-tracker/1.0"

_token = None


def _request(req, timeout=120, retries=3):
    last = None
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                body = resp.read()
                if resp.headers.get("Content-Encoding") == "gzip":
                    body = gzip.decompress(body)
                return body, resp.headers
        except urllib.error.HTTPError as e:
            # 4xx (except 429) won't fix itself on retry
            if e.code != 429 and 400 <= e.code < 500:
                raise
            last = e
        except (urllib.error.URLError, TimeoutError) as e:
            last = e
        time.sleep(3 * (attempt + 1))
    raise last


def get_token():
    global _token
    if _token:
        return _token
    cid = os.environ.get("BLIZZARD_CLIENT_ID")
    secret = os.environ.get("BLIZZARD_CLIENT_SECRET")
    if not cid or not secret:
        raise SystemExit("BLIZZARD_CLIENT_ID / BLIZZARD_CLIENT_SECRET 환경변수가 없습니다.")
    auth = base64.b64encode(f"{cid}:{secret}".encode()).decode()
    req = urllib.request.Request(
        TOKEN_URL,
        data=b"grant_type=client_credentials",
        headers={
            "Authorization": f"Basic {auth}",
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": USER_AGENT,
        },
    )
    body, _ = _request(req, timeout=30)
    _token = json.loads(body)["access_token"]
    return _token


def api_get(path, namespace, params=None, timeout=120):
    """GET a Game Data API path. Returns (json, headers)."""
    q = {"namespace": f"{namespace}-{REGION}", "locale": LOCALE}
    if params:
        q.update(params)
    url = f"{API_HOST}{path}?{urllib.parse.urlencode(q)}"
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"Bearer {get_token()}",
            "Accept-Encoding": "gzip",
            "User-Agent": USER_AGENT,
        },
    )
    body, headers = _request(req, timeout=timeout)
    return json.loads(body), headers


def fetch_commodities():
    """Region-wide commodity auctions. Returns (auctions list, snapshot unix ts)."""
    data, headers = api_get("/data/wow/auctions/commodities", "dynamic", timeout=300)
    ts = None
    lm = headers.get("Last-Modified")
    if lm:
        try:
            ts = int(parsedate_to_datetime(lm).timestamp())
        except (TypeError, ValueError):
            ts = None
    if ts is None:
        ts = int(time.time())
    return data.get("auctions", []), ts


def fetch_item(item_id):
    data, _ = api_get(f"/data/wow/item/{item_id}", "static", timeout=30)
    return data


def fetch_icon(item_id):
    try:
        data, _ = api_get(f"/data/wow/media/item/{item_id}", "static", timeout=30)
    except urllib.error.HTTPError:
        return None
    for a in data.get("assets", []):
        if a.get("key") == "icon":
            return a.get("value")
    return None


def search_items(name, page_size=100):
    """Search items by (partial) Korean name. Returns list of result 'data' dicts."""
    params = {
        f"name.{LOCALE}": name,
        "orderby": "id:desc",
        "_pageSize": str(page_size),
    }
    data, _ = api_get("/data/wow/search/item", "static", params=params, timeout=60)
    return [r.get("data", {}) for r in data.get("results", [])]


def localized(value):
    """Search results return names as {locale: text}; item endpoint returns plain text."""
    if isinstance(value, dict):
        return value.get(LOCALE) or value.get("en_US") or next(iter(value.values()), "")
    return value or ""
