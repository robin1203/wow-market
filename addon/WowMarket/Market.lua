-- WowMarket: "시세판" tab inside the auction house.
--
-- Scans every tracked commodity (one search at a time, respecting the AH throttle), works out how
-- many units are worth buying right now and the expected profit, and lists them best-first.
-- Buying is two clicks per item — [구매 검토] then [구매 확정] — because Blizzard only allows
-- purchases from a real click. Nothing is ever bought automatically.
--
-- Rule per item (see README "경매장 탭"):
--   sell value  = usual lowest price (lower of the 14/28-day medians of the cheapest listing) × 0.95
--                 or, for ore with recorded prospecting yields, the processing value if higher
--   max buy     = sell value / (1 + target net margin)
--   buy         = every listed unit at or below max buy (no quantity limit)
--                 minus what you already hold (TSM all characters + warband bank)
--   profit      = units × sell value − cost

local ADDON_NAME, ns = ...

local ROWS = 13
local ROW_H = 22
local SCAN_TIMEOUT = 6     -- seconds to wait for one search before moving on
local RESCAN_AFTER = 600   -- a tab re-open rescans if the last scan is older than this
local SORTS = { { sortOrder = (Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0, reverseSort = false } }
-- share: the part of region-wide daily sales you can expect to capture (you compete with other sellers)
-- minDaily: items selling fewer units per day than this are "판매 느림" and ranked below real buys
-- seasonNet: target return for 시즌 매수 (held for months, priced off a one-season guess → higher bar)
-- holdNet: [재고] keeps an item for the season when the season guess beats selling now by this much.
--   Separate from seasonNet: a high bar for buying more must not turn into "sell what you have"
-- items selling under half of minDaily are hidden from the buy list and never scanned
local MDEFAULTS = { net = 10, seasonNet = 30, holdNet = 30, days = 3, holdWarn = 30, process = true, duration = 2, share = 25, minDaily = 50 }
local HIDE_BELOW = 0.5
local PROCESS_MARGIN = 0.03      -- prospecting must beat selling by this much to be recommended
-- [다시 조회] skips items whose latest collected lowest price is this far above max buy (they are
-- almost surely not a buy). Only when the collected data is fresh; picking a skipped item scans it.
local SKIP_ABOVE = 1.20
local SKIP_DATA_AGE = 3 * 3600
local SELL_TIERS = 5 -- price buttons in the sell box (click = use that price)
local REUSE_SEARCH = 120 -- seconds: a search this recent (ours or another addon's) isn't repeated by a full scan

local M = {}
ns.market = M

local frame          -- tab content
local rows = {}
local results = {}   -- itemID -> analysis
local order = {}     -- sorted itemIDs
local offset = 0
local selected
local lastScanAt = 0

local function mdb()
  local db = ns.db()
  db.market = db.market or {}
  for k, v in pairs(MDEFAULTS) do if db.market[k] == nil then db.market[k] = v end end
  db.market.skipCats = db.market.skipCats or {} -- [category] = true: hidden from the buy list, never scanned
  return db.market
end

local fmtG, color, grey = ns.fmtG, ns.color, ns.grey

local function money(c)
  return c and GetMoneyString(math.floor(c + 0.5), true) or "–"
end
-- totals in whole gold ("33,910g"): silver and copper are noise at these sizes
local function gold(c)
  return c and (BreakUpLargeNumbers(math.floor(c / 10000 + 0.5)) .. "g") or "–"
end

-- ------------------------------------------------------------------ what you already hold
-- Shown as days of your sales next to the name (보유N일); it does not limit the quantity.
-- TSM (all characters: bags, bank, mail, auctions) + warband bank; without TSM this character only.
local function inventoryCount(id)
  local ok, withWarband = pcall(C_Item.GetItemCount, id, true, false, true, true)
  local ok2, charOnly = pcall(C_Item.GetItemCount, id, true, false, true, false)
  withWarband = ok and withWarband or 0
  charOnly = ok2 and charOnly or 0
  local warband = math.max(0, withWarband - charOnly)
  if TSM_API and TSM_API.GetPlayerTotals then
    local okT, a, b, c, d = pcall(TSM_API.GetPlayerTotals, "i:" .. id)
    if okT and type(a) == "number" then
      return (a or 0) + (b or 0) + (c or 0) + (d or 0) + warband, true
    end
  end
  return withWarband, false
end

-- AH purchases land in the mailbox, which inventory may not see yet: remember this session's buys
-- until the inventory count catches up.
local sessionBuys = {} -- id -> { base = inventory before, qty = bought so far, at = time }
local function held(id)
  local n, viaTSM = inventoryCount(id)
  local b = sessionBuys[id]
  if b then
    if n >= b.base + b.qty or time() - b.at > 3600 then
      sessionBuys[id] = nil
    else
      return b.base + b.qty, viaTSM
    end
  end
  return n, viaTSM
end
-- base = inventory count taken before the purchase started (so it can't already include it)
local function noteBuy(id, qty, base)
  local b = sessionBuys[id]
  if b then
    b.qty, b.at = b.qty + qty, time()
  else
    sessionBuys[id] = { base = base or (inventoryCount(id)), qty = qty, at = time() }
  end
end

-- A purchase takes the cheapest listings first: remove them from the last scan so the list is
-- right immediately, without waiting for the next search to come back.
local function consumeLots(id, qty)
  local L = ns.live[id]
  if not L then return end
  local need = qty
  while need > 0 and L.lots[1] do
    local lot = L.lots[1]
    local take = math.min(lot[2], need)
    lot[2] = lot[2] - take
    need = need - take
    L.total = math.max(0, (L.total or 0) - take)
    if lot[2] <= 0 then table.remove(L.lots, 1) end
  end
end

-- ------------------------------------------------------------------ analysis
local function analyze(id)
  local cfg = mdb()
  local it, prov = ns.resolveItem(id)
  local r = { id = id, prov = prov, name = (it and it.n) or C_Item.GetItemNameByID(id) or ("item " .. id), rank = it and it.r }
  if not it or not it.b or not it.b.min then
    r.state = "nobase"
    return r
  end
  local net = cfg.net / 100
  -- what you can realistically sell at: the usual lowest price, pulled down by a falling trend
  -- (for TSM provisional data trend = market / 60-day historical, so this becomes the current market)
  local trend = it.t and math.min(1, it.t) or 1
  local sellRef = math.floor(it.b.min[3] * trend + 0.5)
  r.trend = it.t
  local unitValue = sellRef * (1 - ns.AH_CUT)
  local pv = cfg.process and ns.processValue(id) or nil
  if pv and pv > unitValue then
    unitValue = pv
    r.viaProcess = true
  end
  local maxBuy = math.floor(unitValue / (1 + net))
  r.sellRef, r.unitValue, r.maxBuy = sellRef, unitValue, maxBuy
  -- known to sell far too little (under half the minimum): hidden from the list, not scanned
  local perDay, perDayTSM, perDayUs = ns.soldPerDay(id)
  r.lowVolume = perDay and perDay < cfg.minDaily * HIDE_BELOW or false

  local L = ns.live[id]
  if not L or time() - L.at > ns.LIVE_TTL then
    r.state = "unscanned"
    r.min = it.cur and it.cur.min
    r.prelim = r.min and (unitValue / r.min - 1) or nil
    return r
  end

  local myPerDay = perDay and perDay > 0 and perDay * cfg.share / 100 or nil -- what you can sell per day
  -- No quantity limit: everything listed under the cap is counted. How long it takes to sell is
  -- shown instead (buy box: days at your share of daily sales; name: days' worth already held).
  r.unknownSales = not myPerDay
  -- what you already hold doesn't reduce the quantity (stocking up for the season is deliberate);
  -- it is shown as days' worth of your sales instead, yellow from 보유경고 (holdWarn)
  r.held, r.heldTSM = held(id)
  r.heldDays = (myPerDay and r.held > 0) and (r.held / myPerDay) or nil
  -- all units at or below `limit`; returns quantity, cost
  local function take(limit)
    local q, cost = 0, 0
    for _, lot in ipairs(L.lots) do
      if lot[1] > limit then break end
      q = q + lot[2]
      cost = cost + lot[2] * lot[1]
    end
    return q, cost
  end
  local q, cost = take(maxBuy)

  -- You resell against whatever is still listed after your purchase. If one more day of sales
  -- beyond your units already reaches a price below the usual price, that is the realistic
  -- resale price (stops a stale TSM average or a short spike from looking like a bargain).
  -- Not for ore bought to prospect: that isn't resold.
  if q > 0 and not r.viaProcess then
    local depth = q + ((perDay and perDay > 0) and math.floor(perDay) or math.max(1, math.floor((L.total or 0) * 0.05)))
    local cum, nextPrice = 0, nil
    for _, lot in ipairs(L.lots) do
      cum = cum + lot[2]
      if cum >= depth then
        nextPrice = lot[1]
        break
      end
    end
    if nextPrice then
      local bookRef = nextPrice -- you'd match it (same price sells newest-first), no undercut needed
      if bookRef < sellRef then
        r.bookCapped, r.usualRef = true, sellRef
        sellRef = bookRef
        unitValue = sellRef * (1 - ns.AH_CUT)
        maxBuy = math.floor(unitValue / (1 + net))
        r.sellRef, r.unitValue, r.maxBuy = sellRef, unitValue, maxBuy
        q, cost = take(maxBuy)
      end
    end
  end
  r.scannedAt = L.at
  r.min = L.lots[1] and L.lots[1][1] or nil
  r.listed = L.total
  r.qty, r.cost = q, cost
  r.avg = q > 0 and cost / q or nil
  r.profit = q > 0 and (q * unitValue - cost) or 0
  r.roi = r.avg and (unitValue / r.avg - 1) or nil
  r.perDay, r.perDayTSM, r.perDayUs = perDay, perDayTSM, perDayUs
  r.daysToSell = (myPerDay and q > 0) and (q / myPerDay) or nil
  r.dailyProfit = r.daysToSell and r.profit / math.max(1, r.daysToSell) or nil -- per day while it sells
  r.more = (not L.full) and L.lots[#L.lots] and L.lots[#L.lots][1] <= maxBuy
  if q > 0 then
    r.state = (perDay and perDay > 0 and perDay < cfg.minDaily) and "slow" or "buy"
  else
    r.state = L.total == 0 and "empty" or "none"
  end

  -- Season stock-up: too dear against today's usual price, but cheap against the season-start guess
  -- (Season.lua: the market price or your own trades early last season, else usual × ratio).
  -- Own net target (시즌%), every unit listed under the season cap.
  local S = WowMarketSeason
  local se = S and S.items and S.items[id]
  local top = se and (se[3] or sellRef * se[1])
  if top and top > sellRef * 1.05 then
    r.seasonTop, r.seasonBasis = top, ns.seasonBasis(se)
    local seasonMax = math.floor(top * (1 - ns.AH_CUT) / (1 + cfg.seasonNet / 100))
    r.seasonMax = seasonMax
    local sq, sc = 0, 0
    for _, lot in ipairs(L.lots) do
      if lot[1] > seasonMax then break end
      sq, sc = sq + lot[2], sc + lot[2] * lot[1]
    end
    if sq > 0 then
      r.seasonQty, r.seasonAvg = sq, sc / sq
      r.seasonRoi = top * (1 - ns.AH_CUT) / r.seasonAvg - 1
      r.seasonProfit = sq * top * (1 - ns.AH_CUT) - sc
      if r.state == "none" then r.state = "season" end
    end
  end
  return r
end

local STATE_RANK = { buy = 0, slow = 1, season = 2, unscanned = 3, none = 4, empty = 5, nobase = 6 }
local function buyable(r) return r and (r.state == "buy" or r.state == "slow") end
-- can be bought by hand: also "시즌 매수" (over today's cap, under the season-start guess)
local function purchasable(r)
  return buyable(r) or (r and r.state == "season" and r.seasonQty)
end
local function suggestedQty(r)
  if buyable(r) then return r.qty end
  if r and r.state == "season" then return r.seasonQty end
end

-- what you hold, as days of your sales: grey, yellow from 보유경고 (holdWarn) (hard to sell it all at once)
local function heldText(r, long)
  if not r.heldDays or r.heldDays < 1 then return nil end
  local warn = r.heldDays >= (mdb().holdWarn or 30)
  local t = long and string.format("보유 %s개%s = %.0f일치", BreakUpLargeNumbers(r.held), r.heldTSM and " (TSM 전체 캐릭터)" or "", r.heldDays)
    or string.format("보유%.0f일", r.heldDays)
  if long and warn then t = t .. " — 한꺼번에 팔기 어려울 수 있습니다" end
  return warn and color("e0b54a", t) or grey(t)
end
local function category(id)
  local it = ((WowMarketData or {}).items or {})[id]
  return it and it.c
end
local function excluded(id)
  local c = category(id)
  return c and mdb().skipCats[c] or false
end

local skipped = {} -- itemIDs the last [다시 조회] left out as hopeless

local hiddenLow = 0 -- items left off the list for selling too little (shown as a count)
local function resort()
  wipe(order)
  hiddenLow = 0
  for id, r in pairs(results) do
    if excluded(id) then
      -- category switched off
    elseif r.lowVolume then
      hiddenLow = hiddenLow + 1
    else
      order[#order + 1] = id
    end
  end
  table.sort(order, function(a, b)
    local ra, rb = results[a], results[b]
    if ra.state ~= rb.state then return STATE_RANK[ra.state] < STATE_RANK[rb.state] end
    if ra.state == "buy" or ra.state == "slow" then
      -- known sales speed before unknown, then by profit
      if (ra.unknownSales or false) ~= (rb.unknownSales or false) then return not ra.unknownSales end
      local pa, pb = ra.profit, rb.profit
      if mdb().sortDaily and not ra.unknownSales then pa, pb = ra.dailyProfit or 0, rb.dailyProfit or 0 end
      if pa ~= pb then return pa > pb end
      return a < b
    end
    if ra.state == "season" and ra.seasonProfit ~= rb.seasonProfit then return ra.seasonProfit > rb.seasonProfit end
    if ra.state == "unscanned" then return (ra.prelim or -9) > (rb.prelim or -9) end
    return a < b
  end)
end

local function reanalyzeAll()
  for id in pairs((WowMarketData or {}).items or {}) do results[id] = analyze(id) end
  resort()
end

-- ------------------------------------------------------------------ scanner (one search at a time)
local queue = {}
local current
local scanTotal, scanDone = 0, 0
local noAnswer = {} -- this session: searches that timed out (not an AH item); the 제작 scan skips them
local scanner = CreateFrame("Frame")

local function scanning() return current ~= nil or #queue > 0 end

local function finishCurrent()
  if current then
    -- untracked items (recipe reagents like vials) are scanned for prices only, not listed as buys
    if ((WowMarketData or {}).items or {})[current.id] then results[current.id] = analyze(current.id) end
    scanDone = scanDone + 1
    current = nil
    resort()
    if frame and frame:IsShown() then M.Refresh() end
  end
end

local function step()
  if current and current.sentAt and GetTime() - current.sentAt > SCAN_TIMEOUT then
    noAnswer[current.id] = true
    finishCurrent() -- no answer: keep the old data for this item and move on
  end
  if not current then
    if #queue == 0 then
      scanner:SetScript("OnUpdate", nil)
      lastScanAt = time()
      if frame and frame:IsShown() then M.Refresh() end
      return
    end
    current = { id = table.remove(queue, 1), tries = 0, since = GetTime() }
  end
  if current.sentAt then return end
  if not C_AuctionHouse.IsThrottledMessageSystemReady() then return end
  local key = C_AuctionHouse.MakeItemKey(current.id)
  -- the AH ignores searches for items whose key info isn't cached yet; asking caches it
  if not C_AuctionHouse.GetItemKeyInfo(key) then
    if GetTime() - current.since > SCAN_TIMEOUT then -- never cached: skip
      noAnswer[current.id] = true
      finishCurrent()
    end
    return
  end
  current.sentAt = GetTime()
  C_AuctionHouse.SendSearchQuery(key, SORTS, false)
end

local acc = 0
local function onUpdate(_, elapsed)
  acc = acc + elapsed
  if acc < 0.1 then return end
  acc = 0
  step()
end

function M.Scan(ids, front)
  for _, id in ipairs(ids) do
    if front then table.insert(queue, 1, id) else queue[#queue + 1] = id end
  end
  if not front then scanTotal, scanDone = #queue + (current and 1 or 0), 0 end
  scanner:SetScript("OnUpdate", onUpdate)
end

-- A search made by anything else (Auctionator, TSM, the default UI) was just captured by Core:
-- use it right away instead of waiting for our own scan to reach that item.
function M.OnLiveCapture(id)
  if current and current.id == id then return end -- our own search; finishCurrent handles it
  if ((WowMarketData or {}).items or {})[id] then
    results[id] = analyze(id)
    skipped[id] = nil
    resort()
  end
  M.Refresh() -- the 제작 view also uses untracked reagents' prices
end

-- searched (by anything) this recently: the scan reuses that result instead of asking again
local function fresh(id)
  local L = ns.live[id]
  return L and (time() - L.at) < REUSE_SEARCH
end

-- the price an item must be under to be worth a search: the buy cap, or the season cap when the
-- season-start guess (Season.lua) is higher — so season buys are not skipped as "too dear"
local function skipLimit(id, r)
  local S = WowMarketSeason
  local se = S and S.items and S.items[id]
  local top = se and r.sellRef and (se[3] or r.sellRef * se[1])
  local seasonMax = top and math.floor(top * (1 - ns.AH_CUT) / (1 + mdb().seasonNet / 100)) or 0
  return math.max(r.maxBuy, seasonMax)
end

function M.ScanAll()
  wipe(queue)
  wipe(skipped)
  local ids = {}
  local dataFresh = WowMarketData and WowMarketData.ts and (time() - WowMarketData.ts) < SKIP_DATA_AGE
  for id, it in pairs((WowMarketData or {}).items or {}) do
    local r = results[id] or analyze(id)
    if r.state ~= "nobase" and not excluded(id) and not r.lowVolume then
      local curMin = it.cur and it.cur.min
      if fresh(id) then
        -- already live: nothing to ask
      elseif dataFresh and curMin and r.maxBuy and r.maxBuy > 0 and curMin > skipLimit(id, r) * SKIP_ABOVE then
        skipped[id] = true
      else
        ids[#ids + 1] = id
      end
    end
  end
  -- most promising first, so the top of the list is live within seconds
  table.sort(ids, function(a, b)
    return ((results[a] and results[a].prelim) or -9) > ((results[b] and results[b].prelim) or -9)
  end)
  M.Scan(ids)
end

scanner:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED")
scanner:RegisterEvent("AUCTION_HOUSE_CLOSED")
scanner:SetScript("OnEvent", function(_, event, itemID)
  if event == "AUCTION_HOUSE_CLOSED" then
    wipe(queue)
    current = nil
    scanner:SetScript("OnUpdate", nil)
    return
  end
  if not current or itemID ~= current.id then return end
  local key = C_AuctionHouse.MakeItemKey(itemID)
  local has = C_AuctionHouse.HasSearchResults(key)
  local full = C_AuctionHouse.HasFullCommoditySearchResults(itemID)
  local qty = C_AuctionHouse.GetCommoditySearchResultsQuantity(itemID)
  if ((not has) or (not full and qty == 0)) and current.tries < 2 then
    current.tries = current.tries + 1
    current.sentAt = nil -- sometimes the first answer is empty; ask again
    return
  end
  ns.captureCommodity(itemID)
  finishCurrent()
end)

-- ------------------------------------------------------------------ purchase (two real clicks)
local pending -- { id, qty, expectedUnit, maxBuy }
local confirm

local function setStatus(text)
  if frame then frame.status:SetText(text or "") end
end

local function endPurchase()
  pending = nil
  if confirm then confirm:Hide() end
  if frame then M.Refresh() end
end

local purchaseEvents = CreateFrame("Frame")
purchaseEvents:SetScript("OnEvent", function(_, event, a, b)
  if event == "COMMODITY_PRICE_UPDATED" and pending then
    pending.unit, pending.total = a, b
    M.ShowConfirm()
  elseif event == "COMMODITY_PRICE_UNAVAILABLE" and pending then
    C_AuctionHouse.CancelCommoditiesPurchase()
    ns.say("가격을 받지 못했습니다. 다시 조회합니다.")
    local id = pending.id
    endPurchase()
    M.Scan({ id }, true)
  elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
    local id = pending and pending.id
    if pending then
      noteBuy(id, pending.qty, pending.base)
      consumeLots(id, pending.qty)
      ns.say(string.format("구매 완료: %s %s개, 총 %s", results[id].name, BreakUpLargeNumbers(pending.qty), money(pending.total)))
      results[id] = analyze(id) -- updated at once from what we know we just bought
      resort()
    end
    endPurchase()
    if id then M.Scan({ id }, true) end -- confirm with a real search in the background
    M.SelectNext(id)
  elseif event == "COMMODITY_PURCHASE_FAILED" then
    ns.say(color("e5604f", "구매 실패. 매물이 바뀌었을 수 있어 다시 조회합니다."))
    local id = pending and pending.id
    endPurchase()
    if id then M.Scan({ id }, true) end
  end
end)
for _, e in ipairs({ "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED" }) do
  purchaseEvents:RegisterEvent(e)
end

-- called from the [구매 검토] button's OnClick (a real click, as Blizzard requires)
function M.StartPurchase()
  local r = selected and results[selected]
  local qty = frame and tonumber(frame.qtyBox:GetText())
  if not purchasable(r) or not qty or qty < 1 then return end
  if pending then return end
  -- a season buy is checked against the season-start guess, not today's usual price
  local season = r.state == "season"
  pending = { id = r.id, qty = qty, expectedUnit = r.avg or (season and r.seasonAvg),
    maxBuy = season and r.seasonMax or r.maxBuy, unitValue = season and r.seasonTop * (1 - ns.AH_CUT) or r.unitValue,
    season = season, base = (inventoryCount(r.id)) }
  C_AuctionHouse.StartCommoditiesPurchase(r.id, qty)
  setStatus(grey("게임에서 최종 가격을 받는 중…"))
end

function M.ShowConfirm()
  if not confirm then
    confirm = CreateFrame("Frame", "WowMarketConfirm", frame, "BackdropTemplate")
    confirm:SetSize(380, 170)
    confirm:SetPoint("CENTER", frame, "CENTER", 0, 20)
    confirm:SetFrameStrata("DIALOG")
    confirm:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    confirm:SetBackdropColor(0.04, 0.05, 0.06, 0.98)
    confirm:SetBackdropBorderColor(0.85, 0.51, 0.29, 1)
    confirm:EnableMouse(true)
    confirm.text = confirm:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    confirm.text:SetPoint("TOPLEFT", 16, -16)
    confirm.text:SetPoint("TOPRIGHT", -16, -16)
    confirm.text:SetJustifyH("LEFT")
    confirm.text:SetSpacing(4)
    local ok = CreateFrame("Button", nil, confirm, "UIPanelButtonTemplate")
    ok:SetSize(150, 26)
    ok:SetPoint("BOTTOMLEFT", 16, 14)
    ok:SetText("구매 확정")
    ok:SetScript("OnClick", function()
      if not pending or not pending.unit then return end
      C_AuctionHouse.ConfirmCommoditiesPurchase(pending.id, pending.qty)
      confirm:Hide()
      setStatus(grey("구매 처리 중…"))
    end)
    local cancel = CreateFrame("Button", nil, confirm, "UIPanelButtonTemplate")
    cancel:SetSize(110, 26)
    cancel:SetPoint("BOTTOMRIGHT", -16, 14)
    cancel:SetText("취소")
    cancel:SetScript("OnClick", function()
      C_AuctionHouse.CancelCommoditiesPurchase()
      endPurchase()
      setStatus(grey("취소했습니다."))
    end)
    confirm.ok = ok
  end
  local p = pending
  local r = results[p.id]
  local lines = {
    string.format("%s  %s개", r.name .. (r.rank and (" " .. ns.rankText(r.rank)) or ""), BreakUpLargeNumbers(p.qty)),
    "총 " .. money(p.total) .. "   (개당 " .. money(p.unit) .. ")",
  }
  if p.expectedUnit and p.unit > p.expectedUnit * 1.005 then
    lines[#lines + 1] = color("e5604f", string.format("조회 때보다 개당 %+.1f%% 올랐습니다", (p.unit / p.expectedUnit - 1) * 100))
  end
  if p.unit > p.maxBuy then
    lines[#lines + 1] = color("e5604f", (p.season and "평균 단가가 시즌 기준 상한(" or "평균 단가가 매수 상한(")
      .. fmtG(p.maxBuy) .. ")을 넘습니다 — 취소를 권합니다")
  else
    local net = p.unitValue / p.unit - 1
    lines[#lines + 1] = color(p.season and "5fa8e8" or "19c37d", string.format("%s %+.1f%%  (약 %s)",
      p.season and "시즌 예상가에 팔면" or "예상 순익", net * 100, money(p.qty * p.unitValue - p.total)))
  end
  if p.total > GetMoney() then
    lines[#lines + 1] = color("e5604f", "골드가 부족합니다")
    confirm.ok:Disable()
  else
    confirm.ok:Enable()
  end
  confirm.text:SetText(table.concat(lines, "\n"))
  confirm:Show()
  setStatus("")
end

-- ------------------------------------------------------------------ UI
local COLS = {
  { key = "name", title = "품목", x = 34, w = 176, justify = "LEFT" },
  { key = "state", title = "판단", x = 212, w = 58, justify = "LEFT" },
  { key = "perDay", title = "일 판매", x = 270, w = 60, justify = "RIGHT" },
  { key = "qty", title = "살 수량", x = 334, w = 64, justify = "RIGHT" },
  { key = "avg", title = "평균 단가", x = 400, w = 70, justify = "RIGHT" },
  { key = "maxBuy", title = "매수 상한", x = 472, w = 70, justify = "RIGHT" },
  { key = "sellRef", title = "평소가", x = 544, w = 66, justify = "RIGHT" },
  { key = "profit", title = "예상 이익", x = 612, w = 78, justify = "RIGHT" },
  { key = "roi", title = "순익률", x = 692, w = 52, justify = "RIGHT" },
}

local STATE_TEXT = {
  buy = color("19c37d", "매수"),
  slow = color("e0b54a", "판매 느림"),
  unscanned = grey("조회 전"),
  season = color("5fa8e8", "시즌 매수"),
  none = grey("상한 초과"),
  empty = grey("매물 없음"),
  nobase = grey("기준 없음"),
}

local function nameText(r)
  local s = r.name .. (r.rank and (" " .. (r.rank == 2 and color("f0c24b", "◆◆") or color("9fb3c8", "◆"))) or "")
  if r.prov then s = s .. " " .. color("b28cff", "T") end
  return s
end

local function rowValues(r)
  local v = { state = STATE_TEXT[r.state] or "" }
  if r.state == "unscanned" and skipped[r.id] then v.state = grey("건너뜀") end
  v.name = nameText(r)
  if r.viaProcess then v.name = v.name .. " " .. color("d9824b", (ns.processWord(r.id))) end
  local h = heldText(r)
  if h then v.name = v.name .. " " .. h end
  v.maxBuy = fmtG(r.maxBuy)
  v.sellRef = r.bookCapped and color("e0b54a", fmtG(r.sellRef)) or fmtG(r.sellRef) -- yellow: capped by remaining listings
  if r.perDay and r.perDay > 0 then
    local n = BreakUpLargeNumbers(math.floor(r.perDay + 0.5))
    v.perDay = r.perDay < mdb().minDaily and color("e0b54a", n) or n
  else
    v.perDay = grey("?")
  end
  if buyable(r) then
    local slow = r.state == "slow"
    local g = slow and grey or function(s) return color("19c37d", s) end
    v.qty = BreakUpLargeNumbers(r.qty) .. (r.unknownSales and color("e0b54a", "?") or "")
    v.avg = fmtG(r.avg)
    if not mdb().sortDaily then
      v.profit = g("+" .. fmtG(r.profit))
    else
      v.profit = r.dailyProfit and g("+" .. fmtG(r.dailyProfit)) or grey("?")
    end
    v.roi = g(string.format("%.0f%%", r.roi * 100))
  elseif r.state == "season" then
    -- blue: the numbers are against the season-start guess, not today's usual price
    local b = function(s) return color("5fa8e8", s) end
    v.qty = b(BreakUpLargeNumbers(r.seasonQty))
    v.avg = fmtG(r.seasonAvg)
    v.maxBuy = b(fmtG(r.seasonMax))
    v.sellRef = b(fmtG(r.seasonTop))
    v.profit = b("+" .. fmtG(r.seasonProfit))
    v.roi = b(string.format("%.0f%%", r.seasonRoi * 100))
  elseif r.state == "unscanned" then
    v.avg = r.min and grey(fmtG(r.min)) or ""
    v.roi = r.prelim and grey(string.format("%.0f%%", r.prelim * 100)) or ""
  elseif r.state == "none" then
    v.avg = r.min and fmtG(r.min) or ""
  end
  return v
end

local function buildRow(parent, i, cols, onSelect)
  local row = CreateFrame("Button", nil, parent)
  row:SetHeight(ROW_H)
  row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
  row:SetPoint("RIGHT", 0, 0)
  row.bg = row:CreateTexture(nil, "BACKGROUND")
  row.bg:SetAllPoints()
  row.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.03 or 0)
  row.sel = row:CreateTexture(nil, "BORDER")
  row.sel:SetAllPoints()
  row.sel:SetColorTexture(0.85, 0.51, 0.29, 0.18)
  row.sel:Hide()
  row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
  row.icon = row:CreateTexture(nil, "ARTWORK")
  row.icon:SetSize(ROW_H - 4, ROW_H - 4)
  row.icon:SetPoint("LEFT", 8, 0)
  row.cells = {}
  for _, c in ipairs(cols) do
    local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", c.x, 0)
    fs:SetWidth(c.w)
    fs:SetJustifyH(c.justify)
    fs:SetWordWrap(false)
    row.cells[c.key] = fs
  end
  row:SetScript("OnClick", function(self) onSelect(self.rid or self.id) end) -- craft rows select by recipe
  row:SetScript("OnEnter", function(self)
    if not self.id then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetItemByID(self.id)
    GameTooltip:Show()
  end)
  row:SetScript("OnLeave", function() GameTooltip:Hide() end)
  return row
end

function M.Select(id)
  if pending then return end -- don't switch items mid-purchase
  selected = id
  local r = id and results[id]
  if frame and r then
    local sq = suggestedQty(r)
    frame.qtyBox:SetText(sq and tostring(sq) or "")
  end
  -- not scanned (skipped, or the scan never got to it): look it up now, ahead of the queue
  if r and r.state == "unscanned" and not (current and current.id == id) then
    skipped[id] = nil
    M.Scan({ id }, true)
  end
  M.Refresh()
end

function M.SelectNext(afterId)
  for i, id in ipairs(order) do
    if id == afterId then
      local nxt = order[i + 1]
      if nxt and results[nxt].state == "buy" then M.Select(nxt) end
      return
    end
  end
end

-- live total for a typed quantity (may differ from the recommendation)
local function costFor(id, qty)
  local L = ns.live[id]
  if not L then return nil end
  local need, cost = qty, 0
  for _, lot in ipairs(L.lots) do
    local take = math.min(lot[2], need)
    cost = cost + take * lot[1]
    need = need - take
    if need <= 0 then return cost end
  end
  return nil
end

function M.UpdateBuyBox()
  local r = selected and results[selected]
  local fb = frame.buy
  if not r then
    fb.title:SetText(grey("목록에서 품목을 고르세요"))
    fb.detail:SetText("")
    fb.button:Disable()
    return
  end
  fb.title:SetText(r.name .. (r.rank and (" " .. ns.rankText(r.rank)) or "") .. (r.prov and ("  " .. color("b28cff", "TSM 임시 기준")) or ""))
  local qty = tonumber(frame.qtyBox:GetText())
  local lines = {}
  if purchasable(r) and qty and qty > 0 then
    local total = costFor(r.id, qty)
    if total then
      local avg = total / qty
      lines[#lines + 1] = string.format("%s개 × 평균 %s = 총 %s", BreakUpLargeNumbers(qty), fmtG(avg), money(total))
      if r.state == "season" then
        -- judged against the season-start guess; today's usual price shown for contrast
        local sv = r.seasonTop * (1 - ns.AH_CUT)
        local over = avg > r.seasonMax
        lines[#lines + 1] = (over and color("e5604f", "평균이 시즌 기준 상한을 넘습니다")
            or color("5fa8e8", string.format("시즌에 팔면 %s (%+.0f%%)", money(qty * sv - total), (sv / avg - 1) * 100)))
          .. grey(string.format("   시즌 예상 ~%s (%s) · 시즌 상한 %s", fmtG(r.seasonTop),
            r.seasonBasis, fmtG(r.seasonMax)))
        lines[#lines + 1] = color("e0b54a", string.format("지금 평소가 %s 기준으로는 상한(%s) 초과 — 시즌까지 들고 갈 물량입니다",
          fmtG(r.sellRef), fmtG(r.maxBuy)))
      else
        local over = avg > r.maxBuy
        lines[#lines + 1] = (over and color("e5604f", "평균이 매수 상한을 넘습니다") or color("19c37d", string.format("예상 이익 %s (%+.1f%%)", money(qty * r.unitValue - total), (r.unitValue / avg - 1) * 100)))
          .. grey(string.format("   상한 %s · 평소가 %s", fmtG(r.maxBuy), fmtG(r.sellRef)))
        if r.seasonTop then
          lines[#lines + 1] = color("5fa8e8", string.format("시즌 예상 ~%s에 팔면 %+.0f%%", fmtG(r.seasonTop),
            (r.seasonTop * (1 - ns.AH_CUT) / avg - 1) * 100)) .. grey(" (" .. r.seasonBasis .. ")")
        end
      end
      fb.button:SetEnabled(not pending and total <= GetMoney())
      if total > GetMoney() then lines[#lines + 1] = color("e5604f", "골드가 부족합니다") end
    else
      lines[#lines + 1] = color("e5604f", "불러온 매물이 이 수량보다 적습니다")
      fb.button:Disable()
    end
    local h = heldText(r, true)
    if h then lines[#lines + 1] = h end
    local notes = {}
    if r.unknownSales then
      notes[#notes + 1] = color("e0b54a", "판매량 정보 없음 — 다 팔리는 데 얼마나 걸릴지 모릅니다")
    else
      local cfg = mdb()
      local mine = r.perDay * cfg.share / 100
      local t = string.format("지역 하루 %s개 × 점유 %d%% → %s개 다 팔리는 데 약 %.1f일",
        BreakUpLargeNumbers(math.floor(r.perDay + 0.5)), cfg.share, BreakUpLargeNumbers(qty), qty / mine)
      notes[#notes + 1] = (qty / mine > cfg.days) and color("e0b54a", t) or t
      -- the two sources disagree a lot: say so (the larger one is used)
      local a, b = r.perDayTSM, r.perDayUs
      if a and b and math.max(a, b) >= 2 * math.min(a, b) then
        notes[#notes + 1] = string.format("판매량 TSM %s · 시세판 %s 중 큰 값", BreakUpLargeNumbers(math.floor(a + 0.5)), BreakUpLargeNumbers(b))
      end
      if r.state == "slow" then
        notes[#notes + 1] = color("e0b54a", string.format("하루 판매가 최소 기준 %d개보다 적음", cfg.minDaily))
      end
    end
    if r.trend and r.trend < 1 then
      notes[#notes + 1] = string.format("하락 추세 %+.0f%% 반영", (r.trend - 1) * 100)
    end
    if r.bookCapped then
      notes[#notes + 1] = string.format("남은 매물 기준으로 팔 가격 %s → %s", fmtG(r.usualRef), fmtG(r.sellRef))
    end
    if r.more then notes[#notes + 1] = "상한 안쪽 매물이 더 있을 수 있음" end
    if r.viaProcess then notes[#notes + 1] = ns.processWord(r.id) .. " 가치 기준" end
    notes[#notes + 1] = "조회 " .. ns.ago(r.scannedAt)
    lines[#lines + 1] = grey(table.concat(notes, " · "))
  else
    fb.button:Disable()
    lines[#lines + 1] = grey(r.state == "unscanned" and "조회 중입니다…"
      or r.state == "nobase" and "매수 기준이 없습니다 (기록·TSM 데이터 없음)."
      or r.state == "empty" and "지금 매물이 없습니다."
      or string.format("지금 최저가 %s가 매수 상한 %s보다 비쌉니다.", fmtG(r.min), fmtG(r.maxBuy)))
  end
  fb.detail:SetText(table.concat(lines, "\n"))
end

function M.RefreshBuy()
  local maxOffset = math.max(0, #order - ROWS)
  if offset > maxOffset then offset = maxOffset end
  local buyCount, buyProfit = 0, 0
  for _, id in ipairs(order) do
    local r = results[id]
    if r.state == "buy" then buyCount, buyProfit = buyCount + 1, buyProfit + r.profit end -- slow items not counted
  end
  for i = 1, ROWS do
    local row = rows[i]
    local id = order[i + offset]
    row.id = id
    if id then
      local r = results[id]
      local v = rowValues(r)
      for key, fs in pairs(row.cells) do fs:SetText(v[key] or "") end
      row.icon:SetTexture(C_Item.GetItemIconByID(id))
      row.sel:SetShown(id == selected)
      row:Show()
    else
      row:Hide()
    end
  end
  local scanText = scanning()
    and string.format("조회 중 %d / %d", scanDone, math.max(scanTotal, scanDone))
    or (lastScanAt > 0 and ("마지막 전체 조회 " .. ns.ago(lastScanAt)) or "조회 전")
  local nSkip = 0
  for id in pairs(skipped) do if not excluded(id) then nSkip = nSkip + 1 end end
  if nSkip > 0 then scanText = scanText .. string.format(" · 비싸서 건너뜀 %d", nSkip) end
  if hiddenLow > 0 then
    scanText = scanText .. string.format(" · 거래 적어 숨김 %d (하루 %d개 미만)", hiddenLow, math.floor(mdb().minDaily * HIDE_BELOW))
  end
  frame.summary:SetText(string.format("매수 %d개 · 예상 이익 합계 %s   %s", buyCount, color("19c37d", gold(buyProfit)), grey(scanText)))
  frame.scanBtn:SetText(scanning() and "조회 중…" or "다시 조회")
  frame.scanBtn:SetEnabled(not scanning())
  M.UpdateBuyBox()
end

-- ------------------------------------------------------------------ sell view
-- Every tracked item in your bags: current lowest price, how much sits near it (the wall), a
-- suggested listing price and a floor you probably shouldn't go below. [올리기] posts it.
--   suggested = the current lowest price (same-price listings sell newest-first), or your own price if you already
--               hold the lowest listing; never below the floor
--   floor     = max(your break-even = cost of the units you hold (TSM SmartAvgBuy, else AvgBuy) / 0.95,
--               the usual cheap end = 14-day p25)
--               — in a clear downtrend only the break-even (waiting may not bring it back)
local SCOLS = {
  -- kept to what decides a listing; the lowest price, the wall and the floor are in the box below
  { key = "name", title = "품목", x = 34, w = 230, justify = "LEFT" },
  { key = "count", title = "보유", x = 268, w = 70, justify = "RIGHT" },
  { key = "suggest", title = "추천가", x = 350, w = 84, justify = "RIGHT" },
  { key = "myBuy", title = "내 매입가", x = 446, w = 84, justify = "RIGHT" },
  { key = "profit", title = "예상 이익", x = 542, w = 100, justify = "RIGHT" },
  { key = "state", title = "판단", x = 660, w = 90, justify = "LEFT" },
}
local DURATION_TEXT = { [1] = "12시간", [2] = "24시간", [3] = "48시간" }
local SSTATE_RANK = { process = 0, good = 1, sell = 2, hold = 3, unscanned = 4, nobase = 5 }
local SSTATE_TEXT = {
  process = color("d9824b", "추출 유리"),
  good = color("ff8a5b", "판매 적기"),
  sell = color("e0b54a", "판매 가능"),
  hold = color("e5604f", "보류"),
  unscanned = grey("조회 전"),
  nobase = grey("기준 없음"),
}
local mode = "buy"
local srows = {}
local sellList = {}
local sellSel
local soffset = 0
local posting

local function parseGold(text)
  if not text then return nil end
  local v = tonumber((text:gsub("[,%sgG]", "")))
  if not v or v <= 0 then return nil end
  return math.floor(v * 100 + 1e-6) * 100 -- commodities are priced in whole silver
end
local function goldText(c) return string.format("%.2f", c / 10000) end

local function bagItems()
  local found = {}
  local tracked = (WowMarketData or {}).items or {}
  for bag = 0, (NUM_TOTAL_EQUIPPED_BAG_SLOTS or 5) do
    for slot = 1, (C_Container.GetContainerNumSlots(bag) or 0) do
      local info = C_Container.GetContainerItemInfo(bag, slot)
      if info and info.itemID and tracked[info.itemID] then
        local f = found[info.itemID]
        if not f then
          f = { count = 0, bag = bag, slot = slot }
          found[info.itemID] = f
        end
        f.count = f.count + (info.stackCount or 0)
      end
    end
  end
  return found
end

local function sellAnalyze(id, b)
  local it, prov = ns.resolveItem(id)
  local s = {
    id = id, bag = b.bag, slot = b.slot, count = b.count, prov = prov,
    name = (it and it.n) or C_Item.GetItemNameByID(id) or ("item " .. id), rank = it and it.r,
  }
  s.myBuy, s.myBuySmart = ns.myCost(id)
  s.breakeven = s.myBuy and math.ceil(s.myBuy / (1 - ns.AH_CUT)) or nil
  s.perDay = ns.soldPerDay(id)
  if not it or not it.b or not it.b.min then
    s.state = "nobase"
    return s
  end
  local band = it.b.min
  local trend = it.t and math.min(1, it.t) or 1
  s.trend = it.t
  s.usual = math.floor(band[3] * trend + 0.5)
  s.sellLine = band[4]
  if it.t and it.t < 0.93 then
    s.falling = true
    s.floor = s.breakeven or 0
  else
    s.floor = math.max(s.breakeven or 0, math.floor(band[2] * trend + 0.5))
  end
  local L = ns.live[id]
  if not L or time() - L.at > ns.LIVE_TTL then
    s.state = "unscanned"
    return s
  end
  s.scannedAt = L.at
  s.min = L.lots[1] and L.lots[1][1] or nil
  s.wall = 0
  if s.min then
    for _, lot in ipairs(L.lots) do
      if lot[1] > s.min * 1.05 then break end
      s.wall = s.wall + lot[2]
    end
  end
  -- price tiers for the clickable strip: others' units and yours at each of the lowest prices
  local byPrice, prices = {}, {}
  local function tier(p)
    if not byPrice[p] then
      byPrice[p] = { price = p, others = 0, mine = 0 }
      prices[#prices + 1] = p
    end
    return byPrice[p]
  end
  for _, lot in ipairs(L.lots) do local t = tier(lot[1]) t.others = t.others + lot[2] end
  for p, q in pairs(L.own or {}) do local t = tier(p) t.mine = t.mine + q end
  table.sort(prices)
  s.tiers = {}
  for i = 1, math.min(#prices, SELL_TIERS) do s.tiers[i] = byPrice[prices[i]] end
  -- Same-price commodity listings sell last-in-first-out, so matching the lowest price already puts
  -- you first in line; undercutting only lowers the price for everyone.
  local target = s.min or s.usual
  if L.ownMin and (not s.min or L.ownMin <= s.min) then
    target = L.ownMin
    s.alreadyLowest = true
  end
  if target < s.floor then
    s.state, s.suggest = "hold", s.floor
  elseif s.min and s.min >= s.sellLine then
    s.state, s.suggest = "good", target
  else
    s.state, s.suggest = "sell", target
  end
  s.value = s.count * s.suggest
  -- selling everything you hold at the suggested price, against what it cost you
  if s.myBuy and s.myBuy > 0 then
    s.profit = s.count * (s.suggest * (1 - ns.AH_CUT) - s.myBuy)
    s.profitRoi = s.suggest * (1 - ns.AH_CUT) / s.myBuy - 1
  end

  -- Selling the ore now vs prospecting it and selling what comes out.
  -- Compare what actually reaches you per unit: the listing price after the 5% cut against the
  -- processing value (gem prices × yields, already after the cut). Prospecting wins only with a
  -- small margin to spare, because it takes time and the gems still have to sell.
  -- Also compared like for like at the usual and the high (판매 적기) level: ore at its usual price / p75
  -- against the gems at theirs, so "prospect" vs "wait and sell the ore high" can be told apart.
  local pv = mdb().process and ns.processValue(id) or nil
  if pv then
    s.pv = pv
    s.procWord, s.procMat = ns.processWord(id)
    local plan = ns.processPlan(id)
    s.thenCrush = plan and #plan.crush > 0
    s.sellNet = math.min(target, s.suggest) * (1 - ns.AH_CUT) -- what selling right now would bring
    s.procGain = pv / s.sellNet - 1
    s.pvUsual = ns.processValue(id, 3)
    s.pvHigh = ns.processValue(id, 4)
    s.oreUsualNet = s.usual * (1 - ns.AH_CUT)
    s.oreHighNet = s.sellLine * (1 - ns.AH_CUT)
    local nowWin = s.procGain > PROCESS_MARGIN
    local highWin = s.pvHigh and s.pvHigh >= s.oreHighNet * (1 - PROCESS_MARGIN) -- still as good when the ore is high
    if nowWin and highWin then
      s.procVerdict = "always"
    elseif nowWin then
      s.procVerdict = "nowOnly"   -- beats selling now, but waiting for a high ore price beats it
    elseif s.pvHigh and s.pvHigh > s.oreHighNet * (1 + PROCESS_MARGIN) then
      s.procVerdict = "highOnly"
    else
      s.procVerdict = "never"
    end
    -- "추출 유리" only when it also beats waiting for a high ore price; otherwise the row keeps its
    -- sell/hold verdict and the yellow "추출?" tag says prospecting beats selling right now
    if s.procVerdict == "always" then
      s.state = "process"
      s.value = s.count * pv / (1 - ns.AH_CUT) -- sort by comparable gross value
      if s.myBuy and s.myBuy > 0 then
        s.profit = s.count * (pv - s.myBuy)
        s.profitRoi = pv / s.myBuy - 1
      end
    end
  end
  return s
end

local function selectedSell()
  for _, s in ipairs(sellList) do if s.id == sellSel then return s end end
  return nil
end

function M.RebuildSell()
  wipe(sellList)
  for id, b in pairs(bagItems()) do sellList[#sellList + 1] = sellAnalyze(id, b) end
  table.sort(sellList, function(a, b)
    if a.state ~= b.state then return SSTATE_RANK[a.state] < SSTATE_RANK[b.state] end
    return (a.value or 0) > (b.value or 0)
  end)
end

local function sellRowValues(s)
  return {
    -- 추출 tag: orange = prospecting wins even against a high ore price, yellow = only against selling now
    name = nameText(s) .. (s.pv and (" " .. (s.procVerdict == "always" and color("d9824b", s.procWord)
      or s.procVerdict == "nowOnly" and color("e0b54a", s.procWord .. "?") or grey(s.procWord))) or ""),
    state = s.state == "process" and color("d9824b", s.procWord .. (s.thenCrush and "→분쇄" or "") .. " 유리") or SSTATE_TEXT[s.state] or "",
    count = BreakUpLargeNumbers(s.count),
    min = s.min and fmtG(s.min) or (s.state == "unscanned" and grey("–") or grey("없음")),
    wall = s.wall and BreakUpLargeNumbers(s.wall) or "",
    suggest = s.suggest and (s.alreadyLowest and color("19c37d", fmtG(s.suggest)) or fmtG(s.suggest)) or "",
    floor = (s.floor and s.floor > 0) and fmtG(s.floor) or grey("–"),
    -- "*" = not the cost of what you hold, but the average of all recorded purchases
    myBuy = s.myBuy and (color("b28cff", fmtG(s.myBuy)) .. (s.myBuySmart and "" or grey("*"))) or grey("–"),
    profit = s.profit and color(s.profit >= 0 and "19c37d" or "e5604f",
      (s.profit >= 0 and "+" or "-") .. gold(math.abs(s.profit))) or grey("–"),
  }
end

local function setSellStatus(text)
  if frame then frame.sellStatus:SetText(text or "") end
end

function M.SelectSell(id)
  sellSel = id
  local s = selectedSell()
  if s and frame then
    frame.priceBox:SetText(s.suggest and goldText(s.suggest) or "")
    frame.sqtyBox:SetText(tostring(s.count))
    s.belowOk = nil
    setSellStatus("")
  end
  M.Refresh()
end

local function updateTiers(sb, s)
  local tiers = s and s.tiers or {}
  local cur = parseGold(frame.priceBox:GetText())
  for i, b in ipairs(sb.tiers) do
    local t = tiers[i]
    if t then
      b.price, b.tier = t.price, t
      local qty
      if t.mine > 0 and t.others > 0 then
        qty = BreakUpLargeNumbers(t.others) .. color("19c37d", "+내" .. BreakUpLargeNumbers(t.mine))
      elseif t.mine > 0 then
        qty = color("19c37d", "내 " .. BreakUpLargeNumbers(t.mine))
      else
        qty = BreakUpLargeNumbers(t.others)
      end
      b.text:SetText(fmtG(t.price) .. "\n" .. qty)
      if cur == t.price then
        b:SetBackdropBorderColor(0.85, 0.51, 0.29, 1) -- the price currently in the box
      else
        b:SetBackdropBorderColor(0.3, 0.3, 0.3, 1)
      end
      b:Show()
    else
      b.price, b.tier = nil, nil
      b:Hide()
    end
  end
end

function M.UpdateSellBox()
  local sb = frame.sell
  local s = selectedSell()
  sb.duration:SetText(DURATION_TEXT[mdb().duration] or "24시간")
  updateTiers(sb, s)
  if not s then
    sb.title:SetText(grey("가방의 품목을 고르세요"))
    sb.detail:SetText("")
    sb.proc:SetText("")
    sb.button:Disable()
    -- nothing selected (or it left the bags): don't leave the previous item's price/quantity behind
    if not frame.priceBox:HasFocus() then frame.priceBox:SetText("") end
    if not frame.sqtyBox:HasFocus() then frame.sqtyBox:SetText("") end
    return
  end
  sb.title:SetText(s.name .. (s.rank and (" " .. ns.rankText(s.rank)) or "") .. (s.prov and ("  " .. color("b28cff", "TSM 임시 기준")) or ""))
  local lines = {}
  if s.state == "unscanned" or s.state == "nobase" then
    lines[1] = grey(s.state == "unscanned" and "아직 조회 전입니다. [다시 조회]를 누르세요." or "판매 기준이 없습니다 (기록·TSM 데이터 없음).")
    sb.button:SetEnabled(s.state == "nobase" and not posting)
  else
    -- reference prices in one line; the season guess (Season.lua)
    -- is appended only when last season actually rose
    local ref = grey(string.format("평소 %s · 판매 적기 %s 이상 · 하한 %s", fmtG(s.usual), fmtG(s.sellLine),
      (s.floor and s.floor > 0) and fmtG(s.floor) or "–"))
    local S = WowMarketSeason
    local se = S and S.items and S.items[s.id]
    -- the early-season price itself (market or your trades); otherwise usual × ratio
    local top = se and (se[3] or (s.usual and s.usual * se[1]))
    if top and s.usual and top >= s.usual * 1.05 then
      ref = ref .. grey(" · ") .. color("5fa8e8", string.format("시즌 예상 ~%s", fmtG(top)))
        .. grey(" (" .. ns.seasonBasis(se) .. ")")
    elseif se and se[3] then
      ref = ref .. grey(string.format(" · 이미 그 이상 (%s, %s)", ns.seasonBasis(se), fmtG(se[3])))
    end
    if s.alreadyLowest then ref = ref .. color("19c37d", " · 내 매물이 최저가") end
    if not s.tiers or #s.tiers == 0 then ref = "지금 매물 없음 · " .. ref end
    lines[#lines + 1] = ref
    if s.pv and s.sellNet then
      -- the per-level table sits in the box's right column (sb.proc); the verdict goes here
      local v = s.procVerdict
      local w, m = s.procWord, s.procMat
      lines[#lines + 1] = v == "always" and color("d9824b", string.format("%s하세요 — %s이 높을 때 팔아도 %s가 낫습니다 (지금 팔 때보다 +%s)",
          w, m, w, gold((s.pv - s.sellNet) * s.count)))
        or v == "nowOnly" and color("e0b54a", string.format("지금 처분하면 %s, 기다릴 수 있으면 %s을 %s 이상에", w, m, fmtG(s.sellLine)))
        or grey(m .. "으로 파는 게 낫습니다")
      -- which gems that come out to crush rather than sell (current prices)
      local plan = v ~= "never" and ns.processPlan(s.id)
      if plan and #plan.crush > 0 then
        local t = {}
        for _, id in ipairs(plan.crush) do t[#t + 1] = ns.itemName(id) end
        lines[#lines + 1] = grey(w .. " 후 분쇄: ") .. table.concat(t, ", ")
      end
    end
    sb.button:SetEnabled(not posting)
  end
  local price = parseGold(frame.priceBox:GetText())
  local qty = tonumber(frame.sqtyBox:GetText())
  if price and qty and qty > 0 then
    -- the result first (what you get, what you make); other lines only as warnings
    local net = qty * price * (1 - ns.AH_CUT)
    local l = "팔리면 " .. gold(net)
    if s.myBuy then
      local pr = net - qty * s.myBuy
      l = l .. "  ·  이익 " .. color(pr >= 0 and "19c37d" or "e5604f", (pr >= 0 and "+" or "-") .. gold(math.abs(pr))
          .. string.format(" (%+.0f%%)", (price * (1 - ns.AH_CUT) / s.myBuy - 1) * 100))
        .. (s.myBuySmart and "" or grey(" (전체 구매 평균 기준)"))
    end
    table.insert(lines, 1, l)
    if s.perDay and s.perDay > 0 then
      local d = qty / (s.perDay * mdb().share / 100)
      if d > 7 then
        lines[#lines + 1] = color("e0b54a", string.format("다 팔리는 데 약 %.0f일 — 나눠 올리기를 권합니다", d))
      end
    end
    if s.floor and price < s.floor then
      lines[#lines + 1] = color("e5604f", "하한보다 낮은 가격" .. ((s.breakeven and price < s.breakeven) and " — 손해 매도입니다" or ""))
    end
  else
    sb.button:Disable()
  end
  if s.falling then lines[#lines + 1] = color("e5604f", "하락 추세: 기다려도 회복이 어려울 수 있습니다") end
  sb.detail:SetText(table.concat(lines, "\n"))
  -- ore vs prospecting at three price levels, per ore after the cut; ★ = better at that level
  local p = {}
  if s.pv and s.sellNet then
    local function cmp(label, ore, gem)
      if not ore or not gem then return end
      local oreBest = ore >= gem
      p[#p + 1] = string.format("%s  %s%s  %s%s", label,
        fmtG(ore), oreBest and color("19c37d", "★") or " ", fmtG(gem), oreBest and "" or color("19c37d", "★"))
    end
    p[1] = color("d9824b", s.procMat .. " vs " .. s.procWord) .. grey(" (1개당, 수수료 뺌)")
    cmp(grey("지금   "), s.sellNet, s.pv)
    cmp(grey("평소   "), s.oreUsualNet, s.pvUsual)
    cmp(grey("높을 때"), s.oreHighNet, s.pvHigh)
  end
  sb.proc:SetText(table.concat(p, "\n"))
end

function M.RefreshSell()
  M.RebuildSell()
  local maxOffset = math.max(0, #sellList - ROWS)
  if soffset > maxOffset then soffset = maxOffset end
  local total = 0
  for _, s in ipairs(sellList) do total = total + (s.value or 0) end
  for i = 1, ROWS do
    local row = srows[i]
    local s = sellList[i + soffset]
    row.id = s and s.id
    if s then
      local v = sellRowValues(s)
      for key, fs in pairs(row.cells) do fs:SetText(v[key] or "") end
      row.icon:SetTexture(C_Item.GetItemIconByID(s.id))
      row.sel:SetShown(s.id == sellSel)
      row:Show()
    else
      row:Hide()
    end
  end
  frame.summary:SetText(string.format("가방의 추적 품목 %d개 · 추천가 기준 %s %s", #sellList, gold(total),
    grey(scanning() and string.format("  조회 중 %d / %d", scanDone, math.max(scanTotal, scanDone)) or "")))
  frame.scanBtn:SetText(scanning() and "조회 중…" or "다시 조회")
  frame.scanBtn:SetEnabled(not scanning())
  frame.sellEmpty:SetShown(#sellList == 0)
  M.UpdateSellBox()
end

-- ------------------------------------------------------------------ craft view (제작)
-- Recipes read from your profession windows whose result is a tracked item (alchemy, cooking …).
-- Per craft at today's prices: reagent cost vs what comes out (your recorded qualities and
-- multicraft, after the 5% cut). See Core.lua craftValue.
local CCOLS = {
  { key = "name", title = "레시피", x = 34, w = 200, justify = "LEFT" },
  { key = "casts", title = "기록", x = 238, w = 50, justify = "RIGHT" },
  { key = "cost", title = "재료비/회", x = 292, w = 80, justify = "RIGHT" },
  { key = "value", title = "결과/회", x = 376, w = 80, justify = "RIGHT" },
  { key = "profit", title = "이익/회", x = 460, w = 80, justify = "RIGHT" },
  { key = "roi", title = "이익률", x = 544, w = 56, justify = "RIGHT" },
  { key = "perDay", title = "일 판매", x = 604, w = 64, justify = "RIGHT" },
}
local crows = {}
local craftList = {}
local craftSel
local coffset = 0

function M.RebuildCraft()
  wipe(craftList)
  local db = ns.db()
  for rid in pairs((db and db.recipes) or {}) do
    local c = ns.craftValue(rid)
    if c then
      c.perDay = ns.soldPerDay(c.main)
      craftList[#craftList + 1] = c
    end
  end
  table.sort(craftList, function(a, b)
    if (a.missing == 0) ~= (b.missing == 0) then return a.missing == 0 end
    return (a.profit or 0) > (b.profit or 0)
  end)
end

local function craftRowValues(c)
  local name = c.name or ("레시피 " .. c.rid)
  local it = ns.item(c.main)
  if it and it.r then name = name .. " " .. ns.rankText(it.r) end
  local v = { name = name }
  v.casts = c.recorded and BreakUpLargeNumbers(c.casts) or grey(c.casts > 0 and (c.casts .. "/" .. ns.MIN_CRAFT_SAMPLE) or "–")
  v.cost = fmtG(c.cost)
  v.value = c.recorded and fmtG(c.value) or grey(fmtG(c.value))
  if c.missing > 0 then
    v.profit, v.roi = grey("가격 없음"), ""
  else
    local good = c.profit > 0
    v.profit = color(good and "19c37d" or "e5604f", (good and "+" or "-") .. fmtG(math.abs(c.profit)))
    v.roi = c.roi and color(good and "19c37d" or "e5604f", string.format("%.0f%%", c.roi * 100)) or ""
    -- reagent quality unknown (priced at the cheapest): mark the profit as unreliable
    if c.qualityUnknown then v.profit = v.profit .. color("e0b54a", "?") end
  end
  if c.perDay and c.perDay > 0 then
    local n = BreakUpLargeNumbers(math.floor(c.perDay + 0.5))
    v.perDay = c.perDay < mdb().minDaily and color("e0b54a", n) or n
  else
    v.perDay = grey("?")
  end
  return v
end

local function selectedCraft()
  for _, c in ipairs(craftList) do if c.rid == craftSel then return c end end
  return nil
end

function M.SelectCraft(rid)
  craftSel = rid
  M.Refresh()
end

local SRC_TEXT = { ["실시간"] = "", ["수집"] = " 수집", ["TSM"] = " TSM", ["상점"] = " 상점", ["고정"] = " 고정" }
local function priceNote(p, src)
  if not p then return color("e5604f", "가격 없음") end
  return fmtG(p) .. grey(SRC_TEXT[src] or "")
end
local function itemLabel(id)
  local it = ns.item(id)
  local n = (it and it.n) or C_Item.GetItemNameByID(id) or ("item " .. id)
  return it and it.r and (n .. " " .. ns.rankText(it.r)) or n
end

function M.UpdateCraftBox()
  local cb = frame.craft
  local c = selectedCraft()
  if not c then
    cb.title:SetText(grey(#craftList == 0 and "" or "목록에서 레시피를 고르세요"))
    cb.detail:SetText("")
    return
  end
  cb.title:SetText(c.name or "")
  local lines = {}
  local parts = {}
  for _, r in ipairs(c.reagents) do
    parts[#parts + 1] = string.format("%s %s × %s", itemLabel(r.id), (r.per % 1 == 0) and tostring(r.per) or string.format("%.1f", r.per),
      priceNote(r.price, r.src)) .. (r.cheapest and grey("*") or "")
  end
  lines[#lines + 1] = "재료: " .. table.concat(parts, ", ") .. "  = " .. money(c.cost)
  if c.qualityUnknown then
    lines[#lines + 1] = color("e0b54a", "재료 품질 기록 없음 — 가장 싼 품질로 계산해서 이익이 과대평가됐을 수 있습니다. 한 번 제작하면 실제 품질로 바뀝니다.")
  elseif c.usedCasts and c.usedCasts > 0 then
    lines[#lines + 1] = grey(string.format("재료는 실제 사용량 기준 (%s회, 지혜 환급 반영)", BreakUpLargeNumbers(c.usedCasts)))
  end
  parts = {}
  for _, o in ipairs(c.outputs) do
    parts[#parts + 1] = string.format("%s %.2f개 × %s", itemLabel(o.id), o.per, priceNote(o.price, o.src))
  end
  lines[#lines + 1] = "결과: " .. table.concat(parts, ", ") .. "  → 수수료 빼고 " .. money(c.value)
  if c.recorded then
    lines[#lines + 1] = grey(string.format("결과는 내 제작 기록 %s회 기준 (품질·다중 제작 반영)", BreakUpLargeNumbers(c.casts)))
  else
    lines[#lines + 1] = color("e0b54a", string.format("기록 %d/%d회 — 그때까지는 1품질·기본 수량으로 가정 (실제보다 낮게 나올 수 있음)",
      c.casts, ns.MIN_CRAFT_SAMPLE))
  end
  lines[#lines + 1] = grey("* 기록이 없는 재료는 가장 싼 품질로 계산 · 가격 표시 없음=실시간, 수집=시세판 마지막 수집, TSM=TSM 시장가, 상점=상점가")
  cb.detail:SetText(table.concat(lines, "\n"))
end

function M.RefreshCraft()
  M.RebuildCraft()
  local maxOffset = math.max(0, #craftList - ROWS)
  if coffset > maxOffset then coffset = maxOffset end
  local good = 0
  for _, c in ipairs(craftList) do if c.missing == 0 and c.profit > 0 then good = good + 1 end end
  for i = 1, ROWS do
    local row = crows[i]
    local c = craftList[i + coffset]
    row.id = c and c.main
    row.rid = c and c.rid
    if c then
      local v = craftRowValues(c)
      for key, fs in pairs(row.cells) do fs:SetText(v[key] or "") end
      row.icon:SetTexture(C_Item.GetItemIconByID(c.main))
      row.sel:SetShown(c.rid == craftSel)
      row:Show()
    else
      row:Hide()
    end
  end
  frame.summary:SetText(string.format("레시피 %d개 · 이익 나는 것 %d개 %s", #craftList, good,
    grey(scanning() and string.format("  조회 중 %d / %d", scanDone, math.max(scanTotal, scanDone)) or "")))
  frame.scanBtn:SetText(scanning() and "조회 중…" or "다시 조회")
  frame.scanBtn:SetEnabled(not scanning())
  frame.craftEmpty:SetShown(#craftList == 0)
  M.UpdateCraftBox()
end

-- scan every reagent and result of the known recipes that wasn't searched in the last minutes
local function scanCraftItems()
  local db = ns.db()
  local seen, ids = {}, {}
  for rid in pairs((db and db.recipes) or {}) do
    for _, id in ipairs(ns.recipeItems(rid)) do
      if not seen[id] then
        seen[id] = true
        -- vendor reagents (vials …) and items the AH never answered for aren't searched: each would
        -- only wait out the timeout
        local vendor = not ns.item(id) and ns.tsmValue("VendorBuy", id)
        if not fresh(id) and not vendor and not noAnswer[id] then ids[#ids + 1] = id end
      end
    end
  end
  if #ids > 0 then
    scanTotal, scanDone = #ids + #queue + (current and 1 or 0), 0
    M.Scan(ids, true)
  end
end

-- ------------------------------------------------------------------ stock view (재고)
-- Every tracked item you own on all characters (TSM + warband bank): what it is worth, how long it
-- takes to sell at your share of the daily sales, and whether to sell now or keep it.
--   now     = the newest lowest listing after the cut, or the processing value when that is higher
--   season  = the season-start guess after the cut beats `now` by 보유% or more -> 시즌까지 보유
--             (too much to sell at once and dear right now -> split: sell part of it already)
--   process = processing beats selling as it is
--   sell    = the lowest listing is at the 판매 적기 line (14-day p75); or at the usual price when there
--             is nothing to wait for (the season guess is not above it; without a guess, a falling trend)
--   split   = takes 보유경고 days or more to sell and the price is not at its low end: start now
--   wait    = none of these: sell when the price rises
local TCOLS = {
  { key = "name", title = "품목", x = 34, w = 168, justify = "LEFT" },
  { key = "count", title = "보유", x = 204, w = 60, justify = "RIGHT" },
  { key = "value", title = "재고 가치", x = 268, w = 78, justify = "RIGHT" },
  { key = "days", title = "다 팔리는 데", x = 350, w = 70, justify = "RIGHT" },
  { key = "cost", title = "내 매입가", x = 424, w = 66, justify = "RIGHT" },
  { key = "now", title = "지금 최저가", x = 494, w = 68, justify = "RIGHT" },
  { key = "season", title = "시즌 예상", x = 566, w = 66, justify = "RIGHT" },
  { key = "state", title = "판단", x = 646, w = 100, justify = "LEFT" },
}
local TSTATE_RANK = { sell = 0, process = 1, split = 2, wait = 3, season = 4, nobase = 5 }
local TSTATE_TEXT = {
  sell = color("ff8a5b", "지금 팔기"),
  split = color("e0b54a", "나눠 팔기"),
  wait = grey("오르면 팔기"),
  season = color("5fa8e8", "시즌까지 보유"),
  nobase = grey("기준 없음"),
}
local trows = {}
local stockList = {}
local stockSel
local toffset = 0

local function stockAnalyze(id, n, viaTSM)
  local cfg = mdb()
  local it, prov = ns.resolveItem(id)
  local s = { id = id, count = n, viaTSM = viaTSM, prov = prov, rank = it and it.r,
    name = (it and it.n) or C_Item.GetItemNameByID(id) or ("item " .. id) }
  s.myBuy, s.myBuySmart = ns.myCost(id)
  s.perDay = ns.soldPerDay(id)
  s.days = s.perDay and n / (s.perDay * cfg.share / 100) or nil
  if not it or not it.b or not it.b.min then
    s.state = "nobase"
    return s
  end
  local band = it.b.min
  local trend = it.t and math.min(1, it.t) or 1
  s.usual = math.floor(band[3] * trend + 0.5)
  s.low, s.sellLine = math.floor(band[2] * trend + 0.5), band[4]
  s.falling = it.t and it.t < 0.93 or false
  s.now, s.nowSrc = ns.latestMin(id, it)
  local keep = 1 - ns.AH_CUT
  local price = s.now or s.usual
  s.pv = cfg.process and ns.processValue(id) or nil
  local best = math.max(price * keep, s.pv or 0)
  -- valued at the usual price: one odd listing now must not make the stock look rich
  s.value = n * math.max(s.usual * keep, s.pv or 0)
  local S = WowMarketSeason
  local se = S and S.items and S.items[id]
  s.seasonTop = se and (se[3] or s.usual * se[1]) or nil
  s.seasonBasis = se and ns.seasonBasis(se) or nil
  s.seasonGain = s.seasonTop and s.seasonTop * keep / best - 1 or nil
  if s.seasonGain and s.seasonGain >= cfg.holdNet / 100 then
    s.partial = s.now and s.now >= s.sellLine and s.days and s.days >= cfg.holdWarn or false
    s.state = s.partial and "split" or "season"
  elseif s.pv and s.pv > price * keep * (1 + PROCESS_MARGIN) then
    s.state, s.procWord = "process", (ns.processWord(id))
  elseif not s.now then
    s.state = "wait" -- nothing listed that we know of: no price to judge
  elseif s.now >= s.sellLine then
    s.state = "sell"
  elseif s.now >= s.usual and ((s.seasonTop and s.seasonTop <= s.now) or (not s.seasonTop and s.falling)) then
    s.state = "sell"
  elseif s.days and s.days >= cfg.holdWarn and s.now >= s.low then
    s.state = "split"
  else
    s.state = "wait"
  end
  return s
end

function M.RebuildStock()
  wipe(stockList)
  for id in pairs((WowMarketData or {}).items or {}) do
    local n, viaTSM = held(id)
    if n > 0 then stockList[#stockList + 1] = stockAnalyze(id, n, viaTSM) end
  end
  table.sort(stockList, function(a, b)
    if a.state ~= b.state then return TSTATE_RANK[a.state] < TSTATE_RANK[b.state] end
    if (a.value or 0) ~= (b.value or 0) then return (a.value or 0) > (b.value or 0) end
    return a.id < b.id
  end)
end

local function daysText(s)
  if not s.days then return grey("?") end
  local t = s.days < 1 and "1일 안" or (BreakUpLargeNumbers(math.floor(s.days + 0.5)) .. "일")
  return s.days >= mdb().holdWarn and color("e0b54a", t) or t
end

local function stockRowValues(s)
  return {
    name = nameText(s),
    count = BreakUpLargeNumbers(s.count),
    value = gold(s.value),
    days = daysText(s),
    cost = s.myBuy and (color("b28cff", fmtG(s.myBuy)) .. (s.myBuySmart and "" or grey("*"))) or grey("–"),
    now = s.now and fmtG(s.now) or grey("–"),
    season = s.seasonTop and color(s.state == "season" and "5fa8e8" or "9a9a9a", fmtG(s.seasonTop)) or grey("–"),
    state = s.state == "process" and color("d9824b", s.procWord .. " 유리") or TSTATE_TEXT[s.state],
  }
end

function M.SelectStock(id)
  stockSel = id
  M.Refresh()
end

function M.UpdateStockBox()
  local tb = frame.stock
  local s
  for _, x in ipairs(stockList) do if x.id == stockSel then s = x end end
  if not s then
    tb.title:SetText(grey("목록에서 품목을 고르면 이유를 보여 줍니다"))
    tb.detail:SetText(grey("재고 가치 = 평소가에 팔 때 수수료 5%를 뺀 금액 (추출·분쇄 가치가 높으면 그 값)"))
    return
  end
  local cfg = mdb()
  tb.title:SetText(nameText(s) .. "   " .. (s.state == "process" and color("d9824b", s.procWord .. " 유리") or TSTATE_TEXT[s.state]))
  local lines = {}
  local why
  if s.state == "season" then
    why = string.format("시즌 예상 ~%s에 팔면 지금보다 %+.0f%% (%s)", fmtG(s.seasonTop), s.seasonGain * 100, s.seasonBasis)
  elseif s.state == "process" then
    why = string.format("%s하면 1개당 %s, 그냥 팔면 %s (수수료 뺌)", s.procWord, fmtG(s.pv), fmtG((s.now or s.usual) * (1 - ns.AH_CUT)))
  elseif s.state == "sell" then
    if s.now >= s.sellLine then
      why = string.format("최저가 %s가 판매 적기 %s 이상입니다", fmtG(s.now), fmtG(s.sellLine))
    elseif not s.seasonTop then
      why = "하락 추세이고 지금 평소가 이상이라 기다릴 이유가 적습니다"
    else
      why = string.format("시즌 예상(%s)이 지금보다 높지 않고 지금 평소가 이상입니다", fmtG(s.seasonTop))
    end
  elseif s.partial then
    why = string.format("시즌 예상 ~%s(%+.0f%%)이지만 양이 많고 지금도 비쌉니다 — 일부는 지금, 나머지는 시즌에",
      fmtG(s.seasonTop), s.seasonGain * 100)
  elseif s.state == "split" then
    why = string.format("다 파는 데 %d일 넘게 걸려 지금부터 조금씩 파는 편이 낫습니다", cfg.holdWarn)
  elseif s.state == "wait" then
    why = s.now and string.format("최저가가 %s 이상이 되면 파세요 (지금 %s · 평소 %s)", fmtG(s.sellLine), fmtG(s.now), fmtG(s.usual))
      or "지금 가격을 모릅니다"
  else
    why = "가격 기록이 없어 판단하지 못합니다"
  end
  lines[1] = why
  if s.days then
    lines[#lines + 1] = string.format("%s개를 다 파는 데 약 %s  ", BreakUpLargeNumbers(s.count), daysText(s))
      .. grey(string.format("(지역 하루 %s개 × 점유 %d%%)", BreakUpLargeNumbers(math.floor(s.perDay + 0.5)), cfg.share))
  else
    lines[#lines + 1] = grey("판매량 정보가 없어 며칠 걸릴지 모릅니다")
  end
  if s.myBuy and s.now then
    local roi = s.now * (1 - ns.AH_CUT) / s.myBuy - 1
    lines[#lines + 1] = "지금 최저가에 팔면 매입가보다 " .. color(roi >= 0 and "19c37d" or "e5604f", string.format("%+.0f%%", roi * 100))
      .. grey(" (수수료 뺌" .. (s.myBuySmart and "" or ", 전체 구매 평균 기준") .. ")")
  end
  if s.nowSrc then lines[#lines + 1] = grey("최저가: " .. s.nowSrc .. (s.viaTSM and " · 수량: TSM 전체 캐릭터 + 전투부대 은행" or " · 수량: 이 캐릭터 + 전투부대 은행만 (TSM 없음)")) end
  tb.detail:SetText(table.concat(lines, "\n"))
end

-- "123만g": short enough for four totals on one line
local function goldShort(c)
  local g = (c or 0) / 10000
  if g >= 10000 then return string.format("%s만g", BreakUpLargeNumbers(math.floor(g / 10000 + 0.5))) end
  return BreakUpLargeNumbers(math.floor(g + 0.5)) .. "g"
end

function M.RefreshStock()
  M.RebuildStock()
  toffset = math.min(toffset, math.max(0, #stockList - ROWS))
  local sum, total, slow = {}, 0, 0
  for _, s in ipairs(stockList) do
    local v = s.value or 0
    total = total + v
    sum[s.state] = (sum[s.state] or 0) + v
    if s.days and s.days >= mdb().holdWarn then slow = slow + v end
  end
  for i = 1, ROWS do
    local row = trows[i]
    local s = stockList[i + toffset]
    row.id = s and s.id
    if s then
      local v = stockRowValues(s)
      for key, fs in pairs(row.cells) do fs:SetText(v[key] or "") end
      row.icon:SetTexture(C_Item.GetItemIconByID(s.id))
      row.sel:SetShown(s.id == stockSel)
      row:Show()
    else
      row:Hide()
    end
  end
  frame.summary:SetText(string.format("재고 %d종 · 묶인 골드 약 %s · 그중 다 파는 데 %d일 이상 %s%s", #stockList,
    color("19c37d", gold(total)), mdb().holdWarn, color("e0b54a", gold(slow)),
    grey(scanning() and string.format("  조회 중 %d / %d", scanDone, math.max(scanTotal, scanDone)) or "")))
  frame.stockSums:SetText(string.format("%s %s   %s %s   %s %s", TSTATE_TEXT.sell, goldShort((sum.sell or 0) + (sum.process or 0)),
    TSTATE_TEXT.split, goldShort(sum.split), TSTATE_TEXT.season, goldShort(sum.season)))
  frame.scanBtn:SetText(scanning() and "조회 중…" or "다시 조회")
  frame.scanBtn:SetEnabled(not scanning())
  frame.stockEmpty:SetShown(#stockList == 0)
  M.UpdateStockBox()
end

function M.Refresh()
  if not frame or not frame:IsShown() then return end
  if mode == "sell" then M.RefreshSell() elseif mode == "craft" then M.RefreshCraft()
  elseif mode == "stock" then M.RefreshStock() else M.RefreshBuy() end
end

local function scanBagItems()
  M.RebuildSell()
  local ids = {}
  for _, s in ipairs(sellList) do
    if s.state ~= "nobase" and not fresh(s.id) then ids[#ids + 1] = s.id end
  end
  if #ids > 0 then
    scanTotal, scanDone = #ids + #queue + (current and 1 or 0), 0
    M.Scan(ids, true)
  end
end

-- the stock list works from the hourly data; [다시 조회] searches what you hold
local function scanStockItems()
  M.RebuildStock()
  local ids = {}
  for _, s in ipairs(stockList) do
    if s.state ~= "nobase" and not fresh(s.id) then ids[#ids + 1] = s.id end
  end
  if #ids > 0 then
    scanTotal, scanDone = #ids + #queue + (current and 1 or 0), 0
    M.Scan(ids, true)
  end
end

-- called from the [올리기] button's OnClick (posting also needs a real click)
function M.Post()
  local s = selectedSell()
  if not s or posting then return end
  local price = parseGold(frame.priceBox:GetText())
  local qty = tonumber(frame.sqtyBox:GetText())
  if not price or not qty or qty < 1 then return end
  if s.floor and price < s.floor and not s.belowOk then
    s.belowOk = true
    setSellStatus(color("e5604f", "하한보다 낮습니다. 그래도 올리려면 한 번 더 누르세요."))
    return
  end
  local loc = ItemLocation:CreateFromBagAndSlot(s.bag, s.slot)
  if not loc or not C_Item.DoesItemExist(loc) or C_Item.GetItemID(loc) ~= s.id then
    setSellStatus(color("e5604f", "가방이 바뀌었습니다. 다시 눌러주세요."))
    M.Refresh()
    return
  end
  local maxPost = C_AuctionHouse.GetAvailablePostCount(loc) or qty
  if qty > maxPost then qty = maxPost end
  local duration = mdb().duration
  local token = {}
  posting = { id = s.id, qty = qty, price = price, name = s.name, token = token }
  -- returns true when the game wants its own confirmation first; hand it the post like Blizzard's UI
  local needsConfirm = C_AuctionHouse.PostCommodity(loc, duration, qty, price)
  if needsConfirm then
    local sf = AuctionHouseFrame and AuctionHouseFrame.CommoditiesSellFrame
    if sf and sf.CachePendingPost then pcall(sf.CachePendingPost, sf, loc, duration, qty, price) end
  end
  setSellStatus(grey("올리는 중…"))
  C_Timer.After(8, function()
    if posting and posting.token == token then -- no confirmation event: let the user try again
      posting = nil
      setSellStatus(grey("응답이 없습니다. 경매장 오류 메시지를 확인하세요."))
      M.Refresh()
    end
  end)
  M.Refresh()
end

local sellEvents = CreateFrame("Frame")
sellEvents:RegisterEvent("AUCTION_HOUSE_AUCTION_CREATED")
sellEvents:RegisterEvent("BAG_UPDATE_DELAYED")
sellEvents:SetScript("OnEvent", function(_, event)
  if event == "AUCTION_HOUSE_AUCTION_CREATED" and posting then
    ns.say(string.format("등록: %s %s개 × %s", posting.name, BreakUpLargeNumbers(posting.qty), money(posting.price)))
    local id = posting.id
    posting = nil
    setSellStatus(color("19c37d", "등록했습니다."))
    M.Scan({ id }, true)
    M.Refresh()
  elseif event == "BAG_UPDATE_DELAYED" and mode == "sell" and frame and frame:IsShown() then
    M.Refresh()
  end
end)

-- the selected mode button stays clickable but highlighted and marked with ●
local function styleModeButtons()
  local function style(btn, isOn, label)
    btn:SetText(isOn and ("● " .. label) or label)
    if isOn then btn:LockHighlight() else btn:UnlockHighlight() end
  end
  style(frame.modeBuy, mode == "buy", "사기")
  style(frame.modeSell, mode == "sell", "팔기")
  style(frame.modeCraft, mode == "craft", "제작")
  style(frame.modeStock, mode == "stock", "재고")
end

function M.SetMode(m)
  mode = m
  frame.buyView:SetShown(m == "buy")
  frame.sellView:SetShown(m == "sell")
  frame.craftView:SetShown(m == "craft")
  frame.stockView:SetShown(m == "stock")
  styleModeButtons()
  if m == "sell" then scanBagItems() elseif m == "craft" then scanCraftItems() end
  M.Refresh()
end

local function numberBox(parent, width, value, onChange)
  local box = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
  box:SetSize(width, 20)
  box:SetAutoFocus(false)
  box:SetNumeric(true)
  box:SetMaxLetters(7)
  box:SetText(tostring(value))
  box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  box:SetScript("OnTextChanged", function(self, user) if user then onChange(tonumber(self:GetText())) end end)
  return box
end

-- header row + list of ROWS rows inside `parent`; returns the list frame
local function buildTable(parent, cols, rowStore, onSelect, onWheel)
  local header = CreateFrame("Frame", nil, parent)
  header:SetPoint("TOPLEFT", 0, -30)
  header:SetPoint("RIGHT", 0, 0)
  header:SetHeight(18)
  for _, c in ipairs(cols) do
    local fs = header:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    fs:SetPoint("LEFT", c.x, 0)
    fs:SetWidth(c.w)
    fs:SetJustifyH(c.justify)
    fs:SetText(c.title)
    header[c.key] = fs
  end
  local list = CreateFrame("Frame", nil, parent)
  list.header = header
  list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -2)
  list:SetPoint("RIGHT", 0, 0)
  list:SetHeight(ROWS * ROW_H)
  list:EnableMouseWheel(true)
  list:SetScript("OnMouseWheel", function(_, delta) onWheel(delta) M.Refresh() end)
  for i = 1, ROWS do rowStore[i] = buildRow(list, i, cols, onSelect) end
  return list
end

local function boxFrame(parent, anchor)
  local b = CreateFrame("Frame", nil, parent, "BackdropTemplate")
  b:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -6)
  b:SetPoint("BOTTOMRIGHT", 0, 0)
  b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  b:SetBackdropColor(0, 0, 0, 0.35)
  b:SetBackdropBorderColor(0.25, 0.25, 0.25, 1)
  b.title = b:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  b.title:SetPoint("TOPLEFT", 10, -8)
  b.detail = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  b.detail:SetPoint("TOPLEFT", b.title, "BOTTOMLEFT", 0, -6)
  b.detail:SetPoint("RIGHT", b, "RIGHT", -250, 0)
  b.detail:SetJustifyH("LEFT")
  b.detail:SetSpacing(3)
  return b
end

local function buildFrame()
  frame = CreateFrame("Frame", "WowMarketTab", AuctionHouseFrame)
  frame:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 8, -64)
  frame:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -8, 30)
  frame:Hide()

  local cfg = mdb()
  -- shared top bar: 사기 / 팔기 / 제작 / 재고, 다시 조회, summary
  frame.modeBuy = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.modeBuy:SetSize(48, 22)
  frame.modeBuy:SetPoint("TOPLEFT", 4, -2)
  frame.modeBuy:SetText("사기")
  frame.modeBuy:SetScript("OnClick", function() M.SetMode("buy") end)
  frame.modeSell = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.modeSell:SetSize(48, 22)
  frame.modeSell:SetPoint("LEFT", frame.modeBuy, "RIGHT", 2, 0)
  frame.modeSell:SetText("팔기")
  frame.modeSell:SetScript("OnClick", function() M.SetMode("sell") end)
  frame.modeCraft = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.modeCraft:SetSize(48, 22)
  frame.modeCraft:SetPoint("LEFT", frame.modeSell, "RIGHT", 2, 0)
  frame.modeCraft:SetText("제작")
  frame.modeCraft:SetScript("OnClick", function() M.SetMode("craft") end)
  frame.modeStock = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.modeStock:SetSize(48, 22)
  frame.modeStock:SetPoint("LEFT", frame.modeCraft, "RIGHT", 2, 0)
  frame.modeStock:SetText("재고")
  frame.modeStock:SetScript("OnClick", function() M.SetMode("stock") end)

  frame.scanBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.scanBtn:SetSize(74, 22)
  frame.scanBtn:SetPoint("LEFT", frame.modeStock, "RIGHT", 8, 0)
  frame.scanBtn:SetText("다시 조회")
  frame.scanBtn:SetScript("OnClick", function()
    if mode == "sell" then scanBagItems() elseif mode == "craft" then scanCraftItems()
    elseif mode == "stock" then scanStockItems() else M.ScanAll() end
    M.Refresh()
  end)

  -- summary sits in the empty strip above the button row so it never collides with the controls
  frame.summary = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.summary:SetPoint("BOTTOMRIGHT", frame, "TOPRIGHT", -6, 8)
  frame.summary:SetJustifyH("RIGHT")

  -- ---------------- buy view
  local bv = CreateFrame("Frame", nil, frame)
  bv:SetAllPoints()
  frame.buyView = bv

  local l1 = bv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l1:SetPoint("LEFT", frame.scanBtn, "RIGHT", 12, 0)
  -- labels kept short (and gaps tight) so the row still fits with the season box
  l1:SetText("순익%")
  frame.netBox = numberBox(bv, 30, cfg.net, function(v)
    if v and v >= 0 and v <= 200 then mdb().net = v reanalyzeAll() M.Refresh() end
  end)
  frame.netBox:SetPoint("LEFT", l1, "RIGHT", 6, 0)
  local l6 = bv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l6:SetPoint("LEFT", frame.netBox, "RIGHT", 10, 0)
  l6:SetText(color("5fa8e8", "시즌%"))
  frame.seasonNetBox = numberBox(bv, 30, cfg.seasonNet, function(v)
    if v and v >= 0 and v <= 500 then mdb().seasonNet = v reanalyzeAll() M.Refresh() end
  end)
  frame.seasonNetBox:SetPoint("LEFT", l6, "RIGHT", 6, 0)
  local l4 = bv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l4:SetPoint("LEFT", frame.seasonNetBox, "RIGHT", 10, 0)
  l4:SetText("점유%")
  frame.shareBox = numberBox(bv, 28, cfg.share, function(v)
    if v and v >= 1 and v <= 100 then mdb().share = v reanalyzeAll() M.Refresh() end
  end)
  frame.shareBox:SetPoint("LEFT", l4, "RIGHT", 6, 0)
  local l5 = bv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l5:SetPoint("LEFT", frame.shareBox, "RIGHT", 10, 0)
  l5:SetText("최소판매")
  frame.minBox = numberBox(bv, 40, cfg.minDaily, function(v)
    if v and v >= 0 then mdb().minDaily = v reanalyzeAll() M.Refresh() end
  end)
  frame.minBox:SetPoint("LEFT", l5, "RIGHT", 6, 0)
  local function hint(over, text)
    local hit = CreateFrame("Frame", nil, over:GetParent())
    hit:SetAllPoints(over)
    hit:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
      GameTooltip:SetText(text, 1, 1, 1, 1, true)
      GameTooltip:Show()
    end)
    hit:SetScript("OnLeave", function() GameTooltip:Hide() end)
  end
  for _, w in ipairs({ { l1, "목표 순익: 평소가에 되팔 때 수수료 빼고 남겨야 할 %" },
                       { l6, "시즌 매수 목표 순익: 시즌 예상가에 팔 때 수수료 빼고 남겨야 할 %. 몇 달 들고 가고 예상가도 추정이라 일반보다 높게 (기본 30)" },
                       { l4, "지역 하루 판매량 중 내가 가져갈 수 있다고 볼 몫 (다른 판매자와 나눠 팔기 때문)" },
                       { l5, "하루 판매량이 이보다 적으면 '판매 느림'으로 내려 보내고, 절반도 안 되면 목록에서 숨기고 조회도 하지 않습니다" } }) do
    hint(w[1], w[2])
  end
  local pc = CreateFrame("CheckButton", nil, bv, "UICheckButtonTemplate")
  pc:SetSize(22, 22)
  pc:SetPoint("LEFT", frame.minBox, "RIGHT", 10, 0)
  pc:SetChecked(cfg.process)
  pc:SetScript("OnClick", function(self) mdb().process = self:GetChecked() and true or false reanalyzeAll() M.Refresh() end)
  local l3 = bv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l3:SetPoint("LEFT", pc, "RIGHT", 2, 0)
  l3:SetText("추출")

  -- 분류: categories you never buy are hidden from the list and left out of every scan
  local catBtn = CreateFrame("Button", nil, bv, "UIPanelButtonTemplate")
  catBtn:SetSize(64, 22)
  catBtn:SetPoint("LEFT", l3, "RIGHT", 12, 0)
  frame.catBtn = catBtn
  local function catLabel()
    local n = 0
    for _, v in pairs(mdb().skipCats) do if v then n = n + 1 end end
    catBtn:SetText(n > 0 and string.format("분류 -%d", n) or "분류")
  end
  catLabel()
  local CAT_ORDER = { "광석", "보석", "세공 보석", "부산물", "약초", "영약", "물약", "음식", "티끌", "기타" }
  catBtn:SetScript("OnClick", function(self)
    local present, seen = {}, {}
    for _, it in pairs((WowMarketData or {}).items or {}) do
      if it.c and it.c ~= "" then seen[it.c] = true end
    end
    for _, c in ipairs(CAT_ORDER) do if seen[c] then present[#present + 1] = c seen[c] = nil end end
    for c in pairs(seen) do present[#present + 1] = c end
    if not (MenuUtil and MenuUtil.CreateContextMenu) then return end
    MenuUtil.CreateContextMenu(self, function(_, root)
      root:CreateTitle("시세판에 넣을 분류")
      for _, c in ipairs(present) do
        root:CreateCheckbox(c, function() return not mdb().skipCats[c] end, function()
          local s = mdb().skipCats
          s[c] = (not s[c]) or nil
          catLabel()
          resort()
          M.Refresh()
        end)
      end
    end)
  end)
  catBtn:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    GameTooltip:SetText("체크를 끈 분류는 목록에서 빠지고 조회도 하지 않습니다", 1, 1, 1, 1, true)
    GameTooltip:Show()
  end)
  catBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

  frame.list = buildTable(bv, COLS, rows, function(id) M.Select(id) end,
    function(delta) offset = math.max(0, offset - delta * 3) end)

  -- the profit column's title is the sort switch: total profit <-> profit per day while it sells
  local profitTitle = frame.list.header.profit
  local sortBtn = CreateFrame("Button", nil, frame.list.header)
  sortBtn:SetAllPoints(profitTitle)
  sortBtn:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
  local function sortLabel() profitTitle:SetText(mdb().sortDaily and "하루 이익 ▼" or "예상 이익 ▼") end
  sortLabel()
  sortBtn:SetScript("OnClick", function()
    mdb().sortDaily = not mdb().sortDaily
    offset = 0
    sortLabel()
    resort()
    M.Refresh()
  end)
  sortBtn:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    GameTooltip:SetText("눌러서 매수 정렬 바꾸기\n예상 이익: 다 팔았을 때의 전체 이익\n하루 이익: 전체 이익 ÷ 다 팔리는 날수 (하루 판매 × 점유%, 최소 1일)\n시즌 매수는 항상 전체 이익순입니다", 1, 1, 1, 1, true)
    GameTooltip:Show()
  end)
  sortBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

  local fb = boxFrame(bv, frame.list)
  local ql = fb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  ql:SetPoint("TOPRIGHT", -150, -10)
  ql:SetText("수량")
  frame.qtyBox = numberBox(fb, 70, "", function() M.UpdateBuyBox() end)
  frame.qtyBox:SetPoint("LEFT", ql, "RIGHT", 8, 0)
  fb.button = CreateFrame("Button", nil, fb, "UIPanelButtonTemplate")
  fb.button:SetSize(130, 26)
  fb.button:SetPoint("TOPRIGHT", -10, -34)
  fb.button:SetText("구매 검토")
  fb.button:SetScript("OnClick", function() M.StartPurchase() end)
  frame.status = fb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.status:SetPoint("TOPRIGHT", fb.button, "BOTTOMRIGHT", 0, -6)
  frame.buy = fb

  -- ---------------- sell view
  local sv = CreateFrame("Frame", nil, frame)
  sv:SetAllPoints()
  sv:Hide()
  frame.sellView = sv

  local sl = buildTable(sv, SCOLS, srows, function(id) M.SelectSell(id) end,
    function(delta) soffset = math.max(0, soffset - delta * 3) end)
  frame.sellEmpty = sv:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  frame.sellEmpty:SetPoint("TOP", sl, "TOP", 0, -40)
  frame.sellEmpty:SetText("가방에 추적 품목이 없습니다")

  local sb = boxFrame(sv, sl)
  local pl = sb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  pl:SetPoint("TOPRIGHT", -178, -12)
  pl:SetText("개당 (골드)")
  frame.priceBox = CreateFrame("EditBox", nil, sb, "InputBoxTemplate")
  frame.priceBox:SetSize(80, 20)
  frame.priceBox:SetPoint("LEFT", pl, "RIGHT", 8, 0)
  frame.priceBox:SetAutoFocus(false)
  frame.priceBox:SetMaxLetters(12)
  frame.priceBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  frame.priceBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  frame.priceBox:SetScript("OnTextChanged", function(_, user)
    if user then
      local s = selectedSell()
      if s then s.belowOk = nil end
      M.UpdateSellBox()
    end
  end)
  local sq = sb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  sq:SetPoint("TOPRIGHT", pl, "BOTTOMRIGHT", 0, -16)
  sq:SetText("수량")
  frame.sqtyBox = numberBox(sb, 80, "", function() M.UpdateSellBox() end)
  frame.sqtyBox:SetPoint("LEFT", sq, "RIGHT", 8, 0)
  sb.duration = CreateFrame("Button", nil, sb, "UIPanelButtonTemplate")
  sb.duration:SetSize(70, 22)
  sb.duration:SetPoint("TOPRIGHT", -10, -6)
  sb.duration:SetScript("OnClick", function()
    local d = mdb().duration % 3 + 1
    mdb().duration = d
    M.UpdateSellBox()
  end)
  sb.button = CreateFrame("Button", nil, sb, "UIPanelButtonTemplate")
  sb.button:SetSize(70, 24)
  sb.button:SetPoint("TOPRIGHT", -10, -36) -- beside the quantity box, same column as the duration button
  sb.button:SetText("올리기")
  sb.button:SetScript("OnClick", function() M.Post() end)
  frame.sellStatus = sb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.sellStatus:SetPoint("BOTTOMRIGHT", -10, 8)
  frame.sellStatus:SetWidth(320)
  frame.sellStatus:SetJustifyH("RIGHT")
  frame.sell = sb
  -- right column under the price/quantity boxes: ore vs prospecting table
  sb.proc = sb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  sb.proc:SetPoint("TOPLEFT", sb, "TOPRIGHT", -240, -66)
  sb.proc:SetWidth(230)
  sb.proc:SetJustifyH("LEFT")
  sb.proc:SetSpacing(3)

  -- clickable price tiers (like Auctionator's listing view): click one to post at that price
  sb.tiers = {}
  for i = 1, SELL_TIERS do
    local b = CreateFrame("Button", nil, sb, "BackdropTemplate")
    b:SetSize(86, 30)
    if i == 1 then
      b:SetPoint("TOPLEFT", sb.title, "BOTTOMLEFT", 0, -6)
    else
      b:SetPoint("LEFT", sb.tiers[i - 1], "RIGHT", 4, 0)
    end
    b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    b:SetBackdropColor(1, 1, 1, 0.05)
    b:SetBackdropBorderColor(0.3, 0.3, 0.3, 1)
    b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    b.text:SetPoint("CENTER")
    b.text:SetJustifyH("CENTER")
    b:SetScript("OnClick", function(self)
      if not self.price then return end
      local s = selectedSell()
      if s then s.belowOk = nil end
      frame.priceBox:ClearFocus()
      frame.priceBox:SetText(goldText(self.price))
      M.UpdateSellBox()
    end)
    b:SetScript("OnEnter", function(self)
      if not self.tier then return end
      local t = self.tier
      GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
      GameTooltip:SetText(money(t.price), 1, 1, 1)
      GameTooltip:AddLine(string.format("다른 판매자 %s개", BreakUpLargeNumbers(t.others)), 0.8, 0.8, 0.8)
      if t.mine > 0 then GameTooltip:AddLine(string.format("내 매물 %s개", BreakUpLargeNumbers(t.mine)), 0.1, 0.76, 0.49) end
      GameTooltip:AddLine("누르면 이 가격으로 올립니다", 0.6, 0.6, 0.6)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    sb.tiers[i] = b
  end
  sb.detail:ClearAllPoints()
  sb.detail:SetPoint("TOPLEFT", sb.tiers[1], "BOTTOMLEFT", 0, -8)
  sb.detail:SetPoint("RIGHT", sb, "RIGHT", -250, 0)

  -- ---------------- craft view
  local cv = CreateFrame("Frame", nil, frame)
  cv:SetAllPoints()
  cv:Hide()
  frame.craftView = cv
  local cl = buildTable(cv, CCOLS, crows, function(rid) M.SelectCraft(rid) end,
    function(delta) coffset = math.max(0, coffset - delta * 3) end)
  frame.craftEmpty = cv:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  frame.craftEmpty:SetPoint("TOP", cl, "TOP", 0, -40)
  frame.craftEmpty:SetText("연금술(또는 요리) 창을 한 번 열면 레시피를 읽어옵니다")
  local cb = boxFrame(cv, cl)
  cb.detail:SetPoint("RIGHT", cb, "RIGHT", -10, 0) -- no controls on the right: use the full width
  frame.craft = cb

  -- ---------------- stock view
  local tv = CreateFrame("Frame", nil, frame)
  tv:SetAllPoints()
  tv:Hide()
  frame.stockView = tv
  local l2 = tv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l2:SetPoint("LEFT", frame.scanBtn, "RIGHT", 12, 0)
  l2:SetText("보유경고")
  frame.daysBox = numberBox(tv, 28, cfg.holdWarn, function(v)
    if v and v >= 1 and v <= 365 then mdb().holdWarn = v M.Refresh() end
  end)
  frame.daysBox:SetPoint("LEFT", l2, "RIGHT", 6, 0)
  hint(l2, "다 파는 데 이 일수 이상 걸리는 재고를 노란색으로 표시하고 '나눠 팔기'를 권합니다 (기본 30). [사기] 목록의 '보유N일'도 같은 기준입니다. 보유량은 살 수량을 줄이지 않습니다")
  local l7 = tv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l7:SetPoint("LEFT", frame.daysBox, "RIGHT", 10, 0)
  l7:SetText(color("5fa8e8", "보유%"))
  frame.holdNetBox = numberBox(tv, 30, cfg.holdNet, function(v)
    if v and v >= 0 and v <= 500 then mdb().holdNet = v M.Refresh() end
  end)
  frame.holdNetBox:SetPoint("LEFT", l7, "RIGHT", 6, 0)
  hint(l7, "시즌 예상가에 파는 것이 지금 파는 것보다 이만큼 이상 나으면 '시즌까지 보유' (기본 30). 새로 살 때 쓰는 [사기]의 시즌%와는 따로입니다")
  frame.stockSums = tv:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.stockSums:SetPoint("LEFT", frame.holdNetBox, "RIGHT", 12, 0)
  local tl = buildTable(tv, TCOLS, trows, function(id) M.SelectStock(id) end,
    function(delta) toffset = math.max(0, toffset - delta * 3) end)
  frame.stockEmpty = tv:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  frame.stockEmpty:SetPoint("TOP", tl, "TOP", 0, -40)
  frame.stockEmpty:SetText("가지고 있는 추적 품목이 없습니다")
  local tb = boxFrame(tv, tl)
  tb.detail:SetPoint("RIGHT", tb, "RIGHT", -10, 0) -- no controls on the right: use the full width
  frame.stock = tb

  styleModeButtons()
  frame:SetScript("OnShow", function()
    ns.suppressPanel = true
    if WowMarketPanel then WowMarketPanel:Hide() end
    reanalyzeAll()
    if mode == "craft" then
      scanCraftItems()
    elseif mode == "sell" then
      scanBagItems()
    elseif mode == "buy" and not scanning() and time() - lastScanAt > RESCAN_AFTER then
      M.ScanAll()
    end
    M.Refresh()
  end)
  frame:SetScript("OnHide", function()
    ns.suppressPanel = false
    if pending then
      C_AuctionHouse.CancelCommoditiesPurchase()
      endPurchase()
    end
  end)
end

-- ------------------------------------------------------------------ tab button
-- Prefer Auctionator's bundled LibAHTab so our tab sits next to Auctionator's tabs instead of on
-- top of them; otherwise add a tab the same way that library does.
local function createTab()
  local lib = LibStub and LibStub("LibAHTab-1-0", true)
  if lib then
    lib:CreateTab("WowMarket", frame, "시세판", "시세판 — 지금 살 만한 것")
    return
  end
  local last = AuctionHouseFrame.Tabs[#AuctionHouseFrame.Tabs]
  local tab = CreateFrame("Button", "WowMarketTabButton", AuctionHouseFrame, "AuctionHouseFrameDisplayModeTabTemplate")
  tab:SetText("시세판")
  PanelTemplates_TabResize(tab, 20, nil, 70)
  tab:SetPoint("TOPLEFT", last, "TOPRIGHT", 3, 0)
  PanelTemplates_DeselectTab(tab)
  tab:SetScript("OnClick", function()
    AuctionHouseFrame:SetDisplayMode({})
    AuctionHouseFrame.displayMode = nil
    for _, t in ipairs(AuctionHouseFrame.Tabs) do PanelTemplates_DeselectTab(t) end
    PanelTemplates_SelectTab(tab)
    AuctionHouseFrame:SetTitle("시세판 — 지금 살 만한 것")
    frame:Show()
  end)
  hooksecurefunc(AuctionHouseFrame, "SetDisplayMode", function(_, mode)
    if mode ~= nil and #mode > 0 then
      frame:Hide()
      PanelTemplates_DeselectTab(tab)
    end
  end)
end

local init = CreateFrame("Frame")
init:RegisterEvent("AUCTION_HOUSE_SHOW")
init:SetScript("OnEvent", function()
  if frame or not AuctionHouseFrame then return end
  local ok, err = pcall(function()
    buildFrame()
    createTab()
  end)
  if not ok then
    ns.say(color("e5604f", "시세판 탭을 만들지 못했습니다: ") .. tostring(err))
  end
end)
