const std = @import("std");
const linux = std.os.linux;

// ============================================================================
// Low-level layer: raw syscalls (independent of std.fs/std.io changes between Zig versions)
// ============================================================================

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

/// Builds a null-terminated C string in buf; returns null if it does not fit.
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

// Read arguments and environment from /proc to avoid std.process version differences.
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

// ============================================================================
// Hyprland IPC: .socket.sock (request-response) and .socket2.sock (events).
// The socket is handled synchronously; an open connection can block Hyprland
// for up to 5 seconds, so each connection is opened just before a request and
// closed immediately after the response.
// ============================================================================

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

/// Returns an fd or a negative errno.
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

/// Sends one request and reads the response until EOF. The returned slice points
/// into a shared buffer, so parse it before the next call to request().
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

// Request builder backed by a static buffer.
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

// ============================================================================
// Minimal JSON parser for j/clients, j/monitors, and j/activewindow responses.
// It skips strings (including escapes) and nested objects, so a window title
// such as {"address":"x"} cannot be mistaken for an actual top-level field.
// ============================================================================

fn isWs(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

fn skipWs(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and isWs(s[i])) i += 1;
    return i;
}

/// Requires s[from] == '"'; returns the index immediately after the closing quote.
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

/// Returns a top-level object field as a raw slice (number, quoted string, object, or array).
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

/// Returns an unquoted string. Escape sequences are not decoded because window
/// addresses such as 0x55d0c8a1f2b0 do not require it.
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

/// Iterator over the elements of a top-level JSON array.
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

// ============================================================================
// Monitor and window model
// ============================================================================

const Rect = struct { x: i64, y: i64, w: i64, h: i64 };
const Mon = struct { r: Rect, ws: i64 };

const MAX_WIN = 4096;

const Win = struct {
    addr: [24]u8 = undefined,
    alen: usize = 0,
    // Virtual position (where the window should be) and size.
    x: i64 = 0,
    y: i64 = 0,
    w: i64 = 0,
    h: i64 = 0,
    // Actual compositor position (used to cull off-screen windows).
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

/// Returns the focused monitor, or the first monitor if none is marked as focused.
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

/// Fills g_wins with windows from workspace ws.
/// only_floating = true: include only floating, unpinned, non-fullscreen windows (for panning).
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

// ============================================================================
// Send window moves in ONE request for the entire batch (a Lua eval loop)
// ============================================================================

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

/// Applies every difference between a window's virtual and actual compositor positions.
/// only_visible = true skips windows that are far off-screen both before and after the move.
/// extra is additional Lua code executed in the same request (for example, to focus a window).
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

// ============================================================================
// Daemon: read mouse and keyboard input through evdev and pan the canvas
// ============================================================================

var g_speed: f64 = 1.6;
var g_invert = false;
var g_cull = true;
var g_flush_ms: i64 = 8;
// Required modifiers: [super, alt, ctrl, shift].
var g_req_mods: [4]bool = .{ true, false, false, true }; // super+shift
// Key states: [superL, superR, altL, altR, ctrlL, ctrlR, shiftL, shiftR].
var g_keys: [8]bool = @splat(false);

// Whether the left mouse button must be held (BTN_LEFT = 272).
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
    panFlush(true); // Apply the final positions of all deferred windows.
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
            // Device disappeared (ENODEV): close it and reset any stuck modifier states.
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
            // 64-bit struct input_event: timeval (16 bytes) + type (2) + code (2) + value (4).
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

// Canvas mode state.
// Legacy format: "3 4" means Canvas is enabled only on workspaces 3 and 4.
// Global format: "* !3 !4" means Canvas is enabled everywhere except workspaces 3 and 4.
// This lets toggle-all disable only the current workspace without clearing the global mode.
// File: $XDG_RUNTIME_DIR/infinite-canvas.mode.

const CanvasState = struct {
    all: bool = false,
    // In local mode, this is the list of enabled workspaces. In global mode, it is the exclusion list.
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
        // In the legacy format, numbers identify enabled workspaces. In global mode,
        // only entries prefixed with ! are kept, so stale tokens do not become exclusions.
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

/// Enables Canvas for already-open windows on every workspace when started with --all-workspaces.
/// New windows are handled separately by the openwindow event. Existing window sizes are unchanged.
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

/// Handles a window that has appeared on or been moved to a workspace.
/// The size is applied only for openwindow, not for existing windows moved between workspaces.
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

/// Reads events from socket2 and parses them line by line. false means Hyprland closed the connection (and exited).
fn processEvents(fd: isize) bool {
    while (true) {
        if (g_ev_len >= g_ev_buf.len) g_ev_len = 0; // Discard data without a newline.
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
    // Keep the fd open intentionally: the lock remains held for the lifetime of the process.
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
            // Compatibility with the original syntax: `daemon 1.6`.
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
        // Do not leave global mode enabled if the daemon is next started without the flag.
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
                if (!processEvents(s2)) return 0; // Hyprland has exited; terminate the daemon.
            }
            var i: usize = 0;
            while (i < g_devs.len) : (i += 1) {
                if (g_pfds[i + 1].revents != 0 and g_devs[i] >= 0) readDevice(i);
            }
        }

        if (g_active and g_dirty and nowMs() - g_last_flush >= g_flush_ms) panFlush(false);
    }
}

// ============================================================================
// One-shot commands (for key bindings)
// ============================================================================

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
    \\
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

/// Copies the active window address into buf; returns its length (0 if there is no active window).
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

/// Focuses g_wins[bi]. If it is floating, first shift the entire canvas so
/// the window ends up centered on the monitor. Everything is sent in one request.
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
    // Focus first, then raise the window (the target is active after focusing).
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

    // Pass 0: nearest window strictly in the requested half-plane (perpendicular offset is penalized by ×2).
    // Pass 1 (if none is found): wrap around to the farthest window on the opposite side.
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

/// Traversal order: left to right by window center; ties are ordered from top to bottom.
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
    while (i < g_nwin) : (i += 1) { // Insertion sort.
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

// ============================================================================
// Pack: collision-free compaction on an unbounded canvas
// ============================================================================

const PACK_GAP: i64 = 8;
const PACK_RESOLVE_PASSES: usize = 256;
const PACK_COMPACT_PASSES: usize = 96;

const PackOrigin = struct { x: i64, y: i64 };
var g_pack_orig: [MAX_WIN]PackOrigin = undefined;
var g_pack_order: [MAX_WIN]u16 = undefined;

fn packOriginalCenter(i: usize, horizontal: bool) i64 {
    const pos = if (horizontal) g_pack_orig[i].x else g_pack_orig[i].y;
    const size = if (horizontal) g_wins[i].w else g_wins[i].h;
    return pos + @divTrunc(size, 2);
}

fn packCurrentCenter(i: usize, horizontal: bool) i64 {
    const pos = if (horizontal) g_wins[i].x else g_wins[i].y;
    const size = if (horizontal) g_wins[i].w else g_wins[i].h;
    return pos + @divTrunc(size, 2);
}

fn packOriginalCompare(i: usize, j: usize, horizontal: bool) i8 {
    const a = packOriginalCenter(i, horizontal);
    const b = packOriginalCenter(j, horizontal);
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
}

fn packBefore(i: usize, j: usize, horizontal: bool) bool {
    const cmp = packOriginalCompare(i, j, horizontal);
    if (cmp != 0) return cmp < 0;
    const a = if (horizontal) g_pack_orig[i].x else g_pack_orig[i].y;
    const b = if (horizontal) g_pack_orig[j].x else g_pack_orig[j].y;
    if (a != b) return a < b;
    return i < j;
}

fn packBeforeCurrent(i: usize, j: usize, horizontal: bool) bool {
    const a = packCurrentCenter(i, horizontal);
    const b = packCurrentCenter(j, horizontal);
    if (a != b) return a < b;
    return packBefore(i, j, horizontal);
}

fn packLessOriginal(a_raw: u16, b_raw: u16) bool {
    const a: usize = @intCast(a_raw);
    const b: usize = @intCast(b_raw);
    const ax = packOriginalCenter(a, true);
    const bx = packOriginalCenter(b, true);
    if (ax != bx) return ax < bx;
    const ay = packOriginalCenter(a, false);
    const by = packOriginalCenter(b, false);
    if (ay != by) return ay < by;

    const aa = g_wins[a].address();
    const ba = g_wins[b].address();
    var k: usize = 0;
    while (k < @min(aa.len, ba.len)) : (k += 1) {
        if (aa[k] != ba[k]) return aa[k] < ba[k];
    }
    if (aa.len != ba.len) return aa.len < ba.len;
    return a < b;
}

fn packAxisGapSeparated(a_pos: i64, a_size: i64, b_pos: i64, b_size: i64) bool {
    return a_pos + a_size + PACK_GAP <= b_pos or
        b_pos + b_size + PACK_GAP <= a_pos;
}

fn packRectsSeparated(
    ax: i64, ay: i64, aw: i64, ah: i64,
    bx: i64, by: i64, bw: i64, bh: i64,
) bool {
    return packAxisGapSeparated(ax, aw, bx, bw) or
        packAxisGapSeparated(ay, ah, by, bh);
}

fn packPairSeparated(i: usize, j: usize) bool {
    const a = &g_wins[i];
    const b = &g_wins[j];
    return packRectsSeparated(a.x, a.y, a.w, a.h, b.x, b.y, b.w, b.h);
}

/// Returns the required separation along one axis. The side is chosen from the
/// pair's current centers, using the original geometry as a stable tie-break.
fn packRequiredSeparation(i: usize, j: usize, horizontal: bool) i64 {
    const before = if (packBeforeCurrent(i, j, horizontal)) i else j;
    const after = if (before == i) j else i;
    const a = &g_wins[before];
    const b = &g_wins[after];
    if (horizontal) return @max(@as(i64, 0), a.x + a.w + PACK_GAP - b.x);
    return @max(@as(i64, 0), a.y + a.h + PACK_GAP - b.y);
}

/// Separate a pair on one axis. Half of the correction is applied to each
/// window, so they move apart without dragging only one window unnecessarily.
fn packTryPairAxis(i: usize, j: usize, horizontal: bool) bool {
    const before = if (packBeforeCurrent(i, j, horizontal)) i else j;
    const after = if (before == i) j else i;
    const need = packRequiredSeparation(i, j, horizontal);
    if (need <= 0) return false;

    const before_shift = @divTrunc(need, 2);
    const after_shift = need - before_shift;
    if (horizontal) {
        g_wins[before].x -= before_shift;
        g_wins[after].x += after_shift;
    } else {
        g_wins[before].y -= before_shift;
        g_wins[after].y += after_shift;
    }
    return true;
}

fn packTryResolvePair(i: usize, j: usize) bool {
    const need_x = packRequiredSeparation(i, j, true);
    const need_y = packRequiredSeparation(i, j, false);
    if (need_x < need_y) return packTryPairAxis(i, j, true);
    if (need_y < need_x) return packTryPairAxis(i, j, false);

    // Break exact ties deterministically, alternating axes by pair.
    return packTryPairAxis(i, j, (i + j) % 2 == 1);
}

fn packAllPairsSeparated() bool {
    for (0..g_nwin) |i| {
        for (i + 1..g_nwin) |j| {
            if (!packPairSeparated(i, j)) return false;
        }
    }
    return true;
}

/// Resolve intersections. There are deliberately no monitor bounds here:
/// the canvas is unbounded, and a correction may move a window off-screen.
fn packResolveOverlaps() bool {
    var pass: usize = 0;
    while (pass < PACK_RESOLVE_PASSES) : (pass += 1) {
        var changed = false;
        for (g_pack_order[0..g_nwin], 0..) |raw_i, oi| {
            const i: usize = @intCast(raw_i);
            var oj = oi + 1;
            while (oj < g_nwin) : (oj += 1) {
                const j: usize = @intCast(g_pack_order[oj]);
                if (packPairSeparated(i, j)) continue;
                if (packTryResolvePair(i, j)) changed = true;
            }
        }
        if (packAllPairsSeparated()) return true;
        if (!changed) return false;
    }
    return packAllPairsSeparated();
}

/// Move a window toward the pack anchor, stopping at the first other window
/// that would violate the 8px gap. This prevents jumping through obstacles.
fn packMoveTowardAnchor(i: usize, horizontal: bool, target: i64) bool {
    const w = &g_wins[i];
    const current = if (horizontal) w.x else w.y;
    if (current == target) return false;
    var destination = target;

    for (g_wins[0..g_nwin], 0..) |*other, j| {
        if (j == i) continue;

        if (horizontal) {
            // An existing 8px vertical gap means horizontal movement cannot create a collision.
            if (packAxisGapSeparated(w.y, w.h, other.y, other.h)) continue;

            if (target > current) {
                if (current + w.w + PACK_GAP <= other.x) {
                    destination = @min(destination, other.x - PACK_GAP - w.w);
                } else if (other.x + other.w + PACK_GAP > current) {
                    return false;
                }
            } else {
                if (other.x + other.w + PACK_GAP <= current) {
                    destination = @max(destination, other.x + other.w + PACK_GAP);
                } else if (current + w.w + PACK_GAP > other.x) {
                    return false;
                }
            }
        } else {
            // Symmetric check for vertical movement.
            if (packAxisGapSeparated(w.x, w.w, other.x, other.w)) continue;

            if (target > current) {
                if (current + w.h + PACK_GAP <= other.y) {
                    destination = @min(destination, other.y - PACK_GAP - w.h);
                } else if (other.y + other.h + PACK_GAP > current) {
                    return false;
                }
            } else {
                if (other.y + other.h + PACK_GAP <= current) {
                    destination = @max(destination, other.y + other.h + PACK_GAP);
                } else if (current + w.h + PACK_GAP > other.y) {
                    return false;
                }
            }
        }
    }

    if (destination == current) return false;
    if (horizontal) {
        g_wins[i].x = destination;
    } else {
        g_wins[i].y = destination;
    }
    return true;
}

/// Deterministically compact windows around the center of the original group.
/// The anchor is derived from the windows themselves, never from a monitor.
fn calculatePackLayout() bool {
    if (g_nwin == 0) return true;

    var min_x: i64 = 0;
    var min_y: i64 = 0;
    var max_x: i64 = 0;
    var max_y: i64 = 0;

    for (0..g_nwin) |i| {
        const w = &g_wins[i];
        if (w.w <= 0 or w.h <= 0) return false;
        g_pack_orig[i] = .{ .x = w.x, .y = w.y };
        g_pack_order[i] = @intCast(i);
        if (i == 0) {
            min_x = w.x;
            min_y = w.y;
            max_x = w.x + w.w;
            max_y = w.y + w.h;
        } else {
            min_x = @min(min_x, w.x);
            min_y = @min(min_y, w.y);
            max_x = @max(max_x, w.x + w.w);
            max_y = @max(max_y, w.y + w.h);
        }
    }

    const anchor_x = min_x + @divTrunc(max_x - min_x, 2);
    const anchor_y = min_y + @divTrunc(max_y - min_y, 2);

    // Stable ordering based on the original positions.
    var sort_i: usize = 1;
    while (sort_i < g_nwin) : (sort_i += 1) {
        const value = g_pack_order[sort_i];
        var j: usize = sort_i;
        while (j > 0 and packLessOriginal(value, g_pack_order[j - 1])) : (j -= 1) {
            g_pack_order[j] = g_pack_order[j - 1];
        }
        g_pack_order[j] = value;
    }

    if (!packResolveOverlaps()) {
        for (0..g_nwin) |i| {
            g_wins[i].x = g_pack_orig[i].x;
            g_wins[i].y = g_pack_orig[i].y;
        }
        return false;
    }

    // Pull every window toward the group's original center. A window stops
    // when another one blocks its path, leaving exactly the required gap.
    var pass: usize = 0;
    while (pass < PACK_COMPACT_PASSES) : (pass += 1) {
        var changed = false;
        for (g_pack_order[0..g_nwin]) |raw_i| {
            const i: usize = @intCast(raw_i);
            const tx = anchor_x - @divTrunc(g_wins[i].w, 2);
            const ty = anchor_y - @divTrunc(g_wins[i].h, 2);
            const dx = iabs(tx - g_wins[i].x);
            const dy = iabs(ty - g_wins[i].y);
            if (dx <= dy) {
                if (packMoveTowardAnchor(i, true, tx)) changed = true;
                if (packMoveTowardAnchor(i, false, ty)) changed = true;
            } else {
                if (packMoveTowardAnchor(i, false, ty)) changed = true;
                if (packMoveTowardAnchor(i, true, tx)) changed = true;
            }
        }
        if (!changed) break;
    }

    // A common translation does not alter any gap. Keep the packed group
    // centered at the place where the original group was located.
    min_x = g_wins[0].x;
    min_y = g_wins[0].y;
    max_x = g_wins[0].x + g_wins[0].w;
    max_y = g_wins[0].y + g_wins[0].h;
    for (g_wins[1..g_nwin]) |*w| {
        min_x = @min(min_x, w.x);
        min_y = @min(min_y, w.y);
        max_x = @max(max_x, w.x + w.w);
        max_y = @max(max_y, w.y + w.h);
    }
    const shift_x = anchor_x - (min_x + @divTrunc(max_x - min_x, 2));
    const shift_y = anchor_y - (min_y + @divTrunc(max_y - min_y, 2));
    for (g_wins[0..g_nwin]) |*w| {
        w.x += shift_x;
        w.y += shift_y;
    }

    if (!packAllPairsSeparated()) {
        for (0..g_nwin) |i| {
            g_wins[i].x = g_pack_orig[i].x;
            g_wins[i].y = g_pack_orig[i].y;
        }
        return false;
    }
    return true;
}

fn cmdPack() u8 {
    // Monitor data is used only to identify the focused workspace.
    // Its position and dimensions do not participate in packing.
    const mon = loadMonitor() orelse {
        log("нет данных о мониторах", .{});
        return 1;
    };
    if (!loadWindows(mon.ws, true)) return 1;
    if (g_nwin == 0) {
        log("на текущем workspace нет подходящих floating-окон для pack", .{});
        return 0;
    }
    if (!calculatePackLayout()) {
        log("pack не смог уплотнить окна; исходные позиции сохранены", .{});
        return 1;
    }
    emitMoves(false, "");
    return 0;
}

fn cmdToggleAll() u8 {
    const mon = loadMonitor() orelse return 1;

    // In global mode, the list contains exclusions. In local mode, it contains enabled workspaces.
    var state = loadCanvasState();
    const was_on = canvasEnabled(&state, mon.ws);
    if (state.all) {
        if (was_on) {
            canvasAdd(&state, mon.ws); // Disable only this workspace.
        } else {
            canvasRemove(&state, mon.ws); // Restore it to the global mode.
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
