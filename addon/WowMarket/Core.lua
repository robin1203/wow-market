-- WowMarket (시세판) — buy advice in tooltips and next to the auction house.
--
-- Data.lua (WowMarketData) holds, per tracked item, 14-day price bands for each purchase size
-- {p10, p25, median, p75, p90} and the latest hourly snapshot. When an item is searched in the
-- auction house (by Blizzard's UI, Auctionator or TSM — they all fire the same event), the live
-- listings are read and the real average cost for the chosen quantity is judged against those bands.
-- The rules mirror assets/app.js on the website.

local ADDON_NAME = ...

local AH_CUT = 0.05
local RULES = { strongNet = 0.10, trendFloor = 0.97 }
local LIVE_TTL = 600        -- a live scan counts as "live" for 10 minutes
local STALE_DATA = 6 * 3600 -- warn when Data.lua is older than this

local SIG = {
  strong = { label = "적극 매수", color = "19c37d" },
  buy    = { label = "매수",     color = "7fd6a4" },
  hold   = { label = "보통",     color = "e0b54a" },
  high   = { label = "비쌈",     color = "e5604f" },
  sell   = { label = "판매 적기", color = "ff8a5b" },
  thin   = { label = "물량 부족", color = "8b928f" },
  na     = { label = "기준 없음", color = "8b928f" },
}
local SIZE_ORDER = { "min", "p500", "p1000", "p5000" }
local SIZE_QTY = { min = 1, p500 = 500, p1000 = 1000, p5000 = 5000 }
local SIZE_LABEL = { min = "최저가", p500 = "500개 평균", p1000 = "1,000개 평균", p5000 = "5,000개 평균" }

local DEFAULTS = { size = "p1000", tooltip = true, panel = true, qty = 1000 }
local db
local live = {} -- itemID -> { at = time(), lots = {{price, qty}, ...}, total = n, full = bool }

-- ------------------------------------------------------------------ helpers
local function color(hex, s) return "|cff" .. hex .. s .. "|r" end
local function grey(s) return color("8b928f", s) end

local function fmtG(c)
  if not c then return "–" end
  local g = c / 10000
  if g >= 1000 then return BreakUpLargeNumbers(math.floor(g + 0.5)) .. "g" end
  if g >= 100 then return string.format("%.1fg", g) end
  if g >= 1 then return string.format("%.2fg", g) end
  return string.format("%ds", math.floor(c / 100 + 0.5))
end

local function fmtPct(x, goodWhenNegative)
  if not x then return "–" end
  local s = string.format("%+.1f%%", x * 100)
  local good = goodWhenNegative and x < 0 or (not goodWhenNegative and x > 0)
  return color(good and "7fd6a4" or "e5604f", s)
end

local function ago(ts)
  local m = math.floor((time() - ts) / 60)
  if m < 1 then return "방금" end
  if m < 60 then return m .. "분 전" end
  if m < 60 * 48 then return math.floor(m / 60 + 0.5) .. "시간 전" end
  return math.floor(m / 1440 + 0.5) .. "일 전"
end

local function rankText(r)
  if not r then return "" end
  return color(r == 2 and "f0c24b" or "9fb3c8", string.rep("◆", r) .. " 품질 " .. r)
end

local function item(itemID)
  return WowMarketData and WowMarketData.items and WowMarketData.items[itemID]
end

local function sizeForQty(q)
  if q <= 1 then return "min" elseif q <= 750 then return "p500" elseif q <= 2500 then return "p1000" end
  return "p5000"
end

-- ------------------------------------------------------------------ signal (same rules as the site)
local function evaluate(it, B, sizeKey)
  local res = { key = "na", B = B, size = sizeKey }
  if not it or not it.b then return res end
  -- use the band for this size, or else the largest smaller size that has one
  local bandKey
  if it.b[sizeKey] then
    bandKey = sizeKey
  else
    for i = #SIZE_ORDER, 1, -1 do
      local k = SIZE_ORDER[i]
      if SIZE_QTY[k] < SIZE_QTY[sizeKey] and it.b[k] then
        bandKey = k
        break
      end
    end
  end
  if not bandKey then return res end
  if not B then
    res.key = "thin"
    return res
  end
  local b = it.b[bandKey]

  local p10, p25, med, p75, p90 = b[1], b[2], b[3], b[4], b[5]
  local adj = (it.t and it.t < RULES.trendFloor) and it.t or 1
  local strong = math.min(p10, med * (1 - AH_CUT) / (1 + RULES.strongNet)) * adj
  local buy = math.max(p25 * adj, strong)
  local key
  if B <= strong then key = "strong"
  elseif B <= buy then key = "buy"
  elseif B <= p75 then key = "hold"
  elseif B >= p90 then key = "sell"
  else key = "high" end
  return {
    key = key, B = B, size = sizeKey, bandKey = bandKey,
    med = med, strong = strong, buy = buy, high = p75,
    sellLine = (it.b.min and it.b.min[4]) or p75,
    vsMed = B / med - 1,
    resell = med * (1 - AH_CUT) / B - 1,
    trend = it.t,
  }
end

-- ------------------------------------------------------------------ live auction data
local function captureCommodity(itemID)
  local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID)
  if not n or n == 0 then return end
  local lots, total = {}, 0
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
    if r and r.unitPrice and r.quantity then
      local q = r.quantity - (r.numOwnerItems or 0) -- you can't buy your own
      if q > 0 then
        lots[#lots + 1] = { r.unitPrice, q }
        total = total + q
      end
    end
  end
  table.sort(lots, function(a, b) return a[1] < b[1] end)
  live[itemID] = { at = time(), lots = lots, total = total, full = C_AuctionHouse.HasFullCommoditySearchResults(itemID) }
end

-- average unit price for buying `qty` units from the live listings (nil if not enough loaded)
local function liveCost(itemID, qty)
  local L = live[itemID]
  if not L or time() - L.at > LIVE_TTL then return nil, nil end
  qty = math.max(1, qty or 1)
  local need, cost = qty, 0
  for _, lot in ipairs(L.lots) do
    local take = math.min(lot[2], need)
    cost = cost + take * lot[1]
    need = need - take
    if need <= 0 then return math.floor(cost / qty + 0.5), L end
  end
  return nil, L
end

local function tsmValue(source, itemID)
  if not (TSM_API and TSM_API.GetCustomPriceValue) then return nil end
  local ok, v = pcall(TSM_API.GetCustomPriceValue, source, "i:" .. itemID)
  if ok and type(v) == "number" and v > 0 then return v end
  return nil
end

-- current price for a size: live if we have it, else the last hourly snapshot
local function currentPrice(itemID, it, sizeKey, qty)
  local B, L = liveCost(itemID, qty or SIZE_QTY[sizeKey])
  if B then return B, "실시간 " .. ago(L.at) end
  if L then return nil, "실시간 (불러온 매물 부족)" end
  if it and it.cur and it.cur[sizeKey] then
    return it.cur[sizeKey], "시세판 " .. ago(WowMarketData.ts or 0)
  end
  return nil, nil
end

-- ------------------------------------------------------------------ tooltip
local function addTooltip(tt, itemID)
  local it = item(itemID)
  if not it then return end
  local sizeKey = db.size
  local B, src = currentPrice(itemID, it, sizeKey)
  local s = evaluate(it, B, sizeKey)
  local sg = SIG[s.key]

  tt:AddLine(" ")
  tt:AddDoubleLine(color("d9824b", "시세판") .. (it.r and ("  " .. rankText(it.r)) or ""),
    color(sg.color, "● " .. sg.label))
  if s.med then
    tt:AddDoubleLine(grey(SIZE_LABEL[sizeKey] .. (src and (" · " .. src) or "")),
      "|cffffffff" .. fmtG(B) .. "|r  " .. fmtPct(s.vsMed, true))
    tt:AddDoubleLine(grey("매수 / 적극 매수"),
      color(SIG.buy.color, "≤ " .. fmtG(s.buy)) .. grey("  /  ") .. color(SIG.strong.color, "≤ " .. fmtG(s.strong)))
    tt:AddDoubleLine(grey("평소가 · 판매 적기"), "|cffffffff" .. fmtG(s.med) .. "|r" .. grey("  ·  최저가 ≥ ") .. color(SIG.sell.color, fmtG(s.sellLine)))
    if s.trend and s.trend < RULES.trendFloor then
      tt:AddLine(color("e5604f", string.format("하락 추세 (%+.1f%%) — 기준을 낮춰 계산", (s.trend - 1) * 100)))
    end
  elseif s.key == "thin" then
    tt:AddLine(grey(SIZE_LABEL[sizeKey] .. "을 계산할 만큼 매물이 없습니다 (/wm size 로 수량 변경)"))
  else
    tt:AddLine(grey("매수 기준이 아직 없습니다 (기록 2일 필요)"))
  end
  local myBuy = tsmValue("AvgBuy", itemID)
  if myBuy then
    tt:AddDoubleLine(grey("내 평균 매입 (TSM)"), color("b28cff", fmtG(myBuy)))
  end
  tt:Show()
end

-- ------------------------------------------------------------------ auction house panel
local panel
local panelItem
local mirroredQty

local function buildPanel()
  local f = CreateFrame("Frame", "WowMarketPanel", UIParent, "BackdropTemplate")
  f:SetSize(250, 236)
  f:SetFrameStrata("HIGH")
  f:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1,
  })
  f:SetBackdropColor(0.055, 0.067, 0.075, 0.96)
  f:SetBackdropBorderColor(0.16, 0.18, 0.2, 1)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    db.panelPos = { p, rp, x, y }
  end)
  f:Hide()

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButtonNoScripts")
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() f:Hide() end)

  f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  f.title:SetPoint("TOPLEFT", 10, -10)
  f.title:SetPoint("RIGHT", -24, 0)
  f.title:SetJustifyH("LEFT")
  f.title:SetWordWrap(false)

  f.rank = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  f.rank:SetPoint("TOPLEFT", f.title, "BOTTOMLEFT", 0, -3)

  f.signal = f:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
  f.signal:SetPoint("TOPLEFT", f.rank, "BOTTOMLEFT", 0, -8)

  local qtyLabel = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  qtyLabel:SetPoint("TOPLEFT", f.signal, "BOTTOMLEFT", 0, -10)
  qtyLabel:SetText("살 수량")

  local box = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  box:SetSize(80, 20)
  box:SetPoint("LEFT", qtyLabel, "RIGHT", 10, 0)
  box:SetAutoFocus(false)
  box:SetNumeric(true)
  box:SetMaxLetters(7)
  box:SetText(tostring(db.qty))
  box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  box:SetScript("OnEscapePressed", function(self) self:SetText(tostring(db.qty)) self:ClearFocus() end)
  box:SetScript("OnTextChanged", function(self, user)
    local v = tonumber(self:GetText())
    if v and v > 0 then
      db.qty = v
      if user then mirroredQty = nil end
      if panelItem then f:Refresh() end
    end
  end)
  f.qtyBox = box

  f.lines = {}
  local prev = qtyLabel
  for i = 1, 7 do
    local l = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    l:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, i == 1 and -12 or -5)
    l:SetPoint("RIGHT", f, "RIGHT", -10, 0)
    l:SetJustifyH("LEFT")
    f.lines[i] = l
    prev = l
  end

  function f:SetLines(t)
    for i, l in ipairs(self.lines) do l:SetText(t[i] or "") end
  end

  function f:Refresh()
    local itemID = panelItem
    if not itemID then return end
    local it = item(itemID)
    local name = (it and it.n) or C_Item.GetItemNameByID(itemID) or ("item " .. itemID)
    self.title:SetText(name)
    self.rank:SetText(it and it.r and rankText(it.r) or grey("item " .. itemID))
    local qty = db.qty
    local sizeKey = sizeForQty(qty)
    local B, L = liveCost(itemID, qty)
    if not it then
      self.signal:SetText(grey("추적 안 하는 품목"))
      self:SetLines({
        B and ("지금 " .. qty .. "개 평균  |cffffffff" .. fmtG(B) .. "|r") or grey("불러온 매물이 수량보다 적습니다"),
        grey("시세판 웹페이지에서 품목을 추가하면 기준이 생깁니다."),
      })
      return
    end
    local s = evaluate(it, B, sizeKey)
    local sg = SIG[s.key]
    self.signal:SetText(color(sg.color, "● " .. sg.label))
    if not B then
      local loaded = L and L.total or 0
      self:SetLines({
        grey(string.format("불러온 매물 %s개 — %s개를 살 수 없습니다", BreakUpLargeNumbers(loaded), BreakUpLargeNumbers(qty))),
        s.med and ("매수 ≤ " .. color(SIG.buy.color, fmtG(s.buy)) .. "   적극 ≤ " .. color(SIG.strong.color, fmtG(s.strong))) or "",
        s.med and ("평소가 |cffffffff" .. fmtG(s.med) .. "|r") or "",
      })
      return
    end
    local t = {
      string.format("지금 %s개 평균  |cffffffff%s|r  %s", BreakUpLargeNumbers(qty), fmtG(B), grey("(" .. ago(L.at) .. ")")),
    }
    if s.med then
      t[#t + 1] = "평소보다 " .. fmtPct(s.vsMed, true) .. grey("   평소가 ") .. fmtG(s.med)
      t[#t + 1] = "매수 ≤ " .. color(SIG.buy.color, fmtG(s.buy)) .. "   적극 ≤ " .. color(SIG.strong.color, fmtG(s.strong))
      t[#t + 1] = "평소가에 되팔면 " .. fmtPct(s.resell, false) .. grey(" (수수료 5% 뺀 순익)")
      t[#t + 1] = string.format("총 %s", GetMoneyString and GetMoneyString(B * qty, true) or fmtG(B * qty))
      if s.trend and s.trend < RULES.trendFloor then
        t[#t + 1] = color("e5604f", string.format("하락 추세 %+.1f%% — 기준을 낮춰 계산", (s.trend - 1) * 100))
      end
      if s.bandKey ~= sizeKey then
        t[#t + 1] = grey("기준: " .. SIZE_LABEL[s.bandKey] .. " (큰 수량 기록 부족)")
      end
    else
      t[#t + 1] = grey("매수 기준이 아직 없습니다 (기록 2일 필요)")
    end
    local myBuy = tsmValue("AvgBuy", itemID)
    if myBuy then t[#t + 1] = "내 평균 매입 (TSM) " .. color("b28cff", fmtG(myBuy)) end
    self:SetLines(t)
  end

  -- follow the quantity typed into Blizzard's own buy box when it is visible
  local acc = 0
  f:SetScript("OnUpdate", function(self, elapsed)
    acc = acc + elapsed
    if acc < 0.3 then return end
    acc = 0
    local bf = AuctionHouseFrame and AuctionHouseFrame.CommoditiesBuyFrame
    local input = bf and bf:IsShown() and bf.BuyDisplay and bf.BuyDisplay.QuantityInput
    if input and input.GetQuantity then
      local ok, q = pcall(input.GetQuantity, input)
      if ok and q and q > 0 and q ~= mirroredQty then
        mirroredQty = q
        self.qtyBox:SetText(tostring(q))
      end
    end
  end)
  return f
end

local function placePanel()
  panel:ClearAllPoints()
  if db.panelPos then
    local p, rp, x, y = unpack(db.panelPos)
    panel:SetPoint(p, UIParent, rp, x, y)
  elseif AuctionHouseFrame then
    panel:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 6, 0)
  else
    panel:SetPoint("CENTER")
  end
end

local function showPanel(itemID)
  if not db.panel then return end
  panel = panel or buildPanel()
  panelItem = itemID
  if not panel:IsShown() then placePanel() end
  panel:Show()
  panel:Refresh()
end

-- ------------------------------------------------------------------ slash command
local function findItems(q)
  local out = {}
  local id = tonumber(q)
  for iid, it in pairs((WowMarketData or {}).items or {}) do
    if (id and iid == id) or (not id and it.n and it.n:find(q, 1, true)) then out[#out + 1] = iid end
  end
  table.sort(out)
  return out
end

local function say(msg) print(color("d9824b", "[시세판]") .. " " .. msg) end

local function status()
  local d = WowMarketData or {}
  local n = 0
  for _ in pairs(d.items or {}) do n = n + 1 end
  if (d.ts or 0) == 0 then
    say("데이터가 없습니다. addon\\update-data.ps1 을 실행했는지 확인하세요.")
  else
    say(string.format("품목 %d개 · 데이터 %s · 기준 %s · 툴팁 %s · 패널 %s", n, ago(d.ts), SIZE_LABEL[db.size],
      db.tooltip and "켜짐" or "꺼짐", db.panel and "켜짐" or "꺼짐"))
  end
  say("/wm size 1|500|1000|5000  ·  /wm tip  ·  /wm panel  ·  /wm reset  ·  /wm <이름 또는 ID>")
end

SLASH_WOWMARKET1 = "/wm"
SLASH_WOWMARKET2 = "/시세판"
SlashCmdList.WOWMARKET = function(msg)
  msg = strtrim(msg or "")
  local cmd, arg = msg:match("^(%S+)%s*(.-)$")
  cmd = cmd and cmd:lower()
  if not cmd then
    status()
  elseif cmd == "size" then
    local map = { ["1"] = "min", ["500"] = "p500", ["1000"] = "p1000", ["5000"] = "p5000" }
    if map[arg] then
      db.size = map[arg]
      say("툴팁 기준: " .. SIZE_LABEL[db.size])
    else
      say("/wm size 1 | 500 | 1000 | 5000")
    end
  elseif cmd == "tip" then
    db.tooltip = not db.tooltip
    say("툴팁 " .. (db.tooltip and "켜짐" or "꺼짐"))
  elseif cmd == "panel" then
    db.panel = not db.panel
    if not db.panel and panel then panel:Hide() end
    say("경매장 패널 " .. (db.panel and "켜짐" or "꺼짐"))
  elseif cmd == "reset" then
    db.panelPos = nil
    if panel and panel:IsShown() then placePanel() end
    say("패널 위치를 초기화했습니다.")
  else
    local ids = findItems(msg)
    if #ids == 0 then say("'" .. msg .. "' 품목을 찾지 못했습니다.") return end
    for i = 1, math.min(#ids, 6) do
      local iid = ids[i]
      local it = item(iid)
      local B, src = currentPrice(iid, it, db.size)
      local s = evaluate(it, B, db.size)
      say(string.format("%s %s  %s  지금 %s (%s)  매수 ≤ %s  적극 ≤ %s  평소 %s",
        it.n, it.r and rankText(it.r) or "", color(SIG[s.key].color, SIG[s.key].label),
        fmtG(B), src or "-", fmtG(s.buy), fmtG(s.strong), fmtG(s.med)))
    end
  end
end

-- ------------------------------------------------------------------ events
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED")
ev:RegisterEvent("AUCTION_HOUSE_CLOSED")
ev:SetScript("OnEvent", function(_, event, arg1)
  if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
    WowMarketDB = WowMarketDB or {}
    db = WowMarketDB
    for k, v in pairs(DEFAULTS) do if db[k] == nil then db[k] = v end end
    if not SIZE_QTY[db.size] then db.size = DEFAULTS.size end

    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
      if not db.tooltip or not data or not data.id then return end
      if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
      if tooltip:IsForbidden() then return end
      addTooltip(tooltip, data.id)
    end)
  elseif event == "PLAYER_LOGIN" then
    local ts = WowMarketData and WowMarketData.ts or 0
    if ts == 0 then
      say("데이터가 없습니다. addon\\update-data.ps1 을 실행한 뒤 /reload 하세요.")
    elseif time() - ts > STALE_DATA then
      say("데이터가 " .. ago(ts) .. " 것입니다. 업데이트 후 /reload 하면 최신 기준이 적용됩니다.")
    end
  elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    captureCommodity(arg1)
    showPanel(arg1)
  elseif event == "AUCTION_HOUSE_CLOSED" then
    if panel then panel:Hide() end
  end
end)
