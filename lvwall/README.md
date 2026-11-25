# lvwall

Seamless live wallpapers for Noctalia. Videos and GIFs play behind your windows, and every switch
uses Noctalia's own wallpaper transition, with no black frame, grey flash or jump between frames.

## Plugin

| Field | Value |
| --- | --- |
| ID | `quadius/lvwall` |
| Entries | Service: `service`; panel: `picker`; bar widget: `toggle`; shortcut: `open` |

## Requirements

- `mpvpaper` plays the video wallpaper.
- `mpv` makes the first-frame stills and picker thumbnails.
- `socat` talks to mpv's IPC socket to pause, unpause and capture frames.

All three are on `PATH` in most distributions' packages (`mpvpaper` is in the AUR and the CachyOS
repositories). Tested on niri; see [Notes](#notes) for other compositors.

## Usage

Open the picker from the bar button (right-click), the control-center shortcut, or a keybind:

```sh
noctalia msg panel-toggle quadius/lvwall:picker
```

- **Search** (focused when the picker opens): filters the current tab as you type (`-`, `_` and
  `.` in file names count as spaces); Enter applies the first match.
- **Recent**: a strip of your last used wallpapers, videos and images alike.
- **Open folder** (beside the search): opens the current tab's folder in your file manager.
- **Live** tab: videos and GIFs from the live wallpaper folder, in natural order (`2` before `10`).
  Click one to switch to it; the tile is highlighted at once.
- **Images** tab: still images, switched with the same transitions.
- **Freeze / Play** freezes the live wallpaper on the exact frame showing (it stops decoding, so it
  costs nothing) or plays it again.

Add the bar button from Settings → Bar → add widget **lvwall** (`toggle`): click to freeze or play
(or to open the picker if no live wallpaper was chosen yet), right-click to open the picker. Its
tooltip tells a frozen video apart from a still image you picked. Add the shortcut from Settings →
Control Center.

The live wallpaper comes back by itself after logging in. If mpvpaper exits unexpectedly (a GPU
reset, suspend/resume), lvwall restarts it within about 10 seconds; after 3 crashes in 5 minutes it
stays on the still frame and tells you.

### How the seamless switch works

1. When you leave a video, it freezes and mpv captures exactly what is on screen. Noctalia gets that
   frame and, immediately after, the next wallpaper; its transition then runs from the frozen
   frame. The frozen video is removed ~0.1 s later, once Noctalia has loaded both images. The
   animation starts about 0.1 s after the click (instantly when coming from a still image).
2. Noctalia animates to the new video's first frame, which mpv extracts at screen size.
3. mpvpaper starts above Noctalia's wallpaper, paused on that same frame, right as the animation
   ends, then playback starts.

Noctalia's own wallpaper is never hidden, so its startup animation never replays.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `video_directory` | `folder` | `~/Videos/Wallpapers`, else `~/Videos` | Folder shown in the Live tab. |
| `image_directory` | `folder` | Noctalia's wallpaper folder | Folder shown in the Images tab. |
| `auto_pause` | `select` | `full` | Pause the video under fullscreen (`full`) or fullscreen and maximized (`max`) windows; `off` never pauses. |
| `mute` | `bool` | `true` | Mute the video's audio. |
| `hwdec` | `select` | `vaapi` | `vaapi` decodes on the GPU without probing CUDA (that probe wakes a sleeping NVIDIA GPU and delays startup by ~2.5 s). `auto` lets mpv choose; `software` uses the CPU. |
| `stacking` | `select` | `above` | Advanced. `above` keeps Noctalia's wallpaper under the video (seamless). `hide` hides Noctalia's wallpaper while a video plays, for compositors where the video ends up underneath; Noctalia then replays its startup animation when it is shown again. |
| `mpv_options` | `string` | empty | Advanced. Extra space-separated mpv options, e.g. `video-zoom=0.1`. |
| `launch_lead_ms` | `int` | `300` | Advanced. How many milliseconds before Noctalia's transition ends mpvpaper is launched (it needs about 300 ms to appear). |
| `handoff_ms` | `int` | `110` | Advanced. How long a frozen video stays on top while Noctalia loads the next image. Raise it if you see a brief flash of the old video's first frame on a slow machine. |
| `debug` | `bool` | `false` | Advanced. Log switch timings to Noctalia's log. |
| `glyph` (widget) | `glyph` | `movie` | Bar button icon while a live wallpaper plays. |

## IPC

```sh
noctalia msg plugin quadius/lvwall:service all set /path/to/video-or-image   # absolute or ~/ path
noctalia msg plugin quadius/lvwall:service all toggle    # freeze <-> play
noctalia msg plugin quadius/lvwall:service all freeze
noctalia msg plugin quadius/lvwall:service all play
noctalia msg plugin quadius/lvwall:service all restore   # start the saved live wallpaper again
noctalia msg plugin quadius/lvwall:service all pick      # open the picker
```

Example niri keybinds:

```kdl
Mod+W       { spawn "noctalia" "msg" "panel-toggle" "quadius/lvwall:picker"; }
Mod+Shift+W { spawn "noctalia" "msg" "plugin" "quadius/lvwall:service" "all" "toggle"; }
```

Changes are applied one at a time, and a new pick never waits behind an animation: if you click
through several wallpapers quickly, each one starts its transition immediately and only the last
one ends up playing.

## Notes

- **Processes:** `mpvpaper` (one instance, on all outputs), `mpv` for stills and thumbnails,
  `socat` for mpv IPC, plus `pgrep`/`pkill` (matching only lvwall's own mpvpaper), `sleep`, and
  `head` (to warm the page cache before playback). Thumbnails are made at low priority (`nice`). The
  open-folder button uses Noctalia's `openPath`, or `xdg-open` on Noctalia versions without it.
- **Files written:** saved state in the plugin data directory; first frames, thumbnails and frozen
  frames in `$XDG_CACHE_HOME/lvwall`; mpv's socket in `$XDG_RUNTIME_DIR/lvwall`. lvwall never
  changes Noctalia's settings.
- **No network access.**
- **Compositors:** developed and tested on niri, where Noctalia's wallpaper sits in the backdrop and
  mpvpaper draws above it. On other compositors, if the video stays hidden behind Noctalia's
  wallpaper, set `stacking` to `hide`.
- **Debugging:** enable `debug` and read `~/.cache/noctalia/noctalia.log` (lines start with
  `lvwall:`).
