//! #700 — Hyprland 이벤트 소켓 (`socket2`) 에서 "설정을 다시 읽었다" 를 듣는다.
//!
//! Hyprland 은 설정을 다시 읽으면 런타임 바인딩 (`hyprctl` 로 건 것) 을 모두 지우고, 끝나면
//! 이벤트 소켓에 `configreloaded>>` 한 줄을 보낸다 (Hyprland `lua/ConfigManager.cpp` 의
//! reload 경로). 설정 파일이나 거기서 불러온 파일이 바뀌어도 스스로 다시 읽으므로, 사용자가
//! 무엇을 고치든 우리 단축키가 사라질 수 있다. worker 가 이 소켓을 `poll` 해 그때 다시 건다.
//!
//! 이벤트 소켓은 `EVENT>>DATA\n` 줄의 흐름이다 (hyprland-wiki `IPC`). 창 제목도 DATA 에
//! 실리므로 **줄 머리**에서만 찾는다 — 제목에 같은 글자가 있어도 오판하지 않는다.
const std = @import("std");
const posix = std.posix;
const unix_socket = @import("unix_socket.zig");
const Runtime = @import("../../runtime.zig").Runtime;
const log = @import("../../log.zig");
const app_id = @import("../../app_id.zig");

const reload_line = "\nconfigreloaded>>";

/// #929 — 왼쪽 클릭마다 오는 신호의 이름. 클릭을 막지 않는 바인딩이 보낸다
/// (`shortcut_sync/linux.zig` 의 `ensureHyprlandClickSignal`). Hyprland 은 `custom>><이름>` 한 줄로 전한다.
pub const click_event = app_id.name ++ "-click";
const click_line = "\ncustom>>" ++ click_event ++ "\n";

/// 한 가지 줄을 찾는 자리. 앞선 읽기의 끝부분을 들고 있어, 이벤트 줄이 두 번의 `read` 에 걸쳐
/// 갈라져도 찾는다. 처음에는 `\n` 하나로 시작한다 — 흐름의 첫 줄도 줄 머리다.
fn Finder(comptime needle: []const u8) type {
    return struct {
        buf: [needle.len - 1]u8 = .{'\n'} ++ @as([needle.len - 2]u8, @splat(0)),
        len: usize = 1,

        fn scan(self: *@This(), chunk: []const u8) bool {
            var joined: [needle.len - 1 + 4096]u8 = undefined;
            const take = @min(chunk.len, 4096);
            @memcpy(joined[0..self.len], self.buf[0..self.len]);
            @memcpy(joined[self.len..][0..take], chunk[0..take]);
            const all = joined[0 .. self.len + take];
            const found = std.mem.find(u8, all, needle) != null;
            const keep = @min(all.len, self.buf.len);
            std.mem.copyForwards(u8, self.buf[0..keep], all[all.len - keep ..]);
            self.len = keep;
            return found;
        }
    };
}

pub const Events = struct {
    reload: Finder(reload_line) = .{},
    click: Finder(click_line) = .{},
};

pub const Seen = struct { reloaded: bool, clicked: bool };

fn eventSocketPath(rt: Runtime, buf: []u8) ?[]const u8 {
    const runtime_dir = rt.environ.getPosix("XDG_RUNTIME_DIR") orelse return null;
    const signature = rt.environ.getPosix("HYPRLAND_INSTANCE_SIGNATURE") orelse return null;
    return std.mem.print(buf, "{s}/hypr/{s}/.socket2.sock", .{ runtime_dir, signature }) catch null;
}

/// #701 — 지금 그리기로 연결한 compositor 가 Hyprland 인가. `sway_ipc.isSwayCompositor` 와
/// 같은 판정이다 — 환경변수가 있는지만 보지 않고, 이벤트 소켓의 주인 (`SO_PEERCRED` PID) 이
/// `wayland_fd` 의 상대와 같은 프로세스인지 본다. 로그아웃한 세션의 환경변수가 다음 세션에
/// 남아도 (systemd user 환경) 오판하지 않는다.
pub fn isHyprlandCompositor(rt: Runtime, wayland_fd: posix.fd_t) bool {
    var path_buf: [256]u8 = undefined;
    const path = eventSocketPath(rt, &path_buf) orelse return false;
    const fd = unix_socket.openSocket(posix.SOCK.CLOEXEC) catch return false;
    defer unix_socket.closeFd(fd);
    unix_socket.connect(fd, path) catch return false;
    const hyprland_pid = unix_socket.peerPid(fd) orelse return false;
    const compositor_pid = unix_socket.peerPid(wayland_fd) orelse return false;
    return hyprland_pid == compositor_pid;
}

/// 이벤트 소켓에 붙는다. Hyprland 이 아니거나 붙지 못하면 `null` (로그만 남긴다).
pub fn subscribeReload(rt: Runtime) ?posix.fd_t {
    if (rt.environ.getPosix("XDG_RUNTIME_DIR") == null or rt.environ.getPosix("HYPRLAND_INSTANCE_SIGNATURE") == null) return null;
    var path_buf: [256]u8 = undefined;
    const path = eventSocketPath(rt, &path_buf) orelse {
        log.appendLine("hyprland", "event socket path too long", .{});
        return null;
    };
    const fd = unix_socket.openSocket(posix.SOCK.CLOEXEC) catch |err| {
        log.appendLine("hyprland", "reload subscription failed: {s}", .{@errorName(err)});
        return null;
    };
    unix_socket.connect(fd, path) catch |err| {
        log.appendLine("hyprland", "reload subscription failed: {s} ({s})", .{ @errorName(err), path });
        unix_socket.closeFd(fd);
        return null;
    };
    log.appendLine("hyprland", "listening for config reloads", .{});
    return fd;
}

/// 소켓이 읽기 가능할 때 부른다. 받은 것 안에 reload · 클릭 줄이 있는지 돌려준다. 연결이 끊기면 error.
pub fn readEvents(fd: posix.fd_t, events: *Events) !Seen {
    var chunk: [4096]u8 = undefined;
    while (true) {
        const rc = posix.system.read(fd, &chunk, chunk.len);
        if (unix_socket.checkErr(rc)) |e| switch (e) {
            .INTR => continue,
            else => return error.HyprlandEventReadFailed,
        };
        const n: usize = @intCast(rc);
        if (n == 0) return error.HyprlandEventsClosed;
        return .{ .reloaded = events.reload.scan(chunk[0..n]), .clicked = events.click.scan(chunk[0..n]) };
    }
}

test "#700 the reload line is found at a line start, even across reads" {
    var f: Finder(reload_line) = .{};
    try std.testing.expect(f.scan("configreloaded>>\n"));

    f = .{};
    try std.testing.expect(!f.scan("activewindow>>foot,~\nconfigrel"));
    try std.testing.expect(f.scan("oaded>>\nworkspace>>1\n"));

    // 창 제목에 같은 글자가 있다 — 줄 머리가 아니므로 reload 가 아니다.
    f = .{};
    try std.testing.expect(!f.scan("activewindow>>foot,echo configreloaded>>\n"));
    try std.testing.expect(!f.scan("workspace>>2\n"));
}

test "#929 the click line is reported once and only for this build" {
    var f: Finder(click_line) = .{};
    try std.testing.expect(f.scan("custom>>" ++ click_event ++ "\n"));
    try std.testing.expect(!f.scan("workspace>>2\n"));
    try std.testing.expect(!f.scan("custom>>" ++ click_event ++ "-other\ncustom>>other-click\n"));
    try std.testing.expect(!f.scan("custom>>" ++ click_event));
    try std.testing.expect(f.scan("\n"));
}
