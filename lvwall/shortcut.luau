--!nonstrict
-- Control-center tile: opens the lvwall picker.

local function render()
  shortcut.setLabel(noctalia.tr("panel.title"))
  shortcut.setIcon(noctalia.state.get("mode") == "live" and "movie" or "photo")
end

function onClick()
  noctalia.togglePanel("quadius/lvwall:picker")
end

noctalia.state.watch("mode", function(_) render() end)
render()
