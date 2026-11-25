--!nonstrict
-- lvwall picker: Live | Images tabs, a thumbnail grid, and play/freeze.
-- Choices go to the service through the shared "command" state channel.

local C = require("./common.luau")

local PANEL_WIDTH = 920
local PANEL_PADDING = 28
local COLUMNS = 4
local COLUMN_GAP = 12
local PAGE_SIZE = 24
local THUMB_MAX_CONCURRENT = 3
local TILE_RADIUS = 12

local tab = "live"        -- "live" | "images"
local items = {}          -- { { path=, name= } }
local page = 1
local closeButton = true
local nonce = 0

local thumbs = {}         -- path -> thumbnail path (ready)
local thumbPending = {}
local thumbQueue = {}
local thumbActive = 0

local render

local function tr(key, subst) return noctalia.tr(key, subst) end

local function sendCommand(action, path)
  nonce += 1
  noctalia.state.set("command", { action = action, path = path, nonce = nonce })
end

-- ── Thumbnails ───────────────────────────────────────────────────────────────
-- Videos: full-resolution poster first (the service reuses it for the
-- transition, so picks are instant), then a small thumbnail from it.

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
      noctalia.runAsync(cmd, function(_)
        thumbActive -= 1
        thumbPending[path] = nil
        if noctalia.fileExists(thumb) then
          thumbs[path] = thumb
          render()
        end
        pumpThumbs()
      end, 30000)
    end
  end
end

local function queueThumbs()
  thumbQueue = {}
  local first = (page - 1) * PAGE_SIZE + 1
  local last = math.min(first + PAGE_SIZE - 1, #items)
  for i = first, last do
    local path = items[i].path
    if thumbs[path] == nil then
      local cached = C.thumbPath(path)
      if noctalia.fileExists(cached) then
        thumbs[path] = cached
      elseif not thumbPending[path] then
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

local function load()
  items = C.listMedia(directory(), tab == "live" and C.isVideo or C.isImage)
  page = 1
  -- Open on the page holding the current wallpaper.
  local current = tab == "live" and noctalia.state.get("video") or noctalia.state.get("image")
  for i, item in ipairs(items) do
    if item.path == current then
      page = math.floor((i - 1) / PAGE_SIZE) + 1
      break
    end
  end
  queueThumbs()
end

local function totalPages() return math.max(1, math.ceil(#items / PAGE_SIZE)) end

local function isCurrent(path)
  local mode = noctalia.state.get("mode")
  if tab == "live" then
    return noctalia.state.get("video") == path, mode == "live"
  end
  return mode == "still" and noctalia.state.get("image") == path, true
end

-- ── Rendering ────────────────────────────────────────────────────────────────

local function tileSize()
  local width = math.floor(((PANEL_WIDTH - PANEL_PADDING) - COLUMN_GAP * (COLUMNS - 1)) / COLUMNS)
  return width, math.floor(width * 9 / 16)
end

local function tile(item)
  local w, h = tileSize()
  local current, active = isCurrent(item.path)
  local border = current and (active and "primary" or "secondary") or "outline_variant"
  local onClick = function() sendCommand("set", item.path) end
  local thumb = thumbs[item.path]
  local preview
  if thumb then
    preview = ui.image({ width = w, height = h, path = thumb, fit = "cover", radius = TILE_RADIUS,
      border = border, borderWidth = current and 3 or 1, onClick = onClick, tooltip = item.name })
  else
    preview = ui.box({ width = w, height = h, fill = "surface_container", radius = TILE_RADIUS,
      border = border, borderWidth = current and 3 or 1, onClick = onClick, tooltip = item.name })
  end
  return ui.column({ key = item.path, gap = 4, flexGrow = 1, align = "center" }, {
    preview,
    ui.label({ text = C.stem(item.name), fontSize = 11, maxLines = 1, maxWidth = w, textAlign = "center",
      color = current and "primary" or "on_surface_variant" }),
  })
end

local function grid()
  if #items == 0 then
    return ui.column({ gap = 12, align = "center", padding = 32 }, {
      ui.glyph({ name = tab == "live" and "movie-off" or "photo-off", size = 40, color = "on_surface_variant" }),
      ui.label({ text = tr("panel.empty", { dir = directory() }), color = "on_surface_variant", textAlign = "center" }),
      ui.button({ text = tr("panel.choose_folder"), glyph = "settings", variant = "outline",
        onClick = function() noctalia.openSettings() end }),
    })
  end
  local first = (page - 1) * PAGE_SIZE + 1
  local last = math.min(first + PAGE_SIZE - 1, #items)
  local rows, row = {}, {}
  for i = first, last do
    table.insert(row, tile(items[i]))
    if #row == COLUMNS or i == last then
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "stretch" }, row))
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
  if mode == "live" and video ~= "" then
    return tr("panel.status_live", { name = C.stem(video) }), "on_surface_variant"
  end
  if video ~= "" then
    return tr("panel.status_frozen", { name = C.stem(video) }), "on_surface_variant"
  end
  return tr("panel.status_still"), "on_surface_variant"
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
  local live = noctalia.state.get("mode") == "live"
  local hasVideo = (noctalia.state.get("video") or "") ~= ""
  local status, statusColor = statusText()

  local header = {
    ui.label({ text = tr("panel.title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    tabButton("live", "movie"),
    tabButton("images", "photo"),
    ui.spacer({ flexGrow = 1 }),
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
    table.insert(header, ui.button({ glyph = "close", variant = "ghost", onClick = function() panel.close() end }))
  end

  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
    ui.row({ gap = 8, align = "center" }, header),
    ui.label({ text = status, fontSize = 12, color = statusColor, maxLines = 1 }),
    ui.scroll({ flexGrow = 1, gap = 12 }, { grid() }),
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.button({ glyph = "chevron-left", variant = "ghost", enabled = page > 1,
        onClick = function() page -= 1; queueThumbs(); render() end }),
      ui.label({ text = `{page} / {totalPages()}`, color = "on_surface_variant" }),
      ui.button({ glyph = "chevron-right", variant = "ghost", enabled = page < totalPages(),
        onClick = function() page += 1; queueThumbs(); render() end }),
    }),
  }))
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

function onOpen(_context)
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  -- Open on the tab matching what is on screen.
  tab = noctalia.state.get("mode") == "still" and (noctalia.state.get("video") or "") == "" and "images" or tab
  load()
  render()
end

for _, key in ipairs({ "mode", "video", "image", "busy", "available" }) do
  noctalia.state.watch(key, function(_) render() end)
end
