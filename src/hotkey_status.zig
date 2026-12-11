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
    /// #869 — 키 이름 도구. config 에 적을 이름이 없는 키다 (볼륨 · 밝기 같은 미디어 키).
    unsupported_key,
    /// #869 — 키 이름 도구. 수식키만 누르고 있다. 키를 하나 더 눌러야 이름이 된다. 그 키가
    /// 창까지 오지 않으면 (데스크톱 · 입력기가 먼저 가져가면) 이 문구가 그대로 남아 이유가 된다.
    modifiers_held,
    /// #869 — 키 이름 도구. 방금 이름을 복사했다. 창은 닫히지 않는다.
    copied,
    /// #919 — 키 이름 도구. 누른 키가 TildaZ 설정에 이미 쓰이고 있다. 글자는 `usedText` 가 만든 것이고
    /// 호출자의 버퍼에 산다 — 창이 문구를 그리는 동안 살아 있어야 한다. 판정이 아니라 사실이라 안내
    /// (`notice`) 이고, 이름은 그대로 복사할 수 있다.
    used: []const u8,
};

/// #869 — 캡처 창을 무엇에 쓰는가. 받는 키 · 상태 문구 후보 · 버튼 글자가 이것으로 갈린다.
pub const Purpose = enum {
    /// 새 인스턴스의 전역 hotkey 를 고른다. 전역 hotkey 로 쓸 수 있는 키만 받는다.
    new_instance,
    /// 누른 키의 config 이름을 알려 준다 (`Key Identifier Tool`). 이름이 있는 키는 다 받는다.
    identify,
};

/// 이 결과에서 primary 버튼 (`Create` · `Copy`) 을 누를 수 있는가. 세 OS 가 같은 판정을 쓴다.
pub fn accepts(result: HotkeyValidation) bool {
    return switch (result) {
        .available, .used => true,
        .duplicate, .check_failed, .unsupported_key, .modifiers_held => false,
        // 복사한 이름은 그대로 남아 있다 — 다시 눌러도 된다.
        .copied => true,
    };
}

/// 상태 문구의 어조. 색이 이것으로 갈린다 — 문제는 빨강, 안내는 본문 색이다 (#869).
/// 예전에는 문구가 모두 문제 (중복 · 확인 실패) 라 늘 빨강이었다. 키 이름 도구는 "복사했다" ·
/// "키를 하나 더 누르라" 같은 안내도 같은 칸에 보여서, 빨강이면 오류로 읽힌다.
pub const Tone = enum { notice, problem };

pub fn tone(result: HotkeyValidation) Tone {
    return switch (result) {
        .available, .copied, .modifiers_held, .used => .notice,
        .duplicate, .check_failed, .unsupported_key => .problem,
    };
}

/// #869 — 캡처 칸에 지금 보이는 것.
pub const FieldKind = enum {
    empty,
    /// config 에 적을 이름. primary 버튼으로 고를 수 있는 것은 이것뿐이다.
    name,
    /// 쓸 수 없는 키의 이름. 보여 주기만 한다.
    unusable,
    /// 누르고 있는 수식키 (`ctrl+alt`). 키를 하나 더 눌러야 이름이 된다.
    modifiers,
};

pub const ModifierChange = enum { keep, show, clear };

/// #869 — 수식키 상태가 바뀌었을 때 캡처 칸을 어떻게 할지. 세 OS 가 같은 규칙을 쓴다.
/// `old` · `new` 는 `config.CAPTURE_MOD_*` 비트다.
///
/// - 수식키를 **더 눌렀으면** 새 조합의 시작이다 — 칸에 수식키를 보인다. 누르자마자 보여야
///   다음 키를 이어서 누른다 (2026-12-05 사용자 지시).
/// - 뗐을 때: 칸에 이름이 잡혀 있으면 그대로 둔다. `ctrl+shift+t` 를 잡은 뒤 Shift 를 먼저
///   떼도 이름이 `ctrl` 로 바뀌면 안 된다. 수식키만 보이던 칸은 뗀 만큼 줄이고, 다 떼면 비운다.
pub fn onModifiers(kind: FieldKind, old: u32, new: u32) ModifierChange {
    if (new & ~old != 0) return .show;
    if (kind != .modifiers) return .keep;
    return if (new == 0) .clear else .show;
}

/// #869 — Enter · Esc · Backspace 를 **창을 조작하는 키** (primary · 닫기 · 지우기) 로 볼 것인가.
/// 세 OS 의 캡처 창이 같은 규칙을 쓴다. `modifiers` 는 `config.CAPTURE_MOD_*` 비트다.
///
/// 키 이름 도구는 수식키 없이 누를 때만 조작으로 본다. 수식키와 함께면 이름으로 잡는다 —
/// `alt+enter` (전체화면) · `ctrl+shift+backspace` (글자 크기 되돌리기) 처럼 기본 단축키가 그
/// 조합을 쓰는데, 늘 조작으로 보면 도구로 그 이름을 알 수 없다 (2026-12-06 사용자 지적). 새
/// 인스턴스 창은 예전대로 수식키와 무관하게 조작으로 본다.
pub fn isControlKey(purpose: Purpose, modifiers: u32) bool {
    return purpose == .new_instance or modifiers == 0;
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
        .unsupported_key => messages.key_tool_unsupported_msg,
        .modifiers_held => messages.key_tool_modifiers_held_msg,
        .copied => messages.key_tool_copied_msg,
        .used => |text| text,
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

/// #919 — 한 키의 쓰임 하나. 같은 쓰임 (같은 액션 · 또는 전역 hotkey) 의 인스턴스 번호를 묶는다.
pub const UsedGroup = struct {
    /// 오름차순 인스턴스 번호.
    indices: []const u32,
    /// config 에 적는 액션 이름 (`new_tab`), 또는 `messages.key_tool_used_hotkey_name`.
    name: []const u8,
};

/// 보여 주는 쓰임의 상한. 넘는 것은 개수만 적는다 — 상태 칸의 높이를 미리 잡아야 해서다 (`fit`).
pub const max_used_groups = 3;

/// 쓰임마다 한 줄 (`TildaZ 0, 1: new_tab`) 을 `\n` 으로 잇는다. 버퍼가 모자라면 잘린 글자다
/// (호출자는 `max_used_text` 만큼 준다).
pub fn usedText(buf: []u8, groups: []const UsedGroup) []const u8 {
    var w: Appender = .{ .buf = buf };
    const shown = @min(groups.len, max_used_groups);
    for (groups[0..shown], 0..) |group, gi| {
        if (gi > 0) w.add("\n");
        w.add(messages.key_tool_used_instance);
        for (group.indices, 0..) |index, ii| {
            if (ii > 0) w.add(", ");
            w.addNumber(index);
        }
        w.add(messages.key_tool_used_sep);
        w.add(group.name);
    }
    if (groups.len > shown) {
        var more: [32]u8 = undefined;
        w.add(std.fmt.bufPrint(&more, messages.key_tool_used_more_format, .{groups.len - shown}) catch "");
    }
    return buf[0..w.len];
}

/// #919 — 상태 줄 한 줄을 그릴 조각으로 나눈다. 쓰임 줄 (`TildaZ 0, 1: new_tab and 2 more`) 은
/// 이름만 굵게 그린다 — `plain` (`TildaZ 0, 1: `) · `strong` (`new_tab`) · `tail` (` and 2 more`).
/// 다른 문구는 통째로 `plain` 이다. 세 OS 의 그리기와 측정이 모두 이것을 쓴다 — 잰 것과 그린 것이
/// 같아야 창 크기가 맞는다.
pub const StyledLine = struct {
    plain: []const u8,
    strong: []const u8 = "",
    tail: []const u8 = "",
};

pub fn styledLine(line: []const u8) StyledLine {
    const prefix = messages.key_tool_used_instance;
    if (!std.mem.startsWith(u8, line, prefix)) return .{ .plain = line };
    const sep = std.mem.indexOf(u8, line, messages.key_tool_used_sep) orelse return .{ .plain = line };
    // 번호 자리에는 숫자 · 쉼표 · 공백만 온다 — 다른 문구를 쓰임 줄로 잘못 읽지 않는다.
    for (line[prefix.len..sep]) |c| {
        if (!std.ascii.isDigit(c) and c != ',' and c != ' ') return .{ .plain = line };
    }
    const name_start = sep + messages.key_tool_used_sep.len;
    // 이름에는 공백이 없다 (config 이름) — 공백부터는 `and N more` 다.
    const name_end = std.mem.indexOfScalarPos(u8, line, name_start, ' ') orelse line.len;
    return .{ .plain = line[0..name_start], .strong = line[name_start..name_end], .tail = line[name_end..] };
}

const Appender = struct {
    buf: []u8,
    len: usize = 0,

    fn add(self: *Appender, text: []const u8) void {
        const n = @min(text.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], text[0..n]);
        self.len += n;
    }

    fn addNumber(self: *Appender, value: u32) void {
        var digits: [10]u8 = undefined;
        self.add(std.fmt.bufPrint(&digits, "{d}", .{value}) catch return);
    }
};

/// 가장 긴 액션 이름. `key_tool.zig` 의 테스트가 `KeyAction` 전부와 견준다 (이 모듈은 config 를 모른다).
pub const longest_action_name = "fullscreen_workarea";

/// `usedText` 가 낼 수 있는 가장 긴 글자의 상한. 버퍼 크기다.
pub const max_used_text = 256;

/// 쓰임 문구 중 가장 긴 두 경우. 한 인스턴스는 전역 hotkey 하나와 `[keys]` 액션 하나에만 걸리므로
/// 번호는 모두 합쳐 `2 × (max_index + 1)` 개를 넘지 못한다. 줄은 늘 셋 이하다.
/// - 쓰임이 셋: 번호 스물이 모두 보인다.
/// - 쓰임이 넷 이상: 숨은 쓰임마다 번호가 하나 이상 빠지고 셋째 줄 끝에 "and N more" 가 붙는다.
fn worstUsedTexts() [2][]const u8 {
    const all = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const name = longest_action_name;
    const three = [_]UsedGroup{
        .{ .indices = &all, .name = messages.key_tool_used_hotkey_name },
        .{ .indices = all[0..5], .name = name },
        .{ .indices = all[5..], .name = name },
    };
    const four = [_]UsedGroup{
        .{ .indices = &all, .name = messages.key_tool_used_hotkey_name },
        .{ .indices = all[0..5], .name = name },
        .{ .indices = all[5..9], .name = name },
        .{ .indices = all[9..], .name = name },
    };
    var out: [2][]const u8 = undefined;
    for ([_][]const UsedGroup{ &three, &four }, 0..) |groups, i| {
        var buf: [max_used_text]u8 = undefined;
        const text = usedText(&buf, groups);
        const copy: [text.len]u8 = text[0..text.len].*;
        out[i] = &copy;
    }
    return out;
}

const worst_used = blk: {
    @setEvalBranchQuota(20_000);
    break :blk worstUsedTexts();
};

/// #869 — 키 이름 도구의 상태 문구 전부. 쓰임 문구 (#919) 는 가장 긴 것을 넣는다.
pub const identify_candidates = [_][]const u8{
    messages.key_tool_unsupported_msg,
    messages.key_tool_modifiers_held_msg,
    messages.key_tool_copied_msg,
    worst_used[0],
    worst_used[1],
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

test "#869 identify candidates cover every status message the key tool can show" {
    var buf: [128]u8 = undefined;
    // 이름이 잡힌 키에는 문구가 없다 — 도구는 이름만 알려 준다. 어디에 쓸지는 사용자가 정한다.
    try std.testing.expectEqualStrings("", message(&buf, .available));
    for ([_]HotkeyValidation{ .unsupported_key, .modifiers_held, .copied }) |result| {
        var found = false;
        for (candidatesFor(.identify)) |c| found = found or std.mem.eql(u8, c, message(&buf, result));
        try std.testing.expect(found);
    }
    try std.testing.expect(!accepts(.unsupported_key));
    try std.testing.expect(accepts(.copied));
    // 안내는 본문 색, 문제만 빨강이다. primary 를 누를 수 없는 문구는 모두 문제다.
    try std.testing.expect(!accepts(.modifiers_held));
    try std.testing.expectEqual(Tone.notice, tone(.modifiers_held));
    try std.testing.expectEqual(Tone.notice, tone(.copied));
    try std.testing.expectEqual(Tone.problem, tone(.unsupported_key));
    try std.testing.expectEqual(Tone.problem, tone(.{ .duplicate = 0 }));
    try std.testing.expectEqual(Tone.problem, tone(.check_failed));
    try std.testing.expect(accepts(.available));
    try std.testing.expect(!accepts(.check_failed));
    try std.testing.expectEqualStrings("Copy", primaryLabel(.identify));
    try std.testing.expectEqualStrings("Create", primaryLabel(.new_instance));
}

test "#919 used text groups instances and caps the list" {
    var buf: [max_used_text]u8 = undefined;
    const a = [_]u32{ 0, 1 };
    const b = [_]u32{2};
    try std.testing.expectEqualStrings(
        "TildaZ 0, 1: new_tab\nTildaZ 2: hotkey",
        usedText(&buf, &.{ .{ .indices = &a, .name = "new_tab" }, .{ .indices = &b, .name = "hotkey" } }),
    );
    const groups = [_]UsedGroup{
        .{ .indices = &b, .name = "hotkey" },
        .{ .indices = &a, .name = "copy" },
        .{ .indices = &b, .name = "paste" },
        .{ .indices = &a, .name = "quit" },
        .{ .indices = &b, .name = "find" },
    };
    try std.testing.expectEqualStrings(
        "TildaZ 2: hotkey\nTildaZ 0, 1: copy\nTildaZ 2: paste and 2 more",
        usedText(&buf, &groups),
    );
    try std.testing.expectEqual(Tone.notice, tone(.{ .used = "x" }));
    try std.testing.expect(accepts(.{ .used = "x" }));
    // 상한 버퍼 안에 든다 — 잘리지 않았다.
    for (worst_used) |text| {
        try std.testing.expect(text.len < max_used_text);
        try std.testing.expectEqual(@as(usize, max_used_groups - 1), std.mem.count(u8, text, "\n"));
    }
}

test "#919 styled line bolds only the name of a usage line" {
    const l = styledLine("TildaZ 0, 1: paste and 2 more");
    try std.testing.expectEqualStrings("TildaZ 0, 1: ", l.plain);
    try std.testing.expectEqualStrings("paste", l.strong);
    try std.testing.expectEqualStrings(" and 2 more", l.tail);
    const h = styledLine("TildaZ 2: hotkey");
    try std.testing.expectEqualStrings("hotkey", h.strong);
    try std.testing.expectEqualStrings("", h.tail);
    // 다른 문구는 그대로다.
    for ([_][]const u8{ messages.key_tool_copied_msg, messages.key_tool_modifiers_held_msg, "Already used by TildaZ 3.", "TildaZ x: y" }) |text| {
        const o = styledLine(text);
        try std.testing.expectEqualStrings(text, o.plain);
        try std.testing.expectEqualStrings("", o.strong);
    }
}

test "#869 Enter · Esc · Backspace operate the tool only without a modifier" {
    try std.testing.expect(isControlKey(.identify, 0));
    try std.testing.expect(!isControlKey(.identify, 0x1));
    try std.testing.expect(!isControlKey(.identify, 0x4));
    // 새 인스턴스 창은 예전대로다.
    try std.testing.expect(isControlKey(.new_instance, 0));
    try std.testing.expect(isControlKey(.new_instance, 0x2));
}

test "#869 modifiers show the moment they go down, and a captured name survives their release" {
    // 빈 칸에서 Ctrl 을 누른다 → 보인다. Alt 를 더 누른다 → 다시 보인다.
    try std.testing.expectEqual(ModifierChange.show, onModifiers(.empty, 0, 0x2));
    try std.testing.expectEqual(ModifierChange.show, onModifiers(.modifiers, 0x2, 0x3));
    // 수식키만 보이던 칸: 하나 떼면 남은 것으로 줄고, 다 떼면 비운다.
    try std.testing.expectEqual(ModifierChange.show, onModifiers(.modifiers, 0x3, 0x2));
    try std.testing.expectEqual(ModifierChange.clear, onModifiers(.modifiers, 0x2, 0));
    // 이름이 잡힌 뒤 수식키를 떼는 것은 건드리지 않는다 (`ctrl+shift+t` → Shift 를 먼저 뗀다).
    try std.testing.expectEqual(ModifierChange.keep, onModifiers(.name, 0x6, 0x2));
    try std.testing.expectEqual(ModifierChange.keep, onModifiers(.name, 0x2, 0));
    try std.testing.expectEqual(ModifierChange.keep, onModifiers(.unusable, 0x2, 0));
    // 이름이 잡힌 뒤 수식키를 다시 누르면 새 조합이다.
    try std.testing.expectEqual(ModifierChange.show, onModifiers(.name, 0, 0x2));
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
