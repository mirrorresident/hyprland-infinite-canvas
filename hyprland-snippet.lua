-- ===== infinite-canvas: вставь в ~/.config/hypr/hyprland.lua =====
local ic = "~/infinite-canvas/zig-out/bin/infinite-canvas"
local mainMod = "SUPER"

-- Демон панорамирования: Super+Alt (зажать) + движение мыши
hl.on("hyprland.start", function()
    hl.exec_cmd(ic .. " daemon --speed=1.6 > /tmp/infinite-canvas.log 2>&1")
end)

-- Навигация по окнам: центрирует холст на соседнем окне и фокусирует его
hl.bind(mainMod .. " + left",  hl.dsp.exec_cmd(ic .. " nav left"))
hl.bind(mainMod .. " + right", hl.dsp.exec_cmd(ic .. " nav right"))
hl.bind(mainMod .. " + up",    hl.dsp.exec_cmd(ic .. " nav up"))
hl.bind(mainMod .. " + down",  hl.dsp.exec_cmd(ic .. " nav down"))

-- Все окна workspace: floating <-> tiled
hl.bind(mainMod .. " + D", hl.dsp.exec_cmd(ic .. " toggle-all"))
-- Одно окно — штатный диспетчер
hl.bind(mainMod .. " + V", hl.dsp.window.float({ action = "toggle" }))

-- Двигать tiled-окна
hl.bind(mainMod .. " + ALT + left",  hl.dsp.exec_cmd(ic .. " move-tiled left"))
hl.bind(mainMod .. " + ALT + right", hl.dsp.exec_cmd(ic .. " move-tiled right"))
hl.bind(mainMod .. " + ALT + up",    hl.dsp.exec_cmd(ic .. " move-tiled up"))
hl.bind(mainMod .. " + ALT + down",  hl.dsp.exec_cmd(ic .. " move-tiled down"))

-- Двигать активное окно (floating — на 100 px, tiled — по направлению), с повтором при удержании
hl.bind(mainMod .. " + SHIFT + left",  hl.dsp.exec_cmd(ic .. " move left 100"),  { repeating = true })
hl.bind(mainMod .. " + SHIFT + right", hl.dsp.exec_cmd(ic .. " move right 100"), { repeating = true })
hl.bind(mainMod .. " + SHIFT + up",    hl.dsp.exec_cmd(ic .. " move up 100"),    { repeating = true })
hl.bind(mainMod .. " + SHIFT + down",  hl.dsp.exec_cmd(ic .. " move down 100"),  { repeating = true })

-- Менять размер активного окна, с повтором при удержании
hl.bind(mainMod .. " + CTRL + left",  hl.dsp.exec_cmd(ic .. " resize left 100"),  { repeating = true })
hl.bind(mainMod .. " + CTRL + right", hl.dsp.exec_cmd(ic .. " resize right 100"), { repeating = true })
hl.bind(mainMod .. " + CTRL + up",    hl.dsp.exec_cmd(ic .. " resize up 100"),    { repeating = true })
hl.bind(mainMod .. " + CTRL + down",  hl.dsp.exec_cmd(ic .. " resize down 100"),  { repeating = true })
