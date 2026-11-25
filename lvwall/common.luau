--!nonstrict
-- Shared helpers for lvwall's service, panel and widget (each runs in its own VM).

local M = {}

local HOME = noctalia.getenv("HOME") or "/tmp"
local CACHE = (noctalia.getenv("XDG_CACHE_HOME") or (HOME .. "/.cache")) .. "/lvwall"
local RUNTIME = noctalia.getenv("XDG_RUNTIME_DIR") or ("/tmp/lvwall-" .. (noctalia.getenv("USER") or "user"))

M.HOME = HOME
M.POSTERS = CACHE .. "/posters" -- full-resolution first frames (Noctalia animates to these)
M.THUMBS = CACHE .. "/thumbs"   -- small previews for the picker
M.STILLS = CACHE .. "/stills"   -- exact frames captured when a video is frozen
M.RUN = RUNTIME .. "/lvwall"
M.SOCK = M.RUN .. "/mpv.sock"

M.VIDEO_EXTENSIONS = { mp4 = true, webm = true, mkv = true, mov = true, m4v = true, gif = true }
M.IMAGE_EXTENSIONS = { png = true, jpg = true, jpeg = true, webp = true, bmp = true, avif = true, jxl = true }

function M.shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.extensionOf(path)
  local ext = tostring(path):match("%.([%w]+)$")
  return ext and ext:lower() or ""
end

function M.isVideo(path) return M.VIDEO_EXTENSIONS[M.extensionOf(path)] == true end
function M.isImage(path) return M.IMAGE_EXTENSIONS[M.extensionOf(path)] == true end

function M.basename(path)
  return (tostring(path):match("([^/]+)$")) or tostring(path)
end

function M.stem(path)
  return (M.basename(path):gsub("%.[%w]+$", ""))
end

-- FNV-1a (32 bit) of the full path, so cache names stay short and unique.
local function fnv1a(s)
  local h = 2166136261
  for i = 1, #s do
    h = bit32.bxor(h, string.byte(s, i))
    -- h * 16777619 mod 2^32, split so it stays exact in a double.
    h = (bit32.lshift(h, 24) + h * 403) % 4294967296
  end
  return string.format("%08x", h)
end

local function cacheName(path)
  local stem = M.stem(path):gsub("[^%w%-]", "_"):sub(1, 40)
  return stem .. "-" .. fnv1a(path) .. ".jpg"
end

function M.posterPath(path) return M.POSTERS .. "/" .. cacheName(path) end
function M.thumbPath(path) return M.THUMBS .. "/" .. cacheName(path) end

-- One frame through mpv's image output. `extra` is extra mpv options.
-- mpv writes 00000001.jpg into an output directory; move it into place.
local function mpvFrameCmd(src, dest, extra)
  local q = M.shellQuote
  -- Per-process temp dir ($$), so the panel and service can't collide.
  local tmp = q(dest .. ".d") .. "$$"
  return "mkdir -p " .. tmp ..
    " && mpv " .. q(src) ..
    " --no-config --no-terminal --really-quiet --frames=1 --no-audio --hwdec=no " .. extra ..
    " --vo=image --vo-image-format=jpg --vo-image-jpeg-quality=92 --vo-image-outdir=" .. tmp ..
    " && mv -f " .. tmp .. "/00000001.jpg " .. q(dest) ..
    "; rm -rf " .. tmp
end

-- First frame at full resolution.
function M.posterCmd(src, dest)
  return mpvFrameCmd(src, dest, "--start=0")
end

-- Picker thumbnail, scaled from an existing poster or still image.
function M.thumbCmd(src, dest)
  return mpvFrameCmd(src, dest, "--vf=scale=480:-2")
end

local function expandDir(dir)
  if type(dir) ~= "string" or dir == "" then return nil end
  return noctalia.expandPath(dir)
end

local function isDir(path)
  local info = path and noctalia.fileInfo(path)
  return type(info) == "table" and info.isDir == true
end

function M.videoDirectory()
  local dir = expandDir(noctalia.getConfig("video_directory"))
  if dir then return dir end
  if isDir(HOME .. "/Videos/Wallpapers") then return HOME .. "/Videos/Wallpapers" end
  return HOME .. "/Videos"
end

function M.imageDirectory()
  local dir = expandDir(noctalia.getConfig("image_directory"))
  if dir then return dir end
  dir = noctalia.wallpaperDirectory()
  if type(dir) == "string" and dir ~= "" then return noctalia.expandPath(dir) end
  return HOME .. "/Pictures/Wallpapers"
end

-- Files in `dir` accepted by `accept(path)`, sorted by name.
function M.listMedia(dir, accept)
  local out = {}
  local names = noctalia.listDir(dir)
  if type(names) ~= "table" then return out end
  for _, name in ipairs(names) do
    local path = dir .. "/" .. name
    if string.sub(name, 1, 1) ~= "." and accept(path) then
      table.insert(out, { path = path, name = name })
    end
  end
  table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
  return out
end

return M
