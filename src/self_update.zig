//! #926 — `tildaz --update`. 새 릴리즈의 설치 스크립트를 받아 실행한다.
//!
//! `uv self update` 와 같은 방식이다 (axoupdater `lib.rs` 의 `run` — 설치 스크립트를 임시
//! 폴더에 받아 실행한다). 받기 · 검증 · 바꿔 끼우기는 한 줄 설치와 같은 스크립트
//! (`docs/install.sh` · `docs/install.ps1`) 가 한다. 그래서 두 길의 동작이 갈리지 않는다.
//!
//! - 패키지로 깐 TildaZ (Homebrew · 배포판 패키지 · AppImage) 는 스크립트가 알아보고 멈춘다.
//! - 떠 있는 TildaZ 는 그대로 돈다. 종료하고 다시 켜면 새 버전이다.
//! - dev 빌드는 거부한다. 스크립트는 릴리즈 판만 깐다.
const std = @import("std");
const builtin = @import("builtin");
const app_id = @import("app_id.zig");
const console = @import("console.zig");
const messages = @import("messages.zig");
const terminal = @import("terminal.zig");
const Runtime = @import("runtime.zig").Runtime;

/// 스크립트를 파일로 받은 뒤에 실행한다. `curl … | sh` 는 받기가 실패해도 `sh` 가 빈 입력으로
/// 성공해서 실패를 알 수 없다.
const posix_command =
    \\t=$(mktemp 2>/dev/null || mktemp -t tildaz-update) || exit 1
    \\trap 'rm -f "$t"' EXIT
    \\if command -v curl >/dev/null 2>&1; then
    \\    curl -LsSf https://tildaz.dev/install.sh -o "$t" || exit 1
    \\elif command -v wget >/dev/null 2>&1; then
    \\    wget -qO "$t" https://tildaz.dev/install.sh || exit 1
    \\else
    \\    echo 'error: curl or wget is required' >&2
    \\    exit 1
    \\fi
    \\sh "$t"
;

/// 사이트의 설치 안내와 같은 명령이다.
const windows_command = "irm https://tildaz.dev/install.ps1 | iex";

/// `⋯` 메뉴의 Update 가 새 탭에서 실행하는 명령. 설치가 끝나도 글이 남게 Enter 를 기다린다 —
/// 명령이 끝나면 탭이 닫힌다.
///
/// Windows 는 설치를 PowerShell 안의 PowerShell 로 돌린다. `install.ps1` 은 실패하면 `exit 1`
/// 로 그 프로세스를 끝내서, 한 프로세스로 돌리면 Enter 를 기다리지 못하고 탭이 닫힌다.
pub fn tabCommand() terminal.Command {
    if (builtin.target.os.tag == .windows) {
        return .{ .shell = std.unicode.utf8ToUtf16LeStringLiteral(
            "powershell -NoProfile -ExecutionPolicy ByPass -c \"powershell -NoProfile -ExecutionPolicy ByPass -c '" ++
                windows_command ++ "'; Write-Host; Write-Host -NoNewline '" ++ messages.update_close_tab_msg ++ " '; Read-Host\"",
        ), .inherit_cwd = false };
    }
    return .{ .shell = "/bin/sh", .args = &.{ "-c", posix_tab_command }, .inherit_cwd = false };
}

/// 설치는 `( … )` 안에서 돈다 — 안의 `exit` 가 Enter 대기까지 끝내지 않게.
const posix_tab_command = "(\n" ++ posix_command ++ "\n)\nprintf '\\n%s ' '" ++ messages.update_close_tab_msg ++ "'\nread _\n";

/// 설치 스크립트의 종료 코드를 돌려준다.
pub fn run(rt: Runtime) u8 {
    if (app_id.is_dev) {
        console.errLine(rt.io, messages.update_dev_unsupported_msg);
        return 2;
    }
    // Windows 는 이 줄이 부모 콘솔에 붙는 일도 한다 (`console.zig` 의 `AttachConsole`).
    // 붙지 않으면 PowerShell 이 새 콘솔 창을 띄운다.
    console.outLine(rt.io, messages.update_start_msg);

    const argv: []const []const u8 = if (builtin.target.os.tag == .windows)
        &.{ "powershell", "-NoProfile", "-ExecutionPolicy", "ByPass", "-c", windows_command }
    else
        &.{ "/bin/sh", "-c", posix_command };

    var child = std.process.spawn(rt.io, .{ .argv = argv }) catch |err| return startFailed(rt, err);
    const term = child.wait(rt.io) catch |err| return startFailed(rt, err);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn startFailed(rt: Runtime, err: anyerror) u8 {
    var buf: [256]u8 = undefined;
    console.errLine(rt.io, std.mem.print(&buf, messages.update_start_failed_format, .{@errorName(err)}) catch @errorName(err));
    return 1;
}
