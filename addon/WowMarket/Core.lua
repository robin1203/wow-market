-- WowMarket (시세판) — buy advice in tooltips and next to the auction house.
--
-- Data.lua (WowMarketData) holds, per tracked item, 14-day price bands for each purchase size
-- {p10, p25, median, p75, p90} and the latest hourly snapshot. When an item is searched in the
-- auction house (by Blizzard's UI, Auctionator or TSM — they all fire the same event), the live
-- listings are read and the real average cost for the chosen quantity is judged against those bands.
-- The rules mirror assets/app.js on the website.

local ADDON_NAME, ns = ... -- ns: shared with Market.lua (the auction-house tab)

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
  season = { label = "시즌 매수", color = "5fa8e8" },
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
  if not n or n == 0 then
    -- a completed search with nothing listed is a real answer ("no listings"), not missing data
    if C_AuctionHouse.HasFullCommoditySearchResults(itemID) then
      live[itemID] = { at = time(), lots = {}, total = 0, full = true }
    end
    return
  end
  local lots, total, ownMin, ownQty, own = {}, 0, nil, 0, {}
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
    if r and r.unitPrice and r.quantity then
      local mine = r.numOwnerItems or 0
      if mine > 0 then
        ownQty = ownQty + mine
        own[r.unitPrice] = (own[r.unitPrice] or 0) + mine -- your units at each price
        if not ownMin or r.unitPrice < ownMin then ownMin = r.unitPrice end
      end
      local q = r.quantity - mine -- you can't buy your own
      if q > 0 then
        lots[#lots + 1] = { r.unitPrice, q }
        total = total + q
      end
    end
  end
  table.sort(lots, function(a, b) return a[1] < b[1] end)
  live[itemID] = {
    at = time(), lots = lots, total = total, full = C_AuctionHouse.HasFullCommoditySearchResults(itemID),
    ownMin = ownMin, ownQty = ownQty, own = own,
  }
end

-- average unit price for buying `qty` units from the live listings (nil if not enough loaded)
local function liveCost(itemID, qty, anyAge)
  local L = live[itemID]
  if not L or (not anyAge and time() - L.at > LIVE_TTL) then return nil, nil end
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

-- Units sold per day in the region. TSM only counts sales of its own users and the collector only
-- sees listings that disappeared between hourly snapshots: both miss sales, so the larger one is
-- used. Returns value, TSM's, the collector's (nil when unknown).
local function soldPerDay(itemID)
  local t = tsmValue("DBRegionSoldPerDay", itemID)
  local it = item(itemID)
  local c = it and it.sd and it.sd > 0 and it.sd or nil
  return (t and c) and math.max(t, c) or t or c, t, c
end

-- What the units you hold cost you. TSM SmartAvgBuy = average of your most recent purchases that
-- add up to what you currently own (i.e. the cost of your current stock). If there is none (you
-- hold none, or TSM has no matching purchases) fall back to AvgBuy = average of all recorded
-- purchases. Returns value, isSmart.
local function myCost(itemID)
  local v = tsmValue("SmartAvgBuy", itemID)
  if v then return v, true end
  v = tsmValue("AvgBuy", itemID)
  if v then return v, false end
  return nil, nil
end
local function myCostLabel(isSmart)
  return isSmart and "내 보유분 매입가 (TSM)" or "내 평균 매입 (TSM 전체 구매)"
end

-- Provisional bands from TSM while our own 14-day history is too short (or for untracked items).
-- Centre = TSM historical price; the band edges follow the same shape as our percentile rules:
-- 적극 매수 ≤ 86.4% (= 0.95 / 1.10), 매수 ≤ 92%, 비쌈 > 108%, 판매 적기 ≥ 115%.
-- TSM market value / historical acts as the trend guard.
local TSM_BAND = { 0.95 / 1.10, 0.92, 1, 1.08, 1.15 }
local function tsmBands(itemID)
  local hist = tsmValue("DBHistorical", itemID) or tsmValue("DBRegionHistorical", itemID)
  local mkt = tsmValue("DBMarket", itemID) or tsmValue("DBRegionMarketAvg", itemID)
  local med = hist or mkt
  if not med then return nil end
  local band = {}
  for i, f in ipairs(TSM_BAND) do band[i] = math.floor(med * f + 0.5) end
  return band, (hist and mkt) and (mkt / hist) or nil
end

-- Our item entry, or a provisional copy built from TSM. Returns item, isProvisional.
local function resolveItem(itemID)
  local it = item(itemID)
  if it and it.b and next(it.b) then return it, false end
  local band, trend = tsmBands(itemID)
  if not band then return it, false end
  return {
    n = it and it.n, r = it and it.r, cur = it and it.cur, t = trend,
    b = { min = band, p500 = band, p1000 = band, p5000 = band },
  }, true
end

local PROV = color("b28cff", "TSM 임시 기준")

-- ------------------------------------------------------------------ prospecting yields (measured by you)
-- /wm 추출 시작 → prospect one kind of ore → /wm 추출 끝. Bag counts of every tracked item are
-- compared; the one ore that went down is the input, everything that went up is the output.
-- Totals accumulate in WowMarketDB.yields[oreID] = { ore = units used, out = { [itemID] = units } }.
local MIN_YIELD_SAMPLE = 100
local EXTRA_OUTPUTS = { 242620, 242621 } -- 아른거리는 보석 가루 (not tracked by default)
local recording

local function bagCount(id)
  local ok, n = pcall(C_Item.GetItemCount, id, false, false, true, false)
  return ok and n or 0
end

local function countAll()
  local t = {}
  for id in pairs((WowMarketData or {}).items or {}) do t[id] = bagCount(id) end
  for _, id in ipairs(EXTRA_OUTPUTS) do t[id] = bagCount(id) end
  return t
end

local function itemName(id)
  local it = item(id)
  local n = (it and it.n) or C_Item.GetItemNameByID(id) or ("item " .. id)
  return it and it.r and (n .. " " .. string.rep("◆", it.r)) or n
end

-- Seed (Yields.lua, e.g. from a CraftSim log) + everything recorded in-game, added together.
local function combinedYield(oreID)
  local seed = WowMarketYieldSeed and WowMarketYieldSeed[oreID]
  local mine = db.yields and db.yields[oreID]
  if not seed and not mine then return nil end
  local y = { ore = 0, out = {}, seedOre = seed and seed.ore or 0, mineOre = mine and mine.ore or 0 }
  for _, src in ipairs({ seed or false, mine or false }) do
    if src then
      y.ore = y.ore + (src.ore or 0)
      for id, n in pairs(src.out or {}) do y.out[id] = (y.out[id] or 0) + n end
    end
  end
  return y
end

-- Fixed price for an output, if any: /wm 고정가 (WowMarketDB.priceFix, false = explicitly cleared)
-- wins over the default list in Yields.lua (WowMarketPriceFix).
local function fixedPrice(id)
  local mine = db and db.priceFix and db.priceFix[id]
  if mine == false then return nil end
  if mine then return mine end
  return WowMarketPriceFix and WowMarketPriceFix[id] or nil
end

-- sell value (after the 5% cut) of what one ore turns into, priced at the current lowest listing
-- (or the fixed price for by-products like 어스름장막 돌).
-- bandIdx: price the outputs at a 14-day band point instead (3 = usual/median, 4 = high/p75);
-- outputs without a band fall back to the current price.
-- An output that is itself processed often enough (a gem you crushed into dust 100+ times) counts at
-- whichever brings more: selling it, or its own processing value at the same price level.
local processValue

-- One output's worth (after the cut) and whether processing it beats selling it.
local function outputValue(oreID, gid, bandIdx, depth)
  local it = item(gid)
  local band = bandIdx and it and it.b and it.b.min
  local p = fixedPrice(gid) or (band and band[bandIdx])
    or liveCost(gid, 1) or (it and it.cur and it.cur.min) or tsmValue("DBMarket", gid)
  local net = p and p * (1 - AH_CUT)
  if (depth or 0) < 2 and gid ~= oreID then
    local sub = processValue(gid, bandIdx, (depth or 0) + 1)
    if sub and (not net or sub > net) then return sub, true end
  end
  return net, false
end

processValue = function(oreID, bandIdx, depth)
  local y = combinedYield(oreID)
  if not y or y.ore < MIN_YIELD_SAMPLE then return nil, y and y.ore or 0 end
  local v, missing = 0, 0
  for gid, n in pairs(y.out) do
    local net = outputValue(oreID, gid, bandIdx, depth)
    if net then v = v + (n / y.ore) * net else missing = missing + 1 end
  end
  return math.floor(v + 0.5), y.ore, missing
end

-- At current prices, which gems coming out of this ore are better crushed and which sold.
-- { crush = {ids}, sell = {ids} } (gems only; by-products are always sold), nil without a record.
local function processPlan(oreID)
  local y = combinedYield(oreID)
  if not y or y.ore < MIN_YIELD_SAMPLE then return nil end
  local plan = { crush = {}, sell = {} }
  for gid in pairs(y.out) do
    local it = item(gid)
    if it and it.c == "보석" then
      local _, crushed = outputValue(oreID, gid, nil, 0)
      table.insert(crushed and plan.crush or plan.sell, gid)
    end
  end
  table.sort(plan.crush)
  table.sort(plan.sell)
  return plan
end

-- what processing this item is called: gems are crushed (분쇄), ore is prospected (추출)
local function processWord(id)
  local it = item(id)
  if it and it.c == "보석" then return "분쇄", "보석" end
  return "추출", "광석"
end

-- ---- automatic recording of every prospect / mill -------------------------------------------
-- Same signals CraftSim uses:
--   C_TradeSkillUI.CraftSalvage            which item is processed, recipe → ore per cast (schematic quantityMax)
--   TRADE_SKILL_CRAFT_BEGIN + UNIT_SPELLCAST_SUCCEEDED   counts finished casts (interrupted ones don't count)
--   TRADE_SKILL_ITEM_CRAFTED_RESULT        each output, plus resourcefulness refunds (resourcesReturned)
-- Ore used = casts × ore per cast − refunds reported. The bag drop is only a cross-check: it is
-- exact when nothing else touches that ore (it also catches refunds Blizzard forgets to report),
-- but posting, mailing or banking the ore during the batch inflates it — so it is used only when it
-- is smaller than the cast count and no ore came into the bags during the batch.
-- A batch ends after 15 s without results, or when a different item is processed.
local AUTO_IDLE = 15
local DEFAULT_PER_CAST = 5
local autoRec

local function perCastFor(recipeID)
  local ok, schematic = pcall(C_TradeSkillUI.GetRecipeSchematic, recipeID, false)
  local q = ok and schematic and schematic.quantityMax
  return (q and q > 0) and q or DEFAULT_PER_CAST
end

local function finishAuto()
  local r = autoRec
  autoRec = nil
  if not r or not db then return end
  local bagUsed = r.startCount - bagCount(r.ore)
  local counted = r.casts > 0 and (r.casts * r.perCast - r.refund) or nil
  local used, how
  if counted and counted > 0 then
    local w = processWord(r.ore)
    used, how = counted, string.format("%s %d회", w, r.casts)
    if not r.oreAdded and bagUsed > 0 and bagUsed < counted then
      used, how = bagUsed, string.format("%s %d회, 가방 기준", w, r.casts) -- catches unreported refunds
    end
  elseif not r.oreAdded and bagUsed > 0 then
    used, how = bagUsed, "가방 기준" -- casts weren't counted; the bag drop is all we have
  end
  if not used or used <= 0 or not next(r.out) then return end
  db.yields = db.yields or {}
  local y = db.yields[r.ore] or { ore = 0, out = {} }
  y.ore = y.ore + used
  local parts = {}
  for id, n in pairs(r.out) do
    y.out[id] = (y.out[id] or 0) + n
    parts[#parts + 1] = string.format("%s %d", itemName(id), n)
  end
  db.yields[r.ore] = y
  table.sort(parts)
  local total = combinedYield(r.ore)
  print(string.format("|cffd9824b[시세판]|r " .. processWord(r.ore) .. " 기록: %s %d개 (%s) → %s  |cff8b928f(누적 %s개)|r",
    itemName(r.ore), used, how, table.concat(parts, ", "), BreakUpLargeNumbers(total and total.ore or y.ore)))
end

hooksecurefunc(C_TradeSkillUI, "CraftSalvage", function(recipeID, _, itemTargetLocation)
  if not db or db.autoYield == false then return end
  local ok, oreID = pcall(function() return itemTargetLocation and C_Item.GetItemID(itemTargetLocation) end)
  if not ok or not oreID then return end
  if ns.finishCraft then ns.finishCraft() end -- a crafting batch before this ends here
  if autoRec and autoRec.ore ~= oreID then finishAuto() end
  if not autoRec then
    -- this hook runs before the cast finishes, so the bag still holds the ore it will use
    local n = bagCount(oreID)
    autoRec = {
      ore = oreID, recipeID = recipeID, perCast = perCastFor(recipeID),
      startCount = n, lastCount = n, casts = 0, refund = 0, ops = {}, out = {}, last = GetTime(),
    }
  end
  autoRec.last = GetTime()
end)

-- ---- crafting (alchemy, cooking …): recipes read from the profession window + every craft recorded
-- Recipes: opening a profession window stores each learned recipe whose result is a tracked item
--   (WowMarketDB.recipes[recipeID] = { name, out = {item per quality}, reagents = {{qty, ids per quality}}, qmin, qmax }).
-- Records: like prospecting — C_TradeSkillUI.CraftRecipe gives the recipe and the reagents chosen for
--   one craft, finished casts are counted, TRADE_SKILL_ITEM_CRAFTED_RESULT gives each result (its
--   quantity already includes multicraft) and resourcefulness refunds.
--   WowMarketDB.crafts[recipeID] = { casts, out = {[itemID] = units}, used = {[itemID] = units}, usedCasts }.
--   Reagents used (with their quality) come from the reagent list passed to CraftRecipe when it covers
--   every required slot; otherwise (the UI usually leaves basic reagents out) from counting every
--   quality of each reagent in bags + banks before and after the batch — refunds are already back by
--   then. If a reagent comes INTO your inventory mid-batch the count is useless: that batch keeps its
--   results but adds nothing to `used`/`usedCasts` (cost per craft = used / usedCasts).
--   Crafts made with concentration go to craftsConc instead (they force a better quality, so they
--   would make normal crafts look better than they are). Crafting orders are not recorded.
local MIN_CRAFT_SAMPLE = 10
local craftRec
local recipesReadAt = 0

local function tracked(id) return ((WowMarketData or {}).items or {})[id] ~= nil end

local function readRecipes()
  if not db then return 0 end
  if C_TradeSkillUI.IsTradeSkillReady and not C_TradeSkillUI.IsTradeSkillReady() then return 0 end
  if C_TradeSkillUI.IsTradeSkillGuild and C_TradeSkillUI.IsTradeSkillGuild() then return 0 end
  if C_TradeSkillUI.IsTradeSkillLinked and C_TradeSkillUI.IsTradeSkillLinked() then return 0 end
  local ok, ids = pcall(C_TradeSkillUI.GetAllRecipeIDs)
  if not ok or type(ids) ~= "table" then return 0 end
  db.recipes = db.recipes or {}
  local n = 0
  for _, rid in ipairs(ids) do
    local info = C_TradeSkillUI.GetRecipeInfo(rid)
    if info and info.learned and not info.isSalvageRecipe and not info.isRecraft then
      local okS, sc = pcall(C_TradeSkillUI.GetRecipeSchematic, rid, false)
      if okS and sc then
        local outs = {}
        if info.qualityItemIDs and #info.qualityItemIDs > 0 then
          for i, oid in ipairs(info.qualityItemIDs) do outs[i] = oid end
        elseif sc.outputItemID then
          outs[1] = sc.outputItemID
        end
        local want = false
        for _, oid in ipairs(outs) do if tracked(oid) then want = true end end
        if want then
          local reagents = {}
          for _, slot in ipairs(sc.reagentSlotSchematics or {}) do
            if slot.required and slot.reagents and #slot.reagents > 0 then
              local rids = {}
              for i, r in ipairs(slot.reagents) do rids[i] = r.itemID end
              if #rids > 0 then reagents[#reagents + 1] = { qty = slot.quantityRequired or 1, ids = rids } end
            end
          end
          db.recipes[rid] = { name = info.name, out = outs, reagents = reagents, qmin = sc.quantityMin, qmax = sc.quantityMax }
          n = n + 1
        end
      end
    end
  end
  return n
end

local function onTradeSkillList()
  if GetTime() - recipesReadAt < 10 then return end
  recipesReadAt = GetTime()
  C_Timer.After(1, function()
    local n = readRecipes()
    if n > 0 and db and not db.recipesNoticed then
      db.recipesNoticed = true
      print(string.format("|cffd9824b[시세판]|r 제작 레시피 %d개를 읽었습니다. 경매장 시세판 탭의 [제작]에서 수익을 볼 수 있습니다.", n))
    end
  end)
end

-- everything a craft can take reagents from: bags, reagent bag, bank, warband bank
local function stockCount(id)
  local ok, n = pcall(C_Item.GetItemCount, id, true, false, true, true)
  return ok and n or 0
end

-- required reagent slots of a recipe: { {ids per quality}, ... }
local function requiredSlots(recipeID)
  local slots = {}
  local ok, sc = pcall(C_TradeSkillUI.GetRecipeSchematic, recipeID, false)
  if ok and sc then
    for _, slot in ipairs(sc.reagentSlotSchematics or {}) do
      if slot.required and slot.reagents and #slot.reagents > 0 then
        local ids = {}
        for i, r in ipairs(slot.reagents) do ids[i] = r.itemID end
        slots[#slots + 1] = ids
      end
    end
  end
  return slots
end

-- A reagent count going UP mid-batch is fine when it's a resourcefulness refund (credit); anything
-- else (bought, mailed, taken from somewhere) makes the before/after count meaningless.
local function trackRises(r)
  for id, prev in pairs(r.last) do
    local n = stockCount(id)
    if n > prev then r.credit[id] = (r.credit[id] or 0) - (n - prev) end
    r.last[id] = n
  end
end
local function stockAdded(r)
  trackRises(r) -- catch a rise since the last bag event
  for _, c in pairs(r.credit) do if c < 0 then return true end end -- a rise no refund explains
  return false
end

local function finishCraft()
  local r = craftRec
  craftRec = nil
  if not r or not db or r.casts <= 0 or not next(r.out) then return end
  local key = r.conc and "craftsConc" or "crafts"
  db[key] = db[key] or {}
  local c = db[key][r.recipe] or { casts = 0, out = {}, used = {} }
  c.casts = c.casts + r.casts
  local parts = {}
  for id, n in pairs(r.out) do
    c.out[id] = (c.out[id] or 0) + n
    parts[#parts + 1] = string.format("%s %d", itemName(id), n)
  end
  -- reagents actually used, by quality
  local used, how
  if r.perAll and next(r.used) then
    used, how = {}, "재료 목록"
    for id, n in pairs(r.used) do used[id] = math.max(0, n - (r.refund[id] or 0)) end
  elseif next(r.start) and not stockAdded(r) then
    used, how = {}, "재고 차이"
    for id, before in pairs(r.start) do
      local d = before - stockCount(id)
      if d > 0 then used[id] = d end
    end
    if not next(used) then used = nil end
  end
  local reagentParts = {}
  if used then
    for id, n in pairs(used) do
      c.used[id] = (c.used[id] or 0) + n
      reagentParts[#reagentParts + 1] = string.format("%s %d", itemName(id), n)
    end
    c.usedCasts = (c.usedCasts or 0) + r.casts
  end
  db[key][r.recipe] = c
  table.sort(parts)
  table.sort(reagentParts)
  local rc = db.recipes and db.recipes[r.recipe]
  print(string.format("|cffd9824b[시세판]|r 제작 기록: %s %d회%s → %s  |cff8b928f(누적 %d회)|r",
    (rc and rc.name) or ("레시피 " .. r.recipe), r.casts, r.conc and " (집중)" or "", table.concat(parts, ", "), c.casts))
  if used then
    print("|cff8b928f   재료 (" .. how .. "): " .. table.concat(reagentParts, ", ") .. "|r")
  else
    print("|cff8b928f   재료는 기록 못함 (제작 중 재료가 들어옴)|r")
  end
end

hooksecurefunc(C_TradeSkillUI, "CraftRecipe", function(recipeID, _, craftingReagents, _, orderID, applyConcentration)
  if not db or db.autoYield == false or not recipeID then return end
  if orderID then return end -- a crafting order: the customer's reagents, not your cost
  if autoRec then finishAuto() end
  local conc = applyConcentration and true or false
  if craftRec and (craftRec.recipe ~= recipeID or craftRec.conc ~= conc) then finishCraft() end
  if not craftRec then
    -- this hook runs before the cast, so the counts are still the "before" amounts
    local slots = requiredSlots(recipeID)
    local start = {}
    for _, ids in ipairs(slots) do
      for _, id in ipairs(ids) do start[id] = stockCount(id) end
    end
    craftRec = { recipe = recipeID, conc = conc, casts = 0, out = {}, used = {}, refund = {}, ops = {}, per = {},
                 slots = slots, start = start, last = {}, credit = {}, perAll = true, lastSeen = GetTime() }
    for id, n in pairs(start) do craftRec.last[id] = n end
  end
  -- reagents passed for one craft (quality choice included) — usable only if every slot is in it
  local per = {}
  for _, r in ipairs(craftingReagents or {}) do
    local id = r.itemID or (r.reagent and r.reagent.itemID)
    if id and r.quantity and r.quantity > 0 then per[id] = (per[id] or 0) + r.quantity end
  end
  local complete = #craftRec.slots > 0
  for _, ids in ipairs(craftRec.slots) do
    local found = false
    for _, id in ipairs(ids) do if per[id] then found = true end end
    if not found then complete = false end
  end
  craftRec.per = per
  craftRec.perComplete = complete
  craftRec.lastSeen = GetTime()
end)

-- per-unit price for crafting maths: fixed price, live lowest, collector's last lowest, TSM market, vendor
local function unitPrice(id)
  local p = fixedPrice(id)
  if p then return p, "고정" end
  p = liveCost(id, 1)
  if p then return p, "실시간" end
  local it = item(id)
  if it and it.cur and it.cur.min then return it.cur.min, "수집" end
  p = tsmValue("DBMarket", id)
  if p then return p, "TSM" end
  p = tsmValue("VendorBuy", id)
  if p then return p, "상점" end
  return nil, nil
end

-- One craft of a recipe at today's prices.
--   cost  = reagents you actually used per craft (recorded mix of qualities, refunds taken off);
--           a slot with no record is priced at its cheapest quality × the amount the recipe asks
--   value = recorded results per craft (qualities and multicraft as they really came out) × price × 0.95;
--           with fewer than MIN_CRAFT_SAMPLE crafts recorded: quality 1, average base amount (assumed)
local function craftValue(rid)
  local rc = db and db.recipes and db.recipes[rid]
  if not rc then return nil end
  local rec = db.crafts and db.crafts[rid]
  local recorded = rec and rec.casts >= MIN_CRAFT_SAMPLE
  local res = { rid = rid, name = rc.name, casts = rec and rec.casts or 0, recorded = recorded,
                reagents = {}, outputs = {}, missing = 0 }
  local cost = 0
  -- reagent use is known from batches whose reagents could be counted (usedCasts); older records
  -- (before this was recorded) only have results
  local usedCasts = rec and rec.usedCasts or 0
  res.usedCasts = usedCasts
  for _, slot in ipairs(rc.reagents) do
    local done = false
    if usedCasts > 0 then
      for _, id in ipairs(slot.ids) do
        local u = rec.used[id]
        if u and u > 0 then
          done = true
          local per = u / usedCasts
          local p, src = unitPrice(id)
          if p then cost = cost + per * p else res.missing = res.missing + 1 end
          res.reagents[#res.reagents + 1] = { id = id, per = per, price = p, src = src }
        end
      end
    end
    if not done then
      local best, bid, bsrc
      for _, id in ipairs(slot.ids) do
        local p, src = unitPrice(id)
        if p and (not best or p < best) then best, bid, bsrc = p, id, src end
      end
      if best then
        cost = cost + slot.qty * best
      else
        res.missing = res.missing + 1
      end
      res.reagents[#res.reagents + 1] = { id = bid or slot.ids[1], per = slot.qty, price = best, src = bsrc, cheapest = true }
      -- several qualities and no record of which one you use: the cost may be far too low
      if #slot.ids > 1 then res.qualityUnknown = true end
    end
  end
  local value = 0
  if recorded then
    for id, n in pairs(rec.out) do
      local per = n / rec.casts
      local p, src = unitPrice(id)
      if p then value = value + per * p * (1 - AH_CUT) else res.missing = res.missing + 1 end
      res.outputs[#res.outputs + 1] = { id = id, per = per, price = p, src = src }
    end
    table.sort(res.outputs, function(a, b) return a.per > b.per end)
  else
    local id = rc.out[1]
    local per = ((rc.qmin or 1) + (rc.qmax or rc.qmin or 1)) / 2
    local p, src = unitPrice(id)
    if p then value = per * p * (1 - AH_CUT) else res.missing = res.missing + 1 end
    res.outputs[1] = { id = id, per = per, price = p, src = src }
  end
  res.main = res.outputs[1] and res.outputs[1].id or rc.out[1]
  res.cost, res.value = cost, value
  res.profit = value - cost
  res.roi = cost > 0 and (value / cost - 1) or nil
  return res
end

-- every item a recipe touches (for scanning)
local function recipeItems(rid)
  local rc = db and db.recipes and db.recipes[rid]
  local t = {}
  if not rc then return t end
  for _, id in ipairs(rc.out) do t[#t + 1] = id end
  for _, slot in ipairs(rc.reagents) do
    for _, id in ipairs(slot.ids) do t[#t + 1] = id end
  end
  return t
end

-- events feeding the running batch (registered on the main event frame below)
local function onCraftBegin(spellID)
  if autoRec then autoRec.spell = spellID end
  if craftRec then craftRec.spell = spellID end
end
local function onSpellSucceeded(unit, spellID)
  if autoRec and unit == "player" and spellID and spellID == (autoRec.spell or autoRec.recipeID) then
    autoRec.casts = autoRec.casts + 1
    autoRec.last = GetTime()
  end
  if craftRec and unit == "player" and spellID and spellID == (craftRec.spell or craftRec.recipe) then
    craftRec.casts = craftRec.casts + 1
    if craftRec.perComplete then
      for id, q in pairs(craftRec.per) do craftRec.used[id] = (craftRec.used[id] or 0) + q end
    else
      craftRec.perAll = false
    end
    craftRec.lastSeen = GetTime()
  end
end
local function onCraftResultCraft(data)
  local r = craftRec
  local id = data.itemID or (data.hyperlink and tonumber(data.hyperlink:match("item:(%d+)")))
  if id and (data.quantity or 0) > 0 then r.out[id] = (r.out[id] or 0) + data.quantity end
  local op = data.operationID
  if data.resourcesReturned and not (op and r.ops[op]) then
    if op then r.ops[op] = true end
    for _, ret in pairs(data.resourcesReturned) do
      local rid = ret.reagent and ret.reagent.itemID
      if rid then
        local q = ret.quantity or 0
        r.refund[rid] = (r.refund[rid] or 0) + q
        r.credit[rid] = (r.credit[rid] or 0) + q -- explains a later (or earlier) rise in that reagent's count
      end
    end
  end
  r.lastSeen = GetTime()
end

local function onCraftResult(data)
  if craftRec and type(data) == "table" then return onCraftResultCraft(data) end
  if not autoRec or type(data) ~= "table" then return end
  local id = data.itemID or (data.hyperlink and tonumber(data.hyperlink:match("item:(%d+)")))
  if id and id ~= autoRec.ore and (data.quantity or 0) > 0 then
    autoRec.out[id] = (autoRec.out[id] or 0) + data.quantity
  end
  -- resourcefulness: count each operation's refund once (a cast can report several result tables)
  local op = data.operationID
  if data.resourcesReturned and not (op and autoRec.ops[op]) then
    if op then autoRec.ops[op] = true end
    for _, ret in pairs(data.resourcesReturned) do
      if ret.reagent and ret.reagent.itemID == autoRec.ore then
        autoRec.refund = autoRec.refund + (ret.quantity or 0)
      end
    end
  end
  autoRec.last = GetTime()
end
local function onBagUpdate()
  if craftRec then trackRises(craftRec) end
  -- ore coming INTO the bags (purchase, mail, bank) makes the bag drop meaningless for this batch
  if not autoRec then return end
  local n = bagCount(autoRec.ore)
  if n > autoRec.lastCount then autoRec.oreAdded = true end
  autoRec.lastCount = n
end

C_Timer.NewTicker(3, function()
  if autoRec and GetTime() - autoRec.last > AUTO_IDLE then finishAuto() end
  if craftRec and GetTime() - craftRec.lastSeen > AUTO_IDLE then finishCraft() end
end)

local function dataTime() return WowMarketData and WowMarketData.ts or 0 end

-- A search of ours older than LIVE_TTL still beats the hourly snapshot when it was made after it.
local function liveNewer(itemID)
  local L = live[itemID]
  if L and L.at > dataTime() then return L end
  return nil
end

-- Auctionator's last-seen lowest price, only when it was seen today (its API gives the age in days).
local function auctionatorMin(itemID)
  local A = Auctionator and Auctionator.API and Auctionator.API.v1
  if not (A and A.GetAuctionPriceByItemID and A.GetAuctionAgeByItemID) then return nil end
  local ok, p = pcall(A.GetAuctionPriceByItemID, ADDON_NAME, itemID)
  if not ok or type(p) ~= "number" or p <= 0 then return nil end
  local ok2, age = pcall(A.GetAuctionAgeByItemID, ADDON_NAME, itemID)
  if not ok2 or age ~= 0 then return nil end
  return p
end

-- The newest lowest listing we know of: our own search if made after the snapshot, else the larger of
-- the snapshot's and Auctionator's (today). Returns price, source text.
local function latestMin(itemID, it)
  local L = liveNewer(itemID) or (live[itemID] and time() - live[itemID].at <= LIVE_TTL and live[itemID])
  if L and L.lots[1] then return L.lots[1][1], "내 조회 " .. ago(L.at) end
  local snap = it and it.cur and it.cur.min
  local au = auctionatorMin(itemID)
  if au and (not snap or au > snap) then return au, "Auctionator 오늘" end
  return snap, snap and ("시세판 " .. ago(dataTime())) or nil
end

-- current price for a size: live if we have it, then a search of ours made after the hourly
-- snapshot, else the snapshot. 3rd value: true when it is the snapshot.
local function currentPrice(itemID, it, sizeKey, qty)
  qty = qty or SIZE_QTY[sizeKey]
  local B, L = liveCost(itemID, qty)
  if B then return B, "실시간 " .. ago(L.at) end
  if L then return nil, "실시간 (불러온 매물 부족)" end
  local N = liveNewer(itemID)
  if N then
    local B2 = liveCost(itemID, qty, true)
    if B2 then return B2, "내 조회 " .. ago(N.at) end
  end
  if it and it.cur and it.cur[sizeKey] then
    return it.cur[sizeKey], "시세판 " .. ago(dataTime()), true
  end
  return nil, nil
end

-- The price to judge by. An average over many units can't be below the lowest listing: if a newer
-- lowest price is above the snapshot's average, the snapshot is out of date (the cheap listings are
-- gone), so judge by that lowest price. Returns B, source, staleSnapshotValue, lowestSource.
local function judgedPrice(itemID, it, sizeKey)
  local B, src, fromSnap = currentPrice(itemID, it, sizeKey)
  if fromSnap and B then
    local M, msrc = latestMin(itemID, it)
    if M and M > B then return M, msrc, B, msrc end
  end
  return B, src
end

-- Where a Season.lua entry { multiplier, source, price } comes from, for every label. Decided by the
-- source, not by the price being there: both 1 (your trades) and 4 (market) carry a price.
function ns.seasonBasis(se)
  if se[2] == 4 then return "지난 시즌 초 시장 시세" end
  if se[2] == 1 then return "지난 시즌 초 내 거래가" end
  return string.format("평소가 ×%.2f, %s", se[1], se[2] == 3 and "전체 평균" or "분류 평균")
end

-- Buying, judged exactly like the [사기] list: resell at the usual lowest price (lower of the 14/28-day medians of the
-- lowest listing, pulled down by a falling trend) or, for ore/gems with a record, the processing value
-- — whichever is higher — and keep the 순익% target after the cut. 적극 매수 = 10 points more than
-- that. Above the buy cap but under the season cap (season-start guess with 시즌%) = 시즌 매수.
-- Replaces the band-percentile key from evaluate(). The website (app.js signalFor) uses the same caps,
-- without the processing value and the season.
local STRONG_EXTRA = 0.10
local function judgeBuy(itemID, it, s)
  if not s.med then return s end
  local cfg = (db and db.market) or {}
  local net = (cfg.net or 10) / 100
  local seasonNet = (cfg.seasonNet or 30) / 100
  local usual = (it.b and it.b.min and it.b.min[3]) or s.med
  local sellRef = math.floor(usual * (it.t and math.min(1, it.t) or 1) + 0.5)
  local unit = sellRef * (1 - AH_CUT)
  if cfg.process ~= false then
    local pv = processValue(itemID)
    if pv and pv > unit then unit, s.viaProcess = pv, true end
  end
  s.sellRef = sellRef
  s.buy = math.floor(unit / (1 + net))
  s.strong = math.floor(unit / (1 + net + STRONG_EXTRA))
  local S = WowMarketSeason
  local se = S and S.items and S.items[itemID]
  local top = se and (se[3] or sellRef * se[1])
  if top and top > sellRef * 1.05 then
    s.seasonTop = top
    s.seasonMax = math.floor(top * (1 - AH_CUT) / (1 + seasonNet))
  end
  if s.B then
    if s.B <= s.strong then s.key = "strong"
    elseif s.B <= s.buy then s.key = "buy"
    elseif s.seasonMax and s.B <= s.seasonMax then s.key = "season"
    else s.key = "high" end
    s.resell = unit / s.B - 1
  end
  return s
end

local function evalBuy(itemID, it, B, sizeKey)
  return judgeBuy(itemID, it, evaluate(it, B, sizeKey))
end

local function buyText(s)
  local sg = SIG[s.key] or SIG.na
  return color(sg.color, "● " .. sg.label)
end

-- "매수 ≤ X  적극 ≤ Y  시즌 ≤ Z"
local function buyLimits(s, sep)
  sep = sep or "   "
  return "매수 ≤ " .. color(SIG.buy.color, fmtG(s.buy)) .. sep .. "적극 ≤ " .. color(SIG.strong.color, fmtG(s.strong))
    .. (s.seasonMax and (sep .. "시즌 ≤ " .. color(SIG.season.color, fmtG(s.seasonMax))) or "")
end

-- What you hold: process it (ore → gems, gems → dust) when that beats selling at the lowest listing,
-- else sell when the lowest listing is at the 판매 적기 line, else hold.
local PROCESS_EDGE = 0.03
local function holdText(itemID, it, s)
  local M = latestMin(itemID, it)
  if not M then return nil end
  local pv = processValue(itemID)
  if pv and pv > M * (1 - AH_CUT) * (1 + PROCESS_EDGE) then
    local plan = processPlan(itemID)
    local then_ = (plan and #plan.crush > 0) and " → 분쇄" or ""
    return color("d9824b", "● " .. processWord(itemID) .. then_ .. " 적기") .. grey(string.format("  (판매보다 %+.0f%%)", (pv / (M * (1 - AH_CUT)) - 1) * 100))
  end
  if s.sellLine and M >= s.sellLine then return color(SIG.sell.color, "● 판매 적기") end
  if s.sellLine then return color(SIG.hold.color, "● 보류") .. grey("  (최저가 " .. fmtG(s.sellLine) .. " 이상에)") end
  return nil
end

-- ------------------------------------------------------------------ tooltip
local function addTooltip(tt, itemID)
  if not item(itemID) then return end -- tooltips only for tracked items (TSM already covers the rest)
  local it, prov = resolveItem(itemID)
  local sizeKey = db.size
  local B, src, staleB, minSrc = judgedPrice(itemID, it, sizeKey)
  local s = evalBuy(itemID, it, B, sizeKey)

  tt:AddLine(" ")
  tt:AddLine(color("d9824b", "시세판") .. (it.r and ("  " .. rankText(it.r)) or "") .. (prov and ("  " .. PROV) or ""))
  tt:AddDoubleLine(grey("사기"), buyText(s))
  local hold = holdText(itemID, it, s)
  if hold then tt:AddDoubleLine(grey("보유분 (팔기 / " .. processWord(itemID) .. ")"), hold) end
  if s.med then
    if staleB then
      tt:AddDoubleLine(grey("최저가 · " .. minSrc), "|cffffffff" .. fmtG(B) .. "|r  " .. fmtPct(s.vsMed, true))
      tt:AddLine(color("e0b54a", string.format("시세판 %s(%s)은 지난 값 — 싼 매물이 빠져 최저가로 판단", SIZE_LABEL[sizeKey], fmtG(staleB))))
    else
      tt:AddDoubleLine(grey(SIZE_LABEL[sizeKey] .. (src and (" · " .. src) or "")),
        "|cffffffff" .. fmtG(B) .. "|r  " .. fmtPct(s.vsMed, true))
    end
    tt:AddDoubleLine(grey(string.format("살 만한 가격 (순익 %d%%%s)", (db.market and db.market.net) or 10,
      s.viaProcess and (", " .. processWord(itemID) .. " 기준") or "")), buyLimits(s, "  "))
    tt:AddDoubleLine(grey("평소가 · 판매 적기"), "|cffffffff" .. fmtG(s.med) .. "|r" .. grey("  ·  최저가 ≥ ") .. color(SIG.sell.color, fmtG(s.sellLine)))
    if s.trend and s.trend < RULES.trendFloor then
      tt:AddLine(color("e5604f", string.format("하락 추세 (%+.1f%%) — 기준을 낮춰 계산", (s.trend - 1) * 100)))
    end
    if prov then tt:AddLine(grey("평소가 = TSM 장기 평균 · 시세판 기록 2일이 쌓이면 자동 전환")) end
  elseif s.key == "thin" then
    tt:AddLine(grey(SIZE_LABEL[sizeKey] .. "을 계산할 만큼 매물이 없습니다 (/wm size 로 수량 변경)"))
  else
    tt:AddLine(grey("매수 기준이 아직 없습니다 (기록 2일 필요, TSM 데이터도 없음)"))
  end
  local pv, sample = processValue(itemID)
  if pv then
    local cost = B or (it.cur and it.cur.min)
    tt:AddDoubleLine(grey(string.format("%s 가치 (내 기록 %s개)", processWord(itemID), BreakUpLargeNumbers(sample))),
      "|cffffffff" .. fmtG(pv) .. "|r" .. (cost and ("  " .. fmtPct(pv / cost - 1, false)) or ""))
    -- what to do with each gem that comes out, at current prices
    local plan = processPlan(itemID)
    if plan and #plan.crush > 0 then
      local function names(ids)
        local t = {}
        for _, id in ipairs(ids) do t[#t + 1] = itemName(id) end
        return table.concat(t, ", ")
      end
      tt:AddLine(color("d9824b", "  분쇄: ") .. names(plan.crush), 1, 1, 1, true)
      if #plan.sell > 0 then tt:AddLine(grey("  판매: " .. names(plan.sell)), 1, 1, 1, true) end
    end
  end
  -- season-start guess (Season.lua from scripts/season_ref.py): the market price (or the price you
  -- traded at) early last season, or the usual price × a last-season ratio; % = against today's price
  local S = WowMarketSeason
  local se = S and S.items and S.items[itemID]
  local usual = s.med or (it.cur and it.cur.min)
  local top = se and (se[3] or (usual and usual * se[1]))
  if top then
    local label = grey("시즌 예상 (" .. ns.seasonBasis(se) .. ")")
    if B and top < B * 1.02 then
      tt:AddDoubleLine(label, grey(se[3] and ("이미 그 이상 (" .. fmtG(top) .. ")") or ("안 오름 (" .. fmtG(top) .. ")")))
    else
      tt:AddDoubleLine(label, color("5fa8e8", "~" .. fmtG(top)) .. (B and ("  " .. fmtPct(top / B - 1, false)) or ""))
    end
  end
  local myBuy, smart = myCost(itemID)
  if myBuy then
    tt:AddDoubleLine(grey(myCostLabel(smart)), color("b28cff", fmtG(myBuy)))
  end
  tt:Show()
end

-- ------------------------------------------------------------------ auction house panel
local panel
local panelItem
local mirroredQty

local function buildPanel()
  local f = CreateFrame("Frame", "WowMarketPanel", UIParent, "BackdropTemplate")
  f:SetSize(270, 272)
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
  for i = 1, 9 do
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
    local tracked = item(itemID)
    local it, prov = resolveItem(itemID)
    local name = (it and it.n) or C_Item.GetItemNameByID(itemID) or ("item " .. itemID)
    self.title:SetText(name)
    local sub = it and it.r and rankText(it.r) or grey("item " .. itemID)
    if prov then sub = sub .. "  " .. PROV end
    if not tracked then sub = sub .. "  " .. grey("(추적 안 함)") end
    self.rank:SetText(sub)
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
    local s = evalBuy(itemID, it, B, sizeKey)
    self.signal:SetText(buyText(s))
    if not B then
      local loaded = L and L.total or 0
      self:SetLines({
        grey(string.format("불러온 매물 %s개 — %s개를 살 수 없습니다", BreakUpLargeNumbers(loaded), BreakUpLargeNumbers(qty))),
        s.med and buyLimits(s) or "",
        s.med and ("평소가 |cffffffff" .. fmtG(s.med) .. "|r") or "",
      })
      return
    end
    local t = {
      string.format("지금 %s개 평균  |cffffffff%s|r  %s", BreakUpLargeNumbers(qty), fmtG(B), grey("(" .. ago(L.at) .. ")")),
    }
    local pv = processValue(itemID)
    if pv then
      local gain = pv / B - 1
      t[#t + 1] = processWord(itemID) .. "하면 개당 " .. fmtG(pv) .. "  " .. fmtPct(gain, false) ..
        (gain > 0 and color("19c37d", "  가공 이익") or color("e5604f", "  가공 손해"))
    end
    if s.med then
      t[#t + 1] = "평소보다 " .. fmtPct(s.vsMed, true) .. grey("   평소가 ") .. fmtG(s.med)
      t[#t + 1] = buyLimits(s)
      t[#t + 1] = (s.viaProcess and (processWord(itemID) .. "해서 팔면 ") or "평소가에 되팔면 ") .. fmtPct(s.resell, false) .. grey(" (수수료 5% 뺀 순익)")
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
    local myBuy, smart = myCost(itemID)
    if myBuy and #t < #self.lines then t[#t + 1] = myCostLabel(smart) .. " " .. color("b28cff", fmtG(myBuy)) end
    local perDay, viaTSM, viaUs = soldPerDay(itemID)
    if perDay and #t < #self.lines then
      t[#t + 1] = grey("지역 하루 판매 ") .. BreakUpLargeNumbers(math.floor(perDay + 0.5)) .. grey("개")
        .. grey(string.format("  (TSM %s · 시세판 %s)", viaTSM and BreakUpLargeNumbers(math.floor(viaTSM + 0.5)) or "–",
          viaUs and BreakUpLargeNumbers(viaUs) or "–"))
    end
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
  if not db.panel or ns.suppressPanel then return end -- the 시세판 tab scans many items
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
  say("/wm 추출 (산출량 보기, 추출하면 자동 기록)  ·  /wm 추출 자동 (켜기/끄기)  ·  /wm 추출 초기화 <광석>")
  say("/wm 고정가 (추출 가치 계산에 쓸 고정 가격 보기/설정)")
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
  elseif cmd == "고정가" or cmd == "fix" then
    db.priceFix = db.priceFix or {}
    local target, val = (arg or ""):match("^(.-)%s+(%S+)$")
    if not target or target == "" then
      -- list everything that currently has a fixed price
      local ids = {}
      for id in pairs(WowMarketPriceFix or {}) do ids[id] = true end
      for id in pairs(db.priceFix) do ids[id] = true end
      local any = false
      for id in pairs(ids) do
        local p = fixedPrice(id)
        if p then
          any = true
          say(string.format("%s (%d): %s", itemName(id), id, fmtG(p)))
        end
      end
      if not any then say("고정가가 없습니다.") end
      say(grey("/wm 고정가 <ID 또는 이름> <골드>  ·  /wm 고정가 <ID 또는 이름> 해제"))
      return
    end
    local ids = findItems(target)
    if #ids == 0 then
      local n = tonumber(target)
      if n then ids = { n } end -- untracked item by ID is fine too
    end
    if #ids ~= 1 then
      if #ids == 0 then say("'" .. target .. "' 품목을 찾지 못했습니다.") return end
      local opts = {}
      for _, id in ipairs(ids) do opts[#opts + 1] = string.format("%s %d", itemName(id), id) end
      say("여러 품목이 맞습니다. ID로 지정하세요: " .. table.concat(opts, ", "))
      return
    end
    local id = ids[1]
    if val == "해제" or val == "off" then
      db.priceFix[id] = false
      say(itemName(id) .. " 고정가 해제 — 시세로 계산합니다.")
    else
      local g = tonumber((val:gsub("[gG]$", "")))
      if not g or g < 0 then say("가격은 골드 숫자로 입력하세요 (예: 2 또는 1.5)") return end
      db.priceFix[id] = math.floor(g * 10000 + 0.5)
      say(string.format("%s 고정가 %s", itemName(id), fmtG(db.priceFix[id])))
    end
  elseif cmd == "추출" or cmd == "감정" or cmd == "prospect" then
    local sub, rest = (arg or ""):match("^(%S*)%s*(.-)$")
    db.yields = db.yields or {}
    if sub == "시작" or sub == "start" then
      recording = { counts = countAll(), at = time() }
      say("추출 기록 시작. 한 종류의 광석만 추출한 뒤 /wm 추출 끝 을 입력하세요.")
    elseif sub == "끝" or sub == "stop" then
      if not recording then say("먼저 /wm 추출 시작 을 입력하세요.") return end
      local now, used, gained = countAll(), {}, {}
      for id, before in pairs(recording.counts) do
        local d = (now[id] or 0) - before
        if d < 0 then used[#used + 1] = { id, -d } elseif d > 0 then gained[#gained + 1] = { id, d } end
      end
      recording = nil
      if #used ~= 1 then
        say(#used == 0 and "줄어든 광석이 없습니다. 기록하지 않았습니다."
          or "여러 품목이 줄어서 어떤 광석의 결과인지 알 수 없습니다. 한 종류씩 다시 해주세요.")
        return
      end
      local ore, n = used[1][1], used[1][2]
      local y = db.yields[ore] or { ore = 0, out = {} }
      y.ore = y.ore + n
      local parts = {}
      for _, g in ipairs(gained) do
        y.out[g[1]] = (y.out[g[1]] or 0) + g[2]
        parts[#parts + 1] = string.format("%s %d", itemName(g[1]), g[2])
      end
      db.yields[ore] = y
      say(string.format("%s %d개 → %s", itemName(ore), n, #parts > 0 and table.concat(parts, ", ") or "결과 없음"))
      say(string.format("누적 %s개 기록됨%s", BreakUpLargeNumbers(y.ore),
        y.ore < MIN_YIELD_SAMPLE and string.format(" (가공 가치는 %d개부터 계산)", MIN_YIELD_SAMPLE) or ""))
    elseif sub == "초기화" or sub == "reset" then
      local ids = rest ~= "" and findItems(rest) or {}
      if #ids == 0 then say("/wm 추출 초기화 <광석 이름 또는 ID>") return end
      for _, id in ipairs(ids) do db.yields[id] = nil end
      say(#ids .. "개 광석의 내 추출 기록을 지웠습니다. (Yields.lua의 시작 자료는 남아 있습니다)")
    elseif sub == "자동" or sub == "auto" then
      db.autoYield = db.autoYield == false
      say("추출·분쇄 자동 기록 " .. (db.autoYield and "켜짐" or "꺼짐"))
    else
      local ores = {}
      for ore in pairs(db.yields) do ores[ore] = true end
      for ore in pairs(WowMarketYieldSeed or {}) do ores[ore] = true end
      local any = false
      for ore in pairs(ores) do
        local y = combinedYield(ore)
        if y and y.ore > 0 then
          any = true
          local parts = {}
          for gid, n in pairs(y.out) do parts[#parts + 1] = string.format("%s %.1f", itemName(gid), n / y.ore * 100) end
          table.sort(parts)
          local v = processValue(ore)
          say(string.format("%s (%s개: 시작 자료 %s + 내 기록 %s) 100개당: %s%s", itemName(ore), BreakUpLargeNumbers(y.ore),
            BreakUpLargeNumbers(y.seedOre), BreakUpLargeNumbers(y.mineOre), table.concat(parts, ", "),
            v and ("  · 추출 가치 " .. fmtG(v) .. "/개") or ""))
        end
      end
      if not any then say("추출 기록이 없습니다. 추출하면 자동으로 기록됩니다.") end
      say(grey("자동 기록 " .. (db.autoYield == false and "꺼짐" or "켜짐") .. " (/wm 추출 자동)"))
    end
  else
    local ids = findItems(msg)
    if #ids == 0 then say("'" .. msg .. "' 품목을 찾지 못했습니다.") return end
    for i = 1, math.min(#ids, 6) do
      local iid = ids[i]
      local it = resolveItem(iid)
      local B, src, staleB, minSrc = judgedPrice(iid, it, db.size)
      local s = evalBuy(iid, it, B, db.size)
      local hold = holdText(iid, it, s)
      say(string.format("%s %s  사기 %s%s  지금 %s (%s)  %s  평소 %s",
        it.n, it.r and rankText(it.r) or "", buyText(s), hold and ("  보유분 " .. hold) or "",
        fmtG(B), staleB and (minSrc .. " 최저가") or src or "-", s.med and buyLimits(s, "  ") or "", fmtG(s.med)))
    end
  end
end

-- ------------------------------------------------------------------ shared with Market.lua
ns.AH_CUT = AH_CUT
ns.LIVE_TTL = LIVE_TTL
ns.SIG = SIG
ns.live = live
ns.item = item
ns.evaluate = evaluate
ns.resolveItem = resolveItem
ns.processValue = processValue
ns.processWord = processWord
ns.processPlan = processPlan
ns.itemName = itemName
ns.finishCraft = finishCraft
ns.craftValue = craftValue
ns.recipeItems = recipeItems
ns.unitPrice = unitPrice
ns.MIN_CRAFT_SAMPLE = MIN_CRAFT_SAMPLE
ns.captureCommodity = captureCommodity
ns.tsmValue = tsmValue
ns.soldPerDay = soldPerDay
ns.latestMin = latestMin
ns.myCost = myCost
ns.fmtG = fmtG
ns.fmtPct = fmtPct
ns.color = color
ns.grey = grey
ns.ago = ago
ns.rankText = rankText
ns.say = say
ns.db = function() return db end

-- ------------------------------------------------------------------ events
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED")
ev:RegisterEvent("AUCTION_HOUSE_CLOSED")
ev:RegisterEvent("TRADE_SKILL_ITEM_CRAFTED_RESULT")
ev:RegisterEvent("TRADE_SKILL_CRAFT_BEGIN")
ev:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
ev:RegisterEvent("BAG_UPDATE_DELAYED")
ev:RegisterEvent("PLAYER_LOGOUT")
ev:RegisterEvent("TRADE_SKILL_SHOW")
ev:RegisterEvent("TRADE_SKILL_LIST_UPDATE")
ev:SetScript("OnEvent", function(_, event, arg1, _, arg3)
  if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
    WowMarketDB = WowMarketDB or {}
    db = WowMarketDB
    for k, v in pairs(DEFAULTS) do if db[k] == nil then db[k] = v end end
    if not SIZE_QTY[db.size] then db.size = DEFAULTS.size end
    -- v2 counts ore by casts; v1 used only the bag drop, which posting/mailing the ore inflated.
    -- Keep the old records aside (WowMarketDB.yieldsOld) and start clean.
    if (db.yieldsVersion or 1) < 2 then
      if db.yields and next(db.yields) then
        db.yieldsOld = db.yields
        db.yields = {}
        db.yieldsResetNotice = true
      end
      db.yieldsVersion = 2
    end

    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
      if not db.tooltip or not data or not data.id then return end
      if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
      if tooltip:IsForbidden() then return end
      addTooltip(tooltip, data.id)
    end)
  elseif event == "PLAYER_LOGIN" then
    if db.yieldsResetNotice then
      db.yieldsResetNotice = nil
      say("추출 기록 방식을 고쳤습니다 (추출 횟수 기준). 예전 자동 기록은 광석 수가 부풀려졌을 수 있어 따로 보관하고 새로 쌓습니다.")
    end
    local ts = WowMarketData and WowMarketData.ts or 0
    if ts == 0 then
      say("데이터가 없습니다. addon\\update-data.ps1 을 실행한 뒤 /reload 하세요.")
    elseif time() - ts > STALE_DATA then
      say("데이터가 " .. ago(ts) .. " 것입니다. 업데이트 후 /reload 하면 최신 기준이 적용됩니다.")
    end
  elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    captureCommodity(arg1)
    if ns.market and ns.market.OnLiveCapture then ns.market.OnLiveCapture(arg1) end
    showPanel(arg1)
  elseif event == "AUCTION_HOUSE_CLOSED" then
    if panel then panel:Hide() end
  elseif event == "TRADE_SKILL_ITEM_CRAFTED_RESULT" then
    onCraftResult(arg1)
  elseif event == "TRADE_SKILL_CRAFT_BEGIN" then
    onCraftBegin(arg1)
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    onSpellSucceeded(arg1, arg3)
  elseif event == "BAG_UPDATE_DELAYED" then
    onBagUpdate()
  elseif event == "PLAYER_LOGOUT" then
    finishAuto() -- don't lose a batch that was still running
    finishCraft()
  elseif event == "TRADE_SKILL_LIST_UPDATE" or event == "TRADE_SKILL_SHOW" then
    onTradeSkillList()
  end
end)
