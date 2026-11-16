# hyprland-infinite-canvas

> **This project is 100% vibe-coded. Use it at your own risk.**
> It works perfectly on **Hyprland 0.57.1**; other versions are untested.

An infinite desktop for Hyprland, written in Zig. Floating windows live on a canvas you can drag around with the mouse, jump between with the keyboard, and switch to tiling and back.

## Features

- **Pan the canvas:** hold `Super+Shift` + left mouse button and move the mouse. All floating windows on the workspace move together.
- **Window navigation:** `nav <dir>` focuses the nearest window in a direction, `cycle next|prev` walks windows left to right. Both center the canvas on the target and raise it to the top.
- **Canvas mode:** `toggle-all` makes every window on the workspace floating, and new windows open floating too, until you toggle it off (all windows go back to tiles).
- **Keyboard move/resize** for the active window, with key repeat.

## Requirements

- Hyprland with the Lua config (0.55+). Legacy `hyprland.conf` is not supported.
- Zig 0.14+ (build only; no libc needed).
- Your user in the `input` group (the daemon reads `/dev/input/event*`):
  `sudo usermod -aG input $USER`, then log out and back in.

## Build

```
cd ~/hyprland-infinite-canvas
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/infinite-canvas`. Fallback if `zig build` breaks on your Zig version:
`zig build-exe src/main.zig -O ReleaseSafe -femit-bin=zig-out/bin/infinite-canvas`.

## Setup

Copy `hyprland-snippet.lua` into `~/.config/hypr/hyprland.lua`. Keep the `local ic = ...` line above every bind that uses it, and fix the path if your folder is elsewhere.

## Commands

| Command | Description |
|---|---|
| `daemon [options]` | Background daemon: canvas panning and canvas mode for new windows |
| `nav left\|right\|up\|down` | Focus the nearest window in that direction, centered |
| `cycle next\|prev` | Focus the next/previous window, left to right then top to bottom |
| `toggle-all` | Toggle canvas mode for the current workspace |
| `move <dir> [px]` | Floating: move by `px` (default 100). Tiled: move in direction |
| `move-tiled <dir>` | Move a tiled window in direction |
| `resize <dir> [px]` | left/right change width, up/down change height |

Daemon options: `--speed=1.6`, `--mods=super+shift`, `--no-lmb` (pan without holding the left button), `--invert`, `--margin=50`, `--no-cull`, `--fps=120`.

## How it works

- One daemon process reads mouse and modifier events from evdev; nothing else from the keyboard is looked at or stored.
- Mouse motion is coalesced and applied at ~120 Hz. All window moves of a frame go to Hyprland in a single request.
- Windows far outside the screen are not moved while panning and catch up afterwards (`--margin`, `--no-cull`).
- The daemon listens to Hyprland events to open new windows floating in canvas mode. Canvas mode state is stored in `$XDG_RUNTIME_DIR/infinite-canvas.mode`.
- Single-shot commands (`nav`, `cycle`, ...) are separate short-lived runs of the same binary.

## Tips and limitations

- Disable the `windowsMove` animation, otherwise windows lag behind the cursor while panning.
- Only mouse panning is supported (no touchpad). Pinned and fullscreen windows are not moved.
- The left-click is not swallowed by the daemon; the snippet binds `SUPER+SHIFT+mouse:272` to a no-op so the click doesn't reach the window below.
- A new window briefly appears tiled before turning floating in canvas mode.
- Problems? Check `/tmp/infinite-canvas.log`.
