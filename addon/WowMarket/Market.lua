-- WowMarket: "시세판" tab inside the auction house.
--
-- Scans every tracked commodity (one search at a time, respecting the AH throttle), works out how
-- many units are worth buying right now and the expected profit, and lists them best-first.
-- Buying is two clicks per item — [구매 검토] then [구매 확정] — because Blizzard only allows
-- purchases from a real click. Nothing is ever bought automatically.
--
-- Rule per item (see README "경매장 탭"):
--   sell value  = usual lowest price (14-day median of the cheapest listing) × 0.95
--                 or, for ore with recorded prospecting yields, the processing value if higher
--   max buy     = sell value / (1 + target net margin)
--   buy         = every listed unit at or below max buy, capped at daily sales × days of stock
--   profit      = units × sell value − cost

local ADDON_NAME, ns = ...

local ROWS = 13
local ROW_H = 22
local SCAN_TIMEOUT = 6     -- seconds to wait for one search before moving on
local RESCAN_AFTER = 600   -- a tab re-open rescans if the last scan is older than this
local SORTS = { { sortOrder = (Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0, reverseSort = false } }
local MDEFAULTS = { net = 10, days = 3, process = true }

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
  return db.market
end

local fmtG, color, grey = ns.fmtG, ns.color, ns.grey

local function money(c)
  return c and GetMoneyString(math.floor(c + 0.5), true) or "–"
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
  local sellRef = it.b.min[3]
  local unitValue = sellRef * (1 - ns.AH_CUT)
  local pv = cfg.process and ns.processValue(id) or nil
  if pv and pv > unitValue then
    unitValue = pv
    r.viaProcess = true
  end
  local maxBuy = math.floor(unitValue / (1 + net))
  r.sellRef, r.unitValue, r.maxBuy = sellRef, unitValue, maxBuy

  local L = ns.live[id]
  if not L or time() - L.at > ns.LIVE_TTL then
    r.state = "unscanned"
    r.min = it.cur and it.cur.min
    r.prelim = r.min and (unitValue / r.min - 1) or nil
    return r
  end

  local perDay = ns.tsmValue("DBRegionSoldPerDay", id) or it.sd
  local cap = perDay and perDay > 0 and math.max(1, math.floor(perDay * cfg.days)) or nil
  local q, cost, below = 0, 0, 0
  for _, lot in ipairs(L.lots) do
    if lot[1] > maxBuy then break end
    below = below + lot[2]
    local take = cap and math.min(lot[2], cap - q) or lot[2]
    if take > 0 then
      q = q + take
      cost = cost + take * lot[1]
    end
  end
  r.scannedAt = L.at
  r.min = L.lots[1] and L.lots[1][1] or nil
  r.listed = L.total
  r.qty, r.cost = q, cost
  r.avg = q > 0 and cost / q or nil
  r.profit = q > 0 and (q * unitValue - cost) or 0
  r.roi = r.avg and (unitValue / r.avg - 1) or nil
  r.capped = cap and below > q
  r.perDay = perDay
  r.more = (not L.full) and L.lots[#L.lots] and L.lots[#L.lots][1] <= maxBuy
  r.state = q > 0 and "buy" or (L.total == 0 and "empty" or "none")
  return r
end

local STATE_RANK = { buy = 0, unscanned = 1, none = 2, empty = 3, nobase = 4 }
local function resort()
  wipe(order)
  for id in pairs(results) do order[#order + 1] = id end
  table.sort(order, function(a, b)
    local ra, rb = results[a], results[b]
    if ra.state ~= rb.state then return STATE_RANK[ra.state] < STATE_RANK[rb.state] end
    if ra.state == "buy" then return ra.profit > rb.profit end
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
local scanner = CreateFrame("Frame")

local function scanning() return current ~= nil or #queue > 0 end

local function finishCurrent()
  if current then
    results[current.id] = analyze(current.id)
    scanDone = scanDone + 1
    current = nil
    resort()
    if frame and frame:IsShown() then M.Refresh() end
  end
end

local function step()
  if current and current.sentAt and GetTime() - current.sentAt > SCAN_TIMEOUT then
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
    if GetTime() - current.since > SCAN_TIMEOUT then finishCurrent() end -- never cached: skip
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

function M.ScanAll()
  wipe(queue)
  local ids = {}
  for id in pairs((WowMarketData or {}).items or {}) do
    local r = results[id] or analyze(id)
    if r.state ~= "nobase" then ids[#ids + 1] = id end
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
      ns.say(string.format("구매 완료: %s %s개, 총 %s", results[id].name, BreakUpLargeNumbers(pending.qty), money(pending.total)))
    end
    endPurchase()
    if id then M.Scan({ id }, true) end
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
  if not r or r.state ~= "buy" or not qty or qty < 1 then return end
  if pending then return end
  pending = { id = r.id, qty = qty, expectedUnit = r.avg, maxBuy = r.maxBuy }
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
    lines[#lines + 1] = color("e5604f", "평균 단가가 매수 상한(" .. fmtG(p.maxBuy) .. ")을 넘습니다 — 취소를 권합니다")
  else
    local net = r.unitValue / p.unit - 1
    lines[#lines + 1] = color("19c37d", string.format("예상 순익 %+.1f%%  (약 %s)", net * 100, money(p.qty * r.unitValue - p.total)))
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
  { key = "name", title = "품목", x = 34, w = 190, justify = "LEFT" },
  { key = "state", title = "판단", x = 228, w = 64, justify = "LEFT" },
  { key = "qty", title = "살 수량", x = 296, w = 70, justify = "RIGHT" },
  { key = "avg", title = "평균 단가", x = 370, w = 74, justify = "RIGHT" },
  { key = "maxBuy", title = "매수 상한", x = 448, w = 74, justify = "RIGHT" },
  { key = "sellRef", title = "평소가", x = 526, w = 70, justify = "RIGHT" },
  { key = "profit", title = "예상 이익", x = 600, w = 84, justify = "RIGHT" },
  { key = "roi", title = "순익률", x = 688, w = 56, justify = "RIGHT" },
}

local STATE_TEXT = {
  buy = color("19c37d", "매수"),
  unscanned = grey("조회 전"),
  none = grey("상한 초과"),
  empty = grey("매물 없음"),
  nobase = grey("기준 없음"),
}

local function rowValues(r)
  local v = { state = STATE_TEXT[r.state] or "" }
  v.name = r.name .. (r.rank and (" " .. (r.rank == 2 and color("f0c24b", "◆◆") or color("9fb3c8", "◆"))) or "")
  if r.prov then v.name = v.name .. " " .. color("b28cff", "T") end
  if r.viaProcess then v.name = v.name .. " " .. color("d9824b", "감정") end
  v.maxBuy = fmtG(r.maxBuy)
  v.sellRef = fmtG(r.sellRef)
  if r.state == "buy" then
    v.qty = BreakUpLargeNumbers(r.qty) .. (r.capped and grey("*") or "")
    v.avg = fmtG(r.avg)
    v.profit = color("19c37d", "+" .. fmtG(r.profit))
    v.roi = color("19c37d", string.format("%.0f%%", r.roi * 100))
  elseif r.state == "unscanned" then
    v.avg = r.min and grey(fmtG(r.min)) or ""
    v.roi = r.prelim and grey(string.format("%.0f%%", r.prelim * 100)) or ""
  elseif r.state == "none" then
    v.avg = r.min and fmtG(r.min) or ""
  end
  return v
end

local function buildRow(i)
  local row = CreateFrame("Button", nil, frame.list)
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
  for _, c in ipairs(COLS) do
    local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", c.x, 0)
    fs:SetWidth(c.w)
    fs:SetJustifyH(c.justify)
    fs:SetWordWrap(false)
    row.cells[c.key] = fs
  end
  row:SetScript("OnClick", function(self) M.Select(self.id) end)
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
    frame.qtyBox:SetText(r.state == "buy" and tostring(r.qty) or "")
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
  if r.state == "buy" and qty and qty > 0 then
    local total = costFor(r.id, qty)
    if total then
      local avg = total / qty
      lines[#lines + 1] = string.format("%s개 × 평균 %s = 총 %s", BreakUpLargeNumbers(qty), fmtG(avg), money(total))
      local over = avg > r.maxBuy
      lines[#lines + 1] = (over and color("e5604f", "평균이 매수 상한을 넘습니다") or color("19c37d", string.format("예상 이익 %s (%+.1f%%)", money(qty * r.unitValue - total), (r.unitValue / avg - 1) * 100)))
        .. grey(string.format("   상한 %s · 평소가 %s", fmtG(r.maxBuy), fmtG(r.sellRef)))
      fb.button:SetEnabled(not pending and total <= GetMoney())
      if total > GetMoney() then lines[#lines + 1] = color("e5604f", "골드가 부족합니다") end
    else
      lines[#lines + 1] = color("e5604f", "불러온 매물이 이 수량보다 적습니다")
      fb.button:Disable()
    end
    local notes = {}
    if r.capped then notes[#notes + 1] = string.format("하루 판매 %s개 × %d일로 제한", BreakUpLargeNumbers(math.floor(r.perDay or 0)), mdb().days) end
    if r.more then notes[#notes + 1] = "상한 안쪽 매물이 더 있을 수 있음" end
    if r.viaProcess then notes[#notes + 1] = "감정 가치 기준" end
    notes[#notes + 1] = "조회 " .. ns.ago(r.scannedAt)
    lines[#lines + 1] = grey(table.concat(notes, " · "))
  else
    fb.button:Disable()
    lines[#lines + 1] = grey(r.state == "unscanned" and "아직 조회 전입니다. [다시 조회]를 누르세요."
      or r.state == "nobase" and "매수 기준이 없습니다 (기록·TSM 데이터 없음)."
      or r.state == "empty" and "지금 매물이 없습니다."
      or string.format("지금 최저가 %s가 매수 상한 %s보다 비쌉니다.", fmtG(r.min), fmtG(r.maxBuy)))
  end
  fb.detail:SetText(table.concat(lines, "\n"))
end

function M.Refresh()
  if not frame or not frame:IsShown() then return end
  local maxOffset = math.max(0, #order - ROWS)
  if offset > maxOffset then offset = maxOffset end
  local buyCount, buyProfit = 0, 0
  for _, id in ipairs(order) do
    local r = results[id]
    if r.state == "buy" then buyCount, buyProfit = buyCount + 1, buyProfit + r.profit end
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
  frame.summary:SetText(string.format("매수 %d개 · 예상 이익 합계 %s   %s", buyCount, color("19c37d", money(buyProfit)), grey(scanText)))
  frame.scanBtn:SetText(scanning() and "조회 중…" or "다시 조회")
  frame.scanBtn:SetEnabled(not scanning())
  M.UpdateBuyBox()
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

local function buildFrame()
  frame = CreateFrame("Frame", "WowMarketTab", AuctionHouseFrame)
  frame:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 8, -64)
  frame:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -8, 30)
  frame:Hide()

  local cfg = mdb()
  -- top bar
  frame.scanBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  frame.scanBtn:SetSize(96, 22)
  frame.scanBtn:SetPoint("TOPLEFT", 4, -2)
  frame.scanBtn:SetText("다시 조회")
  frame.scanBtn:SetScript("OnClick", function() M.ScanAll() M.Refresh() end)

  local l1 = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l1:SetPoint("LEFT", frame.scanBtn, "RIGHT", 14, 0)
  l1:SetText("목표 순익 %")
  frame.netBox = numberBox(frame, 32, cfg.net, function(v)
    if v and v >= 0 and v <= 200 then mdb().net = v reanalyzeAll() M.Refresh() end
  end)
  frame.netBox:SetPoint("LEFT", l1, "RIGHT", 8, 0)

  local l2 = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l2:SetPoint("LEFT", frame.netBox, "RIGHT", 14, 0)
  l2:SetText("재고 일수")
  frame.daysBox = numberBox(frame, 28, cfg.days, function(v)
    if v and v >= 1 and v <= 60 then mdb().days = v reanalyzeAll() M.Refresh() end
  end)
  frame.daysBox:SetPoint("LEFT", l2, "RIGHT", 8, 0)

  local pc = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
  pc:SetSize(22, 22)
  pc:SetPoint("LEFT", frame.daysBox, "RIGHT", 12, 0)
  pc:SetChecked(cfg.process)
  pc:SetScript("OnClick", function(self) mdb().process = self:GetChecked() and true or false reanalyzeAll() M.Refresh() end)
  local l3 = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l3:SetPoint("LEFT", pc, "RIGHT", 2, 0)
  l3:SetText("감정 가치 포함")

  frame.summary = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.summary:SetPoint("TOPRIGHT", -6, -7)
  frame.summary:SetJustifyH("RIGHT")

  -- header
  local header = CreateFrame("Frame", nil, frame)
  header:SetPoint("TOPLEFT", 0, -30)
  header:SetPoint("RIGHT", 0, 0)
  header:SetHeight(18)
  for _, c in ipairs(COLS) do
    local fs = header:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    fs:SetPoint("LEFT", c.x, 0)
    fs:SetWidth(c.w)
    fs:SetJustifyH(c.justify)
    fs:SetText(c.title)
  end

  -- list
  frame.list = CreateFrame("Frame", nil, frame)
  frame.list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -2)
  frame.list:SetPoint("RIGHT", 0, 0)
  frame.list:SetHeight(ROWS * ROW_H)
  frame.list:EnableMouseWheel(true)
  frame.list:SetScript("OnMouseWheel", function(_, delta)
    offset = math.max(0, offset - delta * 3)
    M.Refresh()
  end)
  for i = 1, ROWS do rows[i] = buildRow(i) end

  -- buy box
  local fb = CreateFrame("Frame", nil, frame, "BackdropTemplate")
  fb:SetPoint("TOPLEFT", frame.list, "BOTTOMLEFT", 0, -6)
  fb:SetPoint("BOTTOMRIGHT", 0, 0)
  fb:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  fb:SetBackdropColor(0, 0, 0, 0.35)
  fb:SetBackdropBorderColor(0.25, 0.25, 0.25, 1)
  fb.title = fb:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  fb.title:SetPoint("TOPLEFT", 10, -8)
  fb.detail = fb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  fb.detail:SetPoint("TOPLEFT", fb.title, "BOTTOMLEFT", 0, -6)
  fb.detail:SetPoint("RIGHT", fb, "RIGHT", -230, 0)
  fb.detail:SetJustifyH("LEFT")
  fb.detail:SetSpacing(3)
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

  frame:SetScript("OnShow", function()
    ns.suppressPanel = true
    if WowMarketPanel then WowMarketPanel:Hide() end
    reanalyzeAll()
    if not scanning() and time() - lastScanAt > RESCAN_AFTER then M.ScanAll() end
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
