--------------------------------------------------------------------------------
-- lsc_control.lua —— LSC 電量控制 + 開啟時播放磁帶曲目
--   used_capacity < ON_BELOW  -> 紅石輸出 + 播放 TRACK_NAME
--   used_capacity > OFF_ABOVE -> 紅石關閉 + 停止
-- 磁帶目錄格式同 tape.lua：開頭 "TPIX" + 5 位數長度 + serialization 表
--------------------------------------------------------------------------------
local component     = require("component")
local sides         = require("sides")
local serialization = require("serialization")

local gt   = component.gt_machine
local rs   = component.redstone
local tape = component.tape_drive

local ON_BELOW   = 60
local OFF_ABOVE  = 80
local OUT_SIDE   = sides.west
local TRACK_NAME = "INMU KING"
local LOOP       = true       -- 播完是否重播
local VOLUME     = 1.0

local INDEX_RESERVE = 8192
local INDEX_MAGIC   = "TPIX"
local TAIL          = 2048    -- 距離曲尾這麼多位元組就視為播完

--------------------------------------------------------------------------------
-- 磁帶
--------------------------------------------------------------------------------
local function absSeek(pos)
  tape.seek(pos - tape.getPosition())
end

local function readIndex()
  local pos = tape.getPosition()
  absSeek(0)
  local block = tape.read(INDEX_RESERVE) or ""
  absSeek(pos)
  if block:sub(1, #INDEX_MAGIC) ~= INDEX_MAGIC then return nil end
  local len = tonumber(block:sub(#INDEX_MAGIC + 1, #INDEX_MAGIC + 5))
  if not len then return nil end
  local t = serialization.unserialize(block:sub(#INDEX_MAGIC + 6, #INDEX_MAGIC + 5 + len))
  return type(t) == "table" and t or nil
end

local function norm(s)
  return (tostring(s):lower():gsub("[%s_%-]+", ""))
end

local track  -- { name, start, len }

local function findTrack()
  if not tape.isReady() then return nil end
  local tracks = readIndex()
  if not tracks then return nil end
  for _, t in ipairs(tracks) do
    if norm(t.name) == norm(TRACK_NAME) then return t end
  end
  return nil
end

local function startMusic()
  track = findTrack()
  if not track then
    print("找不到磁帶或曲目: " .. TRACK_NAME)
    return
  end
  tape.stop()
  pcall(tape.setVolume, VOLUME)
  absSeek(track.start)
  tape.play()
end

local function stopMusic()
  if tape.isReady() then tape.stop() end
  track = nil
end

local function musicTick()
  if not track or not tape.isReady() then return end
  if tape.getPosition() >= track.start + track.len - TAIL then
    if LOOP then
      tape.stop()
      absSeek(track.start)
      tape.play()
    else
      tape.stop()
      track = nil
    end
  elseif tape.getState() == "STOPPED" then
    tape.play()   -- 被意外停止時接著播
  end
end

--------------------------------------------------------------------------------
-- LSC
--------------------------------------------------------------------------------
local function getUsedPercent()
  for _, line in ipairs(gt.getSensorInformation()) do
    if line:find("used_capacity", 1, true) then
      return tonumber(line:match("used_capacity[^%d]*([%d%.]+)%%"))
    end
  end
end

--------------------------------------------------------------------------------
local on = false
rs.setOutput(OUT_SIDE, 0)
if tape.isReady() then tape.stop() end

while true do
  local pct = getUsedPercent()
  if pct then
    if not on and pct < ON_BELOW then
      on = true
      rs.setOutput(OUT_SIDE, 15)
      startMusic()
    elseif on and pct > OFF_ABOVE then
      on = false
      rs.setOutput(OUT_SIDE, 0)
      stopMusic()
    end
    if on then musicTick() end
    print(string.format("used: %.2f%%  redstone: %s  music: %s",
      pct, on and "ON" or "OFF", track and "playing" or "-"))
  else
    print("讀不到 used_capacity")
  end
  os.sleep(1)
end
