const std = @import("std");
const run_options = @import("../run_options.zig");
const Runtime = @import("../runtime.zig").Runtime;
const app_version = @import("../version.zig");
const log = @import("../log.zig");
const perf = @import("../perf.zig");
const messages = @import("../messages.zig");
const terminal = @import("../terminal.zig");
const config_mod = @import("../config.zig");
const gsettings_hotkey = @import("linux/gsettings_hotkey.zig");
const wayland = @import("linux/wayland_minimal.zig");
const font_linux = @import("../font/linux/font.zig");
const font_validate = @import("../font/validate.zig");
const instance_context = @import("../instance_context.zig");

/// L13-α — 사용자 설정. macOS `g_config` 패턴 동등. `run()` 안에서 한 번
/// load 되고 wayland client 가 module 경계로 가져다 쓴다.
var g_config: ?config_mod.Config = null;

/// #758 — `Config.resolveFonts` 에 넘기는 Linux 판정. 렌더러가 쓰는 해석 (`familyInstalledDetail`
/// → `resolveRequested`) 그대로다. fontconfig 가 별칭 규칙으로 다른 폰트를 준 것 (`substituted`) 은
/// 폰트가 실재하므로 있음이다 (#406). `monospace` 도 이 갈래로 풀린다.
fn linuxFontAvailability(allocator: std.mem.Allocator, name: []const u8) config_mod.FontAvailability {
    return switch (font_linux.familyInstalled(allocator, name)) {
        .installed, .substituted => .installed,
        .missing => .missing,
        .unknown => .unknown,
    };
}

/// `$SHELL` env 우선, 없으면 `Defaults.shell` (= "/bin/bash"). POSIX 패턴 —
/// macOS host 의 `resolveShell` 과 동등.
fn resolveShell(rt: Runtime, allocator: std.mem.Allocator) []const u8 {
    if (rt.envAlloc(allocator, "SHELL") catch null) |s| return s;
    // #218 — Config.load 가 owned 인수를 기대 (disk 경로서 free) — fallback 도
    // dupe. OOM 시 static drift 는 극단 케이스(곧 종료).
    return allocator.dupe(u8, config_mod.Defaults.shell) catch config_mod.Defaults.shell;
}

/// wayland_minimal 이 `runBaselineWindow` 진입 시 module global 에서 꺼내
/// 쓰는 진입점. `run()` 이 먼저 load 한 뒤에만 valid.
pub fn config() *const config_mod.Config {
    return &g_config.?;
}

pub fn showPanic(msg: []const u8, addr: usize, _: ?*std.lang.StackTrace) noreturn {
    log.logPanic(msg, addr);
    // zig default panic — stderr 에 자동으로 file:line + backtrace dump.
    // 시연 시 `./zig-out/bin/tildaz 2>&1 | tee /tmp/run.log` 처럼 stderr 도
    // 캡처해야 보임. 우리 log file 에는 ret_addr 만 남기고 자세한 stack 은
    // stderr 캡처에 위임 — symbolicate 직접 구현 (SelfInfo / Module getSymbolAtAddress)
    // 보다 default 가 maintenance-light.
    std.debug.defaultPanic(msg, addr);
}

/// #869 — `tildaz --key`. 캡처 창 하나만 띄우고, 닫힐 때까지 돈다.
pub fn runKeyTool(rt: Runtime, allocator: std.mem.Allocator) void {
    wayland.runKeyToolStandalone(rt, allocator);
}

pub fn showFatalRunError(rt: Runtime, allocator: std.mem.Allocator, err: anyerror) void {
    // #197 — 사용자 메시지를 stderr + 로그에 동일하게 (log.userFacing). 로그와
    // 화면 내용이 갈리지 않는다.
    switch (err) {
        error.LinuxWaylandBackendNotImplemented => {
            log.userFacing("fatal", messages.linux_backend_not_ready_msg);
        },
        // Wayland socket 실패는 `Client.init` 안에서 path / env 까지 포함한
        // 정확한 메시지를 이미 stderr + log 양쪽에 남겼다. 여기선 errorName 만
        // compact 하게 한 줄 — generic 본문을 다시 내면 그 진단을 가린다.
        //
        // #577 — 다이얼로그도 띄우지 않는다. Wayland 에 연결할 수 없다는 것이 이 오류의
        // 내용이므로, Wayland 로 그리는 안내는 정의상 뜰 수 없다.
        error.WaylandSocketUnavailable => {
            log.logRunFailed(err);
        },
        // #336 — bringUpInitialSurface 가 이미 showError(host overlay 또는 stderr
        // fallback)로 안내했다. 여기선 log 만 — generic 본문을 다시 내면 그 안내를 가린다.
        error.MainSurfaceUnmappable => {
            log.appendLine("fatal", "run failed: main surface unmappable before first frame (#336)", .{});
        },
        else => {
            var buf: [256]u8 = undefined;
            const config_notice = config_mod.pendingFatalNotice();
            const text = messages.runFailureMessage(&buf, err, config_notice);
            // stderr + 로그를 **먼저** 남긴다 — 아래 다이얼로그는 사용자가 닫을 때까지
            // 돌아오지 않으므로, 뒤에 두면 창을 안 닫고 프로세스를 죽인 회차에 아무것도
            // 안 남는다 (`dialog.showFatal` 이 같은 순서를 쓰는 이유, #510).
            //
            // #583 B7 — 단, 담긴 config 문구는 **담을 때 이미 나갔다** (`publishFatalNotice`).
            // 조건 없이 내면 사용자가 같은 여섯 줄을 두 번 본다 (첫 실기에서 그랬다).
            // worker 경로 (`wayland_minimal.zig` 의 config fatal) 가 예전부터 쓰는 규칙과 같다.
            if (!messages.usesConfigNotice(err, config_notice)) log.userFacing("fatal", text);
            // #577 — **여기가 이 이슈의 원인 ② 다.** 예전에는 위 한 줄로 끝이라, launcher
            // 가 기동 실패를 알려도 `.desktop` 실행에서는 stderr 가 어디에도 붙지 않아
            // 사용자가 아무것도 보지 못했다. Windows (`MessageBoxW`) · macOS (`NSAlert`) 는
            // 같은 자리에서 OS 모달을 띄웠다 — SPEC §0 #1 이 깨진 자리였다.
            //
            // launcher 는 `host.run` 을 거치지 않아 `Client` 가 없으므로 `dialog.showError`
            // 로는 안 된다 (등록된 backend 가 없어 stderr fallback 으로 되돌아간다). 그래서
            // 창도 PTY 도 없이 다이얼로그만 세우는 경로를 쓴다.
            wayland.showFatalStandalone(rt, allocator, messages.error_title, text);
        },
    }
    std.process.exit(1);
}

pub fn run(rt: Runtime, opts: run_options.RunOptions) !void {
    log.logStart(rt.io, app_version.string);
    defer log.logStop(app_version.string);
    // #396 — 측정 인스턴스면 종료 직전에 perf 스냅숏을 남긴다. `defer` 는 LIFO 라
    // 위의 `logStop` **보다 먼저** 돈다 — 로그 파일이 닫히기 전이어야 한다.
    // worker 는 no-op (게이트는 `instance_context.isStress`).
    defer perf.dumpOnExit(rt);
    // #197 — env TILDAZ_VERBOSE 면 protocol/timing/detail 로그까지 (기본은 lifecycle).
    log.setVerbose(rt.envHas("TILDAZ_VERBOSE"));

    // #821 — 본체 할당자 (`Runtime.gpa` — std 시작 코드가 모드에 맞게 고른 `init.gpa`).
    const alloc = rt.gpa;

    if (rt.envHas("TILDAZ_LINUX_PTY_SMOKE")) {
        try runPtySmoke(rt, alloc);
        return;
    }

    // L13-α — `Config.load` (cross-platform). 첫 실행 시 XDG config 아래
    // `tildaz/config_N.json` template 생성, 이후 실행은 disk 값 그대로. shell_resolved
    // 는 macOS / Windows host 와 같은 의미 — 첫 실행 시 disk JSON 에 명시될
    // shell path 결정.
    const shell_resolved = resolveShell(rt, alloc);
    g_config = config_mod.Config.load(rt, alloc, shell_resolved);
    defer if (g_config) |*c| c.deinit(alloc);
    const cfg = &g_config.?;
    log.logConfigLoaded(cfg.*);
    // #758 — 없는 폰트는 시작을 막지 않는다. 주 폰트는 fontconfig 의 `monospace` 로 바꾸고 대체
    // 폰트는 뺀다 (`Config.resolveFonts` — 세 OS 공통 규칙). **렌더러가 폰트를 만들기 전**
    // (`Client.init`) 이어야 해서 여기서 부른다.
    cfg.resolveFonts(alloc, alloc, linuxFontAvailability);
    // #758 — `monospace` 마저 못 쓰면 폰트가 하나도 없는 기기다 (fontconfig 의 `monospace` 는 폰트가
    // 하나라도 있으면 무언가로 풀린다). Linux 는 다이얼로그 글자도 앱이 직접 그려서 안내를 화면에
    // 그릴 수 없고, 렌더러를 만들면 그 자리에서 `NoFaceLoaded` 로 실패해 원인 없는 문구만 남는다
    // (Linux 실기 · 폰트 0 개). 그래서 창을 만들기 전에 폰트 안내를 로그와 표준 오류에 남기고 끝낸다.
    if (cfg.font_unusable) {
        const chain = cfg.font_families[0..cfg.font_family_count];
        var font_msg_buf: [2048]u8 = undefined;
        log.userFacing("fatal", font_validate.notFoundMessage(rt, &font_msg_buf, chain[0], chain));
        std.process.exit(1);
    }

    // deb/rpm/pkg/AppImage resources are installed below <prefix>/share/tildaz.
    // GNOME · Cinnamon은 Shell extension이 drop-down lifecycle과 hotkey를 함께
    // 맡는다 (#676). 처음 준비한 확장만 활성화하고, 사용자가 꺼 둔 상태는 보존한다.
    const shell_extension_status = gsettings_hotkey.prepareShellExtension(rt, alloc);
    // #758 — 확장이 config 를 직접 읽는 데스크톱이면, 이 worker 가 그 내용을 무시했는지를 남긴다
    // (`recordIgnoredConfig` 주석). hotkey 상태를 기다리기 전이어야 한다.
    if (shell_extension_status != .not_applicable) {
        if (instance_context.workerIndex()) |index| {
            gsettings_hotkey.recordIgnoredConfig(rt, alloc, index, cfg.ignored_content_sha256);
            // #900 — 숨김은 확장이 한다. 자동 실행으로 뜬 창만 숨기도록 확장에게 알린다.
            gsettings_hotkey.recordAutostartLaunch(rt, alloc, index, opts.autostart and !opts.isStressRun());
        }
    }

    // GNOME/Cinnamon + tildaz extension: show/hide lifecycle 을 extension 이 담당한다.
    // auto_start_hidden(surface 보류)는 extension 이 잡을 *창 자체* 를 없애 무한 재launch
    // 를 유발하므로(실측) 무시 — tildaz 는 항상 창을 만들고, 숨김(auto_start_hidden=true)
    // 은 extension 이 map 직후 minimize + skip_taskbar 로 처리한다.
    // in-memory 값만 바꾼다. extension 은 disk config 의 원래 auto_start_hidden 를 다시
    // 읽어 최초 minimize 여부를 결정하므로 disk 에 false 를 쓰면 안 된다.
    switch (shell_extension_status) {
        .active => |owner| {
            g_config.?.auto_start_hidden = false;
            log.appendLine("autostart", "{s} + extension — auto_start_hidden override (extension handles show/hide via minimize)", .{owner.displayName()});
        },
        else => {},
    }

    try wayland.runBaselineWindow(rt, alloc, &g_config.?, opts, shell_extension_status);
}

fn runPtySmoke(rt: Runtime, allocator: std.mem.Allocator) !void {
    var done = std.atomic.Value(bool).init(false);
    var backend = try terminal.TerminalBackend.init(.{
        .rt = rt,
        .allocator = allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
    });
    defer backend.deinit();

    try backend.startReadThread(smokeRead, smokeExit, null, &done);
    _ = try backend.write("printf 'tildaz linux pty ok\\n'; exit\n");

    var elapsed_ms: u64 = 0;
    while (!done.load(.acquire) and elapsed_ms < 2000) : (elapsed_ms += 10) {
        rt.sleepNs(10 * std.time.ns_per_ms);
    }
}

fn smokeRead(data: []const u8, _: ?*anyopaque) void {
    std.debug.print("{s}", .{data});
}

fn smokeExit(userdata: ?*anyopaque) void {
    const done: *std.atomic.Value(bool) = @ptrCast(@alignCast(userdata.?));
    done.store(true, .release);
}
