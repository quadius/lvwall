# Changelog

## 1.0.0

First release.

- Seamless live (video and GIF) wallpapers: Noctalia's own transition into the video's exact first
  frame, and out of the exact frozen frame. No black frame, grey flash or jump.
- Transitions start ~0.1 s after a click; a new pick preempts a switch still waiting on its
  animation.
- Picker panel with search, a recently used strip, Live and Images tabs, and an open-folder button.
- Bar button (freeze/play, right-click opens the picker) and a control-center shortcut.
- Restores the live wallpaper after login; restarts mpvpaper if it crashes.
- VA-API decoding without the CUDA probe, so a sleeping NVIDIA GPU is never woken.
