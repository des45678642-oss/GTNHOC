--------------------------------------------------------------------------------
-- tape.lua —— 磁帶機：多首歌寫入 + 點唱機 UI
--
-- 用法：
--   tape write
--       搜尋 /home/dfpwm（--dir= 可改）列出 .dfpwm，選編號後寫入；
--       曲名用中文檔名，空白磁帶的標籤也用第一首的檔名
--   tape write <檔案.dfpwm> [--name=曲名] [--label=磁帶名] [--new]
--       把一首歌接在磁帶最後面（--new 表示清掉索引，從頭開始寫）
--   tape write ... --replace
--       磁帶上已有同名歌曲時，移除舊的再寫入（不加會報錯）
--   tape remove [編號或曲名]
--       移除一首歌，後面的歌會往前搬移（不需要硬碟空間）
--   tape play
--       開啟點唱機介面
--
-- 每捲磁帶的歌曲索引（曲名、起點、長度）存在磁帶開頭（保留 8192 位元組，歌從其後開始），
-- 不佔電腦硬碟，換電腦也能直接播放。
--------------------------------------------------------------------------------

local component     = require("component")
local event         = require("event")
local filesystem    = require("filesystem")
local keyboard      = require("keyboard")
local serialization = require("serialization")
local shell         = require("shell")
local term          = require("term")
local unicode       = require("unicode")

local INDEX_RESERVE = 8192          -- 磁帶開頭保留給歌曲索引的位元組數
local INDEX_MAGIC   = "TPIX"
local BYTES_PER_SEC = 4096          -- 983040 位元組 = 4 分鐘
local CHUNK         = 8192
local TAIL          = 2048          -- 距離歌曲結尾這麼多位元組就換下一首

--------------------------------------------------------------------------------
-- 共用
--------------------------------------------------------------------------------
local function getTape()
  if not component.isAvailable("tape_drive") then
    error("沒偵測到磁帶機（tape_drive）。")
  end
  return component.tape_drive
end

-- 磁帶的 seek 是相對移動，這裡包成絕對位置
local function absSeek(tape, pos)
  tape.seek(pos - tape.getPosition())
end

-- 歌曲索引存在磁帶開頭，不佔電腦硬碟。沒有索引時回傳 nil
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

local function writeIndex(tape, tracks)
  local text = serialization.serialize(tracks)
  if #text > INDEX_RESERVE - #INDEX_MAGIC - 5 then
    error("歌太多，索引放不下。")
  end
  tape.stop()
  absSeek(tape, 0)
  tape.write(INDEX_MAGIC .. string.format("%05d", #text) .. text)
end

local function fmtTime(bytes)
  local s = math.floor(bytes / BYTES_PER_SEC)
  return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

-- 移除第 i 首：把後面的歌往前搬（一次只讀 8KB，不需要硬碟），再更新索引
local function removeTrack(tape, tracks, i)
  local gone = tracks[i]
  local from = gone.start + gone.len
  local last = tracks[#tracks]
  local endPos = last.start + last.len
  tape.stop()
  local pos = from
  while pos < endPos do
    local n = math.min(CHUNK, endPos - pos)
    absSeek(tape, pos)
    local data = tape.read(n)
    if not data or #data ~= n then error("讀取磁帶失敗，位置 " .. pos) end
    absSeek(tape, gone.start + (pos - from))
    tape.write(data)
    pos = pos + n
  end
  for j = i + 1, #tracks do tracks[j].start = tracks[j].start - gone.len end
  table.remove(tracks, i)
  writeIndex(tape, tracks)
end

--------------------------------------------------------------------------------
-- 寫入
--------------------------------------------------------------------------------
local function write(path, opts)
  local tape = getTape()
  if not tape.isReady() then error("磁帶機裡沒有磁帶。") end

  local f = assert(io.open(path, "rb"))
  local size = f:seek("end")
  f:seek("set", 0)

  local name = opts.name
  if not name or name == true then
    name = (path:match("([^/]+)$") or path):gsub("%.[^.]*$", "")
  end

  local label = opts.label
  if not label or label == true then
    label = tape.getLabel()
    if not label or label == "" then label = name end   -- 空白磁帶：用檔名當標籤
  end

  local tracks = (not opts.new and readIndex(tape)) or {}
  for i, t in ipairs(tracks) do
    if t.name == name then
      if not opts.replace then
        f:close()
        error("磁帶上已經有「" .. name .. "」。要覆蓋請加 --replace。")
      end
      removeTrack(tape, tracks, i)
      break
    end
  end
  local last = tracks[#tracks]
  local start = last and (last.start + last.len) or INDEX_RESERVE

  if start + size > tape.getSize() then
    f:close()
    error(string.format("放不下：還剩 %d 位元組，檔案要 %d 位元組。",
      tape.getSize() - start, size))
  end

  tape.stop()
  tape.setLabel(label)
  absSeek(tape, start)

  local total = 0
  while true do
    local chunk = f:read(CHUNK)
    if not chunk then break end
    tape.write(chunk)               -- 傳字串會連續寫入並自動往後移
    total = total + #chunk
  end
  f:close()

  tracks[#tracks + 1] = { name = name, start = start, len = total }
  writeIndex(tape, tracks)

  print(string.format("已寫入「%s」（第 %d 首，%s）到磁帶「%s」，剩餘 %s。",
    name, #tracks, fmtTime(total), label, fmtTime(tape.getSize() - start - total)))
  absSeek(tape, 0)
end

--------------------------------------------------------------------------------
-- 互動選檔寫入：搜尋資料夾、列出、選擇後寫入
--------------------------------------------------------------------------------
local DFPWM_DIR = "/home/dfpwm"

local function scanDir(dir)
  local files = {}
  if not filesystem.isDirectory(dir) then error("找不到資料夾：" .. dir) end
  for name in filesystem.list(dir) do
    if name:lower():match("%.dfpwm$") then files[#files + 1] = name end
  end
  table.sort(files)
  return files
end

-- 解析「1 3 5」「1-3」「all」
local function parseSelection(text, max)
  text = text:lower():gsub("^%s+", ""):gsub("%s+$", "")
  local picked = {}
  if text == "all" or text == "a" then
    for i = 1, max do picked[#picked + 1] = i end
    return picked
  end
  for tok in text:gmatch("[^%s,]+") do
    local a, b = tok:match("^(%d+)-(%d+)$")
    if a then
      for i = tonumber(a), tonumber(b) do
        if i >= 1 and i <= max then picked[#picked + 1] = i end
      end
    elseif tonumber(tok) and tonumber(tok) >= 1 and tonumber(tok) <= max then
      picked[#picked + 1] = tonumber(tok)
    end
  end
  return picked
end

local function pickAndWrite(opts)
  local dir = (opts.dir and opts.dir ~= true) and opts.dir or DFPWM_DIR
  dir = dir:gsub("/+$", "")
  local files = scanDir(dir)
  if #files == 0 then print(dir .. " 裡沒有 .dfpwm 檔。") return end

  local tape = getTape()
  if not tape.isReady() then error("磁帶機裡沒有磁帶。") end

  print("在 " .. dir .. " 找到 " .. #files .. " 個檔案：")
  for i, name in ipairs(files) do
    local size = filesystem.size(dir .. "/" .. name)
    print(string.format("%3d. %s  (%s)", i, name, fmtTime(size)))
  end
  io.write("選擇要寫入的編號（例如 1 3 5、1-3、all；直接 Enter 取消）：")
  local picked = parseSelection(io.read() or "", #files)
  if #picked == 0 then print("已取消。") return end

  -- 磁帶上已有索引時，問要接在後面還是重寫
  local startNew = opts.new
  local existing = readIndex(tape)
  if existing and #existing > 0 and not startNew then
    io.write(string.format("磁帶「%s」已有 %d 首歌，[A]接在後面 / [N]清掉重寫？（預設 A）：",
      tape.getLabel() or "", #existing))
    startNew = (io.read() or ""):lower():sub(1, 1) == "n"
  end

  -- 容量檢查：算出剩餘空間，放不下的先挑出來
  local used = INDEX_RESERVE
  if existing and #existing > 0 and not startNew then
    local last = existing[#existing]
    used = last.start + last.len
  end
  local free = tape.getSize() - used
  local fit, total = {}, 0
  for _, i in ipairs(picked) do
    local size = filesystem.size(dir .. "/" .. files[i])
    if total + size <= free then
      fit[#fit + 1] = i
      total = total + size
    else
      print(string.format("放不下：%s（%s），剩餘空間不足。", files[i], fmtTime(size)))
    end
  end
  print(string.format("磁帶剩餘 %s，選了 %d 首，放得下 %d 首（共 %s）。",
    fmtTime(free), #picked, #fit, fmtTime(total)))
  if #fit == 0 then print("一首都放不下，已取消。") return end
  if #fit < #picked then
    io.write("只寫入放得下的這幾首嗎？[y/N]：")
    if (io.read() or ""):lower():sub(1, 1) ~= "y" then print("已取消。") return end
  end
  picked = fit

  for n, i in ipairs(picked) do
    write(dir .. "/" .. files[i], {
      label = opts.label,
      new = startNew and n == 1,    -- 只有第一首清索引，後面的接著寫
      replace = opts.replace,
    })
  end
end

--------------------------------------------------------------------------------
-- 移除一首歌
--------------------------------------------------------------------------------
local function remove(which)
  local tape = getTape()
  if not tape.isReady() then error("磁帶機裡沒有磁帶。") end
  local tracks = readIndex(tape)
  if not tracks or #tracks == 0 then print("磁帶上沒有歌曲索引。") return end

  if not which then
    for i, t in ipairs(tracks) do
      print(string.format("%3d. %s  (%s)", i, t.name, fmtTime(t.len)))
    end
    io.write("要移除哪一首？（編號，Enter 取消）：")
    which = io.read()
    if not which or which == "" then print("已取消。") return end
  end

  local i = tonumber(which)
  if not i then
    for j, t in ipairs(tracks) do
      if t.name == which then i = j end
    end
  end
  if not i or not tracks[i] then error("找不到：" .. tostring(which)) end

  local name = tracks[i].name
  io.write(string.format("確定移除「%s」？後面的歌會往前搬移。[y/N]：", name))
  if (io.read() or ""):lower():sub(1, 1) ~= "y" then print("已取消。") return end

  removeTrack(tape, tracks, i)
  local last = tracks[#tracks]
  local used = last and (last.start + last.len) or INDEX_RESERVE
  print(string.format("已移除「%s」，磁帶剩餘 %s。", name, fmtTime(tape.getSize() - used)))
end

--------------------------------------------------------------------------------
-- 點唱機 UI
--------------------------------------------------------------------------------
local function pad(s, w)
  while unicode.wlen(s) > w do s = unicode.sub(s, 1, -2) end
  return s .. string.rep(" ", w - unicode.wlen(s))
end

local function loadTracks(tape, label)
  local tracks = readIndex(tape)
  if tracks and #tracks > 0 then return tracks end
  -- 沒有索引的磁帶：整捲當成一首
  return { { name = (label ~= "" and label or "(未命名)"), start = 0, len = tape.getSize() } }
end

local function play()
  local tape = getTape()
  local gpu = component.gpu

  local MODES = { "循環全部", "單曲循環", "播完即停" }
  local tracks, label = {}, ""
  local cur, sel, scroll = nil, 1, 0
  local mode, state, ready = 1, "stopped", false   -- state: playing / paused / stopped

  local LIST_TOP = 6

  local function playTrack(i)
    cur, sel = i, i
    tape.stop()
    absSeek(tape, tracks[i].start)
    tape.play()
    state = "playing"
  end

  local function advance()
    if mode == 2 then
      playTrack(cur)
    elseif cur < #tracks then
      playTrack(cur + 1)
    elseif mode == 1 then
      playTrack(1)
    else
      tape.stop()
      state, cur = "stopped", nil
    end
  end

  local function reload()
    tracks = loadTracks(tape, label)
    if sel > #tracks then sel = #tracks end
  end

  -- 偵測插拔磁帶、自動換歌
  local function refresh()
    local ok, isReady = pcall(tape.isReady)
    if not (ok and isReady) then
      ready, state, cur, tracks, label = false, "stopped", nil, {}, ""
      return
    end
    local l = tape.getLabel() or ""
    if not ready or l ~= label then
      ready, label = true, l
      reload()
      sel, scroll = 1, 0
      playTrack(1)
    elseif state == "playing" and cur then
      local t = tracks[cur]
      if tape.getPosition() >= t.start + t.len - TAIL then advance() end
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
    elseif code == k.r then
      reload()
    elseif (code == k.left or code == k.right) and cur then
      local t = tracks[cur]
      local target = tape.getPosition() + (code == k.right and 1 or -1) * 5 * BYTES_PER_SEC
      target = math.max(t.start, math.min(t.start + t.len - TAIL - 1, target))
      absSeek(tape, target)
    end
  end

  local function loop()
    while true do
      refresh()
      draw()
      local name, _, a, b = event.pull(0.2)
      if name == "key_down" then
        if b == keyboard.keys.q then return end
        handleKey(b)
      elseif name == "touch" and ready then
        local i = scroll + (b - LIST_TOP + 1)
        if b >= LIST_TOP and tracks[i] then playTrack(i) end
      end
    end
  end

  term.clear()
  term.setCursorBlink(false)
  local ok, err = pcall(loop)
  pcall(tape.stop)
  gpu.setForeground(0xFFFFFF)
  gpu.setBackground(0x000000)
  term.clear()
  term.setCursorBlink(true)
  if not ok and not tostring(err):find("interrupted") then error(err, 0) end
end

--------------------------------------------------------------------------------
local args, opts = shell.parse(...)
local cmd = args[1]
if cmd == "write" and args[2] then
  write(args[2], opts)
elseif cmd == "write" then
  pickAndWrite(opts)
elseif cmd == "remove" then
  remove(args[2])
elseif cmd == "play" then
  play()
else
  print("用法：")
  print("  tape write                       搜尋 " .. DFPWM_DIR .. " 並選擇後寫入（--dir=資料夾）")
  print("  tape write <檔案.dfpwm> [--name=曲名] [--label=磁帶名] [--new]")
  print("  tape write ... --replace         同名的歌覆蓋舊的")
  print("  tape remove [編號或曲名]         移除一首歌")
  print("  tape play")
end
