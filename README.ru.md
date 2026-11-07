# hyprland-infinite-canvas

[English](README.md) | Русский

> **⚠️ Этот плагин на 100% навайбкожен.**
> Ни одной строчки C++ тут не написано человеком: ты описываешь что хочешь обычными
> словами — код пишет ИИ — ты его не читаешь, а просто запускаешь и смотришь.
> Если он уронит тебе композитор — обе половинки твои. Прочитай
> [«Стабильность и честность»](#️-стабильность-и-честность) перед установкой.

Плагин infinite-canvas для [Hyprland](https://hyprland.org): рабочий стол становится
одной огромной плавающей плоскостью. Окна живут где их бросили, а весь стол панится как
карта — отдельно для каждого монитора и каждого воркспейса.

## Что делает

- **Всё плавающее.** При включении плагин делает плавающим каждое тайловое окно
  (правило ловит и новые окна). При выключении обратно тайлится всё, что было
  тайловым до включения.
- **Пан канваса** — `SUPER + SHIFT + ЛКМ`, анимированный. Камера у каждого воркспейса
  своя.
- **Драг окон** — `SUPER + ЛКМ`: окно едет пружинной анимацией вместо мгновенного 1:1.
- **Камера следует за фокусом.** Переключение фокуса (`cyclenext`, `movefocus`...)
  ставит целевое окно в центр монитора, курсор — туда, где окно окажется, без улетов
  за экран.
- **Ограничение прокрутки.** В совсем пустоту скроллить нельзя (настраивается).

## Установка

```sh
git clone <this repo> && cd hyprland-infinite-canvas
make && make install   # → ~/.local/lib/hyprland/plugins/infinite-canvas.so
```

В `hyprland.lua`:

```lua
hl.plugin.load("/home/YOU/.local/lib/hyprland/plugins/infinite-canvas.so")

-- бинды: лениво, внутри функций — lua-функции плагина регистрируются асинхронно
hl.bind(mainMod .. "+G", function() hl.plugin.infinitecanvas.toggle() end, { desc = "infinite canvas: toggle" })
hl.bind(mainMod .. "+SHIFT+R", function() hl.plugin.infinitecanvas.reset_camera() end, { desc = "camera to origin" })
```

После пересборки — перезагрузка плагина (нужен полный путь):

```sh
make -C ~/hyprland-infinite-canvas install
hyprctl plugin unload $HOME/.local/lib/hyprland/plugins/infinite-canvas.so
hyprctl plugin load   $HOME/.local/lib/hyprland/plugins/infinite-canvas.so
```

## Использование

| Действие | Как |
|---|---|
| Пан канваса | `SUPER + SHIFT + ЛКМ` drag (встроено) |
| Драг окна | `SUPER + ЛКМ` drag (встроено) |
| Вкл/выкл | бинд свой, или `hyprctl infinitecanvas toggle` |
| Сброс камеры | бинд свой, `hl.plugin.infinitecanvas.reset_camera()` |
| Состояние | `hyprctl infinitecanvas state` |

Lua API: `hl.plugin.infinitecanvas.{toggle, enable, disable, is_enabled, reset_camera}`.
hyprctl: `hyprctl infinitecanvas on|off|toggle|state`.

## Конфигурация

| Параметр | Дефолт | Смысл |
|---|---|---|
| `plugin:infinitecanvas:auto_enable` | `false` | включать канвас при загрузке плагина |
| `plugin:infinitecanvas:clamp_panning` | `true` | не давать скроллить в пустоту |
| `plugin:infinitecanvas:edge_margin` | `0.5` | запас за крайние окна (доля монитора) |

```lua
hl.config({
    ["plugin.infinitecanvas.auto_enable"]   = true,
    ["plugin.infinitecanvas.clamp_panning"] = false,
    ["plugin.infinitecanvas.edge_margin"]   = 0.3,
})
```

## Анимации

Настраиваются через дерево анимаций Hyprland, как встроенные:

| Узел | Управляет |
|---|---|
| `infinitecanvas` | камера (смена фокуса, сброс) |
| `windowsMove` | драг окна и тягу окон при пане |
| `windows` | база для `windowsMove`, обычное движение окон |

```lua
hl.curve("softBounce", { type = "spring", mass = 1, stiffness = 500, dampening = 32 })
hl.animation({ leaf = "infinitecanvas", enabled = true, speed = 10.0, spring = "softBounce" })
hl.animation({ leaf = "windowsMove",   enabled = true, speed = 12.0, spring = "softBounce" })
```

Для пружин `speed` игнорируется — крути `stiffness` и `dampening` в `hl.curve`.

## ⚠️ Стабильность и честность

- **Навайбкоженый плагин**: весь код сгенерирован ИИ, автор проверял только руками и
  исходники не читал.
- Компилирует приватные заголовки Hyprland через `#define private public`. Жди правок
  на каждом релизе Hyprland. **Писалось и тестировалось на v0.57.1.**

## Лицензия

MIT — см. [LICENSE](LICENSE). Делай что хочешь, только оставь указание автора.
