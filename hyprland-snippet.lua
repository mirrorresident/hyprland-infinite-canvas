local ic = "~/hyprland-infinite-canvas/zig-out/bin/infinite-canvas"

hl.on("hyprland.start", function ()
    hl.exec_cmd(ic .. " daemon --speed=1 > /tmp/infinite-canvas.log 2>&1")
end)

hl.bind(mainMod .. "+R", hl.dsp.global("quickshell:search"))

-- If panning with lmb
hl.bind(mainMod .. " + SHIFT + mouse:272", hl.dsp.exec_cmd("true"))

-- Alt Tab
hl.bind("ALT + Tab",         hl.dsp.exec_cmd(ic .. " cycle next"))
hl.bind("ALT + SHIFT + Tab", hl.dsp.exec_cmd(ic .. " cycle prev"))

-- Pack
hl.bind(mainMod .. " + Z", hl.dsp.exec_cmd(ic .. " pack"))

-- Window Navigation
hl.bind(mainMod .. " + left",  hl.dsp.exec_cmd(ic .. " nav left"))
hl.bind(mainMod .. " + right", hl.dsp.exec_cmd(ic .. " nav right"))
hl.bind(mainMod .. " + up",    hl.dsp.exec_cmd(ic .. " nav up"))
hl.bind(mainMod .. " + down",  hl.dsp.exec_cmd(ic .. " nav down"))

-- floating <-> tiled
hl.bind(mainMod .. " + D", hl.dsp.exec_cmd(ic .. " toggle-all"))

-- Move tiled-windows
hl.bind(mainMod .. " + ALT + left",  hl.dsp.exec_cmd(ic .. " move-tiled left"))
hl.bind(mainMod .. " + ALT + right", hl.dsp.exec_cmd(ic .. " move-tiled right"))
hl.bind(mainMod .. " + ALT + up",    hl.dsp.exec_cmd(ic .. " move-tiled up"))
hl.bind(mainMod .. " + ALT + down",  hl.dsp.exec_cmd(ic .. " move-tiled down"))

-- Move Active Window
hl.bind(mainMod .. " + SHIFT + left",  hl.dsp.exec_cmd(ic .. " move left 100"),  { repeating = true })
hl.bind(mainMod .. " + SHIFT + right", hl.dsp.exec_cmd(ic .. " move right 100"), { repeating = true })
hl.bind(mainMod .. " + SHIFT + up",    hl.dsp.exec_cmd(ic .. " move up 100"),    { repeating = true })
hl.bind(mainMod .. " + SHIFT + down",  hl.dsp.exec_cmd(ic .. " move down 100"),  { repeating = true })

-- Resize Active Window
hl.bind(mainMod .. " + CTRL + left",  hl.dsp.exec_cmd(ic .. " resize left 100"),  { repeating = true })
hl.bind(mainMod .. " + CTRL + right", hl.dsp.exec_cmd(ic .. " resize right 100"), { repeating = true })
hl.bind(mainMod .. " + CTRL + up",    hl.dsp.exec_cmd(ic .. " resize up 100"),    { repeating = true })
hl.bind(mainMod .. " + CTRL + down",  hl.dsp.exec_cmd(ic .. " resize down 100"),  { repeating = true })


