-- Starting yields for processing (prospecting / milling), from logs you already have.
-- The addon adds every prospect/mill you do on top of these automatically (WowMarketDB.yields),
-- so these only matter until your own records pile up. Add more ores the same way:
--   [oreItemID] = { ore = units actually used (after resourcefulness), out = { [itemID] = units }, source = "..." }

-- Fixed prices (copper) used instead of the market when valuing what processing produces.
-- For cheap by-products whose listing price isn't what you really get (slow to sell, high deposit
-- lost on every expiry/relist). Change in-game with /wm 고정가 (that setting wins over this list).
WowMarketPriceFix = {
  [242788] = 20000, -- 어스름장막 돌 ◆ (품질 1): 항상 2골드로 계산
}

WowMarketYieldSeed = {
  -- 광채백은 광석 ◆ (품질 1): CraftSim 고급 제작 기록, 한밤 보석 추출 236회
  -- 광석 1,180개 사용 − 지략으로 돌려받은 211개 = 실제 969개
  [237364] = {
    ore = 969,
    out = {
      [242608] = 13,  -- 영원노래 다이아몬드 ◆
      [242613] = 38,  -- 무결한 선혈 석류석 ◆
      [242612] = 30,  -- 무결한 아마니 청금석 ◆
      [242554] = 48,  -- 아마니 청금석 ◆
      [242553] = 26,  -- 선혈 석류석 ◆
      [242787] = 180, -- 결정 유리 ◆
      [242788] = 275, -- 어스름장막 돌 ◆
    },
    source = "CraftSim 236회",
  },
}
