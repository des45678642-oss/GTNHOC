--------------------------------------------------------------------------------
-- hv_charge.lua —— 自动充电：babyChest -> GT 充电机 -> chest
-- 转置器需同时贴着 tile.babyChest、gt_blockmachines、tile.chest
--------------------------------------------------------------------------------
local component = require("component")
local sides     = require("sides")
local tp        = component.transposer

local MAX_CHARGE = 1600000   -- HV 电池容量
local INTERVAL   = 1         -- 轮询秒数

local function findSide(keyword)
    for s = 0, 5 do
        local name = tp.getInventoryName(s)
        if name and name:find(keyword, 1, true) then return s end
    end
end

local function findSideAny(...)
    for _, k in ipairs({ ... }) do
        local s = findSide(k)
        if s then return s end
    end
end

local SRC  = findSide("tile.babyChest")
local MACH = findSideAny("gt_blockmachines", "gt.blockmachines")
local DST  = findSide("tile.chest")

assert(SRC,  "找不到 tile.babyChest")
assert(MACH, "找不到 gt_blockmachines")
assert(DST,  "找不到 tile.chest")

local function isFull(stack)
    return (stack.charge or 0) >= MAX_CHARGE
end

local function needsCharge(stack)
    return stack.charge ~= nil and stack.charge < MAX_CHARGE
end

local function step()
    -- 1. 充电机内已充满 -> 输出箱
    local n = tp.getInventorySize(MACH) or 0
    for slot = 1, n do
        local st = tp.getStackInSlot(MACH, slot)
        if st and isFull(st) then
            tp.transferItem(MACH, DST, st.size or 1, slot)
        end
    end

    -- 2. 输入箱：未满 -> 充电机；已满 -> 输出箱
    n = tp.getInventorySize(SRC) or 0
    for slot = 1, n do
        local st = tp.getStackInSlot(SRC, slot)
        if st then
            if needsCharge(st) then
                tp.transferItem(SRC, MACH, 1, slot)
            elseif isFull(st) then
                tp.transferItem(SRC, DST, st.size or 1, slot)
            end
        end
    end
end

print("运行中，Ctrl+C 停止")
while true do
    local ok, err = pcall(step)
    if not ok then print("错误: " .. tostring(err)) end
    os.sleep(INTERVAL)
end
