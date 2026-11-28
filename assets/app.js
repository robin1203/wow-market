/* WoW 시세판 — reads CSV/JSON written by scripts/collect.py and draws price charts. */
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
  const RANGES = [
    { key: '1d', label: '24시간', days: 1, src: 'hourly' },
    { key: '7d', label: '7일', days: 7, src: 'hourly' },
    { key: '14d', label: '14일', days: 14, src: 'hourly' },
    { key: '30d', label: '30일', days: 30, src: 'hourly' },
    { key: '90d', label: '90일', days: 90, src: 'daily' },
    { key: '365d', label: '1년', days: 365, src: 'daily' },
  ];

  const SERIES_KEYS = ['min', 'p500', 'qty', 'mv', 'sold'];
  // latest.json stores each item as an array; `fields` names the columns (older files had only 4).
  const LEGACY_FIELDS = ['min', 'p500', 'qty', 'n'];
  function latestVal(id, key) {
    const row = state.latest?.items?.[id];
    if (!row) return null;
    const i = (state.latest.fields || LEGACY_FIELDS).indexOf(key);
    return i < 0 ? null : row[i] ?? null;
  }

  const $ = (id) => document.getElementById(id);
  const state = {
    items: [], categories: [], meta: {}, latest: null,
    tab: load('tab', '전체'), range: load('range', '14d'), sort: load('sort', 'default'), q: '',
    series: new Map(), // id -> {t:[], min:[], p500:[], qty:[]}
  };
  const charts = new Map(); // card element -> uPlot
  const fileCache = new Map();

  function load(k, d) { try { return localStorage.getItem('wm.' + k) || d; } catch { return d; } }
  function save(k, v) { try { localStorage.setItem('wm.' + k, v); } catch { /* private mode */ } }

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

  // ---------- fetching ----------
  async function getText(path, fresh) {
    const key = path;
    if (!fresh && fileCache.has(key)) return fileCache.get(key);
    const bust = fresh ? `?v=${Math.floor(Date.now() / 60000)}` : '';
    const p = fetch(DATA + path + bust, { cache: fresh ? 'no-cache' : 'default' })
      .then((r) => (r.ok ? r.text() : null))
      .catch(() => null);
    fileCache.set(key, p);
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
      if (!e) s.set(id, (e = { t: [], min: [], p500: [], qty: [], mv: [], sold: [] }));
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
          if (t < from) continue;
          push(+row.id, t, row);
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
          if (t < from) continue;
          push(+row.id, t, row);
        }
      });
      // finish the line with the latest snapshot so "now" is visible on long ranges
      if (state.latest) {
        for (const id of Object.keys(state.latest.items || {})) {
          push(+id, state.latest.ts, { min: latestVal(id, 'min'), p500: latestVal(id, 'p500'),
            qty: latestVal(id, 'qty'), mv: latestVal(id, 'mv'), sold: null });
        }
      }
    }
    for (const e of s.values()) {
      const idx = e.t.map((_, i) => i).sort((a, b) => e.t[a] - e.t[b]);
      for (const k of ['t', ...SERIES_KEYS]) e[k] = idx.map((i) => e[k][i]);
    }
    state.series = s;
  }

  // ---------- rendering ----------
  function itemStats(it) {
    const cur = state.latest?.items?.[it.id];
    const s = state.series.get(it.id);
    const now = cur ? cur[0] : null;
    let chg = null;
    if (s && s.min.length > 1 && now != null) {
      const first = s.min.find((v) => v != null);
      if (first) chg = (now - first) / first;
    }
    return { cur, now, chg, s };
  }

  function visibleItems() {
    const q = state.q.trim().toLowerCase();
    let list = state.items.filter((it) =>
      (state.tab === '전체' || it.category === state.tab) &&
      (!q || it.name.toLowerCase().includes(q) || String(it.id).includes(q)));
    const st = new Map(list.map((it) => [it.id, itemStats(it)]));
    const by = {
      name: (a, b) => a.name.localeCompare(b.name, 'ko') || (a.rank || 0) - (b.rank || 0),
      up: (a, b) => (st.get(b.id).chg ?? -Infinity) - (st.get(a.id).chg ?? -Infinity),
      down: (a, b) => (st.get(a.id).chg ?? Infinity) - (st.get(b.id).chg ?? Infinity),
      price: (a, b) => (st.get(b.id).now ?? -1) - (st.get(a.id).now ?? -1),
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

  function rankBadge(it) {
    return it.rank ? `<span class="rank r${it.rank}">품질 ${it.rank}</span>` : '';
  }

  function chgHTML(chg) {
    if (chg == null) return '<span class="chg flat">–</span>';
    const p = chg * 100;
    const cls = Math.abs(p) < 0.5 ? 'flat' : p > 0 ? 'up' : 'down';
    const arrow = cls === 'up' ? '▲' : cls === 'down' ? '▼' : '';
    return `<span class="chg ${cls}">${arrow}${Math.abs(p).toFixed(1)}%</span>`;
  }

  function renderTabs() {
    const counts = {};
    state.items.forEach((it) => { counts[it.category] = (counts[it.category] || 0) + 1; });
    const cats = ['전체', ...state.categories.filter((c) => counts[c])];
    for (const c of Object.keys(counts)) if (!cats.includes(c)) cats.push(c);
    if (!cats.includes(state.tab)) state.tab = '전체';
    $('tabs').innerHTML = cats.map((c) =>
      `<button role="tab" data-tab="${c}" aria-selected="${c === state.tab}">${c}<span class="count">${c === '전체' ? state.items.length : counts[c]}</span></button>`).join('');
  }

  function renderRanges() {
    $('ranges').innerHTML = RANGES.map((r) =>
      `<button data-range="${r.key}" aria-pressed="${r.key === state.range}">${r.label}</button>`).join('');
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
    const grid = $('grid');
    grid.innerHTML = '';
    const { list, st } = visibleItems();
    const empty = $('empty');
    if (!list.length) {
      empty.hidden = false;
      empty.textContent = state.items.length ? '조건에 맞는 품목이 없습니다.' : 'items.json에 품목이 없습니다.';
      return;
    }
    empty.hidden = true;
    const grouped = state.tab === '전체' && state.sort === 'default' && !state.q;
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
    // draw charts after layout so widths are known
    requestAnimationFrame(() => {
      grid.querySelectorAll('.card').forEach((card) => drawCardChart(card));
    });
  }

  function cardEl(it, s) {
    const card = document.createElement('article');
    card.className = 'card';
    card.tabIndex = 0;
    card.dataset.id = it.id;
    const head = document.createElement('div');
    head.className = 'c-head';
    head.appendChild(iconEl(it));
    const nm = document.createElement('div');
    nm.className = 'c-name';
    nm.innerHTML = `<b title="${it.name}">${it.name}</b><small>${rankBadge(it)}${it.id}</small>`;
    head.appendChild(nm);
    card.appendChild(head);

    const price = document.createElement('div');
    price.className = 'c-price';
    price.innerHTML = s.cur
      ? `<span class="now">${fmtG(s.now)}</span>${chgHTML(s.chg)}`
      : '<span class="now" style="color:var(--faint)">매물 없음</span>';
    card.appendChild(price);

    const sub = document.createElement('div');
    sub.className = 'c-sub';
    sub.innerHTML = s.cur
      ? `<span>500개 평균 ${fmtG(s.cur[1])}</span><span>수량 ${fmtN(s.cur[2])}</span><span class="hover-t"></span>`
      : '<span>최근 스냅샷에 매물이 없었습니다</span><span class="hover-t"></span>';
    card.appendChild(sub);

    const ch = document.createElement('div');
    if (s.s && s.s.t.length > 1) ch.className = 'c-chart';
    else { ch.className = 'nodata'; ch.textContent = '이 기간의 기록이 아직 없습니다'; }
    card.appendChild(ch);
    return card;
  }

  function seriesOpts(big) {
    const daily = RANGES.find((r) => r.key === state.range)?.src === 'daily';
    return [
      { label: daily ? '날짜' : '시각', value: (u, t) => (t == null ? '–' : daily ? fmtDate(t) : fmtTime(t)) },
      { label: '최저가', stroke: css('--min'), width: big ? 2 : 1.5, value: (u, v) => fmtG(v),
        fill: big ? undefined : css('--min') + '18' },
      { label: '500개 평균', stroke: css('--p500'), width: 1.2, dash: [4, 3], value: (u, v) => fmtG(v) },
    ];
  }

  function drawCardChart(card) {
    const id = +card.dataset.id;
    const s = state.series.get(id);
    const box = card.querySelector('.c-chart');
    if (!s || !box) return;
    const nowEl = card.querySelector('.now');
    const subT = card.querySelector('.hover-t');
    const it = state.items.find((x) => x.id === id);
    const st = itemStats(it);
    const daily = RANGES.find((r) => r.key === state.range).src === 'daily';
    const u = new uPlot({
      width: box.clientWidth, height: 92,
      padding: [4, 2, 2, 2],
      legend: { show: false },
      cursor: { y: false, points: { size: 6 }, drag: { x: false, y: false } },
      select: { show: false },
      scales: { x: { time: true } },
      axes: [{ show: false }, { show: false }],
      series: seriesOpts(false),
      hooks: {
        setCursor: [(u) => {
          const i = u.cursor.idx;
          if (i == null) {
            nowEl.textContent = fmtG(st.now);
            subT.textContent = '';
          } else {
            nowEl.textContent = fmtG(s.min[i]);
            subT.textContent = daily ? `${fmtDate(s.t[i])} 평균` : fmtTime(s.t[i]);
          }
        }],
      },
    }, [s.t, s.min, s.p500], box);
    charts.set(card, u);
  }

  // ---------- detail dialog ----------
  let dlgChart = null;
  function openDetail(id) {
    const it = state.items.find((x) => x.id === id);
    if (!it) return;
    const st = itemStats(it);
    const s = st.s;
    const dlg = $('detail');
    const title = $('dlgTitle');
    title.innerHTML = '';
    title.appendChild(iconEl(it));
    const t = document.createElement('div');
    t.innerHTML = `<b>${it.name}</b><div style="font-size:12px;color:var(--muted)">${rankBadge(it)}${it.category} · item ${it.id}</div>`;
    title.appendChild(t);

    const range = RANGES.find((r) => r.key === state.range);
    const vals = s ? s.min.filter((v) => v != null) : [];
    const lo = vals.length ? Math.min(...vals) : null;
    const hi = vals.length ? Math.max(...vals) : null;
    const avg = vals.length ? vals.reduce((a, b) => a + b, 0) / vals.length : null;
    const L = (k) => latestVal(it.id, k);
    // Estimated units bought per day (lower bound: listings posted and bought between two
    // snapshots are never seen). Hourly rows hold per-snapshot counts, daily rows per-day sums.
    let perDay = null;
    if (s) {
      let units = 0, secs = 0, days = 0;
      for (let i = 0; i < s.t.length; i++) {
        if (s.sold[i] == null) continue;
        if (range.src === 'daily') { units += s.sold[i]; days += 1; }
        else if (i > 0) { units += s.sold[i]; secs += s.t[i] - s.t[i - 1]; } // span this estimate covers
      }
      if (range.src === 'daily' && days) perDay = units / days;
      else if (secs > 0) perDay = (units / secs) * DAY;
    }
    const tip = (t) => ` title="${t}"`;
    $('dlgStats').innerHTML = [
      ['현재 최저가', fmtG(st.now)],
      ['시장가', fmtG(L('mv')), '가장 싼 15~30% 물량의 평균 (최저가 한두 개에 흔들리지 않는 가격)'],
      ['500개 / 1000개 평균', `${fmtG(L('p500'))} / ${fmtG(L('p1000'))}`, '싼 것부터 그 수량만큼 살 때의 평균 단가'],
      [`${range.label} 최저 / 최고`, `${fmtG(lo)} / ${fmtG(hi)}`],
      [`${range.label} 평균`, fmtG(avg)],
      ['변동', chgHTML(st.chg)],
      ['수량 / 매물', `${fmtN(L('qty'))} / ${fmtN(L('n'))}`],
      ['최저가 +5% 이내 수량', fmtN(L('w5')), '이 가격대에 쌓인 물량 (벽 두께)'],
      ['하루 판매 추정', perDay == null ? '수집 중' : `${fmtN(perDay)}개 이상`,
        '스냅샷 사이에 사라진 싼 매물로 추정한 하한값. 두 스냅샷 사이에 올라왔다 팔린 물량은 보이지 않습니다.'],
    ].map(([k, v, t]) => `<div${t ? tip(t) : ''}><small>${k}${t ? ' ⓘ' : ''}</small><b>${v}</b></div>`).join('');

    $('dlgFoot').innerHTML = `<a href="https://www.wowhead.com/ko/item=${it.id}" target="_blank" rel="noopener">Wowhead에서 보기 ↗</a>
      <span>${range.src === 'daily' ? '90일 이상은 하루 평균값으로 표시됩니다.' : '드래그해서 확대, 더블클릭으로 원래대로.'}</span>`;

    if (dlgChart) { dlgChart.destroy(); dlgChart = null; }
    const box = $('dlgChart');
    box.innerHTML = '';
    if (!dlg.open) dlg.showModal();
    if (!s || s.t.length < 2) {
      box.innerHTML = '<div class="nodata" style="height:340px">이 기간의 기록이 아직 없습니다</div>';
      return;
    }
    const axis = { stroke: css('--muted'), grid: { stroke: css('--line-soft'), width: 1 }, ticks: { stroke: css('--line'), width: 1 } };
    dlgChart = new uPlot({
      width: box.clientWidth, height: 340,
      cursor: { y: false, drag: { x: true, y: false } },
      scales: { x: { time: true } },
      series: seriesOpts(true),
      axes: [
        { ...axis, values: (u, ts) => ts.map((t) => (state.range === '1d' ? fmtTime(t, false) : fmtDate(t))) },
        { ...axis, size: 64, values: (u, vs) => vs.map((v) => fmtG(v)) },
      ],
    }, [s.t, s.min, s.p500], box);
  }

  // ---------- wiring ----------
  async function refresh(full) {
    if (full) fileCache.clear();
    const [items, latest, meta] = await Promise.all([
      fetch('items.json', { cache: 'no-cache' }).then((r) => r.json()).catch(() => null),
      getJSON('latest.json', true),
      getJSON('meta.json', true),
    ]);
    if (items) {
      state.items = items.items || [];
      state.categories = items.categories || [];
    }
    state.latest = latest;
    state.meta = meta || {};
    renderStatus();
    renderTabs();
    renderRanges();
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
    $('dlgClose').addEventListener('click', () => $('detail').close());
    $('detail').addEventListener('click', (e) => { if (e.target === e.currentTarget) e.currentTarget.close(); });
    $('detail').addEventListener('close', () => { if (dlgChart) { dlgChart.destroy(); dlgChart = null; } });
    $('reloadBtn').addEventListener('click', () => refresh(true));

    // keep charts sized to their cards
    let rt;
    window.addEventListener('resize', () => {
      clearTimeout(rt);
      rt = setTimeout(() => {
        for (const [card, u] of charts) {
          const box = card.querySelector('.c-chart');
          if (box) u.setSize({ width: box.clientWidth, height: 92 });
        }
        if (dlgChart) dlgChart.setSize({ width: $('dlgChart').clientWidth, height: 340 });
      }, 120);
    });
    // re-check every 10 minutes while the page stays open
    setInterval(() => { if (!document.hidden) refresh(true); }, 10 * 60 * 1000);

    refresh(false);
  }

  if (typeof uPlot === 'undefined') {
    document.getElementById('status').textContent = '차트 라이브러리를 불러오지 못했습니다. 새로고침 해보세요.';
  } else {
    init();
  }
})();
