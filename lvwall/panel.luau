--!nonstrict
-- lvwall picker: search, a strip of recently used wallpapers, Live | Images
-- tabs with a thumbnail grid, and play/freeze.
-- Choices go to the service through the shared "command" state channel.

local C = require("./common.luau")

local PANEL_WIDTH = 920
local PANEL_PADDING = 28
local SCROLLBAR = 16      -- room for the scroll bar next to the grid
local COLUMNS = 4
local COLUMN_GAP = 12
local PAGE_SIZE = 24
local RECENT_COUNT = 6
local THUMB_MAX_CONCURRENT = 3
local TILE_RADIUS = 12

local tab = "live"        -- "live" | "images"
local all = {}            -- every file in the tab's folder: { path=, name=, key= }
local items = {}          -- `all` filtered by the search query
local query = ""
local page = 1
local closeButton = true
local counter = 0
local pendingPath = nil   -- clicked tile, highlighted until the service finishes
local isOpen = false
local focusSearch = false -- focus the search box on the first render after opening

local thumbs = {}         -- path -> thumbnail path (ready)
local thumbPending = {}
local thumbQueue = {}
local thumbActive = 0

-- Renders are coalesced to at most one per frame (thumbnails arrive in bursts).
local dirty = false
local render

local function tr(key, subst) return noctalia.tr(key, subst) end

local function requestRender()
  if not isOpen then return end
  if not dirty then
    dirty = true
    panel.setNeedsFrameTick(true)
  end
end

function onFrameTick(_deltaMs)
  if dirty then
    dirty = false
    render()
  end
  panel.setNeedsFrameTick(false)
end

local function sendCommand(action, path)
  counter += 1
  -- Time-based nonce: unique across panel/widget instances and reloads.
  noctalia.state.set("command", { action = action, path = path, nonce = tostring(noctalia.nowMs()) .. ":p" .. counter })
end

-- ── Thumbnails ───────────────────────────────────────────────────────────────
-- Videos: the screen-sized poster first (the service animates to it, so making
-- it here makes the later switch instant), then a small thumbnail from it.

local function thumbJob(path)
  local q = C.shellQuote
  local thumb = C.thumbPath(path)
  if C.isVideo(path) then
    local poster = C.posterPath(path)
    local makePoster = noctalia.fileExists(poster) and "true" or C.posterCmd(path, poster)
    return "mkdir -p " .. q(C.POSTERS) .. " " .. q(C.THUMBS) ..
      " && { " .. makePoster .. "; } && [ -s " .. q(poster) .. " ] && { " .. C.thumbCmd(poster, thumb) .. "; }", thumb
  end
  return "mkdir -p " .. q(C.THUMBS) .. " && { " .. C.thumbCmd(path, thumb) .. "; }", thumb
end

local function pumpThumbs()
  while thumbActive < THUMB_MAX_CONCURRENT and #thumbQueue > 0 do
    local path = table.remove(thumbQueue, 1)
    if thumbs[path] == nil and not thumbPending[path] then
      thumbPending[path] = true
      thumbActive += 1
      local cmd, thumb = thumbJob(path)
      noctalia.runAsync({ "nice", "-n", "10", "sh", "-c", cmd }, function(_)
        thumbActive -= 1
        thumbPending[path] = nil
        if noctalia.fileExists(thumb) then
          thumbs[path] = thumb
          requestRender()
        end
        pumpThumbs()
      end, 30000)
    end
  end
end

-- Queue thumbnails for `paths` (in order), skipping ready or pending ones.
local function wantThumbs(paths)
  for _, path in ipairs(paths) do
    if thumbs[path] == nil and not thumbPending[path] then
      local cached = C.thumbPath(path)
      if noctalia.fileExists(cached) then
        thumbs[path] = cached
      else
        table.insert(thumbQueue, path)
      end
    end
  end
  pumpThumbs()
end

-- ── Data ─────────────────────────────────────────────────────────────────────

local function directory()
  return tab == "live" and C.videoDirectory() or C.imageDirectory()
end

local function recentPaths()
  local out = {}
  local recent = noctalia.state.get("recent")
  if type(recent) ~= "table" then return out end
  for _, path in ipairs(recent) do
    if #out >= RECENT_COUNT then break end
    if type(path) == "string" and noctalia.fileExists(path) then table.insert(out, path) end
  end
  return out
end

local function visiblePaths()
  local paths = {}
  if query == "" then
    for _, p in ipairs(recentPaths()) do table.insert(paths, p) end
  end
  local first = (page - 1) * PAGE_SIZE + 1
  for i = first, math.min(first + PAGE_SIZE - 1, #items) do table.insert(paths, items[i].path) end
  return paths
end

local function applyFilter()
  if query == "" then
    items = all
  else
    items = {}
    local needle = query:lower():gsub("[%-%_%.]+", " ")
    for _, item in ipairs(all) do
      if string.find(item.key, needle, 1, true) then table.insert(items, item) end
    end
  end
  page = 1
  thumbQueue = {}
  wantThumbs(visiblePaths())
end

local function load()
  all = C.listMedia(directory(), tab == "live" and C.isVideo or C.isImage)
  applyFilter()
  if query == "" then
    -- Open on the page holding the current wallpaper.
    local current = tab == "live" and noctalia.state.get("video") or noctalia.state.get("image")
    for i, item in ipairs(items) do
      if item.path == current then
        page = math.floor((i - 1) / PAGE_SIZE) + 1
        break
      end
    end
    thumbQueue = {}
    wantThumbs(visiblePaths())
  end
end

local function totalPages() return math.max(1, math.ceil(#items / PAGE_SIZE)) end

local function isCurrent(path)
  if pendingPath then return pendingPath == path, true end
  local mode = noctalia.state.get("mode")
  if C.isVideo(path) then
    return noctalia.state.get("video") == path, mode == "live"
  end
  return mode == "still" and noctalia.state.get("image") == path, true
end

local function goToPage(n)
  page = math.max(1, math.min(totalPages(), n))
  thumbQueue = {}
  wantThumbs(visiblePaths())
  render()
end

-- ── Rendering ────────────────────────────────────────────────────────────────

local function gridTileSize()
  local width = math.floor(((PANEL_WIDTH - PANEL_PADDING - SCROLLBAR) - COLUMN_GAP * (COLUMNS - 1)) / COLUMNS)
  return width, math.floor(width * 9 / 16)
end

local function tile(path, name, w, h, keyPrefix)
  local current, active = isCurrent(path)
  local border = current and (active and "primary" or "secondary") or "outline_variant"
  local onClick = function()
    pendingPath = path
    sendCommand("set", path)
    render()
  end
  local thumb = thumbs[path]
  local preview
  if thumb then
    preview = ui.image({ width = w, height = h, radius = TILE_RADIUS, border = border,
      borderWidth = current and 3 or 1, onClick = onClick, tooltip = name, path = thumb, fit = "cover" })
  else
    -- Placeholder while the thumbnail is being made.
    preview = ui.column({ width = w, height = h, radius = TILE_RADIUS, border = border,
      borderWidth = current and 3 or 1, onClick = onClick, tooltip = name, fill = "surface_container",
      align = "center", justify = "center" }, {
      ui.glyph({ name = C.isVideo(path) and "movie" or "photo", size = 22, color = "on_surface_variant" }),
    })
  end
  return ui.column({ key = keyPrefix .. path, gap = 4, align = "center" }, {
    preview,
    ui.label({ text = C.stem(name), fontSize = 11, maxLines = 1, maxWidth = w, textAlign = "center",
      color = current and "primary" or "on_surface_variant" }),
  })
end

local function recentStrip()
  local paths = recentPaths()
  if query ~= "" or #paths == 0 then return nil end
  local gap = 8
  local w = math.floor(((PANEL_WIDTH - PANEL_PADDING - SCROLLBAR) - gap * (RECENT_COUNT - 1)) / RECENT_COUNT)
  local h = math.floor(w * 9 / 16)
  local tiles = {}
  for _, path in ipairs(paths) do
    table.insert(tiles, tile(path, C.basename(path), w, h, "recent:"))
  end
  return ui.column({ gap = 6, align = "start" }, {
    ui.label({ text = tr("panel.recent"), fontSize = 12, fontWeight = "semibold", color = "on_surface_variant" }),
    ui.row({ gap = gap, align = "start" }, tiles),
  })
end

local function grid()
  if #items == 0 then
    if query ~= "" then
      return ui.column({ gap = 10, align = "center", padding = 32 }, {
        ui.glyph({ name = "search-off", size = 40, color = "on_surface_variant" }),
        ui.label({ text = tr("panel.no_match", { query = query }), color = "on_surface_variant", textAlign = "center" }),
        ui.button({ text = tr("panel.clear_search"), glyph = "x", variant = "outline",
          onClick = function()
            query = ""
            focusSearch = true
            applyFilter()
            render()
          end }),
      })
    end
    return ui.column({ gap = 12, align = "center", padding = 32 }, {
      ui.glyph({ name = tab == "live" and "movie-off" or "photo-off", size = 40, color = "on_surface_variant" }),
      ui.label({ text = tr("panel.empty", { dir = directory() }), color = "on_surface_variant", textAlign = "center" }),
      ui.button({ text = tr("panel.choose_folder"), glyph = "settings", variant = "outline",
        onClick = function() noctalia.openSettings() end }),
    })
  end
  local w, h = gridTileSize()
  local first = (page - 1) * PAGE_SIZE + 1
  local last = math.min(first + PAGE_SIZE - 1, #items)
  local rows, row = {}, {}
  for i = first, last do
    local cell = tile(items[i].path, items[i].name, w, h, "grid:")
    table.insert(row, cell)
    if #row == COLUMNS or i == last then
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "start" }, row))
      row = {}
    end
  end
  return ui.column({ gap = 12, align = "stretch" }, rows)
end

local function statusText()
  if noctalia.state.get("available") == false then
    return tr("panel.missing", { deps = noctalia.state.get("missing") or "" }), "error"
  end
  if noctalia.state.get("busy") == true then return tr("panel.switching"), "primary" end
  local mode = noctalia.state.get("mode")
  local video = noctalia.state.get("video") or ""
  local image = noctalia.state.get("image") or ""
  if mode == "live" and video ~= "" then
    return tr("panel.status_live", { name = C.stem(video) }), "on_surface_variant"
  end
  if video ~= "" and noctalia.state.get("frozen") == true then
    return tr("panel.status_frozen", { name = C.stem(video) }), "on_surface_variant"
  end
  if image ~= "" then
    return tr("panel.status_still", { name = C.stem(image) }), "on_surface_variant"
  end
  return tr("panel.status_none"), "on_surface_variant"
end

-- Open the current tab's folder in the file manager (noctalia.openPath where the
-- host provides it, xdg-open otherwise).
local function openFolder()
  local dir = directory()
  noctalia.mkdirAll(dir)
  if type(noctalia.openPath) == "function" then
    noctalia.openPath(dir)
  else
    noctalia.runAsync({ "xdg-open", dir })
  end
  panel.close()
end

local function tabButton(id, glyph)
  return ui.button({ text = tr("panel.tab_" .. id), glyph = glyph, selected = tab == id,
    variant = tab == id and "primary" or "ghost",
    onClick = function()
      if tab ~= id then
        tab = id
        load()
        render()
      end
    end })
end

render = function()
  if not isOpen then return end
  dirty = false
  local live = noctalia.state.get("mode") == "live"
  local hasVideo = (noctalia.state.get("video") or "") ~= ""
  local status, statusColor = statusText()

  local header = {
    ui.label({ text = tr("panel.title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    tabButton("live", "movie"),
    tabButton("images", "photo"),
    ui.input({
      key = "search",
      value = query,
      placeholder = tr("panel.search"),
      flexGrow = 1,
      controlSize = "sm",
      focus = focusSearch,
      onChange = function(text)
        query = tostring(text or "")
        applyFilter()
        render()
      end,
      onSubmit = function(_)
        -- Enter applies the first match.
        if items[1] then
          pendingPath = items[1].path
          sendCommand("set", items[1].path)
          render()
        end
      end,
    }),
    ui.button({ glyph = "folder-open", variant = "ghost", tooltip = tr("panel.open_folder", { dir = directory() }),
      onClick = openFolder }),
    ui.button({
      text = live and tr("panel.freeze") or tr("panel.play"),
      glyph = live and "player-pause" or "player-play",
      variant = "outline",
      enabled = hasVideo,
      tooltip = tr("panel.toggle_tooltip"),
      onClick = function() sendCommand("toggle") end,
    }),
    ui.button({ glyph = "settings", variant = "ghost", tooltip = tr("panel.settings"),
      onClick = function() noctalia.openSettings() end }),
  }
  if closeButton then
    table.insert(header, ui.button({ glyph = "close", variant = "ghost", tooltip = tr("panel.close"),
      onClick = function() panel.close() end }))
  end

  local body = {}
  local strip = recentStrip()
  if strip then table.insert(body, strip) end
  table.insert(body, grid())

  local footer = {
    ui.label({ text = status, fontSize = 12, color = statusColor, maxLines = 1, flexGrow = 1 }),
  }
  if totalPages() > 1 then
    table.insert(footer, ui.button({ glyph = "chevron-left", variant = "ghost", enabled = page > 1,
      onClick = function() goToPage(page - 1) end }))
    table.insert(footer, ui.label({ text = `{page} / {totalPages()}`, color = "on_surface_variant" }))
    table.insert(footer, ui.button({ glyph = "chevron-right", variant = "ghost", enabled = page < totalPages(),
      onClick = function() goToPage(page + 1) end }))
  end

  focusSearch = false
  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
    ui.row({ gap = 8, align = "center" }, header),
    ui.scroll({ flexGrow = 1, gap = 14 }, body),
    ui.row({ gap = 8, align = "center" }, footer),
  }))
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

function onOpen(_context)
  isOpen = true
  focusSearch = true
  pendingPath = nil
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  query = ""
  -- Open on the tab matching what is on screen.
  if noctalia.state.get("mode") == "still" and (noctalia.state.get("video") or "") == "" then tab = "images" end
  load()
  render()
end

function onClose()
  isOpen = false
  dirty = false
  thumbQueue = {} -- running thumbnail jobs finish; nothing new starts
end

for _, key in ipairs({ "mode", "frozen", "video", "image", "available" }) do
  noctalia.state.watch(key, function(value)
    -- The clicked wallpaper became current: stop overriding the highlight.
    if pendingPath and value == pendingPath then pendingPath = nil end
    requestRender()
  end)
end
noctalia.state.watch("busy", function(value)
  -- The service finished: show the real current wallpaper again.
  if value ~= true then pendingPath = nil end
  requestRender()
end)
noctalia.state.watch("recent", function(_)
  if not isOpen then return end
  wantThumbs(recentPaths())
  requestRender()
end)
