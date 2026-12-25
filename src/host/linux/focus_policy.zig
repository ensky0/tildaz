//! #929 — 포커스를 잃을 때 다른 창 뒤로 물러나도 되는 데스크톱 설정인가. KDE Plasma · COSMIC 의
//! 설정 파일을 읽는다.
//!
//! 물러나는 것은 **클릭으로 포커스를 옮기는 설정** 에서만 한다. 마우스를 따라 포커스가 옮겨 가는
//! 설정에서는 마우스만 벗어나도 물러나게 되기 때문이다. GNOME · Cinnamon 확장도 같은 조건을 둔다.
//!
//! **타일링을 켠 COSMIC 에서도 물러나지 않는다.** 타일 창은 화면을 다 채워서, 아래층으로 내려간
//! 터미널이 통째로 가려진다. 타일링에서 떠 있는 창은 타일 창 위에 남는 것이 그 데스크톱의 순서다.

const std = @import("std");
const Runtime = @import("../../runtime.zig").Runtime;
const paths_mod = @import("../../paths.zig");

pub const Desktop = enum { kde, cosmic };

/// 물러나도 되는가. 사용자가 실행 중에 바꿀 수 있어 부를 때마다 읽는다 — 포커스를 잃는 순간과
/// hotkey 를 누른 순간에만 부른다.
pub fn yieldsOnFocusLoss(rt: Runtime, allocator: std.mem.Allocator, desktop: Desktop) bool {
    return switch (desktop) {
        .kde => kwinClickToFocus(rt, allocator),
        // `autotile` 은 단축키로 타일링을 켜고 꺼도 cosmic-comp 이 쓴다 (`Action::ToggleTiling`).
        // "워크스페이스마다 따로" (`autotile_behavior = PerWorkspace`) 로 둔 사용자가 한 워크스페이스만
        // 바꾼 것은 이 파일에 없다 — 그때는 새 워크스페이스의 기본값을 따르게 된다.
        .cosmic => !cosmicFlag(rt, allocator, "focus_follows_cursor") and !cosmicFlag(rt, allocator, "autotile"),
    };
}

/// cosmic-comp 의 bool 설정. 값마다 파일 하나이고 내용은 RON 의 `true` / `false` 다.
/// 사용자 폴더 → 시스템 기본값 폴더 순서이고, 둘 다 없으면 cosmic-comp 의 기본값 (`false`) 이다.
fn cosmicFlag(rt: Runtime, allocator: std.mem.Allocator, comptime key: []const u8) bool {
    const name = "cosmic/com.system76.CosmicComp/v1/" ++ key;
    const user_path: ?[]u8 = blk: {
        const home = paths_mod.configHome(rt, allocator) catch break :blk null;
        defer allocator.free(home);
        break :blk std.Io.Dir.path.join(allocator, &.{ home, name }) catch null;
    };
    defer if (user_path) |p| allocator.free(p);
    for ([_]?[]const u8{ user_path, "/usr/share/" ++ name }) |maybe| {
        const path = maybe orelse continue;
        const text = readFile(rt, allocator, path) catch continue;
        defer allocator.free(text);
        return std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "true");
    }
    return false;
}

/// 사용자 `kwinrc` → `/etc/xdg/kwinrc` 순서로 보고, 둘 다 값이 없으면 KWin 의
/// 기본값 (`ClickToFocus`) 이다.
fn kwinClickToFocus(rt: Runtime, allocator: std.mem.Allocator) bool {
    const user_path: ?[]u8 = blk: {
        const home = paths_mod.configHome(rt, allocator) catch break :blk null;
        defer allocator.free(home);
        break :blk std.Io.Dir.path.join(allocator, &.{ home, "kwinrc" }) catch null;
    };
    defer if (user_path) |p| allocator.free(p);
    for ([_]?[]const u8{ user_path, "/etc/xdg/kwinrc" }) |maybe| {
        const path = maybe orelse continue;
        const text = readFile(rt, allocator, path) catch continue;
        defer allocator.free(text);
        if (focusPolicy(text)) |policy| return std.mem.eql(u8, policy, "ClickToFocus");
    }
    return true;
}

fn readFile(rt: Runtime, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.openFileAbsolute(rt.io, path, .{});
    defer file.close(rt.io);
    var reader = file.reader(rt.io, &.{});
    return reader.interface.allocRemaining(allocator, .limited(1024 * 1024));
}

/// `[Windows]` 그룹의 `FocusPolicy`. 없으면 `null`. 키 뒤의 KConfig 표식 (`[$i]` — 잠근 값) 은 뗀다.
fn focusPolicy(text: []const u8) ?[]const u8 {
    var in_windows = false;
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_windows = std.mem.eql(u8, line, "[Windows]") or std.mem.startsWith(u8, line, "[Windows][$");
            continue;
        }
        if (!in_windows) continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key_end = std.mem.findScalar(u8, line[0..eq], '[') orelse eq;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..key_end], " \t"), "FocusPolicy")) continue;
        found = std.mem.trim(u8, line[eq + 1 ..], " \t");
    }
    return found;
}

test "#929 focus policy comes only from the Windows group" {
    try std.testing.expect(focusPolicy("") == null);
    try std.testing.expect(focusPolicy("[Windows]\nBorderSnapZone=5\n") == null);
    try std.testing.expect(focusPolicy("[Plugins]\nFocusPolicy=FocusFollowsMouse\n") == null);
    try std.testing.expectEqualStrings("FocusFollowsMouse", focusPolicy("[Desktops]\nNumber=1\n\n[Windows]\nFocusPolicy=FocusFollowsMouse\n[X]\nFocusPolicy=no\n").?);
    try std.testing.expectEqualStrings("FocusUnderMouse", focusPolicy("[Windows]\r\nFocusPolicy[$i]=FocusUnderMouse\r\n").?);
}
