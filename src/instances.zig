const std = @import("std");
const toml = @import("toml");
const app_id = @import("app_id.zig");
const log = @import("log.zig");
const config = @import("config.zig");
const paths = @import("paths.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;

/// 허용하는 config index 의 최대값 — **0 … 9 = 인스턴스 10 개**
/// ([#510](https://github.com/ensky0/tildaz/issues/510)).
///
/// 예전 값 `999` 는 다중 인스턴스 최초 커밋 `9d5e355` (#267) 에서 주석도 근거도 없이
/// 들어왔다. 파일명 3자리 파싱 가드로 읽히고 제품 상한을 고민한 흔적이 없었다.
///
/// **`9` 는 제품 결정이다 — 동시에 쓸 인스턴스 10 개.** `config.Defaults.hotkeyFor` 가
/// instance N 에 `F(N+1)` 을 주므로 기본 핫키는 `F1` … `F10` 이고, 표가 `0 … 9` 를
/// 빠짐없이 덮어 "핫키 없는 instance" 라는 예외 상태가 생기지 않는다. (`config.zig` 의
/// `index_hotkeys` 가 이 값과 길이가 같은지를 comptime 에 대조한다.)
///
/// **한때 `11` 이었다 — Windows 실측으로 물렸다.** F 키가 12 개라 `0…11` 과 두 끝이
/// 맞는다는 이유였는데, **Windows 는 modifier 없는 `F12` 를 전역 핫키로 내주지 않는다**
/// (`RegisterHotKey` 가 `ERROR_HOTKEY_ALREADY_REGISTERED` (1409) — 커널 디버거가 쥐고
/// 있다). 그래서 index 11 은 기본 config 로 아예 뜨지 못했다. 이 이슈가 고치려던 증상
/// 그대로였다. 실측: 노트북 i5-1240P · Windows 11 Education 10.0.26200 에서 bare `F1`
/// … `F11` 은 등록되고 bare `F12` 만 실패, `ctrl+alt+F12` 는 성공
/// ([#510 코멘트](https://github.com/ensky0/tildaz/issues/510)).
///
/// 인식 상한이기도 하다 — `parseConfigFileName` 과
/// `instance_identity.parseDesktopFileName` 이 이 값을 넘는 번호를 거절한다.
pub const max_config_index: u32 = 9;

/// #282 G12 — instance 창 식별자 단일 소스. Windows 는 이 값들로 worker 창을
/// IPC 조회한다: `instance_request` 가 FindWindowW 로 coordinator 를 찾고,
/// `hotkey_capture` 가 각 worker 로 broadcast, `window` 가 창을 생성 — 셋이
/// 같은 클래스명·타이틀 형식을 써야 한다(불일치 시 hotkey_capture 는 무음
/// no-op, instance_request 는 CoordinatorNotRunning 오해석). Linux 는 같은
/// 타이틀 형식을 xdg_toplevel 표시 타이틀로 재사용(형식 일관성).
///
/// **#654 — 클래스 이름은 `app_id.window_base` 를 탄다.** 예전에는 리터럴이라 개발
/// 빌드와 릴리즈의 창이 클래스도 타이틀도 **글자 그대로 같았다.** 그러면 위 세 조회가
/// 어느 판의 창을 집을지 *뜨는 순서*가 정한다 — 2026-09-18 Windows 실기에서 두 판을
/// `--instance 9` 로 동시에 띄워 확인했다: dev 를 먼저 띄우면 `FindWindowW` 가 릴리즈
/// 창을, 릴리즈를 먼저 띄우면 dev 창을 돌려줬다. 즉 **릴리즈 launcher 의 새-instance
/// 요청이 개발 빌드로 갈 수 있다.** 파일 · 소켓처럼 자리를 나눌 수 없는 자리(창 클래스는
/// 세션 전역 이름공간)라 이름으로 가른다.
pub const window_class_name = app_id.window_base ++ "Window";

/// **제목도 신원을 탄다** (`TildaZ-N` · `TildaZ-dev-N`). 값은 `app_id.window_title_prefix`
/// 하나다 — Linux 의 `xdg_toplevel` 제목 (`wayland_minimal.zig` 의 `createXdgToplevel`) 과
/// GNOME · Cinnamon 확장의 `workerIndex()` 가 같은 문자열을 보므로, 확장은
/// `__TILDAZ_TITLE_PREFIX__` 토큰으로 이 값을 받는다 (`shell_extension.zig` 의
/// `substitutions`). **확장 쪽 토큰을 빼먹고 여기만 바꾸면 확장이 개발 빌드의 창을 통째로
/// 놓친다** — 배치 · 토글 · 전역 hotkey 가 죽는다 (Linux 회차 결함 8 과 같은 증상). 처음에는
/// 그 위험 때문에 제목을 두 판이 같게 두었는데, 그러면 Alt+Tab · 창 목록에서 어느 판인지
/// 구별이 안 되어 (이 이슈의 원래 증상) 토큰으로 확장을 함께 따라가게 하고 갈랐다
/// (2026-09-20 사용자 결정).
pub const window_title_prefix = app_id.window_title_prefix;

/// 숨은 owner 창의 타이틀. worker 조회 대상은 아니지만 (클래스가 이미 갈린다) 창 목록을
/// 눈으로 읽을 때 어느 판의 것인지 보여야 해서 같이 탄다. 리터럴이 `window.zig` 에 흩어져
/// 있던 것을 이 단일 소스로 모았다 (#654).
pub const owner_window_title = app_id.window_base ++ "Owner";

/// 창 타이틀 = `<window_title_prefix><worker index>` (예 "TildaZ-0" = coordinator, 개발
/// 빌드는 "TildaZ-dev-0").
pub fn windowTitle(buf: []u8, index: u32) ![]const u8 {
    return std.mem.print(buf, window_title_prefix ++ "{d}", .{index});
}

/// 측정용 인스턴스 (#382 의 `-e`) 의 창 타이틀. **worker 의 타이틀과 절대 겹치지 않는
/// 이름이어야 한다** — Windows 의 `instance_request.send` 와 `hotkey_capture.broadcast`
/// 는 worker 창을 `FindWindowW(window_class_name, window_title_prefix ++ "<index>")` 로 찾으므로, 측정
/// 창이 같은 타이틀을 쓰면 그 조회가 worker 대신 측정 창을 집을 수 있다. 측정 인스턴스는
/// worker 가 아니다 — worker lock 도 endpoint 상태도 갖지 않는다.
///
/// index 를 붙이지 않는다. 측정은 한 번에 하나만 돌리고 (`compare-terminals.sh`), 어떤
/// index 로 실행하든 (`--instance N` + `-e`) worker 조회에서 빠지는 것이 목적이다.
pub const stress_window_title = window_title_prefix ++ "stress";

/// 현재 역할의 창 타이틀. **Windows 와 Linux 가 같은 함수를 쓴다** — 두 host 가 각자
/// `switch (identity)` 를 두면 한쪽만 고쳐지고, 그것이 cb9a1e1 에서 실제로 일어났다
/// (Windows 만 분리되고 Linux 의 `createXdgToplevel` 이 worker 타이틀을 계속 보냈다).
pub fn windowTitleForCurrentRole(buf: []u8) ![]const u8 {
    const instance_context = @import("instance_context.zig");
    return switch (instance_context.currentRole()) {
        .worker => try windowTitle(buf, instance_context.requireWorkerIndex()),
        .stress => stress_window_title,
    };
}

test "측정 창 타이틀은 어떤 worker 타이틀과도 겹치지 않는다" {
    // 표본 몇 개를 비교하는 것으로는 계약이 지켜지지 않는다 — `stress_window_title` 을
    // "TildaZ-5" 로 바꿔도 그 표본만 피하면 통과하면서, `FindWindowW(class, "TildaZ-5")`
    // 가 측정 창을 집게 된다. 그래서 **접미사가 10진수가 아님을 단정한다.** worker 타이틀은
    // prefix + 10진수뿐이므로 이 성질이 곧 "어떤 index 와도 겹치지 않는다" 다.
    try std.testing.expect(std.mem.startsWith(u8, stress_window_title, window_title_prefix));
    const suffix = stress_window_title[window_title_prefix.len..];
    try std.testing.expect(suffix.len > 0);
    try std.testing.expectError(error.InvalidCharacter, std.fmt.parseInt(u32, suffix, 10));

    // 위 성질의 결과를 표본으로도 한 번 더 확인한다 (경계 index 포함).
    var buf: [32]u8 = undefined;
    for ([_]u32{ 0, 1, 9, 10, 99, max_config_index, std.math.maxInt(u32) }) |index| {
        try std.testing.expect(!std.mem.eql(u8, stress_window_title, try windowTitle(&buf, index)));
    }
}

test "#721 상태 문구 후보의 번호 상한이 config 번호 상한과 같다" {
    // 다르면 새 인스턴스 창이 재지 않은 번호 문구를 내게 된다.
    try std.testing.expectEqual(max_config_index, @import("hotkey_status.zig").max_index);
}

test "창 타이틀은 역할에서 갈린다" {
    const instance_context = @import("instance_context.zig");
    const previous_role = instance_context.currentRole();
    defer instance_context.setRole(previous_role);

    var buf: [32]u8 = undefined;
    instance_context.setWorkerIndex(0);
    instance_context.setRole(.worker);
    try std.testing.expectEqualStrings(window_title_prefix ++ "0", try windowTitleForCurrentRole(&buf));
    instance_context.setRole(.stress);
    try std.testing.expectEqualStrings(stress_window_title, try windowTitleForCurrentRole(&buf));

    // #654 — **개발 빌드는 릴리즈의 창 클래스도 제목도 쓰지 않는다.** 파생으로만 단언하면 두
    // 상수가 같은 값이어도 통과하므로, 판마다 실제 문자열을 박는다. 릴리즈 쪽 리터럴은
    // 동작이 바뀌지 않았다는 회귀 가드이기도 하다 (`zig build test` 와
    // `zig build test -Drelease=true` 가 각각 한 갈래를 돈다).
    instance_context.setRole(.worker);
    if (app_id.is_dev) {
        try std.testing.expectEqualStrings("TildaZ-dev-0", try windowTitleForCurrentRole(&buf));
        try std.testing.expectEqualStrings("TildaZ-devWindow", window_class_name);
        try std.testing.expectEqualStrings("TildaZ-devOwner", owner_window_title);
    } else {
        try std.testing.expectEqualStrings("TildaZ-0", try windowTitleForCurrentRole(&buf));
        try std.testing.expectEqualStrings("TildaZWindow", window_class_name);
        try std.testing.expectEqualStrings("TildaZOwner", owner_window_title);
    }
}

pub const ProcessLock = struct {
    file: std.Io.File,
    clear_pid_on_close: bool,

    pub fn deinit(self: *ProcessLock, rt: Runtime) void {
        // #451 — `fs.File.setEndPos` ➡️ `Io.File.setLength` (릴리즈 노트 upgrade guide).
        if (self.clear_pid_on_close) self.file.setLength(rt.io, 0) catch {};
        self.file.unlock(rt.io);
        self.file.close(rt.io);
    }
};

/// #304 — worker process 생존과 request endpoint 준비는 서로 다른 상태다.
/// lock owner PID와 같은 PID의 상태만 유효하며, 이전 process가 남긴 파일은
/// launcher가 ready로 인정하지 않는다.
pub const EndpointState = enum {
    starting,
    ready,
    unavailable,
};

const EndpointSnapshot = struct {
    pid: u32,
    state: EndpointState,
};

const EndpointProbeResult = enum {
    starting,
    ready,
    unavailable,
    worker_exited,
};

const endpoint_poll_interval_ns = 10 * std.time.ns_per_ms;

pub fn parseConfigFileName(name: []const u8) ?u32 {
    // #493 — config 포맷이 TOML 이다. `.json` 은 인식하지 않는다: 남아 있어도 읽지
    // 않고 인스턴스로 세지도 않는다 (마이그레이션 없음 — 릴리스 노트와 기본 template
    // 주석으로만 안내한다).
    if (!std.mem.startsWith(u8, name, "config_") or !std.mem.endsWith(u8, name, ".toml")) return null;
    const digits = name["config_".len .. name.len - ".toml".len];
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    const index = std.fmt.parseInt(u32, digits, 10) catch return null;
    return if (index <= max_config_index) index else null;
}

pub fn listConfigIndices(rt: Runtime, allocator: std.mem.Allocator) ![]u32 {
    const dir_path = try paths.configDir(rt, allocator);
    defer allocator.free(dir_path);
    try paths.ensureConfigDir(rt, allocator);

    var dir = try std.Io.Dir.openDirAbsolute(rt.io, dir_path, .{ .iterate = true });
    defer dir.close(rt.io);
    var indices: std.ArrayList(u32) = .empty;
    errdefer indices.deinit(allocator);
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        // #758 — **링크도 config 다.** dotfiles 처럼 config 를 링크로 관리하는 사용자가 있다 (#700 이
        // 쓰기에서 링크를 따라가게 한 그 사용자). 예전에는 `.file` 만 받아 링크로 둔 `config_0.toml` 을
        // 못 보고, 기본 config 를 새로 만들려다 (`exclusive`) `PathAlreadyExists` 로 launcher 가 실패했다
        // (macOS 실기). 링크가 일반 파일이 아닌 것 (장치) 을 가리키면 읽는 쪽 (`config.readConfigFile`) 이
        // 그 번호를 기본값으로 돌린다.
        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }
        if (parseConfigFileName(entry.name)) |index| try indices.append(allocator, index);
    }
    std.mem.sort(u32, indices.items, {}, std.sort.asc(u32));
    return indices.toOwnedSlice(allocator);
}

/// 다음에 만들 config index — **비어 있는 가장 낮은 번호**
/// ([#510](https://github.com/ensky0/tildaz/issues/510)).
///
/// 예전에는 `가장 높은 index + 1` 이라 빈 자리를 재사용하지 않았다. 그러면 상한이
/// *동시 인스턴스 수* 가 아니라 ***누적 생성 횟수*** 에 걸린다. 999 일 때는 눈에 띄지
/// 않았지만 상한이 9 로 내려온 이상 회귀다 — 만들고 지우기를 10 번 반복하면 실제로 2 개만
/// 쓰고 있어도 `TooManyConfigs` 가 난다.
///
/// 기본 핫키가 index 파생이 된 것과도 맞물린다: instance 1 을 지우면 `F2` 가 다시 비고
/// 다음 생성이 그 자리를 받는다.
///
/// `indices` 는 오름차순 · 중복 없음을 전제한다 (`listConfigIndices` 가 그렇게 준다).
pub fn nextConfigIndex(indices: []const u32) !u32 {
    var candidate: u32 = 0;
    for (indices) |index| {
        // 정렬돼 있으므로 candidate 보다 큰 번호를 만나면 그 앞이 빈 자리다.
        if (index > candidate) break;
        if (index == candidate) candidate += 1;
    }
    if (candidate > max_config_index) return error.TooManyConfigs;
    return candidate;
}

pub fn createDefaultConfig(
    rt: Runtime,
    allocator: std.mem.Allocator,
    index: u32,
    shell_resolved: []const u8,
    hotkey: []const u8,
) !void {
    const path = try paths.configPathFor(rt, allocator, index);
    defer allocator.free(path);
    const json = try config.defaultConfigToml(allocator, shell_resolved, hotkey);
    defer allocator.free(json);

    const file = try std.Io.Dir.createFileAbsolute(rt.io, path, .{ .exclusive = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, json);
}

pub fn acquireWorkerLock(rt: Runtime, allocator: std.mem.Allocator, index: u32) !?ProcessLock {
    const path = try paths.instanceLockPath(rt, allocator, index);
    defer allocator.free(path);
    var lock = (try tryAcquireProcessLock(rt, path)) orelse return null;
    errdefer lock.deinit(rt);
    // 새 PID를 lock 파일에 공개하기 전에 이전 endpoint 상태를 starting으로
    // 원자 교체한다. PID가 재사용돼도 stale ready를 관찰할 틈이 없다.
    try recordEndpointStateForPid(rt, allocator, index, currentProcessId(), .starting);
    try writeOwnerPid(rt, lock.file);
    lock.clear_pid_on_close = true;
    return lock;
}

pub fn acquireLauncherLock(rt: Runtime, allocator: std.mem.Allocator) !ProcessLock {
    const path = try paths.launcherLockPath(rt, allocator);
    defer allocator.free(path);
    const file = try std.Io.Dir.createFileAbsolute(rt.io, path, .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
    });
    var lock: ProcessLock = .{ .file = file, .clear_pid_on_close = false };
    errdefer lock.deinit(rt);
    try writeOwnerPid(rt, lock.file);
    lock.clear_pid_on_close = true;
    return lock;
}

pub fn isRunning(rt: Runtime, allocator: std.mem.Allocator, index: u32) !bool {
    const path = try paths.instanceLockPath(rt, allocator, index);
    defer allocator.free(path);
    return workerLockOwned(rt, path);
}

fn workerLockOwned(rt: Runtime, path: []const u8) !bool {
    var lock = (try tryAcquireProcessLock(rt, path)) orelse return true;
    // lock을 얻었다는 사실이 owner 부재를 증명한다. 이전 crash가 남긴 PID를
    // lock 아래에서 비워 다음 worker의 PID 기록을 startup acknowledgment로 쓴다.
    try lock.file.setLength(rt.io, 0);
    lock.deinit(rt);
    return false;
}

pub fn waitUntilRunning(rt: Runtime, allocator: std.mem.Allocator, index: u32, timeout_ns: u64) !void {
    const lock_path = try paths.instanceLockPath(rt, allocator, index);
    defer allocator.free(lock_path);
    const endpoint_path = try paths.instanceEndpointStatePath(rt, allocator, index);
    defer allocator.free(endpoint_path);

    var probe = FileStartupProbe{
        .rt = rt,
        .lock_path = lock_path,
        .endpoint_path = endpoint_path,
        .timer = .start(rt),
    };
    try waitUntilRunningWithProbe(&probe, timeout_ns);
}

/// #577 — launcher 가 방금 띄운 worker 의 기동 결과. 예전에는 `waitUntilRunning` 이
/// lock 파일만 봐서 "아직 시작 중" 과 "이미 죽음" 을 구별하지 못했고, 그래서 기동에
/// 실패한 실행은 전부 타임아웃 10 초를 통째로 기다린 뒤 generic `WorkerStartTimeout`
/// 을 냈다. 사용자가 본 것은 "클릭했는데 10 초간 아무 일도 없음" 이었다.
const StartupProbeResult = enum {
    not_yet,
    running,
    worker_exited,
};

const startup_poll_interval_ns = 10 * std.time.ns_per_ms;

const FileStartupProbe = struct {
    rt: Runtime,
    lock_path: []const u8,
    endpoint_path: []const u8,
    timer: runtime.Timer,

    fn poll(self: *@This()) !StartupProbeResult {
        return probeStartupFiles(self.rt, self.lock_path, self.endpoint_path);
    }

    fn elapsedNs(self: *@This()) u64 {
        return self.timer.read();
    }

    fn sleep(self: *@This(), duration_ns: u64) void {
        self.rt.sleepNs(duration_ns);
    }
};

fn waitUntilRunningWithProbe(probe: anytype, timeout_ns: u64) !void {
    while (probe.elapsedNs() < timeout_ns) {
        switch (try probe.poll()) {
            .running => return,
            .worker_exited => return error.WorkerExitedDuringStartup,
            .not_yet => {},
        }

        const elapsed = probe.elapsedNs();
        if (elapsed >= timeout_ns) break;
        probe.sleep(@min(startup_poll_interval_ns, timeout_ns - elapsed));
    }
    return error.WorkerStartTimeout;
}

/// 두 파일로 기동 여부를 읽는다. 판정 근거는 `acquireWorkerLock` 의 **쓰기 순서**다 —
/// lock 을 잡은 뒤 endpoint 상태 `.starting` 을 먼저 쓰고, 그 다음 owner PID 를 쓴다.
///
/// 이 읽기가 **이전 실행이 남긴 endpoint 파일을 보고 오판하지 않는** 근거는
/// `spawnWorker` 가 spawn 직전에 그 파일과 남은 owner PID 를 지운다는 것이다 (`clearStaleStartupState`).
/// 그래서 여기서 파일이 보이면 방금 띄운 worker 가 쓴 것이다.
fn probeStartupFiles(rt: Runtime, lock_path: []const u8, endpoint_path: []const u8) !StartupProbeResult {
    // PID는 worker가 lock을 획득한 뒤 기록한다. 파일이 비어 있는 동안 lock을
    // probe하면 launcher가 worker보다 먼저 lock을 잡는 race가 생기므로 metadata만
    // 확인한다. PID가 쓰인 뒤 실제 생존 판정은 다시 advisory lock으로 검증한다.
    if (ownerPidWritten(rt, lock_path)) {
        if (try workerLockOwned(rt, lock_path)) return .running;
        // PID 는 쓰였는데 lock 이 비었다 — 쓴 뒤에 죽었다. 정상 종료는
        // `clear_pid_on_close` 가 PID 를 비우므로 아래 분기로 간다.
        return .worker_exited;
    }

    // PID 가 아직 없다. endpoint 상태 파일이 있으면 worker 가 lock 을 잡는 데까지는
    // 갔다는 뜻이고, 그런데 lock 이 비어 있다면 그 사이에 죽은 것이다.
    if (try readEndpointSnapshot(rt, endpoint_path) != null and !try workerLockOwned(rt, lock_path))
        return .worker_exited;

    return .not_yet;
}

pub fn recordEndpointState(rt: Runtime, allocator: std.mem.Allocator, index: u32, state: EndpointState) !void {
    try recordEndpointStateForPid(rt, allocator, index, currentProcessId(), state);
}

fn recordEndpointStateForPid(
    rt: Runtime,
    allocator: std.mem.Allocator,
    index: u32,
    pid: u32,
    state: EndpointState,
) !void {
    const path = try paths.instanceEndpointStatePath(rt, allocator, index);
    defer allocator.free(path);
    try writeEndpointSnapshot(rt, allocator, path, pid, state);
}

fn writeEndpointSnapshot(
    rt: Runtime,
    allocator: std.mem.Allocator,
    path: []const u8,
    pid: u32,
    state: EndpointState,
) !void {
    var buf: [64]u8 = undefined;
    const content = try std.mem.print(&buf, "v1 {d} {s}\n", .{ pid, @tagName(state) });
    _ = try paths.writeFileIfChanged(rt, allocator, path, content);
}

/// 실제 worker 0 요청을 보내기 직전에만 사용한다. fixed retry 대신 worker가
/// 기록한 endpoint 상태를 기다리며, unavailable/종료는 timeout 전에 반환한다.
pub fn waitUntilEndpointReady(rt: Runtime, allocator: std.mem.Allocator, index: u32, timeout_ns: u64) !void {
    const lock_path = try paths.instanceLockPath(rt, allocator, index);
    defer allocator.free(lock_path);
    const endpoint_path = try paths.instanceEndpointStatePath(rt, allocator, index);
    defer allocator.free(endpoint_path);

    var probe = FileEndpointProbe{
        .rt = rt,
        .lock_path = lock_path,
        .endpoint_path = endpoint_path,
        .timer = .start(rt),
    };
    try waitUntilEndpointReadyWithProbe(&probe, timeout_ns);
}

const FileEndpointProbe = struct {
    rt: Runtime,
    lock_path: []const u8,
    endpoint_path: []const u8,
    timer: runtime.Timer,

    fn poll(self: *@This()) !EndpointProbeResult {
        return probeEndpointFiles(self.rt, self.lock_path, self.endpoint_path);
    }

    fn elapsedNs(self: *@This()) u64 {
        return self.timer.read();
    }

    fn sleep(self: *@This(), duration_ns: u64) void {
        self.rt.sleepNs(duration_ns);
    }
};

fn waitUntilEndpointReadyWithProbe(probe: anytype, timeout_ns: u64) !void {
    while (probe.elapsedNs() < timeout_ns) {
        switch (try probe.poll()) {
            .starting => {},
            .ready => return,
            .unavailable => return error.RequestEndpointUnavailable,
            .worker_exited => return error.WorkerExitedBeforeEndpointReady,
        }

        const elapsed = probe.elapsedNs();
        if (elapsed >= timeout_ns) break;
        probe.sleep(@min(endpoint_poll_interval_ns, timeout_ns - elapsed));
    }
    return error.RequestEndpointReadyTimeout;
}

fn probeEndpointFiles(rt: Runtime, lock_path: []const u8, endpoint_path: []const u8) !EndpointProbeResult {
    const snapshot = try readEndpointSnapshot(rt, endpoint_path);
    const owner_pid = try readOwnerPid(rt, lock_path);

    if (owner_pid == null) {
        // acquireWorkerLock은 lock을 가진 뒤 starting을 먼저 쓰고 PID를 쓴다.
        // 따라서 상태가 있으면 lock probe가 안전하며, free면 이미 종료한 것.
        if (snapshot != null) {
            return if (try workerLockOwned(rt, lock_path)) .starting else .worker_exited;
        }
        return .starting;
    }

    if (!try workerLockOwned(rt, lock_path)) return .worker_exited;

    // lock 생존 판정 사이에 owner가 바뀌지 않았는지 다시 확인한다.
    const confirmed_pid = (try readOwnerPid(rt, lock_path)) orelse return .worker_exited;
    if (!std.meta.eql(confirmed_pid, owner_pid.?)) return .starting;

    const current = snapshot orelse return .starting;
    if (!ownerMatchesSnapshot(confirmed_pid, current.pid)) return .starting;
    return switch (current.state) {
        .starting => .starting,
        .ready => .ready,
        .unavailable => .unavailable,
    };
}

const OwnerPid = union(enum) {
    versioned: u32,
    /// #304 수정 전 형식은 잠긴 byte 0부터 PID를 썼다. Windows launcher는
    /// 첫 byte를 읽을 수 없으므로 나머지 숫자를 endpoint PID와 대조한다.
    legacy_suffix: struct {
        value: u32,
        digits: u8,
    },
};

fn readOwnerPid(rt: Runtime, path: []const u8) !?OwnerPid {
    const file = std.Io.Dir.openFileAbsolute(rt.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(rt.io);
    // Zig의 Windows File.lock은 byte 0을 잠근다. PID는 그 다음 byte부터
    // 보관해 launcher의 별도 handle이 lock 보유 중에도 읽을 수 있게 한다.
    //
    // #451 — 예전엔 `seekTo(1)` + `readAll` 이었다. 0.16 의 `readPositionalAll` 은
    // offset 을 직접 받아 (`fs.File.preadAll` 자리) 파일 위치를 건드리지 않는다 —
    // 같은 handle 을 다른 곳에서 안 쓰더라도 seek 상태가 없는 쪽이 안전하다.
    var buf: [32]u8 = undefined;
    const n = try file.readPositionalAll(rt.io, &buf, 1);
    if (n == 0) return null;
    if (n == buf.len and try file.length(rt.io) > buf.len) return error.InvalidWorkerOwnerPid;
    const text = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (std.mem.startsWith(u8, text, "v1 ")) {
        const pid = std.fmt.parseInt(u32, text[3..], 10) catch return error.InvalidWorkerOwnerPid;
        if (pid == 0) return error.InvalidWorkerOwnerPid;
        return .{ .versioned = pid };
    }

    // 실행 중인 구버전 worker와의 migration 경로. byte 0의 첫 숫자는 lock에
    // 가려지므로 suffix만 보존하고 endpoint snapshot과 함께 검증한다.
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidWorkerOwnerPid;
    const suffix = if (text.len == 0) 0 else std.fmt.parseInt(u32, text, 10) catch return error.InvalidWorkerOwnerPid;
    return .{ .legacy_suffix = .{ .value = suffix, .digits = @intCast(text.len) } };
}

fn ownerMatchesSnapshot(owner: OwnerPid, snapshot_pid: u32) bool {
    return switch (owner) {
        .versioned => |pid| pid == snapshot_pid,
        .legacy_suffix => |suffix| blk: {
            var buf: [16]u8 = undefined;
            const text = std.mem.print(&buf, "{d}", .{snapshot_pid}) catch break :blk false;
            if (text.len == 0 or text.len - 1 != suffix.digits) break :blk false;
            const value = if (text.len == 1)
                0
            else
                std.fmt.parseInt(u32, text[1..], 10) catch break :blk false;
            break :blk value == suffix.value;
        },
    };
}

fn readEndpointSnapshot(rt: Runtime, path: []const u8) !?EndpointSnapshot {
    const file = std.Io.Dir.openFileAbsolute(rt.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(rt.io);
    var buf: [64]u8 = undefined;
    const n = try file.readPositionalAll(rt.io, &buf, 0);
    if (n == buf.len and try file.length(rt.io) > buf.len) return error.InvalidEndpointState;
    return try parseEndpointSnapshot(buf[0..n]);
}

fn parseEndpointSnapshot(content: []const u8) !EndpointSnapshot {
    var fields = std.mem.tokenizeAny(u8, content, " \t\r\n");
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidEndpointState, "v1"))
        return error.InvalidEndpointState;
    const pid_text = fields.next() orelse return error.InvalidEndpointState;
    const pid = std.fmt.parseInt(u32, pid_text, 10) catch return error.InvalidEndpointState;
    if (pid == 0) return error.InvalidEndpointState;
    const state_text = fields.next() orelse return error.InvalidEndpointState;
    const state = std.meta.stringToEnum(EndpointState, state_text) orelse return error.InvalidEndpointState;
    if (fields.next() != null) return error.InvalidEndpointState;
    return .{ .pid = pid, .state = state };
}

fn ownerPidWritten(rt: Runtime, path: []const u8) bool {
    const file = std.Io.Dir.openFileAbsolute(rt.io, path, .{}) catch return false;
    defer file.close(rt.io);
    return (file.length(rt.io) catch return false) != 0;
}

fn tryAcquireProcessLock(rt: Runtime, path: []const u8) !?ProcessLock {
    const file = std.Io.Dir.createFileAbsolute(rt.io, path, .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return null,
        else => return err,
    };
    return .{ .file = file, .clear_pid_on_close = false };
}

fn writeOwnerPid(rt: Runtime, file: std.Io.File) !void {
    var buf: [36]u8 = undefined;
    const text = try std.mem.print(&buf, "\nv1 {d}\n", .{currentProcessId()});
    try file.setLength(rt.io, 0);
    // #451 — `seekTo(0)` + `writeAll` 을 offset 0 의 positional write 로 대체한다
    // (`fs.File.pwriteAll` 자리). 파일 위치를 남기지 않아 lock 을 공유하는 다른
    // handle 의 읽기와 간섭하지 않는다.
    try file.writePositionalAll(rt.io, text, 0);
}

fn currentProcessId() u32 {
    return switch (@import("builtin").target.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

/// #900 — `autostart` 는 launcher 가 로그인 자동 실행으로 불렸는지다. worker 에 `--autostart` 로
/// 넘겨, 그 worker 만 `auto_start_hidden` 으로 숨긴 채 시작한다.
pub fn spawnWorker(rt: Runtime, allocator: std.mem.Allocator, index: u32, autostart: bool) !void {
    // #451 — `fs.selfExePath` ➡️ `std.process.executablePath` (길이를 돌려준다) ·
    // `process.Child.init` + `spawn` ➡️ `std.process.spawn(io, options)` (릴리즈 노트
    // *Process* 절). 기본 stdio 는 예전 `Child.init` 과 같은 상속이라 따로 안 적는다.
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_len = try std.process.executablePath(rt.io, &exe_buf);
    const exe = exe_buf[0..exe_len];
    const index_text = try allocator.print("{d}", .{index});
    defer allocator.free(index_text);
    // #577 · #760 — spawn **직전에** 이전 실행이 남긴 기동 표식을 지운다.
    // `waitUntilRunning` 은 endpoint 상태 파일과 lock 의 owner PID 를 "방금 띄운 worker
    // 가 lock 을 잡았다" 로 읽어 조기 사망을 판정한다. 그래서 남은 표식이 있으면 시작하자마자
    // 죽은 것으로 오판한다. 여기가 자리인 이유는 spawn 하는 쪽이 한 곳이라 호출처가 잊을 수
    // 없다는 것이다. launcher 는 그 전에 `isRunning` 을 불러 PID 가 이미 비지만, 새 instance
    // 생성 (`new_instance.handle`) 은 그 확인 없이 여기로 온다.
    const lock_path = try paths.instanceLockPath(rt, allocator, index);
    defer allocator.free(lock_path);
    const endpoint_path = try paths.instanceEndpointStatePath(rt, allocator, index);
    defer allocator.free(endpoint_path);
    try clearStaleStartupState(rt, lock_path, endpoint_path);
    // 자식을 기다리지 않는다 — worker 는 독립 프로세스이고, launcher 는 lock 파일로
    // 기동을 확인한 뒤 (`waitUntilRunning`) 곧 끝난다. 예전 `Child.init` + `spawn` 도
    // 같았다 (`wait` 를 부르지 않았다).
    const argv: []const []const u8 = if (autostart)
        &.{ exe, "--instance", index_text, "--autostart" }
    else
        &.{ exe, "--instance", index_text };
    // #902 — macOS 는 번들을 LaunchServices 로 띄운다. spawn 하면 worker 의 권한을 곧 끝나는
    // launcher 의 것으로 따져, 첫 권한 확인이 가끔 실패한다 (`worker_launch_macos.zig` 머리 주석).
    if (comptime @import("builtin").target.os.tag == .macos) {
        if (@import("worker_launch_macos.zig").launch(argv[1..], rt.environ.block.view().slice)) {
            return;
        } else |err| switch (err) {
            error.NotInAppBundle => {},
            error.LaunchFailed => log.appendLine("launcher", "LaunchServices launch failed — spawning the worker directly", .{}),
        }
    }
    _ = try std.process.spawn(rt.io, .{ .argv = argv });
}

/// #577 — endpoint 상태 파일을 없앤다. 없으면 아무 일도 하지 않는다.
/// #760 — 강제 종료 · 크래시로 끝난 worker 가 lock 파일에 남긴 owner PID 도 비운다.
/// `workerLockOwned` 가 lock 을 잡을 수 있을 때 (= 주인이 없을 때) 만 비운다.
fn clearStaleStartupState(rt: Runtime, lock_path: []const u8, endpoint_path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(rt.io, endpoint_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    _ = try workerLockOwned(rt, lock_path);
}

pub fn defaultShell(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    if (@import("builtin").target.os.tag != .windows) {
        if (rt.envAlloc(allocator, "SHELL") catch null) |shell| return shell;
    }
    return allocator.dupe(u8, config.Defaults.shell);
}

pub fn configAutoStart(rt: Runtime, allocator: std.mem.Allocator, index: u32) !bool {
    const path = try paths.configPathFor(rt, allocator, index);
    defer allocator.free(path);
    const content = (try readConfigContent(rt, allocator, path)) orelse return config.Defaults.auto_start;
    defer allocator.free(content);
    return autoStartFromContent(allocator, content, path);
}

/// #758 — launcher 가 config 하나를 읽는다. **열지 못했거나 읽지 못한 파일은 `null`** 이고 호출부가 그
/// 번호의 기본값을 쓴다. worker (`Config.load`) 가 같은 파일을 기본값으로 띄우므로 (#501), 여기서 오류를
/// 올리면 launcher 가 멈추거나 worker 와 다른 값을 본다. 열기 실패도 같다 — 끊어진 링크 (목록이 링크도
/// 담는다) · 읽기 권한 없음이다. 예전에는 오류를 올려 config 하나 때문에 모든 instance 가 못 떴다
/// (#758 Linux 실기). Ghostty 도 config 를 못 열면 경고만 남긴다 (`Config.loadOptionalFile`).
fn readConfigContent(rt: Runtime, allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(rt.io, path, .{}) catch |err| {
        // #758 — 같은 파일 · 같은 오류는 한 번만 적는다 (`config.logConfigReadFallback`).
        config.logConfigReadFallback(path, err);
        return null;
    };
    defer file.close(rt.io);
    // worker 와 같은 읽기다 (`config.readConfigFile` — 크기 상한 없음 · 일반 파일만).
    return config.readConfigFile(rt, allocator, file) catch |err| {
        // #758 — 같은 파일 · 같은 오류는 한 번만 적는다 (`config.logConfigReadFallback`).
        config.logConfigReadFallback(path, err);
        return null;
    };
}

/// #758 — 파일 내용에서 `auto_start` 를 읽는다. **문법이 깨진 파일은 기본값이다** (worker 의
/// `Config.load` 와 같은 규칙 — 그 instance 는 기본값으로 뜬다). 예전에는 오류를 그대로 올려
/// launcher 가 실패했고, instance 하나의 config 가 깨지면 다른 instance 까지 못 떴다.
fn autoStartFromContent(allocator: std.mem.Allocator, content: []const u8, path: []const u8) bool {
    // #493 — TOML. 최상위는 문법상 항상 테이블이라 별도 검사가 필요 없다.
    var parser: toml.Parser(toml.Table) = .init(allocator);
    defer parser.deinit();
    var parsed = parser.parseString(content) catch |err| {
        config.logTomlParseFallback(path, &parser, err);
        return config.Defaults.auto_start;
    };
    defer parsed.deinit();
    // #719 — 빠진 줄 · 틀린 형은 config 가 없을 때와 같은 값이다. 예전에는 `error.InvalidConfig`
    // 였고 launcher 가 `try` 로 받아 실행이 통째로 실패했다.
    return config.autoStartOrDefault(&parsed.value);
}

pub fn configHotkeyText(rt: Runtime, allocator: std.mem.Allocator, index: u32) ![]u8 {
    const path = try paths.configPathFor(rt, allocator, index);
    defer allocator.free(path);
    const content = (try readConfigContent(rt, allocator, path)) orelse
        return allocator.dupe(u8, config.Defaults.hotkeyFor(index));
    defer allocator.free(content);
    return hotkeyTextFromContent(allocator, content, path, index);
}

/// #758 — 파일 내용에서 그 번호의 `hotkey` 글자를 읽는다. **문법이 깨진 파일은 그 번호의 기본 키다**
/// (`autoStartFromContent` 와 같은 규칙). 돌려주는 글자는 호출부가 해제한다.
fn hotkeyTextFromContent(allocator: std.mem.Allocator, content: []const u8, path: []const u8, index: u32) ![]u8 {
    // #493 — TOML. 최상위는 문법상 항상 테이블이라 별도 검사가 필요 없다.
    var parser: toml.Parser(toml.Table) = .init(allocator);
    defer parser.deinit();
    var parsed = parser.parseString(content) catch |err| {
        config.logTomlParseFallback(path, &parser, err);
        return allocator.dupe(u8, config.Defaults.hotkeyFor(index));
    };
    defer parsed.deinit();
    // #719 — 빠진 줄 · 읽을 수 없는 값은 그 번호의 기본 키다 (앱 본체 `parse` 와 같은 규칙).
    return allocator.dupe(u8, config.hotkeyTextOrDefault(&parsed.value, index));
}

/// #919 — 그 인스턴스가 쓰는 `[keys]` 바인딩. 파일이 없거나 못 읽거나 문법이 깨졌으면 기본
/// 바인딩이다 — 그 인스턴스도 그렇게 돈다 (#620 · #758).
pub fn configKeyBindings(rt: Runtime, allocator: std.mem.Allocator, index: u32) !config.KeyBindingList {
    const path = try paths.configPathFor(rt, allocator, index);
    defer allocator.free(path);
    const content = (try readConfigContent(rt, allocator, path)) orelse return config.Config.defaultKeyBindingList();
    defer allocator.free(content);
    return config.Config.keyBindingsFromContent(allocator, content);
}

pub fn hotkeyOwner(rt: Runtime, allocator: std.mem.Allocator, indices: []const u32, candidate: config.Hotkey) !?u32 {
    for (indices) |index| {
        // #719 · #758 — 그 인스턴스가 실제로 쓰는 키와 견준다. 못 읽거나 문법이 깨진 파일은 그 번호의
        // 기본 키다 (`configHotkeyText`).
        const text = try configHotkeyText(rt, allocator, index);
        defer allocator.free(text);
        const existing = config.Hotkey.fromString(text) orelse continue;
        if (std.meta.eql(existing, candidate)) return index;
    }
    return null;
}

/// 기동 시 핫키 중복 판정에 쓰는 한 인스턴스의 상태. `hotkey` 가 `null` 이면 그 config 를
/// 읽거나 파싱하지 못했다는 뜻이다.
pub const HotkeyEntry = struct { index: u32, hotkey: ?config.Hotkey };

/// **뒤에 있는 것이 양보한다** ([#431](https://github.com/ensky0/tildaz/issues/431)) —
/// `self_index` 보다 **낮은** index 중 같은 핫키를 쓰는 가장 작은 index 를 돌려준다.
///
/// 이 방향이 필요한 이유: 겹친 두 인스턴스는 *양쪽 다* 중복을 감지한다. 규칙 없이 둘 다
/// 멈추면 사용자는 아무 인스턴스도 못 쓴다. 낮은 쪽을 살려 두면 항상 정확히 한 쪽만 멈춘다.
///
/// `hotkey == null` 인 항목은 건너뛴다 — *남의* config 가 깨져서 내가 못 뜨는 일을 만들지
/// 않는다. 같은 파일을 읽는 `hotkeyOwner` 가 읽기 · TOML 문법 오류를 전파하는 것과 정책이
/// 반대인데, 그쪽은 사용자가 키를 **고르는 중**이라 "검사하지 못했다" 를 알려야 해서다
/// (`dialog.HotkeyValidation.check_failed`). #719 부터 `hotkey` 줄이 빠졌거나 값을 못 읽는 것은
/// 깨진 것이 아니라 그 번호의 기본 키다 — 그래서 `null` 은 파일을 못 읽었을 때뿐이다.
///
/// I/O 가 없어 단위 테스트가 그대로 태울 수 있다 — 디스크를 읽는 부분은
/// `lowerIndexHotkeyConflict` 가 맡는다.
pub fn conflictingLowerIndex(entries: []const HotkeyEntry, self_index: u32, candidate: config.Hotkey) ?u32 {
    var winner: ?u32 = null;
    for (entries) |entry| {
        if (entry.index >= self_index) continue;
        const existing = entry.hotkey orelse continue;
        if (!std.meta.eql(existing, candidate)) continue;
        if (winner == null or entry.index < winner.?) winner = entry.index;
    }
    return winner;
}

/// 디스크의 다른 config 를 읽어 `conflictingLowerIndex` 에 넘긴다. 목록 자체를 못 얻거나
/// 메모리가 없으면 `null` — **검사를 못 했다고 기동을 막지는 않는다** (전역 핫키 등록 실패는
/// 그 뒤 단계에서 여전히 잡힌다).
pub fn lowerIndexHotkeyConflict(rt: Runtime, allocator: std.mem.Allocator, self_index: u32, candidate: config.Hotkey) ?u32 {
    const indices = listConfigIndices(rt, allocator) catch return null;
    defer allocator.free(indices);

    const entries = allocator.alloc(HotkeyEntry, indices.len) catch return null;
    defer allocator.free(entries);
    for (indices, 0..) |index, i| {
        // #758 — 자기 번호와 그 위는 `conflictingLowerIndex` 가 비교하지 않으니 읽지 않는다. 읽으면
        // 문법이 깨진 config 의 "기본값으로 읽는다" 로그가 `Config.load` 의 것에 더해 한 번 더 남는다.
        const parsed: ?config.Hotkey = if (index >= self_index) null else blk: {
            const text = configHotkeyText(rt, allocator, index) catch break :blk null;
            defer allocator.free(text);
            break :blk config.Hotkey.fromString(text);
        };
        entries[i] = .{ .index = index, .hotkey = parsed };
    }
    return conflictingLowerIndex(entries, self_index, candidate);
}

test "#758 launcher 는 링크로 둔 config 도 목록에 넣는다" {
    // Windows 는 링크를 만들려면 권한이 필요하고, 합성 환경변수 대신 실제 환경을 쓴다 (`paths.testRuntime`).
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    // config 폴더를 이 임시 폴더로 돌린다 (`paths.configDir` 가 `XDG_CONFIG_HOME/<앱>` 을 쓴다).
    const env = try allocator.printSentinel("XDG_CONFIG_HOME={s}", .{root}, 0);
    defer allocator.free(env);
    const block = [_:null]?[*:0]const u8{env.ptr};
    const rt: Runtime = .{ .io = std.testing.io, .environ = .{ .block = .{ .slice = &block } }, .gpa = std.testing.allocator };

    try tmp.dir.createDirPath(std.testing.io, app_id.name);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real.toml", .data = "auto_start = false\n" });
    var cfg_dir = try tmp.dir.openDir(std.testing.io, app_id.name, .{});
    defer cfg_dir.close(std.testing.io);
    // config_0 은 링크 (dotfiles), config_2 는 일반 파일이다.
    const target = try std.Io.Dir.path.join(allocator, &.{ root, "real.toml" });
    defer allocator.free(target);
    try cfg_dir.symLink(std.testing.io, target, "config_0.toml", .{});
    try cfg_dir.writeFile(std.testing.io, .{ .sub_path = "config_2.toml", .data = "auto_start = false\n" });

    const indices = try listConfigIndices(rt, allocator);
    defer allocator.free(indices);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, indices);
    // 링크를 따라 읽는다 — 그 번호의 값이 그대로 나온다.
    try std.testing.expect(!try configAutoStart(rt, allocator, 0));
}

test "#758 launcher 는 열지 못한 config (끊어진 링크 · 읽기 권한 없음) 를 그 번호의 기본값으로 본다" {
    // 링크 · 권한을 쓰는 test 라 POSIX 만 돈다.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const env = try allocator.printSentinel("XDG_CONFIG_HOME={s}", .{root}, 0);
    defer allocator.free(env);
    const block = [_:null]?[*:0]const u8{env.ptr};
    const rt: Runtime = .{ .io = std.testing.io, .environ = .{ .block = .{ .slice = &block } }, .gpa = std.testing.allocator };

    try tmp.dir.createDirPath(std.testing.io, app_id.name);
    var cfg_dir = try tmp.dir.openDir(std.testing.io, app_id.name, .{});
    defer cfg_dir.close(std.testing.io);
    // config_0 은 정상, config_3 은 끊어진 링크, config_4 는 읽기 권한이 없다.
    try cfg_dir.writeFile(std.testing.io, .{ .sub_path = "config_0.toml", .data = "auto_start = true\n" });
    const target = try std.Io.Dir.path.join(allocator, &.{ root, "missing.toml" });
    defer allocator.free(target);
    try cfg_dir.symLink(std.testing.io, target, "config_3.toml", .{});
    try cfg_dir.writeFile(std.testing.io, .{ .sub_path = "config_4.toml", .data = "hotkey = \"F9\"\n" });
    {
        const f = try cfg_dir.openFile(std.testing.io, "config_4.toml", .{});
        defer f.close(std.testing.io);
        try f.setPermissions(std.testing.io, .fromMode(0o000));
    }
    // 권한 000 파일도 `tmp.cleanup` 이 지운다 — 지우기는 폴더의 쓰기 권한만 본다.

    const indices = try listConfigIndices(rt, allocator);
    defer allocator.free(indices);
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 4 }, indices);
    // launcher 의 반복문 (`main.zig`) 이 부르는 그대로 — 오류 없이 각 번호의 값이 나온다. 예전에는
    // config_3 에서 `FileNotFound` 로 launcher 전체가 멈췄다.
    try std.testing.expect(try configAutoStart(rt, allocator, 0));
    try std.testing.expectEqual(config.Defaults.auto_start, try configAutoStart(rt, allocator, 3));
    const text3 = try configHotkeyText(rt, allocator, 3);
    defer allocator.free(text3);
    try std.testing.expectEqualStrings(config.Defaults.hotkeyFor(3), text3);
    // root 처럼 권한과 무관하게 읽히는 환경이면 config_4 갈래는 만들 수 없다.
    if (cfg_dir.openFile(std.testing.io, "config_4.toml", .{})) |f| {
        f.close(std.testing.io);
        return;
    } else |_| {}
    const text4 = try configHotkeyText(rt, allocator, 4);
    defer allocator.free(text4);
    try std.testing.expectEqualStrings(config.Defaults.hotkeyFor(4), text4);
}

test "#758 launcher 는 크기와 무관하게 config 를 읽고, 일반 파일이 아니면 그 번호의 기본값으로 본다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);

    // 예전 상한 (64 KiB) 을 넘는 올바른 config — 끝까지 읽어 값을 쓴다. 긴 주석 한 줄로 크기를 채운다.
    const head = "hotkey = \"F5\"\n#";
    const big = try allocator.alloc(u8, 70 * 1024);
    defer allocator.free(big);
    @memcpy(big[0..head.len], head);
    @memset(big[head.len .. big.len - 1], 'x');
    big[big.len - 1] = '\n';
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "big.toml", .data = big });
    const big_path = try std.Io.Dir.path.join(allocator, &.{ root, "big.toml" });
    defer allocator.free(big_path);
    const content = (try readConfigContent(rt, allocator, big_path)) orelse return error.TestUnexpectedResult;
    defer allocator.free(content);
    try std.testing.expectEqual(big.len, content.len);
    const text = try hotkeyTextFromContent(allocator, content, big_path, 3);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("F5", text);

    // 장치를 가리키는 config — 열리지만 일반 파일이 아니라 읽지 않는다 (`null` = 그 번호의 기본값).
    // `/dev/null` 이 없는 Windows 는 여기까지다 (위 갈래가 같은 `config.readConfigFile` 을 지난다).
    if (@import("builtin").target.os.tag == .windows) return;
    try tmp.dir.symLink(rt.io, "/dev/null", "device.toml", .{});
    const device_path = try std.Io.Dir.path.join(allocator, &.{ root, "device.toml" });
    defer allocator.free(device_path);
    try std.testing.expect((try readConfigContent(rt, allocator, device_path)) == null);
}

test "#758 launcher 는 문법이 깨진 config 를 그 번호의 기본값으로 읽는다" {
    const a = std.testing.allocator;
    const path = "/home/user/.config/tildaz/config_3.toml";
    // 대조군이 기본값과 갈리도록 기본값의 반대를 적는다 (dev · 릴리즈 판의 기본값이 다르다).
    const flipped = if (config.Defaults.auto_start) "false" else "true";

    const ok = try a.print("auto_start = {s}\nhotkey = \"F7\"\n", .{flipped});
    defer a.free(ok);
    try std.testing.expectEqual(!config.Defaults.auto_start, autoStartFromContent(a, ok, path));
    const ok_key = try hotkeyTextFromContent(a, ok, path, 3);
    defer a.free(ok_key);
    try std.testing.expectEqualStrings("F7", ok_key);

    // 같은 줄 뒤에 섹션 머리의 `]` 를 빠뜨렸다 — 적힌 값이 아니라 **그 번호의 기본값**이어야 한다.
    const broken = try a.print("auto_start = {s}\nhotkey = \"F7\"\n[window\n", .{flipped});
    defer a.free(broken);
    try std.testing.expectEqual(config.Defaults.auto_start, autoStartFromContent(a, broken, path));
    const broken_key = try hotkeyTextFromContent(a, broken, path, 3);
    defer a.free(broken_key);
    try std.testing.expectEqualStrings(config.Defaults.hotkeyFor(3), broken_key);
}

test "핫키 중복은 뒤에 있는 인스턴스가 양보한다 (#431)" {
    const f1 = config.Hotkey.fromString("F1").?;
    const f2 = config.Hotkey.fromString("F2").?;
    const entries = [_]HotkeyEntry{
        .{ .index = 0, .hotkey = f1 },
        .{ .index = 3, .hotkey = f1 },
        .{ .index = 5, .hotkey = f2 },
        .{ .index = 7, .hotkey = null }, // 읽기·파싱 실패 — 건너뛴다
        .{ .index = 9, .hotkey = f1 },
    };

    // 낮은 index 가 이미 쓰고 있으면 그 index. 여럿이면 가장 작은 것.
    try std.testing.expectEqual(@as(?u32, 0), conflictingLowerIndex(&entries, 9, f1));
    try std.testing.expectEqual(@as(?u32, 0), conflictingLowerIndex(&entries, 3, f1));

    // 자기보다 높은 index 는 보지 않는다 — 양보는 뒤에 있는 쪽 몫이다.
    try std.testing.expectEqual(@as(?u32, null), conflictingLowerIndex(&entries, 0, f1));
    try std.testing.expectEqual(@as(?u32, null), conflictingLowerIndex(&entries, 5, f2));

    // 같은 index (자기 자신) 도 충돌이 아니다.
    try std.testing.expectEqual(@as(?u32, null), conflictingLowerIndex(entries[0..1], 0, f1));

    // 겹치는 키가 없으면 null.
    try std.testing.expectEqual(@as(?u32, null), conflictingLowerIndex(&entries, 9, config.Hotkey.fromString("F4").?));

    // hotkey == null 인 항목은 어떤 후보와도 안 겹친다.
    const only_null = [_]HotkeyEntry{.{ .index = 1, .hotkey = null }};
    try std.testing.expectEqual(@as(?u32, null), conflictingLowerIndex(&only_null, 2, f1));
}

test "only canonical numbered config names are accepted" {
    try std.testing.expectEqual(@as(?u32, 0), parseConfigFileName("config_0.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config0.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_01.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config-1.toml"));
    // #510 — 상한이 9 다. 10 부터는 이름이 정규 형식이어도 인식하지 않는다.
    try std.testing.expectEqual(@as(?u32, 9), parseConfigFileName("config_9.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_10.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_11.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_42.toml"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_1000.toml"));
    // #493 — 남아 있는 `.json` 은 인스턴스로 세지 않는다. 마이그레이션이 없으므로
    // 옛 파일이 그대로 남는데, 그것을 인스턴스로 오인하면 없는 config 를 띄우려 한다.
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_0.json"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_3.json"));
    try std.testing.expectEqual(@as(?u32, null), parseConfigFileName("config_0.toml.bak"));
}

test "#510 다음 index 는 비어 있는 가장 낮은 번호다" {
    try std.testing.expectEqual(@as(u32, 0), try nextConfigIndex(&.{}));
    try std.testing.expectEqual(@as(u32, 1), try nextConfigIndex(&.{0}));

    // 빈 자리 재사용 — 예전 구현은 `8` 을 돌려줬다. 상한이 9 로 내려온 이상 그 동작은
    // 누적 생성 횟수에 상한이 걸리는 회귀다.
    try std.testing.expectEqual(@as(u32, 1), try nextConfigIndex(&.{ 0, 3, 7 }));
    try std.testing.expectEqual(@as(u32, 2), try nextConfigIndex(&.{ 0, 1, 3 }));
    try std.testing.expectEqual(@as(u32, 0), try nextConfigIndex(&.{ 1, 2 }));

    // 앞이 빈틈없이 차 있으면 그 다음 번호.
    try std.testing.expectEqual(@as(u32, 3), try nextConfigIndex(&.{ 0, 1, 2 }));

    // 상한까지 꽉 찼을 때만 `TooManyConfigs` — 동시 인스턴스 10 개다.
    var full: [max_config_index + 1]u32 = undefined;
    for (&full, 0..) |*slot, i| slot.* = @intCast(i);
    try std.testing.expectError(error.TooManyConfigs, nextConfigIndex(&full));

    // 하나만 비어 있으면 여전히 그 자리를 준다 — 최고값이 상한이어도 막지 않는다.
    // 예전 구현은 `indices[last] >= max` 만 보고 `TooManyConfigs` 를 냈다.
    try std.testing.expectEqual(@as(u32, 0), try nextConfigIndex(full[1..]));
    try std.testing.expectEqual(@as(u32, max_config_index), try nextConfigIndex(full[0..max_config_index]));
}

test "current process id is available for lock diagnostics" {
    try std.testing.expect(currentProcessId() != 0);
}

/// #451 — 테스트는 `std.testing.io` 를 쓰고 환경변수는 안 본다 (여기 함수들은 경로를
/// 인자로 받는다). `paths.zig` 처럼 합성 환경변수가 필요한 경우가 아니라 `.empty` 로 족하다.
fn testRuntime() Runtime {
    return .{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
}

test "spawn 전 정리는 강제 종료가 남긴 owner PID 를 비운다 (#760)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);
    const lock_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance1.lock" });
    defer allocator.free(lock_path);
    const endpoint_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance1.endpoint" });
    defer allocator.free(endpoint_path);

    // 강제 종료된 worker 의 흔적 — lock 은 비었는데 PID 와 endpoint 상태가 남았다.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "instance1.lock", .data = "\nv1 999999\n" });
    try writeEndpointSnapshot(rt, allocator, endpoint_path, 999999, .ready);
    try std.testing.expectEqual(StartupProbeResult.worker_exited, try probeStartupFiles(rt, lock_path, endpoint_path));

    try clearStaleStartupState(rt, lock_path, endpoint_path);
    try std.testing.expectEqual(StartupProbeResult.not_yet, try probeStartupFiles(rt, lock_path, endpoint_path));

    // 주인이 살아 있는 lock 은 비우지 않는다.
    var owner = (try tryAcquireProcessLock(rt, lock_path)).?;
    try writeOwnerPid(rt, owner.file);
    owner.clear_pid_on_close = true;
    try clearStaleStartupState(rt, lock_path, endpoint_path);
    try std.testing.expect(ownerPidWritten(rt, lock_path));
    owner.deinit(rt);
}

test "process lock records pid and excludes a second owner" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.Io.Dir.path.join(allocator, &.{ root, "instance7.lock" });
    defer allocator.free(path);

    {
        var first = (try tryAcquireProcessLock(rt, path)).?;
        defer first.deinit(rt);
        try writeOwnerPid(rt, first.file);
        first.clear_pid_on_close = true;

        const owner = (try readOwnerPid(rt, path)).?;
        switch (owner) {
            .versioned => |pid| try std.testing.expectEqual(currentProcessId(), pid),
            .legacy_suffix => return error.TestUnexpectedResult,
        }
        try std.testing.expect((try tryAcquireProcessLock(rt, path)) == null);
    }
    var next = (try tryAcquireProcessLock(rt, path)).?;
    next.deinit(rt);
}

test "endpoint state parser requires version pid and known state" {
    try std.testing.expectEqualDeep(
        EndpointSnapshot{ .pid = 42, .state = .ready },
        try parseEndpointSnapshot("v1 42 ready\n"),
    );
    try std.testing.expectError(error.InvalidEndpointState, parseEndpointSnapshot("42 ready\n"));
    try std.testing.expectError(error.InvalidEndpointState, parseEndpointSnapshot("v1 0 ready\n"));
    try std.testing.expectError(error.InvalidEndpointState, parseEndpointSnapshot("v1 42 unknown\n"));
    try std.testing.expectError(error.InvalidEndpointState, parseEndpointSnapshot("v1 42 ready extra\n"));
}

test "endpoint probe requires live lock and matching owner pid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);
    const lock_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance0.lock" });
    defer allocator.free(lock_path);
    const endpoint_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance0.endpoint" });
    defer allocator.free(endpoint_path);

    const pid = currentProcessId();
    const other_pid = if (pid == std.math.maxInt(u32)) pid - 1 else pid + 1;
    {
        var worker_lock = (try tryAcquireProcessLock(rt, lock_path)).?;
        defer worker_lock.deinit(rt);

        // acquireWorkerLock의 실제 순서: lock 아래 starting이 owner PID보다 먼저다.
        try writeEndpointSnapshot(rt, allocator, endpoint_path, pid, .starting);
        try std.testing.expectEqual(
            EndpointProbeResult.starting,
            try probeEndpointFiles(rt, lock_path, endpoint_path),
        );

        // 수정 전 worker가 byte 0부터 쓴 PID도 endpoint의 전체 PID와 suffix를
        // 대조해 업그레이드 중인 launcher가 ready 상태를 계속 읽을 수 있다.
        var legacy_buf: [32]u8 = undefined;
        const legacy_text = try std.mem.print(&legacy_buf, "{d}\n", .{pid});
        try worker_lock.file.setLength(rt.io, 0);
        try worker_lock.file.writePositionalAll(rt.io, legacy_text, 0);
        try writeEndpointSnapshot(rt, allocator, endpoint_path, pid, .ready);
        try std.testing.expectEqual(
            EndpointProbeResult.ready,
            try probeEndpointFiles(rt, lock_path, endpoint_path),
        );

        try writeOwnerPid(rt, worker_lock.file);
        worker_lock.clear_pid_on_close = true;
        try writeEndpointSnapshot(rt, allocator, endpoint_path, other_pid, .ready);
        try std.testing.expectEqual(
            EndpointProbeResult.starting,
            try probeEndpointFiles(rt, lock_path, endpoint_path),
        );

        try writeEndpointSnapshot(rt, allocator, endpoint_path, pid, .ready);
        try std.testing.expectEqual(
            EndpointProbeResult.ready,
            try probeEndpointFiles(rt, lock_path, endpoint_path),
        );

        try writeEndpointSnapshot(rt, allocator, endpoint_path, pid, .unavailable);
        try std.testing.expectEqual(
            EndpointProbeResult.unavailable,
            try probeEndpointFiles(rt, lock_path, endpoint_path),
        );
    }

    // clean exit 뒤 남은 endpoint 파일은 같은 PID여도 ready로 인정하지 않는다.
    try std.testing.expectEqual(
        EndpointProbeResult.worker_exited,
        try probeEndpointFiles(rt, lock_path, endpoint_path),
    );
}

const FakeEndpointProbe = struct {
    results: []const EndpointProbeResult,
    next_result: usize = 0,
    elapsed_ns: u64 = 0,

    fn poll(self: *@This()) !EndpointProbeResult {
        const index = @min(self.next_result, self.results.len - 1);
        self.next_result += 1;
        return self.results[index];
    }

    fn elapsedNs(self: *@This()) u64 {
        return self.elapsed_ns;
    }

    fn sleep(self: *@This(), duration_ns: u64) void {
        self.elapsed_ns += duration_ns;
    }
};

test "endpoint ready wait succeeds after more than fixed 200ms" {
    const starting: [22]EndpointProbeResult = @splat(.starting);
    const results = starting ++ .{.ready};
    var probe = FakeEndpointProbe{ .results = &results };
    try waitUntilEndpointReadyWithProbe(&probe, std.time.ns_per_s);
    try std.testing.expect(probe.elapsed_ns > 200 * std.time.ns_per_ms);
}

test "endpoint ready wait reports unavailable without waiting for timeout" {
    const results = [_]EndpointProbeResult{.unavailable};
    var probe = FakeEndpointProbe{ .results = &results };
    try std.testing.expectError(
        error.RequestEndpointUnavailable,
        waitUntilEndpointReadyWithProbe(&probe, std.time.ns_per_s),
    );
    try std.testing.expectEqual(@as(u64, 0), probe.elapsed_ns);
}

test "endpoint ready wait reports worker exit without waiting for timeout" {
    const results = [_]EndpointProbeResult{ .starting, .worker_exited };
    var probe = FakeEndpointProbe{ .results = &results };
    try std.testing.expectError(
        error.WorkerExitedBeforeEndpointReady,
        waitUntilEndpointReadyWithProbe(&probe, std.time.ns_per_s),
    );
    try std.testing.expectEqual(endpoint_poll_interval_ns, probe.elapsed_ns);
}

test "endpoint ready wait has a finite timeout" {
    const results = [_]EndpointProbeResult{.starting};
    var probe = FakeEndpointProbe{ .results = &results };
    const timeout_ns = 25 * std.time.ns_per_ms;
    try std.testing.expectError(
        error.RequestEndpointReadyTimeout,
        waitUntilEndpointReadyWithProbe(&probe, timeout_ns),
    );
    try std.testing.expectEqual(timeout_ns, probe.elapsed_ns);
}

const FakeStartupProbe = struct {
    results: []const StartupProbeResult,
    next_result: usize = 0,
    elapsed_ns: u64 = 0,

    fn poll(self: *@This()) !StartupProbeResult {
        const index = @min(self.next_result, self.results.len - 1);
        self.next_result += 1;
        return self.results[index];
    }

    fn elapsedNs(self: *@This()) u64 {
        return self.elapsed_ns;
    }

    fn sleep(self: *@This(), duration_ns: u64) void {
        self.elapsed_ns += duration_ns;
    }
};

test "#577 기동 대기는 worker 사망을 타임아웃 없이 알린다" {
    const results = [_]StartupProbeResult{ .not_yet, .worker_exited };
    var probe = FakeStartupProbe{ .results = &results };
    try std.testing.expectError(
        error.WorkerExitedDuringStartup,
        waitUntilRunningWithProbe(&probe, 10 * std.time.ns_per_s),
    );
    // **10 초를 기다리지 않는다.** 예전에는 사망도 타임아웃으로만 드러나서 사용자가
    // 클릭 후 10 초를 아무 반응 없이 기다렸다 — 이 값이 그 회귀를 막는다.
    try std.testing.expectEqual(startup_poll_interval_ns, probe.elapsed_ns);
}

test "#577 기동 대기는 성공 시 즉시 돌아온다" {
    const results = [_]StartupProbeResult{.running};
    var probe = FakeStartupProbe{ .results = &results };
    try waitUntilRunningWithProbe(&probe, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 0), probe.elapsed_ns);
}

test "#577 기동 대기는 응답 없는 worker 에 유한 타임아웃을 유지한다" {
    // 죽지도 뜨지도 않는 worker (hang) — 여기서는 타임아웃이 유일한 탈출구다.
    const results = [_]StartupProbeResult{.not_yet};
    var probe = FakeStartupProbe{ .results = &results };
    const timeout_ns = 25 * std.time.ns_per_ms;
    try std.testing.expectError(
        error.WorkerStartTimeout,
        waitUntilRunningWithProbe(&probe, timeout_ns),
    );
    try std.testing.expectEqual(timeout_ns, probe.elapsed_ns);
}

test "#577 기동 probe 는 lock 과 endpoint 파일로 사망을 가려낸다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const rt = testRuntime();
    const root = try tmp.dir.realPathFileAlloc(rt.io, ".", allocator);
    defer allocator.free(root);
    const lock_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance0.lock" });
    defer allocator.free(lock_path);
    const endpoint_path = try std.Io.Dir.path.join(allocator, &.{ root, "instance0.endpoint" });
    defer allocator.free(endpoint_path);

    // 아무것도 없다 — 방금 spawn 했고 worker 가 아직 lock 을 못 잡았다.
    // `spawnWorker` 가 endpoint 파일을 지우고 spawn 하므로 이것이 실제 초기 상태다.
    try std.testing.expectEqual(
        StartupProbeResult.not_yet,
        try probeStartupFiles(rt, lock_path, endpoint_path),
    );

    const pid = currentProcessId();
    {
        var worker_lock = (try tryAcquireProcessLock(rt, lock_path)).?;
        defer worker_lock.deinit(rt);

        // lock 을 잡고 `.starting` 만 쓴 상태 (PID 는 아직) — 계속 기다려야 한다.
        try writeEndpointSnapshot(rt, allocator, endpoint_path, pid, .starting);
        try std.testing.expectEqual(
            StartupProbeResult.not_yet,
            try probeStartupFiles(rt, lock_path, endpoint_path),
        );

        // PID 까지 썼다 — 기동 성공.
        try writeOwnerPid(rt, worker_lock.file);
        try std.testing.expectEqual(
            StartupProbeResult.running,
            try probeStartupFiles(rt, lock_path, endpoint_path),
        );
    }

    // lock 이 풀렸고 endpoint 파일은 남아 있다 = 쓰고 나서 죽었다.
    try std.testing.expectEqual(
        StartupProbeResult.worker_exited,
        try probeStartupFiles(rt, lock_path, endpoint_path),
    );
}
