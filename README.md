# LvWall

Seamless live wallpapers for [Noctalia](https://github.com/noctalia-dev). Video and GIF wallpapers
that blend into Noctalia's own wallpaper transitions: no black frames, no grey flashes, no jumps.

<!-- Demo: add a short screen recording here, e.g. ![LvWall demo](docs/demo.gif) -->

- **Seamless in:** Noctalia animates to the video's first frame, and the video starts paused on that
  exact frame as the animation ends.
- **Seamless out:** switching away freezes the video and hands its exact frame to Noctalia before
  the next transition starts.
- **Freeze / play:** one click (bar button or keybind) freezes the wallpaper on the current frame
  and stops decoding entirely.
- **Responsive:** the transition starts ~0.1 s after a click and the new video plays ~1.7 s later
  (Noctalia's own 1.5 s animation is most of that). It decodes with VA-API without probing CUDA, so
  a sleeping NVIDIA GPU is never woken.
- **Click through freely:** a new pick takes over immediately, even mid-animation.
- **Native picker** with search, a recently-used strip, Live/Images tabs and an open-folder button,
  plus a bar button, a control-center tile and IPC for keybinds.
- **Reliable:** comes back after login, restarts mpvpaper if it crashes, and pauses under
  fullscreen windows to save power. Never touches Noctalia's settings.

## Install

**From the Noctalia plugin store** (once accepted): Settings → Plugins → search for **LvWall**.

**From this repository:**

```sh
noctalia msg plugins source add lvwall git https://github.com/quadius/lvwall
noctalia msg plugins update lvwall
# Noctalia downloads the source in the background; wait until LvWall is listed, then enable it.
until noctalia msg plugins list | grep -q quadius/lvwall; do sleep 2; done
noctalia msg plugins enable quadius/lvwall
```

Or, after adding the source, open Settings → Plugins (that refreshes every source) and enable
**LvWall** there.

Requirements: `mpvpaper`, `mpv` and `socat` on `PATH`.

## Use

```sh
noctalia msg panel-toggle quadius/lvwall:picker              # open the picker
noctalia msg plugin quadius/lvwall:service all toggle        # freeze <-> play
noctalia msg plugin quadius/lvwall:service all set ~/Videos/Wallpapers/rain.mp4
```

niri keybinds:

```kdl
Mod+W       { spawn "noctalia" "msg" "panel-toggle" "quadius/lvwall:picker"; }
Mod+Shift+W { spawn "noctalia" "msg" "plugin" "quadius/lvwall:service" "all" "toggle"; }
```

See [`lvwall/README.md`](lvwall/README.md) for all settings, IPC events and how it works.

## Development

The plugin lives in [`lvwall/`](lvwall). For live development, add your checkout as a path source;
Noctalia hot-reloads the service when files change:

```sh
noctalia msg plugins source add lvwall-dev path "$PWD"
noctalia msg plugins enable quadius/lvwall
```

`scripts/validate.sh` runs the same manifest validator as the community store's CI.

Tested on niri with Noctalia 5.6.

## License

[MIT](LICENSE)
