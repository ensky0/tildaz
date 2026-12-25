//! #932 — KDE Plasma 에서 본 창을 **일반 창** (xdg-shell) 으로 놓을 자리의 기준.
//!
//! layer-shell 창은 compositor 가 놓아 준다. 일반 창은 앱이 전역 좌표를 줘야 하는데
//! (`org_kde_plasma_surface.set_position`), 패널이 화면의 어디를 차지하는지는 Wayland 로 알 길이
//! 없다. 그래서 D-Bus 로 둘을 묻는다.
//!
//!   1. KWin — 커서가 있는 모니터의 이름 (`org.kde.KWin.activeOutputName`)
//!   2. plasmashell — 그 모니터의 패널을 뺀 영역
//!      (`org.kde.PlasmaShell.StrutManager.availableScreenRect`)
//!
//! Yakuake 가 같은 방법을 쓴다 (`MainWindow::getDesktopGeometry` · `toggleWindowState`).
//!
//! **표면을 만들 때마다 묻는다.** `StrutManager` 는 영역이 바뀌었다는 신호를 내지 않고, 커서가
//! 있는 모니터는 hotkey 를 누른 순간에 정해진다. 두 조회를 합쳐 0.1 ms 다 (2026-12-25 · KDE Plasma
//! 6.8.4 실측, #932).
//!
//! plasmashell 은 모르는 모니터 이름에도 오류 없이 기본 화면의 영역을 답한다 (같은 실측). 그래서
//! 이름을 못 얻으면 영역도 묻지 않는다.

const std = @import("std");
const dbus = @import("dbus.zig");
const log = @import("../../log.zig");

/// 전역 논리 좌표의 사각형.
pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

/// hotkey 가 이 시간만큼 늦어질 수 있어 짧게 둔다. plasmashell 이 잠깐 멈춰 있으면 (시작 직후 ·
/// 무거운 위젯) 넘길 수 있고, 그때는 호출부가 layer-shell 로 띄운다.
const query_timeout_ms: c_int = 250;

/// 커서가 있는 모니터의 패널을 뺀 영역. 못 얻으면 `null` — 호출부가 지금 방식 (layer-shell) 으로 남는다.
pub fn queryWorkArea(bus: *dbus.SessionBus) ?Rect {
    var name_buf: [128]u8 = undefined;
    const name = activeOutputName(bus, &name_buf) orelse return null;
    const rect = availableScreenRect(bus, name) orelse return null;
    if (rect.w <= 0 or rect.h <= 0) {
        log.appendLine("placement", "plasmashell returned an empty area for {s} ({d}x{d}) — ignored", .{ name, rect.w, rect.h });
        return null;
    }
    log.appendLineVerbose("placement", "work area on {s}: {d},{d} {d}x{d}", .{ name, rect.x, rect.y, rect.w, rect.h });
    return rect;
}

/// 영역 안에서 네 변의 여백을 뺀 사각형. 여백은 layer-shell 경로가 쓰는 것과 같은 값이다
/// (`Client.computeLayerLayout`) — 두 경로가 같은 자리에 뜨게 하는 한 줄이다.
pub fn rectInside(area: Rect, margin_top: i32, margin_right: i32, margin_bottom: i32, margin_left: i32) Rect {
    return .{
        .x = area.x + margin_left,
        .y = area.y + margin_top,
        .w = area.w - margin_left - margin_right,
        .h = area.h - margin_top - margin_bottom,
    };
}

fn activeOutputName(bus: *dbus.SessionBus, buf: []u8) ?[:0]const u8 {
    const call = bus.api.message_new_method_call("org.kde.KWin", "/KWin", "org.kde.KWin", "activeOutputName") orelse return null;
    defer bus.api.message_unref(call);
    const reply = sendBlocking(bus, call, "KWin activeOutputName") orelse return null;
    defer bus.api.message_unref(reply);

    var iter: dbus.DBusMessageIter = .{};
    if (bus.api.iter_init(reply, &iter) == 0 or bus.api.iter_get_arg_type(&iter) != dbus.dbus_type_string) return null;
    var name_c: ?[*:0]const u8 = null;
    bus.api.iter_get_basic(&iter, @ptrCast(&name_c));
    const name = std.mem.span(name_c orelse return null);
    if (name.len == 0 or name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn availableScreenRect(bus: *dbus.SessionBus, screen_name: [:0]const u8) ?Rect {
    const call = bus.api.message_new_method_call(
        "org.kde.plasmashell",
        "/StrutManager",
        "org.kde.PlasmaShell.StrutManager",
        "availableScreenRect",
    ) orelse return null;
    defer bus.api.message_unref(call);

    var args: dbus.DBusMessageIter = .{};
    bus.api.iter_init_append(call, &args);
    var name_c: [*:0]const u8 = screen_name.ptr;
    if (bus.api.iter_append_basic(&args, dbus.dbus_type_string, @ptrCast(&name_c)) == 0) return null;

    const reply = sendBlocking(bus, call, "plasmashell availableScreenRect") orelse return null;
    defer bus.api.message_unref(reply);

    // 답은 QRect 하나다 — `(iiii)` = x, y, width, height.
    var iter: dbus.DBusMessageIter = .{};
    if (bus.api.iter_init(reply, &iter) == 0 or bus.api.iter_get_arg_type(&iter) != dbus.dbus_type_struct) return null;
    var fields: dbus.DBusMessageIter = .{};
    bus.api.iter_recurse(&iter, &fields);
    var values: [4]i32 = undefined;
    for (&values, 0..) |*value, i| {
        if (bus.api.iter_get_arg_type(&fields) != dbus.dbus_type_int32) return null;
        bus.api.iter_get_basic(&fields, @ptrCast(value));
        if (i + 1 < values.len and bus.api.iter_next(&fields) == 0) return null;
    }
    return .{ .x = values[0], .y = values[1], .w = values[2], .h = values[3] };
}

/// 서비스를 새로 띄우지 않고 묻는다 — 떠 있지 않으면 답이 없는 것이 맞다 (plasmashell 없는 KWin 세션).
fn sendBlocking(bus: *dbus.SessionBus, call: *dbus.DBusMessage, what: []const u8) ?*dbus.DBusMessage {
    bus.api.message_set_auto_start(call, 0);
    var err: dbus.DBusError = .{};
    bus.api.error_init(&err);
    defer bus.api.error_free(&err);
    return bus.api.send_with_reply_and_block(bus.conn, call, query_timeout_ms, &err) orelse {
        const reason = if (err.name) |name| std.mem.span(name) else "(no error name)";
        log.appendLineVerbose("placement", "{s} failed: {s}", .{ what, reason });
        return null;
    };
}

test "#932 창 사각형은 영역의 시작점에서 여백만큼 들어간다" {
    // 패널이 위에 있는 화면 — 영역이 (0, 40) 에서 시작한다. dock=top · 폭 60 % · offset 50 %.
    const area: Rect = .{ .x = 0, .y = 40, .w = 1600, .h = 860 };
    const r = rectInside(area, 0, 320, 430, 320);
    try std.testing.expectEqual(Rect{ .x = 320, .y = 40, .w = 960, .h = 430 }, r);
    // 두 번째 모니터 — 영역의 x 가 0 이 아니다. 여백이 없으면 영역 그대로다.
    const second: Rect = .{ .x = 1800, .y = 0, .w = 2560, .h = 1400 };
    try std.testing.expectEqual(second, rectInside(second, 0, 0, 0, 0));
}
