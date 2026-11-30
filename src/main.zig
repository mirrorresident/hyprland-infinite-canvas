//! infinite-canvas — «бесконечный рабочий стол» для Hyprland (0.55+, Lua-диспетчеры).
//!
//! Один бинарник, без libc, без аллокаций (всё на статических буферах):
//!   infinite-canvas daemon [опции]      — фоновый демон: Super+Alt + движение мыши двигает все floating-окна
//!   infinite-canvas nav <dir>           — центрировать и сфокусировать соседнее окно
//!   infinite-canvas pack                — разложить floating-окна в асимметричную мозаику
//!   infinite-canvas toggle-all          — все окна workspace: floating <-> tiled
//!   daemon --all-workspaces             — Canvas по умолчанию на всех workspace
//!   daemon --size=800x600                — размер новых окон в Canvas mode
//!   infinite-canvas move <dir> [px]     — двигать активное окно (floating — пикселями, tiled — по направлению)
//!   infinite-canvas move-tiled <dir>    — двинуть tiled-окно по направлению
//!   infinite-canvas resize <dir> [px]   — менять размер активного окна
//!
//! Почему это быстрее скриптов на python+hyprctl:
//!   * демон один раз стартует и держит всё в памяти, вместо fork/exec на каждое событие;
//!   * движения мыши склеиваются и отправляются не чаще ~120 раз/с;
//!   * ВСЕ перемещения кадра уходят одним запросом в сокет Hyprland (один eval с Lua-циклом);
//!   * окна, которые далеко за пределами экрана, во время панорамирования не двигаются
//!     (позиции досчитываются и применяются, когда они приближаются к экрану или когда панорама закончена);
//!   * одноразовые команды (nav/move/resize) стартуют за ~1 мс, а не за десятки мс как python.

const std = @import("std");
const linux = std.os.linux;

// ════════════════════════════════════════════════════════════════════════════
// Низкоуровневый слой: сырые syscalls (не зависит от дрейфа std.fs/std.io между версиями Zig)
// ════════════════════════════════════════════════════════════════════════════

const AT_FDCWD: usize = @bitCast(@as(isize, -100));
const O_RDONLY: usize = 0;
const O_WRONLY: usize = 1;
const O_RDWR: usize = 2;
const O_TRUNC: usize = 0o1000;
const O_CREAT: usize = 0o100;
const O_NONBLOCK: usize = 0o4000;
const O_CLOEXEC: usize = 0o2000000;
const EINTR: isize = -4;
const EAGAIN: isize = -11;

fn sys(rc: usize) isize {
    return @bitCast(rc);
}

fn ufd(fd: isize) usize {
    return @intCast(fd);
}

fn exit(code: usize) noreturn {
    _ = linux.syscall1(.exit_group, code);
    unreachable;
}

fn openPath(path: [*:0]const u8, flags: usize) isize {
    return sys(linux.syscall4(.openat, AT_FDCWD, @intFromPtr(path), flags, 0o600));
}

fn closeFd(fd: isize) void {
    _ = linux.syscall1(.close, ufd(fd));
}

fn readFd(fd: isize, buf: []u8) isize {
    return sys(linux.syscall3(.read, ufd(fd), @intFromPtr(buf.ptr), buf.len));
}

fn writeFd(fd: isize, data: []const u8) isize {
    return sys(linux.syscall3(.write, ufd(fd), @intFromPtr(data.ptr), data.len));
}

fn writeAll(fd: isize, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const r = writeFd(fd, data[off..]);
        if (r == EINTR) continue;
        if (r <= 0) return false;
        off += @intCast(r);
    }
    return true;
}

var g_log_buf: [1024]u8 = undefined;

fn log(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&g_log_buf, fmt ++ "\n", args) catch return;
    _ = writeAll(2, s);
}

const Timespec = extern struct { sec: i64, nsec: i64 };

fn nowMs() i64 {
    var ts: Timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 1, @intFromPtr(&ts)); // CLOCK_MONOTONIC
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

/// Формирует C-строку (с завершающим нулём) в buf; null, если не поместилась.
fn pathZ(buf: []u8, comptime fmt: []const u8, args: anytype) ?[*:0]const u8 {
    const out = std.fmt.bufPrint(buf, fmt ++ "\x00", args) catch return null;
    return @ptrCast(out.ptr);
}

fn readWholeFile(path: [*:0]const u8, buf: []u8) usize {
    const fd = openPath(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    defer closeFd(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = readFd(fd, buf[n..]);
        if (r == EINTR) continue;
        if (r <= 0) break;
        n += @intCast(r);
    }
    return n;
}

// ── аргументы и окружение читаем из /proc (так код не зависит от версии std.process) ──

var g_arg_store: [16384]u8 = undefined;
var g_args: [64][]const u8 = undefined;
var g_nargs: usize = 0;
var g_env_store: [262144]u8 = undefined;
var g_env_len: usize = 0;

fn loadProcInfo() void {
    const n = readWholeFile("/proc/self/cmdline", &g_arg_store);
    var start: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (g_arg_store[i] == 0) {
            if (g_nargs < g_args.len) {
                g_args[g_nargs] = g_arg_store[start..i];
                g_nargs += 1;
            }
            start = i + 1;
        }
    }
    g_env_len = readWholeFile("/proc/self/environ", &g_env_store);
}

fn getEnv(key: []const u8) ?[]const u8 {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= g_env_len) : (i += 1) {
        if (i == g_env_len or g_env_store[i] == 0) {
            const ent = g_env_store[start..i];
            if (ent.len > key.len and ent[key.len] == '=' and std.mem.eql(u8, ent[0..key.len], key)) {
                return ent[key.len + 1 ..];
            }
            start = i + 1;
        }
    }
    return null;
}

// ════════════════════════════════════════════════════════════════════════════
// IPC Hyprland: .socket.sock (запрос-ответ) и .socket2.sock (события)
// Важно (из документации): сокет обрабатывается синхронно, незакрытое соединение
// морозит Hyprland до 5 с — поэтому каждое соединение открывается прямо перед запросом
// и закрывается сразу после ответа.
// ════════════════════════════════════════════════════════════════════════════

var g_sock_buf: [256]u8 = undefined;
var g_sock2_buf: [256]u8 = undefined;
var g_sock: []const u8 = "";
var g_sock2: []const u8 = "";

fn initPaths() bool {
    const sig = getEnv("HYPRLAND_INSTANCE_SIGNATURE") orelse {
        log("HYPRLAND_INSTANCE_SIGNATURE не задана — запускай внутри сессии Hyprland", .{});
        return false;
    };
    var rt_fallback: [64]u8 = undefined;
    const rt = getEnv("XDG_RUNTIME_DIR") orelse
        (std.fmt.bufPrint(&rt_fallback, "/run/user/{d}", .{linux.syscall0(.getuid)}) catch return false);
    g_sock = std.fmt.bufPrint(&g_sock_buf, "{s}/hypr/{s}/.socket.sock", .{ rt, sig }) catch return false;
    g_sock2 = std.fmt.bufPrint(&g_sock2_buf, "{s}/hypr/{s}/.socket2.sock", .{ rt, sig }) catch return false;
    return true;
}

const SockAddrUn = extern struct { family: u16, path: [108]u8 };

/// Возвращает fd или отрицательный errno.
fn connectUnix(path: []const u8, extra_flags: usize) isize {
    if (path.len >= 108) return -36;
    const fd = sys(linux.syscall3(.socket, 1, 1 | O_CLOEXEC | extra_flags, 0)); // AF_UNIX, SOCK_STREAM
    if (fd < 0) return fd;
    var addr: SockAddrUn = std.mem.zeroes(SockAddrUn);
    addr.family = 1;
    @memcpy(addr.path[0..path.len], path);
    const rc = sys(linux.syscall3(.connect, ufd(fd), @intFromPtr(&addr), @sizeOf(SockAddrUn)));
    if (rc < 0) {
        closeFd(fd);
        return rc;
    }
    return fd;
}

var g_reply: [8 * 1024 * 1024]u8 = undefined;

/// Отправляет один запрос и читает ответ до EOF. Срез указывает в общий буфер:
/// разбирайте его ДО следующего вызова request().
fn request(req: []const u8) ?[]const u8 {
    const fd = connectUnix(g_sock, 0);
    if (fd < 0) {
        log("не удалось подключиться к сокету Hyprland (errno {d})", .{-fd});
        return null;
    }
    defer closeFd(fd);
    if (!writeAll(fd, req)) return null;
    var n: usize = 0;
    while (n < g_reply.len) {
        const r = readFd(fd, g_reply[n..]);
        if (r == EINTR) continue;
        if (r <= 0) break;
        n += @intCast(r);
    }
    return g_reply[0..n];
}

var g_warned = false;

fn checkReply(rep: ?[]const u8) void {
    const r = rep orelse return;
    if (std.mem.startsWith(u8, r, "ok")) return;
    if (g_warned) return;
    g_warned = true;
    log("Hyprland ответил не «ok»: {s}", .{r[0..@min(r.len, 300)]});
}

// ── построитель запросов на статическом буфере ──

const Buf = struct {
    data: []u8,
    len: usize = 0,
    bad: bool = false,

    fn raw(self: *Buf, s: []const u8) void {
        if (self.bad) return;
        if (self.len + s.len > self.data.len) {
            self.bad = true;
            return;
        }
        @memcpy(self.data[self.len..][0..s.len], s);
        self.len += s.len;
    }

    fn put(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        if (self.bad) return;
        const out = std.fmt.bufPrint(self.data[self.len..], fmt, args) catch {
            self.bad = true;
            return;
        };
        self.len += out.len;
    }
};

var g_cmd: [131072]u8 = undefined;

fn sendBuf(b: *Buf) void {
    if (b.bad) {
        log("внутренняя ошибка: буфер запроса переполнен", .{});
        return;
    }
    checkReply(request(b.data[0..b.len]));
}

// ════════════════════════════════════════════════════════════════════════════
// Минимальный JSON-разборщик для ответов j/clients, j/monitors, j/activewindow.
// Корректно пропускает строки (с экранированием) и вложенные объекты, поэтому
// заголовок окна вида  {"address":"x"}  не может подменить настоящие поля.
// ════════════════════════════════════════════════════════════════════════════

fn isWs(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

fn skipWs(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and isWs(s[i])) i += 1;
    return i;
}

/// s[from] == '"'; возвращает индекс сразу после закрывающей кавычки.
fn skipString(s: []const u8, from: usize) usize {
    var i = from + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i + 1;
    }
    return s.len;
}

fn skipValue(s: []const u8, from: usize) usize {
    var i = skipWs(s, from);
    if (i >= s.len) return s.len;
    const c = s[i];
    if (c == '"') return skipString(s, i);
    if (c == '{' or c == '[') {
        var depth: usize = 0;
        while (i < s.len) {
            const d = s[i];
            if (d == '"') {
                i = skipString(s, i);
                continue;
            }
            if (d == '{' or d == '[') depth += 1;
            if (d == '}' or d == ']') {
                depth -= 1;
                if (depth == 0) return i + 1;
            }
            i += 1;
        }
        return s.len;
    }
    while (i < s.len and s[i] != ',' and s[i] != '}' and s[i] != ']' and !isWs(s[i])) i += 1;
    return i;
}

/// Значение ключа верхнего уровня объекта (сырой срез: число, строка в кавычках, объект, массив).
fn getKey(obj: []const u8, key: []const u8) ?[]const u8 {
    var i = skipWs(obj, 0);
    if (i >= obj.len or obj[i] != '{') return null;
    i += 1;
    while (true) {
        i = skipWs(obj, i);
        while (i < obj.len and obj[i] == ',') i = skipWs(obj, i + 1);
        if (i >= obj.len or obj[i] != '"') return null;
        const ke = skipString(obj, i);
        if (ke < i + 2) return null;
        const name = obj[i + 1 .. ke - 1];
        i = skipWs(obj, ke);
        if (i >= obj.len or obj[i] != ':') return null;
        i = skipWs(obj, i + 1);
        const ve = skipValue(obj, i);
        if (ve == i) return null;
        if (std.mem.eql(u8, name, key)) return obj[i..ve];
        i = ve;
    }
}

fn asInt(v: ?[]const u8) ?i64 {
    const s = v orelse return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn asFloat(v: ?[]const u8) ?f64 {
    const s = v orelse return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

fn asBool(v: ?[]const u8) ?bool {
    const s = v orelse return null;
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return null;
}

/// Строка без кавычек (без раскрытия escape — для адресов вида 0x55d0c8a1f2b0 это не нужно).
fn asStr(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return null;
    return s[1 .. s.len - 1];
}

fn arrInt(v: ?[]const u8, idx: usize) ?i64 {
    const s = v orelse return null;
    var i = skipWs(s, 0);
    if (i >= s.len or s[i] != '[') return null;
    i += 1;
    var k: usize = 0;
    while (true) {
        i = skipWs(s, i);
        if (i >= s.len or s[i] == ']') return null;
        const e = skipValue(s, i);
        if (e == i) return null;
        if (k == idx) return std.fmt.parseInt(i64, s[i..e], 10) catch null;
        k += 1;
        i = skipWs(s, e);
        if (i < s.len and s[i] == ',') i += 1;
    }
}

/// Итератор по элементам верхнеуровневого JSON-массива.
const ArrIter = struct {
    s: []const u8,
    i: usize,

    fn init(s: []const u8) ArrIter {
        var i = skipWs(s, 0);
        if (i < s.len and s[i] == '[') {
            i += 1;
        } else {
            i = s.len;
        }
        return ArrIter{ .s = s, .i = i };
    }

    fn next(self: *ArrIter) ?[]const u8 {
        var i = skipWs(self.s, self.i);
        while (i < self.s.len and self.s[i] == ',') i = skipWs(self.s, i + 1);
        if (i >= self.s.len or self.s[i] == ']') {
            self.i = self.s.len;
            return null;
        }
        const e = skipValue(self.s, i);
        if (e == i) {
            self.i = self.s.len;
            return null;
        }
        self.i = e;
        return self.s[i..e];
    }
};

// ════════════════════════════════════════════════════════════════════════════
// Модель: монитор и окна
// ════════════════════════════════════════════════════════════════════════════

const Rect = struct { x: i64, y: i64, w: i64, h: i64 };
const Mon = struct { r: Rect, ws: i64 };

const MAX_WIN = 4096;

const Win = struct {
    addr: [24]u8 = undefined,
    alen: usize = 0,
    // «виртуальная» позиция (где окно должно быть) и размер
    x: i64 = 0,
    y: i64 = 0,
    w: i64 = 0,
    h: i64 = 0,
    // позиция, реально выставленная в компоситоре (для отсечения невидимых окон)
    rx: i64 = 0,
    ry: i64 = 0,
    floating: bool = false,
    pinned: bool = false,

    fn address(self: *const Win) []const u8 {
        return self.addr[0..self.alen];
    }
};

var g_wins: [MAX_WIN]Win = undefined;
var g_nwin: usize = 0;

fn parseMon(o: []const u8) ?Mon {
    const x = asInt(getKey(o, "x")) orelse return null;
    const y = asInt(getKey(o, "y")) orelse return null;
    const pw = asInt(getKey(o, "width")) orelse return null;
    const ph = asInt(getKey(o, "height")) orelse return null;
    const scale = asFloat(getKey(o, "scale")) orelse 1.0;
    const aw = getKey(o, "activeWorkspace") orelse return null;
    const wsid = asInt(getKey(aw, "id")) orelse return null;
    const s: f64 = if (scale > 0.01) scale else 1.0;
    const lw: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(pw)) / s));
    const lh: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(ph)) / s));
    return Mon{ .r = Rect{ .x = x, .y = y, .w = lw, .h = lh }, .ws = wsid };
}

/// Монитор в фокусе (или первый, если «focused» нигде не true).
fn loadMonitor() ?Mon {
    const r = request("j/monitors") orelse return null;
    var it = ArrIter.init(r);
    var first: ?Mon = null;
    while (it.next()) |o| {
        const m = parseMon(o) orelse continue;
        if (asBool(getKey(o, "focused")) orelse false) return m;
        if (first == null) first = m;
    }
    return first;
}

/// Заполняет g_wins окнами рабочего пространства ws.
/// only_floating = true: только floating, не pinned, не fullscreen (для панорамы).
fn loadWindows(ws: i64, only_floating: bool) bool {
    const r = request("j/clients") orelse return false;
    g_nwin = 0;
    var it = ArrIter.init(r);
    while (it.next()) |o| {
        if (g_nwin >= MAX_WIN) break;
        if (!(asBool(getKey(o, "mapped")) orelse true)) continue;
        if (asBool(getKey(o, "hidden")) orelse false) continue;
        const wso = getKey(o, "workspace") orelse continue;
        const wid = asInt(getKey(wso, "id")) orelse continue;
        if (wid != ws) continue;
        const floating = asBool(getKey(o, "floating")) orelse false;
        const pinned = asBool(getKey(o, "pinned")) orelse false;
        if (only_floating and (!floating or pinned)) continue;
        if ((asInt(getKey(o, "fullscreen")) orelse 0) != 0) continue;
        const a = asStr(getKey(o, "address")) orelse continue;
        if (a.len == 0 or a.len > 24) continue;
        const x = arrInt(getKey(o, "at"), 0) orelse continue;
        const y = arrInt(getKey(o, "at"), 1) orelse continue;
        const w = arrInt(getKey(o, "size"), 0) orelse continue;
        const h = arrInt(getKey(o, "size"), 1) orelse continue;
        var win = Win{
            .alen = a.len,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .rx = x,
            .ry = y,
            .floating = floating,
            .pinned = pinned,
        };
        @memcpy(win.addr[0..a.len], a);
        g_wins[g_nwin] = win;
        g_nwin += 1;
    }
    return true;
}

// ════════════════════════════════════════════════════════════════════════════
// Отправка перемещений: ОДИН запрос на пачку окон (Lua eval с циклом)
// ════════════════════════════════════════════════════════════════════════════

const LUA_HEAD = "/eval local t={";
const LUA_TAIL = "} for _,m in ipairs(t) do hl.dispatch(hl.dsp.window.move({x=m[2],y=m[3],window='address:'..m[1]})) end";

var g_view: Rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
var g_margin_pct: i64 = 50;

fn inView(w: *const Win, x: i64, y: i64) bool {
    const mx = @divTrunc(g_view.w * g_margin_pct, 100);
    const my = @divTrunc(g_view.h * g_margin_pct, 100);
    return x + w.w > g_view.x - mx and x < g_view.x + g_view.w + mx and
        y + w.h > g_view.y - my and y < g_view.y + g_view.h + my;
}

/// Применяет к компоситору все расхождения «виртуальная позиция ≠ реальная».
/// only_visible = true: окна, которые и сейчас, и после сдвига далеко за экраном, пропускаются.
/// extra — дополнительный Lua-код, выполняемый в том же запросе (например, фокус окна).
fn emitMoves(only_visible: bool, extra: []const u8) void {
    var b = Buf{ .data = &g_cmd };
    b.raw(LUA_HEAD);
    var m: usize = 0;
    for (g_wins[0..g_nwin]) |*w| {
        if (w.rx == w.x and w.ry == w.y) continue;
        if (only_visible and !(inView(w, w.x, w.y) or inView(w, w.rx, w.ry))) continue;
        b.put("{{'{s}',{d},{d}}},", .{ w.address(), w.x, w.y });
        w.rx = w.x;
        w.ry = w.y;
        m += 1;
        if (b.len > 100000) {
            b.raw(LUA_TAIL);
            sendBuf(&b);
            b.len = 0;
            b.bad = false;
            b.raw(LUA_HEAD);
            m = 0;
        }
    }
    if (m == 0 and extra.len == 0) return;
    b.raw(LUA_TAIL);
    if (extra.len > 0) {
        b.raw(" ");
        b.raw(extra);
    }
    sendBuf(&b);
}

// ════════════════════════════════════════════════════════════════════════════
// Демон: чтение мыши/клавиатуры через evdev + панорамирование
// ════════════════════════════════════════════════════════════════════════════

var g_speed: f64 = 1.6;
var g_invert = false;
var g_cull = true;
var g_flush_ms: i64 = 8;
// какие модификаторы нужны: [super, alt, ctrl, shift]
var g_req_mods: [4]bool = .{ true, false, false, true }; // super+shift
// состояние клавиш: [superL, superR, altL, altR, ctrlL, ctrlR, shiftL, shiftR]
var g_keys: [8]bool = @splat(false);

// требовать ли зажатую левую кнопку мыши (BTN_LEFT = 272)
var g_req_lmb = true;
var g_lmb = false;

var g_active = false;
var g_pan_ok = false;
var g_dirty = false;
var g_acc_x: f64 = 0;
var g_acc_y: f64 = 0;
var g_last_flush: i64 = 0;

fn modIndex(code: u16) ?usize {
    return switch (code) {
        125 => 0, // KEY_LEFTMETA
        126 => 1, // KEY_RIGHTMETA
        56 => 2, // KEY_LEFTALT
        100 => 3, // KEY_RIGHTALT
        29 => 4, // KEY_LEFTCTRL
        97 => 5, // KEY_RIGHTCTRL
        42 => 6, // KEY_LEFTSHIFT
        54 => 7, // KEY_RIGHTSHIFT
        else => null,
    };
}

fn modsActive() bool {
    if (g_req_lmb and !g_lmb) return false;
    var any = false;
    var g: usize = 0;
    while (g < 4) : (g += 1) {
        if (g_req_mods[g]) {
            any = true;
            if (!(g_keys[g * 2] or g_keys[g * 2 + 1])) return false;
        }
    }
    return any;
}

fn panStart() void {
    g_acc_x = 0;
    g_acc_y = 0;
    g_dirty = false;
    g_pan_ok = false;
    const m = loadMonitor() orelse return;
    if (!loadWindows(m.ws, true)) return;
    g_view = m.r;
    g_pan_ok = g_nwin > 0;
    g_last_flush = nowMs();
}

fn panFlush(final: bool) void {
    g_dirty = false;
    if (!g_pan_ok) return;
    const ix: i64 = @intFromFloat(@trunc(g_acc_x));
    const iy: i64 = @intFromFloat(@trunc(g_acc_y));
    g_acc_x -= @as(f64, @floatFromInt(ix));
    g_acc_y -= @as(f64, @floatFromInt(iy));
    if (ix != 0 or iy != 0) {
        for (g_wins[0..g_nwin]) |*w| {
            w.x += ix;
            w.y += iy;
        }
    }
    emitMoves(g_cull and !final, "");
    g_last_flush = nowMs();
}

fn panStop() void {
    panFlush(true); // догоняем все «отложенные» окна
    g_pan_ok = false;
}

fn handleKey(code: u16, value: i32) void {
    if (code == 272) { // BTN_LEFT
        g_lmb = value != 0;
        refreshActive();
        return;
    }
    const idx = modIndex(code) orelse return;
    g_keys[idx] = value != 0;
    refreshActive();
}

fn refreshActive() void {
    const now_active = modsActive();
    if (now_active and !g_active) {
        g_active = true;
        panStart();
    } else if (!now_active and g_active) {
        g_active = false;
        panStop();
    }
}

fn handleRel(code: u16, value: i32) void {
    if (!g_active) return;
    const sign: f64 = if (g_invert) -1.0 else 1.0;
    const v: f64 = @as(f64, @floatFromInt(value)) * g_speed * sign;
    if (code == 0) { // REL_X
        g_acc_x += v;
        g_dirty = true;
    } else if (code == 1) { // REL_Y
        g_acc_y += v;
        g_dirty = true;
    }
}

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };

var g_devs: [64]isize = @splat(-1);
var g_pfds: [65]PollFd = undefined;

fn scanDevices() usize {
    var opened: usize = 0;
    var i: usize = 0;
    while (i < g_devs.len) : (i += 1) {
        if (g_devs[i] >= 0) {
            opened += 1;
            continue;
        }
        var pbuf: [40]u8 = undefined;
        const p = pathZ(&pbuf, "/dev/input/event{d}", .{i}) orelse continue;
        const fd = openPath(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) {
            g_devs[i] = fd;
            opened += 1;
        }
    }
    return opened;
}

fn readDevice(i: usize) void {
    var buf: [24 * 64]u8 = undefined;
    const fd = g_devs[i];
    while (true) {
        const r = readFd(fd, &buf);
        if (r == EINTR) continue;
        if (r == EAGAIN) return;
        if (r <= 0) {
            // устройство пропало (ENODEV) — закрываем и сбрасываем «залипшие» модификаторы
            closeFd(fd);
            g_devs[i] = -1;
            g_keys = @splat(false);
            g_lmb = false;
            refreshActive();
            return;
        }
        const n: usize = @intCast(r);
        var off: usize = 0;
        while (off + 24 <= n) : (off += 24) {
            // struct input_event (64-bit): timeval(16) + type(2) + code(2) + value(4)
            const typ = std.mem.readInt(u16, buf[off + 16 ..][0..2], .little);
            const code = std.mem.readInt(u16, buf[off + 18 ..][0..2], .little);
            const val = std.mem.readInt(i32, buf[off + 20 ..][0..4], .little);
            if (typ == 1) {
                handleKey(code, val);
            } else if (typ == 2) {
                handleRel(code, val);
            }
        }
        if (n < buf.len) return;
    }
}

// ── режим холста ────────────────────────────────────────────────────────────
// Legacy format: "3 4" — Canvas включён только на workspace 3 и 4.
// Global format: "* !3 !4" — включён везде, кроме workspace 3 и 4.
// Это позволяет toggle-all выключать только текущий workspace, не сбрасывая глобальный режим.
// Файл: $XDG_RUNTIME_DIR/infinite-canvas.mode.

const CanvasState = struct {
    all: bool = false,
    // В обычном режиме: список включённых workspace. В глобальном: список исключений.
    ids: [64]i64 = undefined,
    len: usize = 0,
};

var g_all_workspaces = false;
var g_size_enabled = false;
var g_size_w: i64 = 0;
var g_size_h: i64 = 0;

fn modePath(buf: []u8) ?[*:0]const u8 {
    const rt = getEnv("XDG_RUNTIME_DIR") orelse "/tmp";
    return pathZ(buf, "{s}/infinite-canvas.mode", .{rt});
}

fn loadCanvasState() CanvasState {
    var state = CanvasState{};
    var pbuf: [220]u8 = undefined;
    const p = modePath(&pbuf) orelse return state;
    var data: [1024]u8 = undefined;
    const n = readWholeFile(p, &data);
    var it = std.mem.tokenizeAny(u8, data[0..n], " \n\r\t");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "*")) {
            state.all = true;
            continue;
        }
        if (state.len >= state.ids.len) break;
        const excluded = tok.len > 1 and tok[0] == '!';
        const number = if (excluded) tok[1..] else tok;
        // В legacy формате числа задают включённые workspace. В global формате
        // сохраняем только записи с !, чтобы старый мусорный токен не стал исключением.
        if (state.all and !excluded) continue;
        if (!state.all and excluded) continue;
        state.ids[state.len] = std.fmt.parseInt(i64, number, 10) catch continue;
        state.len += 1;
    }
    return state;
}

fn saveCanvasState(state: *const CanvasState) void {
    var pbuf: [220]u8 = undefined;
    const p = modePath(&pbuf) orelse return;
    var tb: [1024]u8 = undefined;
    var b = Buf{ .data = &tb };
    if (state.all) b.raw("* ");
    for (state.ids[0..state.len]) |v| {
        if (state.all) {
            b.put("!{d} ", .{v});
        } else {
            b.put("{d} ", .{v});
        }
    }
    if (b.bad) return;
    const fd = openPath(p, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC);
    if (fd < 0) return;
    _ = writeAll(fd, tb[0..b.len]);
    closeFd(fd);
}

fn canvasContains(state: *const CanvasState, ws: i64) bool {
    for (state.ids[0..state.len]) |v| {
        if (v == ws) return true;
    }
    return false;
}

fn canvasEnabled(state: *const CanvasState, ws: i64) bool {
    const listed = canvasContains(state, ws);
    return if (state.all) !listed else listed;
}

fn canvasAdd(state: *CanvasState, ws: i64) void {
    if (canvasContains(state, ws) or state.len >= state.ids.len) return;
    state.ids[state.len] = ws;
    state.len += 1;
}

fn canvasRemove(state: *CanvasState, ws: i64) void {
    for (state.ids[0..state.len], 0..) |v, i| {
        if (v == ws) {
            state.ids[i] = state.ids[state.len - 1];
            state.len -= 1;
            return;
        }
    }
}

/// Включает Canvas на уже открытых окнах всех workspace при старте с --all-workspaces.
/// Новые окна обрабатываются отдельно событием openwindow. Размер существующих окон не меняется.
fn enableAllExistingWindows() void {
    const r = request("j/clients") orelse return;
    var b = Buf{ .data = &g_cmd };
    b.raw("/eval local t={");
    var count: usize = 0;
    var it = ArrIter.init(r);
    while (it.next()) |o| {
        if (count >= MAX_WIN) break;
        if (!(asBool(getKey(o, "mapped")) orelse true)) continue;
        if (asBool(getKey(o, "hidden")) orelse false) continue;
        if ((asInt(getKey(o, "fullscreen")) orelse 0) != 0) continue;
        if (asBool(getKey(o, "floating")) orelse false) continue;
        const a = asStr(getKey(o, "address")) orelse continue;
        if (a.len == 0 or a.len > 24) continue;
        b.put("'{s}',", .{a});
        count += 1;
    }
    if (count == 0) return;
    b.raw("} for _,a in ipairs(t) do hl.dispatch(hl.dsp.window.float({{ action='enable', window='address:'..a }})) end");
    sendBuf(&b);
}

/// Обрабатывает появившееся или перемещённое в workspace окно.
/// Размер выставляется только для openwindow, но не для уже существовавших окон, перемещённых между workspace.
fn handleCanvasWindow(addr: []const u8, apply_size: bool) void {
    const state = loadCanvasState();
    if (!state.all and state.len == 0) return;
    const r = request("j/clients") orelse return;
    var it = ArrIter.init(r);
    while (it.next()) |o| {
        const a = asStr(getKey(o, "address")) orelse continue;
        if (!std.mem.eql(u8, a, addr)) continue;
        const wso = getKey(o, "workspace") orelse return;
        const wid = asInt(getKey(wso, "id")) orelse return;
        if (!canvasEnabled(&state, wid)) return;
        if ((asInt(getKey(o, "fullscreen")) orelse 0) != 0) return;
        const needs_float = !(asBool(getKey(o, "floating")) orelse false);
        const needs_size = apply_size and g_size_enabled;
        if (!needs_float and !needs_size) return;

        var b = Buf{ .data = &g_cmd };
        b.raw("/eval ");
        if (needs_float) {
            b.put("hl.dispatch(hl.dsp.window.float({{ action='enable', window='address:{s}' }})) ", .{a});
        }
        if (needs_size) {
            b.put("hl.dispatch(hl.dsp.window.resize({{ window='address:{s}', x={d}, y={d}, relative=false }}))", .{ a, g_size_w, g_size_h });
        }
        sendBuf(&b);
        return;
    }
}

const OPEN_PREFIX = "openwindow>>";
const MOVE_PREFIX = "movewindow>>";

fn handleEventLine(line: []const u8) void {
    const is_open = std.mem.startsWith(u8, line, OPEN_PREFIX);
    const prefix = if (is_open) OPEN_PREFIX else if (std.mem.startsWith(u8, line, MOVE_PREFIX)) MOVE_PREFIX else return;
    const rest = line[prefix.len..];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return;
    const hex = rest[0..comma];
    if (hex.len == 0 or hex.len > 20) return;
    var ab: [32]u8 = undefined;
    const addr = if (std.mem.startsWith(u8, hex, "0x"))
        hex
    else
        (std.fmt.bufPrint(&ab, "0x{s}", .{hex}) catch return);
    handleCanvasWindow(addr, is_open);
}

var g_ev_buf: [8192]u8 = undefined;
var g_ev_len: usize = 0;

/// Читает события из socket2 и разбирает их построчно. false — Hyprland закрыл соединение (завершился).
fn processEvents(fd: isize) bool {
    while (true) {
        if (g_ev_len >= g_ev_buf.len) g_ev_len = 0; // мусор без перевода строки — выбрасываем
        const r = readFd(fd, g_ev_buf[g_ev_len..]);
        if (r == EINTR) continue;
        if (r == EAGAIN) return true;
        if (r <= 0) return false;
        g_ev_len += @intCast(r);
        var start: usize = 0;
        var i: usize = 0;
        while (i < g_ev_len) : (i += 1) {
            if (g_ev_buf[i] == '\n') {
                handleEventLine(g_ev_buf[start..i]);
                start = i + 1;
            }
        }
        const rest = g_ev_len - start;
        var k: usize = 0;
        while (k < rest) : (k += 1) g_ev_buf[k] = g_ev_buf[start + k];
        g_ev_len = rest;
    }
}

fn acquireLock() void {
    var pbuf: [220]u8 = undefined;
    const rt = getEnv("XDG_RUNTIME_DIR") orelse "/tmp";
    const p = pathZ(&pbuf, "{s}/infinite-canvas.lock", .{rt}) orelse return;
    const fd = openPath(p, O_RDWR | O_CREAT | O_CLOEXEC);
    if (fd < 0) return;
    const rc = sys(linux.syscall2(.flock, ufd(fd), 2 | 4)); // LOCK_EX | LOCK_NB
    if (rc < 0) {
        log("infinite-canvas daemon уже запущен", .{});
        exit(0);
    }
    // fd намеренно не закрываем: блокировка живёт, пока жив процесс
}

fn eqi(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn parseMods(s: []const u8) bool {
    g_req_mods = @splat(false);
    var it = std.mem.tokenizeAny(u8, s, "+,");
    var any = false;
    while (it.next()) |tok| {
        if (eqi(tok, "super") or eqi(tok, "win") or eqi(tok, "meta")) {
            g_req_mods[0] = true;
        } else if (eqi(tok, "alt")) {
            g_req_mods[1] = true;
        } else if (eqi(tok, "ctrl") or eqi(tok, "control")) {
            g_req_mods[2] = true;
        } else if (eqi(tok, "shift")) {
            g_req_mods[3] = true;
        } else {
            log("неизвестный модификатор: {s}", .{tok});
            return false;
        }
        any = true;
    }
    return any;
}

fn parseWindowSize(s: []const u8) bool {
    const sep = std.mem.indexOfScalar(u8, s, 'x') orelse std.mem.indexOfScalar(u8, s, 'X') orelse {
        log("неверный формат --size: используй WIDTHxHEIGHT, например 800x600", .{});
        return false;
    };
    const w = std.fmt.parseInt(i64, s[0..sep], 10) catch {
        log("неверная ширина в --size", .{});
        return false;
    };
    const h = std.fmt.parseInt(i64, s[sep + 1 ..], 10) catch {
        log("неверная высота в --size", .{});
        return false;
    };
    if (w < 1 or h < 1 or w > 32768 or h > 32768) {
        log("--size: ширина и высота должны быть от 1 до 32768", .{});
        return false;
    }
    g_size_w = w;
    g_size_h = h;
    g_size_enabled = true;
    return true;
}

fn parseDaemonArgs() bool {
    var i: usize = 2;
    while (i < g_nargs) : (i += 1) {
        const a = g_args[i];
        if (std.mem.eql(u8, a, "--all-workspaces")) {
            g_all_workspaces = true;
        } else if (std.mem.startsWith(u8, a, "--size=")) {
            if (!parseWindowSize(a[7..])) return false;
        } else if (std.mem.eql(u8, a, "--no-cull")) {
            g_cull = false;
        } else if (std.mem.eql(u8, a, "--no-lmb")) {
            g_req_lmb = false;
        } else if (std.mem.eql(u8, a, "--lmb")) {
            g_req_lmb = true;
        } else if (std.mem.eql(u8, a, "--invert")) {
            g_invert = true;
        } else if (std.mem.startsWith(u8, a, "--speed=")) {
            g_speed = std.fmt.parseFloat(f64, a[8..]) catch {
                log("неверное значение --speed", .{});
                return false;
            };
        } else if (std.mem.startsWith(u8, a, "--mods=")) {
            if (!parseMods(a[7..])) return false;
        } else if (std.mem.startsWith(u8, a, "--margin=")) {
            g_margin_pct = std.fmt.parseInt(i64, a[9..], 10) catch {
                log("неверное значение --margin", .{});
                return false;
            };
        } else if (std.mem.startsWith(u8, a, "--fps=")) {
            const fps = std.fmt.parseInt(i64, a[6..], 10) catch 0;
            if (fps < 1 or fps > 1000) {
                log("--fps должен быть от 1 до 1000", .{});
                return false;
            }
            g_flush_ms = @max(1, @divTrunc(1000, fps));
        } else if (a.len > 0 and a[0] >= '0' and a[0] <= '9') {
            // совместимость с оригиналом: `daemon 1.6`
            g_speed = std.fmt.parseFloat(f64, a) catch {
                log("неверная скорость: {s}", .{a});
                return false;
            };
        } else {
            log("неизвестная опция: {s}", .{a});
            return false;
        }
    }
    return true;
}

fn runDaemon() u8 {
    if (!parseDaemonArgs()) return 2;
    acquireLock();

    const s2 = connectUnix(g_sock2, O_NONBLOCK);
    if (s2 < 0) {
        log("не удалось подключиться к .socket2.sock (errno {d})", .{-s2});
        return 1;
    }

    if (g_all_workspaces) {
        var state = CanvasState{ .all = true };
        saveCanvasState(&state);
        enableAllExistingWindows();
        log("Canvas включён на всех workspace", .{});
    } else {
        // Не оставляем глобальный режим активным, если следующий запуск daemon без флага.
        var state = loadCanvasState();
        if (state.all) {
            state = CanvasState{};
            saveCanvasState(&state);
        }
    }

    var last_scan: i64 = 0;
    var last_hint: i64 = -100000;
    var opened = scanDevices();

    while (true) {
        const now = nowMs();
        if (now - last_scan >= 2000) {
            opened = scanDevices();
            last_scan = now;
            if (opened == 0 and now - last_hint > 30000) {
                log("нет доступа к /dev/input/event*: добавь пользователя в группу input (и перелогинься)", .{});
                last_hint = now;
            }
        }

        g_pfds[0] = PollFd{ .fd = @intCast(s2), .events = 1, .revents = 0 };
        for (g_devs, 0..) |fd, i| {
            g_pfds[i + 1] = PollFd{ .fd = @intCast(fd), .events = 1, .revents = 0 };
        }

        var timeout: i64 = @max(0, 2000 - (now - last_scan));
        if (g_active and g_dirty) {
            timeout = @min(timeout, @max(0, g_flush_ms - (now - g_last_flush)));
        }
        const ts = Timespec{ .sec = @divTrunc(timeout, 1000), .nsec = @mod(timeout, 1000) * 1_000_000 };
        const rc = sys(linux.syscall5(.ppoll, @intFromPtr(&g_pfds), g_pfds.len, @intFromPtr(&ts), 0, 8));
        if (rc < 0 and rc != EINTR) {
            log("ppoll: errno {d}", .{-rc});
            return 1;
        }

        if (rc > 0) {
            if (g_pfds[0].revents != 0) {
                if (!processEvents(s2)) return 0; // Hyprland завершился — выходим
            }
            var i: usize = 0;
            while (i < g_devs.len) : (i += 1) {
                if (g_pfds[i + 1].revents != 0 and g_devs[i] >= 0) readDevice(i);
            }
        }

        if (g_active and g_dirty and nowMs() - g_last_flush >= g_flush_ms) panFlush(false);
    }
}

// ════════════════════════════════════════════════════════════════════════════
// Одноразовые команды (для биндов)
// ════════════════════════════════════════════════════════════════════════════

const Dir = enum { left, right, up, down };

fn parseDir(s: []const u8) ?Dir {
    if (eqi(s, "left") or eqi(s, "l")) return .left;
    if (eqi(s, "right") or eqi(s, "r")) return .right;
    if (eqi(s, "up") or eqi(s, "u")) return .up;
    if (eqi(s, "down") or eqi(s, "d")) return .down;
    return null;
}

fn dirName(d: Dir) []const u8 {
    return switch (d) {
        .left => "left",
        .right => "right",
        .up => "up",
        .down => "down",
    };
}

fn dirDx(d: Dir, s: i64) i64 {
    return switch (d) {
        .left => -s,
        .right => s,
        else => 0,
    };
}

fn dirDy(d: Dir, s: i64) i64 {
    return switch (d) {
        .up => -s,
        .down => s,
        else => 0,
    };
}

fn iabs(v: i64) i64 {
    return if (v < 0) -v else v;
}

const USAGE =
    \\infinite-canvas — бесконечный холст для Hyprland (0.55+)
    \\
    \\  infinite-canvas daemon [--speed=1.6] [--mods=super+shift] [--margin=50]
    \\                         [--no-cull] [--invert] [--fps=120] [--no-lmb]
    \\                         [--all-workspaces] [--size=800x600]
    \\  infinite-canvas nav <left|right|up|down>
    \\  infinite-canvas cycle <next|prev>
    \\  infinite-canvas toggle-all
    \\  infinite-canvas pack
    \\  infinite-canvas move <left|right|up|down> [пикселей=100]
    \\  infinite-canvas move-tiled <left|right|up|down>
    \\  infinite-canvas resize <left|right|up|down> [пикселей=100]
    \\
;

fn usageErr() u8 {
    _ = writeAll(2, USAGE);
    return 2;
}

/// Копирует адрес активного окна в buf; возвращает длину (0 — активного окна нет).
fn readActiveAddr(buf: *[24]u8) usize {
    const r = request("j/activewindow") orelse return 0;
    const a = asStr(getKey(r, "address")) orelse return 0;
    if (a.len == 0 or a.len > 24) return 0;
    @memcpy(buf[0..a.len], a);
    return a.len;
}

fn findAddr(addr: []const u8) ?usize {
    if (addr.len == 0) return null;
    for (g_wins[0..g_nwin], 0..) |*w, i| {
        if (std.mem.eql(u8, w.address(), addr)) return i;
    }
    return null;
}

/// Фокусирует g_wins[bi]; если оно floating — сначала сдвигает весь холст так,
/// чтобы окно оказалось в центре монитора. Всё — одним запросом.
fn focusTarget(mon: Mon, bi: usize) u8 {
    const t = &g_wins[bi];
    if (t.floating) {
        const sx = (mon.r.x + @divTrunc(mon.r.w, 2)) - (t.x + @divTrunc(t.w, 2));
        const sy = (mon.r.y + @divTrunc(mon.r.h, 2)) - (t.y + @divTrunc(t.h, 2));
        if (sx != 0 or sy != 0) {
            for (g_wins[0..g_nwin]) |*w| {
                if (w.floating and !w.pinned) {
                    w.x += sx;
                    w.y += sy;
                }
            }
        }
    }
    var fb: [256]u8 = undefined;
    // фокус, затем подъём наверх (после фокуса целевое окно уже активное)
    const extra = std.fmt.bufPrint(&fb, "hl.dispatch(hl.dsp.focus({{window='address:{s}'}})) hl.dispatch(hl.dsp.window.alter_zorder({{mode='top'}}))", .{t.address()}) catch return 1;
    emitMoves(false, extra);
    return 0;
}

fn cmdNav(dir_s: []const u8) u8 {
    const d = parseDir(dir_s) orelse return usageErr();
    const mon = loadMonitor() orelse {
        log("нет данных о мониторах", .{});
        return 1;
    };
    var abuf: [24]u8 = undefined;
    const alen = readActiveAddr(&abuf);
    if (!loadWindows(mon.ws, false)) return 1;
    const cur = findAddr(abuf[0..alen]);

    var ox = mon.r.x + @divTrunc(mon.r.w, 2);
    var oy = mon.r.y + @divTrunc(mon.r.h, 2);
    if (cur) |ci| {
        const c = &g_wins[ci];
        ox = c.x + @divTrunc(c.w, 2);
        oy = c.y + @divTrunc(c.h, 2);
    }

    // проход 0: ближайшее окно строго в нужной полуплоскости (поперечное смещение штрафуется ×2);
    // проход 1 (если ничего нет): «заворачиваем» к самому дальнему окну с противоположной стороны
    var best: ?usize = null;
    var best_score: i64 = 0;
    var pass: u8 = 0;
    while (pass < 2 and best == null) : (pass += 1) {
        for (g_wins[0..g_nwin], 0..) |*w, i| {
            if (cur != null and cur.? == i) continue;
            const dx = (w.x + @divTrunc(w.w, 2)) - ox;
            const dy = (w.y + @divTrunc(w.h, 2)) - oy;
            const prim: i64 = switch (d) {
                .right => dx,
                .left => -dx,
                .down => dy,
                .up => -dy,
            };
            const sec: i64 = switch (d) {
                .left, .right => iabs(dy),
                .up, .down => iabs(dx),
            };
            if (pass == 0 and prim <= 0) continue;
            const score: i64 = if (pass == 0) prim + 2 * sec else 2 * sec - prim;
            if (best == null or score < best_score) {
                best = i;
                best_score = score;
            }
        }
    }
    const bi = best orelse return 0;
    return focusTarget(mon, bi);
}

var g_order: [MAX_WIN]u16 = undefined;

/// Порядок обхода: слева направо (по центру окна), при равенстве — сверху вниз.
fn lessWin(a: u16, b: u16) bool {
    const wa = &g_wins[a];
    const wb = &g_wins[b];
    const ax = wa.x + @divTrunc(wa.w, 2);
    const bx = wb.x + @divTrunc(wb.w, 2);
    if (ax != bx) return ax < bx;
    return (wa.y + @divTrunc(wa.h, 2)) < (wb.y + @divTrunc(wb.h, 2));
}

fn cmdCycle(which: []const u8) u8 {
    const fwd: bool = if (eqi(which, "next")) true else if (eqi(which, "prev")) false else return usageErr();
    const mon = loadMonitor() orelse return 1;
    var abuf: [24]u8 = undefined;
    const alen = readActiveAddr(&abuf);
    if (!loadWindows(mon.ws, false)) return 1;
    if (g_nwin == 0) return 0;

    var i: usize = 0;
    while (i < g_nwin) : (i += 1) g_order[i] = @intCast(i);
    i = 1;
    while (i < g_nwin) : (i += 1) { // сортировка вставками
        const v = g_order[i];
        var j: usize = i;
        while (j > 0 and lessWin(v, g_order[j - 1])) : (j -= 1) {
            g_order[j] = g_order[j - 1];
        }
        g_order[j] = v;
    }

    var pos: ?usize = null;
    if (findAddr(abuf[0..alen])) |ci| {
        for (g_order[0..g_nwin], 0..) |o, k| {
            if (o == ci) pos = k;
        }
    }
    const n = g_nwin;
    const target_pos: usize = if (pos) |p|
        (if (fwd) (p + 1) % n else (p + n - 1) % n)
    else
        (if (fwd) 0 else n - 1);
    return focusTarget(mon, g_order[target_pos]);
}

// ════════════════════════════════════════════════════════════════════════════
// Pack: randomized, compact, collision-free packing floating windows
// ════════════════════════════════════════════════════════════════════════════

const PACK_GAP: i64 = 8;
var g_pack_order: [MAX_WIN]u16 = undefined;
var g_pack_rng: u64 = 1;

fn packRandom() u64 {
    // xorshift64*: no allocation, new seed for every process invocation.
    g_pack_rng ^= g_pack_rng >> 12;
    g_pack_rng ^= g_pack_rng << 25;
    g_pack_rng ^= g_pack_rng >> 27;
    return g_pack_rng *% 0x2545F4914F6CDD1D;
}

fn packRandomRange(min_value: i64, max_value: i64) i64 {
    if (max_value <= min_value) return min_value;
    const span: u64 = @intCast(max_value - min_value + 1);
    return min_value + @as(i64, @intCast(packRandom() % span));
}

fn packLarger(a: u16, b: u16) bool {
    const wa = &g_wins[a];
    const wb = &g_wins[b];
    const aa = @as(i128, wa.w) * @as(i128, wa.h);
    const ab = @as(i128, wb.w) * @as(i128, wb.h);
    // Important: return false for equal areas. Insertion sort is stable,
    // so the random shuffle order of equal-sized windows is preserved.
    return aa > ab;
}

fn packOverlaps(x: i64, y: i64, w: i64, h: i64, placed: usize) bool {
    for (0..placed) |j| {
        const other = &g_wins[g_pack_order[j]];
        if (x + w + PACK_GAP <= other.x or
            other.x + other.w + PACK_GAP <= x or
            y + h + PACK_GAP <= other.y or
            other.y + other.h + PACK_GAP <= y) continue;
        return true;
    }
    return false;
}

fn packOverlapLength(a0: i64, a1: i64, b0: i64, b1: i64) i64 {
    return @max(@as(i64, 0), @min(a1, b1) - @max(a0, b0));
}

const PackSearch = struct {
    placed: usize,
    min_x: i64,
    min_y: i64,
    max_x: i64,
    max_y: i64,
    found: bool = false,
    best_x: i64 = 0,
    best_y: i64 = 0,
    best_score: i128 = std.math.maxInt(i128),

    fn consider(self: *PackSearch, x: i64, y: i64, win: *const Win, contact: i64) void {
        if (contact <= 0) return;
        if (packOverlaps(x, y, win.w, win.h, self.placed)) return;

        const left = @min(self.min_x, x);
        const top = @min(self.min_y, y);
        const right = @max(self.max_x, x + win.w);
        const bottom = @max(self.max_y, y + win.h);
        const bw: i128 = @intCast(right - left);
        const bh: i128 = @intCast(bottom - top);
        const imbalance = if (bw > bh) bw - bh else bh - bw;

        // Prefer a compact, roughly square bounding box. The balance penalty
        // is what prevents the composition from growing into a long row/column.
        const area_score = bw * bh * 2;
        const shape_score = imbalance * imbalance * 2;

        const old_cx = self.min_x + @divTrunc(self.max_x - self.min_x, 2);
        const old_cy = self.min_y + @divTrunc(self.max_y - self.min_y, 2);
        const new_cx = x + @divTrunc(win.w, 2);
        const new_cy = y + @divTrunc(win.h, 2);
        const center_distance: i128 = @intCast(iabs(new_cx - old_cx) + iabs(new_cy - old_cy));

        // Prefer a meaningful shared edge, not a 1px corner touch.
        const contact_bonus: i128 = @as(i128, @intCast(contact)) * 1024;
        // Small noise breaks near-ties; placement candidates and the seed also
        // vary, so every invocation can produce a different composition.
        const noise: i128 = @intCast(packRandom() % 65536);
        const score = area_score + shape_score + center_distance * 64 + noise - contact_bonus;

        if (!self.found or score < self.best_score) {
            self.found = true;
            self.best_score = score;
            self.best_x = x;
            self.best_y = y;
        }
    }
};

/// Offer positions flush against all four sides of an already placed window.
/// Every candidate has exactly PACK_GAP on the anchor side and a positive
/// shared edge. This prevents arbitrary empty space between neighboring windows.
fn packConsiderAround(search: *PackSearch, anchor: *const Win, win: *const Win) void {
    const right_x = anchor.x + anchor.w + PACK_GAP;
    const left_x = anchor.x - win.w - PACK_GAP;
    const below_y = anchor.y + anchor.h + PACK_GAP;
    const above_y = anchor.y - win.h - PACK_GAP;

    const top_y = anchor.y;
    const bottom_y = anchor.y + anchor.h - win.h;
    const centered_y = anchor.y + @divTrunc(anchor.h - win.h, 2);
    const random_y = packRandomRange(anchor.y - win.h + 1, anchor.y + anchor.h - 1);

    const left_x_aligned = anchor.x;
    const right_x_aligned = anchor.x + anchor.w - win.w;
    const centered_x = anchor.x + @divTrunc(anchor.w - win.w, 2);
    const random_x = packRandomRange(anchor.x - win.w + 1, anchor.x + anchor.w - 1);

    const y_values = [_]i64{ top_y, bottom_y, centered_y, random_y };
    for (y_values) |y| {
        const contact = packOverlapLength(y, y + win.h, anchor.y, anchor.y + anchor.h);
        search.consider(right_x, y, win, contact);
        search.consider(left_x, y, win, contact);
    }

    const x_values = [_]i64{ left_x_aligned, right_x_aligned, centered_x, random_x };
    for (x_values) |x| {
        const contact = packOverlapLength(x, x + win.w, anchor.x, anchor.x + anchor.w);
        search.consider(x, below_y, win, contact);
        search.consider(x, above_y, win, contact);
    }
}

/// Build one connected cluster by attaching each new window to an existing
/// one. Candidate scoring favors a compact, balanced silhouette and longer
/// shared edges. Window dimensions are never modified.
fn calculatePackLayout(mon: Mon) void {
    if (g_nwin == 0) return;

    const pid: u64 = @intCast(linux.syscall0(.getpid));
    g_pack_rng = @as(u64, @bitCast(nowMs())) ^
        (@as(u64, @intCast(g_nwin)) *% 0x9E3779B97F4A7C15) ^
        (pid *% 0xD6E8FEB86659FD93);
    if (g_pack_rng == 0) g_pack_rng = 0xA0761D6478BD642F;

    for (0..g_nwin) |i| g_pack_order[i] = @intCast(i);

    // Shuffle, then stably sort by area (largest first).
    var shuffle_i = g_nwin;
    while (shuffle_i > 1) {
        shuffle_i -= 1;
        const j: usize = @intCast(packRandom() % (shuffle_i + 1));
        const tmp = g_pack_order[shuffle_i];
        g_pack_order[shuffle_i] = g_pack_order[j];
        g_pack_order[j] = tmp;
    }
    var i: usize = 1;
    while (i < g_nwin) : (i += 1) {
        const value = g_pack_order[i];
        var j = i;
        while (j > 0 and packLarger(value, g_pack_order[j - 1])) : (j -= 1) {
            g_pack_order[j] = g_pack_order[j - 1];
        }
        g_pack_order[j] = value;
    }

    // Pick a random seed among the four largest windows. This changes the
    // overall shape between runs without making later placement unstable.
    const seed_choices = @min(g_nwin, @as(usize, 4));
    const seed_pos: usize = @intCast(packRandom() % seed_choices);
    const seed = g_pack_order[seed_pos];
    var shift = seed_pos;
    while (shift > 0) : (shift -= 1) g_pack_order[shift] = g_pack_order[shift - 1];
    g_pack_order[0] = seed;

    const center_x = mon.r.x + @divTrunc(mon.r.w, 2);
    const center_y = mon.r.y + @divTrunc(mon.r.h, 2);

    const first = &g_wins[g_pack_order[0]];
    first.x = center_x - @divTrunc(first.w, 2);
    first.y = center_y - @divTrunc(first.h, 2);

    var min_x = first.x;
    var min_y = first.y;
    var max_x = first.x + first.w;
    var max_y = first.y + first.h;

    for (1..g_nwin) |placed| {
        const win = &g_wins[g_pack_order[placed]];
        var search = PackSearch{
            .placed = placed,
            .min_x = min_x,
            .min_y = min_y,
            .max_x = max_x,
            .max_y = max_y,
        };

        // Build candidates from every placed window, not from random points
        // in a large square. Thus a chosen position is always anchored to the
        // existing cluster rather than floating tens/hundreds of pixels away.
        for (0..placed) |j| {
            const anchor = &g_wins[g_pack_order[j]];
            packConsiderAround(&search, anchor, win);
        }

        if (search.found) {
            win.x = search.best_x;
            win.y = search.best_y;
        } else {
            // Guaranteed free and still connected fallback: place to the right
            // of a rightmost window, aligned to its y. Since max_x is the right
            // edge of every placed window, this cannot collide with any of them.
            var rightmost = &g_wins[g_pack_order[0]];
            for (1..placed) |j| {
                const candidate = &g_wins[g_pack_order[j]];
                if (candidate.x + candidate.w > rightmost.x + rightmost.w) rightmost = candidate;
            }
            win.x = max_x + PACK_GAP;
            win.y = rightmost.y;
        }

        min_x = @min(min_x, win.x);
        min_y = @min(min_y, win.y);
        max_x = @max(max_x, win.x + win.w);
        max_y = @max(max_y, win.y + win.h);
    }

    // Keep the entire composition centered on the active monitor.
    const shift_x = center_x - (min_x + @divTrunc(max_x - min_x, 2));
    const shift_y = center_y - (min_y + @divTrunc(max_y - min_y, 2));
    for (g_wins[0..g_nwin]) |*w| {
        w.x += shift_x;
        w.y += shift_y;
    }
}


fn cmdPack() u8 {
    const mon = loadMonitor() orelse {
        log("нет данных о мониторах", .{});
        return 1;
    };
    if (!loadWindows(mon.ws, true)) return 1;
    if (g_nwin == 0) {
        log("на текущем workspace нет подходящих floating-окон для pack", .{});
        return 0;
    }
    calculatePackLayout(mon);
    emitMoves(false, "");
    return 0;
}

fn cmdToggleAll() u8 {
    const mon = loadMonitor() orelse return 1;

    // В global-режиме список — это исключения. В обычном режиме — включённые workspace.
    var state = loadCanvasState();
    const was_on = canvasEnabled(&state, mon.ws);
    if (state.all) {
        if (was_on) {
            canvasAdd(&state, mon.ws); // выключить только этот workspace
        } else {
            canvasRemove(&state, mon.ws); // вернуть его в глобальный режим
        }
    } else if (was_on) {
        canvasRemove(&state, mon.ws);
    } else {
        canvasAdd(&state, mon.ws);
    }
    saveCanvasState(&state);

    if (!loadWindows(mon.ws, false)) return 1;
    if (g_nwin == 0) return 0;
    const action = if (was_on) "disable" else "enable";
    var b = Buf{ .data = &g_cmd };
    b.raw("/eval for _,a in ipairs({");
    for (g_wins[0..g_nwin]) |*w| {
        b.put("'{s}',", .{w.address()});
    }
    b.put("}}) do hl.dispatch(hl.dsp.window.float({{action='{s}',window='address:'..a}})) end", .{action});
    sendBuf(&b);
    return 0;
}

fn cmdMove(dir_s: []const u8, step_s: ?[]const u8, force_tiled: bool) u8 {
    const d = parseDir(dir_s) orelse return usageErr();
    const step: i64 = if (step_s) |s| (std.fmt.parseInt(i64, s, 10) catch 100) else 100;
    var floating = false;
    if (!force_tiled) {
        const r = request("j/activewindow") orelse return 1;
        floating = asBool(getKey(r, "floating")) orelse false;
    }
    var b = Buf{ .data = &g_cmd };
    if (floating) {
        b.put("/dispatch hl.dsp.window.move({{ x = {d}, y = {d}, relative = true }})", .{ dirDx(d, step), dirDy(d, step) });
    } else {
        b.put("/dispatch hl.dsp.window.move({{ direction = '{s}' }})", .{dirName(d)});
    }
    sendBuf(&b);
    return 0;
}

fn cmdResize(dir_s: []const u8, step_s: ?[]const u8) u8 {
    const d = parseDir(dir_s) orelse return usageErr();
    const step: i64 = if (step_s) |s| (std.fmt.parseInt(i64, s, 10) catch 100) else 100;
    var b = Buf{ .data = &g_cmd };
    b.put("/dispatch hl.dsp.window.resize({{ x = {d}, y = {d}, relative = true }})", .{ dirDx(d, step), dirDy(d, step) });
    sendBuf(&b);
    return 0;
}

fn argOpt(i: usize) ?[]const u8 {
    return if (g_nargs > i) g_args[i] else null;
}

pub fn main() void {
    loadProcInfo();
    if (g_nargs < 2) exit(usageErr());
    const cmd = g_args[1];
    if (eqi(cmd, "-h") or eqi(cmd, "--help") or eqi(cmd, "help")) {
        _ = writeAll(1, USAGE);
        exit(0);
    }
    if (!initPaths()) exit(1);

    const code: u8 = blk: {
        if (std.mem.eql(u8, cmd, "daemon")) break :blk runDaemon();
        if (std.mem.eql(u8, cmd, "toggle-all")) break :blk cmdToggleAll();
        if (std.mem.eql(u8, cmd, "pack")) break :blk cmdPack();
        const dir = argOpt(2) orelse break :blk usageErr();
        if (std.mem.eql(u8, cmd, "nav")) break :blk cmdNav(dir);
        if (std.mem.eql(u8, cmd, "cycle")) break :blk cmdCycle(dir);
        if (std.mem.eql(u8, cmd, "move")) break :blk cmdMove(dir, argOpt(3), false);
        if (std.mem.eql(u8, cmd, "move-tiled")) break :blk cmdMove(dir, null, true);
        if (std.mem.eql(u8, cmd, "resize")) break :blk cmdResize(dir, argOpt(3));
        break :blk usageErr();
    };
    exit(code);
}

// ════════════════════════════════════════════════════════════════════════════
// Тесты разборщика JSON:  zig test src/main.zig
// ════════════════════════════════════════════════════════════════════════════

test "json helpers" {
    const s =
        \\[{"address":"0x1","at":[10,-20],"workspace":{"id":3,"name":"3"},"title":"a \"address\":\"evil\" {x}","floating":true},
        \\ {"address":"0x2","at":[1,2],"workspace":{"id":4,"name":"4"}}]
    ;
    var it = ArrIter.init(s);
    const o1 = it.next().?;
    try std.testing.expectEqualStrings("0x1", asStr(getKey(o1, "address")).?);
    try std.testing.expectEqual(@as(?i64, -20), arrInt(getKey(o1, "at"), 1));
    try std.testing.expectEqual(@as(?i64, 3), asInt(getKey(getKey(o1, "workspace").?, "id")));
    try std.testing.expectEqual(@as(?bool, true), asBool(getKey(o1, "floating")));
    const o2 = it.next().?;
    try std.testing.expectEqualStrings("0x2", asStr(getKey(o2, "address")).?);
    try std.testing.expect(getKey(o2, "floating") == null);
    try std.testing.expect(it.next() == null);
}


test "pack layout keeps window sizes and enforces gap" {
    g_nwin = 4;
    g_wins[0] = Win{ .addr = undefined, .alen = 0, .x = 20, .y = 30, .w = 720, .h = 480, .rx = 20, .ry = 30, .floating = true };
    g_wins[1] = Win{ .addr = undefined, .alen = 0, .x = 40, .y = 50, .w = 420, .h = 700, .rx = 40, .ry = 50, .floating = true };
    g_wins[2] = Win{ .addr = undefined, .alen = 0, .x = 60, .y = 70, .w = 560, .h = 360, .rx = 60, .ry = 70, .floating = true };
    g_wins[3] = Win{ .addr = undefined, .alen = 0, .x = 80, .y = 90, .w = 300, .h = 240, .rx = 80, .ry = 90, .floating = true };
    const expected_sizes = [_]Rect{
        .{ .x = 0, .y = 0, .w = 720, .h = 480 },
        .{ .x = 0, .y = 0, .w = 420, .h = 700 },
        .{ .x = 0, .y = 0, .w = 560, .h = 360 },
        .{ .x = 0, .y = 0, .w = 300, .h = 240 },
    };
    calculatePackLayout(.{ .r = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .ws = 1 });
    for (0..g_nwin) |i| {
        try std.testing.expectEqual(expected_sizes[i].w, g_wins[i].w);
        try std.testing.expectEqual(expected_sizes[i].h, g_wins[i].h);
        for (i + 1..g_nwin) |j| {
            const a = &g_wins[i];
            const b = &g_wins[j];
            const separated =
                a.x + a.w + PACK_GAP <= b.x or
                b.x + b.w + PACK_GAP <= a.x or
                a.y + a.h + PACK_GAP <= b.y or
                b.y + b.h + PACK_GAP <= a.y;
            try std.testing.expect(separated);
        }
    }
}

test "canvas local workspace state" {
    var state = CanvasState{};
    try std.testing.expect(!canvasEnabled(&state, 2));
    canvasAdd(&state, 2);
    try std.testing.expect(canvasEnabled(&state, 2));
    try std.testing.expect(!canvasEnabled(&state, 3));
    canvasRemove(&state, 2);
    try std.testing.expect(!canvasEnabled(&state, 2));
}

test "canvas global workspace exceptions" {
    var state = CanvasState{ .all = true };
    try std.testing.expect(canvasEnabled(&state, 1));
    canvasAdd(&state, 3);
    try std.testing.expect(!canvasEnabled(&state, 3));
    try std.testing.expect(canvasEnabled(&state, 4));
    canvasRemove(&state, 3);
    try std.testing.expect(canvasEnabled(&state, 3));
}

test "window size argument" {
    try std.testing.expect(parseWindowSize("800x600"));
    try std.testing.expectEqual(@as(i64, 800), g_size_w);
    try std.testing.expectEqual(@as(i64, 600), g_size_h);
    try std.testing.expect(g_size_enabled);
}
