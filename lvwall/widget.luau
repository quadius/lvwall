--!nonstrict
-- lvwall bar button: click = play/freeze the live wallpaper, right-click = picker.

local C = require("./common.luau")

local nonce = 0

local function render()
  local mode = noctalia.state.get("mode")
  local video = noctalia.state.get("video") or ""
  local live = mode == "live"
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
  elseif video ~= "" then
    barWidget.setTooltip(noctalia.tr("widget.frozen", { name = C.stem(video) }))
  else
    barWidget.setTooltip(noctalia.tr("widget.still"))
  end
end

function onClick()
  nonce += 1
  noctalia.state.set("command", { action = "toggle", nonce = nonce })
end

function onRightClick()
  noctalia.togglePanel("quadius/lvwall:picker")
end

for _, key in ipairs({ "mode", "video", "available" }) do
  noctalia.state.watch(key, function(_) render() end)
end
render()
