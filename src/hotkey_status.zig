//! 새 인스턴스 창의 상태 문구 — 문구를 고르는 일과 그 문구가 놓일 자리를 정하는 일
//! ([#721](https://github.com/ensky0/tildaz/issues/721)).
//!
//! Linux · macOS · Windows 가 이 모듈 하나를 같이 쓴다. OS 마다 다른 것은 **글자를 재는
//! 방법뿐**이라 그것만 측정기로 받는다 (`fit`). 렌더러 · OS API 를 모르는 순수 모듈이다 —
//! Linux 의 `dialog_layout.zig` 도 이것을 쓴다.
//!
//! 문구 자체는 `messages.zig` 가 정한다. 여기는 **어떤 문구가 나올 수 있는지** 를 한 곳에
//! 모은다 — `message` 가 고를 수 있는 값과 `candidates` 가 같은 파일에 나란히 있어야
//! 문구가 늘 때 자리 계산이 함께 따라간다.

const std = @import("std");
const messages = @import("messages.zig");

/// "잘못된 키" 상태는 없다 (#721). 검증에 들어가는 글자는 세 OS 모두 캡처
/// (`config.capturedHotkeyText`) 에서만 오고, 캡처는 허용되지 않는 키를 거르며 낸 글자는
/// 다시 해석된다 — 그런 문구는 나올 수 없는데 가장 길어서 창을 넓히고 빈 줄을 만들었다.
pub const HotkeyValidation = union(enum) {
    available,
    duplicate: u32,
    check_failed,
    /// #869 — 키 이름 도구. 누른 키를 config 의 어디에 쓸 수 있는지다.
    usable: KeyUse,
    /// #869 — 키 이름 도구. config 에 적을 이름이 없는 키다 (볼륨 · 밝기 같은 미디어 키).
    unsupported_key,
    /// #869 — 키 이름 도구. 방금 이름을 복사했다. 창은 닫히지 않는다.
    copied,
};

/// #869 — 캡처 창을 무엇에 쓰는가. 받는 키 · 상태 문구 후보 · 버튼 글자가 이것으로 갈린다.
pub const Purpose = enum {
    /// 새 인스턴스의 전역 hotkey 를 고른다. 전역 hotkey 로 쓸 수 있는 키만 받는다.
    new_instance,
    /// 누른 키의 config 이름을 알려 준다 (`Key Identifier Tool`). 이름이 있는 키는 다 받는다.
    identify,
};

/// #869 — 키 하나를 `hotkey` (전역) 와 `[keys]` (앱 안) 두 기준으로 읽어 본 결과.
pub const KeyUse = enum {
    hotkey_and_keys,
    keys_only,
    hotkey_only,
    neither,
};

/// 이 결과에서 primary 버튼 (`Create` · `Copy`) 을 누를 수 있는가. 세 OS 가 같은 판정을 쓴다.
pub fn accepts(result: HotkeyValidation) bool {
    return switch (result) {
        .available => true,
        .duplicate, .check_failed, .unsupported_key => false,
        // 복사한 이름은 그대로 남아 있다 — 다시 눌러도 된다.
        .copied => true,
        // 쓸 수 없는 키도 이름은 보여 주지만, 복사해 갈 곳이 없으니 버튼은 막는다.
        .usable => |use| use != .neither,
    };
}

pub fn primaryLabel(purpose: Purpose) []const u8 {
    return switch (purpose) {
        .new_instance => messages.button_create,
        .identify => messages.button_copy,
    };
}

pub fn secondaryLabel(purpose: Purpose) []const u8 {
    return switch (purpose) {
        .new_instance => messages.button_cancel,
        .identify => messages.button_close,
    };
}

/// 다른 인스턴스 번호의 상한. `instances.max_config_index` 와 같아야 한다 — 그쪽 테스트가
/// 대조한다 (이 모듈이 `instances.zig` 를 끌어오면 순수 모듈이 아니게 된다).
pub const max_index: u32 = 9;

pub fn message(buf: []u8, result: HotkeyValidation) []const u8 {
    return switch (result) {
        .available => "",
        .duplicate => |index| std.mem.print(buf, messages.new_instance_hotkey_duplicate_format, .{index}) catch messages.new_instance_hotkey_duplicate_fallback,
        .check_failed => messages.new_instance_hotkey_check_failed_msg,
        .usable => |use| keyUseMessage(use),
        .unsupported_key => messages.key_tool_unsupported_msg,
        .copied => messages.key_tool_copied_msg,
    };
}

pub fn keyUseMessage(use: KeyUse) []const u8 {
    return switch (use) {
        .hotkey_and_keys => messages.key_tool_use_both_msg,
        .keys_only => messages.key_tool_use_keys_only_msg,
        .hotkey_only => messages.key_tool_use_hotkey_only_msg,
        .neither => messages.key_tool_use_neither_msg,
    };
}

/// 상태 칸에 나올 수 있는 문구 **전부**. 번호 문구는 0 부터 상한까지 하나씩 넣는다 —
/// 비례폭 글꼴은 숫자마다 폭이 다를 수 있어서, 대표 하나로 재면 근사가 된다.
pub const candidates: [2 + max_index + 1][]const u8 = blk: {
    var list: [2 + max_index + 1][]const u8 = undefined;
    list[0] = messages.new_instance_hotkey_check_failed_msg;
    list[1] = messages.new_instance_hotkey_duplicate_fallback;
    for (0..max_index + 1) |i| {
        list[2 + i] = std.fmt.comptimePrint(messages.new_instance_hotkey_duplicate_format, .{i});
    }
    const final = list;
    break :blk final;
};

/// #869 — 키 이름 도구의 상태 문구 전부.
pub const identify_candidates = [_][]const u8{
    messages.key_tool_use_both_msg,
    messages.key_tool_use_keys_only_msg,
    messages.key_tool_use_hotkey_only_msg,
    messages.key_tool_use_neither_msg,
    messages.key_tool_unsupported_msg,
    messages.key_tool_copied_msg,
};

pub fn candidatesFor(purpose: Purpose) []const []const u8 {
    return switch (purpose) {
        .new_instance => &candidates,
        .identify => &identify_candidates,
    };
}

pub fn Fit(comptime T: type) type {
    return struct {
        /// 상태 칸의 폭. 문구는 이 폭에서 줄바꿈하고 줄마다 가운데에 놓는다.
        width: T,
        /// 상태 칸의 높이. 후보 중 가장 큰 높이라 어떤 문구가 와도 창 크기가 그대로다.
        height: T,
    };
}

/// 상태 칸의 자리를 정한다 (#721 의 2026-10-10 사용자 결정).
///
/// - 가장 긴 후보가 `cap` (본문의 기본 폭) 안에 들면 그 폭이다 — 모든 후보가 한 줄이다.
///   호출자는 창을 이 폭까지 넓힌다.
/// - 넘으면 `cap` 에서 줄바꿈한다.
/// - 높이는 후보 중 가장 큰 높이다. 키를 누를 때마다 창 크기가 바뀌지 않게 미리 잡는다.
///
/// `measurer` 는 두 메서드를 가진다 — `naturalWidth(text) T` (한 줄로 둔 폭) 와
/// `wrappedHeight(text, width: T) T` (그 폭에서 줄바꿈한 높이).
pub fn fit(comptime T: type, measurer: anytype, cap: T, purpose: Purpose) Fit(T) {
    const texts = candidatesFor(purpose);
    var longest: T = 0;
    for (texts) |text| longest = @max(longest, measurer.naturalWidth(text));
    const width = @min(longest, cap);
    var height: T = 0;
    for (texts) |text| height = @max(height, measurer.wrappedHeight(text, width));
    return .{ .width = width, .height = height };
}

test "message identifies the conflicting TildaZ instance" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", message(&buf, .available));
    try std.testing.expectEqualStrings("Already used by TildaZ 3.", message(&buf, .{ .duplicate = 3 }));
    try std.testing.expectEqualStrings(messages.new_instance_hotkey_check_failed_msg, message(&buf, .check_failed));
}

test "#721 candidates cover every status message that can appear" {
    const has = struct {
        fn f(text: []const u8) bool {
            for (candidates) |c| if (std.mem.eql(u8, c, text)) return true;
            return false;
        }
    }.f;
    var buf: [128]u8 = undefined;
    try std.testing.expect(has(message(&buf, .check_failed)));
    for (0..max_index + 1) |i| try std.testing.expect(has(message(&buf, .{ .duplicate = @intCast(i) })));
    // 버퍼가 모자라면 번호 없는 문구로 물러선다 — 그것도 후보다.
    var tiny: [4]u8 = undefined;
    try std.testing.expect(has(message(&tiny, .{ .duplicate = 3 })));
}

test "#869 identify candidates cover every key-use message, and only a usable key can be copied" {
    var buf: [128]u8 = undefined;
    for (std.enums.values(KeyUse)) |use| {
        const text = message(&buf, .{ .usable = use });
        try std.testing.expect(text.len > 0);
        var found = false;
        for (candidatesFor(.identify)) |c| found = found or std.mem.eql(u8, c, text);
        try std.testing.expect(found);
        try std.testing.expectEqual(use != .neither, accepts(.{ .usable = use }));
    }
    for ([_]HotkeyValidation{ .unsupported_key, .copied }) |result| {
        var found = false;
        for (candidatesFor(.identify)) |c| found = found or std.mem.eql(u8, c, message(&buf, result));
        try std.testing.expect(found);
    }
    try std.testing.expect(!accepts(.unsupported_key));
    try std.testing.expect(accepts(.copied));
    try std.testing.expect(accepts(.available));
    try std.testing.expect(!accepts(.check_failed));
    try std.testing.expectEqualStrings("Copy", primaryLabel(.identify));
    try std.testing.expectEqualStrings("Create", primaryLabel(.new_instance));
}

/// 글자 하나가 폭 1 · 줄 높이 10 인 측정기. 줄바꿈은 낱말 경계 없이 폭으로만 나눈다 —
/// 규칙 함수만 보는 테스트라 그것으로 충분하다.
const FixedMeasurer = struct {
    fn naturalWidth(_: FixedMeasurer, text: []const u8) i32 {
        return @intCast(text.len);
    }
    fn wrappedHeight(_: FixedMeasurer, text: []const u8, width: i32) i32 {
        const w: usize = @intCast(@max(width, 1));
        return @intCast(10 * @max(1, (text.len + w - 1) / w));
    }
};

test "#721 fit keeps every candidate on one line when the longest fits the cap" {
    var longest: usize = 0;
    for (candidates) |c| longest = @max(longest, c.len);
    const got = fit(i32, FixedMeasurer{}, 1000, .new_instance);
    try std.testing.expectEqual(@as(i32, @intCast(longest)), got.width);
    try std.testing.expectEqual(@as(i32, 10), got.height);
}

test "#721 fit wraps at the cap and reserves the tallest candidate" {
    var longest: usize = 0;
    for (candidates) |c| longest = @max(longest, c.len);
    // 가장 긴 후보보다 좁은 폭 — 그 폭에서 줄바꿈하고, 가장 긴 후보의 줄 수만큼 잡는다.
    const cap: i32 = @intCast(longest - 1);
    const got = fit(i32, FixedMeasurer{}, cap, .new_instance);
    try std.testing.expectEqual(cap, got.width);
    const rows: i32 = @intCast((longest + longest - 2) / (longest - 1));
    try std.testing.expectEqual(10 * rows, got.height);
}
