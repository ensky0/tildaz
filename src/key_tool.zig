//! #869 — `Key Identifier Tool`. 누른 키를 config 에 적을 이름으로 보여 준다.
//!
//! 진입점은 둘이다 — `⋯` 메뉴 · 단축키 (`app_actions.keyTool`) 와 `tildaz --key` (host 의
//! `runKeyTool`). 둘 다 이 모듈의 `run` 으로 같은 캡처 창을 띄운다.
//!
//! 창은 새 인스턴스 때 쓰는 캡처 창 (`dialog.promptHotkey`) 이다. 쓰임새만 `.identify` 로
//! 준다 — 받는 키 · 상태 문구 · 버튼 글자가 그것으로 갈린다 (`hotkey_status.Purpose`).
//! `Copy` 를 눌러도 창은 닫히지 않는다. 키를 여러 개 이어서 볼 수 있다.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const console = @import("console.zig");
const dialog = @import("dialog.zig");
const instances = @import("instances.zig");
const messages = @import("messages.zig");
const hotkey_capture = @import("hotkey_capture.zig");
const log = @import("log.zig");
const config = @import("config.zig");
const hotkey_status = @import("hotkey_status.zig");

/// 클립보드에 넣는 길. 진입점마다 다르다 — 메뉴는 떠 있는 창의 복사 경로, `--key` 는 host 가
/// 그 프로세스에서 쓸 수 있는 경로를 준다.
pub const Copier = struct {
    ctx: *anyopaque,
    copy_fn: *const fn (ctx: *anyopaque, text: [:0]const u8) void,
};

pub const Options = struct {
    copier: ?Copier = null,
    /// `Copy` 를 누를 때마다 이름을 stdout 에도 찍는다 (`tildaz --key`). Linux 는 복사한
    /// 프로세스가 끝나면 클립보드 내용이 사라질 수 있어서, 터미널에 남는 글자가 필요하다.
    echo: bool = false,
};

const Context = struct {
    rt: Runtime,
    options: Options,
    /// #919 — 창을 열 때 읽은 인스턴스마다의 설정. 키를 누를 때마다 파일을 다시 읽지 않는다.
    usage: []const InstanceKeys = &.{},
    /// `.used` 문구가 사는 곳. 창이 그 문구를 그리는 동안 살아 있다 (다음 키까지).
    used_buf: [hotkey_status.max_used_text]u8 = undefined,
};

/// #919 — 한 인스턴스가 쓰는 키. 전역 hotkey 는 OS 가 먼저 가져가 어느 창에도 닿지 않고, `[keys]` 는
/// 그 인스턴스 창 안에서만 먹는다. 도구는 어느 쪽이든 **모든 인스턴스**를 번호와 함께 보여 준다 —
/// 메뉴와 `tildaz --key` 가 같은 규칙이다 (2026-12-11 사용자 결정).
const InstanceKeys = struct {
    index: u32,
    hotkey: ?config.Hotkey,
    bindings: config.KeyBindingList,
};

fn loadUsage(rt: Runtime, allocator: std.mem.Allocator, indices: []const u32) []const InstanceKeys {
    const list = allocator.alloc(InstanceKeys, indices.len) catch return &.{};
    var n: usize = 0;
    for (indices) |index| {
        const bindings = instances.configKeyBindings(rt, allocator, index) catch |err| {
            log.appendLine("key-tool", "keys of instance {d} unavailable: {s}", .{ index, @errorName(err) });
            continue;
        };
        const hotkey: ?config.Hotkey = blk: {
            const text = instances.configHotkeyText(rt, allocator, index) catch break :blk null;
            defer allocator.free(text);
            break :blk config.Hotkey.fromString(text);
        };
        list[n] = .{ .index = index, .hotkey = hotkey, .bindings = bindings };
        n += 1;
    }
    return list[0..n];
}

/// 이 키의 쓰임을 묶는다 — 전역 hotkey 가 먼저, 그다음 `[keys]` 액션을 처음 나온 번호 순으로.
/// 같은 액션은 한 묶음이다 (기본 `[keys]` 는 모든 인스턴스가 같다).
fn usedText(buf: []u8, usage: []const InstanceKeys, name: []const u8) ?[]const u8 {
    const max_groups = 1 + hotkey_status.max_index + 1;
    var groups: [max_groups]hotkey_status.UsedGroup = undefined;
    var group_indices: [max_groups][hotkey_status.max_index + 1]u32 = undefined;
    var group_action: [max_groups]?config.KeyAction = undefined;
    var group_len: [max_groups]usize = undefined;
    var count: usize = 0;

    if (config.Hotkey.fromString(name)) |pressed| {
        for (usage) |inst| {
            const hk = inst.hotkey orelse continue;
            if (!std.meta.eql(hk, pressed)) continue;
            if (count == 0) {
                group_action[0] = null;
                group_len[0] = 0;
                count = 1;
            }
            group_indices[0][group_len[0]] = inst.index;
            group_len[0] += 1;
        }
    }
    for (usage) |inst| {
        const action = config.actionForKeyName(inst.bindings.slice(), name) orelse continue;
        const slot = for (0..count) |g| {
            if (group_action[g] == action) break g;
        } else new: {
            group_action[count] = action;
            group_len[count] = 0;
            count += 1;
            break :new count - 1;
        };
        if (group_len[slot] >= group_indices[slot].len) continue;
        group_indices[slot][group_len[slot]] = inst.index;
        group_len[slot] += 1;
    }
    if (count == 0) return null;
    for (0..count) |g| groups[g] = .{
        .indices = group_indices[g][0..group_len[g]],
        .name = if (group_action[g]) |a| a.configName() else messages.key_tool_used_hotkey_name,
    };
    return hotkey_status.usedText(buf, groups[0..count]);
}

/// 도구는 **이름만** 알려 준다. 그 이름을 `hotkey` 에 쓸지 `[keys]` 에 쓸지, 데스크톱이 그
/// 조합을 받아 주는지는 판정하지 않는다 (2026-12-05 사용자 결정: *"키조합을 우리 설정에 어떻게
/// 적어야 하는지 알려주는게 그 프로그램 목적이야"*). 처음에는 두 파서로 읽어 "어디에 쓸 수 있다"
/// 를 보여 줬는데, KDE 가 거부하는 키 (Copilot 키) 에도 "쓸 수 있다" 고 해서 실제보다 셌다.
///
/// #919 — 다만 그 키가 **TildaZ 설정에 이미 쓰이고 있으면** 어디에 쓰이는지 적는다. 판정이 아니라 설정에
/// 적힌 사실이라 위 결정과 맞는다. OS · 데스크톱 · 입력기가 가져가는 조합은 알 수 없어 말하지 않는다.
fn validate(ctx_ptr: *anyopaque, name: []const u8) dialog.HotkeyValidation {
    const ctx: *Context = @ptrCast(@alignCast(ctx_ptr));
    const text = usedText(&ctx.used_buf, ctx.usage, name) orelse return .available;
    return .{ .used = text };
}

fn accept(ctx_ptr: *anyopaque, text: []const u8) void {
    const ctx: *Context = @ptrCast(@alignCast(ctx_ptr));
    log.appendLine("key-tool", "copied key name: {s}", .{text});
    if (ctx.options.copier) |copier| {
        // 클립보드 경로는 0 으로 끝나는 글자를 받는다. 이름은 짧다 (수식키 넷 + 키 하나).
        var buf: [128]u8 = undefined;
        if (text.len < buf.len) {
            @memcpy(buf[0..text.len], text);
            buf[text.len] = 0;
            copier.copy_fn(copier.ctx, buf[0..text.len :0]);
        }
    }
    if (ctx.options.echo) console.outLine(ctx.rt.io, text);
}

/// 캡처 창을 띄우고 사용자가 닫을 때까지 돈다.
///
/// 캡처 동안 떠 있는 TildaZ 들의 전역 hotkey 를 멈춘다 — 안 그러면 그쪽이 키를 먼저 먹어
/// 이름이 보이지 않는다. 인스턴스 목록을 못 읽으면 멈추지 않고 그대로 띄운다: 이 도구는
/// config 가 깨졌을 때도 떠야 한다.
pub fn run(rt: Runtime, allocator: std.mem.Allocator, options: Options) void {
    const indices: []const u32 = instances.listConfigIndices(rt, allocator) catch |err| blk: {
        log.appendLine("key-tool", "instance list unavailable: {s} — other hotkeys stay active", .{@errorName(err)});
        break :blk &.{};
    };
    defer if (indices.len > 0) allocator.free(indices);

    var capture: ?hotkey_capture.Session = hotkey_capture.begin(indices) catch |err| blk: {
        log.appendLine("key-tool", "hotkey pause failed: {s} — other hotkeys stay active", .{@errorName(err)});
        break :blk null;
    };
    defer if (capture) |*session| session.deinit();

    const usage = loadUsage(rt, allocator, indices);
    defer if (usage.len > 0) allocator.free(usage);
    var ctx: Context = .{ .rt = rt, .options = options, .usage = usage };
    log.appendLine("key-tool", "opened", .{});
    // `accept_fn` 이 있어 창은 `Copy` 로 닫히지 않는다 — 돌려받는 글자가 없다.
    if (dialog.promptHotkey(rt, allocator, messages.key_tool_title, messages.key_tool_prompt_msg, .{
        .ctx = &ctx,
        .validate_fn = validate,
        .purpose = .identify,
        .accept_fn = accept,
    })) |unexpected| allocator.free(unexpected);
    log.appendLine("key-tool", "closed", .{});
}

test "#919 the placeholder in hotkey_status is the longest action name" {
    var longest: usize = 0;
    for (std.enums.values(config.KeyAction)) |a| longest = @max(longest, a.configName().len);
    try std.testing.expectEqual(longest, hotkey_status.longest_action_name.len);
    try std.testing.expect(std.meta.stringToEnum(config.KeyAction, hotkey_status.longest_action_name) != null);
}

test "#919 a key is grouped by use across instances" {
    const defaults = config.Config.defaultKeyBindingList();
    var custom = config.Config.keyBindingsFromContent(std.testing.allocator,
        \\[keys]
        \\new_tab = ["ctrl+shift+y"]
        \\close_tab = ["ctrl+shift+t"]
        \\
    );
    _ = &custom;
    const f1 = config.Hotkey.fromString("f1");
    const usage = [_]InstanceKeys{
        .{ .index = 0, .hotkey = f1, .bindings = defaults },
        .{ .index = 1, .hotkey = config.Hotkey.fromString("f2"), .bindings = defaults },
        .{ .index = 2, .hotkey = config.Hotkey.fromString("ctrl+shift+t"), .bindings = custom },
    };
    var buf: [hotkey_status.max_used_text]u8 = undefined;
    const new_tab_key = if (@import("builtin").os.tag == .macos) "cmd+t" else "ctrl+shift+t";
    if (@import("builtin").os.tag == .macos) {
        try std.testing.expectEqualStrings(
            "TildaZ 0, 1: new_tab",
            usedText(&buf, &usage, new_tab_key).?,
        );
    } else {
        try std.testing.expectEqualStrings(
            "TildaZ 2: hotkey\nTildaZ 0, 1: new_tab\nTildaZ 2: close_tab",
            usedText(&buf, &usage, new_tab_key).?,
        );
    }
    try std.testing.expectEqualStrings("TildaZ 0: hotkey", usedText(&buf, &usage, "f1").?);
    // 세 OS 기본값 어디에도 없는 키 — ctrl+shift+f12 는 Linux · Windows 의 dump_perf 라 못 쓴다.
    try std.testing.expect(usedText(&buf, &usage, "ctrl+shift+j") == null);
}
