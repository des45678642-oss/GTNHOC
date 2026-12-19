-- GTNH 反應爐自動換料 + 過熱保護 (OpenOS 電腦版 v2)
--
-- 用法：
--   reactor_auto    開啟控制畫面 (觸控)：各反應爐狀態 / 啟動 / 停止 / 設定
--                   啟動程式時所有反應爐預設為「停止」，需要按 [ 啟動 ] 才會開始運轉。
--                   [ 設定 ] 會進入設定介面 (配對轉運器 / 適配器 / 紅石端口 / 容器面 / 預填充)。
--                   快捷鍵：s 全部啟動、x 全部停止、r 解除過熱鎖定；Ctrl+Alt+C 離開。
--
-- 設備：每座六倉反應爐 1 個轉運器 (自動偵測)、1 個適配器 (reactor_chamber，過熱保護)、
--       1 個 Redstone I/O 端口 (預設朝下)；另有備品箱與回收箱 (或同一個 ME 介面)。
-- 排布：54 格中 SHARE 表列出的 14 格放冷卻單元，其餘 40 格放燃料棒。
-- 換料：冷卻單元熱量(damage) >= SWAP_AT 或格子內容不對 → 關紅石停機 → 換料 → 恢復運轉。

local component = require("component")
local computer = require("computer")
local event = require("event")
local sides = require("sides")
local serialization = require("serialization")

-- ================= 設定 =================
local FUEL_NAME    = "gregtech:gt.rodThorium4"              -- Quad Fuel Rod (Thorium)
local COOLANT_NAME = "gregtech:gt.360k_Helium_Coolantcell"  -- 360k He Coolant Cell

local CFG_PATH        = "/etc/reactor_auto.cfg"
local DEFAULT_RS_SIDE = sides.bottom   -- 紅石端口預設朝下

local SWAP_AT    = 95    -- 冷卻單元熱量 % 達到此值就更換
local BATCH_AT   = 90    -- 停機換料時，熱量達到此值的冷卻單元也順便更換
local SCRAM_HEAT = 75    -- 反應爐熱度 % 達到此值立刻停機並鎖定 (運轉中按 r 解除)

local STOP_WAIT   = 1    -- 關紅石後等待幾秒才開始換料
local MAX_WAIT    = 5    -- 兩次庫存檢查最長間隔 (秒)
local MIN_WAIT    = 0.3  -- 兩次庫存檢查最短間隔 (秒)
local RETRY_WAIT  = 10   -- 缺備品 / 回收箱滿 / 讀取失敗時，幾秒後再試
local FRESH_BELOW = 70   -- 備品箱內冷卻單元 damage 低於此值才算可用
-- LSC 電量控制 (讀 gt_machine 的 used_capacity，單位 %)
-- 以下四個是預設值，可在設定 > 燃氣渦輪 > 電量設定 中各自調整 (範圍 50~80%，結束要大於啟動)
local NUKE_ON_BELOW  = 70    -- 電量低於此值才允許核電 (反應爐) 運轉
local NUKE_OFF_ABOVE = 80    -- 電量高於此值，核電停止
local GAS_ON_BELOW   = 60    -- 電量低於此值才啟動燃氣渦輪 (並播放磁帶)
local GAS_OFF_ABOVE  = 80    -- 電量高於此值，燃氣關閉
local POWER_MIN, POWER_MAX = 50, 80
local TRACK_NAME     = "INMU KING"   -- 燃氣啟動時播放的磁帶曲目
local DISCOVER_EVERY = 30  -- 運轉中每幾秒搜尋一次新轉運器 / 紅石端口

-- 燃料每秒熱量、冷卻單元熱容 (取自原腳本)
local FUEL_HEAT = {
  ["gregtech:gt.rodThorium4"] = 4,
  ["gregtech:gt.rodUranium4"] = 13,
  ["gregtech:gt.rodHighDensityUranium4"] = 13,
  ["gregtech:gt.rodMOX4"] = 13,
  ["gregtech:gt.rodHighDensityPlutonium4"] = 13,
  ["gregtech:gt.rodNaquadria4"] = 13,
  ["gregtech:gt.rodNaquadah32"] = 1050,
  ["gregtech:gt.rodTiberium4"] = 13,
  ["gregtech:gt.rodExcitedUranium4"] = 200,
  ["gregtech:gt.rodExcitedPlutonium4"] = 200,
}
local COOLANT_CAP = {
  ["gregtech:gt.60k_Helium_Coolantcell"] = 6,
  ["gregtech:gt.180k_Helium_Coolantcell"] = 18,
  ["gregtech:gt.360k_Helium_Coolantcell"] = 36,
  ["gregtech:gt.60k_NaK_Coolantcell"] = 6,
  ["gregtech:gt.180k_NaK_Coolantcell"] = 18,
  ["gregtech:gt.360k_NaK_Coolantcell"] = 36,
  ["gregtech:gt.180k_Space_Coolantcell"] = 18,
  ["gregtech:gt.360k_Space_Coolantcell"] = 36,
  ["gregtech:gt.540k_Space_Coolantcell"] = 54,
  ["gregtech:gt.1080k_Space_Coolantcell"] = 108,
  ["gregtech:gt.neutroniumHeatCapacitor"] = 1e5,
}

-- 冷卻單元排布：格號 (1~54，轉運器格號) -> 該格承擔的熱量比例 (原腳本單一燃料排布)
local SHARE = {
  [3] = 0.8, [6] = 0.5, [9] = 0.5, [10] = 0.7, [15] = 0.7, [22] = 0.9, [26] = 1,
  [29] = 1, [33] = 0.9, [40] = 0.7, [45] = 0.7, [46] = 0.5, [49] = 0.5, [52] = 0.8,
}
-- 結構 (排布)：每座反應爐可各自選一種。格號 = (列-1)*9 + 行 (1~54)。
-- 沒列在結構裡的格子 (例如精簡結構右邊 6 行) 程式完全不碰。
-- 精簡結構 (只用左邊 3 行)：    C=冷卻單元 F=燃料棒
--     F F C
--     C F F
--     C F F
--     F F C
--     F F C
--     C F F
local COMPACT_COOL = { 3, 10, 19, 30, 39, 46 }
local COMPACT_FUEL = { 1, 2, 11, 12, 20, 21, 28, 29, 37, 38, 47, 48 }
-- =======================================

local SLOTS, GRID_W = 54, 9
local ME_NAMES = {
  ["tile.appliedenergistics2.BlockInterface"] = true,
  ["tile.fluid_interface"] = true,
}

local coolantCap = COOLANT_CAP[COOLANT_NAME]
if not FUEL_HEAT[FUEL_NAME] then error("FUEL_NAME 不在 FUEL_HEAT 表內: " .. tostring(FUEL_NAME)) end
if not coolantCap then error("COOLANT_NAME 不在 COOLANT_CAP 表內: " .. tostring(COOLANT_NAME)) end

-- 各格冷卻單元升溫速度 (%/秒) = 燃料熱量 / 冷卻單元熱容 * 排布比例 (每座反應爐各自依燃料計算)
-- 依相鄰關係估算各冷卻單元分到的熱量比例 (校正自標準排布的 SHARE 表)：
-- 每根燃料棒的熱量平分給它相鄰的冷卻單元，每個鄰居約 1/4 為一份，再無條件進位到 0.1 (偏保守)
local function deriveShare(coolList, fuelList)
  local isC, isF = {}, {}
  for _, sl in ipairs(coolList) do isC[sl] = true end
  for _, sl in ipairs(fuelList) do isF[sl] = true end
  local function nbrs(sl)
    local x, y = (sl - 1) % GRID_W, math.floor((sl - 1) / GRID_W)
    local out = {}
    if x > 0 then out[#out + 1] = sl - 1 end
    if x < GRID_W - 1 then out[#out + 1] = sl + 1 end
    if y > 0 then out[#out + 1] = sl - GRID_W end
    if y < 5 then out[#out + 1] = sl + GRID_W end
    return out
  end
  local share = {}
  for _, c in ipairs(coolList) do
    local sum = 0
    for _, f in ipairs(nbrs(c)) do
      if isF[f] then
        local n = 0
        for _, g in ipairs(nbrs(f)) do if isC[g] then n = n + 1 end end
        sum = sum + 1 / n
      end
    end
    share[c] = math.ceil(sum / 4 * 10 - 1e-9) / 10
  end
  return share, isF
end

local LAYOUTS = {}
do
  local stdFuel = {}
  for sl = 1, SLOTS do if not SHARE[sl] then stdFuel[sl] = true end end
  LAYOUTS.std = { label = "標準 (14 冷卻 / 40 燃料)", share = SHARE, fuel = stdFuel }
  local cs, cf = deriveShare(COMPACT_COOL, COMPACT_FUEL)
  LAYOUTS.compact = { label = "精簡 (6 冷卻 / 12 燃料，只用左 3 行)", share = cs, fuel = cf }
end
local LAYOUT_ORDER = { "std", "compact" }
local RATE_CACHE = {}
local function rateFor(fuel, key)
  key = LAYOUTS[key or "std"] and (key or "std") or "std"
  local heat = FUEL_HEAT[fuel]
  if not heat then return nil, "不認得的燃料：" .. tostring(fuel) end
  local ck = fuel .. "|" .. key
  if not RATE_CACHE[ck] then
    local rate = { fuelSet = LAYOUTS[key].fuel }
    for slot, share in pairs(LAYOUTS[key].share) do rate[slot] = heat / coolantCap * share end
    RATE_CACHE[ck] = rate
  end
  local rate = RATE_CACHE[ck]
  for slot in pairs(LAYOUTS[key].share) do
    if rate[slot] > 10 then return nil, "冷卻單元熱容過小，無法承受此燃料" end
  end
  return rate
end

local function layoutKey(u) return (u and u.layout and LAYOUTS[u.layout]) and u.layout or "std" end

local function powerCfg(cfg)
  local p = cfg.power or {}
  local function v(x, d) return math.max(POWER_MIN, math.min(POWER_MAX, tonumber(x) or d)) end
  local r = { nukeOn = v(p.nukeOn, NUKE_ON_BELOW), nukeOff = v(p.nukeOff, NUKE_OFF_ABOVE),
              gasOn = v(p.gasOn, GAS_ON_BELOW), gasOff = v(p.gasOff, GAS_OFF_ABOVE) }
  if r.nukeOff <= r.nukeOn then r.nukeOff = math.min(POWER_MAX, r.nukeOn + 1); r.nukeOn = math.min(r.nukeOn, r.nukeOff - 1) end
  if r.gasOff <= r.gasOn then r.gasOff = math.min(POWER_MAX, r.gasOn + 1); r.gasOn = math.min(r.gasOn, r.gasOff - 1) end
  return r
end

local function fuelLabel(fuel) return (tostring(fuel):gsub("^gregtech:gt%.rod", "")) end

-- ---------- 小工具 ----------
local LOGS, GUI = {}, false
local BUSY = {}   -- 設定介面正在操作的反應爐 (unit 表 -> true)：控制暫時不碰它的紅石與換料
local LSC = { nukeOk = true, gasOn = false }   -- 電量控制狀態 (pct 為最近讀到的電量 %)
local function log(fmt, ...)
  local line = string.format("[%7.1f] ", computer.uptime()) .. string.format(fmt, ...)
  LOGS[#LOGS + 1] = line
  if #LOGS > 40 then table.remove(LOGS, 1) end
  if not GUI then print(line) end
end
local function short(addr) return addr and addr:sub(1, 8) or "-" end
local function sideName(s) if s == nil then return "-" end return sides[s] or tostring(s) end
local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function clamp(x, lo, hi) return math.max(lo, math.min(hi, x)) end
local function moved(n) return tonumber(n) or 0 end

local function getProxy(addr)
  if not addr or addr == "" then return nil end
  local ok, p = pcall(component.proxy, addr)
  if ok then return p end
  return nil
end

local function listComponents(kind)
  local t = {}
  for addr in component.list(kind) do t[#t + 1] = addr end
  table.sort(t)
  return t
end

-- ---------- 設定檔 ----------
local function loadCfg()
  local f = io.open(CFG_PATH, "r")
  if f then
    local s = f:read("*a")
    f:close()
    local t = serialization.unserialize(s)
    if type(t) == "table" then
      t.units = t.units or {}
      t.redstones = t.redstones or {}
      t.gas = t.gas or {}
      return t
    end
  end
  return { units = {}, redstones = {}, gas = {} }
end

local function saveCfg(cfg)
  local f = assert(io.open(CFG_PATH, "w"))
  f:write(serialization.serialize(cfg))
  f:close()
end

-- ---------- 庫存讀取 ----------
-- 迭代器依格號順序回傳；空格回傳空表
local function readInventory(tp, side, count)
  local it = tp.getAllStacks(side)
  local items = {}
  for i = 1, count do items[i] = it() or {} end
  return items
end

local function hasStock(tp, side)
  local size = tp.getInventorySize(side) or 0
  for _, v in ipairs(readInventory(tp, side, size)) do
    if FUEL_HEAT[v.name] or (v.name == COOLANT_NAME and (v.damage or 100) < FRESH_BELOW) then
      return true
    end
  end
  return false
end

-- ---------- 自動偵測 ----------
-- 掃描轉運器六個面：找出反應爐、ME 介面、一般容器，並嘗試判斷備品箱 / 回收箱
local function scanSides(tp)
  local r = { reactors = {}, others = {} }
  for side = 0, 5 do
    local ok, name, size = pcall(function()
      return tp.getInventoryName(side), tp.getInventorySize(side)
    end)
    if ok and name and (size or 0) > 0 then
      if name == "blockReactorChamber" then
        if size >= SLOTS then r.reactors[#r.reactors + 1] = side end
      elseif ME_NAMES[name] then
        r.me = side
      else
        r.others[#r.others + 1] = side
      end
    end
  end
  if r.me then
    r.supply, r.output = r.me, r.me
  elseif #r.others == 1 then
    r.supply, r.output = r.others[1], r.others[1]
  elseif #r.others == 2 then
    local a, b = hasStock(tp, r.others[1]), hasStock(tp, r.others[2])
    if a and not b then r.supply, r.output = r.others[1], r.others[2]
    elseif b and not a then r.supply, r.output = r.others[2], r.others[1] end
  end
  return r
end

local function findUnit(cfg, id)
  for _, u in ipairs(cfg.units) do if u.id == id then return u end end
  return nil
end

-- 搜尋新的轉運器 / 反應爐 / 紅石端口，先預存進設定檔等待玩家設定。回傳新增數量
local function discover(cfg)
  local added = 0
  for _, addr in ipairs(listComponents("redstone")) do
    if not cfg.redstones[addr] then
      cfg.redstones[addr] = { seen = os.time() }
      added = added + 1
    end
  end
  for _, addr in ipairs(listComponents("transposer")) do
    local tp = getProxy(addr)
    if tp then
      local layout = scanSides(tp)
      for _, side in ipairs(layout.reactors) do
        local id = addr .. ":" .. side
        if not findUnit(cfg, id) then
          cfg.units[#cfg.units + 1] = {
            id = id, tp = addr, side = side, rsSide = DEFAULT_RS_SIDE,
            supply = layout.supply, output = layout.output,
          }
          added = added + 1
        end
      end
    end
  end
  return added
end

-- ---------- 適配器 (reactor_chamber) 比對 ----------
-- 適配器看到的冷卻單元：格號 -> 熱量 %
local function adapterCells(ad)
  local m = {}
  for cy = 0, 5 do
    for cx = 0, GRID_W - 1 do
      local ok, info = pcall(ad.getSlotInfo, cx, cy)
      if ok and type(info) == "table" and type(info.item) == "table"
         and tonumber(info.maxHeat) and info.maxHeat > 0 then
        m[cy * GRID_W + cx + 1] = (tonumber(info.heat) or 0) / info.maxHeat * 100
      end
    end
  end
  return m
end

-- 轉運器看到的冷卻單元：格號 -> damage (= 熱量 %)
local function unitCells(tp, side)
  local m = {}
  local items = readInventory(tp, side, SLOTS)
  for i = 1, SLOTS do
    if items[i].name == COOLANT_NAME then m[i] = tonumber(items[i].damage) or 0 end
  end
  return m
end

local function sameCells(a, b)
  for k, v in pairs(a) do
    if b[k] == nil or math.abs(b[k] - v) > 2 then return false end
  end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

local function usedBy(cfg, field, addr, except)
  for _, u in ipairs(cfg.units) do
    if u ~= except and u[field] == addr then return u end
  end
  if field == "rs" and cfg.gas and cfg.gas ~= except and cfg.gas.rs == addr then
    return { name = "燃氣渦輪" }
  end
  return nil
end

-- ---------- 執行期 ----------
local function analyze(items, fuel, RATE)
  local urgent, soon, wait = {}, {}, MAX_WAIT
  local info = { maxCool = 0 }                      -- 給畫面用：最熱冷卻單元 / 預計換料秒數 / 燃料燃燒進度
  for i = 1, SLOTS do
    local v = items[i] or {}
    local rate = RATE[i]
    if rate then                                   -- 冷卻單元格
      local dmg = v.damage or 0
      if v.name ~= COOLANT_NAME or dmg >= SWAP_AT then
        urgent[#urgent + 1] = i
      else
        if dmg >= BATCH_AT then soon[#soon + 1] = i end
        wait = math.min(wait, (SWAP_AT - dmg) / rate - 3)
        local eta = (SWAP_AT - dmg) / rate
        if not info.eta or eta < info.eta then info.eta = eta end
      end
      if v.name == COOLANT_NAME then info.maxCool = math.max(info.maxCool, dmg) end
    elseif not RATE.fuelSet[i] then                -- 不在這個結構裡的格子：不碰
    elseif v.name ~= fuel then                -- 燃料棒格
      urgent[#urgent + 1] = i
      info.fuelBad = true                          -- 有燃料棒耗盡 / 放錯 = 一個循環結束
    elseif not info.fuelPct then                   -- 同種燃料燃燒時間相同，只要看其中一根
      info.fuelPct = (v.damage or 0) / ((v.maxDamage and v.maxDamage > 0) and v.maxDamage or 100) * 100
    end
  end
  return urgent, soon, clamp(wait, MIN_WAIT, MAX_WAIT), info
end

local function scanStock(R)
  local stock = { fuel = {}, cool = {} }
  local size = R.tp.getInventorySize(R.u.supply) or 0
  local items = readInventory(R.tp, R.u.supply, size)
  for i = 1, size do
    local v = items[i]
    if v.name == R.fuel then
      stock.fuel[#stock.fuel + 1] = { slot = i, left = v.size or 1 }
    elseif v.name == COOLANT_NAME and (v.damage or 100) < FRESH_BELOW then
      stock.cool[#stock.cool + 1] = { slot = i, left = v.size or 1 }
    end
  end
  return stock
end

local function take(pool)
  for _, e in ipairs(pool) do
    if e.left > 0 then
      e.left = e.left - 1
      return e.slot
    end
  end
  return nil
end

local function swapSlot(R, slot, items, supplySlot)
  local old = items[slot] or {}
  if old.name then
    if moved(R.tp.transferItem(R.u.side, R.u.output, old.size or 64, slot)) < 1 then
      return false, "回收箱已滿或無法搬出舊物"
    end
  end
  if moved(R.tp.transferItem(R.u.supply, R.u.side, 1, supplySlot, slot)) < 1 then
    return false, "無法從備品箱放入新物"
  end
  return true
end

-- urgent 一定要換 (缺備品就回報失敗)；soon 有備品才順便換
local function replaceSlots(R, urgent, soon, items)
  local stock = scanStock(R)
  local function poolOf(slot) return R.rate[slot] and stock.cool or stock.fuel end
  local function kindOf(slot) return R.rate[slot] and "冷卻單元" or "燃料棒" end

  for _, slot in ipairs(urgent) do
    local supplySlot = take(poolOf(slot))
    if not supplySlot then return false, "備品箱缺少" .. kindOf(slot) end
    local ok, why = swapSlot(R, slot, items, supplySlot)
    if not ok then return false, why end
  end
  local extra = 0
  for _, slot in ipairs(soon) do
    local supplySlot = take(poolOf(slot))
    if supplySlot then
      if not swapSlot(R, slot, items, supplySlot) then break end
      extra = extra + 1
    end
  end
  log("%s：換料完成，必要 %d 格，順便更換 %d 格", R.name, #urgent, extra)
  return true
end

local function setOut(R, on)
  pcall(R.rs.setOutput, R.u.rsSide or DEFAULT_RS_SIDE, on and 15 or 0)
end

local function setState(R, state)
  if R.state ~= state then
    R.state = state
    log("%s：%s", R.name, state)
  end
end

local function readHeat(R)
  local ok, heat, maxH = pcall(function() return R.ad.getHeat(), R.ad.getMaxHeat() end)
  if ok and type(heat) == "number" and type(maxH) == "number" and maxH > 0 then
    return heat / maxH * 100
  end
  return nil
end

-- 下個循環才切換結構：燃料耗盡、反應爐已停機時，把結構外的格子清到回收箱，改用新結構。
-- 回傳 true；失敗回傳 false, 原因 (此時舊結構照舊，下次重試)
local function switchLayout(R, items, newKey)
  local nr, why = rateFor(R.fuel, newKey)
  if not nr then return false, "新結構不可用：" .. tostring(why) end
  for slot = 1, SLOTS do
    local it = items[slot] or {}
    if it.name and not nr[slot] and not nr.fuelSet[slot] then
      if moved(R.tp.transferItem(R.u.side, R.u.output, it.size or 64, slot)) < 1 then
        return false, "回收箱已滿，無法清出結構外的格子"
      end
      items[slot] = {}
    end
  end
  R.rate, R.layoutKey = nr, newKey
  R.u.activeLayout = newKey
  R.cfgDirty = true
  log("%s：新循環開始，結構切換為「%s」", R.name, LAYOUTS[newKey].label)
  return true
end

local function step(R, now)
  -- 1. 過熱保護 (每輪都檢查，鎖存)
  local pct = readHeat(R)
  if not pct then
    setOut(R, false)
    setState(R, "讀取適配器失敗，已關閉紅石")
    R.invNext = math.max(R.invNext, now + 1)
    return
  end
  R.heatPct = pct
  local okEu, eu = pcall(function() return R.ad.getReactorEUOutput() end)
  if not (okEu and type(eu) == "number") then
    okEu, eu = pcall(function() return R.ad.getReactorEnergyOutput() end)
  end
  R.eu = (okEu and type(eu) == "number") and eu or nil
  if pct >= SCRAM_HEAT and not R.scram then
    R.scram = true
    log("%s：熱度 %.1f%% 已達 %d%%，緊急停機並鎖定", R.name, pct, SCRAM_HEAT)
  end
  if R.scram then
    setOut(R, false)
    setState(R, "過熱鎖定 (排除後按 r 解除)")
    R.invNext = math.max(R.invNext, now + 1)
    return
  end

  if BUSY[R.u] then                                -- 設定介面正在操作這座爐 (過熱保護仍然有效)
    R.invNext = math.max(R.invNext, now + 1)
    return
  end
  if not R.enabled or not LSC.nukeOk then          -- 預設停止 / 電量足夠時待機：不輸出紅石、不換料
    setOut(R, false)
    R.replacing, R.stopAt, R.blocked = false, nil, nil
    R.invNext = math.max(R.invNext, now + 1)
    setState(R, R.enabled and "待機 (電量足夠)" or "已停止")
    return
  end

  -- 2. 庫存檢查 (到時間才做)
  if now >= R.invNext then
    local items = readInventory(R.tp, R.u.side, SLOTS)
    local urgent, soon, wait, info = analyze(items, R.fuel, R.rate)
    info.t = now
    R.info = info
    if #urgent > 0 then
      R.replacing = true
      setOut(R, false)
      if not R.stopAt then
        R.stopAt = now
        R.invNext = now + STOP_WAIT
      elseif now - R.stopAt >= STOP_WAIT then
        local ok, why = true, nil
        local newKey = layoutKey(R.u)
        if info.fuelBad and R.layoutKey ~= newKey then
          ok, why = switchLayout(R, items, newKey)
          if ok then urgent, soon = analyze(items, R.fuel, R.rate) end
        end
        if ok then ok, why = replaceSlots(R, urgent, soon, items) end
        if ok then
          R.blocked, R.stopAt, R.invNext = nil, nil, now      -- 換完立刻重新檢查
        else
          if R.blocked ~= why then
            R.blocked = why
            log("%s：停機中，%s，%d 秒後重試", R.name, why, RETRY_WAIT)
          end
          R.invNext = now + RETRY_WAIT
        end
      else
        R.invNext = R.stopAt + STOP_WAIT
      end
    else
      R.replacing, R.stopAt, R.blocked = false, nil, nil
      R.invNext = now + wait
    end
  end

  -- 3. 輸出紅石
  if R.replacing then
    setOut(R, false)
    setState(R, "換料停機")
  else
    setOut(R, true)
    setState(R, "運轉中")
  end
end

local function buildRuntime(cfg)
  local list = {}
  for i, u in ipairs(cfg.units) do
    local name = u.name or ("反應爐" .. i)
    local miss = {}
    if not u.adapter then miss[#miss + 1] = "適配器" end
    if not u.rs then miss[#miss + 1] = "紅石端口" end
    if u.supply == nil or u.output == nil then miss[#miss + 1] = "容器面" end
    if #miss > 0 then
      log("%s (轉運器 %s 的 %s 面) 尚未設定完成：缺 %s，請到 [ 設定 ] 完成設定",
        name, short(u.tp), sideName(u.side), table.concat(miss, "、"))
    else
      local R = { u = u, name = name, tp = getProxy(u.tp), ad = getProxy(u.adapter), rs = getProxy(u.rs),
                  fuel = u.fuel or FUEL_NAME, rsAddr = u.rs, rsSideUsed = u.rsSide or DEFAULT_RS_SIDE }
      local rerr
      R.layoutKey = u.activeLayout and LAYOUTS[u.activeLayout] and u.activeLayout or layoutKey(u)
      u.activeLayout = R.layoutKey
      R.rate, rerr = rateFor(R.fuel, R.layoutKey)
      if not R.rate then
        log("%s：%s，略過", name, rerr)
      elseif R.tp and R.ad and R.rs then
        R.invNext, R.scram, R.replacing, R.enabled = 0, false, false, false
        list[#list + 1] = R
      else
        log("%s：元件離線 (轉運器=%s 適配器=%s 紅石=%s)，略過", name,
          tostring(R.tp ~= nil), tostring(R.ad ~= nil), tostring(R.rs ~= nil))
      end
    end
  end
  return list
end

local function allOff(list)
  for _, R in ipairs(list) do pcall(R.rs.setOutput, R.u.rsSide or DEFAULT_RS_SIDE, 0) end
end

-- ================= 設定：共用功能 =================
local function unitName(cfg, i) return cfg.units[i].name or ("反應爐" .. i) end

local function unitStatus(u)
  local miss = {}
  if not u.adapter then miss[#miss + 1] = "適配器" end
  if not u.rs then miss[#miss + 1] = "紅石端口" end
  if u.supply == nil or u.output == nil then miss[#miss + 1] = "容器面" end
  if #miss == 0 then return "已完成" end
  return "待設定：缺 " .. table.concat(miss, "、")
end

local function freeAdapters(cfg, u)
  local free = {}
  for _, addr in ipairs(listComponents("reactor_chamber")) do
    if not usedBy(cfg, "adapter", addr, u) then free[#free + 1] = addr end
  end
  return free
end

-- 自動比對：爐內冷卻單元的位置與熱量。成功回傳適配器位址；失敗回傳 nil, 原因
local function autoMatchAdapter(cfg, u)
  local tp = getProxy(u.tp)
  if not tp then return nil, "轉運器離線，無法配對" end
  local free = freeAdapters(cfg, u)
  if #free == 0 then
    return nil, "找不到可配對的適配器 (reactor_chamber)，請確認適配器已接到反應爐倉並連上電腦"
  end
  local mine = unitCells(tp, u.side)
  if not next(mine) then return nil, "這座反應爐目前沒有冷卻單元，無法自動比對" end
  local cands = {}
  for _, addr in ipairs(free) do
    local ad = getProxy(addr)
    if ad and sameCells(mine, adapterCells(ad)) then cands[#cands + 1] = addr end
  end
  if #cands == 1 then return cands[1] end
  if #cands > 1 then return nil, "有 " .. #cands .. " 個適配器的內容相同，無法自動區分" end
  return nil, "沒有適配器與這座反應爐的冷卻單元吻合"
end

-- 標記物品法 (1/2)：選一個空格並記錄各適配器目前在該格的狀態
local function markerPrepare(u, free)
  local tp = getProxy(u.tp)
  if not tp then return nil, "轉運器離線" end
  local items = readInventory(tp, u.side, SLOTS)
  local slot
  for i = SLOTS, 1, -1 do
    if not items[i].name then slot = i break end
  end
  if not slot then return nil, "這座反應爐沒有空格，請先取出任一物品再重試" end
  local cx, cy = (slot - 1) % GRID_W, math.floor((slot - 1) / GRID_W)
  local before = {}
  for _, addr in ipairs(free) do
    local ad = getProxy(addr)
    local ok, info = pcall(ad.getSlotInfo, cx, cy)
    before[addr] = ok and type(info) == "table" and info.item ~= nil
  end
  return { slot = slot, cx = cx, cy = cy, before = before }
end

-- 標記物品法 (2/2)：玩家放入冷卻單元後，看哪個適配器多出一顆
local function markerCheck(u, free, st)
  local tp = getProxy(u.tp)
  if not tp then return nil, "轉運器離線" end
  local v = tp.getStackInSlot(u.side, st.slot)
  if not (type(v) == "table" and v.name and v.name:find("Coolantcell", 1, true)) then
    return nil, "轉運器沒有在第 " .. st.slot .. " 格看到冷卻單元"
  end
  local hits = {}
  for _, addr in ipairs(free) do
    local ad = getProxy(addr)
    local ok, info = pcall(ad.getSlotInfo, st.cx, st.cy)
    if ok and type(info) == "table" and info.item ~= nil and not st.before[addr] then
      hits[#hits + 1] = addr
    end
  end
  if #hits >= 1 then return hits[1] end      -- 多個適配器同時看到 = 接在同一座反應爐上，取第一個即可
  return nil, "沒有任何適配器看到放入的冷卻單元"
end

-- 預填充：依排布把燃料棒與冷卻單元從備品箱補滿 (只換缺的 / 不對的 / 太熱的格子)
-- 回傳 成功與否, 訊息
local function prefill(u)
  local tp = getProxy(u.tp)
  if not tp then return false, "轉運器離線" end
  if u.supply == nil or u.output == nil then return false, "請先設定備品箱與回收箱" end
  if u.rs then
    local rs = getProxy(u.rs)
    if rs then pcall(rs.setOutput, u.rsSide or DEFAULT_RS_SIDE, 0) end   -- 填充時確保反應爐關閉
  end
  local items = readInventory(tp, u.side, SLOTS)
  local fuel = u.fuel or FUEL_NAME
  local rate, rerr = rateFor(fuel, layoutKey(u))
  u.activeLayout = layoutKey(u)                    -- 預填充是依新結構補齊，視為立即切換
  if not rate then return false, rerr end
  local urgent = analyze(items, fuel, rate)
  if #urgent == 0 then return true, "排布已經完整，不需要補充" end
  local R = { tp = tp, u = u, name = "預填充", fuel = fuel, rate = rate }
  local ok, why = replaceSlots(R, urgent, {}, items)
  if not ok then return false, tostring(why) end
  return true, "已補充 " .. #urgent .. " 格"
end

-- 全自動標記：反應爐裡沒有冷卻單元可比對時，自己從備品箱拿一顆放進空格，
-- 看哪個適配器看到它，然後把它放回去。回傳 適配器位址 或 nil, 原因；第三個值是「沒能放回去的格號」
local function autoMarker(cfg, u)
  local tp = getProxy(u.tp)
  if not tp then return nil, "轉運器離線" end
  local free = freeAdapters(cfg, u)
  if #free == 0 then return nil, "找不到可配對的適配器 (reactor_chamber)" end

  -- 找一顆冷卻單元當標記：優先備品箱，其次轉運器其他面的容器
  local order = {}
  if u.supply ~= nil then order[#order + 1] = u.supply end
  for sd = 0, 5 do
    if sd ~= u.side and sd ~= u.supply and (tp.getInventorySize(sd) or 0) > 0
       and tp.getInventoryName(sd) ~= "blockReactorChamber" then
      order[#order + 1] = sd
    end
  end
  local srcSide, srcSlot
  for _, sd in ipairs(order) do
    local size = tp.getInventorySize(sd) or 0
    local items = readInventory(tp, sd, size)
    for i = 1, size do
      if items[i].name == COOLANT_NAME then srcSide, srcSlot = sd, i break end
    end
    if srcSide then break end
  end
  if not srcSide then return nil, "備品箱裡找不到冷卻單元可供標記" end

  local st, err = markerPrepare(u, free)
  if not st then return nil, err end
  if moved(tp.transferItem(srcSide, u.side, 1, srcSlot, st.slot)) < 1 then
    return nil, "無法把冷卻單元放進反應爐"
  end
  os.sleep(0.3)
  local addr, why = markerCheck(u, free, st)
  -- 無論成功與否，都把冷卻單元放回去
  local back = moved(tp.transferItem(u.side, srcSide, 1, st.slot)) >= 1
  return addr, why, (not back) and st.slot or nil
end

-- 先自動比對，不行再自動標記。回傳 適配器位址 或 nil, 原因；第三個值是「沒能放回去的格號」
local function autoPairAdapter(cfg, u)
  local addr, why = autoMatchAdapter(cfg, u)
  if addr then return addr end
  local a2, w2, left = autoMarker(cfg, u)
  if a2 then return a2, nil, left end
  return nil, tostring(why) .. "；自動標記也失敗：" .. tostring(w2), left
end

-- 自動測試：對每個紅石端口 (u.rsSide 面) 輸出訊號，看哪個讓適配器回報「反應爐啟動」
local function autoTestRedstone(cfg, u)
  local ad = getProxy(u.adapter)
  if not ad then return nil, "尚未配對適配器" end
  local ok0, active0 = pcall(ad.producesEnergy)
  if not ok0 then return nil, "無法讀取適配器" end
  if active0 then return nil, "反應爐目前已經有紅石訊號，無法自動測試 (請先移除其他訊號來源)" end
  local side = u.rsSide or DEFAULT_RS_SIDE
  local found = {}
  for _, addr in ipairs(listComponents("redstone")) do
    local p = getProxy(addr)
    if p and not usedBy(cfg, "rs", addr, u) then
      pcall(p.setOutput, side, 15)
      os.sleep(0.5)
      local ok, active = pcall(ad.producesEnergy)
      pcall(p.setOutput, side, 0)
      if ok and active then found[#found + 1] = addr end
    end
  end
  os.sleep(0.2)
  if #found == 1 then return found[1] end
  if #found == 0 then return nil, "沒有任何紅石端口 (朝 " .. sideName(side) .. ") 能啟動這座反應爐" end
  return nil, "有 " .. #found .. " 個紅石端口都能啟動，無法區分"
end

local function redstoneList(cfg)
  local list, online = {}, {}
  for addr in pairs(cfg.redstones) do list[#list + 1] = addr end
  table.sort(list)
  for _, addr in ipairs(listComponents("redstone")) do online[addr] = true end
  return list, online
end

-- ================= 設定：觸控介面 =================
local SIDE_LONG = { [0] = "下 (bottom)", "上 (top)", "北 (north)", "南 (south)", "西 (west)", "東 (east)" }
local SIDE_SHORT = { [0] = "下", "上", "北", "南", "西", "東" }

-- 操作某座反應爐的設定動作 (配對 / 自動測試 / 預填充) 期間：先關閉它的紅石，並讓控制暫時不碰它
local function withBusy(u, fn, ...)
  local pr = getProxy(u.rs)
  if pr then pcall(pr.setOutput, u.rsSide or DEFAULT_RS_SIDE, 0) end
  BUSY[u] = true
  local res = table.pack(pcall(fn, ...))
  BUSY[u] = nil
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

local function setupUI(cfg, hook)
  local unicode = require("unicode")
  local gpu = component.gpu
  local mw, mh = gpu.maxResolution()
  pcall(gpu.setResolution, math.min(80, mw), math.min(25, mh))
  local W, H = gpu.getResolution()

  local COL = { bg = 0x111111, head = 0x004488, btn = 0x2d5a87, ok = 0x007733,
                warn = 0xAA6600, bad = 0xAA2222, dim = 0x888888, txt = 0xFFFFFF, hint = 0x55CCFF }
  local buttons = {}

  local function fit(s, w)
    s = tostring(s)
    while unicode.len(s) > 0 and unicode.wlen(s) > w do
      s = unicode.sub(s, 1, unicode.len(s) - 1)
    end
    return s
  end

  local function put(x, y, s, fg)
    gpu.setBackground(COL.bg)
    gpu.setForeground(fg or COL.txt)
    gpu.set(x, y, fit(s, W - x + 1))
  end

  local function button(x, y, w, h, label, bg, fn)
    gpu.setBackground(bg)
    gpu.setForeground(COL.txt)
    gpu.fill(x, y, w, h, " ")
    local lab = fit(label, w)
    gpu.set(x + math.max(0, math.floor((w - unicode.wlen(lab)) / 2)), y + math.floor(h / 2), lab)
    gpu.setBackground(COL.bg)
    buttons[#buttons + 1] = { x1 = x, y1 = y, x2 = x + w - 1, y2 = y + h - 1, fn = fn }
  end

  local function newScreen(title)
    buttons = {}
    gpu.setBackground(COL.bg)
    gpu.setForeground(COL.txt)
    gpu.fill(1, 1, W, H, " ")
    gpu.setBackground(COL.head)
    gpu.fill(1, 1, W, 1, " ")
    gpu.set(2, 1, fit(title, W - 2))
    gpu.setBackground(COL.bg)
  end

  -- 等待觸控並執行被點到的按鈕；回傳該按鈕函式的回傳值 (nil = 繼續停留在此頁)
  local function waitTouch()
    while true do
      local name, _, x, y
      if hook then
        name, _, x, y = event.pull(0.5, "touch")      -- 等待時背景控制照常運作
        pcall(hook)
      else
        name, _, x, y = event.pull("touch")
      end
      if name == "touch" then
        for i = #buttons, 1, -1 do
          local b = buttons[i]
          if x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 then return b.fn() end
        end
      end
    end
  end

  -- 反覆重畫頁面，直到某個按鈕回傳非 nil 的值
  local function loop(draw)
    while true do
      buttons = {}
      draw()
      local r = waitTouch()
      if r ~= nil then return r end
    end
  end

  local function msg(lines, title)
    loop(function()
      newScreen(title or "訊息")
      for i, l in ipairs(lines) do put(3, 2 + i, l) end
      button(W - 14, H - 2, 12, 1, "[ 確定 ]", COL.btn, function() return true end)
    end)
  end

  local function confirm(lines, title)
    return loop(function()
      newScreen(title or "確認")
      for i, l in ipairs(lines) do put(3, 2 + i, l) end
      button(3, H - 2, 12, 1, "[ 確定 ]", COL.ok, function() return true end)
      button(17, H - 2, 12, 1, "[ 取消 ]", COL.warn, function() return false end)
    end)
  end

  -- 選擇一個面，回傳 0~5；取消回傳 -1
  local function pickSide(title, current)
    return loop(function()
      newScreen(title)
      put(3, 3, "點選一個面 (目前：" .. sideName(current) .. ")")
      for s = 0, 5 do
        button(3 + (s % 3) * 25, 5 + math.floor(s / 3) * 4, 23, 3, SIDE_LONG[s],
          s == current and COL.ok or COL.btn, function() return s end)
      end
      button(3, H - 2, 12, 1, "[ 取消 ]", COL.warn, function() return -1 end)
    end)
  end

  -- 分頁工具：回傳每頁筆數與總頁數
  local function paging(count, firstY, footerY, step)
    local per = math.max(1, math.floor((footerY - firstY) / step))
    return per, math.max(1, math.ceil(count / per))
  end

  local function pagerButtons(page, pages, setPage)
    if pages > 1 then
      button(W - 14, H - 2, 5, 1, "[<]", COL.btn, function() setPage(math.max(1, page - 1)) end)
      put(W - 8, H - 2, string.format("%d/%d", page, pages), COL.dim)
      button(W - 4, H - 2, 5, 1, "[>]", COL.btn, function() setPage(math.min(pages, page + 1)) end)
    end
  end

  -- ---------- 配對適配器 ----------
  local function markerFlow(u, free)
    local st, err = markerPrepare(u, free)
    if not st then msg({ err }) return nil end
    local go = loop(function()
      newScreen("標記物品法")
      put(3, 3, string.format("請在「轉運器%s的%s面」那座反應爐的第 %d 格放入一顆冷卻單元。", short(u.tp), sideName(u.side), st.slot))
      put(3, 4, string.format("(第 %d 列第 %d 行，目前是空格。其他反應爐請不要動。)", st.cy + 1, st.cx + 1))
      button(3, H - 2, 16, 1, "[ 我放好了 ]", COL.ok, function() return true end)
      button(21, H - 2, 12, 1, "[ 取消 ]", COL.warn, function() return false end)
    end)
    if not go then return nil end
    local addr, why = markerCheck(u, free, st)
    if addr then
      u.adapter = addr
      msg({ "配對成功：適配器 " .. short(addr), "請把剛放入的冷卻單元取出來。" })
      return "done"
    end
    msg({ why })
    return nil
  end

  local function adapterPage(u, name)
    local addr, why, left = withBusy(u, autoPairAdapter, cfg, u)
    if left then
      msg({ "標記用的冷卻單元沒能放回備品箱，", "請手動取出反應爐第 " .. left .. " 格的冷卻單元。" }, "請注意")
    end
    if addr then
      u.adapter = addr
      msg({ "自動配對成功：適配器 " .. short(addr) }, "配對適配器")
      return
    end
    local note = why
    local page = 1
    loop(function()
      newScreen("配對適配器 — " .. name)
      put(3, 3, "自動比對失敗：" .. tostring(note), COL.warn)
      put(3, 5, "可改用「標記物品法」，或從下面清單手動選擇：", COL.dim)
      local free = freeAdapters(cfg, u)
      local per, pages = paging(#free, 6, H - 3, 2)
      page = clamp(page, 1, pages)
      for k = 1, per do
        local addr2 = free[(page - 1) * per + k]
        if addr2 then
          button(3, 6 + (k - 1) * 2, 40, 1, "選擇 適配器 " .. short(addr2), COL.btn, function()
            u.adapter = addr2
            return "done"
          end)
        end
      end
      if #free == 0 then put(3, 6, "(沒有可用的適配器)", COL.bad) end
      button(3, H - 2, 14, 1, "[ 重新比對 ]", COL.btn, function()
        local a, w, lf = withBusy(u, autoPairAdapter, cfg, u)
        if lf then msg({ "請手動取出反應爐第 " .. lf .. " 格的冷卻單元。" }, "請注意") end
        if a then u.adapter = a; msg({ "自動配對成功：適配器 " .. short(a) }); return "done" end
        note = w
      end)
      button(19, H - 2, 18, 1, "[ 標記物品法 ]", COL.btn, function() return withBusy(u, markerFlow, u, free) end)
      button(39, H - 2, 10, 1, "[ 返回 ]", COL.warn, function() return "back" end)
      pagerButtons(page, pages, function(p) page = p end)
    end)
  end

  -- ---------- 刪除已移除 (離線) 的紅石端口 ----------
  local function deleteRedstone(addr)
    local owner = usedBy(cfg, "rs", addr, nil)
    if owner then
      if not confirm({ "這個紅石端口目前指派給「" .. (owner.name or owner.id) .. "」。",
                       "刪除後該設定會被清空，需要重新選擇。" }, "刪除紅石端口") then return end
      if owner.rs == addr then owner.rs, owner.rsSide = nil, nil end
      if cfg.gas and cfg.gas.rs == addr then cfg.gas.rs, cfg.gas.rsSide = nil, nil end
    end
    cfg.redstones[addr] = nil
  end

  local function deleteOfflineRedstones()
    local _, online = redstoneList(cfg)
    local n = 0
    for addr in pairs(cfg.redstones) do if not online[addr] then n = n + 1 end end
    if n == 0 then msg({ "沒有離線的紅石端口。" }) return end
    if not confirm({ "將刪除 " .. n .. " 個離線 (已移除) 的紅石端口。",
                     "若有被指派使用，該設定也會一併清空。" }, "清除離線紅石端口") then return end
    for addr in pairs(cfg.redstones) do
      if not online[addr] then
        if cfg.gas and cfg.gas.rs == addr then cfg.gas.rs, cfg.gas.rsSide = nil, nil end
        for _, u in ipairs(cfg.units) do if u.rs == addr then u.rs, u.rsSide = nil, nil end end
        cfg.redstones[addr] = nil
      end
    end
  end

  -- ---------- 紅石端口 ----------
  local function redstonePage(u, name)
    local side = u.rsSide or DEFAULT_RS_SIDE
    local page = 1
    loop(function()
      newScreen("選擇紅石端口 — " .. name)
      put(3, 3, "輸出面 (預設朝下)：")
      for s = 0, 5 do
        button(23 + s * 8, 3, 7, 1, SIDE_SHORT[s], s == side and COL.ok or COL.btn, function() side = s end)
      end
      put(3, 5, "搜尋到的紅石端口 (點選即指派給這座反應爐)：", COL.dim)
      local list, online = redstoneList(cfg)
      local per, pages = paging(#list, 6, H - 3, 2)
      page = clamp(page, 1, pages)
      for k = 1, per do
        local addr = list[(page - 1) * per + k]
        if addr then
          local owner = usedBy(cfg, "rs", addr, u)
          local label = string.format("%s %s%s", short(addr), online[addr] and "" or "(離線) ",
            owner and ("— 已被 " .. (owner.name or owner.id) .. " 使用") or "")
          button(3, 6 + (k - 1) * 2, online[addr] and (W - 4) or (W - 16), 1, label, owner and COL.dim or COL.btn, function()
            u.rs, u.rsSide = addr, side
            return "done"
          end)
          if not online[addr] then
            button(W - 12, 6 + (k - 1) * 2, 10, 1, "[ 刪除 ]", COL.bad, function() deleteRedstone(addr) end)
          end
        end
      end
      if #list == 0 then put(3, 6, "(沒有搜尋到任何紅石端口)", COL.bad) end
      button(3, H - 2, 14, 1, "[ 自動測試 ]", COL.btn, function()
        u.rsSide = side
        local addr, why = withBusy(u, autoTestRedstone, cfg, u)
        if addr then
          u.rs = addr
          msg({ "自動測試成功：紅石端口 " .. short(addr), "輸出面：" .. sideName(side) })
          return "done"
        end
        msg({ "自動測試失敗：" .. tostring(why), "請改用手動點選。" })
      end)
      button(19, H - 2, 10, 1, "[ 返回 ]", COL.warn, function() return "back" end)
      button(31, H - 2, 16, 1, "[ 清除離線 ]", COL.bad, deleteOfflineRedstones)
      pagerButtons(page, pages, function(p) page = p end)
    end)
  end

  -- ---------- 選擇燃料 ----------
  local function fuelPage(u, name)
    local names = {}
    for n in pairs(FUEL_HEAT) do names[#names + 1] = n end
    table.sort(names)
    local page = 1
    loop(function()
      newScreen("選擇燃料 — " .. name)
      put(3, 3, "同一座反應爐只用一種燃料 (目前：" .. fuelLabel(u.fuel or FUEL_NAME) .. ")", COL.dim)
      local per, pages = paging(#names, 5, H - 3, 2)
      page = clamp(page, 1, pages)
      for k = 1, per do
        local n = names[(page - 1) * per + k]
        if n then
          local rate, why = rateFor(n, u.layout)
          local label = string.format("%s  (發熱 %s)%s", fuelLabel(n), tostring(FUEL_HEAT[n]), rate and "" or "  不可用：冷卻不足")
          button(3, 5 + (k - 1) * 2, W - 4, 1, label,
            (u.fuel or FUEL_NAME) == n and COL.ok or (rate and COL.btn or COL.dim), function()
              if not rate then msg({ why, "目前的冷卻排布撐不住這種燃料。" }) return end
              u.fuel = n
              return "done"
            end)
        end
      end
      button(3, H - 2, 12, 1, "[ 返回 ]", COL.warn, function() return "back" end)
      pagerButtons(page, pages, function(p) page = p end)
    end)
  end

  -- ---------- 電量設定 (啟動 / 結束電量，50~80%) ----------
  local function powerPage()
    local function adjust(key, delta)
      local pw = powerCfg(cfg)
      local v = clamp(pw[key] + delta, POWER_MIN, POWER_MAX)
      if key == "nukeOn" then v = math.min(v, pw.nukeOff - 1)
      elseif key == "nukeOff" then v = math.max(v, pw.nukeOn + 1)
      elseif key == "gasOn" then v = math.min(v, pw.gasOff - 1)
      elseif key == "gasOff" then v = math.max(v, pw.gasOn + 1) end
      pw[key] = v
      cfg.power = pw
      saveCfg(cfg)
    end
    loop(function()
      newScreen("電量設定 (LSC)")
      put(3, 3, "範圍 50~80%。啟動值必須小於結束值；介於兩者之間時維持原狀態。", COL.dim)
      local pw = powerCfg(cfg)
      local rows = {
        { "nukeOn", "核電 啟動電量 (低於此值運轉)" }, { "nukeOff", "核電 結束電量 (高於此值停止)" },
        { "gasOn", "燃氣 啟動電量 (低於此值啟動)" }, { "gasOff", "燃氣 結束電量 (高於此值關閉)" },
      }
      for k, r in ipairs(rows) do
        local y = 3 + k * 2
        put(3, y, r[2])
        button(44, y, 6, 1, "[-5]", COL.btn, function() adjust(r[1], -5) end)
        put(52, y, string.format("%3d%%", pw[r[1]]), COL.ok)
        button(58, y, 6, 1, "[+5]", COL.btn, function() adjust(r[1], 5) end)
      end
      button(3, H - 2, 12, 1, "[ 返回 ]", COL.warn, function() return "back" end)
    end)
  end

  -- ---------- 燃氣渦輪 / LSC ----------
  local function gasPage()
    local g = cfg.gas
    local side = g.rsSide or sides.west
    local page, testOn = 1, false
    local function setTest(on)
      local pr = getProxy(g.rs)
      if pr then pcall(pr.setOutput, g.rsSide or side, on and 15 or 0) end
      testOn = on
      LSC.gasTest = on or nil                        -- 測試期間電量控制不去改燃氣輸出
    end
    loop(function()
      newScreen("燃氣渦輪 / LSC 設定")
      local hasLsc = component.isAvailable("gt_machine")
      put(3, 3, hasLsc and "LSC (gt_machine)：已偵測到" or "LSC (gt_machine)：未偵測到，電量控制不會作用",
        hasLsc and COL.ok or COL.bad)
      local pw = powerCfg(cfg)
      put(3, 4, string.format("核電：<%d%% 運轉、>%d%% 停止    燃氣：<%d%% 啟動並播放磁帶、>%d%% 關閉",
        pw.nukeOn, pw.nukeOff, pw.gasOn, pw.gasOff), COL.dim)
      button(W - 18, 6, 16, 1, "[ 電量設定 ]", COL.btn, function() powerPage() end)
      put(3, 6, "燃氣紅石：" .. (g.rs and (short(g.rs) .. " 的 " .. sideName(g.rsSide) .. " 面") or "(未選擇)"))
      put(3, 8, "輸出面：")
      for sd = 0, 5 do
        button(13 + sd * 8, 8, 7, 1, SIDE_SHORT[sd], sd == side and COL.ok or COL.btn, function() side = sd end)
      end
      put(3, 10, "搜尋到的紅石端口 (點選即指派給燃氣渦輪)：", COL.dim)
      local list, online = redstoneList(cfg)
      local per, pages = paging(#list, 11, H - 3, 2)
      page = clamp(page, 1, pages)
      for k = 1, per do
        local addr = list[(page - 1) * per + k]
        if addr then
          local owner = usedBy(cfg, "rs", addr, g)
          local label = string.format("%s %s%s", short(addr), online[addr] and "" or "(離線) ",
            owner and ("— 已被 " .. (owner.name or owner.id) .. " 使用") or "")
          button(3, 11 + (k - 1) * 2, online[addr] and (W - 4) or (W - 16), 1, label, owner and COL.dim or COL.btn, function()
            if testOn then setTest(false) end
            g.rs, g.rsSide = addr, side
          end)
          if not online[addr] then
            button(W - 12, 11 + (k - 1) * 2, 10, 1, "[ 刪除 ]", COL.bad, function() deleteRedstone(addr) end)
          end
        end
      end
      button(3, H - 2, 14, 1, testOn and "[ 關閉輸出 ]" or "[ 開啟輸出 ]", testOn and COL.bad or COL.btn, function()
        if not g.rs then msg({ "請先選擇紅石端口。" }) return end
        g.rsSide = side
        setTest(not testOn)
      end)
      button(19, H - 2, 14, 1, "[ 清除設定 ]", COL.warn, function()
        if testOn then setTest(false) end
        g.rs, g.rsSide = nil, nil
      end)
      button(35, H - 2, 10, 1, "[ 返回 ]", COL.warn, function() return "back" end)
      button(47, H - 2, 16, 1, "[ 清除離線 ]", COL.bad, deleteOfflineRedstones)
      pagerButtons(page, pages, function(p) page = p end)
    end)
    if testOn then setTest(false) end
  end

  -- ---------- 選擇結構 ----------
  local function layoutPage(u, name)
    loop(function()
      newScreen("選擇結構 — " .. name)
      put(3, 3, "每座反應爐可選不同的排布。沒列在結構裡的格子程式不會去動。", COL.dim)
      if u.activeLayout and u.activeLayout ~= layoutKey(u) then
        put(3, 8, "目前使用中：" .. LAYOUTS[u.activeLayout].label .. "；將於下個循環 (燃料耗盡換料時) 切換。", COL.warn)
      else
        put(3, 8, "目前使用中的結構：" .. LAYOUTS[layoutKey(u)].label, COL.dim)
      end
      local cur = layoutKey(u)
      for k, key in ipairs(LAYOUT_ORDER) do
        button(3, 4 + (k - 1) * 2, 50, 1, LAYOUTS[key].label, key == cur and COL.ok or COL.btn, function()
          local rate, why = rateFor(u.fuel or FUEL_NAME, key)
          if not rate then msg({ why, "請先改用別種燃料，或選別的結構。" }) return end
          if not u.activeLayout then u.activeLayout = layoutKey(u) end   -- 記住目前使用中的結構
          u.layout = key
        end)
      end
      -- 預覽目前選的結構：C 冷卻單元、F 燃料棒、. 不使用
      local L = LAYOUTS[cur]
      put(3, 9, "預覽 (你選的結構) (C=冷卻單元  F=燃料棒  .=不使用)：", COL.dim)
      for y = 0, 5 do
        local row = {}
        for x = 0, GRID_W - 1 do
          local sl = y * GRID_W + x + 1
          row[#row + 1] = L.share[sl] and "C" or (L.fuel[sl] and "F" or ".")
        end
        put(5, 10 + y, table.concat(row, " "), COL.txt)
      end
      local cools = 0
      for _ in pairs(L.share) do cools = cools + 1 end
      local fuels = 0
      for _ in pairs(L.fuel) do fuels = fuels + 1 end
      put(26, 10, string.format("冷卻單元 %d 格、燃料棒 %d 格", cools, fuels), COL.txt)
      put(26, 11, "選擇後不會立刻更動：這個循環照舊運轉，", COL.dim)
      put(26, 12, "燃料耗盡停機時才會換成新結構並清出多餘格子。", COL.dim)
      button(3, H - 2, 12, 1, "[ 返回 ]", COL.warn, function() return "back" end)
    end)
  end

  -- ---------- 單座反應爐 ----------
  local function unitPage(i)
    local u = cfg.units[i]
    local testOn = false
    local function setTest(on)
      local p = getProxy(u.rs)
      if p then pcall(p.setOutput, u.rsSide or DEFAULT_RS_SIDE, on and 15 or 0) end
      testOn = on
      BUSY[u] = on or nil                            -- 測試期間控制不去改這座爐的紅石
    end
    loop(function()
      local name = unitName(cfg, i)
      newScreen(string.format("%s — 轉運器 %s 的 %s 面", name, short(u.tp), sideName(u.side)))
      local done = unitStatus(u) == "已完成"
      put(3, 3, "狀態：" .. unitStatus(u), done and COL.ok or COL.warn)

      local function row(y, label, value, btnLabel, fn)
        put(3, y, label, COL.dim)
        put(16, y, value)
        button(W - 17, y, 14, 1, btnLabel, COL.btn, fn)
      end
      row(5, "適配器：", u.adapter and short(u.adapter) or "(未配對)", "[ 配對 ]", function()
        adapterPage(u, name)
      end)
      row(7, "紅石端口：", u.rs and (short(u.rs) .. " 的 " .. sideName(u.rsSide) .. " 面") or "(未選擇)", "[ 選擇 ]", function()
        redstonePage(u, name)
      end)
      row(9, "備品箱：", u.supply ~= nil and (sideName(u.supply) .. " 面") or "(未設定)", "[ 變更 ]", function()
        local s = pickSide("備品箱 (放新燃料棒與新冷卻單元) 在轉運器的哪一面？", u.supply)
        if s >= 0 then u.supply = s end
      end)
      row(11, "回收箱：", u.output ~= nil and (sideName(u.output) .. " 面") or "(未設定)", "[ 變更 ]", function()
        local s = pickSide("回收箱 (放換下來的舊物) 在轉運器的哪一面？", u.output)
        if s >= 0 then u.output = s end
      end)
      put(3, 13, "備品箱與回收箱是同一個容器 (例如 ME 介面)？", COL.dim)
      button(W - 17, 13, 14, 1, "[ 設為相同 ]", COL.btn, function()
        if u.supply ~= nil then u.output = u.supply
        elseif u.output ~= nil then u.supply = u.output end
      end)
      row(19, "燃料：", fuelLabel(u.fuel or FUEL_NAME), "[ 變更 ]", function() fuelPage(u, name) end)
      row(21, "結構：", LAYOUTS[layoutKey(u)].label, "[ 變更 ]", function() layoutPage(u, name) end)
      put(3, 15, "測試紅石輸出 (確認反應爐有啟動)：", COL.dim)
      button(W - 17, 15, 14, 1, testOn and "[ 關閉輸出 ]" or "[ 開啟輸出 ]", testOn and COL.bad or COL.btn, function()
        if not u.rs then msg({ "請先選擇紅石端口。" }) return end
        if not getProxy(u.rs) then msg({ "這個紅石端口目前離線。" }) return end
        setTest(not testOn)
      end)
      put(3, 17, "依排布從備品箱預填充燃料棒與冷卻單元 (只補缺的)：", COL.dim)
      button(W - 17, 17, 14, 1, "[ 預填充 ]", COL.btn, function()
        if u.supply == nil or u.output == nil then msg({ "請先設定備品箱與回收箱。" }) return end
        if not confirm({ "將依排布補滿這座反應爐的燃料棒與冷卻單元。",
                         "會先把反應爐的紅石輸出關閉。", "備品箱需要足夠的新燃料棒與新冷卻單元。" }, "預填充") then return end
        if testOn then setTest(false) end
        local ok, info = withBusy(u, prefill, u)
        msg({ (ok and "完成：" or "失敗：") .. info }, "預填充")
      end)
      button(3, H - 2, 12, 1, "[ 返回 ]", COL.warn, function() return "back" end)
    end)
    if testOn then setTest(false) end
  end

  -- ---------- 主頁 ----------
  local page = 1
  return loop(function()
    newScreen("反應爐設定")
    put(3, 3, "點選反應爐進行設定。", COL.dim)
    local logOn = cfg.statusLog ~= false
    button(W - 26, 3, 24, 1, logOn and "[ 60秒狀態記錄：開 ]" or "[ 60秒狀態記錄：關 ]", logOn and COL.ok or COL.dim, function()
      cfg.statusLog = not logOn
      saveCfg(cfg)
    end)
    local per, pages = paging(#cfg.units + 1, 4, H - 3, 2)       -- 第 1 項固定是燃氣渦輪 / 電量
    page = clamp(page, 1, pages)
    if #cfg.units == 0 then put(3, 5 + 2, "(尚未搜尋到任何接了六倉反應爐的轉運器，請確認接線後按「重新搜尋」)", COL.bad) end
    for k = 1, per do
      local idx = (page - 1) * per + k
      local y = 4 + (k - 1) * 2
      if idx == 1 then
        local g = cfg.gas or {}
        local pw = powerCfg(cfg)
        local label = string.format("燃氣渦輪 / 電量  %s  核電<%d%% 燃氣<%d%%",
          g.rs and ("紅石 " .. short(g.rs) .. " 的 " .. sideName(g.rsSide) .. " 面") or "紅石未設定", pw.nukeOn, pw.gasOn)
        button(3, y, W - 4, 1, label, g.rs and COL.ok or COL.warn, function()
          gasPage()
          saveCfg(cfg)
        end)
      else
        local i = idx - 1
        local u = cfg.units[i]
        if u then
          local label = string.format("%s  轉運器%s的%s面  %s", unitName(cfg, i), short(u.tp), sideName(u.side), unitStatus(u))
          button(3, y, W - 4, 1, label, unitStatus(u) == "已完成" and COL.ok or COL.warn, function()
            unitPage(i)
            saveCfg(cfg)
          end)
        end
      end
    end
    button(3, H - 2, 14, 1, "[ 重新搜尋 ]", COL.btn, function()
      local n = discover(cfg)
      saveCfg(cfg)
      msg({ "搜尋完成，新增 " .. n .. " 個項目。" })
    end)
    button(19, H - 2, 16, 1, "[ 儲存並離開 ]", COL.ok, function()
      saveCfg(cfg)
      return "save"
    end)
    button(37, H - 2, 16, 1, "[ 不儲存離開 ]", COL.bad, function()
      if confirm({ "確定要離開嗎？這次的變更不會儲存。" }) then return "quit" end
    end)
    pagerButtons(page, pages, function(p) page = p end)
  end)
end

-- ================= 控制畫面 =================
local function app(openSetup)
  local cfg = loadCfg()
  if discover(cfg) > 0 then
    saveCfg(cfg)
    log("發現新的轉運器 / 紅石端口，已預存；請按 [ 設定 ] 完成設定")
  end
  local gui = component.isAvailable("gpu") and component.isAvailable("screen")
  GUI = gui
  local list = buildRuntime(cfg)
  local running, needClear, lastSig, detail = true, true, nil, false

  -- ---------- LSC 電量控制 / 燃氣渦輪 / 磁帶 ----------
  local TP = {}                                      -- 磁帶狀態
  local function absSeek(tape, pos) tape.seek(pos - tape.getPosition()) end
  local function normName(str) return (tostring(str):lower():gsub("[%s_%-]+", "")) end
  local function loadTracks(tape, label)
    local pos = tape.getPosition()
    absSeek(tape, 0)
    local block = tape.read(8192) or ""
    absSeek(tape, pos)
    if block:sub(1, 4) == "TPIX" then
      local len = tonumber(block:sub(5, 9))
      local t = len and serialization.unserialize(block:sub(10, 9 + len))
      if type(t) == "table" and #t > 0 then return t end
    end
    return { { name = (label ~= "" and label or "(未命名)"), start = 0, len = tape.getSize() } }
  end
  local function tapeTick(want)                       -- 沒有磁帶機 / 磁帶 / 曲目時什麼都不做
    pcall(function()
      if not component.isAvailable("tape_drive") then return end
      local tape = component.tape_drive
      local okR, ready = pcall(tape.isReady)
      if not (okR and ready) then TP.tracks, TP.track, TP.playing = nil, nil, false return end
      local label = tape.getLabel() or ""
      if not TP.tracks or TP.label ~= label then
        TP.label, TP.tracks, TP.track, TP.playing = label, loadTracks(tape, label), nil, false
      end
      if not TP.track then
        for _, t in ipairs(TP.tracks) do
          if normName(t.name) == normName(TRACK_NAME) then TP.track = t break end
        end
      end
      if not want and TP.onceReq then              -- 手動播放一次：播到結尾就停
        if not TP.track then TP.onceReq = nil return end
        if not TP.playing then
          tape.stop()
          absSeek(tape, TP.track.start)
          tape.play()
          TP.playing = true
        elseif tape.getPosition() >= TP.track.start + TP.track.len - 2048 then
          tape.stop()
          TP.playing, TP.onceReq = false, nil
        end
        return
      end
      if want then
        TP.onceReq = nil
        if not TP.track then return end
        if not TP.playing then
          tape.stop()
          absSeek(tape, TP.track.start)
          tape.play()
          TP.playing = true
        elseif tape.getPosition() >= TP.track.start + TP.track.len - 2048 then
          absSeek(tape, TP.track.start)              -- 單曲循環
        end
      elseif TP.playing then
        tape.stop()
        TP.playing = false
      end
    end)
  end

  -- 主畫面「播放」按鈕：播放一次 INMU KING；播放中再按一次停止
  local function playOnce()
    if TP.onceReq or (TP.playing and not LSC.gasOn) then
      TP.onceReq = nil
      tapeTick(LSC.gasOn)                            -- 沒有燃氣在跑 -> 會停止播放
      log("已停止播放")
      return
    end
    TP.onceReq = true
    tapeTick(LSC.gasOn)
    if not TP.playing and not LSC.gasOn then
      TP.onceReq = nil
      log("無法播放：找不到磁帶機 / 磁帶，或磁帶上沒有「%s」", TRACK_NAME)
    elseif LSC.gasOn then
      log("燃氣渦輪運轉中，已經在循環播放 %s", TRACK_NAME)
    else
      log("播放一次：%s", TRACK_NAME)
    end
  end

  local function readLsc()
    if not component.isAvailable("gt_machine") then return nil, false end
    local ok, lines = pcall(function() return component.gt_machine.getSensorInformation() end)
    if ok and type(lines) == "table" then
      for _, line in ipairs(lines) do
        if tostring(line):find("used_capacity", 1, true) then
          return tonumber(tostring(line):match("used_capacity[^%d]*([%d%.]+)%%")), true
        end
      end
    end
    return nil, true
  end

  local function setGas(on)
    local g = cfg.gas
    if g and g.rs then
      local pr = getProxy(g.rs)
      if pr then pcall(pr.setOutput, g.rsSide or sides.west, on and 15 or 0) end
    end
  end

  local lastPower = 0
  local function powerTick(now)
    if now - lastPower < 1 then return end
    lastPower = now
    local pct, hasLsc = readLsc()
    LSC.has = hasLsc
    if not hasLsc then
      LSC.pct, LSC.nukeOk = nil, true               -- 沒有 LSC：核電不受限制，燃氣關閉
      LSC.gasOn = false
    elseif pct then
      LSC.pct = pct
      local prevNuke, prevGas = LSC.nukeOk, LSC.gasOn
      local pw = powerCfg(cfg)
      if pct < pw.nukeOn then LSC.nukeOk = true elseif pct > pw.nukeOff then LSC.nukeOk = false end
      if pct < pw.gasOn then LSC.gasOn = true elseif pct > pw.gasOff then LSC.gasOn = false end
      if prevNuke ~= LSC.nukeOk then log("電量 %.1f%%：核電%s", pct, LSC.nukeOk and "允許運轉" or "暫停 (電量足夠)") end
      if prevGas ~= LSC.gasOn then log("電量 %.1f%%：燃氣渦輪%s", pct, LSC.gasOn and "啟動" or "關閉") end
    end
    if not LSC.gasTest then setGas(LSC.gasOn) end
    tapeTick(LSC.gasOn)
  end

  local gpu, unicode, W, H
  local COL = { bg = 0x111111, head = 0x004488, btn = 0x2d5a87, ok = 0x007733, warn = 0xAA6600,
                bad = 0xAA2222, dim = 0x888888, txt = 0xFFFFFF }
  local buttons = {}
  if gui then
    unicode = require("unicode")
    gpu = component.gpu
    local mw, mh = gpu.maxResolution()
    pcall(gpu.setResolution, math.min(80, mw), math.min(25, mh))
    W, H = gpu.getResolution()
  end

  local function fit(str, w)
    str = tostring(str)
    while unicode.len(str) > 0 and unicode.wlen(str) > w do str = unicode.sub(str, 1, unicode.len(str) - 1) end
    return str
  end
  local function put(x, y, str, fg, w)
    gpu.setBackground(COL.bg)
    gpu.setForeground(fg or COL.txt)
    local t = fit(str, w or (W - x + 1))
    gpu.set(x, y, t .. string.rep(" ", math.max(0, (w or (W - x + 1)) - unicode.wlen(t))))
  end
  local function button(x, y, w, label, bg, fn)
    gpu.setBackground(bg)
    gpu.setForeground(COL.txt)
    gpu.fill(x, y, w, 1, " ")
    local lab = fit(label, w)
    gpu.set(x + math.max(0, math.floor((w - unicode.wlen(lab)) / 2)), y, lab)
    gpu.setBackground(COL.bg)
    buttons[#buttons + 1] = { x1 = x, y1 = y, x2 = x + w - 1, y2 = y, fn = fn }
  end

  local function startAll() for _, R in ipairs(list) do if not R.enabled then R.enabled, R.invNext = true, 0; log("%s：啟動", R.name) end end end
  local function stopAll() for _, R in ipairs(list) do if R.enabled then R.enabled = false; log("%s：停止", R.name) end end; allOff(list) end
  local function unlock()
    for _, R in ipairs(list) do
      if R.scram then R.scram, R.invNext = false, 0; log("%s：已解除過熱鎖定", R.name) end
    end
  end

  local lastDiscover, lastStatus = computer.uptime(), computer.uptime()

  -- 效能統計：每輪 (控制 + 畫面) 的實際耗時、近 1 秒的忙碌比例、記憶體
  local perf = { busy = 0, since = computer.uptime(), last = 0, winMax = 0, max = 0, pct = 0 }
  local function perfNote(t0)
    local t1 = computer.uptime()
    local d = t1 - t0
    perf.busy, perf.last = perf.busy + d, d
    perf.winMax, perf.max = math.max(perf.winMax, d), math.max(perf.max, d)
    if t1 - perf.since >= 1 then
      perf.pct = perf.busy / (t1 - perf.since) * 100
      perf.busy, perf.since, perf.winMax = 0, t1, 0
    end
  end
  local function perfText()
    local okF, free = pcall(computer.freeMemory)
    local okT, total = pcall(computer.totalMemory)
    local mem = (okF and okT and type(free) == "number" and type(total) == "number")
      and string.format("記憶體 %.0f/%.0fK", (total - free) / 1024, total / 1024) or "記憶體 --"
    return string.format("每輪 %.0fms (最長 %.0fms)  忙碌 %.0f%%  %s", perf.last * 1000, perf.max * 1000, perf.pct, mem)
  end

  -- 控制的一輪：電量 / 各反應爐 / 搜尋新元件。主迴圈與設定介面等待時都會呼叫。回傳下次最晚要處理的時間
  local function tickControl()
    local now = computer.uptime()
    local soonest = now + 1
    pcall(powerTick, now)
    for _, R in ipairs(list) do
      local okStep, errStep = pcall(step, R, now)
      if not okStep then
        setOut(R, false)
        R.invNext = now + RETRY_WAIT
        log("%s：發生錯誤，已關閉紅石：%s", R.name, tostring(errStep))
      end
      soonest = math.min(soonest, R.invNext)
      if R.cfgDirty then R.cfgDirty = nil; pcall(saveCfg, cfg) end   -- 結構切換後記住「使用中」的結構
    end
    if now - lastDiscover >= DISCOVER_EVERY then
      lastDiscover = now
      if discover(cfg) > 0 then
        saveCfg(cfg)
        log("發現新的轉運器 / 紅石端口，已預存；請按 [ 設定 ] 完成設定")
      end
    end
    if now - lastStatus >= 60 then
      lastStatus = now
      if cfg.statusLog == false then
        -- 已在設定中關閉 60 秒狀態記錄
      else
      for _, R in ipairs(list) do log("%s：%s，熱度 %.1f%%", R.name, R.state or "?", R.heatPct or 0) end
      log("效能：%s", perfText())
      end
    end
    return soonest
  end

  -- 設定介面：控制不停止。離開後依 unit id 還原各反應爐的啟動 / 鎖定狀態
  local function enterSetup()
    local keep, old = {}, list
    for _, R in ipairs(list) do keep[R.u.id] = { enabled = R.enabled, scram = R.scram } end
    local ok, r = pcall(setupUI, cfg, function() tickControl() end)
    for k in pairs(BUSY) do BUSY[k] = nil end
    LSC.gasTest = nil
    if not ok or r ~= "save" then cfg = loadCfg() end
    if not ok and tostring(r):find("interrupted") then running = false end
    list = buildRuntime(cfg)
    for _, R in ipairs(list) do
      local k = keep[R.u.id]
      if k then R.enabled, R.scram = k.enabled, k.scram end
    end
    for _, o in ipairs(old) do                      -- 設定改了紅石端口 / 面的話，舊的輸出要關掉
      local still = false
      for _, R in ipairs(list) do
        if R.u.rs == o.rsAddr and (R.u.rsSide or DEFAULT_RS_SIDE) == o.rsSideUsed then still = true end
      end
      if not still then pcall(o.rs.setOutput, o.rsSideUsed, 0) end
    end
    setGas(LSC.gasOn)
    needClear, lastSig = true, nil
  end

  local function draw()
    local rows = {}
    for _, R in ipairs(list) do
      rows[#rows + 1] = string.format("%s|%s|%.1f|%s|%.0f", R.name, R.state or "?", R.heatPct or -1, tostring(R.enabled),
        (R.info and R.info.fuelPct) or -1)
      if detail then rows[#rows + 1] = string.format("%s|%s|%s", tostring(R.eu), R.info and string.format("%.0f/%.0f", R.info.fuelPct or -1, R.info.maxCool) or "-", R.info and R.info.eta and math.floor(R.info.eta - (computer.uptime() - (R.info.t or 0))) or "-") .. tostring(R.layoutKey ~= layoutKey(R.u)) end
    end
    local sig = table.concat(rows, ";") .. "#" .. #LOGS .. "#" .. #cfg.units .. tostring(detail)
      .. perfText() .. tostring(TP.playing) .. string.format("|%s|%s|%s|%s", tostring(LSC.has), LSC.pct and string.format("%.1f", LSC.pct) or "-", tostring(LSC.nukeOk), tostring(LSC.gasOn))
    if sig == lastSig and not needClear then return end
    lastSig = sig
    buttons = {}
    if needClear then
      gpu.setBackground(COL.bg); gpu.setForeground(COL.txt)
      gpu.fill(1, 1, W, H, " ")
      needClear = false
    end
    gpu.setBackground(COL.head)
    gpu.fill(1, 1, W, 1, " ")
    gpu.set(2, 1, fit("GTNH 反應爐控制  " .. perfText(), W - 2))
    gpu.setBackground(COL.bg)

    do
      local txt, fg
      if not LSC.has then txt, fg = "LSC：未偵測到 (gt_machine)，核電不受電量限制", COL.dim
      else
        txt = string.format("LSC %s   核電：%s   燃氣：%s%s", LSC.pct and string.format("%.1f%%", LSC.pct) or "--",
          LSC.nukeOk and "允許運轉" or "暫停",
          cfg.gas and cfg.gas.rs and (LSC.gasOn and "開" or "關") or "未設定",
          (LSC.gasOn and TP.playing) and "  ♪" or "")
        fg = COL.hint or COL.txt
      end
      put(3, 2, txt, fg, W - 3)
    end
    for k = 1, 8 do
      local R = list[k]
      local y = 3 + (k - 1) * 2
      if R then
        local pct = R.heatPct
        local state = R.state or "?"
        local fg = COL.txt
        if R.scram then fg = COL.bad elseif R.replacing then fg = COL.warn elseif not R.enabled then fg = COL.dim end
        if detail then
          local info = R.info
          local eta = info and info.eta and (info.eta - (computer.uptime() - (info.t or 0)))
          local function fmtEta(e)
            if not e then return "--" end
            e = math.max(0, e)
            if e >= 60 then return string.format("%.0f分%02.0f秒", math.floor(e / 60), math.floor(e % 60)) end
            return string.format("%.0f秒", e)
          end
          put(5, y + 1, string.format("熱度 %s   輸出 %s EU/t   最熱冷卻 %s   預計換料 %s",
            pct and string.format("%.1f%%", pct) or "--",
            R.eu and string.format("%.0f", R.eu) or "--",
            info and string.format("%.0f%%", info.maxCool) or "--", fmtEta(eta))
            .. (R.layoutKey ~= layoutKey(R.u) and "  [結構待切換]" or ""), COL.dim, W - 5)
        else
          put(5, y + 1, "", COL.dim, W - 5)
        end
        put(3, y, R.name, COL.txt, 14)
        put(18, y, state, fg, 34)
        local prog = R.info and R.info.fuelPct
        put(53, y, prog and string.format("進度 %3.0f%%", prog) or "進度  --", COL.txt, 14)
        if R.scram then
          button(W - 12, y, 10, "[ 鎖定 ]", COL.bad, function() end)
        elseif R.enabled then
          button(W - 12, y, 10, "[ 停止 ]", COL.bad, function() R.enabled = false; log("%s：停止", R.name) end)
        else
          button(W - 12, y, 10, "[ 啟動 ]", COL.ok, function() R.enabled, R.invNext = true, 0; log("%s：啟動", R.name) end)
        end
      else
        put(3, y, "", COL.txt, W - 2)
        put(W - 12, y, "", COL.txt, 12)
      end
    end
    local notReady = #cfg.units - #list
    if #list == 0 then put(3, 3, "沒有可運轉的反應爐，請按 [ 設定 ] 完成配對。", COL.warn, W - 3)
    elseif notReady > 0 then put(3, 19, notReady .. " 座反應爐尚未設定完成或元件離線，請按 [ 設定 ]。", COL.warn, W - 3)
    else put(3, 19, "", COL.txt, W - 3) end
    for k = 1, 3 do
      put(2, 19 + k, LOGS[#LOGS - 3 + k] or "", COL.dim, W - 1)
    end
    button(2, H, 12, "[ 全部啟動 ]", COL.ok, startAll)
    button(15, H, 12, "[ 全部停止 ]", COL.bad, stopAll)
    button(28, H, 12, "[ 解除鎖定 ]", COL.btn, unlock)
    button(41, H, 8, "[ 設定 ]", COL.btn, enterSetup)
    button(50, H, 8, "[ 離開 ]", COL.warn, function() running = false end)
    button(68, H, 10, TP.playing and "[ 停止播放 ]" or "[ 播放 ]", TP.playing and COL.bad or COL.ok, playOnce)
    button(59, H, 8, detail and "[ 簡易 ]" or "[ 詳細 ]", COL.btn, function() detail = not detail; needClear = true end)
  end

  local ok, err = pcall(function()
    allOff(list)
    log("啟動：%d 座反應爐 (全部停止)，冷卻=%s", #list, COOLANT_NAME)
    if gui and openSetup then enterSetup() end
    while running do
      local t0 = computer.uptime()
      local soonest = tickControl()
      if gui then draw() end
      perfNote(t0)

      local wait = clamp(soonest - computer.uptime(), 0.1, 1)
      local name, _, a, b = event.pull(wait)         -- Ctrl+Alt+C 會在這裡丟出 interrupted
      if name == "touch" and gui then
        for i = #buttons, 1, -1 do
          local btn = buttons[i]
          if a >= btn.x1 and a <= btn.x2 and b >= btn.y1 and b <= btn.y2 then
            btn.fn()
            lastSig = nil
            break
          end
        end
      elseif name == "key_down" then
        if a == 114 then unlock()                   -- r
        elseif a == 115 then startAll()             -- s
        elseif a == 120 then stopAll() end          -- x
      end
    end
  end)
  allOff(list)                                      -- 無論正常結束或出錯，都先關閉所有反應爐
  pcall(setGas, false)
  pcall(tapeTick, false)
  GUI = false
  if gui then pcall(function() require("term").clear() end) end
  if not ok and not tostring(err):find("interrupted") then
    io.stderr:write("程式錯誤，已關閉所有反應爐：" .. tostring(err) .. "\n")
  else
    print("已停止，所有反應爐紅石已關閉。")
  end
end

-- ---------- 進入點 ----------
local args = { ... }
app(args[1] == "setup")
