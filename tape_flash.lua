--------------------------------------------------------------------------------
-- tape_flash.lua —— 小硬碟專用：從 GitHub 分段下載歌曲並燒錄進磁帶
--
-- 安裝（只要這一個檔案）：
--   wget -f https://raw.githubusercontent.com/des45678642-oss/GTNHOC/refs/heads/claude/adoring-newton-kq2zdm/tape_flash.lua tape_flash.lua
--
-- 用法：
--   tape_flash <歌曲資料夾> [--new] [--replace] [--base=網址]
--   例：tape_flash INMU_KING
--   --replace：磁帶上已有同名歌曲時先移除舊的再燒錄
--
-- 歌曲被切成 64KB 的小段放在倉庫的 songs/<資料夾>/ 裡。這支程式一次只下載
-- 一段、寫進磁帶、立刻刪掉，所以硬碟只需要 64KB 空閒空間。
--
-- 磁帶格式和 tape.lua 相同（開頭 8192 位元組是歌曲索引），寫完可以直接用
-- tape.lua play 播放。重複執行不會破壞磁帶：索引在全部寫完後才更新，
-- 中途失敗再執行一次就會從該首的起點重寫。
--------------------------------------------------------------------------------

local component     = require("component")
local filesystem    = require("filesystem")
local serialization = require("serialization")
local shell         = require("shell")

local BASE = "https://raw.githubusercontent.com/des45678642-oss/GTNHOC/refs/heads/claude/adoring-newton-kq2zdm/songs"

local INDEX_RESERVE = 8192
local INDEX_MAGIC   = "TPIX"
local CHUNK         = 8192
local RETRIES       = 3

local CWD      = (shell.getWorkingDirectory():gsub("//+", "/"))
local TMP_PATH = CWD .. "/.tape_flash.tmp"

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

local function writeIndex(tape, tracks)
  local text = serialization.serialize(tracks)
  if #text > INDEX_RESERVE - #INDEX_MAGIC - 5 then error("歌太多，索引放不下。") end
  tape.stop()
  absSeek(tape, 0)
  tape.write(INDEX_MAGIC .. string.format("%05d", #text) .. text)
end

-- 下載到 TMP_PATH；expectSize 有給就檢查大小，失敗自動重試
local function fetch(url, expectSize)
  local lastErr
  for attempt = 1, RETRIES do
    filesystem.remove(TMP_PATH)
    shell.execute("wget -fq " .. url .. " " .. TMP_PATH)
    local size = filesystem.exists(TMP_PATH) and filesystem.size(TMP_PATH) or 0
    if size > 0 and (not expectSize or size == expectSize) then return true end
    lastErr = string.format("第 %d 次下載失敗（大小 %d，預期 %s）",
      attempt, size, tostring(expectSize or "任意"))
    print("  " .. lastErr)
  end
  return false, lastErr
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

local function fmtTime(bytes)
  local s = math.floor(bytes / 4096)
  return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function main(...)
  local args, opts = shell.parse(...)
  local song = args[1]
  if not song then
    print("用法：tape_flash <歌曲資料夾> [--new] [--replace] [--base=網址]")
    print("例：tape_flash INMU_KING")
    return
  end

  if CWD:find(" ") then
    error("目前目錄有空格：" .. CWD .. "，請換目錄（wget 以空格切參數）。")
  end
  if not component.isAvailable("internet") then error("沒偵測到網路卡（Internet Card）。") end
  if not component.isAvailable("tape_drive") then error("沒偵測到磁帶機（tape_drive）。") end
  local tape = component.tape_drive
  if not tape.isReady() then error("磁帶機裡沒有磁帶。") end

  local base = BASE
  if opts.base and opts.base ~= true then base = (opts.base:gsub("/+$", "")) end
  local songUrl = base .. "/" .. song

  print("下載歌曲清單：" .. song)
  local ok, err = fetch(songUrl .. "/manifest.lua")
  if not ok then error("抓不到清單：" .. tostring(err)) end
  local chunk, loadErr = loadfile(TMP_PATH)
  if not chunk then error("清單格式錯誤：" .. tostring(loadErr)) end
  local manifest = chunk()
  filesystem.remove(TMP_PATH)

  local tracks = (not opts.new and readIndex(tape)) or {}
  for i, t in ipairs(tracks) do
    if t.name == manifest.name then
      if not opts.replace then
        error("磁帶上已經有「" .. manifest.name .. "」。要覆蓋請加 --replace，整捲重寫請加 --new。")
      end
      print("移除舊的「" .. manifest.name .. "」…")
      removeTrack(tape, tracks, i)
      break
    end
  end
  local last = tracks[#tracks]
  local start = last and (last.start + last.len) or INDEX_RESERVE

  if start + manifest.total > tape.getSize() then
    error(string.format("磁帶放不下：剩餘 %s，歌曲需要 %s。",
      fmtTime(tape.getSize() - start), fmtTime(manifest.total)))
  end

  print(string.format("開始燒錄「%s」：%d 段，%s", manifest.name, #manifest.parts, fmtTime(manifest.total)))
  tape.stop()

  local pos = start
  for i, part in ipairs(manifest.parts) do
    local fname, size = part[1], part[2]
    print(string.format("[%d/%d] %s  %d%%", i, #manifest.parts, fname,
      math.floor((pos - start) / manifest.total * 100)))

    local got, ferr = fetch(songUrl .. "/" .. fname, size)
    if not got then error("下載 " .. fname .. " 失敗：" .. tostring(ferr)) end

    local f = assert(io.open(TMP_PATH, "rb"))
    absSeek(tape, pos)
    while true do
      local data = f:read(CHUNK)
      if not data then break end
      tape.write(data)
    end
    f:close()
    filesystem.remove(TMP_PATH)
    pos = pos + size
  end

  tracks[#tracks + 1] = { name = manifest.name, start = start, len = manifest.total }
  writeIndex(tape, tracks)

  local label = tape.getLabel()
  if not label or label == "" then tape.setLabel(manifest.name) end
  absSeek(tape, 0)

  print(string.format("完成！「%s」是磁帶上的第 %d 首，剩餘 %s。",
    manifest.name, #tracks, fmtTime(tape.getSize() - pos)))
  print("播放請用 tape.lua play。")
end

local ok, err = pcall(main, ...)
filesystem.remove(TMP_PATH)
if not ok then
  io.stderr:write("\n[tape_flash 出錯] " .. tostring(err) .. "\n")
  return false
end
