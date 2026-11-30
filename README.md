# hyprland-infinite-canvas

> **This project is 100% vibe-coded. Use it at your own risk.** It works
> perfectly on **Hyprland 0.57.1**; other versions are untested.

An infinite desktop for Hyprland, written in Zig. Floating windows live
on a canvas you can drag around with the mouse, jump between with the
keyboard, and switch to tiling and back.

## Features

-   **Pan the canvas:** hold the configured modifiers (default
    `Super+Shift`) + left mouse button and move the mouse. All floating
    windows on the workspace move together.
-   **Window navigation:** `nav <dir>` focuses the nearest window in a
    direction, `cycle next|prev` walks windows left to right. Both
    center the canvas on the target and raise it to the top.
-   **Canvas mode:** `toggle-all` makes every eligible window on the
    current workspace floating. New windows on that workspace open
    floating too, until Canvas is toggled off.
-   **Window mosaic:** `pack` arranges floating windows on the current
    workspace into a compact, randomized, collision-free composition. It
    preserves every window size and keeps an 8 px gap.
-   **Global Canvas mode:** `daemon --all-workspaces` enables Canvas on
    every workspace, including workspaces created later. `toggle-all`
    still toggles only the current workspace, independently of all
    others.
-   **New-window sizing:** `daemon --size=800x600` applies an exact
    requested size to each new window opened in an enabled Canvas
    workspace. Existing windows keep their current size.
-   **Keyboard move/resize** for the active window, with key repeat.

## Requirements

-   Hyprland with the Lua config (0.55+). Legacy `hyprland.conf` is not
    supported.
-   Zig 0.14+ (build only; no libc needed).
-   Your user in the `input` group (the daemon reads
    `/dev/input/event*`): `sudo usermod -aG input $USER`, then log out
    and back in.

## Build

``` sh
cd ~/hyprland-infinite-canvas
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/infinite-canvas`. Fallback if `zig build`
breaks on your Zig version:

``` sh
zig build-exe src/main.zig -O ReleaseSafe -femit-bin=zig-out/bin/infinite-canvas
```

## Setup

Copy `hyprland-snippet.lua` into `~/.config/hypr/hyprland.lua`. Keep the
`local ic = ...` line above every bind that uses it, and fix the path if
your folder is elsewhere.

## Commands

  -----------------------------------------------------------------------
  Command                             Description
  ----------------------------------- -----------------------------------
  `daemon [options]`                  Background daemon: canvas panning
                                      and canvas mode for new windows

  `nav left\|right\|up\|down`         Focus the nearest window in that
                                      direction, centered

  `cycle next\|prev`                  Focus the next/previous window,
                                      left to right then top to bottom

  `toggle-all`                        Toggle Canvas mode for the current
                                      workspace only

  `pack`                              Pack floating windows into a
                                      compact, randomized, collision-free
                                      composition with an 8 px gap

  `move <dir> [px]`                   Floating: move by `px` (default
                                      100). Tiled: move in direction

  `move-tiled <dir>`                  Move a tiled window in direction

  `resize <dir> [px]`                 left/right change width, up/down
                                      change height
  -----------------------------------------------------------------------

### Window packing (`pack`)

`pack` rearranges eligible floating windows on the current workspace
into a compact, randomized group. It prevents overlaps, keeps an 8
logical-pixel gap, and preserves window sizes. Tiled, pinned,
fullscreen, and hidden windows are left untouched. The group is centered
on the active monitor; each run can produce a different layout.

### Daemon options

  -----------------------------------------------------------------------
  Option                              Description
  ----------------------------------- -----------------------------------
  `--speed=1.6`                       Mouse movement multiplier

  `--mods=super+shift`                Modifier combination used for
                                      panning

  `--no-lmb`                          Pan without holding the left mouse
                                      button

  `--lmb`                             Require the left mouse button
                                      (default)

  `--invert`                          Reverse the pan direction

  `--margin=50`                       Visibility margin in percent

  `--no-cull`                         Do not skip windows far outside the
                                      viewport

  `--fps=120`                         Maximum panning update rate

  `--all-workspaces`                  Enable Canvas by default on every
                                      workspace

  `--size=800x600`                    Set the size of newly opened Canvas
                                      windows, in logical pixels
  -----------------------------------------------------------------------

Example, with the two new options:

``` sh
infinite-canvas daemon \
  --speed=1.6 \
  --mods=super+shift \
  --no-lmb \
  --invert \
  --margin=50 \
  --no-cull \
  --fps=120 \
  --all-workspaces \
  --size=800x600
```

`--size` is optional. If omitted, Hyprland and the application choose
the initial window size as before. `800x600` is a compact starting
point; any positive width and height up to 32768 can be specified, for
example `--size=1000x700`.

## Global workspace behavior

When the daemon starts with `--all-workspaces`:

1.  Canvas is enabled for every workspace, including ones created later.
2.  Existing eligible tiled windows are floated at startup. Existing
    window sizes are not changed.
3.  New windows on Canvas-enabled workspaces are floated automatically.
    If `--size` was supplied, the requested size is applied after
    floating.
4.  `toggle-all` turns Canvas off only on the current workspace. Other
    workspaces remain enabled. Pressing it again re-enables Canvas
    there.
5.  Windows moved into a Canvas-enabled workspace are floated too, but
    are not resized by `--size` because they are not newly opened
    windows.

A workspace-local toggle is stored as an exception to the global
default. When the daemon is restarted with `--all-workspaces`, the
global default is re-applied and previous per-workspace exclusions are
cleared. Starting the daemon without `--all-workspaces` returns to the
regular workspace-by-workspace mode; legacy workspace-local state files
remain supported.

Without `--all-workspaces`, the original behavior is preserved: Canvas
is enabled only on workspaces explicitly toggled with `toggle-all`.

## How it works

-   One daemon process reads mouse and modifier events from evdev;
    nothing else from the keyboard is looked at or stored.
-   Mouse motion is coalesced and applied at the configured rate
    (default \~120 Hz). All window moves of a frame go to Hyprland in a
    single request.
-   Windows far outside the screen are not moved while panning and catch
    up afterwards (`--margin`, `--no-cull`).
-   The daemon listens to Hyprland's event socket to float new windows
    and windows moved into Canvas-enabled workspaces.
-   Canvas state is stored in `$XDG_RUNTIME_DIR/infinite-canvas.mode`.
    Legacy files contain enabled workspace IDs; global mode uses `*`
    followed by `!ID` entries for workspace-local exclusions.
-   Single-shot commands (`nav`, `cycle`, `toggle-all`, ...) are
    separate short-lived runs of the same binary.

## Tips and limitations

-   Disable the `windowsMove` animation, otherwise windows lag behind
    the cursor while panning.
-   Only mouse panning is supported (no touchpad). Pinned and fullscreen
    windows are not moved by the canvas panning logic.
-   The left-click is not swallowed by the daemon; the snippet binds
    `SUPER+SHIFT+mouse:272` to a no-op so the click doesn't reach the
    window below.
-   A new window briefly appears tiled before turning floating in Canvas
    mode.
-   `--size` requests a logical-pixel size from Hyprland. Applications
    can enforce their own minimum or maximum dimensions, so the final
    size may differ.
-   Problems? Check `/tmp/infinite-canvas.log`.
