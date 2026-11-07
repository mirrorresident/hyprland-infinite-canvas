# hyprland-infinite-canvas

> **⚠️ This plugin is 100% vibe-coded.**
> No line of C++ here was written by a human. The entire development process was:
> the author describes the desired behavior in plain language ("the cursor flies
> off-screen", "I want bouncy animations, but weaker") — an AI agent writes all the
> code — the author never reads or reviews the source, and verifies results only by
> manually testing the running compositor. No deep knowledge of Hyprland's internals
> was possessed at any point (though quite a few disassembled functions were stared
> at). If it crashes your compositor, you get to keep both pieces. Read
> [Stability & honesty](#-stability--honesty) before installing.

An infinite-canvas desktop for [Hyprland](https://hyprland.org): the whole workspace becomes
one giant floating plane. Windows live wherever you drop them, and you pan the entire
desktop around like a map — per monitor, per workspace.

## What it does

- **Everything floats.** When enabled, the plugin floats every tiled window on every
  workspace (a window rule catches new windows too). On disable, only the windows that
  were floating *before* you enabled stay floating — everything else tiles back.
- **Pan the canvas** with `SUPER + SHIFT + Left Mouse`. The camera is per-workspace:
  every workspace on every monitor remembers its own position. Panning is animated —
  windows tow behind the camera with a spring.
- **Drag windows with `SUPER + Left Mouse`** and they ride their own spring animation
  instead of Hyprland's instant 1:1 drag.
- **Focus-follow camera.** Switching focus (binds like `cyclenext`, `movefocus`) makes
  the camera animate so the target window lands centered on its monitor; the cursor is
  teleported to where the window *will* be, before the frame renders — no off-screen
  cursor jumps.
- **Clamped panning.** You can't scroll into fully empty space (configurable margin).
- **Animated camera.** The camera spring is a first-class node in Hyprland's animation
  tree (`infinitecanvas`), configurable with `hl.animation()` like any built-in leaf.

## How it works

No function hooks. Everything is done through public plugin APIs (event bus listeners,
the window rule engine, the animation manager) — see [Stability](#-stability--honesty)
for what that actually means.

- **Camera model.** Each workspace gets a `SCamera` — a 2D offset. Applying an offset
  moves every canvas window on that workspace by the delta via the layout target API
  (`ITarget::setPositionGlobal`), with sub-pixel remainder accumulation (positions are
  rounded to integers, so fractional spring steps are carried over to avoid stutter).
- **Input grab.** The plugin listens to `input.mouse.button` / `input.mouse.move` on
  Hyprland's event bus *before* the event is dispatched and cancels it
  (`info.cancelled`) when the combo matches. That's how SUPER+SHIFT+LMB becomes "pan"
  and SUPER+LMB becomes "animated window drag" without Hyprland ever seeing the click.
- **Animations.** The camera offset is an animated variable registered in Hyprland's
  animation manager and driven by the `infinitecanvas` leaf of the animation tree
  (created on `config.preReload` so `hl.animation()` can configure it on every reload —
  the tree is rebuilt from scratch on each reload). Windows themselves animate through
  their own `windowsMove` leaf. Pan drags move the camera instantly and let the windows
  spring after it; focus-follow springs the camera and snaps the windows.
- **Cursor handling on focus switches.** Hyprland warps the cursor to the target
  window's *current* (often off-screen) position right after emitting `window.active` —
  inside the same synchronous call stack. The plugin can't prevent that warp, but a
  `doLater` (event-loop idle callback) overwrites the cursor position before the next
  frame is rendered, so the jump is never visible. A camera-arrival callback then
  fine-tunes the cursor onto the window's exact center.
- **Lifetimes.** Every lambda that escapes into Hyprland-owned structures (the doLater
  queue, animation callbacks, bus listeners) captures a weak reference to the plugin and
  checks liveness before touching anything — so `hyprctl plugin unload` is safe even
  mid-animation, mid-pan, mid-drag.

## Install

```sh
git clone <this repo> && cd hyprland-infinite-canvas
make && make install   # → ~/.local/lib/hyprland/plugins/infinite-canvas.so
```

Requires Hyprland headers (`pkg-config --cflags hyprland`), see `Makefile`.

In your `hyprland.lua`:

```lua
hl.plugin.load("/home/YOU/.local/lib/hyprland/plugins/infinite-canvas.so")

-- bindings (lazy, inside functions — plugin lua fns register asynchronously)
hl.bind(mainMod .. "+G", function() hl.plugin.infinitecanvas.toggle() end, { desc = "infinite canvas: toggle" })
hl.bind(mainMod .. "+SHIFT+R", function() hl.plugin.infinitecanvas.reset_camera() end, { desc = "camera to origin" })
```

Reload plugin after rebuild (full path required):

```sh
make -C ~/hyprland-infinite-canvas install
hyprctl plugin unload $HOME/.local/lib/hyprland/plugins/infinite-canvas.so
hyprctl plugin load   $HOME/.local/lib/hyprland/plugins/infinite-canvas.so
```

## Usage

| Action | Input |
|---|---|
| Toggle canvas mode | `SUPER + G` (or `hyprctl infinitecanvas toggle`) |
| Pan the canvas | `SUPER + SHIFT + LMB` drag |
| Drag a window (spring-animated) | `SUPER + LMB` drag |
| Reset camera to origin | `SUPER + SHIFT + R` |
| Query state | `hyprctl infinitecanvas state` |

Lua API: `hl.plugin.infinitecanvas.{toggle, enable, disable, is_enabled, reset_camera}`.

## Configuration

| Value (config) | Default | Meaning |
|---|---|---|
| `plugin:infinitecanvas:auto_enable` | `false` | enable canvas mode when the plugin loads |
| `plugin:infinitecanvas:clamp_panning` | `true` | don't allow panning into fully empty space |
| `plugin:infinitecanvas:edge_margin` | `0.5` | extra scroll margin past outermost windows (fraction of monitor size) |

Animation: `hl.animation({ leaf = "infinitecanvas", ... })` — any curve/spring you like.
Windows during pan/drag use the standard `windowsMove` leaf.

## Animations

All plugin motion is configured through Hyprland's animation tree, like any built-in
animation. Three leaves matter:

| Leaf | Controls | Example |
|---|---|---|
| `infinitecanvas` | Camera: focus-switch centering, camera reset (`SUPER+SHIFT+R`) | `hl.animation({ leaf = "infinitecanvas", enabled = true, speed = 10.0, spring = "softBounce" })` |
| `windowsMove` | Window drag (`SUPER+LMB`) and window tow during canvas panning | `hl.animation({ leaf = "windowsMove", enabled = true, speed = 12.0, spring = "softBounce" })` |
| `windows` | Base node `windowsMove` inherits from; also plain window movement | `hl.animation({ leaf = "windows", enabled = true, speed = 12.0, spring = "jelly" })` |

Example curve (spring with a soft bounce):

```lua
hl.curve("softBounce", { type = "spring", mass = 1, stiffness = 500, dampening = 32 })
hl.animation({ leaf = "infinitecanvas", enabled = true, speed = 10.0, spring = "softBounce" })
hl.animation({ leaf = "windowsMove",   enabled = true, speed = 12.0, spring = "softBounce" })
```

Notes:
- The `infinitecanvas` leaf exists only while the plugin is loaded (the plugin creates
  it on every config reload, so the line always applies — including the first one).
- For spring curves the `speed` value is ignored by the animation manager; tune
  `stiffness`/`dampening` in the `hl.curve` instead.

## ⚠️ Stability & honesty

- **This is a vibe-coded plugin** (see the warning at the top): all code was generated
  by an AI agent from plain-language task descriptions; the author verified behavior
  only by manual testing, never by reading the source. It works, but it was debugged
  by a human and an AI arguing with each other for an evening, not by a QA team.
- It compiles Hyprland's private headers with `#define private public` (the same trick
  upstream's own test plugin uses). Expect **compile fixes on every Hyprland release** —
  internal APIs (`space()->targets()`, rule engine, event bus names) drift.
  **Developed and tested against Hyprland v0.57.1** — newer releases may need source
  fixes before the plugin compiles.
- No function hooks are used (hooking `warpTo` crashed Hyprland three times before this
  approach was chosen — that's a feature).
- Known trade-off: on a focus switch Hyprland's own cursor warp still physically happens
  and is overwritten before rendering. `cursor:no_warps` in your config makes it
  cleaner, but is not required.

## License

MIT — see [LICENSE](LICENSE). In short: do whatever you want with this code, just keep
the attribution. Provided "as is", no warranty (did you read the vibe-coding part?).
