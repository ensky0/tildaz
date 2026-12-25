//! Cross-platform 로그 — 통합 로그 파일에 timestamp + category + message 한
//! 줄 append. `perf` 스냅샷 같이 자체 헤더를 가진 다중 줄 블록은 `appendBlock`
//! 으로 prefix 없이 그대로.
//!
//! 로그 위치:
//!   - Windows: `%APPDATA%\tildaz\tildaz_N.log`
//!   - macOS:   `~/Library/Logs/tildaz_N.log`  (Apple HIG — Console.app 자동 인덱싱)
//!   - Linux:   `$XDG_STATE_HOME/tildaz/tildaz_N.log` (fallback `~/.local/state`)
//!
//! 포맷:
//!   `[YYYY-MM-DD HH:MM:SS.mmm] [category] <message>\n`
//!   모든 platform 에서 local time 을 사용한다.
//!
//! Platform 모듈 (`log/{windows,macos,linux}.zig`) 은 시스템 의존 부분
//! (local time 변환 / pid) 만 제공. 로그 파일 경로는 **진입점이 `init` 으로 한 번
//! 넘겨** 프로세스 수명 동안 보관하며, 기록 / About / Open Log가 이 값을 함께 쓴다
//! (#451 — 예전의 lazy 준비를 대체. 아래 `init` 주석). formatting / file IO 는 이
//! 파일에서 단일 구현.

const std = @import("std");
const builtin = @import("builtin");
const log_time = @import("log_time.zig");
const messages = @import("messages.zig");

// #282 D1 — Windows 원자적 append 용 Win32 externs. Windows 에서만 참조되는
// comptime 분기(writeRaw)에서만 쓰이므로 다른 platform 빌드엔 영향 없음.
//
// #451 — Zig 0.16 은 `std.os.windows` 의 중간 추상화를 걷어냈다. `OpenFile` 과
// `PathSpace` 가 없어졌고 `kernel32` 에 남은 extern 은 `CreateProcessW` 하나뿐이다
// (릴리즈 노트 *Completed Migration to NtDll*). 그래서 파일 열기도 여기서 직접
// 선언한다 — 이 파일이 이미 `WriteFile` · `CloseHandle` 을 그렇게 쓰고 있었고,
// 레포 전체가 같은 방식으로 kernel32 를 53 자리 선언한다.
const win32 = if (builtin.target.os.tag == .windows) struct {
    const w = std.os.windows;

    /// 매 write 를 OS 가 원자적으로 EOF 에 붙인다 — 이 파일의 존재 이유 (#282 D1).
    pub const FILE_APPEND_DATA: w.DWORD = 0x0004;
    /// 다른 인스턴스 (`tildaz --toggle` 자식 등) 가 같은 파일을 동시에 열 수 있어야 한다.
    pub const FILE_SHARE_ALL: w.DWORD = 0x00000001 | 0x00000002 | 0x00000004;
    /// 없으면 만들고 있으면 연다 (`O_CREAT` 상당, truncate 하지 않는다).
    pub const OPEN_ALWAYS: w.DWORD = 4;
    pub const FILE_ATTRIBUTE_NORMAL: w.DWORD = 0x80;

    pub extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: w.DWORD,
        dwShareMode: w.DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: w.DWORD,
        dwFlagsAndAttributes: w.DWORD,
        hTemplateFile: ?w.HANDLE,
    ) callconv(.winapi) w.HANDLE;
    pub extern "kernel32" fn WriteFile(
        hFile: w.HANDLE,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: w.DWORD,
        lpNumberOfBytesWritten: ?*w.DWORD,
        lpOverlapped: ?*anyopaque,
    ) callconv(.c) w.BOOL;
    pub extern "kernel32" fn CloseHandle(hObject: w.HANDLE) callconv(.c) w.BOOL;
} else struct {};

pub const TimeFields = log_time.TimeFields;

const impl = switch (builtin.target.os.tag) {
    .windows => @import("log/windows.zig"),
    .macos => @import("log/macos.zig"),
    .linux => @import("log/linux.zig"),
    else => struct {
        pub const TimeFields = log_time.TimeFields;
        pub fn currentLocalTime() log_time.TimeFields {
            return log_time.fallback();
        }
        pub fn currentPid() u64 {
            return 0;
        }
    },
};

/// #700 — 로그 줄과 같은 지역 시각. COSMIC 단축키 백업 이름 (`<날짜>-<순번>`) 이 쓴다 — 로그와
/// 같은 기준이라야 "그 시각에 무엇이 바뀌었나" 를 로그와 백업에서 맞춰 볼 수 있다.
pub fn currentLocalTime() TimeFields {
    return impl.currentLocalTime();
}

/// UTF-8 경로. `init` 전에는 null 이고 그동안의 기록은 조용히 버려진다 — 예전 lazy
/// 준비도 실패하면 같은 결과였다.
var g_path: ?[]const u8 = null;
/// Windows 전용 — `CreateFileW` 에 넘길 WTF-16 경로. `init` 에서 한 번 만든다.
var g_path_w: if (builtin.target.os.tag == .windows) ?[:0]const u16 else void =
    if (builtin.target.os.tag == .windows) null else {};

/// 로그 파일 경로를 프로세스에 한 번 심는다 ([#451](https://github.com/ensky0/tildaz/issues/451)).
///
/// **왜 진입점이 넘기나.** 예전에는 첫 기록에서 lazy 로 `paths.logPath` 를 불렀다.
/// Zig 0.16 은 경로 계산이 `Io` 와 환경변수를 받아야 하는데 (`paths.zig`), 그러면
/// `appendLine` 계열 **297 자리**가 전부 그 둘을 들고 다녀야 한다. 경로는 프로세스
/// 수명 동안 **하나뿐**이라 진입점이 한 번 넘기면 그만이고, 그러면 기록 호출부는
/// 시그니처가 하나도 안 바뀐다.
///
/// **경합이 없다.** 진입점이 worker index 를 정한 **직후**, 스레드를 만들기 전에
/// 부른다. 예전 lazy 준비를 지키던 mutex 가 그래서 사라졌다 — 늦게 붙는 잠금이
/// 아니라 아예 순서로 막는다.
///
/// `path` 는 프로세스 수명 동안 살아 있어야 한다 (호출자 소유, 여기서 해제하지 않는다).
/// 준비 실패는 로그 자체에 쓸 수 없으므로 stderr 에 한 번 명시한다.
pub fn init(allocator: std.mem.Allocator, path: []const u8) void {
    g_path = path;
    if (comptime builtin.target.os.tag == .windows) {
        // `\\?\` 접두사 — Win32 `MAX_PATH` (260) 를 넘는 경로도 열린다. 예전
        // `sliceToPrefixedFileW` 가 해 주던 일이고 (Zig 0.16 에서 `std.os.windows`
        // 밖으로 나갔다), 우리 경로는 항상 drive 절대경로라 접두사 조건을 만족한다.
        const prefixed = allocator.print("\\\\?\\{s}", .{path}) catch |err| {
            std.debug.print(messages.log_path_prepare_failed_format ++ "\n", .{@errorName(err)});
            return;
        };
        defer allocator.free(prefixed);
        g_path_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, prefixed) catch |err| {
            std.debug.print(messages.log_path_prepare_failed_format ++ "\n", .{@errorName(err)});
            return;
        };
    }
}

/// 실제 기록 파일 경로. process lifetime borrowed slice이며 호출자가 해제하지
/// 않는다. `init` 전이거나 준비가 실패한 경우에만 null.
pub fn filePath() ?[]const u8 {
    return g_path;
}

fn writeRaw(text: []const u8) void {
    if (builtin.target.os.tag == .windows) {
        // #282 D1 — POSIX 는 O_APPEND(아래)로 고쳤으나 Windows 는 createFile+seekFromEnd+
        // writeAll race 였다 (seek 와 write 사이 동시 writer 시 torn line). FILE_APPEND_DATA
        // 로 열면 OS 가 매 write 를 원자적으로 EOF 에 append — ConPty wait_thread(onPtyExit)
        // vs main thread 동시 write(shell exit 시점, post-mortem 로그 필요 순간)에도 줄이 안
        // 섞인다. 한 줄 단일 WriteFile — 작은 크기라 partial 없이 한 번에.
        //
        // #451 — 예전엔 `std.os.windows.OpenFile` 에 `sliceToPrefixedFileW` 결과를 넘겼다.
        // Zig 0.16 에서 둘 다 `std.os.windows` 밖으로 나가서, `init` 이 만들어 둔 `\\?\`
        // WTF-16 경로를 우리가 선언한 `CreateFileW` 에 그대로 넘긴다. 원자성의 근거는
        // 그대로 FILE_APPEND_DATA 이고 MAX_PATH 비의존도 접두사로 유지된다.
        const path_w = g_path_w orelse return;
        const handle = win32.CreateFileW(
            path_w.ptr,
            win32.FILE_APPEND_DATA,
            win32.FILE_SHARE_ALL,
            null,
            win32.OPEN_ALWAYS,
            win32.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return;
        defer _ = win32.CloseHandle(handle);
        var written: std.os.windows.DWORD = undefined;
        _ = win32.WriteFile(handle, text.ptr, @intCast(text.len), &written, null);
    } else {
        // O_APPEND — 커널이 매 write 를 파일 끝에 원자적으로 append (한 줄 < PIPE_BUF).
        // 여러 프로세스(메인 인스턴스 + `tildaz --toggle` 자식, #230)가 동시에 써도
        // 줄이 안 섞인다. 이전 createFile+seekFromEnd+writeAll 은 seek 와 write 사이
        // race 라 동시 writer 시 torn line 이 났다. 한 줄 단일 write — 작은 크기라
        // partial write 없이 한 번에 atomic append.
        //
        // #451 — 이 경로는 `Io` 로 올릴 수 없다. `Io.Dir` 의 파일 열기 옵션에 **append
        // 모드가 없어서** (`OpenFileOptions` · `CreateFileOptions` 전수 확인) O_APPEND
        // 원자성을 표현할 방법이 없다. 릴리즈 노트가 남긴 다른 길인 *"go lower: use
        // `std.posix.system` directly"* 를 택한다.
        const path = g_path orelse return;
        const posix = std.posix;
        const fd = posix.openat(posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch return;
        defer _ = posix.system.close(fd);
        _ = posix.system.write(fd, text.ptr, text.len);
    }
}

/// `[YYYY-MM-DD HH:MM:SS.mmm] [category] <fmt args>\n` 한 줄 append.
pub fn appendLine(category: []const u8, comptime fmt: []const u8, args: anytype) void {
    const t = impl.currentLocalTime();

    var buf: [2048]u8 = undefined;
    const prefix = std.mem.print(
        &buf,
        "[{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}] [{s}] ",
        .{ t.year, t.month, t.day, t.hour, t.min, t.sec, t.ms, category },
    ) catch return;

    const body = std.mem.print(buf[prefix.len..], fmt, args) catch return;

    const total = prefix.len + body.len;
    if (total + 1 > buf.len) return;
    buf[total] = '\n';
    writeRaw(buf[0 .. total + 1]);
}

/// #197 — verbose 토글. boot 시 한 번 set (main thread), 이후 read-only 라
/// thread race 없음. true 일 때만 `appendLineVerbose` 가 출력.
var g_verbose: bool = false;

pub fn setVerbose(v: bool) void {
    g_verbose = v;
}

/// #197 — protocol-level / timing / detail 전용 로그. `setVerbose(true)` (env
/// `TILDAZ_VERBOSE`) 일 때만 출력. 기본(production)은 lifecycle + summary 만 남겨
/// platform 간 분량 일관. 호출 형태는 `appendLine` 과 동일.
pub fn appendLineVerbose(category: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (!g_verbose) return;
    appendLine(category, fmt, args);
}

/// 여러 줄 블록을 timestamp / category prefix 없이 그대로 append. perf
/// 스냅샷처럼 자체 헤더 / 포맷을 가진 텍스트용.
pub fn appendBlock(text: []const u8) void {
    writeRaw(text);
}

/// 부팅 시 `[boot] tildaz v<ver> pid=<pid> exe=<full path>` 한 줄.
///
/// #451 — 실행파일 경로 조회가 `Io` 를 받는다 (`fs.selfExePath` ➡️
/// `std.process.executablePath`, 릴리즈 노트 upgrade guide). 기록 자체는 `Io` 를 안
/// 타므로 (`writeRaw` 는 raw syscall) `io` 가 필요한 것은 이 함수뿐이고, host 진입점
/// 세 곳에서만 부른다.
pub fn logStart(io: std.Io, version: []const u8) void {
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = if (std.process.executablePath(io, &exe_buf)) |n|
        exe_buf[0..n]
    else |_|
        "(unknown)";
    appendLine("boot", "tildaz v{s}  pid={d}  exe={s}", .{ version, impl.currentPid(), exe });
}

/// 정상 종료 시 `[exit] tildaz v<ver> pid=<pid>` 한 줄.
pub fn logStop(version: []const u8) void {
    appendLine("exit", "tildaz v{s}  pid={d}", .{ version, impl.currentPid() });
}

/// #197 — cross-platform `[startup] config loaded` 한 줄. 모든 host 가 동일
/// 필드 / 순서로 출력 — 이전엔 Linux / Win / mac 각각 다른 형식으로 verbose
/// 일관성이 깨졌었음 (Linux 가 fullest, Win 이 sparse).
///
/// `cfg` 는 `config.Config` (anytype 으로 받아 import 순환 회피).
pub fn logConfigLoaded(cfg: anytype) void {
    appendLine("startup", "config loaded: theme={s} shell={s} font_size={d} max_scroll={d} auto_start={} auto_start_hidden={} always_on_top={}", .{
        if (cfg.theme) |t| t.name else "default",
        cfg.shell,
        cfg.font_size_point,
        cfg.max_scroll_lines,
        cfg.auto_start,
        cfg.auto_start_hidden,
        cfg.always_on_top,
    });
}

/// #900 — 창을 숨긴 채 시작할지 정한 결과. 세 host 가 같은 줄을 남긴다. 숨김은 로그인 자동
/// 실행에만 걸리므로 (`RunOptions.startHidden`) 사람이 띄운 실행에는 이 줄이 없다.
pub const StartVisibility = enum {
    /// 자동 실행 + `auto_start_hidden` — 첫 hotkey 까지 숨긴다.
    hidden,
    /// 숨길 차례였지만 시작 안내가 떠야 해서 보인다 (#801).
    shown_for_notice,
};

pub fn logStartVisibility(v: StartVisibility) void {
    switch (v) {
        .hidden => appendLine("startup", "auto_start_hidden — started at login, window hidden until the first hotkey", .{}),
        .shown_for_notice => appendLine("startup", "auto_start_hidden ignored — a startup notice needs the window behind it", .{}),
    }
}

/// 세 host가 같은 의미와 형식을 써야 하는 진단 로그. platform 코드는 측정값과
/// 동작 결과만 넘기고 category / format string은 여기 한 곳에서 정한다 (#576).
pub fn logPanic(msg: []const u8, return_addr: usize) void {
    appendLine("panic", "{s}  return_addr=0x{x}", .{ msg, return_addr });
}

pub fn logRunFailed(err: anyerror) void {
    appendLine("fatal", "run failed: {s}", .{@errorName(err)});
}

pub fn logScrollbackOverride(lines: anytype, config_lines: anytype) void {
    appendLine("startup", "scrollback override: {d} lines (config {d})", .{ lines, config_lines });
}

pub fn logOutputWakeInstalled() void {
    appendLine("startup", "output wake installed (idle PTY notify)", .{});
}

/// #869 — 캡처 창 (새 인스턴스 · `Key Identifier Tool`) 에 지금 보이는 것. 자세한 로그
/// (`TILDAZ_VERBOSE`) 에만 남긴다.
///
/// 검사 도구가 읽는 줄이다. Windows 는 캡처 창이 표준 컨트롤이라 밖에서 글자를 읽지만,
/// Linux · macOS 는 창을 직접 그려서 읽을 길이 없다 — 화면에 보이는 것을 이 한 줄로 낸다.
/// `field` 는 칸의 글자, `kind` 는 그 글자의 종류 (`hotkey_status.FieldKind`), `status` 는 상태
/// 줄, `tone` 은 그 색 (`notice` · `problem`), `accept` 는 primary 버튼을 누를 수 있는가다.
pub fn logPromptState(field: []const u8, kind: []const u8, status: []const u8, tone: []const u8, accept: bool) void {
    // #919 — 상태 문구가 여러 줄일 수 있다 (쓰임 줄). 로그는 한 줄이어야 검사 도구가 읽으니 줄바꿈을
    // ` / ` 로 적는다.
    var flat_buf: [512]u8 = undefined;
    var n: usize = 0;
    for (status) |c| {
        const piece: []const u8 = if (c == '\n') " / " else &.{c};
        if (n + piece.len > flat_buf.len) break;
        @memcpy(flat_buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    appendLineVerbose("dialog", "prompt state field=\"{s}\" kind={s} status=\"{s}\" tone={s} accept={}", .{ field, kind, flat_buf[0..n], tone, accept });
}

pub fn logDisplayTiming(refresh_hz: f64) void {
    if (!std.math.isFinite(refresh_hz) or refresh_hz <= 0.0) return;
    appendLine("startup", "display timing: refresh={d:.3}Hz period={d:.3}ms", .{
        refresh_hz,
        1000.0 / refresh_hz,
    });
}

pub fn logPrimaryFont(family: []const u8, cell_w: anytype, cell_h: anytype, ascent: anytype, descent: anytype) void {
    appendLine("font", "primary family={s} cell_w={d} cell_h={d} ascent={d} descent={d}", .{
        family, cell_w, cell_h, ascent, descent,
    });
}

/// glyph atlas 가 가득 차서 통째로 비웠다. `kind` 는 어느 쪽이 찼는지다 — platform 마다
/// 라스터 경로가 갈리는 자리가 달라서 값도 다르다: Linux 는 텍스처 종류 (`gray` · `color`),
/// macOS 는 채우던 경로 (`glyph` · `cluster` · `icon`), Windows 는 (`icon` · `mono` · `color`).
///
/// **이 줄이 자주 보이면 atlas 를 더 키울 근거다 (`MAX_ATLAS_SIZE`).** 한 화면이 요구하는 글리프가 용량을
/// 넘으면 매 프레임 다시 차서 이 줄이 계속 늘어난다.
///
/// `glyphs` · `clusters` 는 비우기 직전에 담고 있던 항목 수 (단일 글리프 / 합성 cluster 로
/// 나눠 센다 — 둘의 비가 어긋나면 같은 그림을 두 번 담고 있다는 신호다), `filled_y` 는
/// 채운 높이 (px) 다. `fonts` 는 cluster 키에 실린 **서로 다른 폰트 객체 수**다 — 화면이
/// 한 폰트로 그려지는데 이 값이 1 을 넘으면 같은 그림이 폰트 주소별로 여러 번 담긴다는
/// 뜻이다 —
/// **이 둘이 실제 용량이다.** `INITIAL_ATLAS_SIZE` · `MAX_ATLAS_SIZE` 를 얼마로 할지는 산술이 아니라 이 값으로 정한다
/// (cluster 비트맵은 cell 보다 크고 `packRow` 가 줄마다 낭비를 낸다).
/// glyph atlas 를 **두 배로 키웠다** ([#584](https://github.com/ensky0/tildaz/issues/584) ②).
///
/// 비우고 재사용하는 대신 키우면 **프레임 중간에 비우는 상황 자체가 없어진다** — 이미 그린
/// 것의 UV 가 무효화될 일이 없다. 이 줄이 자주 보이면 `INITIAL_ATLAS_SIZE` 를 올릴 근거다.
pub fn logAtlasGrew(kind: []const u8, new_size: anytype, grows: anytype, glyphs: anytype, clusters: anytype) void {
    // #604 — `kind` 는 `logAtlasFull` 과 같은 자리다. Linux 는 gray · color surface 가 따로 커지므로 어느 쪽인지
    // 없으면 `glyphs` 수로 유추해야 했다 (실측에서 `glyphs=9` 가 color 였다). macOS 도 두 판이다 (#762).
    // Windows 는 판이 하나라 `main`.
    appendLine("gpu", "atlas grew to {d}x{d} ({s}, grows={d}, glyphs={d}, clusters={d})", .{
        new_size, new_size, kind, grows, glyphs, clusters,
    });
}

pub fn logAtlasFull(kind: []const u8, resets: anytype, glyphs: anytype, clusters: anytype, fonts: anytype, filled_y: anytype) void {
    appendLine("gpu", "atlas full — cleared and refilling ({s}, resets={d}, glyphs={d}, clusters={d}, fonts={d}, filled_y={d})", .{
        kind, resets, glyphs, clusters, fonts, filled_y,
    });
}

pub fn logPaneFocusByClick(id: anytype) void {
    appendLine("pane", "focus by click — active pane {}", .{id});
}

pub fn logPaneSplitTooSmall(direction: []const u8, min_cols: anytype, min_rows: anytype) void {
    appendLine("pane", "split {s} rejected: pane would be under {d}x{d}", .{ direction, min_cols, min_rows });
}

pub fn logPaneSplitTooMany(direction: []const u8, max_panes: anytype) void {
    appendLine("pane", "split {s} rejected: tab already has {d} panes", .{ direction, max_panes });
}

pub fn logPaneSplitFailed(err: anyerror) void {
    appendLine("pane", "split failed: {s}", .{@errorName(err)});
}

pub fn logPaneSplit(direction: []const u8, tab_index: anytype, pane_count: anytype, active_pane: anytype) void {
    appendLine("pane", "split {s} — tab {} has {} panes, active pane {}", .{
        direction, tab_index, pane_count, active_pane,
    });
}

pub fn logPaneFocus(direction: []const u8, active_pane: anytype) void {
    appendLine("pane", "focus {s} — active pane {}", .{ direction, active_pane });
}

pub fn logPaneEqualize(pane_count: anytype) void {
    appendLine("pane", "equalize — {} panes", .{pane_count});
}

pub fn logPaneZoom(enabled: bool, active_pane: anytype) void {
    appendLine("pane", "zoom {s} — active pane {}", .{ if (enabled) "on" else "off", active_pane });
}

/// #693 — 글자 크기 단축키. 세 host 가 같은 줄을 남긴다 (셀 크기는 host 가 잰 물리 px).
pub fn logFontSize(change: []const u8, size_point: f32, cell_w: anytype, cell_h: anytype) void {
    appendLine("font", "terminal font size {s} — {d} pt, cell {}x{} px", .{ change, size_point, cell_w, cell_h });
}

/// #693 — `-size` 회차는 격자를 고정하므로 글자 크기 단축키를 무시한다. 세 host 공통.
pub fn logFontSizeIgnoredForFixedGrid(change: []const u8) void {
    appendLine("font", "terminal font size {s} ignored — -size fixes the grid", .{change});
}

/// #693 · #692 — 글자 크기를 바꾸려다 폰트를 다시 만들지 못했다. 크기는 그대로 둔다. 세 host 공통.
pub fn logFontSizeRebuildFailed(err: anyerror, kept_point: f32) void {
    appendLine("font", "rebuildFonts failed: {s} — keeping {d} pt", .{ @errorName(err), kept_point });
}

pub fn logPaneSeparatorMoved(node: anytype, axis: []const u8, placed: anytype) void {
    appendLine("pane", "separator drag — node {} to {s} {}", .{ node, axis, placed });
}

pub fn logPaneSeparatorUnchanged(node: anytype) void {
    appendLine("pane", "separator drag — node {} unchanged (limit or same cell)", .{node});
}

/// #877 — 마지막 탭이 닫혔지만 끝내지 않고 새 셸로 이어 간다 (`on_last_tab_close = "hide"`).
pub fn logLastTabKept(was_visible: bool) void {
    appendLine("tab", "last tab closed — opened a new shell, window {s} (on_last_tab_close=hide)", .{
        if (was_visible) "hidden" else "was already hidden",
    });
}

/// #877 — 숨긴 채 새로 띄운 셸이 곧바로 또 끝났다. 셸이 뜨지 못하는 상태라 끝낸다.
pub fn logLastTabShellKeepsExiting(lived_ms: u64) void {
    appendLine("tab", "last tab closed — the new shell exited after {d}ms while hidden, quitting instead of retrying", .{lived_ms});
}

pub fn logNewTabFailed(err: anyerror) void {
    appendLine("tab", "new tab failed: {s}", .{@errorName(err)});
}

pub fn logTabReorderFailed(err: anyerror) void {
    appendLine("tab", "reorder failed: {s}", .{@errorName(err)});
}

pub fn logToggle(show: bool) void {
    appendLineVerbose("toggle", "{s}", .{if (show) "show" else "hide"});
}

/// #929 — 다른 앱에 z-order 를 양보한 창을 hotkey 로 앞으로 가져왔다 (숨기지 않았다).
pub fn logToggleRaise() void {
    appendLineVerbose("toggle", "raise", .{});
}

/// #801 — 다이얼로그가 떠 있어 hotkey 로 숨기지 않았다. verbose 가 아니다 — "hotkey 가 안
/// 먹는다" 는 신고에 이 줄이 답이라 늘 남긴다.
pub fn logToggleKeptForDialog() void {
    appendLine("toggle", "hide skipped — a dialog is open; brought it to the front", .{});
}

/// #197 — fatal / 시작 실패처럼 *사용자에게 직접 보여주는* 메시지를 한 번만
/// 받아 두 채널에 동일하게 보낸다:
///   1. stderr — 터미널에서 직접 실행한 사용자가 즉시 본다.
///   2. 로그 파일 — post-mortem 기록.
/// 호출처가 같은 문자열을 쓰므로 "로그엔 진단 한 줄, 화면엔 다른 문구" 식의
/// 내용 분기가 생기지 않는다 (이전엔 socket 실패 등이 같은 데이터를 두 번
/// 따로 포맷해 갈렸음). 메시지는 이미 렌더된 최종 텍스트 (multi-line 허용).
pub fn userFacing(category: []const u8, text: []const u8) void {
    std.debug.print("{s}\n", .{text});
    appendLine(category, "{s}", .{text});
}

test "filePath returns one process-lifetime path" {
    const first = filePath() orelse return error.SkipZigTest;
    const second = filePath() orelse return error.SkipZigTest;

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqual(@intFromPtr(first.ptr), @intFromPtr(second.ptr));
}
