--!nonstrict
-- lvwall bar button: click = play/freeze the live wallpaper, right-click = picker.

local C = require("./common.luau")

local counter = 0

local function sendCommand(action)
  counter += 1
  -- Time-based nonce: unique across panel/widget instances and reloads.
  noctalia.state.set("command", { action = action, nonce = tostring(noctalia.nowMs()) .. ":w" .. counter })
end

local function render()
  local video = noctalia.state.get("video") or ""
  local live = noctalia.state.get("mode") == "live"
  local glyph = noctalia.getConfig("glyph")
  if type(glyph) ~= "string" or glyph == "" then glyph = "movie" end

  if noctalia.state.get("available") == false then
    barWidget.setGlyph("movie-off")
    barWidget.setGlyphColor("error")
    barWidget.setTooltip(noctalia.tr("widget.missing", { deps = noctalia.state.get("missing") or "" }))
    return
  end

  barWidget.setGlyph(live and glyph or "photo")
  barWidget.setGlyphColor(live and "primary" or "on_surface_variant")
  if live then
    barWidget.setTooltip(noctalia.tr("widget.live", { name = C.stem(video) }))
  elseif video ~= "" and noctalia.state.get("frozen") == true then
    barWidget.setTooltip(noctalia.tr("widget.frozen", { name = C.stem(video) }))
  elseif video ~= "" then
    barWidget.setTooltip(noctalia.tr("widget.still_with_video", { name = C.stem(video) }))
  else
    barWidget.setTooltip(noctalia.tr("widget.still"))
  end
end

function onClick()
  -- Nothing to play yet: open the picker instead.
  if (noctalia.state.get("video") or "") == "" then
    noctalia.togglePanel("quadius/lvwall:picker")
    return
  end
  sendCommand("toggle")
end

function onRightClick()
  noctalia.togglePanel("quadius/lvwall:picker")
end

for _, key in ipairs({ "mode", "frozen", "video", "available" }) do
  noctalia.state.watch(key, function(_) render() end)
end
render()
