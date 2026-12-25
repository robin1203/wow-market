/* WoW 시세판 — reads CSV/JSON written by scripts/collect.py, draws price charts and buy signals. */
(() => {
  'use strict';

  // ---------- where the data lives ----------
  // On GitHub Pages (owner.github.io/repo) data comes from the `data` branch via raw.githubusercontent.
  // Anywhere else (local test server) it is read from ./data/.
  const gh = (() => {
    const h = location.hostname;
    if (!h.endsWith('.github.io')) return null;
    const owner = h.split('.')[0];
    const repo = location.pathname.split('/').filter(Boolean)[0] || `${owner}.github.io`;
    return { owner, repo };
  })();
  const DATA = gh ? `https://raw.githubusercontent.com/${gh.owner}/${gh.repo}/data/` : 'data/';

  const DAY = 86400;
  const KST_OFFSET = 9 * 3600;
  const AH_CUT = 0.05;
  const RANGES = [
    { key: '1d', label: '24시간', days: 1, src: 'hourly' },
    { key: '7d', label: '7일', days: 7, src: 'hourly' },
    { key: '14d', label: '14일', days: 14, src: 'hourly' },
    { key: '30d', label: '30일', days: 30, src: 'hourly' },
    { key: '90d', label: '90일', days: 90, src: 'daily' },
    { key: '365d', label: '1년', days: 365, src: 'daily' },
  ];
  // purchase size -> which price column describes "what I'd actually pay per unit"
  const SIZES = [
    { key: 'min', label: '1개', long: '최저가' },
    { key: 'p500', label: '500', long: '500개 평균' },
    { key: 'p1000', label: '1천', long: '1,000개 평균' },
    { key: 'p5000', label: '5천', long: '5,000개 평균' },
  ];
  // signal rules (see README "매수 신호")
  const RULES = {
    // same rule as the addon's [사기] list (Core.lua judgeBuy): usual price, lowered by a falling trend,
    // minus the 5% cut, must still leave this much
    buyNet: 0.10,        // 매수
    strongNet: 0.20,     // 적극 매수
    swingNet: 0.15,      // 되팔기 후보: 싼 때 사서 평소가에 팔아 수수료 빼고 이만큼 남아야 함
    swingTrend: 0.05,    // 되팔기 후보: 추세(7일/28일 중앙값)가 ±5% 안 = 평소가가 유지됨
    swingMinSold: 100,   // 되팔기 후보: 하루 판매 추정이 이보다 적으면 제외 (모르면 통과)
    trendFloor: 0.97,    // 7일/28일 중앙값이 이보다 낮으면 하락 추세로 표시 (매수 기준은 1보다 낮으면 항상 반영)
  };
  // Season-start reference (a rough guess, from your own TSM trades): how much higher you traded in
  // the first weeks of the last season than in the late-season month before now.
  const SEASON_REF = {
    label: '시즌 2',
    peakFrom: Date.parse('2026-08-20T00:00:00+09:00') / 1000,  // season start
    peakTo: Date.parse('2026-10-01T00:00:00+09:00') / 1000,    // ~6 weeks in
    baseFrom: Date.parse('2026-11-01T00:00:00+09:00') / 1000,  // late season (like now)
    baseTo: Date.parse('2026-12-01T00:00:00+09:00') / 1000,
    minTrades: 2,
  };
  const SIG = {
    strong: { label: '적극 매수', rank: 0 },
    buy: { label: '매수', rank: 1 },
    hold: { label: '보통', rank: 2 },
    high: { label: '비쌈', rank: 3 },
    sell: { label: '판매 적기', rank: 4 },
    thin: { label: '물량 부족', rank: 5 },
    na: { label: '기준 수집 중', rank: 6 },
  };

  const SERIES_KEYS = ['min', 'p500', 'p1000', 'p5000', 'qty', 'mv', 'sold'];
  // latest.json stores each item as an array; `fields` names the columns (older files had only 4).
  const LEGACY_FIELDS = ['min', 'p500', 'qty', 'n'];

  const $ = (id) => document.getElementById(id);
  const state = {
    items: [], categories: [], meta: {}, latest: null, signals: null, tsm: loadTSM(), events: [],
    tab: load('tab', '전체'), range: load('range', '14d'), sort: load('sort', 'default'),
    size: load('size', 'p1000'), onlyBuy: load('onlyBuy', '') === '1', q: '',
    series: new Map(), // id -> {t:[], min:[], p500:[], ...}
  };
  if (!SIZES.some((s) => s.key === state.size)) state.size = 'p1000';
  const charts = new Map(); // card element -> uPlot
  const fileCache = new Map();

  function load(k, d) { try { return localStorage.getItem('wm.' + k) || d; } catch { return d; } }
  function save(k, v) { try { localStorage.setItem('wm.' + k, v); } catch { /* private mode */ } }

  function latestVal(id, key) {
    const row = state.latest?.items?.[id];
    if (!row) return null;
    const i = (state.latest.fields || LEGACY_FIELDS).indexOf(key);
    return i < 0 ? null : row[i] ?? null;
  }
  const sizeInfo = () => SIZES.find((s) => s.key === state.size);

  // ---------- formatting ----------
  function fmtG(c) {
    if (c == null || !isFinite(c)) return '–';
    const g = c / 10000;
    if (g >= 1000) return Math.round(g).toLocaleString('ko-KR') + 'g';
    if (g >= 100) return g.toFixed(1) + 'g';
    if (g >= 1) return g.toFixed(2) + 'g';
    if (c >= 100) return +(c / 100).toFixed(2) + 's';
    return Math.round(c) + 'c';
  }
  const fmtN = (n) => (n == null ? '–' : Math.round(n).toLocaleString('ko-KR'));
  const fmtPct = (x, plus = true) => (x == null || !isFinite(x) ? '–' : `${x > 0 && plus ? '+' : ''}${(x * 100).toFixed(1)}%`);
  function kst(ts) { return new Date((ts + KST_OFFSET) * 1000); }
  function kstDay(ts) { return kst(ts).toISOString().slice(0, 10); }
  function fmtTime(ts, withDay = true) {
    const d = kst(ts);
    const hm = `${String(d.getUTCHours()).padStart(2, '0')}:${String(d.getUTCMinutes()).padStart(2, '0')}`;
    return withDay ? `${d.getUTCMonth() + 1}/${d.getUTCDate()} ${hm}` : hm;
  }
  function fmtDate(ts) { const d = kst(ts); return `${d.getUTCMonth() + 1}/${d.getUTCDate()}`; }
  function ago(ts) {
    const m = Math.round((Date.now() / 1000 - ts) / 60);
    if (m < 1) return '방금';
    if (m < 60) return `${m}분 전`;
    if (m < 60 * 48) return `${Math.round(m / 60)}시간 전`;
    return `${Math.round(m / 1440)}일 전`;
  }
  const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
  const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

  // ---------- fetching ----------
  async function getText(path, fresh) {
    if (!fresh && fileCache.has(path)) return fileCache.get(path);
    const bust = fresh ? `?v=${Math.floor(Date.now() / 60000)}` : '';
    const p = fetch(DATA + path + bust, { cache: fresh ? 'no-cache' : 'default' })
      .then((r) => (r.ok ? r.text() : null))
      .catch(() => null);
    fileCache.set(path, p);
    return p;
  }
  async function getJSON(path, fresh) {
    const t = await getText(path, fresh);
    try { return t ? JSON.parse(t) : null; } catch { return null; }
  }
  function parseCSV(text) {
    if (!text) return [];
    const lines = text.trim().split('\n');
    const head = lines.shift().split(',');
    return lines.map((l) => {
      const v = l.split(',');
      const o = {};
      head.forEach((h, i) => { o[h] = v[i]; });
      return o;
    });
  }

  async function loadSeries() {
    const r = RANGES.find((x) => x.key === state.range) || RANGES[2];
    const now = Math.floor(Date.now() / 1000);
    const from = now - r.days * DAY;
    const todayStr = kstDay(now);
    const s = new Map();
    const num = (v) => (v === undefined || v === '' ? null : +v);
    const push = (id, t, row) => {
      let e = s.get(id);
      if (!e) s.set(id, (e = Object.fromEntries([['t', []], ...SERIES_KEYS.map((k) => [k, []])])));
      e.t.push(t);
      for (const k of SERIES_KEYS) e[k].push(num(row[k]));
    };

    if (r.src === 'hourly') {
      const days = [];
      for (let t = from; t <= now + DAY; t += DAY) {
        const d = kstDay(t);
        if (d <= todayStr && !days.includes(d)) days.push(d);
      }
      const texts = await Promise.all(days.map((d) => getText(`hourly/${d}.csv`, d >= kstDay(now - DAY))));
      texts.forEach((txt) => {
        for (const row of parseCSV(txt)) {
          const t = +row.ts;
          if (t >= from) push(+row.id, t, row);
        }
      });
    } else {
      const months = [];
      for (let t = from; t <= now + 31 * DAY; t += 15 * DAY) {
        const m = kstDay(t).slice(0, 7);
        if (m <= todayStr.slice(0, 7) && !months.includes(m)) months.push(m);
      }
      const texts = await Promise.all(months.map((m) => getText(`daily/${m}.csv`, m === todayStr.slice(0, 7))));
      texts.forEach((txt) => {
        for (const row of parseCSV(txt)) {
          const t = Date.parse(row.date + 'T12:00:00+09:00') / 1000;
          if (t >= from) push(+row.id, t, row);
        }
      });
      // finish the line with the latest snapshot so "now" is visible on long ranges
      if (state.latest) {
        for (const id of Object.keys(state.latest.items || {})) {
          const row = {};
          for (const k of SERIES_KEYS) row[k] = k === 'sold' ? null : latestVal(id, k);
          push(+id, state.latest.ts, row);
        }
      }
    }
    for (const e of s.values()) {
      const idx = e.t.map((_, i) => i).sort((a, b) => e.t[a] - e.t[b]);
      for (const k of ['t', ...SERIES_KEYS]) e[k] = idx.map((i) => e[k][i]);
    }
    state.series = s;
  }

  // ---------- buy signal ----------
  // Bands (14-day percentiles per price measure) come from signals.json; the rules live here so they
  // can be tuned without re-collecting.
  // highest price that still leaves `net` after the AH cut when resold at the usual price
  const buyCap = (med, adj, net) => (med * adj * (1 - AH_CUT)) / (1 + net);
  function signalFor(id, sizeKey = state.size) {
    const sg = state.signals?.items?.[id];
    const B = latestVal(id, sizeKey);
    const res = { key: 'na', B, sizeKey };
    // fewer units listed than the chosen size (now, or too often in the last 14 days for a band)
    const listed = latestVal(id, 'qty');
    if (B == null) return { ...res, key: listed != null ? 'thin' : 'na' };
    if (!sg) return res;
    const band = sg.bands?.[sizeKey];
    if (!band) return { ...res, key: sg.bands?.min ? 'thin' : 'na' };
    const trend = sg.trend ?? null;
    const adj = trend != null ? Math.min(1, trend) : 1;
    const strong = buyCap(band.med, adj, RULES.strongNet);
    const buy = buyCap(band.med, adj, RULES.buyNet);
    const high = Math.max(band.p75, buy); // very jumpy prices: the buy cap can lie above p75
    let key;
    if (B <= strong) key = 'strong';
    else if (B <= buy) key = 'buy';
    else if (B <= high) key = 'hold';
    else if (B >= band.p90) key = 'sell';
    else key = 'high';
    return {
      key, B, band, trend, adj, strong, buy, high, sizeKey,
      vsMed: B / band.med - 1,
      resell: (band.med * (1 - AH_CUT)) / B - 1, // net if resold at the usual price
      room: B / buy - 1, // <0: below the buy line
      sellLine: state.signals.items[id].bands.min?.p75 ?? null,
      soldDay: sg.sold_day ?? null,
    };
  }

  // ---------- swing (good for buy-low / resell) ----------
  // Price that keeps returning to a stable usual level but dips well below it now and then.
  // margin = buy at a typical dip (14-day 10th percentile), resell at the usual price, after the AH cut.
  function swingFor(id) {
    const sg = state.signals?.items?.[id];
    const band = sg?.bands?.[state.size];
    if (!band || !band.p10 || !band.med) return null;
    const margin = (band.med * (1 - AH_CUT)) / band.p10 - 1;
    const trend = sg.trend ?? null;
    const steady = trend == null || Math.abs(trend - 1) <= RULES.swingTrend;
    const sold = sg.sold_day ?? null;
    const liquid = sold == null || sold >= RULES.swingMinSold;
    return { margin, low: band.p10, med: band.med, trend, steady, sold, liquid,
      good: margin >= RULES.swingNet && steady && liquid };
  }
  function swingWhy(w) {
    const parts = [`14일 중 싼 때(하위 10%, ${fmtG(w.low)})에 사서 평소가 ${fmtG(w.med)}에 되팔면 수수료 빼고 ${fmtPct(w.margin)}`];
    parts.push(w.trend == null ? '추세: 판단 보류 (10일 필요)'
      : w.steady ? `추세 보합 (${fmtPct(w.trend - 1)}) — 평소가가 유지됨` : `추세 ${fmtPct(w.trend - 1)} — 평소가 자체가 움직이는 중`);
    if (w.sold != null) parts.push(`하루 판매 추정 ${fmtN(w.sold)}개${w.liquid ? '' : ' — 너무 적음'}`);
    return parts.join('\n');
  }

  // ---------- TSM import (stays in this browser) ----------
  function loadTSM() {
    try { return JSON.parse(localStorage.getItem('wm.tsm') || 'null'); } catch { return null; }
  }
  function parseTSM(text) {
    const pat = /\["r@[^"@]+@internalData@(csvBuys|csvSales)"\]\s*=\s*"((?:[^"\\]|\\.)*)"/g;
    const now = Date.now() / 1000;
    const items = {};
    let rows = 0, realms = 0;
    for (const m of text.matchAll(pat)) {
      realms += 1;
      const kind = m[1] === 'csvBuys' ? 'b' : 's';
      const lines = m[2].replace(/\\n/g, '\n').split('\n').filter(Boolean);
      const head = lines.shift().split(',');
      const col = (n) => head.indexOf(n);
      const [ci, cq, cp, ct, cs] = ['itemString', 'quantity', 'price', 'time', 'source'].map(col);
      for (const l of lines) {
        const v = l.split(',');
        if (cs >= 0 && v[cs] !== 'Auction') continue;
        const im = /^i:(\d+)/.exec(v[ci] || '');
        if (!im) continue;
        const q = +v[cq], p = +v[cp], t = +v[ct];
        if (!(q > 0 && p > 0)) continue;
        const e = (items[im[1]] ||= { bq: 0, bv: 0, sq: 0, sv: 0, b30q: 0, b30v: 0, s30q: 0, s30v: 0, lb: null, ls: null });
        e[kind + 'q'] += q; e[kind + 'v'] += q * p;
        // buys and sells together: [units, value, trades] in the season-start and late-season windows
        const win = t >= SEASON_REF.peakFrom && t < SEASON_REF.peakTo ? 'sp'
          : t >= SEASON_REF.baseFrom && t < SEASON_REF.baseTo ? 'sb' : null;
        if (win) { const w = (e[win] ||= [0, 0, 0]); w[0] += q; w[1] += q * p; w[2] += 1; }
        if (now - t <= 30 * DAY) { e[kind + '30q'] += q; e[kind + '30v'] += q * p; }
        const lastKey = kind === 'b' ? 'lb' : 'ls';
        if (!e[lastKey] || t > e[lastKey][0]) e[lastKey] = [t, p, q];
        rows += 1;
      }
    }
    return { v: 2, importedAt: Math.floor(now), rows, realms, items };
  }
  function tsmFor(id) {
    const e = state.tsm?.items?.[id];
    if (!e) return null;
    const avg = (v, q) => (q ? v / q : null);
    return {
      buy30: avg(e.b30v, e.b30q), sell30: avg(e.s30v, e.s30q),
      buyAll: avg(e.bv, e.bq), sellAll: avg(e.sv, e.sq),
      b30q: e.b30q, s30q: e.s30q, bq: e.bq, sq: e.sq, lastBuy: e.lb, lastSell: e.ls,
    };
  }

  // Last season's start vs late season, from your trades of this item; items you didn't trade in both
  // windows use the median of their category (or of everything).
  function seasonRatios() {
    const T = state.tsm;
    if (!T) return null;
    if (state._season?.tsm === T) return state._season;
    const own = {};
    const byCat = {};
    for (const it of state.items) {
      const e = T.items[it.id];
      if (!e?.sp || !e?.sb || e.sp[2] < SEASON_REF.minTrades || e.sb[2] < SEASON_REF.minTrades) continue;
      const r = (e.sp[1] / e.sp[0]) / (e.sb[1] / e.sb[0]);
      own[it.id] = { r, peak: e.sp[1] / e.sp[0], base: e.sb[1] / e.sb[0] };
      (byCat[it.category] ||= []).push(r);
    }
    const med = (a) => { const s = [...a].sort((x, y) => x - y); return s.length ? s[Math.floor((s.length - 1) / 2)] : null; };
    const cat = {};
    for (const [c, a] of Object.entries(byCat)) cat[c] = med(a);
    state._season = { tsm: T, own, cat, all: med(Object.values(own).map((o) => o.r)) };
    return state._season;
  }
  function seasonFor(it, usual) {
    const S = seasonRatios();
    if (!S || usual == null) return null;
    // Your own trades: the price you actually traded at in the first weeks of last season (a ratio on
    // today's price would double-count a rise since November). Otherwise: today's usual × category ratio.
    const o = S.own[it.id];
    if (o) return { r: o.peak / usual, top: o.peak, own: o, from: '내 거래' };
    const r = S.cat[it.category] ?? S.all;
    if (r == null) return null;
    return { r, top: usual * r, own: null, from: S.cat[it.category] != null ? `${it.category} 평균 배수` : '전체 평균 배수' };
  }

  // ---------- rendering helpers ----------
  function itemStats(it) {
    const cur = state.latest?.items?.[it.id];
    const s = state.series.get(it.id);
    const now = cur ? latestVal(it.id, 'min') : null;
    let chg = null;
    if (s && s.min.length > 1 && now != null) {
      const first = s.min.find((v) => v != null);
      if (first) chg = (now - first) / first;
    }
    return { cur, now, chg, s, sig: signalFor(it.id) };
  }

  function visibleItems() {
    const q = state.q.trim().toLowerCase();
    let list = state.items.filter((it) =>
      (state.tab === '전체' || it.category === state.tab) &&
      (!q || it.name.toLowerCase().includes(q) || String(it.id).includes(q)));
    const st = new Map(list.map((it) => [it.id, itemStats(it)]));
    if (state.onlyBuy) list = list.filter((it) => ['strong', 'buy'].includes(st.get(it.id).sig.key));
    const by = {
      signal: (a, b) => {
        const A = st.get(a.id).sig, Bs = st.get(b.id).sig;
        return SIG[A.key].rank - SIG[Bs.key].rank || (A.room ?? 9) - (Bs.room ?? 9);
      },
      name: (a, b) => a.name.localeCompare(b.name, 'ko') || (a.rank || 0) - (b.rank || 0),
      up: (a, b) => (st.get(b.id).chg ?? -Infinity) - (st.get(a.id).chg ?? -Infinity),
      down: (a, b) => (st.get(a.id).chg ?? Infinity) - (st.get(b.id).chg ?? Infinity),
      price: (a, b) => (st.get(b.id).now ?? -1) - (st.get(a.id).now ?? -1),
      // buy now at the chosen size's price, resell at the usual price (after the AH cut)
      roi: (a, b) => (st.get(b.id).sig.resell ?? -Infinity) - (st.get(a.id).sig.resell ?? -Infinity),
      swing: (a, b) => {
        const A = swingFor(a.id), Bw = swingFor(b.id);
        return (Bw?.good ? 1 : 0) - (A?.good ? 1 : 0) || (Bw?.margin ?? -Infinity) - (A?.margin ?? -Infinity);
      },
    }[state.sort];
    if (by) list = [...list].sort(by);
    return { list, st };
  }

  function iconEl(it) {
    const el = document.createElement('div');
    el.className = 'icon-img';
    const url = state.meta[it.id]?.icon;
    if (url) el.style.backgroundImage = `url("${url}")`;
    else el.textContent = it.name.slice(0, 1);
    return el;
  }

  // Crafting quality: pips like the in-game icon, plus colour on the card edge.
  function qualityBadge(it, big) {
    if (!it.rank) return '';
    const pips = '◆'.repeat(it.rank);
    return `<span class="q q${it.rank}${big ? ' big' : ''}" title="제작 품질 ${it.rank}"><i>${pips}</i>품질 ${it.rank}</span>`;
  }

  function chgHTML(chg) {
    if (chg == null) return '<span class="chg flat">–</span>';
    const p = chg * 100;
    const cls = Math.abs(p) < 0.5 ? 'flat' : p > 0 ? 'up' : 'down';
    const arrow = cls === 'up' ? '▲' : cls === 'down' ? '▼' : '';
    return `<span class="chg ${cls}">${arrow}${Math.abs(p).toFixed(1)}%</span>`;
  }

  function sigPill(sig) {
    return `<span class="sig s-${sig.key}"><i class="dot s-${sig.key}"></i>${SIG[sig.key].label}</span>`;
  }

  // A horizontal gauge: buy zones on the left, expensive on the right, ▼ marks the current price.
  function gaugeHTML(sig) {
    if (!sig.band) return '';
    const b = sig.band;
    const lo = Math.min(b.p10 * 0.92, sig.strong * 0.97, sig.B);
    const hi = Math.max(b.p90 * 1.06, sig.B);
    const pos = (v) => Math.max(0, Math.min(100, ((v - lo) / (hi - lo)) * 100));
    const z = [pos(sig.strong), pos(sig.buy), pos(sig.high)];
    return `<div class="gauge" aria-hidden="true">
      <span class="z s-strong" style="left:0;width:${z[0]}%"></span>
      <span class="z s-buy" style="left:${z[0]}%;width:${z[1] - z[0]}%"></span>
      <span class="z s-hold" style="left:${z[1]}%;width:${z[2] - z[1]}%"></span>
      <span class="z s-high" style="left:${z[2]}%;width:${100 - z[2]}%"></span>
      <span class="med" style="left:${pos(b.med)}%"></span>
      <span class="mark" style="left:${pos(sig.B)}%"></span>
    </div>`;
  }

  function guideHTML(sig) {
    if (sig.key === 'na') return '<div class="guide muted">매수 기준은 2일치 기록이 쌓이면 계산됩니다</div>';
    if (sig.key === 'thin') return `<div class="guide muted">매물이 ${sizeInfo().label}개보다 적은 때가 많아 기준을 못 정했습니다. 살 수량을 줄여 보세요.</div>`;
    return `<div class="guide">
      <span><b class="c-strong">${fmtG(sig.strong)}</b> 이하 적극</span>
      <span><b class="c-buy">${fmtG(sig.buy)}</b> 이하 매수</span>
      <span>평소 ${fmtG(sig.band.med)}</span>
    </div>`;
  }

  function renderTabs() {
    const counts = {};
    state.items.forEach((it) => { counts[it.category] = (counts[it.category] || 0) + 1; });
    const cats = ['전체', ...state.categories.filter((c) => counts[c])];
    for (const c of Object.keys(counts)) if (!cats.includes(c)) cats.push(c);
    if (!cats.includes(state.tab)) state.tab = '전체';
    $('tabs').innerHTML = cats.map((c) =>
      `<button role="tab" data-tab="${esc(c)}" aria-selected="${c === state.tab}">${esc(c)}<span class="count">${c === '전체' ? state.items.length : counts[c]}</span></button>`).join('');
  }

  function renderRanges() {
    $('ranges').innerHTML = RANGES.map((r) =>
      `<button data-range="${r.key}" aria-pressed="${r.key === state.range}">${r.label}</button>`).join('');
  }

  function renderSizes() {
    $('sizes').innerHTML = SIZES.map((s) =>
      `<button data-size="${s.key}" aria-pressed="${s.key === state.size}" title="${s.long} 기준으로 신호 계산">${s.label}</button>`).join('');
    $('legendSize').textContent = sizeInfo().key === 'min' ? '500개' : sizeInfo().long.replace(' 평균', '');
    $('onlyBuy').checked = state.onlyBuy;
  }

  function renderSigSummary() {
    const c = { strong: 0, buy: 0, sell: 0 };
    for (const it of state.items) {
      const k = signalFor(it.id).key;
      if (k in c) c[k] += 1;
    }
    $('sigsum').innerHTML =
      `<span><i class="dot s-strong"></i>적극 매수 <b>${c.strong}</b></span>` +
      `<span><i class="dot s-buy"></i>매수 <b>${c.buy}</b></span>` +
      `<span><i class="dot s-sell"></i>판매 적기 <b>${c.sell}</b></span>`;
  }

  function renderStatus() {
    const el = $('status');
    const L = state.latest;
    if (!L) {
      el.innerHTML = '<span class="dot dead"></span>아직 수집된 데이터가 없습니다';
      return;
    }
    const age = Date.now() / 1000 - L.ts;
    const n24 = (L.runs || []).filter((t) => t > L.ts - DAY).length;
    const cls = age < 2.5 * 3600 ? '' : age < 12 * 3600 ? 'stale' : 'dead';
    el.innerHTML = `<span class="dot ${cls}"></span>마지막 시세 ${fmtTime(L.ts)} (${ago(L.ts)}) · 24시간 ${n24}회`;
  }

  function destroyCharts() {
    for (const u of charts.values()) u.destroy();
    charts.clear();
  }

  function renderGrid() {
    destroyCharts();
    renderSigSummary();
    const grid = $('grid');
    grid.innerHTML = '';
    const { list, st } = visibleItems();
    const empty = $('empty');
    if (!list.length) {
      empty.hidden = false;
      empty.textContent = !state.items.length ? 'items.json에 품목이 없습니다.'
        : state.onlyBuy ? '지금 매수 신호가 뜬 품목이 없습니다.' : '조건에 맞는 품목이 없습니다.';
      return;
    }
    empty.hidden = true;
    const grouped = state.tab === '전체' && state.sort === 'default' && !state.q && !state.onlyBuy;
    let lastCat = null;
    const frag = document.createDocumentFragment();
    for (const it of list) {
      if (grouped && it.category !== lastCat) {
        lastCat = it.category;
        const h = document.createElement('h2');
        h.className = 'group-title';
        h.textContent = it.category;
        frag.appendChild(h);
      }
      frag.appendChild(cardEl(it, st.get(it.id)));
    }
    grid.appendChild(frag);
    // draw after layout so widths are known; a newer render cancels this one's drawing
    const gen = ++renderGen;
    requestAnimationFrame(() => {
      if (gen !== renderGen) return;
      grid.querySelectorAll('.card').forEach((card) => drawCardChart(card));
    });
  }
  let renderGen = 0;

  function cardEl(it, s) {
    const sig = s.sig;
    const card = document.createElement('article');
    card.className = `card${it.rank ? ' rank' + it.rank : ''} sigc-${sig.key}`;
    card.tabIndex = 0;
    card.dataset.id = it.id;

    const head = document.createElement('div');
    head.className = 'c-head';
    head.appendChild(iconEl(it));
    const nm = document.createElement('div');
    nm.className = 'c-name';
    nm.innerHTML = `<b title="${esc(it.name)}">${esc(it.name)}</b><small>${qualityBadge(it)}<span class="iid">${it.id}</span></small>`;
    head.appendChild(nm);
    head.insertAdjacentHTML('beforeend', sigPill(sig));
    card.appendChild(head);

    const sz = sizeInfo();
    const price = document.createElement('div');
    price.className = 'c-price';
    if (!s.cur) {
      price.innerHTML = '<span class="now" style="color:var(--faint)">매물 없음</span>';
    } else {
      const showB = sig.B != null && sz.key !== 'min';
      price.innerHTML = `<span class="now">${fmtG(showB ? sig.B : s.now)}</span>` +
        `<span class="now-l">${showB ? sz.long : '최저가'}</span>` +
        (sig.vsMed != null ? `<span class="vs ${sig.vsMed < 0 ? 'down' : 'up'}">평소보다 ${fmtPct(sig.vsMed)}</span>` : chgHTML(s.chg));
    }
    card.appendChild(price);

    if (s.cur) {
      card.insertAdjacentHTML('beforeend', gaugeHTML(sig) + guideHTML(sig));
      const mine = tsmFor(it.id);
      const sub = document.createElement('div');
      sub.className = 'c-sub';
      sub.innerHTML =
        `<span>최저 ${fmtG(s.now)}</span><span>수량 ${fmtN(latestVal(it.id, 'qty'))}</span>` +
        (mine?.buy30 ? `<span class="mine">내 매입 ${fmtG(mine.buy30)}</span>` : '') +
        (() => {
          const w = swingFor(it.id);
          return w?.good ? `<span class="swing" title="${esc(swingWhy(w))}">↕ 되팔기 ${fmtPct(w.margin)}</span>` : '';
        })() +
        '<span class="hover-t"></span>';
      card.appendChild(sub);
    }

    const ch = document.createElement('div');
    if (s.s && s.s.t.length > 1) ch.className = 'c-chart';
    else { ch.className = 'nodata'; ch.textContent = '이 기간의 기록이 아직 없습니다'; }
    card.appendChild(ch);
    return card;
  }

  // ---------- events (patches, season starts…) as vertical lines on charts ----------
  function parseEvents(cfg) {
    return ((cfg && cfg.events) || []).map((e) => {
      const m = /^(\d{4}-\d{2}-\d{2})(?:[ T](\d{2}:\d{2}))?$/.exec(String(e.date || '').trim());
      if (!m) return null;
      const ts = Date.parse(`${m[1]}T${m[2] || '00:00'}:00+09:00`) / 1000;
      return isFinite(ts) ? { ts, label: String(e.label || ''), kind: e.kind || '' } : null;
    }).filter(Boolean).sort((a, b) => a.ts - b.ts);
  }
  function eventsPlugin(withLabels) {
    return {
      hooks: {
        draw: [(u) => {
          const evs = state.events;
          if (!evs.length) return;
          const { min, max } = u.scales.x;
          const dpr = devicePixelRatio || 1;
          const ctx = u.ctx;
          ctx.save();
          ctx.strokeStyle = css('--accent');
          ctx.fillStyle = css('--accent');
          ctx.globalAlpha = withLabels ? 0.85 : 0.5;
          ctx.setLineDash([3 * dpr, 3 * dpr]);
          ctx.lineWidth = dpr;
          ctx.font = `${11 * dpr}px sans-serif`;
          let row = 0;
          for (const e of evs) {
            if (e.ts < min || e.ts > max) continue;
            const x = Math.round(u.valToPos(e.ts, 'x', true)) + 0.5;
            ctx.beginPath();
            ctx.moveTo(x, u.bbox.top);
            ctx.lineTo(x, u.bbox.top + u.bbox.height);
            ctx.stroke();
            if (withLabels) {
              const w = ctx.measureText(e.label).width;
              const right = u.bbox.left + u.bbox.width;
              // labels near the right edge go on the left side of the line
              const tx = x + 4 * dpr + w > right ? x - 4 * dpr - w : x + 4 * dpr;
              ctx.fillText(e.label, tx, u.bbox.top + (12 + 14 * (row % 3)) * dpr);
              row += 1;
            }
          }
          ctx.restore();
        }],
      },
    };
  }

  // price column to draw as the dashed line: the chosen size, falling back to p500 (daily files / old rows)
  function sizeSeries(s) {
    const k = state.size === 'min' ? 'p500' : state.size;
    return s[k] && s[k].some((v) => v != null) ? { key: k, data: s[k] } : { key: 'p500', data: s.p500 };
  }

  function seriesOpts(big, sizeKey) {
    const daily = RANGES.find((r) => r.key === state.range)?.src === 'daily';
    const sz = SIZES.find((x) => x.key === sizeKey) || SIZES[1];
    return [
      { label: daily ? '날짜' : '시각', value: (u, t) => (t == null ? '–' : daily ? fmtDate(t) : fmtTime(t)) },
      { label: '최저가', stroke: css('--min'), width: big ? 2 : 1.5, value: (u, v) => fmtG(v),
        fill: big ? undefined : css('--min') + '18' },
      { label: sz.long, stroke: css('--p500'), width: 1.2, dash: [4, 3], value: (u, v) => fmtG(v) },
    ];
  }

  // The 매수 line: nets RULES.buyNet after the AH cut when resold at the usual price (falling trend applied).
  // Usual price = the lower of the 14- and 28-day medians for the chosen size; until that exists (first 2 days),
  // the median of the drawn series stands in.
  function targetLine(id, ss) {
    const sg = state.signals?.items?.[id];
    let med = sg?.bands?.[state.size]?.med, provisional = false;
    if (med == null) {
      const v = ss.data.filter((x) => x != null).sort((a, b) => a - b);
      if (!v.length) return null;
      med = v[Math.floor((v.length - 1) / 2)];
      provisional = true;
    }
    return { price: buyCap(med, provisional ? 1 : Math.min(1, sg.trend ?? 1), RULES.buyNet), med, provisional };
  }
  function targetSeries(big, tg) {
    return { label: `매수 상한 (${Math.round(RULES.buyNet * 100)}% 이익)${tg.provisional ? ' (임시)' : ''}`,
      stroke: css('--s-high'), width: big ? 1.2 : 1, points: { show: false }, value: (u, v) => fmtG(v) };
  }

  function drawCardChart(card) {
    const id = +card.dataset.id;
    const s = state.series.get(id);
    const box = card.querySelector('.c-chart');
    if (!s || !box) return;
    const nowEl = card.querySelector('.now');
    const subT = card.querySelector('.hover-t');
    const daily = RANGES.find((r) => r.key === state.range).src === 'daily';
    const ss = sizeSeries(s);
    const restore = nowEl ? nowEl.textContent : '';
    const series = seriesOpts(false, ss.key);
    const data = [s.t, s.min, ss.data];
    const tg = targetLine(id, ss);
    if (tg) {
      series.push(targetSeries(false, tg));
      data.push(s.t.map(() => tg.price));
    }
    const u = new uPlot({
      width: box.clientWidth, height: 84,
      padding: [4, 2, 2, 2],
      legend: { show: false },
      cursor: { y: false, points: { size: 6 }, drag: { x: false, y: false } },
      select: { show: false },
      scales: { x: { time: true } },
      axes: [{ show: false }, { show: false }],
      plugins: [eventsPlugin(false)],
      series,
      hooks: {
        setCursor: [(u) => {
          const i = u.cursor.idx;
          if (!nowEl || !subT) return;
          if (i == null) { nowEl.textContent = restore; subT.textContent = ''; return; }
          const v = state.size === 'min' ? s.min[i] : ss.data[i] ?? s.min[i];
          nowEl.textContent = fmtG(v);
          subT.textContent = daily ? `${fmtDate(s.t[i])} 평균` : fmtTime(s.t[i]);
        }],
      },
    }, data, box);
    charts.set(card, u);
  }

  // ---------- detail dialog ----------
  let dlgChart = null;
  function openDetail(id) {
    const it = state.items.find((x) => x.id === id);
    if (!it) return;
    const st = itemStats(it);
    const s = st.s;
    const sig = st.sig;
    const dlg = $('detail');
    const title = $('dlgTitle');
    title.innerHTML = '';
    title.appendChild(iconEl(it));
    const t = document.createElement('div');
    t.innerHTML = `<b>${esc(it.name)}</b> ${qualityBadge(it, true)}<div style="font-size:12px;color:var(--muted)">${esc(it.category)} · item ${it.id}</div>`;
    title.appendChild(t);
    title.insertAdjacentHTML('beforeend', sigPill(sig));

    const range = RANGES.find((r) => r.key === state.range);
    const L = (k) => latestVal(it.id, k);
    const vals = s ? s.min.filter((v) => v != null) : [];
    const lo = vals.length ? Math.min(...vals) : null;
    const hi = vals.length ? Math.max(...vals) : null;

    let perDay = null;
    if (s) {
      let units = 0, secs = 0, days = 0;
      for (let i = 0; i < s.t.length; i++) {
        if (s.sold[i] == null) continue;
        if (range.src === 'daily') { units += s.sold[i]; days += 1; }
        else if (i > 0) { units += s.sold[i]; secs += s.t[i] - s.t[i - 1]; }
      }
      if (range.src === 'daily' && days) perDay = units / days;
      else if (secs > 0) perDay = (units / secs) * DAY;
    }
    const sz = sizeInfo();
    const mine = tsmFor(it.id);
    const box = (k, v, tip) => `<div${tip ? ` title="${esc(tip)}"` : ''}><small>${k}${tip ? ' ⓘ' : ''}</small><b>${v}</b></div>`;
    const usualTg = s ? targetLine(it.id, sizeSeries(s)) : null;
    const season = seasonFor(it, sig.band?.med ?? usualTg?.med);
    const seasonTip = season && (season.own ? [
      `지난 ${SEASON_REF.label} 시작 6주(8/20~9/30)에 내가 거래한 평균가 ${fmtG(season.own.peak)}`,
      `(11월 ${fmtG(season.own.base)} · 지금 평소가 ${fmtG(season.top / season.r)}의 ×${season.r.toFixed(2)})`,
      '지난 시즌이 반복된다는 가정의 대략치입니다.',
    ] : [
      `이 품목은 지난 시즌 거래가 없어 ${season.from}를 씀: 지금 평소가 ${fmtG(season.top / season.r)} × ${season.r.toFixed(2)}`,
      '(배수 = 같은 분류 품목들의 시즌 초 거래가 ÷ 11월 거래가). 지난 시즌이 반복된다는 가정의 대략치입니다.',
    ]).join('\n');

    // buy guide block
    let guide = '';
    if (sig.band) {
      const trendTxt = sig.trend == null ? '판단 보류 (10일 이상 필요)'
        : sig.trend < RULES.trendFloor ? `<span class="c-high">하락 추세 (${fmtPct(sig.trend - 1)}) · 매수 기준에 반영</span>`
        : sig.trend > 1.03 ? `<span class="c-buy">상승 추세 (${fmtPct(sig.trend - 1)})</span>` : `보합 (${fmtPct(sig.trend - 1)})`;
      guide = `<div class="dlg-guide">
        <div class="gl-row"><span class="dot s-strong"></span><span>적극 매수</span><b>${fmtG(sig.strong)} 이하</b><em>평소가에 되팔면 수수료 빼고 20% 이상</em></div>
        <div class="gl-row"><span class="dot s-buy"></span><span>매수</span><b>${fmtG(sig.buy)} 이하</b><em>평소가에 되팔면 수수료 빼고 10% 이상</em></div>
        <div class="gl-row"><span class="dot s-hold"></span><span>보통</span><b>${fmtG(sig.buy)} ~ ${fmtG(sig.high)}</b><em>평소가(중앙값) ${fmtG(sig.band.med)}</em></div>
        <div class="gl-row"><span class="dot s-sell"></span><span>판매 적기</span><b>최저가 ${fmtG(sig.sellLine)} 이상</b><em>보유분은 이 가격 이상일 때 올리기 (14일 상위 25%)</em></div>
        <div class="gl-meta">기준: <b>${sz.long}</b> · 14일 ${fmtN(sig.band.n)}개 기록 · 추세 ${trendTxt}</div>
      </div>`;
    } else {
      guide = `<div class="dlg-guide muted">${sig.key === 'thin' ? `지금 매물이 ${sz.label}개보다 적어서 ${sz.long} 기준을 쓸 수 없습니다. 살 수량을 줄여 보세요.` : '매수 기준은 2일치 기록이 쌓이면 계산됩니다.'}</div>`;
    }
    $('dlgGuide').innerHTML = guide;

    $('dlgStats').innerHTML = [
      box(`지금 ${sz.long}`, fmtG(sig.B ?? L(sz.key))),
      box('평소보다', sig.vsMed == null ? '–' : `<span class="${sig.vsMed < 0 ? 'c-buy' : 'c-high'}">${fmtPct(sig.vsMed)}</span>`),
      box('평소가에 되팔면', sig.resell == null ? '–' : `<span class="${sig.resell > 0 ? 'c-buy' : 'c-high'}">${fmtPct(sig.resell)}</span>`, '지금 사서 평소 가격(14일·28일 중앙값 중 낮은 값)에 팔 때 수수료 5% 뺀 순이익'),
      box('최저가 / 시장가', `${fmtG(L('min'))} / ${fmtG(L('mv'))}`, '시장가 = 가장 싼 15~30% 물량의 평균'),
      box('500 / 1천 / 5천개 평균', `${fmtG(L('p500'))} / ${fmtG(L('p1000'))} / ${fmtG(L('p5000'))}`, '싼 것부터 그 수량만큼 살 때의 평균 단가'),
      box(`${range.label} 최저 / 최고`, `${fmtG(lo)} / ${fmtG(hi)}`),
      ...(() => {
        const w = swingFor(it.id);
        return w ? [box('싼 때 사서 되팔면', `<span class="${w.good ? 'c-buy' : ''}">${fmtPct(w.margin)}${w.good ? ' ↕' : ''}</span>`, swingWhy(w))] : [];
      })(),
      box('수량 / 매물',`${fmtN(L('qty'))} / ${fmtN(L('n'))}`),
      box('최저가 +5% 이내', fmtN(L('w5')), '최저가 근처에 쌓인 물량 (벽)'),
      box('하루 판매 추정', perDay == null ? '수집 중' : `${fmtN(perDay)}개 이상`, '스냅샷 사이에 사라진 싼 매물로 추정한 하한값'),
      ...(season ? [box('시즌 시작 예상 상단',
        season.r < 1.05 ? `<span class="muted">${season.own ? `이미 지난 시즌 초(${fmtG(season.top)}) 이상` : `지난 시즌엔 안 오름 (×${season.r.toFixed(2)})`}</span>`
          : `<span class="c-season">~${fmtG(season.top)}</span> <small>×${season.r.toFixed(1)}</small>`, seasonTip)] : []),
      ...(mine ? [
        box('내 매입 (30일)', mine.buy30 ? `${fmtG(mine.buy30)} · ${fmtN(mine.b30q)}개` : '없음', 'TSM 기록, 경매장 구매만'),
        box('내 판매 (30일)', mine.sell30 ? `${fmtG(mine.sell30)} · ${fmtN(mine.s30q)}개` : '없음', 'TSM 기록, 수수료 빼기 전 판매가'),
      ] : []),
    ].join('');

    const evLink = gh ? ` <a href="https://github.com/${gh.owner}/${gh.repo}/actions/workflows/add-event.yml" target="_blank" rel="noopener">이벤트 추가 ↗</a>` : '';
    $('dlgFoot').innerHTML = `<a href="https://www.wowhead.com/ko/item=${it.id}" target="_blank" rel="noopener">Wowhead에서 보기 ↗</a>${evLink}
      <span>${range.src === 'daily' ? '90일 이상은 하루 평균값으로 표시됩니다.' : '드래그해서 확대, 더블클릭으로 원래대로.'} 주황 점선 = 이벤트(패치·시즌 등)</span>`;

    if (dlgChart) { dlgChart.destroy(); dlgChart = null; }
    const cbox = $('dlgChart');
    cbox.innerHTML = '';
    if (!dlg.open) dlg.showModal();
    if (!s || s.t.length < 2) {
      cbox.innerHTML = '<div class="nodata" style="height:320px">이 기간의 기록이 아직 없습니다</div>';
      return;
    }
    const axis = { stroke: css('--muted'), grid: { stroke: css('--line-soft'), width: 1 }, ticks: { stroke: css('--line'), width: 1 } };
    const ss = sizeSeries(s);
    const series = seriesOpts(true, ss.key);
    const data = [s.t, s.min, ss.data];
    const flat = (v) => s.t.map(() => v);
    if (sig.band) {
      series.push({ label: '평소가', stroke: css('--faint'), width: 1, dash: [2, 4], value: (u, v) => fmtG(v), points: { show: false } });
      data.push(flat(sig.band.med));
    }
    const tg = targetLine(it.id, ss);
    if (tg) {
      series.push(targetSeries(true, tg));
      data.push(flat(tg.price));
    }
    if (season && season.r >= 1.05) {
      series.push({ label: `시즌 시작 예상 상단 (×${season.r.toFixed(1)})`, stroke: css('--season'), width: 1.2, dash: [3, 3],
        value: (u, v) => fmtG(v), points: { show: false } });
      data.push(flat(season.top));
    }
    if (mine?.buy30) {
      series.push({ label: '내 매입(30일)', stroke: css('--mine'), width: 1.2, dash: [8, 3], value: (u, v) => fmtG(v), points: { show: false } });
      data.push(flat(mine.buy30));
    }
    dlgChart = new uPlot({
      width: cbox.clientWidth, height: 320,
      cursor: { y: false, drag: { x: true, y: false } },
      scales: { x: { time: true } },
      plugins: [eventsPlugin(true)],
      series,
      axes: [
        { ...axis, values: (u, ts) => ts.map((t) => (state.range === '1d' ? fmtTime(t, false) : fmtDate(t))) },
        { ...axis, size: 64, values: (u, vs) => vs.map((v) => fmtG(v)) },
      ],
    }, data, cbox);
  }

  // ---------- TSM dialog ----------
  function renderTSMStatus() {
    const el = $('tsmStatus');
    const T = state.tsm;
    $('tsmClear').hidden = !T;
    $('tsmBtn').classList.toggle('on', !!T);
    if (!T) { el.textContent = '아직 불러온 기록이 없습니다.'; return; }
    const tracked = state.items.filter((it) => T.items[it.id]).length;
    el.innerHTML = `불러온 시각 ${fmtTime(T.importedAt)} · 거래 ${fmtN(T.rows)}건 · 추적 품목 중 <b>${tracked}개</b>에 내 기록이 있습니다.` +
      (T.v === 2 ? '' : '<br><b>시즌 시작 예상 상단</b>을 보려면 TSM 파일을 한 번 더 불러오세요.');
  }

  // ---------- wiring ----------
  async function refresh(full) {
    if (full) fileCache.clear();
    const [items, latest, meta, signals, events] = await Promise.all([
      fetch('items.json', { cache: 'no-cache' }).then((r) => r.json()).catch(() => null),
      getJSON('latest.json', true),
      getJSON('meta.json', true),
      getJSON('signals.json', true),
      fetch('events.json', { cache: 'no-cache' }).then((r) => (r.ok ? r.json() : null)).catch(() => null),
    ]);
    state.events = parseEvents(events);
    if (items) {
      state.items = items.items || [];
      state.categories = items.categories || [];
    }
    state.latest = latest;
    state.meta = meta || {};
    state.signals = signals;
    renderStatus();
    renderTabs();
    renderRanges();
    renderSizes();
    await loadSeries();
    renderGrid();
  }

  function init() {
    $('sort').value = state.sort;
    if (gh) {
      const a = $('addBtn');
      a.href = `https://github.com/${gh.owner}/${gh.repo}/actions/workflows/manage-items.yml`;
      a.hidden = false;
    }
    $('tabs').addEventListener('click', (e) => {
      const b = e.target.closest('[data-tab]');
      if (!b) return;
      state.tab = b.dataset.tab; save('tab', state.tab);
      renderTabs(); renderGrid();
    });
    $('ranges').addEventListener('click', async (e) => {
      const b = e.target.closest('[data-range]');
      if (!b) return;
      state.range = b.dataset.range; save('range', state.range);
      renderRanges();
      await loadSeries();
      renderGrid();
    });
    $('sizes').addEventListener('click', (e) => {
      const b = e.target.closest('[data-size]');
      if (!b) return;
      state.size = b.dataset.size; save('size', state.size);
      renderSizes(); renderGrid();
    });
    $('onlyBuy').addEventListener('change', (e) => {
      state.onlyBuy = e.target.checked; save('onlyBuy', state.onlyBuy ? '1' : '');
      renderGrid();
    });
    $('sort').addEventListener('change', (e) => { state.sort = e.target.value; save('sort', state.sort); renderGrid(); });
    let tmr;
    $('search').addEventListener('input', (e) => {
      clearTimeout(tmr);
      tmr = setTimeout(() => { state.q = e.target.value; renderGrid(); }, 120);
    });
    $('grid').addEventListener('click', (e) => {
      const c = e.target.closest('.card');
      if (c) openDetail(+c.dataset.id);
    });
    $('grid').addEventListener('keydown', (e) => {
      const c = e.target.closest('.card');
      if (c && (e.key === 'Enter' || e.key === ' ')) { e.preventDefault(); openDetail(+c.dataset.id); }
    });
    for (const [dlgId, closeId] of [['detail', 'dlgClose'], ['tsmDlg', 'tsmClose']]) {
      $(closeId).addEventListener('click', () => $(dlgId).close());
      $(dlgId).addEventListener('click', (e) => { if (e.target === e.currentTarget) e.currentTarget.close(); });
    }
    // 'close' fires asynchronously: if another item was opened meanwhile, keep its chart
    $('detail').addEventListener('close', () => {
      if (!$('detail').open && dlgChart) { dlgChart.destroy(); dlgChart = null; }
    });
    $('reloadBtn').addEventListener('click', () => refresh(true));

    $('tsmBtn').classList.toggle('on', !!state.tsm);
    $('tsmBtn').addEventListener('click', () => { renderTSMStatus(); $('tsmDlg').showModal(); });
    $('tsmFile').addEventListener('change', async (e) => {
      const f = e.target.files[0];
      if (!f) return;
      $('tsmStatus').textContent = '읽는 중…';
      try {
        const parsed = parseTSM(await f.text());
        if (!parsed.realms) throw new Error('TSM 거래 기록(csvBuys/csvSales)을 찾지 못했습니다. TradeSkillMaster.lua 파일이 맞는지 확인하세요.');
        state.tsm = parsed;
        try { localStorage.setItem('wm.tsm', JSON.stringify(parsed)); } catch { /* storage full/blocked: keep for this visit */ }
        renderTSMStatus();
        renderGrid();
      } catch (err) {
        $('tsmStatus').textContent = err.message;
      }
      e.target.value = '';
    });
    $('tsmClear').addEventListener('click', () => {
      state.tsm = null;
      try { localStorage.removeItem('wm.tsm'); } catch { /* ignore */ }
      renderTSMStatus();
      renderGrid();
    });

    let rt;
    window.addEventListener('resize', () => {
      clearTimeout(rt);
      rt = setTimeout(() => {
        for (const [card, u] of charts) {
          const box = card.querySelector('.c-chart');
          if (box) u.setSize({ width: box.clientWidth, height: 84 });
        }
        if (dlgChart) dlgChart.setSize({ width: $('dlgChart').clientWidth, height: 320 });
      }, 120);
    });
    setInterval(() => { if (!document.hidden) refresh(true); }, 10 * 60 * 1000);

    refresh(false);
  }

  if (typeof uPlot === 'undefined') {
    document.getElementById('status').textContent = '차트 라이브러리를 불러오지 못했습니다. 새로고침 해보세요.';
  } else {
    init();
  }
})();
