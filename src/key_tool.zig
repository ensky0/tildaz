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
};

/// 도구는 **이름만** 알려 준다. 그 이름을 `hotkey` 에 쓸지 `[keys]` 에 쓸지, 데스크톱이 그
/// 조합을 받아 주는지는 판정하지 않는다 (2026-12-05 사용자 결정: *"키조합을 우리 설정에 어떻게
/// 적어야 하는지 알려주는게 그 프로그램 목적이야"*). 처음에는 두 파서로 읽어 "어디에 쓸 수 있다"
/// 를 보여 줬는데, KDE 가 거부하는 키 (Copilot 키) 에도 "쓸 수 있다" 고 해서 실제보다 셌다.
fn validate(_: *anyopaque, _: []const u8) dialog.HotkeyValidation {
    return .available;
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

    var ctx: Context = .{ .rt = rt, .options = options };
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
