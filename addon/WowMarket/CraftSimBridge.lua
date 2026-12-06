-- CraftSim bridge: give salvage recipes (prospecting, gem crushing) an expected result value.
--
-- CraftSim can't know what prospecting yields (the game gives no result table for salvage
-- recipes), so its expected profit for them is just "pay the reagents, get nothing" and the
-- Craft Log's Expected line sits flat below zero. Here CraftSim.CALC:GetAverageProfit is wrapped:
-- for a salvage recipe whose salvaged item has a 시세판 record (100+ units processed), the value of
-- what one cast yields is added — the same processing value the tooltip shows (your recorded
-- yields × current prices, after the AH cut, crushing counted where it beats selling).
--
-- CraftSim's files are not touched, so its updates keep this working as long as
-- CraftSimAPI:GetCraftSim() and CALC:GetAverageProfit stay as they are.

local ADDON_NAME, ns = ...

-- Units of the salvaged item actually used per cast: the nominal amount minus what
-- resourcefulness returns on average (the same estimate CraftSim uses for its saved costs).
-- The 시세판 processing value is per unit actually used, so this is what it multiplies.
local function netUnitsPerCast(CraftSim, recipeData, qty)
  local ok, frac = pcall(function()
    local priceData = recipeData.priceData
    local costBasis = priceData and priceData.craftingCostsRequired
    if not (recipeData.supportsResourcefulness and costBasis and costBasis > 0) then return 0 end
    local resChance = recipeData.professionStats.resourcefulness:GetPercent(true)
    local saved = CraftSim.CALC:GetResourcefulnessSavedCosts(recipeData)
    return resChance * saved / costBasis
  end)
  if not ok or type(frac) ~= "number" or frac < 0 or frac >= 1 then frac = 0 end
  return qty * (1 - frac)
end

local function install()
  if not (CraftSimAPI and CraftSimAPI.GetCraftSim) then return end
  local CraftSim = CraftSimAPI:GetCraftSim()
  local CALC = CraftSim and CraftSim.CALC
  if not (CALC and type(CALC.GetAverageProfit) == "function") or CALC.wowMarketWrapped then return end

  local original = CALC.GetAverageProfit
  CALC.GetAverageProfit = function(self, recipeData, ...)
    local profit, probabilityTable = original(self, recipeData, ...)
    -- salvage only, not work orders (those are valued by the commission)
    if not (recipeData and recipeData.isSalvageRecipe and not recipeData.orderData) then
      return profit, probabilityTable
    end
    local slot = recipeData.reagentData and recipeData.reagentData.salvageReagentSlot
    local item = slot and slot.activeItem
    local qty = slot and slot.requiredQuantity
    if not (item and qty and qty > 0 and probabilityTable and #probabilityTable > 0) then
      return profit, probabilityTable
    end
    local pv = ns.processValue(item:GetItemID())
    if not pv then return profit, probabilityTable end
    -- same yield whether resourcefulness procs or not; it only changes the cost side
    local value = pv * netUnitsPerCast(CraftSim, recipeData, qty)
    for _, entry in ipairs(probabilityTable) do
      entry.profit = (entry.profit or 0) + value
    end
    recipeData.wowMarketSalvageValue = value
    return (profit or 0) + value, probabilityTable
  end
  CALC.wowMarketWrapped = true
end

local f = CreateFrame("Frame")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function()
  local ok = pcall(install)
  if not ok then print("|cffd9824b[시세판]|r CraftSim 연결 실패 — CraftSim 내부가 바뀌었을 수 있습니다") end
end)
