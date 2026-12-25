// 사용자 데이터 파일 (config_N.toml / tildaz_N.log) 의 absolute 절대 경로 — OS
// 표준 위치를 따른다 (SPEC.md §11.1, AGENTS.md "platform native first").
// 로그 파일명은 config 파일명 (config_N.toml) 과 같은 `이름_번호` 형식.
//
// 디렉터리 이름은 `app_id.name` 하나가 정한다 — 개발 빌드는 `tildaz-dev` 라 릴리즈와
// 파일이 겹치지 않는다 ([#654](https://github.com/ensky0/tildaz/issues/654)). 아래 표의
// `<name>` 이 그 값이다.
//
//   Windows: %APPDATA%\<name>\config_N.toml   (Microsoft 표준)
//            %APPDATA%\<name>\tildaz_N.log
//   macOS:   $XDG_CONFIG_HOME/<name>/config_N.toml (fallback: $HOME/.config)
//            $HOME/Library/Logs/<name>/tildaz_N.log  (Apple HIG — Console.app 인덱싱)
//   Linux:   $XDG_CONFIG_HOME/<name>/config_N.toml (fallback: $HOME/.config)
//            $XDG_STATE_HOME/<name>/tildaz_N.log (fallback: $HOME/.local/state)
//
// 파일 이름 (`config_N.toml` · `tildaz_N.log`) 에는 dev 를 섞지 않는다 — 디렉터리가 이미
// 갈렸으므로 충분하고, 두 군데에 같은 구분을 두면 한쪽만 갱신된다. **macOS 로그만
// 예외였다** — 예전에는 `~/Library/Logs/` 바로 아래 파일로 두어 디렉터리에 앱 이름이
// 없었고, 그래서 dev 를 가를 자리가 없었다. 이제 다른 OS 와 같이 앱 디렉터리를 둔다
// (릴리즈 경로도 `~/Library/Logs/tildaz/` 로 옮겨졌다 — 릴리즈 노트에 적었다).
//
// 모두 allocator-based — 호출처가 free 책임. 부모 디렉토리는 자동 생성
// (이미 존재하면 무시). config 모듈과 log 모듈에서 사용한다. 로그 경로는
// `log.zig`가 프로세스 수명 동안 한 번만 보관하고, 기록 / About / Open Log가
// 그 값을 함께 써 실제 파일과 사용자에게 보이는 경로가 갈라지지 않는다.

// #451 — Zig 0.16 에서 환경변수와 파일 IO 가 전역 함수를 떠나 `Environ` · `Io` 를
// 거치게 됐다. 이 모듈은 그 둘을 가장 많이 쓰는 자리라 `Runtime` 을 인자로 받는다
// (릴리즈 노트가 지정한 두 길 중 "context struct" — `runtime.zig` 주석 참고).
const std = @import("std");
const test_text = @import("test_text.zig");
const builtin = @import("builtin");
const app_id = @import("app_id.zig");
const instance_context = @import("instance_context.zig");
const Runtime = @import("runtime.zig").Runtime;

pub fn configPath(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    return configPathFor(rt, allocator, instance_context.requireWorkerIndex());
}

pub fn configPathFor(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try configDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}config_{d}.toml", .{ dir, sep, index });
}

pub fn logPath(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    const dir = try logDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    var name_buf: [32]u8 = undefined;
    const name = try logFileName(
        &name_buf,
        instance_context.currentRole(),
        instance_context.workerIndex() orelse 0,
    );
    return logPathFromDir(allocator, dir, name);
}

/// 로그 파일 이름. **측정 인스턴스는 worker 와 다른 파일에 쓴다**
/// ([#382](https://github.com/ensky0/tildaz/issues/382)).
///
/// index 로만 이름을 만들면 측정 인스턴스 (index 0) 가 사용자 세션과 같은
/// `tildaz_0.log` 에 append 한다. 줄이 섞이지는 않지만 pid 가 붙는 줄이 `boot` / `exit`
/// 둘뿐이라, 사후에 어느 줄이 사용자 세션인지 가릴 수 없다 — #382 자체가 실기 로그로
/// 진단된 사안인데 그 진단 채널이 측정으로 오염된다 (macOS 실기 검증에서 실제로 겪었다).
pub fn logFileName(buf: []u8, role: instance_context.Role, index: u32) ![]const u8 {
    return switch (role) {
        .worker => try std.mem.print(buf, "tildaz_{d}.log", .{index}),
        // index 를 붙이지 않는다 — 창 타이틀 (`instances.stress_window_title`) 과 같은
        // 이유다. 측정은 한 번에 하나만 돌리고, 어떤 index 로 실행하든 worker 의 파일에서
        // 빠지는 것이 목적이다.
        .stress => "tildaz_stress.log",
    };
}

fn logDir(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    if (builtin.target.os.tag == .windows) {
        const appdata = try rt.envAlloc(allocator, "APPDATA");
        defer allocator.free(appdata);
        return allocator.print("{s}\\{s}", .{ appdata, app_id.name });
    } else if (builtin.target.os.tag == .macos) {
        // `~/Library/Logs/<name>/` — 예전에는 `~/Library/Logs/` 바로 아래에 파일을 두어
        // 세 OS 중 여기만 앱 디렉터리가 없었다 (#654 ⓓ). Apple HIG 는 앱 디렉터리도
        // 표준으로 인정하고, 이 자리가 갈려야 dev 와 릴리즈 로그가 섞이지 않는다.
        const home = try rt.envAlloc(allocator, "HOME");
        defer allocator.free(home);
        return allocator.print("{s}/Library/Logs/{s}", .{ home, app_id.name });
    } else {
        const base = try stateHome(rt, allocator);
        defer allocator.free(base);
        return allocator.print("{s}/{s}", .{ base, app_id.name });
    }
}

fn logPathFromDir(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}{s}", .{ dir, sep, name });
}

pub fn configDir(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    if (builtin.target.os.tag == .windows) {
        const appdata = try rt.envAlloc(allocator, "APPDATA");
        defer allocator.free(appdata);
        return allocator.print("{s}\\{s}", .{ appdata, app_id.name });
    }
    const base = try configHome(rt, allocator);
    defer allocator.free(base);
    return allocator.print("{s}/{s}", .{ base, app_id.name });
}

/// Linux · macOS 사용자 config base. 유효한 절대 XDG_CONFIG_HOME을 우선하고
/// unset/empty/relative 값은 XDG 기본인 $HOME/.config로 fallback한다.
pub fn configHome(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    return xdgHome(rt, allocator, "XDG_CONFIG_HOME", "/.config");
}

/// #700 — Linux 사용자 data base. desktop 항목 (`applications/`) · GNOME · Cinnamon 확장
/// (`gnome-shell/extensions/` · `cinnamon/extensions/`) 이 여기 산다. 두 셸 모두
/// `g_get_user_data_dir()` (= 이 규칙) 으로 사용자 확장을 찾는다 — 이 기기의 libshell-51 ·
/// libcinnamon 이 그 심볼을 쓰고, Cinnamon `js/ui/extension.js:58` 이 `global.userdatadir` 를 쓴다.
pub fn dataHome(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    return xdgHome(rt, allocator, "XDG_DATA_HOME", "/.local/share");
}

/// #700 — 우리가 고친 사용자 파일 (COSMIC 단축키 파일) 의 원본을 두는 곳.
/// `$XDG_STATE_HOME/<id>/backup` — 로그와 같은 상태 폴더다. 고친 파일 옆에 두지 않는 이유는
/// COSMIC 이 그 설정 폴더 안의 파일을 하나하나 키로 읽어서, 거기 두면 엉뚱한 키가 생기기 때문이다.
pub fn backupDir(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    const base = try stateDir(rt, allocator);
    defer allocator.free(base);
    return allocator.print("{s}/backup", .{base});
}

/// #700 — Linux 상태 폴더 `$XDG_STATE_HOME/<id>` (로그와 같은 곳). 사용자 설정이 아니라 앱이
/// 기억해 둘 사실 (예: 자동 시작 항목을 만든 적이 있다) 을 둔다.
pub fn stateDir(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    const base = try stateHome(rt, allocator);
    defer allocator.free(base);
    return allocator.print("{s}/{s}", .{ base, app_id.name });
}

/// Linux 사용자 state base. log가 여기에 tildaz/를 붙인다.
fn stateHome(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    return xdgHome(rt, allocator, "XDG_STATE_HOME", "/.local/state");
}

fn xdgHome(rt: Runtime, allocator: std.mem.Allocator, env_name: []const u8, fallback_suffix: []const u8) ![]u8 {
    if (rt.envAlloc(allocator, env_name) catch null) |dir| {
        if (dir.len != 0 and std.Io.Dir.path.isAbsolute(dir)) return dir;
        allocator.free(dir);
    }
    const home = try rt.envAlloc(allocator, "HOME");
    defer allocator.free(home);
    return resolveXdgHome(allocator, null, home, fallback_suffix);
}

/// env를 읽지 않는 pure helper — empty/relative/absolute 경계를 단위 테스트한다.
fn resolveXdgHome(
    allocator: std.mem.Allocator,
    candidate: ?[]const u8,
    home: []const u8,
    fallback_suffix: []const u8,
) ![]u8 {
    if (candidate) |dir| {
        if (dir.len != 0 and std.Io.Dir.path.isAbsolute(dir)) return allocator.dupe(u8, dir);
    }
    return allocator.print("{s}{s}", .{ home, fallback_suffix });
}

pub fn ensureConfigDir(rt: Runtime, allocator: std.mem.Allocator) !void {
    const dir = try configDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
}

/// process ownership 파일은 사용자 config가 아닌 transient state다.
/// Linux는 login session runtime 경로를 우선하고, 나머지는 OS 표준 local
/// cache 경로를 사용한다. XDG_RUNTIME_DIR가 없는 Linux session은 XDG cache로
/// fallback한다.
///
/// **이름과 모양을 세 OS 에서 맞춘다** ([#654](https://github.com/ensky0/tildaz/issues/654)).
/// 예전에는 macOS 만 `TildaZ` (대문자) 였고 (ⓐ), `/run` 이 Windows · Linux cache 에는
/// 붙고 macOS · Linux runtime 에는 없었다 (ⓑ). 이제 전부 `<base>/<name>/run` 이다.
pub fn lockDir(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    if (builtin.target.os.tag == .windows) {
        const local_appdata = try rt.envAlloc(allocator, "LOCALAPPDATA");
        defer allocator.free(local_appdata);
        return allocator.print("{s}\\{s}\\run", .{ local_appdata, app_id.name });
    }

    if (builtin.target.os.tag == .macos) {
        const home = try rt.envAlloc(allocator, "HOME");
        defer allocator.free(home);
        return allocator.print("{s}/Library/Caches/{s}/run", .{ home, app_id.name });
    }

    if (rt.envAlloc(allocator, "XDG_RUNTIME_DIR") catch null) |runtime_dir| {
        defer allocator.free(runtime_dir);
        if (runtime_dir.len != 0 and std.Io.Dir.path.isAbsolute(runtime_dir)) return linuxLockDir(allocator, runtime_dir, null, "");
    }
    if (rt.envAlloc(allocator, "XDG_CACHE_HOME") catch null) |cache_dir| {
        defer allocator.free(cache_dir);
        if (cache_dir.len != 0 and std.Io.Dir.path.isAbsolute(cache_dir)) return linuxLockDir(allocator, null, cache_dir, "");
    }
    const home = try rt.envAlloc(allocator, "HOME");
    defer allocator.free(home);
    return linuxLockDir(allocator, null, null, home);
}

/// 세 갈래 모두 `<base>/<name>/run` 으로 맞춘다 — 예전에는 runtime 갈래에만 `/run` 이
/// 없었다 (#654 ⓑ). `$XDG_RUNTIME_DIR` 갈래가 한 단계 깊어지므로 단일 인스턴스 소켓의
/// `sun_path` (108 바이트) 여유를 `single_instance.zig` 에서 함께 본다.
fn linuxLockDir(
    allocator: std.mem.Allocator,
    runtime_dir: ?[]const u8,
    cache_dir: ?[]const u8,
    home: []const u8,
) ![]u8 {
    if (runtime_dir) |dir| return allocator.print("{s}/{s}/run", .{ dir, app_id.name });
    if (cache_dir) |dir| return allocator.print("{s}/{s}/run", .{ dir, app_id.name });
    return allocator.print("{s}/.cache/{s}/run", .{ home, app_id.name });
}

pub fn instanceLockPath(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}instance{d}.lock", .{ dir, sep, index });
}

pub fn instanceEndpointStatePath(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}instance{d}.endpoint", .{ dir, sep, index });
}

/// #510 — GNOME · Cinnamon Shell extension 이 전역 hotkey grab 결과를 남기는 자리.
///
/// **왜 별도 파일인가.** extension 은 `grab_accelerator` 가 실패한 것을 알지만 tildaz 로
/// 돌려줄 채널이 하나도 없었다 (조사 결과: 지금 있는 것은 "extension 이 우리를 spawn 한다"
/// 한 방향뿐이다). 그리고 GNOME 로그인 경로에서는 **그 실패가 worker 가 태어나기도 전에
/// 확정된다** — extension 의 `enable()` 안에서 `--autostart` 로 우리를 띄우기 때문이다.
/// 그래서 실시간 통보가 아니라 *worker 가 부팅 때 읽는 상태 파일* 이 유일하게 성립하는
/// 형태다.
///
/// **왜 `lockDir` 인가.** config 디렉터리에 두면 안 된다 — extension 이 그 디렉터리를
/// `Gio.FileMonitor` 로 통째로 감시하고 있어서, 거기 쓰면 자기 감시가 깨어나 config 재독
/// → accelerator 재등록 → 재실패 → 재기록의 **자가 루프**가 된다. `lockDir` 는 tmpfs 이고
/// 세션 수명이라 (`$XDG_RUNTIME_DIR/tildaz`) 그 감시와 무관하다.
///
/// **`instanceN.endpoint` 를 재사용하지 않는 이유**는 방향이 반대라서다. 그 파일은 worker 가
/// 쓰고 launcher 가 읽으며 `waitUntilRunning` 이 그 값에 기대고 있다.
pub fn instanceHotkeyStatePath(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}instance{d}.hotkey", .{ dir, sep, index });
}

/// #758 — worker 가 **config 내용을 무시하고 기본값으로 시작했다** 는 표시를 남기는 자리
/// (`gsettings_hotkey.recordIgnoredConfig`). GNOME · Cinnamon 확장이 읽는다. 위 hotkey 상태
/// 파일과 방향이 반대다 — 그쪽은 확장이 쓰고 worker 가 읽는다. 같은 디렉터리인 이유도 같다
/// (확장이 감시하는 config 디렉터리에 두지 않는다). 확장은 이 디렉터리도 감시하되 이 이름에만
/// 반응한다 — 자기가 쓰는 `instanceN.hotkey` 에 반응하면 자가 루프다.
pub fn instanceIgnoredConfigPath(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}instance{d}.config-ignored", .{ dir, sep, index });
}

/// #900 — worker 가 **로그인 자동 실행으로 떴다** 는 표시 (`gsettings_hotkey.recordAutostartLaunch`).
/// GNOME · Cinnamon 에서는 숨김을 확장이 하므로, 확장이 창을 map 할 때 이 파일이 있어야만
/// `auto_start_hidden` 으로 숨긴다. 사람이 띄운 worker 는 시작할 때 이 파일을 지운다. 자리는 위
/// `config-ignored` 와 같다 — 쓰는 쪽 (worker) 과 읽는 쪽 (확장) 의 방향도 같다.
pub fn instanceAutostartMarkerPath(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}instance{d}.autostart", .{ dir, sep, index });
}

/// #708 — 업그레이드 넘어가는 동안 옛 확장이 쓰는 자리. v0.10.1 까지의 확장은 runtime
/// 갈래에 `/run` 없이 `$XDG_RUNTIME_DIR/tildaz/instanceN.hotkey` 에 썼다 (#654 ⓑ 이전).
/// 확장 코드는 셸이 로그인 때 한 번만 올리므로, 업그레이드 뒤 첫 실행에는 **옛 확장 + 새 앱**
/// 이 된다. 그때 새 자리만 보면 확장이 도는데도 "확장이 필요하다" 로 멈춘다 (2026-10-09
/// Cinnamon 6.6.9 실기). 릴리즈 판만이다 — dev 판은 처음부터 새 자리였다. cache 갈래는
/// 그때도 `/run` 이 있어서 바뀌지 않았다. 새 확장은 켜질 때 이 파일을 지운다.
/// 몇 릴리즈 뒤 (옛 확장이 남은 사용자가 없을 때) 이 함수와 그 호출을 지운다.
pub fn legacyHotkeyStatePath(rt: Runtime, allocator: std.mem.Allocator, index: u32) !?[]u8 {
    if (builtin.target.os.tag != .linux) return null;
    return legacyHotkeyStatePathFor(allocator, app_id.is_dev, rt.environ.getPosix("XDG_RUNTIME_DIR"), index);
}

fn legacyHotkeyStatePathFor(allocator: std.mem.Allocator, is_dev: bool, runtime_dir: ?[]const u8, index: u32) !?[]u8 {
    if (is_dev) return null;
    const dir = runtime_dir orelse return null;
    if (dir.len == 0 or !std.Io.Dir.path.isAbsolute(dir)) return null;
    return try allocator.print("{s}/tildaz/instance{d}.hotkey", .{ dir, index });
}

test "#708 the old extension's hotkey state path is the release runtime path without /run" {
    const a = std.testing.allocator;
    const p = (try legacyHotkeyStatePathFor(a, false, "/run/user/1000", 0)).?;
    defer a.free(p);
    try std.testing.expectEqualStrings("/run/user/1000/tildaz/instance0.hotkey", p);
    // dev 판 · runtime 이 없거나 상대 경로면 옛 자리가 없다.
    try std.testing.expect((try legacyHotkeyStatePathFor(a, true, "/run/user/1000", 0)) == null);
    try std.testing.expect((try legacyHotkeyStatePathFor(a, false, null, 0)) == null);
    try std.testing.expect((try legacyHotkeyStatePathFor(a, false, "", 0)) == null);
    try std.testing.expect((try legacyHotkeyStatePathFor(a, false, "run/user", 0)) == null);
}

pub fn launcherLockPath(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    const dir = try lockDir(rt, allocator);
    defer allocator.free(dir);
    try ensureDir(rt, dir);
    const sep: u8 = if (builtin.target.os.tag == .windows) '\\' else '/';
    return allocator.print("{s}{c}launcher.lock", .{ dir, sep });
}

/// 중간 단계 포함 재귀 디렉토리 생성 (`~/.local/state/tildaz` 같이 깊은 경로용).
/// 절대경로 component 는 leading `/` 를 유지해 makeDir 이 dirfd 무시하고 그대로
/// 생성. 다른 모듈 (`autostart/linux.zig`) 도 이걸 쓴다 — 자체 wrapper 금지 (#282 G7).
pub fn ensureDir(rt: Runtime, dir: []const u8) !void {
    // #451 — `fs.Dir.makePath` ➡️ `std.Io.Dir.createDirPath` (릴리즈 노트 upgrade guide).
    try std.Io.Dir.cwd().createDirPath(rt.io, dir);
}

fn currentPid() u32 {
    return switch (builtin.target.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

/// #282 G6 — atomic write-if-changed. `path` 의 기존 내용이 `content` 와 같으면
/// 아무것도 쓰지 않고 `false`, 다르거나 파일이 없으면 같은 디렉토리의 temp 에
/// 쓰고 fsync 후 rename 으로 원자 교체하고 `true`. temp 를 대상과 같은 fs 에 두어
/// rename 원자성을 보장(부분 기록 파일이 남지 않음). 새 파일은 mode 0o644 — desktop
/// entry / plist / 셸 확장 / cosmic 단축키 파일의 표준. autostart·instance_identity·
/// shell_extension·cosmic sync 의 5벌 복제를 대체.
///
/// #700 — 사용자가 만든 파일도 이 함수로 쓴다 (`config_N.toml` · COSMIC 단축키 파일).
/// 그래서 두 가지를 지킨다 (Qt `QSaveFile` 과 같은 규칙).
///   - **링크는 따라가 대상 파일을 바꾼다.** `path` 자리에서 rename 하면 링크가 일반
///     파일로 바뀌어, dotfiles 를 링크로 관리하는 사용자의 원본과 끊긴다.
///   - **기존 파일의 권한을 유지한다.** 사용자가 0600 으로 둔 파일을 0644 로 넓히지 않는다.
pub fn writeFileIfChanged(rt: Runtime, allocator: std.mem.Allocator, path: []const u8, content: []const u8) !bool {
    // 대상이 없으면 `realPathFileAbsoluteAlloc` 이 실패하고 `path` 그대로 새로 만든다.
    // std 문서가 이 함수의 플랫폼 지원이 제한적이라고 적어서 Windows 는 쓰지 않는다 —
    // 거기서 이 함수가 쓰는 것은 우리 config 뿐이고 링크로 관리하는 관례도 드물다.
    const resolved: ?[:0]u8 = if (builtin.target.os.tag == .windows)
        null
    else
        std.Io.Dir.realPathFileAbsoluteAlloc(rt.io, path, allocator) catch null;
    defer if (resolved) |r| allocator.free(r);
    const target: []const u8 = if (resolved) |r| r else path;

    // 0o644 는 desktop entry / plist / 셸 확장 / cosmic 단축키 파일의 표준이다 —
    // `Permissions.default_file` (POSIX 0o666 + umask) 로 바꾸면 umask 에 따라
    // 결과가 갈리므로 명시값을 유지한다. Windows 는 mode 개념이 없어 기본값.
    var permissions: std.Io.File.Permissions =
        if (builtin.target.os.tag == .windows) .default_file else .fromMode(0o644);
    var keep_permissions = false;

    // #451 — 파일 IO 가 전부 `Io` 를 받는다. `readToEndAlloc` 은 `File.Reader` 의
    // `allocRemaining` 으로 갔고 (릴리즈 노트 *fs.File.readToEndAlloc*), `mode` 는
    // `permissions` 로 이름과 타입이 바뀌었다 (`fs.File.Mode` ➡️ `Io.File.Permissions`).
    if (std.Io.Dir.openFileAbsolute(rt.io, target, .{})) |existing| {
        defer existing.close(rt.io);
        if (builtin.target.os.tag != .windows) {
            if (existing.stat(rt.io)) |stat| {
                permissions = stat.permissions;
                keep_permissions = true;
            } else |_| {}
        }
        var existing_reader = existing.reader(rt.io, &.{});
        if (existing_reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024))) |old| {
            defer allocator.free(old);
            if (std.mem.eql(u8, old, content)) return false;
        } else |_| {}
    } else |_| {}

    const temp_path = try allocator.print("{s}.tildaz-{d}.tmp", .{ target, currentPid() });
    defer allocator.free(temp_path);
    errdefer std.Io.Dir.deleteFileAbsolute(rt.io, temp_path) catch {};
    {
        const temp = try std.Io.Dir.createFileAbsolute(rt.io, temp_path, .{
            .truncate = true,
            .permissions = permissions,
        });
        defer temp.close(rt.io);
        // 만들 때 준 권한은 umask 로 줄어든다. 기존 파일의 권한을 그대로 옮기려고 한 번 더 명시한다.
        // 새 파일은 예전처럼 umask 를 따른다.
        if (keep_permissions) try temp.setPermissions(rt.io, permissions);
        try temp.writeStreamingAll(rt.io, content);
        try temp.sync(rt.io);
    }
    // `renameAbsolute` 는 `io` 를 **마지막** 인자로 받는다 (다른 `Io.Dir` 함수와 순서가 다르다).
    try std.Io.Dir.renameAbsolute(temp_path, target, rt.io);
    return true;
}

/// #451 — Zig 0.16 은 환경변수를 `main` 밖에서 못 읽게 했다 (릴리즈 노트 *Environment
/// Variables and Process Arguments Become Non-Global*). 그래서 테스트는 실제 환경 대신
/// **합성 `Environ`** 을 만들어 쓴다 — 값이 고정되니 기계마다 결과가 갈리지도 않는다.
/// Windows 는 블록이 PEB 전역 참조 (`GlobalBlock`) 라 주입할 수 없어 실제 환경을 쓴다.
fn testRuntime() Runtime {
    return .{
        .io = std.testing.io,
        .environ = if (builtin.target.os.tag == .windows)
            .{ .block = .global }
        else
            .{ .block = .{ .slice = &[_:null]?[*:0]const u8{"HOME=/home/test"} } },
        .gpa = std.testing.allocator,
    };
}

test "#700 writeFileIfChanged keeps links and permissions of a user's file" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);

    // 새 파일 · 같은 내용.
    const plain = try std.Io.Dir.path.join(allocator, &.{ root, "plain.txt" });
    defer allocator.free(plain);
    try std.testing.expect(try writeFileIfChanged(rt, allocator, plain, "a"));
    try std.testing.expect(!try writeFileIfChanged(rt, allocator, plain, "a"));

    // 링크로 관리하는 파일 (dotfiles) — 링크는 링크로 남고 대상 파일이 바뀐다.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "real.txt", .data = "old" });
    try tmp.dir.symLink(rt.io, "real.txt", "link.txt", .{});
    {
        const f = try tmp.dir.openFile(rt.io, "real.txt", .{});
        defer f.close(rt.io);
        try f.setPermissions(rt.io, .fromMode(0o600));
    }
    const link = try std.Io.Dir.path.join(allocator, &.{ root, "link.txt" });
    defer allocator.free(link);
    try std.testing.expect(try writeFileIfChanged(rt, allocator, link, "new"));

    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.readLink(rt.io, "link.txt", &link_buf);
    try std.testing.expectEqualStrings("real.txt", link_buf[0..n]);
    const got = try tmp.dir.readFileAlloc(rt.io, "real.txt", allocator, .limited(64));
    defer allocator.free(got);
    try std.testing.expectEqualStrings("new", got);

    // 사용자가 좁혀 둔 권한을 넓히지 않는다.
    const stat = try tmp.dir.statFile(rt.io, "real.txt", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "로그 경로가 OS 표준 위치와 worker index 를 따른다" {
    // `logPath` 가 아니라 `logDir` 로 조립을 검증한다 — `logPath` 는 디렉토리를 실제로
    // 만들고 (`ensureDir`), 합성 HOME 은 존재하지 않는 경로라 만들 수 없다. 이 테스트가
    // 보려는 것은 *어느 위치에 어떤 이름으로* 가느냐이고 그건 아래 조합으로 다 덮인다.
    const allocator = std.testing.allocator;
    const rt = testRuntime();

    const dir = logDir(rt, allocator) catch return error.SkipZigTest;
    defer allocator.free(dir);

    var name_buf: [32]u8 = undefined;
    const name = try logFileName(&name_buf, .worker, 7);
    const path = try logPathFromDir(allocator, dir, name);
    defer allocator.free(path);

    // 기대값은 `app_id.name` 으로 만든다 — `-Drelease` 로 이름이 갈리므로 리터럴로 박으면
    // 한쪽 빌드에서만 통과한다 (#654). macOS 도 이제 앱 디렉터리를 거친다 (ⓓ).
    const expected = switch (builtin.target.os.tag) {
        .windows => try allocator.print("\\{s}\\tildaz_7.log", .{app_id.name}),
        .macos => try allocator.print("/Library/Logs/{s}/tildaz_7.log", .{app_id.name}),
        else => try allocator.print("/{s}/tildaz_7.log", .{app_id.name}),
    };
    defer allocator.free(expected);
    try std.testing.expect(std.mem.endsWith(u8, path, expected));
}

test "측정 인스턴스는 worker 의 로그 파일에 쓰지 않는다" {
    // #382 — 같은 index 여도 파일이 갈려야 한다. 이 성질이 깨지면 측정 로그가 사용자
    // 세션 로그에 섞여 진단이 어려워진다.
    var buf: [32]u8 = undefined;
    var stress_buf: [32]u8 = undefined;
    const stress_name = try logFileName(&stress_buf, .stress, 0);
    for ([_]u32{ 0, 1, 9, 42, 999 }) |index| {
        const worker_name = try logFileName(&buf, .worker, index);
        try std.testing.expect(!std.mem.eql(u8, worker_name, stress_name));
    }
    try std.testing.expectEqualStrings("tildaz_0.log", try logFileName(&buf, .worker, 0));
    try std.testing.expectEqualStrings("tildaz_stress.log", stress_name);
    // 어떤 index 로 실행해도 측정 로그 이름은 하나다 (`--instance N` + `-e`).
    try std.testing.expectEqualStrings(stress_name, try logFileName(&buf, .stress, 9));
}

test "log path builder preserves paths beyond the old fixed limit" {
    const allocator = std.testing.allocator;
    const long_dir = "/base/" ++ test_text.repeat("가", 1200);
    const path = try logPathFromDir(allocator, long_dir, "tildaz_42.log");
    defer allocator.free(path);

    try std.testing.expect(path.len > 1024);
    try std.testing.expect(std.mem.startsWith(u8, path, long_dir));
    try std.testing.expect(std.mem.endsWith(u8, path, switch (builtin.target.os.tag) {
        .windows => "\\tildaz_42.log",
        else => "/tildaz_42.log",
    }));
}

test "Linux lock directory follows runtime then cache fallback order" {
    const allocator = std.testing.allocator;

    // 세 갈래가 **같은 모양** (`<base>/<name>/run`) 인지도 함께 본다 — 예전에는 runtime
    // 갈래에만 `/run` 이 없었다 (#654 ⓑ). 기대값은 `app_id.name` 으로 만든다. `-Drelease` 로
    // 이름이 갈리므로 리터럴로 박으면 한쪽 빌드에서만 통과한다.
    const runtime = try linuxLockDir(allocator, "/run/user/1000", "/cache", "/home/test");
    defer allocator.free(runtime);
    const expect_runtime = try allocator.print("/run/user/1000/{s}/run", .{app_id.name});
    defer allocator.free(expect_runtime);
    try std.testing.expectEqualStrings(expect_runtime, runtime);

    const cache = try linuxLockDir(allocator, null, "/cache", "/home/test");
    defer allocator.free(cache);
    const expect_cache = try allocator.print("/cache/{s}/run", .{app_id.name});
    defer allocator.free(expect_cache);
    try std.testing.expectEqualStrings(expect_cache, cache);

    const home = try linuxLockDir(allocator, null, null, "/home/test");
    defer allocator.free(home);
    const expect_home = try allocator.print("/home/test/.cache/{s}/run", .{app_id.name});
    defer allocator.free(expect_home);
    try std.testing.expectEqualStrings(expect_home, home);
}

test "XDG home accepts only absolute non-empty values" {
    const allocator = std.testing.allocator;

    const custom = try resolveXdgHome(allocator, "/custom/config", "/home/test", "/.config");
    defer allocator.free(custom);
    try std.testing.expectEqualStrings("/custom/config", custom);

    const empty = try resolveXdgHome(allocator, "", "/home/test", "/.config");
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("/home/test/.config", empty);

    const relative = try resolveXdgHome(allocator, "relative/config", "/home/test", "/.config");
    defer allocator.free(relative);
    try std.testing.expectEqualStrings("/home/test/.config", relative);

    const state = try resolveXdgHome(allocator, null, "/home/test", "/.local/state");
    defer allocator.free(state);
    try std.testing.expectEqualStrings("/home/test/.local/state", state);
}

test "#496 1-c the Shell extensions read the same config filename we write" {
    // GNOME · Cinnamon 확장은 zig 를 안 거치고 config 를 직접 읽는다. #493 이 파일을
    // TOML 로 옮길 때 그 두 벌이 남겨져 **확장이 아무 config 도 못 봤다** — 등록 대상
    // 0 개라 GNOME 에서 hotkey 가 하나도 안 걸렸다 (실기 확인, GNOME 50.4). 눈에 띄지
    // 않은 이유는 이관 전의 `config_0.json` 이 디스크에 남아 있었기 때문이다.
    const sources = [_]struct { label: []const u8, js: []const u8 }{
        .{ .label = "gnome", .js = @embedFile("gnome_extension_js") },
        .{ .label = "cinnamon", .js = @embedFile("cinnamon_extension_js") },
    };
    for (sources) |source| {
        // 한 파일을 열 때 (`config_9.toml`) 와 디렉터리를 훑을 때 (`^config_N\.toml$`)
        // 두 자리가 있고, 둘 다 이 확장자여야 한다.
        if (std.mem.find(u8, source.js, "config_${index}.toml") == null) {
            std.debug.print("{s} extension 이 config_{{index}}.toml 을 안 읽는다\n", .{source.label});
            return error.ExtensionConfigNameOutOfSync;
        }
        if (std.mem.find(u8, source.js, "config_(0|[1-9][0-9]*)\\.toml$") == null) {
            std.debug.print("{s} extension 의 디렉터리 훑기가 .toml 이 아니다\n", .{source.label});
            return error.ExtensionConfigNameOutOfSync;
        }
        try std.testing.expect(std.mem.find(u8, source.js, "config_${index}.json") == null);
    }
}

test "#904 the Cinnamon extension chains shell patches instead of overwriting them" {
    // dev · 릴리즈 확장이 함께 켜지면 같은 셸 함수를 둘 다 고친다. 덮어쓰면 나중에 올라온 확장만
    // 남아, 앞 확장의 숨은 창이 패널에 다시 보였다 (2026-12-09 · Cinnamon 6.8.4). 세 자리가 모두
    // 지금 값을 이어 부르는 `chainPatch` 를 쓰는지, 끌 때 `unchainPatch` 로 자기 것만 빼는지 고정한다.
    const js = @embedFile("cinnamon_extension_js");
    const required = [_][]const u8{
        "chainPatch(Cinnamon.WindowTracker.get_default(), \"is_window_interesting\"",
        "chainPatch(ExpoProto, \"isExpoWindow\"",
        "chainPatch(wm, \"_shouldAnimate\"",
        "unchainPatch(link)",
    };
    for (required) |needle| {
        if (std.mem.find(u8, js, needle) == null) {
            std.debug.print("cinnamon extension 에 \"{s}\" 가 없다 — #904 이어 붙이기가 빠졌다\n", .{needle});
            return error.ExtensionShellPatchNotChained;
        }
    }
    // 원본을 직접 부르는 덮어쓰기로 돌아가면 다시 앞 확장의 패치를 지운다.
    const forbidden = [_][]const u8{
        ".is_window_interesting = function",
        "._shouldAnimate = function",
        ".isExpoWindow = function",
    };
    for (forbidden) |needle| {
        if (std.mem.find(u8, js, needle) != null) {
            std.debug.print("cinnamon extension 이 \"{s}\" 로 덮어쓴다 — #904\n", .{needle});
            return error.ExtensionShellPatchOverwrites;
        }
    }
}

test "#616 the Cinnamon extension checks for a conflicting accelerator before registering" {
    // Cinnamon 의 `addHotKey` 는 겹침에 실패하지 않고, 겹치면 **먼저 등록된 쪽만 발화한다** (실측 ·
    // SPEC §2.1). 그래서 extension 이 등록 **전에** `Main.keybindingManager.bindings` 를 훑어 판정하고,
    // 겹치면 `failed` 를 남긴다. 그 배선이 조용히 사라지면 증상이 다시 "hotkey 가 안 먹는다" 로만
    // 보이므로 (원인 표시가 없어짐) 여기서 고정한다. 위 두 테스트와 같은 종류의 가드다.
    const js = @embedFile("cinnamon_extension_js");
    const required = [_][]const u8{
        // 목록을 직접 훑는 판정 함수와 그 호출.
        "conflictingHotkeyOwner",
        "Main.keybindingManager.bindings.values()",
        // 겹치면 실패로 남긴다 — worker 가 읽는 자리 (`instanceN.hotkey`).
        "writeHotkeyState(index, cfg.hotkey, false)",
        // 목록이 바뀌면 재판정 — 이것이 없으면 충돌을 없앤 뒤에도 `failed` 가 남아 앱이 계속 거부한다.
        "org.cinnamon.desktop.keybindings.wm",
        "scheduleHotkeyResync",
    };
    for (required) |needle| {
        if (std.mem.find(u8, js, needle) == null) {
            std.debug.print("cinnamon extension 에 \"{s}\" 가 없다 — #616 겹침 판정이 빠졌다\n", .{needle});
            return error.ExtensionHotkeyConflictCheckMissing;
        }
    }
}

test "#933 the Shell extensions reload the config when an unknown worker starts" {
    // 확장이 켜질 때 config 폴더가 없으면 폴더 감시는 4 초 뒤에야 알아챈다 (GLib 의 없는 폴더
    // 재확인 주기). 앱은 hotkey 기록을 1 초만 기다리므로, 설치 뒤 첫 실행이 "확장이 필요하다" 로
    // 멈췄다. 그래서 확장은 worker 가 뜰 때 쓰는 파일도 본다 — 이름이 `instanceEndpointStatePath`
    // 와 어긋나면 그 신호가 조용히 사라진다.
    const sources = [_]struct { label: []const u8, js: []const u8 }{
        .{ .label = "gnome", .js = @embedFile("gnome_extension_js") },
        .{ .label = "cinnamon", .js = @embedFile("cinnamon_extension_js") },
    };
    for (sources) |source| {
        for ([_][]const u8{
            // 감시가 반응하는 이름 — worker 가 쓰는 파일과 같다.
            "/^instance(0|[1-9][0-9]*)\\.endpoint$/",
            // 모르는 번호일 때만 다시 읽는다. 아는 번호까지 반응하면 worker 가 뜨고 내릴 때마다 다시 잡는다.
            "return match !== null && !configs.has(Number(match[1]));",
            "IGNORED_CONFIG_NAME.test(name) || isUnknownWorkerEndpoint(name, ",
        }) |needle| {
            if (std.mem.find(u8, source.js, needle) == null) {
                std.debug.print("{s} extension 이 새 worker 신호를 보지 않는다: {s}\n", .{ source.label, needle });
                return error.ExtensionWorkerSignalMissing;
            }
        }
    }
}

test "#758 the Shell extensions read the ignored-config marker where the worker writes it" {
    // 방향이 #510 과 반대다 — worker 가 쓰고 (`gsettings_hotkey.recordIgnoredConfig`) 확장이 읽는다.
    // 규칙이 두 언어에 복제돼 있어 한쪽만 바뀌면 확장이 표시를 못 보고, 그러면 문법이 깨진 config 로
    // GNOME · Cinnamon 이 다시 "확장이 필요하다" 로 멈춘다.
    const sources = [_]struct { label: []const u8, js: []const u8 }{
        .{ .label = "gnome", .js = @embedFile("gnome_extension_js") },
        .{ .label = "cinnamon", .js = @embedFile("cinnamon_extension_js") },
    };
    for (sources) |source| {
        for ([_][]const u8{
            // 자리 — `instanceIgnoredConfigPath` 와 같은 디렉터리 · 같은 이름.
            "GLib.build_filenamev([hotkeyStateDirPath(), `instance${index}.config-ignored`])",
            // 감시가 반응하는 이름. 이 이름에만 반응해야 `instanceN.hotkey` 와 자가 루프가 안 생긴다.
            "/^instance(0|[1-9][0-9]*)\\.config-ignored$/",
            // 줄 — `ignoredConfigLine` 과 같은 `v1 <SHA-256 소문자 16진수>`.
            "`v1 ${GLib.compute_checksum_for_data(GLib.ChecksumType.SHA256, bytes)}`",
            // 일반 파일만 읽는다 — `config.readConfigFile` 과 같은 규칙.
            "if (!GLib.file_test(path, GLib.FileTest.IS_REGULAR)) return out;",
        }) |needle| {
            if (std.mem.find(u8, source.js, needle) == null) {
                std.debug.print("{s} extension 의 config 무시 표시 규칙이 앱과 다르다: {s}\n", .{ source.label, needle });
                return error.ExtensionIgnoredConfigOutOfSync;
            }
        }
    }
}

test "#929 the Shell extensions read always_on_top under the app's key" {
    for ([_][]const u8{ @embedFile("gnome_extension_js"), @embedFile("cinnamon_extension_js") }) |js| {
        try std.testing.expect(std.mem.find(u8, js, "j.always_on_top") != null);
    }
}

test "#900 the Shell extensions read the autostart marker where the worker writes it" {
    // `gsettings_hotkey.recordAutostartLaunch` 가 쓰고 확장이 map 때 읽어 지운다. 자리가 어긋나면
    // 확장이 표시를 못 봐서 GNOME · Cinnamon 에서 자동 실행 창이 숨지 않는다 (보이는 쪽으로
    // 틀리지만 #900 의 기본값이 효과가 없어진다). 키 이름도 앱의 TOML 키와 같아야 한다.
    const sources = [_]struct { label: []const u8, js: []const u8, key: []const u8 }{
        .{ .label = "gnome", .js = @embedFile("gnome_extension_js"), .key = "j.auto_start_hidden" },
        .{ .label = "cinnamon", .js = @embedFile("cinnamon_extension_js"), .key = "j.auto_start_hidden" },
    };
    for (sources) |source| {
        for ([_][]const u8{
            "GLib.build_filenamev([hotkeyStateDirPath(), `instance${index}.autostart`])",
            "consumeAutostartMarker(index)",
            source.key,
        }) |needle| {
            if (std.mem.find(u8, source.js, needle) == null) {
                std.debug.print("{s} extension 의 자동 실행 표시 규칙이 앱과 다르다: {s}\n", .{ source.label, needle });
                return error.ExtensionAutostartMarkerOutOfSync;
            }
        }
        if (std.mem.find(u8, source.js, "hidden_start") != null) return error.ExtensionReadsOldHiddenStartKey;
    }
}

test "#510 the Shell extensions record hotkey state where the worker reads it" {
    // 확장은 zig 를 안 거치고 파일을 쓴다. 그래서 **경로 규칙이 두 언어에 복제**돼 있고,
    // 한쪽만 바뀌면 worker 가 기록을 못 찾는다 — 증상은 "GNOME 에서 hotkey 실패가 다시
    // 조용해짐" 이라 알아채기 어렵다. 바로 위 #496 1-c 테스트와 같은 종류의 가드다.
    const sources = [_]struct { label: []const u8, js: []const u8 }{
        .{ .label = "gnome", .js = @embedFile("gnome_extension_js") },
        .{ .label = "cinnamon", .js = @embedFile("cinnamon_extension_js") },
    };
    for (sources) |source| {
        // 파일 이름 — `instanceHotkeyStatePath` 가 만드는 것과 같아야 한다.
        if (std.mem.find(u8, source.js, "instance${index}.hotkey") == null) {
            std.debug.print("{s} extension 이 instance_{{index}}.hotkey 를 안 쓴다\n", .{source.label});
            return error.ExtensionHotkeyStateOutOfSync;
        }
        // 디렉터리 규칙 3 단 — `lockDir` 의 fallback 순서와 같아야 한다.
        for ([_][]const u8{ "XDG_RUNTIME_DIR", "XDG_CACHE_HOME", ".cache" }) |needle| {
            if (std.mem.find(u8, source.js, needle) == null) {
                std.debug.print("{s} extension 의 상태 디렉터리 규칙에 {s} 가 없다\n", .{ source.label, needle });
                return error.ExtensionHotkeyStateOutOfSync;
            }
        }
        // 세 갈래의 **모양**도 같아야 한다 — `<base>/<앱>/run` (#654 ⓑ). 이름만 보는 위 검사는
        // runtime 갈래에 `/run` 이 빠진 것을 잡지 못했고, 실제로 그 상태로 커밋됐다 — 앱은
        // `$XDG_RUNTIME_DIR/<앱>/run/instanceN.hotkey` 를 읽는데 확장은 한 단계 위에 썼다.
        for ([_][]const u8{
            "GLib.build_filenamev([runtime, APP, \"run\"])",
            "GLib.build_filenamev([cache, APP, \"run\"])",
            "GLib.build_filenamev([GLib.get_home_dir(), \".cache\", APP, \"run\"])",
        }) |needle| {
            if (std.mem.find(u8, source.js, needle) == null) {
                std.debug.print("{s} extension 의 상태 디렉터리가 <base>/<앱>/run 모양이 아니다: {s}\n", .{ source.label, needle });
                return error.ExtensionHotkeyStateOutOfSync;
            }
        }
        // 줄 형식 — `shellExtensionHotkeyState` 가 읽는 판별자와 두 상태.
        if (std.mem.find(u8, source.js, "v1 ${ok ? \"ok\" : \"failed\"}") == null) {
            std.debug.print("{s} extension 의 상태 줄 형식이 v1 <ok|failed> 가 아니다\n", .{source.label});
            return error.ExtensionHotkeyStateOutOfSync;
        }
        // **config 디렉터리에 쓰면 자가 루프가 된다** — 그 경로 helper 를 쓰지 않는지 본다.
        if (std.mem.find(u8, source.js, "configDirPath(), `instance") != null) {
            std.debug.print("{s} extension 이 상태 파일을 config 디렉터리에 쓴다\n", .{source.label});
            return error.ExtensionHotkeyStateOutOfSync;
        }
    }
}
