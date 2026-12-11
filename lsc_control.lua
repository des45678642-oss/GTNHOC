--------------------------------------------------------------------------------
-- lsc_control.lua —— LSC 電量控制 + 磁帶點唱機（前台只顯示播放器）
--   啟動時先詢問紅石輸出方向（預設 west）
--   used_capacity < ON_BELOW  -> 紅石輸出 + 自動播放 TRACK_NAME（單曲循環）
--   used_capacity > OFF_ABOVE -> 紅石關閉 + 停止播放
-- 自動播放前會先記住播放器狀態（曲目、位置、播放/暫停/停止、模式），
-- 電量恢復、停止輸出時還原。
-- 沒有磁帶 / 沒有該曲目 / 沒有磁帶機時，電量控制照常，不顯示任何錯誤。
-- 磁帶目錄格式同 tape.lua：開頭 "TPIX" + 5 位數長度 + serialization 表
--------------------------------------------------------------------------------
local component     = require("component")
local computer      = require("computer")
local event         = require("event")
local keyboard      = require("keyboard")
local serialization = require("serialization")
local sides         = require("sides")
local term          = require("term")
local unicode       = require("unicode")

local ON_BELOW   = 60
local OFF_ABOVE  = 80
local TRACK_NAME = "INMU KING"
local DEFAULT_SIDE = "top"

local INDEX_RESERVE = 8192
local INDEX_MAGIC   = "TPIX"
local BYTES_PER_SEC = 4096
local TAIL          = 2048

--------------------------------------------------------------------------------
-- 啟動前詢問紅石方向
--------------------------------------------------------------------------------
local SIDE_NAMES = { "top", "bottom", "north", "south", "west", "east" }

local function askSide()
  io.write(string.format("紅石輸出方向 (%s) [%s]：",
    table.concat(SIDE_NAMES, "/"), DEFAULT_SIDE))
  local ans = (io.read() or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if ans == "" then ans = DEFAULT_SIDE end
  local s = sides[ans]
  if type(s) ~= "number" then
    print("無法辨識，使用 " .. DEFAULT_SIDE)
    ans, s = DEFAULT_SIDE, sides[DEFAULT_SIDE]
  end
  return s, ans
end

local OUT_SIDE = askSide()
math.randomseed(math.floor(computer.uptime() * 1000) + os.time())

--------------------------------------------------------------------------------
-- LSC / 紅石
--------------------------------------------------------------------------------
local gt = component.gt_machine
local rs = component.redstone

local function getUsedPercent()
  for _, line in ipairs(gt.getSensorInformation()) do
    if line:find("used_capacity", 1, true) then
      return tonumber(line:match("used_capacity[^%d]*([%d%.]+)%%"))
    end
  end
end

--------------------------------------------------------------------------------
-- 磁帶工具
--------------------------------------------------------------------------------
local function getTape()
  if component.isAvailable("tape_drive") then return component.tape_drive end
end

local function absSeek(tape, pos)
  tape.seek(pos - tape.getPosition())
end

local function readIndex(tape)
  local pos = tape.getPosition()
  absSeek(tape, 0)
  local block = tape.read(INDEX_RESERVE) or ""
  absSeek(tape, pos)
  if block:sub(1, #INDEX_MAGIC) ~= INDEX_MAGIC then return nil end
  local len = tonumber(block:sub(#INDEX_MAGIC + 1, #INDEX_MAGIC + 5))
  if not len then return nil end
  local t = serialization.unserialize(block:sub(#INDEX_MAGIC + 6, #INDEX_MAGIC + 5 + len))
  return type(t) == "table" and t or nil
end

local function fmtTime(bytes)
  local s = math.floor(bytes / BYTES_PER_SEC)
  return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function norm(s)
  return (tostring(s):lower():gsub("[%s_%-]+", ""))
end

local function pad(s, w)
  while unicode.wlen(s) > w do s = unicode.sub(s, 1, -2) end
  return s .. string.rep(" ", w - unicode.wlen(s))
end

local function loadTracks(tape, label)
  local tracks = readIndex(tape)
  if tracks and #tracks > 0 then return tracks end
  return { { name = (label ~= "" and label or "(未命名)"), start = 0, len = tape.getSize() } }
end

--------------------------------------------------------------------------------
-- 點唱機（含 LSC 自動控制）
--------------------------------------------------------------------------------
local function run()
  local gpu = component.gpu
  local tape = getTape()

  local MODES = { "循環全部", "單曲循環", "播完即停", "隨機播放" }
  local tracks, label = {}, ""
  local cur, sel, scroll = nil, 1, 0
  local mode, state, ready = 1, "stopped", false
  local lscOn = false
  local saved = nil    -- 自動播放前的播放器狀態
  local lastLsc = 0
  local bag = {}       -- 洗牌式隨機：這一輪還沒播過的曲目

  local LIST_TOP = 6

  local function playTrack(i)
    cur, sel = i, i
    for k = #bag, 1, -1 do          -- 手動或任何方式播過的，這一輪不再重複
      if bag[k] == i then table.remove(bag, k) end
    end
    tape.stop()
    absSeek(tape, tracks[i].start)
    tape.play()
    state = "playing"
  end

  local function advance()
    if mode == 2 then
      playTrack(cur)
    elseif mode == 4 then
      local n = #tracks
      if #bag == 0 then
        for k = 1, n do bag[k] = k end
        for k = n, 2, -1 do            -- Fisher-Yates 洗牌
          local j = math.random(k)
          bag[k], bag[j] = bag[j], bag[k]
        end
        if n > 1 and bag[#bag] == cur then   -- 下一首（取尾端）不要和剛播完的相同
          bag[#bag], bag[1] = bag[1], bag[#bag]
        end
      end
      playTrack(table.remove(bag))
    elseif cur < #tracks then
      playTrack(cur + 1)
    elseif mode == 1 then
      playTrack(1)
    else
      tape.stop()
      state, cur = "stopped", nil
    end
  end

  -- LSC 開啟時自動播放指定曲目；找不到就什麼都不做
  local function autoPlay()
    if not (tape and ready) then return end
    for i, t in ipairs(tracks) do
      if norm(t.name) == norm(TRACK_NAME) then
        if not saved then
          saved = { state = state, cur = cur, sel = sel, mode = mode,
                    pos = tape.getPosition() }
        end
        mode = 2
        playTrack(i)
        return
      end
    end
  end

  -- 還原自動播放前的播放器狀態
  local function autoStop()
    if not (tape and ready and saved) then saved = nil return end
    local s = saved
    saved = nil
    tape.stop()
    mode, sel = s.mode, s.sel
    if s.state == "playing" and s.cur then
      cur, state = s.cur, "playing"
      absSeek(tape, s.pos)
      tape.play()
    elseif s.state == "paused" and s.cur then
      cur, state = s.cur, "paused"
      absSeek(tape, s.pos)
    else
      cur, state = nil, "stopped"
    end
  end

  local function refresh()
    if not tape then tape = getTape() end
    if not tape then ready = false return end
    local ok, isReady = pcall(tape.isReady)
    if not (ok and isReady) then
      ready, state, cur, tracks, label = false, "stopped", nil, {}, ""
      return
    end
    local l = tape.getLabel() or ""
    if not ready or l ~= label then
      ready, label = true, l
      tracks = loadTracks(tape, label)
      sel, scroll, cur, state = 1, 0, nil, "stopped"
      saved, bag = nil, {}
      if lscOn then autoPlay() end
    elseif state == "playing" and cur then
      local t = tracks[cur]
      if tape.getPosition() >= t.start + t.len - TAIL then advance() end
    end
  end

  -- 每秒檢查一次電量
  local function lscTick()
    local now = computer.uptime()
    if now - lastLsc < 1 then return end
    lastLsc = now
    local pct = getUsedPercent()
    if not pct then return end
    if not lscOn and pct < ON_BELOW then
      lscOn = true
      rs.setOutput(OUT_SIDE, 15)
      pcall(autoPlay)
    elseif lscOn and pct > OFF_ABOVE then
      lscOn = false
      rs.setOutput(OUT_SIDE, 0)
      pcall(autoStop)
    end
  end

  local function put(x, y, text, fg, bg, w)
    gpu.setForeground(fg or 0xFFFFFF)
    gpu.setBackground(bg or 0x000000)
    gpu.set(x, y, pad(text, w))
  end

  local function draw()
    local W, H = gpu.getResolution()
    put(1, 1, " 磁帶點唱機" .. (ready and ("  [" .. label .. "]") or ""), 0x000000, 0x66CCFF, W)

    if not ready then
      put(1, 3, " 請放入磁帶…", 0xFFFF66, 0x000000, W)
      for y = 4, H - 1 do put(1, y, "", 0xFFFFFF, 0x000000, W) end
    else
      local t = cur and tracks[cur]
      local icon = state == "playing" and "> " or (state == "paused" and "|| " or "[] ")
      put(1, 2, " " .. icon .. (t and t.name or "(停止)"), 0x66FF66, 0x000000, W)

      local pos, len = 0, t and t.len or 1
      if t then pos = math.max(0, math.min(len, tape.getPosition() - t.start)) end
      local barW = math.max(10, W - 18)
      local filled = math.floor(pos / len * barW)
      put(1, 3, " [" .. string.rep("=", filled) .. string.rep("-", barW - filled) .. "] "
        .. fmtTime(pos) .. "/" .. fmtTime(len), 0xFFFFFF, 0x000000, W)

      put(1, 4, " 模式：" .. MODES[mode], 0xAAAAAA, 0x000000, W)
      put(1, 5, string.rep("-", W), 0x555555, 0x000000, W)

      local listH = H - LIST_TOP - 1
      if sel <= scroll then scroll = sel - 1 end
      if sel > scroll + listH then scroll = sel - listH end
      for row = 1, listH do
        local i = scroll + row
        local y = LIST_TOP + row - 1
        local tr = tracks[i]
        if tr then
          local line = string.format(" %s%2d. %s", i == cur and ">" or " ", i, tr.name)
          local tm = fmtTime(tr.len) .. " "
          local text = pad(line, W - #tm) .. tm
          if i == sel then
            put(1, y, text, 0x000000, 0xFFFFFF, W)
          else
            put(1, y, text, i == cur and 0x66FF66 or 0xFFFFFF, 0x000000, W)
          end
        else
          put(1, y, "", 0xFFFFFF, 0x000000, W)
        end
      end
    end

    put(1, H, " ↑↓選曲 Enter播放 空白暫停 N下首 P上首 ←→快轉 L模式 R重讀 Q離開",
      0x000000, 0x888888, W)
  end

  local function handleKey(code)
    local k = keyboard.keys
    if not ready then return end
    if code == k.up then
      sel = math.max(1, sel - 1)
    elseif code == k.down then
      sel = math.min(#tracks, sel + 1)
    elseif code == k.enter then
      playTrack(sel)
    elseif code == k.space then
      if state == "playing" then
        tape.stop(); state = "paused"
      elseif state == "paused" then
        tape.play(); state = "playing"
      else
        playTrack(sel)
      end
    elseif code == k.n then
      playTrack(((cur or sel) % #tracks) + 1)
    elseif code == k.p then
      playTrack(((cur or sel) - 2) % #tracks + 1)
    elseif code == k.l then
      mode = mode % #MODES + 1
      bag = {}
    elseif code == k.r then
      tracks = loadTracks(tape, label)
      if sel > #tracks then sel = #tracks end
      bag = {}
    elseif (code == k.left or code == k.right) and cur then
      local t = tracks[cur]
      local target = tape.getPosition() + (code == k.right and 1 or -1) * 5 * BYTES_PER_SEC
      target = math.max(t.start, math.min(t.start + t.len - TAIL - 1, target))
      absSeek(tape, target)
    end
  end

  local function loop()
    while true do
      pcall(lscTick)
      pcall(refresh)
      pcall(draw)
      local name, _, a, b = event.pull(0.2)
      if name == "key_down" then
        if b == keyboard.keys.q then return end
        pcall(handleKey, b)
      elseif name == "touch" and ready then
        local i = scroll + (b - LIST_TOP + 1)
        if b >= LIST_TOP and tracks[i] then pcall(playTrack, i) end
      end
    end
  end

  term.clear()
  term.setCursorBlink(false)
  local ok, err = pcall(loop)
  if tape then pcall(tape.stop) end
  if lscOn then rs.setOutput(OUT_SIDE, 0) end
  gpu.setForeground(0xFFFFFF)
  gpu.setBackground(0x000000)
  term.clear()
  term.setCursorBlink(true)
  if not ok and not tostring(err):find("interrupted") then error(err, 0) end
end

run()
