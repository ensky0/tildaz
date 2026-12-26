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
//! plasmashell 의 영역은 떠 있는 패널의 여백까지 뺀 값이라, KWin 이 창에 알려 주는 배치 영역의 크기
//! (`xdg_toplevel.configure_bounds`) 로 한 번 맞춘다 (`fitToPlacementBounds`).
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

/// `queryWorkArea` 의 답. `output` 은 그 영역이 속한 모니터의 이름이고 호출부의 버퍼를 가리킨다.
pub const WorkArea = struct {
    rect: Rect,
    output: []const u8,
};

/// 커서가 있는 모니터의 패널을 뺀 영역. 못 얻으면 `null` — 호출부가 지금 방식 (layer-shell) 으로 남는다.
pub fn queryWorkArea(bus: *dbus.SessionBus, name_buf: []u8) ?WorkArea {
    const name = activeOutputName(bus, name_buf) orelse return null;
    const rect = availableScreenRect(bus, name) orelse return null;
    if (rect.w <= 0 or rect.h <= 0) {
        log.appendLine("placement", "plasmashell returned an empty area for {s} ({d}x{d}) — ignored", .{ name, rect.w, rect.h });
        return null;
    }
    log.appendLineVerbose("placement", "work area on {s}: {d},{d} {d}x{d}", .{ name, rect.x, rect.y, rect.w, rect.h });
    return .{ .rect = rect, .output = name };
}

/// plasmashell 의 영역 (`panel_area`) 을 KWin 의 배치 영역에 맞춘다.
///
/// 둘은 다를 수 있다. plasmashell 은 패널 두께에 **떠 있는 패널의 여백**까지 빼고
/// (`PanelView::totalThickness`), KWin 은 패널이 예약한 두께만 뺀다 (exclusive zone). Plasma 6 의
/// 기본 패널 (floating) 에서 그 차이가 논리 16 px 이다 — plasmashell 값 그대로면 높이 100 % 창이
/// 패널에 못 미치고, 뒤에 최대화한 창이 있으면 그 틈으로 뒤 창이 보인다. 예전 layer-shell 창은
/// KWin 의 영역에 맞았다. 사용자 결정으로 그 높이를 지킨다 (2026-12-26, #932).
///
/// KWin 은 영역의 **크기만** 알려 준다 (`xdg_toplevel.configure_bounds` — 자리는 없다). 그래서
/// 모니터 (`output`) 안에서 plasmashell 이 뺀 쪽을 보고 축마다 어느 쪽으로 넓힐지 정한다.
///
///   - 한쪽에만 패널이 있다 — 그쪽으로 넓힌다.
///   - 양쪽에 패널이 있다 — 어느 쪽의 여백인지 알 수 없다. 그 축은 plasmashell 값 그대로 둔다.
///   - 값이 서로 안 맞는다 (다른 모니터의 값 등) — 그대로 둔다.
pub fn fitToPlacementBounds(output: Rect, panel_area: Rect, bounds_w: i32, bounds_h: i32) Rect {
    // 영역이 이 모니터 안에 없으면 두 축 다 그대로 둔다 — 한 축만 맞추면 엉뚱한 사각형이 된다.
    const inside = panel_area.x >= output.x and panel_area.y >= output.y and
        panel_area.x + panel_area.w <= output.x + output.w and
        panel_area.y + panel_area.h <= output.y + output.h;
    if (!inside) return panel_area;
    const x = fitAxis(output.x, output.w, panel_area.x, panel_area.w, bounds_w);
    const y = fitAxis(output.y, output.h, panel_area.y, panel_area.h, bounds_h);
    return .{ .x = x.lo, .y = y.lo, .w = x.len, .h = y.len };
}

const Span = struct { lo: i32, len: i32 };

fn fitAxis(out_lo: i32, out_len: i32, area_lo: i32, area_len: i32, bounds_len: i32) Span {
    const keep: Span = .{ .lo = area_lo, .len = area_len };
    if (bounds_len <= area_len or bounds_len > out_len) return keep;
    const lo_strut = area_lo - out_lo;
    const hi_strut = (out_lo + out_len) - (area_lo + area_len);
    if (lo_strut > 0 and hi_strut > 0) return keep;
    // 여기까지 오면 패널은 한쪽에만 있고, 넓힐 양은 그쪽에서 뺀 양을 넘지 않는다
    // (`bounds_len <= out_len`).
    if (lo_strut > 0) return .{ .lo = area_lo - (bounds_len - area_len), .len = bounds_len };
    return .{ .lo = area_lo, .len = bounds_len };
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

test "#932 떠 있는 패널의 여백은 KWin 의 배치 영역 크기로 되돌린다" {
    // 실측 (2026-12-26 · 노트북 Ryzen AI 7 350 · Plasma 6.8.4): 화면 1800x1125, 아래 패널 46 +
    // 떠 있는 여백 16. plasmashell 은 1063 까지, KWin 은 1079 까지다.
    const out: Rect = .{ .x = 0, .y = 0, .w = 1800, .h = 1125 };
    const bottom: Rect = .{ .x = 0, .y = 0, .w = 1800, .h = 1063 };
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1800, .h = 1079 }, fitToPlacementBounds(out, bottom, 1800, 1079));
    // 위 패널 — 시작점이 올라간다.
    const top: Rect = .{ .x = 0, .y = 62, .w = 1800, .h = 1063 };
    try std.testing.expectEqual(Rect{ .x = 0, .y = 46, .w = 1800, .h = 1079 }, fitToPlacementBounds(out, top, 1800, 1079));
    // 두 번째 모니터의 왼쪽 패널.
    const out2: Rect = .{ .x = 1800, .y = 0, .w = 2560, .h = 1440 };
    const left: Rect = .{ .x = 1862, .y = 0, .w = 2498, .h = 1440 };
    try std.testing.expectEqual(Rect{ .x = 1846, .y = 0, .w = 2514, .h = 1440 }, fitToPlacementBounds(out2, left, 2514, 1440));
}

test "#932 맞출 수 없으면 plasmashell 의 영역 그대로다" {
    const out: Rect = .{ .x = 0, .y = 0, .w = 1800, .h = 1125 };
    const area: Rect = .{ .x = 0, .y = 0, .w = 1800, .h = 1063 };
    // 크기를 모른다 (0) · 같다 · 모니터보다 크다.
    try std.testing.expectEqual(area, fitToPlacementBounds(out, area, 0, 0));
    try std.testing.expectEqual(area, fitToPlacementBounds(out, area, 1800, 1063));
    try std.testing.expectEqual(area, fitToPlacementBounds(out, area, 1800, 1200));
    // 위아래에 패널이 다 있다 — 어느 쪽의 여백인지 모른다.
    const both: Rect = .{ .x = 0, .y = 46, .w = 1800, .h = 1017 };
    try std.testing.expectEqual(both, fitToPlacementBounds(out, both, 1800, 1033));
    // 영역이 이 모니터 밖이다 (다른 모니터의 값).
    const other: Rect = .{ .x = 1800, .y = 0, .w = 1800, .h = 1063 };
    try std.testing.expectEqual(other, fitToPlacementBounds(out, other, 1800, 1079));
}
