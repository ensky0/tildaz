const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const builtin = @import("builtin");
const ghostty = @import("ghostty-vt");
const pane_layout = @import("pane_layout.zig");
const app_event = @import("app_event.zig");
const terminal = @import("terminal.zig");
const TerminalBackend = terminal.TerminalBackend;
const terminal_interaction = @import("terminal_interaction.zig");
const search = @import("search.zig");
const themes = @import("themes.zig");
const perf = @import("perf.zig");
const log = @import("log.zig");
const pwd_uri = @import("pwd_uri.zig");
const local_hostname = @import("local_hostname.zig");
const process_cwd = @import("process_cwd.zig");
const instance_context = @import("instance_context.zig");

/// Lock-free 링버퍼 (단일 생산자, 단일 소비자)
const RingBuffer = struct {
    buf: [SIZE]u8 align(64) = undefined,
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Tab.deinit 신호 — set 시 push 가 기다림을 풀고 즉시 break. read_thread 가
    /// ring full 에 갇혀 deinit 의 read_thread.join 이 deadlock 되는 것 방지
    /// (Cmd+W 시연 시 발견된 회귀).
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// #639 — ring 이 차면 read thread 가 이 futex 에서 잠든다. `pop` · `close` 가 공간을
    /// 만들거나 닫을 때 값을 올리고 깨운다 (`waitForSpace` 주석).
    ///
    /// 예전에는 잠들지 않고 `std.Thread.yield()` 를 계속 불렀다. 폭포 중에는 ring 이 늘 차
    /// 있어서 pane 마다 read thread 가 CPU 하나를 거의 다 썼고 (Linux 16 pane 실측: 스레드마다
    /// 87~93 %), 깨어 있는 스레드가 코어보다 많아지면 드레인하는 UI thread 가 실행 대기열에서
    /// 기다렸다 (가장 긴 드레인 9.84 ms 중 6.19 ms 가 대기열). kitty · Alacritty · ghostty 도
    /// 버퍼가 차면 잠든다. 실측과 관례는 #639 결과 댓글.
    space_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// read thread 가 `waitForSpace` 안에 있다는 표시. `pop` 은 이것이 켜졌을 때만 깨운다 —
    /// 평소 드레인에는 원자 읽기 하나만 더해진다.
    producer_waiting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// futex 를 쓰려고 담는다 (`WriteQueue.io` 와 같은 이유). `Tab.init` 이 넣는다.
    io: std.Io,
    /// #892 — read thread 가 쌓아 둘 수 있는 양 (byte). UI thread 가 해석 속도를 재서 정하고
    /// (`Tab.noteParseRate`) read thread 가 읽는다. 처음에는 `MIN_FILL` 이다 — 속도를 모를 때는
    /// 좁게 잡는다.
    fill_limit: std.atomic.Value(usize) = std.atomic.Value(usize).init(MIN_FILL),

    /// #728 — 256 KiB. 폭포 중 키의 에코는 ring 에 밀린 출력 뒤에서 기다리므로 그 대기가
    /// *ring 크기 ÷ 파싱 속도* 다. 4 MiB 는 파싱이 느린 출력에서 에코를 0.1 초 넘게 늦췄다
    /// (Windows `cjk` 109 ms · Linux `plain` 64 ms). 256 KiB 에서 세 OS 모두 에코가 바닥 근처로
    /// 내려오고 (Windows `cjk` 19 ms · macOS 6 ms), 처리량은 판끼리 흔들림 폭 안이었다 — ring 이
    /// 차면 UI 를 깨우는 통보 (`output_full_fn`) 가 있어야 성립한다 (macOS 는 그것 없이 `plain`
    /// 이 최대 +205 % 느렸다). 실측과 다른 터미널의 관례 (24 KiB ~ 1 MiB) 는 #728 결과 댓글.
    ///
    /// #892 — 물리 크기는 4 MiB 이고, 쌓을 수 있는 양을 **시간**으로 묶는다 (`fill_limit` =
    /// 해석 속도 × `FILL_BUDGET_NS`). 에코가 기다리는 시간은 *쌓인 양 ÷ 해석 속도* 라서, 양을
    /// 고정하면 해석이 빠른 출력은 필요 없이 좁고 느린 출력은 길게 기다린다. UI thread 가 그리는
    /// 동안 (프레임마다 1~2 ms) ring 을 못 비우는데, `plain` 은 256 KiB 를 0.8 ms 에 채워 그동안
    /// read thread 가 멈췄다 (Windows 실측: 256 KiB 328 · 4 MiB 343 MiB/s). 해석이 느린
    /// `emoji_vs16` 은 ring 이 늘 차 있어 에코가 크기에 비례했다 (256 KiB 10 ms · 4 MiB 52 ms).
    /// 실측은 #892.
    const SIZE = 4 * 1024 * 1024;
    /// 쌓을 수 있는 양의 아래 끝. #728 이 고른 크기라, 해석이 아무리 느려도 그때보다 나빠지지 않는다.
    const MIN_FILL = 256 * 1024;
    /// 쌓인 출력을 해석하는 데 걸려도 되는 시간. 3 ms 는 `MIN_FILL` 을 가장 느린 워크로드
    /// (`emoji_vs16`, 해석 100 MiB/s 안팎) 가 비우는 시간과 같은 자리다.
    const FILL_BUDGET_NS = 3 * std.time.ns_per_ms;

    /// 해석 속도 (byte/s) 에서 쌓을 수 있는 양을 낸다.
    fn fillLimitForRate(bytes_per_s: u64) usize {
        const budget = (bytes_per_s *| FILL_BUDGET_NS) / std.time.ns_per_s;
        return @intCast(std.math.clamp(budget, MIN_FILL, SIZE - 1));
    }

    /// 지금 더 넣을 수 있는 양. `limit` 을 넘겨 쌓여 있으면 (속도가 내려가 제한이 줄었다) 0 이다.
    fn freeSpace(pos: usize, t: usize, limit: usize) usize {
        const used = if (pos >= t) pos - t else SIZE - t + pos;
        return @min(limit, SIZE - 1) -| used;
    }

    /// UI thread 가 부른다. 제한이 늘면 기다리던 read thread 를 깨운다 — `pop` 이 이미 깨우지만
    /// (쌓인 것이 있으면 UI 는 계속 비운다) 이 값만으로 풀리는 경우를 `pop` 순서에 기대지 않는다.
    fn setFillLimit(self: *RingBuffer, limit: usize) void {
        const new = std.math.clamp(limit, MIN_FILL, SIZE - 1);
        const old = self.fill_limit.swap(new, .seq_cst);
        if (new > old and self.producer_waiting.load(.seq_cst)) self.wakeProducer();
    }

    /// **실제로 ring 에 넣은 byte 수**를 돌려준다 (#398). `closed` 면 중간에 그만두므로
    /// `data.len` 보다 작을 수 있고, 호출자는 이 값을 세야 카운터가 사실과 맞는다.
    ///
    /// #728 — ring 이 차서 기다리기 시작할 때 `full_fn` 을 **한 번** 부른다. 다시 써 넣으면
    /// 표시를 풀어 다음에 막힐 때 또 알린다. 이유는 `Tab.output_full_fn` 주석에 있다.
    ///
    /// #639 — ring 이 차면 `waitForSpace` 에서 잠든다. `perf.push` 의 extra 는 그렇게 기다린
    /// 횟수다 (덤프의 `waits`).
    fn push(
        self: *RingBuffer,
        data: []const u8,
        full_fn: ?SessionCore.OutputWakeNotify,
        full_userdata: ?*anyopaque,
    ) usize {
        var i: usize = 0;
        var full_notified = false;
        while (i < data.len) {
            if (self.closed.load(.acquire)) return i;
            const pos = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            const free = freeSpace(pos, t, self.fill_limit.load(.acquire));
            if (free == 0) {
                perf.incExtra(&perf.push);
                if (!full_notified) {
                    full_notified = true;
                    if (full_fn) |notify| notify(full_userdata);
                }
                self.waitForSpace();
                continue;
            }
            full_notified = false;
            const batch = @min(data.len - i, free);
            const first = @min(batch, SIZE - pos);
            @memcpy(self.buf[pos..][0..first], data[i..][0..first]);
            if (batch > first) {
                @memcpy(self.buf[0 .. batch - first], data[i + first ..][0 .. batch - first]);
            }
            self.head.store((pos + batch) % SIZE, .release);
            i += batch;
        }
        return i;
    }

    /// ring 에 공간이 생기거나 닫힐 때까지 read thread 를 재운다. 깨어난 뒤 공간을 다시
    /// 재는 것은 호출자 (`push` 루프) 다 — futex 는 이유 없이 깰 수도 있다 (`std.Io.futexWait`).
    ///
    /// 깨우기를 놓치지 않는 순서 (eventcount):
    ///
    /// 1. `space_seq` 를 먼저 읽는다.
    /// 2. `producer_waiting` 을 켠다.
    /// 3. 그다음에 공간과 `closed` 를 다시 본다. 아직 막혀 있을 때만 1 의 값으로 잔다.
    ///
    /// `pop` 은 `tail` 을 쓴 뒤 `producer_waiting` 을 보고, `close` 는 `closed` 를 쓴 뒤 무조건
    /// `space_seq` 를 올린다. 모두 `seq_cst` 라 둘 중 하나는 반드시 성립한다 — 3 이 새 공간 ·
    /// `closed` 를 보거나, 깨우는 쪽이 1 뒤에 `space_seq` 를 올려 futex 가 바로 돌아온다.
    fn waitForSpace(self: *RingBuffer) void {
        const seq = self.space_seq.load(.seq_cst);
        self.producer_waiting.store(true, .seq_cst);
        defer self.producer_waiting.store(false, .monotonic);
        if (self.closed.load(.seq_cst)) return;
        const pos = self.head.load(.monotonic);
        const t = self.tail.load(.seq_cst);
        if (freeSpace(pos, t, self.fill_limit.load(.seq_cst)) != 0) return;
        self.io.futexWaitUncancelable(u32, &self.space_seq.raw, seq);
    }

    fn wakeProducer(self: *RingBuffer) void {
        _ = self.space_seq.fetchAdd(1, .seq_cst);
        self.io.futexWake(u32, &self.space_seq.raw, 1);
    }

    fn close(self: *RingBuffer) void {
        self.closed.store(true, .seq_cst);
        self.wakeProducer();
    }

    fn isEmpty(self: *RingBuffer) bool {
        return self.head.load(.acquire) == self.tail.load(.acquire);
    }

    fn pop(self: *RingBuffer, out: []u8) usize {
        const h = self.head.load(.acquire);
        const t = self.tail.load(.monotonic);
        if (t == h) return 0;
        const avail = if (h >= t) (h - t) else (SIZE - t + h);
        const n = @min(avail, out.len);
        const first = @min(n, SIZE - t);
        @memcpy(out[0..first], self.buf[t..][0..first]);
        if (n > first) {
            @memcpy(out[first..n], self.buf[0 .. n - first]);
        }
        // #639 — `seq_cst` 는 `waitForSpace` 의 순서 주석 때문이다. 이 쓰기가 read thread 의
        // 재확인보다 늦으면 그쪽이 켠 `producer_waiting` 을 반드시 본다.
        self.tail.store((t + n) % SIZE, .seq_cst);
        if (self.producer_waiting.load(.seq_cst)) self.wakeProducer();
        return n;
    }
};

/// PTY write용 큐 (UI → write 스레드). 8MB — main thread (Cmd+V) 가 큰 paste
/// 시 queue full 로 yield-loop 빠지지 않도록. 사용자 시연: 64000 라인 (1.1MB)
/// paste 가 freeze 발생 → 1MB → 8MB 로 확장. 16탭 = 128MB — paste 가 일시적
/// 이고 즉시 PTY 로 빠져나가므로 메모리 압박 짧음. 8MB 초과는 여전히 yield
/// 하지만 일반 사용 시나리오에서는 거의 발생 안 함.
const WriteQueue = struct {
    /// #451 — 0.16 은 동기화 primitive 를 `std.Io` 로 옮겼고 (릴리즈 노트 *Sync
    /// Primitives*: `Thread.Mutex` ➡️ `Io.Mutex` · `Thread.ResetEvent` ➡️ `Io.Event`),
    /// 그 API 는 lock / wait / set 마다 `Io` 를 받는다. 이 큐는 UI 스레드와 write
    /// 스레드의 경계라 호출이 잦아, 매번 인자로 넘기는 대신 큐가 한 번 보관한다
    /// (`Tab.init` 이 넣는다 — 기본값이 없어 빠뜨리면 컴파일이 잡는다).
    io: std.Io,
    buf: [8 * 1024 * 1024]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    mutex: std.Io.Mutex = .init,
    event: std.Io.Event = .unset,
    closed: bool = false,

    fn freeSpace(self: *const WriteQueue) usize {
        return if (self.tail <= self.head)
            self.buf.len - self.head + self.tail - 1
        else
            self.tail - self.head - 1;
    }

    fn push(self: *WriteQueue, data: []const u8) void {
        var i: usize = 0;
        while (i < data.len) {
            self.mutex.lockUncancelable(self.io);
            if (self.closed) {
                self.mutex.unlock(self.io);
                return;
            }

            const free = self.freeSpace();
            if (free == 0) {
                self.mutex.unlock(self.io);
                std.Thread.yield() catch {};
                continue;
            }

            const batch = @min(data.len - i, free);
            const first = @min(batch, self.buf.len - self.head);
            @memcpy(self.buf[self.head..][0..first], data[i..][0..first]);
            if (batch > first) {
                @memcpy(self.buf[0 .. batch - first], data[i + first ..][0 .. batch - first]);
            }
            self.head = (self.head + batch) % self.buf.len;
            self.mutex.unlock(self.io);
            self.event.set(self.io);
            i += batch;
        }
    }

    fn pop(self: *WriteQueue, out: []u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var n: usize = 0;
        while (self.tail != self.head and n < out.len) {
            out[n] = self.buf[self.tail];
            self.tail = (self.tail + 1) % self.buf.len;
            n += 1;
        }
        return n;
    }

    fn close(self: *WriteQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
        self.event.set(self.io);
    }

    /// Pending data 즉시 폐기 — Ctrl+C interrupt 시 큐에 쌓인 paste data 등을
    /// 무효화. write_thread 가 spinning (queue full 시) 중이면 free 공간 생기게
    /// 하는 효과도 있어 main thread 의 다음 push 즉시 진행.
    fn reset(self: *WriteQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.head = 0;
        self.tail = 0;
    }

    fn isClosed(self: *WriteQueue) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.closed;
    }
};

const TITLE_DEBOUNCE_NS: u64 = 150 * std.time.ns_per_ms;

/// 새 탭이 아직 첫 non-empty OSC 제목을 받지 못한 상태. 시간 개념이 없다 —
/// 탭 생성 시점에 이미 `Tab N` 을 표시해 두므로 (#364) "언제 fallback 을 쓸지"
/// 를 판정할 필요가 없고, 첫 제목이 올 때까지 계속 waiting 이다. 이 flag 의
/// 유일한 용도는 그 첫 제목을 debounce 없이 즉시 반영하는 것.
const InitialTitleState = struct {
    waiting: bool = false,

    fn begin(self: *InitialTitleState) void {
        self.waiting = true;
    }

    fn clear(self: *InitialTitleState) void {
        self.waiting = false;
    }
};

/// OSC 자동 제목의 trailing-edge debounce 상태. 셸이 짧은 명령 전후로
/// `cwd -> command cwd -> cwd` 를 수십 ms 안에 보내면 중간 제목을 화면에
/// 노출하지 않는다. raw 문자열은 수정하지 않고 150ms 안정성만 확인한다.
const PendingTitle = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    since_ns: u64 = 0,
    active: bool = false,

    fn clear(self: *PendingTitle) void {
        self.active = false;
        self.len = 0;
        self.since_ns = 0;
    }

    fn queue(self: *PendingTitle, displayed: []const u8, candidate: []const u8, now_ns: u64) void {
        // 셸이 debounce 안에 원래 표시 제목으로 돌아오면 중간 제목을 폐기.
        if (std.mem.eql(u8, displayed, candidate)) {
            self.clear();
            return;
        }
        // 같은 pending title 반복은 안정화 시간을 다시 시작하지 않는다.
        if (self.active and std.mem.eql(u8, self.buf[0..self.len], candidate)) return;

        self.len = copyValidUtf8Title(&self.buf, candidate);
        self.since_ns = now_ns;
        self.active = true;
    }

    /// #770 — `flush` 가 제목을 반영할 수 있게 될 때까지 남은 시간 (ns). 반영할 것이
    /// 없으면 `null`, 지금 반영할 수 있으면 `0`. 판정은 `flush` 의 조건과 같다.
    fn wakeInNs(self: *const PendingTitle, now_ns: u64, immediate: bool) ?u64 {
        if (!self.active) return null;
        if (immediate) return 0;
        return TITLE_DEBOUNCE_NS -| (now_ns -| self.since_ns);
    }

    /// `immediate` 는 첫 제목 전용 — 화면에 `Tab N` 만 있고 아직 화면에서
    /// 밀어낼 중간 제목이 없으므로 debounce 를 건너뛴다 (#364).
    fn flush(self: *PendingTitle, dest: []u8, dest_len: *usize, now_ns: u64, immediate: bool) bool {
        if (!self.active) return false;
        if (!immediate and now_ns - self.since_ns < TITLE_DEBOUNCE_NS) return false;

        const changed = !std.mem.eql(u8, dest[0..dest_len.*], self.buf[0..self.len]);
        if (changed) {
            @memcpy(dest[0..self.len], self.buf[0..self.len]);
            dest_len.* = self.len;
        }
        self.clear();
        return changed;
    }
};

pub const Tab = struct {
    terminal: ghostty.Terminal,
    stream: ghostty.TerminalStream,
    backend: TerminalBackend,
    /// OSC title debounce 전용 monotonic elapsed clock. `nanoTimestamp`는
    /// CLOCK_REALTIME/system time이라 시계 보정 영향을 받으므로 쓰지 않는다.
    title_clock: runtime.Timer,
    title: [64]u8 = undefined,
    title_len: usize = 0,
    /// OSC 0/2 빈 제목이 오면 최초 자동 이름으로 돌아가기 위한 stable id.
    default_title_id: usize = 0,
    initial_title: InitialTitleState = .{},
    pending_title: PendingTitle = .{},
    /// 마우스 selection / scrollbar drag 같은 per-tab interaction 상태. 탭 간
    /// 독립 — 탭 전환 시 각자 selection / drag 상태를 보존하고, host 는 활성
    /// 탭의 interaction 을 event/render 시점에 참조한다.
    interaction: terminal_interaction.TerminalInteraction = .{},
    /// #646 — 이 pane 의 버퍼 검색 상태. `interaction` 과 같은 per-pane 상태다 —
    /// pane 을 옮겨도 각자 보존되고, 검색바는 활성 pane 의 것을 비춘다.
    ///
    /// **`terminal` 보다 먼저 해제해야 한다** (`Tab.deinit` 의 순서) — 안에 든
    /// `ScreenSearch` 가 tracked pin 을 돌려주려고 screen 을 만진다.
    search: search.PaneSearch = .{},
    /// [#483](https://github.com/ensky0/tildaz/issues/483) 2단계 ① — 이 터미널의 렌더
    /// 스냅숏. 이전에는 렌더러가 하나를 들고 활성 탭마다 갈아 끼웠는데, pane 이 둘 이상
    /// 보이면 그 하나가 프레임마다 pane 수만큼 전체 재구축을 하므로 (ghostty
    /// `RenderState.update` 는 viewport pin 이 다르면 전부 다시 만든다) 탭이 갖는다.
    ///
    /// **보이지 않는 탭의 것은 비워 둔다** (`releaseRenderState`) — 한 state 가 4K 에서
    /// 2~3 MB 라 32 탭을 다 들고 있으면 메모리가 지금의 30 배가 된다. 활성 탭이 바뀌는
    /// 곳 (`releaseHiddenRenderStates`) 이 비우고, 다음에 보일 때 `update` 가 다시 채운다
    /// — 이전 공유 state 가 탭 전환마다 전체 재구축하던 것과 같은 비용이다.
    render_state: ghostty.RenderState = .empty,
    /// #639 — `io` 를 담아야 해서 기본값이 없다. `Tab.init` 이 `rt.io` 로 채운다.
    output_ring: RingBuffer,
    /// #892 — 최근 해석 속도 (byte/s). UI thread 만 쓴다 (`noteParseRate`). 0 은 아직 안 쟀다는 뜻이다.
    parse_rate: u64 = 0,
    /// stress 하네스가 pane별 공정성을 직접 재는 누적값. `drainOutputChunk`를 호출하는
    /// UI thread 하나만 쓰고 하네스가 같은 thread에서 읽으므로 atomic이 필요 없다.
    stress_drain_chunks: u64 = 0,
    stress_drain_bytes: u64 = 0,
    /// #451 — `Io` 를 담아야 해서 기본값이 없다. `Tab.init` 이 `rt.io` 로 채운다.
    write_queue: WriteQueue,
    write_thread: ?std.Thread = null,
    tab_exit_fn: SessionCore.TabExitNotify,
    tab_exit_userdata: ?*anyopaque = null,
    /// #877 — 셸 종료를 host 에 알릴 때 이 pane 을 가리키는 값. 프로세스 안에서 한 번만 쓴다.
    ///
    /// 예전에는 pane 의 주소를 넘겼다. 알림은 host 의 큐를 거쳐 뒤늦게 처리되는데, 그사이
    /// pane 이 닫히고 새 pane 이 같은 주소에 만들어지면 새 pane 이 닫혔다 — 마지막 탭을
    /// 단축키로 닫고 새 셸로 이어 가는 `on_last_tab_close = "hide"` 에서 매번 그랬다.
    exit_token: usize,
    /// #744 — 측정 역할에서 셸 종료와 출력 EOF 중 몇 개가 왔는지. 둘 다 와야 탭을 닫는다
    /// (`onStressEnd`). 두 통보가 다른 스레드 (wait · read) 에서 오므로 원자 값이다.
    stress_end_events: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// #744 — `deinit` 이 시작됐다. 그 뒤의 셸 종료 통보는 우리가 탭을 정리하며 셸을 끝낸
    /// 결과라 "출력이 끝나기를 기다린다" 가 아니다 — `onStressEnd` 가 그 로그를 남기지 않는다.
    /// wait thread 가 읽으므로 원자 값이다.
    closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// #439 — PTY 출력이 ring 에 들어갔다는 것을 host 에 알린다 (유휴 깨우기).
    ///
    /// **read thread 에서 불린다** — 구현은 다른 스레드에서 불러도 되는 것만 써야 한다
    /// (`eventfd` write · `PostMessageW` · `CFRunLoopSourceSignal`).
    ///
    /// `null` 이면 알리지 않고, 그때는 host 의 프레임 타이머가 지금까지처럼 다음 주기에
    /// 집는다 — host 없이 도는 경로 (stress 하네스 · 단위 테스트) 의 정상 값이다.
    output_wake_fn: ?SessionCore.OutputWakeNotify = null,
    output_wake_userdata: ?*anyopaque = null,
    /// #728 — ring 이 차서 read thread 가 기다리기 시작했다는 것을 host 에 알린다.
    ///
    /// `output_wake_fn` 은 유휴에서만 깨우므로 (폭포에서 깨우면 host 의 프레임 밖 드레인이
    /// 굶는다 — macOS `macOutputWake` 주석), 폭포 중 UI 가 ring 을 다 비우고 다음 프레임까지
    /// 자면 그동안 찬 ring 을 아무도 비우지 않는다. 한 프레임에 들어오는 양보다 ring 이
    /// 작으면 처리량이 *ring 크기 × 주사율* 에 묶인다 (#728 macOS 실측: 256 KiB `plain` 이
    /// 120 Hz 에서 +79 %, 60 Hz 에서 +205 %). 이 통보가 그 빈틈을 깨운다.
    ///
    /// **read thread 에서 불린다** — `output_wake_fn` 과 같은 제약이다. `null` 이면 지금처럼
    /// 다음 프레임이 집는다.
    output_full_fn: ?SessionCore.OutputWakeNotify = null,
    output_full_userdata: ?*anyopaque = null,
    /// #266 — 프로그램이 OSC 52 로 클립보드에 쓴 글자를 host 에 넘긴다. 파싱 도중에
    /// 불리므로 **드레인하는 UI thread** 에서 불린다 (세 host 모두 그 thread 가 클립보드를
    /// 쓴다). `null` 이면 버린다 — host 없이 도는 경로 (stress 하네스 · 단위 테스트).
    clipboard_write_fn: ?SessionCore.ClipboardWriteNotify = null,
    clipboard_write_userdata: ?*anyopaque = null,

    fn init(
        rt: Runtime,
        alloc: std.mem.Allocator,
        cols: u16,
        rows: u16,
        shell: terminal.ShellCommand,
        max_scroll_lines: usize,
        theme: ?*const themes.Theme,
        extra_env: ?[]const terminal.ExtraEnv,
        cwd: ?[]const u8,
        tab_exit_fn: SessionCore.TabExitNotify,
        tab_exit_userdata: ?*anyopaque,
    ) !*Tab {
        const tab = try alloc.create(Tab);
        errdefer alloc.destroy(tab);

        var term = try initVtTerminal(rt, alloc, cols, rows, max_scroll_lines, theme);
        errdefer term.deinit(alloc);

        var backend = try TerminalBackend.init(.{
            .rt = rt,
            .allocator = alloc,
            .cols = cols,
            .rows = rows,
            .shell = shell,
            .extra_env = extra_env,
            .cwd = cwd,
        });
        errdefer backend.deinit();
        const title_clock: runtime.Timer = .start(rt);

        tab.* = .{
            .terminal = term,
            .stream = undefined,
            .backend = backend,
            .title_clock = title_clock,
            .output_ring = .{ .io = rt.io },
            .write_queue = .{ .io = rt.io },
            .tab_exit_fn = tab_exit_fn,
            .tab_exit_userdata = tab_exit_userdata,
            .exit_token = next_exit_token.fetchAdd(1, .monotonic),
        };
        // #266 — 터미널 질의 응답 배선 (macOS / Linux 만). 기본 vtStream() 은
        // 읽기 전용이라 응답이 필요한 시퀀스 (DA1 / DSR / DECRQM / OSC 색 질의
        // / kitty keyboard 질의 / XTVERSION) 를 전부 무시 → fish 가 필수 질의인
        // DA1 응답을 10초 기다리다 경고. effects 에 write_pty (응답 송신 통로)
        // + 콜백들을 연결하면 나머지 질의는 ghostty-vt 가 내장 처리한다.
        //
        // Windows 는 응답 effect 를 걸지 않는다 — ConPTY 구조에서는 자식 앱의 질의에
        // conhost 가 터미널 역할로 직접 응답하므로 우리 응답의 수신자가 없다.
        // 오히려 conhost 자신의 DA1 질의는 spawn 직후 pre-response
        // (terminal/windows/pty.zig) 로 이미 답을 받은 상태라, 파서의 두 번째
        // 응답을 소비하지 않고 자식 입력으로 흘려보내 cmd 프롬프트에 "62;22c"
        // 가 찍히는 leak 이 Windows 시연에서 확인됨 (#266).
        //
        // #266 — OSC 52 복사 (`clipboard_write`) 는 세 OS 모두 건다. 프로그램에 되돌려 보내는
        // 응답이 없어서 (OSC 52 는 reply 를 버린다) 위의 Windows 누출과 무관하다. Windows 는
        // 그래서 `write_pty` 없이 이 effect 하나만 단 stream 이다 — 나머지 질의는 예전처럼
        // 무시된다. ConPTY 의 conhost 는 OSC 52 를 우리에게 넘겨준다 — 이 effect 가 없는
        // 판에서는 클립보드가 바뀌지 않았다 (2026-10-10 Windows 실기).
        var vt_handler = tab.terminal.vtHandler();
        vt_handler.effects.clipboard_write = &vtClipboardWrite;
        if (comptime builtin.target.os.tag != .windows) {
            vt_handler.effects.write_pty = &vtWritePty;
            vt_handler.effects.device_attributes = &vtDeviceAttributes;
            vt_handler.effects.xtversion = &vtXtversion;
            vt_handler.effects.color_scheme = &vtColorScheme;
            vt_handler.effects.title_changed = &vtTitleChanged;
        }
        // #451 — `Stream.initAlloc(alloc, handler)` 가 `init(Options)` 하나로 합쳐졌다.
        // `allocator` 가 optional 이라, 넣으면 예전 `initAlloc` · 빼면 예전 `init` 이다.
        // 예전 Windows 의 `vtStream()` 은 terminal 의 `gpa()` 를 넣었는데 그것이 이 `alloc`
        // 과 같다 (`initVtTerminal` 이 같은 `alloc` 으로 terminal 을 만든다).
        tab.stream = .init(.{ .handler = vt_handler, .allocator = alloc });
        tab.write_thread = try std.Thread.spawn(.{}, writeLoop, .{tab});

        return tab;
    }

    fn deinit(tab: *Tab, alloc: std.mem.Allocator) void {
        // #744 — 아래 `backend.deinit` 이 셸을 끝내면 셸 종료 통보가 온다. 그보다 먼저 세운다.
        tab.closing.store(true, .release);
        tab.write_queue.close();
        // output_ring 도 close 신호 → read_thread 가 ring.push 안에서 기다리던
        // 중이라도 즉시 break. 이게 없으면 backend.deinit 의 read_thread.join
        // 이 deadlock: paste 후 ring full + main thread 가 deinit 진행 중이라
        // drain 못 함 → push 가 free 공간 안 생겨 기다림 → join 영원히 안 됨.
        tab.output_ring.close();

        // 순서 핵심 — backend.deinit 을 *먼저* 부른 뒤 write_thread.join.
        // 이유: write_thread 가 PTY pipe full + 자식이 paste 처리 중일 때
        // `backend.write` 안에서 OS-level blocking. close flag 가 inner loop
        // 안에서 검사 안 됨 → write_thread.join 이 영원 (Cmd+W beachball 30초+
        // 회귀). backend.deinit 이 자식 SIGHUP/SIGKILL + master_fd close →
        // write 가 EBADF → catch break → outer close 검사 break. 그 후 join
        // 빠르게 풀림.
        tab.backend.deinit();
        if (tab.write_thread) |t| {
            t.join();
            tab.write_thread = null;
        }
        tab.render_state.deinit(alloc);
        // #646 — terminal 보다 먼저다. `ScreenSearch.deinit` 이 tracked pin 을 돌려주며
        // screen 을 만지므로, terminal 이 먼저 죽으면 죽은 메모리를 읽는다.
        tab.search.deinit(alloc);
        tab.terminal.deinit(alloc);
        alloc.destroy(tab);
    }

    /// #397 · #572 — 정상적인 측정 종료가 Tab 을 버리기 전에 ring 의 마지막
    /// payload 를 파싱한다. `closeTab` 과 다중 pane 의 `closePane`이 함께 부른다.
    /// 오류 정리와 SessionCore 자체 deinit 은 perf 스냅숏을 완성하는 경로가 아니므로
    /// 부르지 않는다 — producer 가 살아 있는 OOM 정리에서 출력을 기다리면 안 된다.
    ///
    /// #741 · #742 — **사용자가 닫으면 ring 을 먼저 닫는다** (`SessionCore.CloseCause.user`).
    /// 그때는 producer 가 아직 살아 있을 수 있어서, read thread 가 ring 을 계속 다시 채우는
    /// 동안 "빌 때까지" 루프가 끝나지 않고 UI thread 를 붙잡았다 — Linux 에서 3.7 초, Windows
    /// 에서 producer 가 2 GiB 를 다 쓸 때까지 약 16 초 앱이 멈췄다. ring 을 닫으면 더는 들어오지
    /// 않으므로 루프는 그때 남아 있던 만큼 (ring 하나) 만 돌고 끝난다. 폭포를 다 보낸 뒤
    /// `Ctrl+Shift+W` 로 측정을 끝내는 회차는 남은 것을 그대로 다 파싱한다 (`tool/stress/README.md`).
    fn finishStressOutput(tab: *Tab, cause: SessionCore.CloseCause) void {
        if (!instance_context.isStress()) return;
        if (cause == .user) tab.output_ring.close();
        // drainOutputChunk 는 ring 이 비면 false 라 그 자체가 종료 조건이다.
        //
        // `.pty_exited` 는 ring 을 닫지 않는다 — 자식이 끝난 순간 PTY 에 남은 마지막 출력을
        // read thread 가 마저 넣어야 해서다. #744 이후 측정 역할의 그 닫기는 셸 종료와 **출력
        // EOF 가 둘 다** 온 뒤에만 오므로 (`onStressEnd`) read thread 는 이미 끝났고, 이 루프는
        // ring 에 남은 것만 돈다. 그 전에는 셸이 배경으로 띄운 producer 가 계속 쓰는 동안 여기서
        // 멈췄다.
        while (tab.drainOutputChunk() > 0) {}
    }

    /// #483 — 이 탭이 화면에서 사라졌다. 스냅숏 메모리를 돌려주고 `.empty` 로 되돌린다.
    /// ghostty 의 pin 은 추적 pin 이 아니라 (render.zig: "NOT a tracked pin") 터미널과
    /// 무관하게 언제든 버릴 수 있다. 다음 `update` 가 전체를 다시 만든다.
    pub fn releaseRenderState(tab: *Tab, alloc: std.mem.Allocator) void {
        tab.render_state.deinit(alloc);
        tab.render_state = .empty;
    }

    pub fn queueWrite(tab: *Tab, data: []const u8) void {
        tab.write_queue.push(data);
    }

    /// #266 — ghostty-vt `Effects.write_pty`. 질의 응답 (DA1 / DSR / DECRQM
    /// 등) 을 PTY 로 송신. stream 파싱은 main thread 의 drainOutput 에서
    /// 일어나므로 blocking 가능한 backend.write 직접 호출 대신 키 입력과 같은
    /// write_queue 경로로 (순서 보존 + push 가 복사라 data lifetime 무관).
    ///
    /// #550 — 인자가 `[:0]const u8` 이었다가 upstream 이 `[]const u8` 로 바꿨다.
    /// 본문이 널 종단을 쓰지 않고 `queueWrite` 도 평범한 slice 를 받으므로 타입만
    /// 넓히면 되고 동작은 그대로다.
    fn vtWritePty(handler: *ghostty.TerminalStream.Handler, data: []const u8) void {
        const tab: *Tab = @alignCast(@fieldParentPtr("terminal", handler.terminal));
        tab.queueWrite(data);
    }

    /// #266 — ghostty-vt `Effects.device_attributes`. DA1/DA2/DA3 응답 값.
    /// lib 기본값 (DA1: vt220 conformance + ansi_color = `\x1b[?62;22c`) 그대로.
    fn vtDeviceAttributes(handler: *ghostty.TerminalStream.Handler) VtAttributes {
        _ = handler;
        return .{};
    }

    /// #266 2단계 — ghostty-vt `Effects.xtversion`. XTVERSION (`\e[>0q`) 응답
    /// 문자열. 연결 안 하면 "libghostty" 로 보고돼 터미널 식별이 어긋난다.
    fn vtXtversion(handler: *ghostty.TerminalStream.Handler) []const u8 {
        _ = handler;
        return "tildaz " ++ @import("build_options").version;
    }

    /// #266 2단계 — ghostty-vt `Effects.color_scheme`. color scheme DSR
    /// (`\e[?996n`) 응답 → `\e[?997;1n` (dark) / `\e[?997;2n` (light).
    /// theme 상수가 아니라 terminal 의 *현재* 배경색 (OSC 11 로 런타임 변경
    /// 가능) 으로 판별 — 기준은 COLORFGBG 와 동일 (`themes.isDarkRgb`).
    fn vtColorScheme(handler: *ghostty.TerminalStream.Handler) ?ghostty.device_status.ColorScheme {
        const bg = handler.terminal.colors.background.get() orelse return null;
        return if (themes.isDarkRgb(bg.r, bg.g, bg.b)) .dark else .light;
    }

    /// #269 — Linux · macOS effects stream 의 OSC 0/2 알림. ghostty-vt 가
    /// `Terminal.setTitle` 을 먼저 끝낸 뒤 호출하므로 공통 동기화 함수에서 새
    /// 상태를 읽는다. Windows 는 이 effect 를 걸지 않은 stream 이라 (아래 #266)
    /// drainOutput 직후 같은 함수를 호출한다.
    fn vtTitleChanged(handler: *ghostty.TerminalStream.Handler) void {
        const tab: *Tab = @alignCast(@fieldParentPtr("terminal", handler.terminal));
        tab.syncTerminalTitle();
    }

    /// #266 — ghostty-vt `Effects.clipboard_write`. OSC 52 복사 (그리고 같은 effect 로 오는
    /// OSC 1337 Copy · kitty clipboard OSC 5522 쓰기) 의 글자를 host 클립보드로 넘긴다.
    ///
    /// - 쓰기만 받는다. 읽기 (`?`) 는 `clipboard_read` 를 걸지 않아 lib 이 무시한다 —
    ///   Alacritty 의 기본값 `OnlyCopy` 와 같다.
    /// - lib 이 base64 를 풀어 준다. 빈 내용 (클립보드 지우기) 과 글자가 아닌 표현만 온
    ///   요청은 받지 않는다.
    /// - 요청과 그 내용은 이 호출 동안만 유효하다. host 의 복사 함수는 동기로 복사하고
    ///   끝나므로 (`tab_actions.Host.clipboard_copy`) 우리 사본은 여기서 바로 푼다.
    fn vtClipboardWrite(handler: *ghostty.TerminalStream.Handler, req: ghostty.clipboard.Write) void {
        const tab: *Tab = @alignCast(@fieldParentPtr("terminal", handler.terminal));
        const notify = tab.clipboard_write_fn orelse return req.reply(.unsupported);
        const text = clipboardWriteText(req.contents) orelse return req.reply(.unsupported);
        const alloc = handler.terminal.gpa();
        // host 의 복사 함수가 `[:0]` 을 받는다 (Windows 클립보드 API 가 널 종단을 요구).
        const owned = alloc.dupeSentinel(u8, text, 0) catch return req.reply(.io_error);
        defer alloc.free(owned);
        notify(tab.clipboard_write_userdata, clipboardTarget(req.location), owned);
        req.reply(.{ .success = .{} });
    }

    /// ghostty-vt 가 module root (`lib_vt.zig`) 에 `device_attributes.Attributes`
    /// 를 export 하지 않아, Effects 콜백 필드의 함수 반환 타입에서 comptime 으로
    /// 얻는다.
    const VtAttributes = @typeInfo(
        @typeInfo(
            @typeInfo(
                @FieldType(ghostty.TerminalStream.Handler.Effects, "device_attributes"),
            ).optional.child,
        ).pointer.child,
    ).@"fn".return_type.?;

    /// Ctrl+C 같은 interrupt char 의 즉시 송신 path. write_queue 의 pending
    /// (paste data 등) 모두 폐기 + backend.write 직접 호출. 큐 우회라 main
    /// thread 에서 호출 안전 (backend.write 자체는 block 가능하지만 single
    /// byte 라 PTY pipe 에 즉시 들어감).
    pub fn interruptWrite(tab: *Tab, data: []const u8) void {
        tab.write_queue.reset();
        _ = tab.backend.write(data) catch {};
    }

    /// 한 번에 최대 64KiB만 파싱한다. frame 전체 예산과 탭 간 순서는
    /// SessionCore가 관리하고, 이 함수는 한 탭의 원자적인 drain 단위만 담당한다.
    fn drainOutputChunk(tab: *Tab) usize {
        const drain_t0 = perf.now();
        var buf: [65536]u8 = undefined;
        const n = tab.output_ring.pop(&buf);
        if (n == 0) return 0;

        const parse_t0 = perf.now();
        tab.stream.nextSlice(buf[0..n]);
        tab.noteParseRate(n, perf.nsSince(parse_t0));
        // #269 — Windows 는 #266 의 ConPTY 응답 누출을 막기 위해 응답 effect 를
        // 걸지 않는다 (OSC 52 쓰기만 건다). effect 가 없어도 OSC 0/2 는
        // Terminal.title 에 저장되므로 parse 직후 공통 제목 상태만 읽어 동기화한다.
        if (comptime builtin.target.os.tag == .windows) tab.syncTerminalTitle();
        perf.addTimed(&perf.parse, parse_t0);
        perf.addTimedBytes(&perf.drain, drain_t0, @intCast(n));
        // 평소 앱의 hot path에는 측정용 누적 연산도 넣지 않는다.
        if (instance_context.isStress()) {
            tab.stress_drain_chunks += 1;
            tab.stress_drain_bytes += n;
            // #473 — 키 → 에코를 그린 present (`perf.input_echo`). 파서에 **넣은 뒤**라
            // 표식을 본 순간 그 글자는 이미 터미널 상태에 있다.
            perf.noteEchoBytes(buf[0..n]);
        }
        return n;
    }

    /// #892 — 방금 해석한 조각의 속도로 ring 에 쌓을 수 있는 양을 다시 정한다 (`RingBuffer.SIZE` 주석).
    ///
    /// - 작은 조각은 재지 않는다. 시계 눈금 (Windows 100 ns) 에 비해 짧아 속도가 튄다. 그리고 조각이
    ///   작다는 것은 밀린 것이 없다는 뜻이라 제한이 쓰일 일도 없다.
    /// - **느려지면 바로 따라가고, 빨라지면 천천히 올린다.** 출력이 `plain` 에서 이모지로 바뀌는 순간
    ///   넓은 제한이 남아 있으면 그만큼 에코가 늦는다. 거꾸로 늦게 넓히는 쪽은 처리량을 잠깐 덜 얻을 뿐이다.
    fn noteParseRate(tab: *Tab, bytes: usize, elapsed_ns: ?u64) void {
        if (bytes < PARSE_RATE_MIN_BYTES) return;
        const ns = elapsed_ns orelse return;
        if (ns == 0) return;
        const rate = @as(u64, bytes) * std.time.ns_per_s / ns;
        tab.parse_rate = nextParseRate(tab.parse_rate, rate);
        tab.output_ring.setFillLimit(RingBuffer.fillLimitForRate(tab.parse_rate));
    }

    const PARSE_RATE_MIN_BYTES = 16 * 1024;

    fn nextParseRate(prev: u64, sample: u64) u64 {
        if (prev == 0 or sample <= prev) return sample;
        return prev + (sample - prev) / 4;
    }

    fn writeLoop(tab: *Tab) void {
        var buf: [256]u8 = undefined;
        while (true) {
            // #451 — `Io.Event.wait` 은 취소점이라 `Cancelable!void` 다. 이 스레드는
            // 취소를 쓰지 않으므로 (종료는 `closed` flag + `set` 으로 깨운다) 취소점을
            // 만들지 않는 `waitUncancelable` 이 예전 `ResetEvent.wait` 과 같은 자리다.
            tab.write_queue.event.waitUncancelable(tab.write_queue.io);
            tab.write_queue.event.reset();
            while (true) {
                // close 후 pending data 처리 안 함 — 큰 paste 잔여 (수 MB) 가
                // PTY 로 송신될 때 deinit 진행이 늦어지지 않게.
                if (tab.write_queue.isClosed()) break;
                const n = tab.write_queue.pop(&buf);
                if (n == 0) break;
                // #481 — 셸 왕복 구간의 시작. 닫는 자리는 `perf.markOutput` (read thread) 이다.
                // `input_latency` 에서 게이트 · 렌더 · present 를 빼고 남던 몫이 자식 쪽인지를
                // 뺄셈이 아니라 관측으로 가르려고 둔다.
                perf.markPtyWrite();
                _ = tab.backend.write(buf[0..n]) catch break;
            }
            if (tab.write_queue.isClosed()) break;
        }
    }

    /// 새 탭 제목 초기화. **첫 OSC 를 기다리는 동안 제목 자리가 비지 않도록
    /// `Tab N` 을 먼저 써 둔다** (#364). OSC 를 보내는 셸은 곧 자기 제목으로
    /// 교체하고, 안 보내는 셸 (cmd / PowerShell / POSIX `sh` / rc 없는 zsh) 은
    /// 이 값이 그대로 남는다 — 이전 구현은 1 초를 기다린 뒤에야 이걸 썼다.
    fn beginInitialTitle(tab: *Tab, title_id: usize) void {
        tab.default_title_id = title_id;
        tab.pending_title.clear();
        writeDefaultTitle(&tab.title, &tab.title_len, title_id);
        tab.initial_title.begin();
    }

    fn syncTerminalTitle(tab: *Tab) void {
        const terminal_title: ?[]const u8 = if (tab.terminal.getTitle()) |title| title else null;
        queueAutomaticTitle(
            &tab.pending_title,
            tab.title[0..tab.title_len],
            tab.default_title_id,
            terminal_title,
            tab.title_clock.read(),
        );
    }

    fn flushPendingTitle(tab: *Tab) bool {
        return flushAutomaticTitle(
            &tab.initial_title,
            &tab.pending_title,
            &tab.title,
            &tab.title_len,
            tab.title_clock.read(),
        );
    }

    fn onPtyOutput(data: []const u8, userdata: ?*anyopaque) void {
        const tab: *Tab = @ptrCast(@alignCast(userdata.?));
        const t0 = perf.now();
        // #398 — **넣은 양**을 센다. `closed` 면 `push` 가 중간에 그만두는데 예전에는
        // `data.len` 을 그대로 세어서, 실제로는 한 byte 도 안 들어간 것까지 계상됐다.
        //
        // Windows 에서 `readloop bytes - drain bytes` 가 **항상 정확히 16** 이던 것이 이것이다.
        // `Tab.deinit` 이 (deadlock 을 피하려고) `output_ring.close()` 를 먼저 부르고
        // `backend.deinit()` 을 뒤에 하는데, 그 사이에 ConPTY 가 **teardown 시퀀스**
        // `ESC[?1004l` + `ESC[?9001l` (8+8 = 16 byte) 를 보낸다 — 시작 때 보내는 협상
        // preamble `…h` 의 짝이다 (#385). read thread 가 그것을 읽어 push 하지만 이미 closed 라
        // 즉시 반환하고, 카운터만 16 이 올라갔다. ConPTY 가 없는 Linux · macOS 는 0 이었다.
        //
        // 그 16 byte 는 **손실이 아니다** — 창이 닫히는 참의 모드 해제라 파싱할 것이 없다.
        // Linux 의 bash 도 SIGHUP 에 같은 일을 한다 (`ESC[?2004l` 등 28 byte · #741).
        const wrote = tab.output_ring.push(data, tab.output_full_fn, tab.output_full_userdata);
        perf.addTimedBytes(&perf.push, t0, wrote);
        // #745 — 버린 양을 따로 센다. 안 세면 `readloop − drain` 이 손실처럼 보인다.
        if (wrote < data.len) perf.addBytes(&perf.dropped, data.len - wrote);
        // #439 — 유휴 응답 지연의 시작점. 여기부터 present 까지가 *"출력이 화면에 닿는
        // 시간"* 이다. 한 byte 도 안 들어간 경우 (닫히는 중) 는 잴 것이 없다.
        if (wrote > 0) {
            perf.markOutput();
            // #439 — 유휴 host 를 깨운다. **계측과 분리해 둔다** — `perf` 는 진단이라
            // 언제든 빠질 수 있고, 기능 동작이 거기 매달리면 안 된다.
            //
            // 넣은 것이 없으면 (`wrote == 0`) 깨우지 않는다. ring 이 꽉 차 `push` 가
            // 기다리는 중이면 그건 유휴가 아니라 폭포라, host 는 이미 자기 주기로 돌며
            // 드레인하고 있다.
            if (tab.output_wake_fn) |wake| wake(tab.output_wake_userdata);
        }
    }

    fn onPtyExit(userdata: ?*anyopaque) void {
        const tab: *Tab = @ptrCast(@alignCast(userdata.?));
        log.appendLine("tab", "shell exited: title={s}", .{tab.title[0..tab.title_len]});
        if (instance_context.isStress()) return tab.onStressEnd(.shell_exited);
        tab.tab_exit_fn(tab.exit_token, tab.tab_exit_userdata);
    }

    /// #744 — 출력이 끝났다 (read 루프가 EOF 로 끝남). 일반 역할은 쓰지 않는다 — 셸이 끝나면
    /// 바로 닫는다 (Alacritty · ghostty 와 같다).
    fn onPtyEof(userdata: ?*anyopaque) void {
        const tab: *Tab = @ptrCast(@alignCast(userdata.?));
        if (instance_context.isStress()) tab.onStressEnd(.output_ended);
    }

    /// #744 — 측정 역할의 탭은 **셸 종료와 출력 EOF 가 둘 다** 온 뒤에 닫는다 (kitty 기본 ·
    /// Windows Terminal 과 같다). 셸 종료만으로 닫으면, 셸이 배경으로 띄운 producer 가 계속
    /// 쓰는 동안 `finishStressOutput` 이 UI thread 에서 "빌 때까지" 돌아 앱이 멈췄다 (Linux
    /// 12.8 초 · Windows 15 초). 여기서 기다리면 그동안은 평소처럼 프레임마다 드레인하고, 닫을
    /// 때는 read thread 가 이미 끝나 ring 하나만큼만 남는다.
    fn onStressEnd(tab: *Tab, event: enum { shell_exited, output_ended }) void {
        if (tab.stress_end_events.fetchAdd(1, .acq_rel) == 1) {
            tab.tab_exit_fn(tab.exit_token, tab.tab_exit_userdata);
            return;
        }
        // 먼저 온 쪽이다. 셸이 먼저 끝났으면 출력을 쥔 프로세스가 남아 있다는 뜻이라 남겨 둔다 —
        // 측정이 안 끝날 때 이 줄이 원인을 가리킨다. 탭을 닫는 중이면 셸은 우리가 끝낸 것이라
        // 남기지 않는다 — 예전에는 사용자가 닫을 때마다 이 줄이 찍혀 원인을 잘못 가리켰다.
        if (event == .shell_exited and !tab.closing.load(.acquire)) log.appendLine("tab", "stress: shell exited before its output ended — keeping the tab until the output ends (#744)", .{});
    }

    /// stress 하네스 전용 통로 (#371) — `drainFrame` 의 프레임 예산을 거치지 않고
    /// output ring 에서 **한 덩어리**를 소화한다. 소화할 것이 있었으면 true.
    ///
    /// 한 덩어리씩 돌려주는 이유가 있다. "ring 이 빌 때까지" 도는 형태로 두었더니
    /// 우리가 producer 보다 느린 워크로드 (CJK · emoji) 에서 **그 루프가 끝나지 않았다**
    /// — 비우는 동안 read thread 가 계속 채우기 때문이다. 그래서 한 번 호출이 128 MiB
    /// 를 다 먹고 반환해, 하네스가 중간에 구간을 나누거나 시각을 찍을 틈이 없었다.
    /// 언제 멈출지는 하네스가 정해야 한다.
    ///
    /// 프레임 예산 아래의 체감 처리량을 잴 때는 이걸 쓰지 않고
    /// `SessionCore.drainOutputForRender` 를 루프로 부른다 — 그쪽이 `DRAIN_FRAME_BUDGET_NS`
    /// 를 지키는 경로다. 단 **프레임당 1 회로 부르면 앱과 다르다** — 사양 A (#387) 이후
    /// host 는 프레임 사이에도 부른다 (SPEC §13.1).
    pub fn drainChunkForStress(tab: *Tab) bool {
        return tab.drainOutputChunk() > 0;
    }
};

/// 한 탭의 VT 상태를 앱 설정대로 만든다. `Tab.init` 과 stress 하네스 (#371) 가
/// **같은 정의**를 쓰도록 한 곳에 둔다 — 하네스가 이 구성을 베껴 쓰면 한쪽만
/// 바뀌었을 때 앱과 다른 파서 설정을 재게 되고, 그 차이는 숫자에 조용히 섞인다.
///
/// #266 — 클립보드 쓰기 요청에서 넘길 글자를 고른다. 글자 MIME 인 첫 표현이다 (OSC 52 ·
/// OSC 1337 은 `text/plain` 하나만 오고, kitty OSC 5522 는 여럿이 올 수 있다). 빈 요청
/// (지우기) · 글자 표현이 없는 요청 · 빈 글자는 `null` 이다 — host 의 복사 함수는 빈 글자를
/// 받지 않는다.
fn clipboardWriteText(contents: []const ghostty.clipboard.Content) ?[]const u8 {
    for (contents) |c| {
        if (!ghostty.clipboard.isTextMime(c.mime)) continue;
        return if (c.data.len == 0) null else c.data;
    }
    return null;
}

/// #266 — OSC 52 의 대상 글자 (`c` · `s` · `p`) 를 우리 클립보드로 옮긴다. lib 이 `s` 를
/// `.selection`, `p` 를 `.primary`, 나머지를 `.standard` 로 준다. X11 · Wayland 에서 둘 다
/// 가운데 클릭 저장소라 PRIMARY 하나로 모은다 (foot 와 같다). PRIMARY 가 없는 macOS ·
/// Windows 는 host 가 그 요청을 버린다.
fn clipboardTarget(location: ghostty.clipboard.Location) SessionCore.ClipboardTarget {
    return switch (location) {
        .selection, .primary => .primary,
        else => .clipboard,
    };
}

/// #812 — config 의 scrollback 줄 수를 ghostty 의 **byte 한도**로 바꾼다. 결과는 page 의
/// 수 × page 한 장 크기다.
///
/// **왜 줄 수 한도 (`max_scrollback_lines`) 를 쓰지 않나.** ghostty 는 두 한도가 오래된
/// page 를 다르게 치운다.
///
/// - byte 한도 — `PageList.grow` 가 맨 앞 page 를 꺼내 `@memset` 으로 지우고 맨 뒤에서
///   **다시 쓴다** (`grow` 의 `prune:`).
/// - 줄 수 한도 — `Limits.enforce` 가 page 를 지우고 `destroyNodeExt` 가
///   `terminal_mem.decommit` 으로 물리 메모리를 OS 에 돌려준다 (Linux `MADV_DONTNEED`).
///   다음 page 는 4 KiB 마다 페이지 폴트로 다시 받는다.
///
/// #451 이 줄 수 한도로 바꾼 뒤 파서만 돈 `plain` 64 MiB 가 페이지 폴트 4,226 → 657,965 번,
/// 553 → 91 MiB/s 가 됐다 (미니PC Ryzen 7 8845HS). byte 한도로 되돌리면 폴트 16,072 번 ·
/// 284 MiB/s 였다.
///
/// **page 수 = ⌈(줄 수 + 화면 줄 수) / page 당 줄 수⌉ + 1.** `grow` 는 page 를 하나 더 붙이면
/// 한도를 넘을 때만 맨 앞 page 를 다시 쓴다. 그래서 page 는 많아야 이 수만큼이고, 맨 앞을
/// 다시 쓴 직후에도 (마지막 page 에 한 줄) 앞의 page 들이 `줄 수 + 화면 줄 수` 를 덮는다.
/// 즉 scrollback 은 **설정한 줄 수 아래로 내려가지 않고**, 넘는 것은 page 두 장 이내다.
///
/// - page 당 줄 수는 **열 수에 따라 달라진다** (한 줄 = row 머리 + 셀 × 열). 그래서 열이
///   바뀌면 이 값을 다시 넣는다 (`resizeTerminal`).
/// - 묶음 글자가 많아 커진 page (heap page) 는 한 장이 실제 크기만큼 세어진다. 그런 page 가
///   많으면 남는 줄이 설정보다 적어질 수 있다.
pub fn scrollbackByteBudget(cols: u16, rows: u16, max_scroll_lines: usize) usize {
    const page_bytes = ghostty.Page.layout(ghostty.page.std_capacity).total_size;
    // `adjust` 는 열이 너무 많아 page 한 장에 한 줄도 안 들어갈 때만 실패한다. 그때 ghostty
    // (`PageList.initialCapacity`) 도 page 당 한 줄로 떨어진다.
    const rows_per_page: usize = if (ghostty.page.std_capacity.adjust(.{ .cols = cols })) |cap|
        @max(cap.rows, 1)
    else |_|
        1;
    const lines = std.math.add(usize, max_scroll_lines, rows) catch return std.math.maxInt(usize);
    const pages = std.math.divCeil(usize, lines, rows_per_page) catch unreachable;
    return std.math.mul(usize, pages + 1, page_bytes) catch std.math.maxInt(usize);
}

/// 크기를 바꾸고 scrollback byte 한도를 새 열 수로 다시 넣는다 (#812 — `scrollbackByteBudget`).
fn resizeTerminal(term: *ghostty.Terminal, alloc: std.mem.Allocator, cols: u16, rows: u16, max_scroll_lines: usize) void {
    const old_cols = term.cols;
    const old_rows = term.rows;
    // #451 — `Terminal.resize` 가 `Resize` 구조체를 받는다 (cell_size_px 가 추가됐다).
    term.resize(alloc, .{ .cols = cols, .rows = rows }) catch return;
    if (term.cols == old_cols and term.rows == old_rows) return;
    term.setScrollbackMaxBytes(scrollbackByteBudget(cols, rows, max_scroll_lines));
}

pub fn initVtTerminal(
    rt: Runtime,
    alloc: std.mem.Allocator,
    cols: u16,
    rows: u16,
    max_scroll_lines: usize,
    theme: ?*const themes.Theme,
) !ghostty.Terminal {
    // #723 — upstream 이 `DynamicPalette` 의 원본을 공유 기본값 포인터로 바꿨다. 기본값이
    // 아닌 팔레트는 `init` 이 `alloc` 으로 복사본을 만들고, 그 해제는 `Terminal.deinit` 이
    // 같은 `alloc` 으로 한다. `Terminal.init` 은 실패할 때 `opts.colors` 를 풀지 않으므로
    // (screen 만 errdefer 한다) 그 실패에서만 여기서 푼다.
    var term_colors = if (theme) |t| ghostty.Terminal.Colors{
        .foreground = ghostty.color.DynamicRGB.init(t.foreground),
        .background = ghostty.color.DynamicRGB.init(t.background),
        .cursor = .unset,
        .palette = try ghostty.color.DynamicPalette.init(alloc, themes.buildPalette(t.palette)),
    } else ghostty.Terminal.Colors.default;

    // #451 — ghostty main 의 `Terminal.init` 도 `std.Io` 를 첫 인자로 받는다 (upstream 이
    // 같은 0.16 전환을 했다). 우리 `rt.io` 가 그대로 들어간다.
    var term = ghostty.Terminal.init(rt.io, alloc, .{
        .cols = cols,
        .rows = rows,
        // #812 — 한도는 byte 하나로 건다 (`scrollbackByteBudget` 의 주석). 줄 수 한도는 끈다 —
        // 두 한도는 따로 판정되고 (`PageList.Limits`), 줄 수 한도가 걸리면 page 를 버리는 길을 탄다.
        .max_scrollback_lines = null,
        .max_scrollback_bytes = scrollbackByteBudget(cols, rows, max_scroll_lines),
        .colors = term_colors,
    }) catch |err| {
        term_colors.palette.deinit(alloc);
        return err;
    };
    errdefer term.deinit(alloc);

    // Mode 2027 (grapheme cluster) — VS-16 / skin tone modifier (U+1F3FB-FF)
    // / ZWJ 시퀀스 (U+200D) 가 같은 cell 의 grapheme 으로 묶이게. 기본 OFF
    // 라 ❤️ 가 [U+2764, U+FE0F] 두 cell 에 분리되고 cell 폭도 narrow 로
    // 남음. ON 시 base cell 의 `cell.grapheme` 에 extras 가 저장 + VS-16
    // 일 때 cell 자동으로 wide. renderer 는 이 grapheme 을 cluster 로 shape
    // (#134 C3+). macOS session 의 동일 정책 (commit 0e18ab5) 과 cross-platform
    // sync.
    term.modes.set(.grapheme_cluster, true);

    return term;
}

test "#728 — ring 이 차면 기다리기 전에 한 번 알리고, 비면 마저 넣는다" {
    const State = struct {
        ring: RingBuffer = .{ .io = std.testing.io },
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn onFull(userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            _ = self.calls.fetchAdd(1, .acq_rel);
        }

        // 통보가 온 뒤에야 비운다 — 통보 없이 push 가 끝날 길이 없게 한다.
        fn consumer(self: *@This()) void {
            while (self.calls.load(.acquire) == 0) std.Thread.yield() catch {};
            var out: [64]u8 = undefined;
            _ = self.ring.pop(&out);
        }
    };
    const allocator = std.testing.allocator;
    const state = try allocator.create(State);
    defer allocator.destroy(state);
    state.* = .{};

    // 속도를 재기 전의 ring 은 `MIN_FILL` 까지 담는다 (#892).
    const fill = try allocator.alloc(u8, RingBuffer.MIN_FILL);
    defer allocator.free(fill);
    @memset(fill, 'x');
    try std.testing.expectEqual(fill.len, state.ring.push(fill, State.onFull, state));
    try std.testing.expectEqual(@as(u32, 0), state.calls.load(.acquire));

    const thread = try std.Thread.spawn(.{}, State.consumer, .{state});
    try std.testing.expectEqual(@as(usize, 16), state.ring.push("0123456789abcdef", State.onFull, state));
    thread.join();
    // 64 byte 를 비웠으니 16 byte 는 한 번 막힌 뒤 바로 들어간다 — 통보도 한 번이다.
    try std.testing.expectEqual(@as(u32, 1), state.calls.load(.acquire));
}

test "#639 — ring 이 차서 잠든 read thread 를 close 가 깨운다" {
    const State = struct {
        ring: RingBuffer = .{ .io = std.testing.io },
        wrote: usize = std.math.maxInt(usize),

        fn producer(self: *@This()) void {
            self.wrote = self.ring.push("more", null, null);
        }
    };
    const allocator = std.testing.allocator;
    const state = try allocator.create(State);
    defer allocator.destroy(state);
    state.* = .{};

    const fill = try allocator.alloc(u8, RingBuffer.MIN_FILL);
    defer allocator.free(fill);
    @memset(fill, 'x');
    try std.testing.expectEqual(fill.len, state.ring.push(fill, null, null));

    const thread = try std.Thread.spawn(.{}, State.producer, .{state});
    // 잠들기 직전 표시가 켜질 때까지 기다린다. 켜진 뒤 바로 닫아도 순서 주석대로 놓치지 않는다.
    while (!state.ring.producer_waiting.load(.acquire)) std.Thread.yield() catch {};
    state.ring.close();
    thread.join();
    try std.testing.expectEqual(@as(usize, 0), state.wrote);
}

test "#639 — 잠들고 깨우는 동안 byte 를 잃거나 순서가 바뀌지 않는다" {
    const total = 4 * 1024 * 1024;
    const State = struct {
        ring: RingBuffer = .{ .io = std.testing.io },

        fn byteAt(i: usize) u8 {
            return @truncate(i *% 31 +% (i >> 11));
        }

        // ring 보다 훨씬 많이 넣어 수없이 잠들게 한다. 깨우기를 하나라도 놓치면 여기서 멈춘다.
        fn producer(self: *@This()) void {
            var buf: [3000]u8 = undefined;
            var i: usize = 0;
            while (i < total) {
                const n = @min(buf.len, total - i);
                for (buf[0..n], 0..) |*b, k| b.* = byteAt(i + k);
                _ = self.ring.push(buf[0..n], null, null);
                i += n;
            }
        }
    };
    const allocator = std.testing.allocator;
    const state = try allocator.create(State);
    defer allocator.destroy(state);
    state.* = .{};

    const thread = try std.Thread.spawn(.{}, State.producer, .{state});
    var out: [7001]u8 = undefined;
    var got: usize = 0;
    var mismatch: ?usize = null;
    while (got < total) {
        const n = state.ring.pop(&out);
        if (n == 0) {
            std.Thread.yield() catch {};
            continue;
        }
        for (out[0..n], 0..) |b, k| {
            if (mismatch == null and b != State.byteAt(got + k)) mismatch = got + k;
        }
        got += n;
    }
    thread.join();
    try std.testing.expectEqual(@as(?usize, null), mismatch);
    try std.testing.expect(state.ring.isEmpty());
}

test "#892 — 쌓을 수 있는 양은 해석 속도의 3 ms 치이고, 256 KiB 와 ring 크기 사이다" {
    const mib = 1024 * 1024;
    // 200 MB/s 면 3 ms 에 600 kB 다.
    try std.testing.expectEqual(@as(usize, 600_000), RingBuffer.fillLimitForRate(200_000_000));
    // 아래 끝 — #728 의 크기보다 좁아지지 않는다.
    try std.testing.expectEqual(@as(usize, RingBuffer.MIN_FILL), RingBuffer.fillLimitForRate(0));
    try std.testing.expectEqual(@as(usize, RingBuffer.MIN_FILL), RingBuffer.fillLimitForRate(50 * mib));
    // 위 끝 — ring 이 담을 수 있는 양 (head == tail 이 빈 상태라 SIZE - 1).
    try std.testing.expectEqual(@as(usize, RingBuffer.SIZE - 1), RingBuffer.fillLimitForRate(2000 * mib));
    try std.testing.expectEqual(@as(usize, RingBuffer.SIZE - 1), RingBuffer.fillLimitForRate(std.math.maxInt(u64)));
}

test "#892 — 제한을 넘겨 쌓여 있으면 더 넣을 자리가 없다" {
    const S = RingBuffer.SIZE;
    try std.testing.expectEqual(@as(usize, 1000), RingBuffer.freeSpace(0, 0, 1000));
    try std.testing.expectEqual(@as(usize, 400), RingBuffer.freeSpace(600, 0, 1000));
    try std.testing.expectEqual(@as(usize, 0), RingBuffer.freeSpace(1000, 0, 1000));
    // 속도가 내려가 제한이 줄었다 — 이미 쌓인 것은 그대로 두고 더 넣지 않는다.
    try std.testing.expectEqual(@as(usize, 0), RingBuffer.freeSpace(5000, 0, 1000));
    // head 가 끝을 돌아 tail 앞에 있다.
    try std.testing.expectEqual(@as(usize, 1000 - 200), RingBuffer.freeSpace(100, S - 100, 1000));
    // 제한이 ring 보다 커도 ring 이 담는 양 (SIZE - 1) 을 넘지 않는다.
    try std.testing.expectEqual(@as(usize, S - 1), RingBuffer.freeSpace(0, 0, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), RingBuffer.freeSpace(S - 1, 0, std.math.maxInt(usize)));
}

test "#892 — 해석 속도는 느려지면 바로 따라가고, 빨라지면 천천히 오른다" {
    try std.testing.expectEqual(@as(u64, 800), Tab.nextParseRate(0, 800));
    try std.testing.expectEqual(@as(u64, 100), Tab.nextParseRate(800, 100));
    try std.testing.expectEqual(@as(u64, 275), Tab.nextParseRate(100, 800));
    try std.testing.expectEqual(@as(u64, 800), Tab.nextParseRate(800, 800));
}

test "#892 — 제한이 늘면 ring 이 차서 잠든 read thread 가 깨어 마저 넣는다" {
    const State = struct {
        ring: RingBuffer = .{ .io = std.testing.io },
        wrote: usize = 0,

        fn producer(self: *@This()) void {
            self.wrote = self.ring.push("more", null, null);
        }
    };
    const allocator = std.testing.allocator;
    const state = try allocator.create(State);
    defer allocator.destroy(state);
    state.* = .{};

    const fill = try allocator.alloc(u8, RingBuffer.MIN_FILL);
    defer allocator.free(fill);
    @memset(fill, 'x');
    try std.testing.expectEqual(fill.len, state.ring.push(fill, null, null));

    const thread = try std.Thread.spawn(.{}, State.producer, .{state});
    while (!state.ring.producer_waiting.load(.acquire)) std.Thread.yield() catch {};
    // 비우지 않고 제한만 늘린다 — `pop` 이 깨워 주는 길이 없는 경우다.
    state.ring.setFillLimit(RingBuffer.MIN_FILL + 4096);
    thread.join();
    try std.testing.expectEqual(@as(usize, 4), state.wrote);
}

/// 화면 위로 남은 scrollback 줄 수 (primary screen).
fn testHistoryRows(term: *ghostty.Terminal) usize {
    const pages = &term.screens.get(.primary).?.pages;
    return pages.total_rows - pages.rows;
}

/// page 한 장에 들어가는 줄 수 — `scrollbackByteBudget` 과 같은 계산이다.
fn testRowsPerPage(cols: u16) usize {
    return (ghostty.page.std_capacity.adjust(.{ .cols = cols }) catch unreachable).rows;
}

test "#812 — scrollback 은 설정한 줄 수 아래로 내려가지 않고, 넘는 것은 page 두 장 이내다" {
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    const lines = 1000;
    var term = try initVtTerminal(rt, std.testing.allocator, 80, 24, lines, null);
    defer term.deinit(std.testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();

    // 한도를 여러 번 돌 만큼 쏟는다. 매 줄 뒤에 범위를 보면 맨 앞 page 를 다시 쓴 직후
    // (가장 적을 때) 와 다시 쓰기 직전 (가장 많을 때) 이 모두 지나간다.
    var min_seen: usize = std.math.maxInt(usize);
    var max_seen: usize = 0;
    for (0..20 * lines) |i| {
        stream.nextSlice("line\r\n");
        if (i < 2 * lines) continue;
        const h = testHistoryRows(&term);
        min_seen = @min(min_seen, h);
        max_seen = @max(max_seen, h);
    }
    try std.testing.expect(min_seen >= lines);
    try std.testing.expect(max_seen <= lines + 2 * testRowsPerPage(80));
}

test "#812 — 열이 바뀌면 그 열의 page 크기로 한도를 다시 넣는다" {
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    const lines = 1000;
    var term = try initVtTerminal(rt, std.testing.allocator, 80, 24, lines, null);
    defer term.deinit(std.testing.allocator);

    // 넓은 열은 page 당 줄 수가 적다. 한도를 다시 넣지 않으면 80 열의 byte 예산이 그대로라
    // 남는 줄이 설정보다 크게 줄어든다.
    resizeTerminal(&term, std.testing.allocator, 400, 24, lines);
    try std.testing.expect(testRowsPerPage(400) < testRowsPerPage(80));

    var stream = term.vtStream();
    defer stream.deinit();
    var min_seen: usize = std.math.maxInt(usize);
    for (0..20 * lines) |i| {
        stream.nextSlice("line\r\n");
        if (i < 2 * lines) continue;
        min_seen = @min(min_seen, testHistoryRows(&term));
    }
    try std.testing.expect(min_seen >= lines);
}

test "#812 — 줄 수 한도는 걸지 않는다 (page 를 버리는 길을 타지 않게)" {
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    var term = try initVtTerminal(rt, std.testing.allocator, 80, 24, 1000, null);
    defer term.deinit(std.testing.allocator);
    const limits = &term.screens.get(.primary).?.pages.limits;
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), limits.lines.explicit);
    try std.testing.expectEqual(scrollbackByteBudget(80, 24, 1000), limits.bytes.explicit);
}

test "#451 ghostty pin answers DECRQSS and XTGETTCAP with grapheme mode enabled" {
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    var term = try initVtTerminal(rt, std.testing.allocator, 80, 24, 10_000, null);
    defer term.deinit(std.testing.allocator);
    try std.testing.expect(term.modes.get(.grapheme_cluster));

    const Capture = struct {
        var response: [128]u8 = undefined;
        var len: usize = 0;
        var calls: usize = 0;

        fn reset() void {
            len = 0;
            calls = 0;
        }

        // #550 — upstream 이 `Effects.write_pty` 의 인자를 `[:0]const u8` 에서
        // `[]const u8` 로 바꿨다. 여기도 길이만 쓰므로 타입만 맞춘다.
        fn writePty(_: *ghostty.TerminalStream.Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            len = data.len;
            calls += 1;
        }

        fn expect(expected: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 1), calls);
            try std.testing.expectEqualStrings(expected, response[0..len]);
            reset();
        }
    };
    Capture.reset();

    // 실제 Tab.init과 같은 effects stream이다. 여기서 응답이 나와야 Tab의
    // `vtWritePty`가 받은 바이트를 PTY write queue로 보낼 수 있다.
    var handler = term.vtHandler();
    handler.effects.write_pty = &Capture.writePty;
    var stream: ghostty.TerminalStream = .init(.{
        .handler = handler,
        .allocator = std.testing.allocator,
    });
    defer stream.deinit();

    stream.nextSlice("\x1b[1m\x1bP$qm\x1b\\");
    try Capture.expect("\x1bP1$r0;1m\x1b\\");

    // XTGETTCAP `Co` (hex 43 6F) → 256 (hex 32 35 36).
    stream.nextSlice("\x1bP+q436F\x1b\\");
    try Capture.expect("\x1bP1+r436F=323536\x1b\\");
}

test "#266 — OSC 52 쓰기는 대상과 글자를 넘기고, 읽기는 아무것도 안 한다" {
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    var term = try initVtTerminal(rt, std.testing.allocator, 80, 24, 10_000, null);
    defer term.deinit(std.testing.allocator);

    const Capture = struct {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        var has_text = false;
        var target: SessionCore.ClipboardTarget = .clipboard;
        var calls: usize = 0;
        var pty_writes: usize = 0;

        fn reset() void {
            len = 0;
            has_text = false;
            calls = 0;
            pty_writes = 0;
        }

        // `Tab.vtClipboardWrite` 와 같은 판정을 쓴다 (탭은 PTY 가 있어야 만들 수 있다).
        fn clip(_: *ghostty.TerminalStream.Handler, req: ghostty.clipboard.Write) void {
            calls += 1;
            target = clipboardTarget(req.location);
            if (clipboardWriteText(req.contents)) |t| {
                @memcpy(text[0..t.len], t);
                len = t.len;
                has_text = true;
            }
            req.reply(.{ .success = .{} });
        }

        fn writePty(_: *ghostty.TerminalStream.Handler, _: []const u8) void {
            pty_writes += 1;
        }

        fn expectText(expected: []const u8, expected_target: SessionCore.ClipboardTarget) !void {
            try std.testing.expectEqual(@as(usize, 1), calls);
            try std.testing.expect(has_text);
            try std.testing.expectEqualStrings(expected, text[0..len]);
            try std.testing.expectEqual(expected_target, target);
            try std.testing.expectEqual(@as(usize, 0), pty_writes);
            reset();
        }
    };
    Capture.reset();

    var handler = term.vtHandler();
    handler.effects.clipboard_write = &Capture.clip;
    // 읽기 요청이 응답을 쓰지 않는지 보려고 연결한다 (`clipboard_read` 는 안 건다).
    handler.effects.write_pty = &Capture.writePty;
    var stream: ghostty.TerminalStream = .init(.{
        .handler = handler,
        .allocator = std.testing.allocator,
    });
    defer stream.deinit();

    stream.nextSlice("\x1b]52;c;aGk=\x07");
    try Capture.expectText("hi", .clipboard);
    // ST 종결자 · 여러 바이트 글자 (`한글`).
    stream.nextSlice("\x1b]52;c;7ZWc6riA\x1b\\");
    try Capture.expectText("한글", .clipboard);
    stream.nextSlice("\x1b]52;p;aGk=\x07");
    try Capture.expectText("hi", .primary);
    stream.nextSlice("\x1b]52;s;aGk=\x07");
    try Capture.expectText("hi", .primary);

    // 빈 payload 는 지우기 요청이다 — 콜백은 오지만 넘길 글자가 없다.
    stream.nextSlice("\x1b]52;c;\x07");
    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expect(!Capture.has_text);
    Capture.reset();

    // 읽기 (`?`) — `clipboard_read` 가 없으니 쓰기 콜백도 응답도 없다. (잘못된 base64 를
    // lib 이 버리는 것은 lib 의 동작이고 `warn` 로그를 남겨 테스트 출력이 실패처럼 보여서
    // 여기서 재지 않는다.)
    stream.nextSlice("\x1b]52;c;?\x07");
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);
    try std.testing.expectEqual(@as(usize, 0), Capture.pty_writes);
}

test "#723 — reflow 없이 줄여 wide char 꼬리가 잘려도 ICH · EL1 이 죽지 않는다" {
    // upstream e6db5b63 의 재현이다. DECAWM 을 끈 primary (와 alt screen) 는 reflow 없이
    // 줄인다. 그때 꼬리가 잘린 wide char 의 머리가 새 마지막 열에 남아, 머리와 다음 칸을
    // 짝짓는 동작 (ICH · EL1) 이 행 끝을 넘었다 — 옛 pin 의 Debug 에서는 panic 이다.
    const rt = Runtime{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
    const alloc = std.testing.allocator;
    var term = try initVtTerminal(rt, alloc, 3, 1, 100, null);
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("\x1b[?7la一");
    try term.resize(alloc, .{ .cols = 2, .rows = 1 });
    // 잘린 머리는 지워져야 한다.
    try std.testing.expect(term.screens.active.pages.getCell(.{ .active = .{ .x = 1 } }).?.cell.isEmpty());
    stream.nextSlice("\x1b[1;2H\x1b[@\x1b[1;2H\x1b[1K");
}

test "#266 — 클립보드 쓰기는 글자 MIME 의 첫 표현을 고른다" {
    const C = ghostty.clipboard.Content;
    try std.testing.expectEqual(@as(?[]const u8, null), clipboardWriteText(&.{}));
    try std.testing.expectEqual(@as(?[]const u8, null), clipboardWriteText(&[_]C{.{ .mime = "image/png", .data = "x" }}));
    try std.testing.expectEqual(@as(?[]const u8, null), clipboardWriteText(&[_]C{.{ .mime = "text/plain", .data = "" }}));
    try std.testing.expectEqualStrings("b", clipboardWriteText(&[_]C{
        .{ .mime = "image/png", .data = "a" },
        .{ .mime = "text/plain;charset=utf-8", .data = "b" },
        .{ .mime = "text/plain", .data = "c" },
    }).?);
}

/// 고정 크기 탭 제목 버퍼에 유효한 UTF-8 prefix 만 복사한다. byte 한도에서
/// 다중 바이트 codepoint 가 잘리거나 OSC payload 에 잘못된 byte 가 있으면 마지막
/// 유효 경계까지만 사용해 renderer 에 invalid UTF-8 을 넘기지 않는다.
fn copyValidUtf8Title(dest: []u8, source: []const u8) usize {
    var len = @min(dest.len, source.len);
    while (len > 0 and !std.unicode.utf8ValidateSlice(source[0..len])) : (len -= 1) {}
    @memcpy(dest[0..len], source[0..len]);
    return len;
}

fn writeDefaultTitle(dest: []u8, len: *usize, title_id: usize) void {
    const result = std.mem.print(dest, "Tab {d}", .{title_id}) catch "Tab";
    len.* = result.len;
}

/// OSC 0/2 제목 정책의 단일 진입점. OSC 빈 payload (ghostty
/// `getTitle() == null`) 는 최초 `Tab N` 으로 복귀한다.
fn applyAutomaticTitle(
    dest: []u8,
    len: *usize,
    default_title_id: usize,
    automatic_title: ?[]const u8,
) void {
    if (automatic_title) |title| {
        if (title.len > 0) {
            len.* = copyValidUtf8Title(dest, title);
            return;
        }
    }
    writeDefaultTitle(dest, len, default_title_id);
}

/// OSC title을 공통 pending 상태에 넣는다. 빈 OSC payload (ghostty
/// `getTitle() == null`) 의 후보는 `Tab N` 이고, 그 값은 탭 생성 시점부터 이미
/// 표시돼 있으므로 (#364) `PendingTitle.queue` 가 "표시 제목과 같다" 로 폐기한다
/// — 별도의 초기 상태 분기가 필요 없다.
fn queueAutomaticTitle(
    pending: *PendingTitle,
    displayed: []const u8,
    default_title_id: usize,
    automatic_title: ?[]const u8,
    now_ns: u64,
) void {
    var candidate: [64]u8 = undefined;
    var candidate_len: usize = 0;
    applyAutomaticTitle(
        &candidate,
        &candidate_len,
        default_title_id,
        automatic_title,
    );
    pending.queue(displayed, candidate[0..candidate_len], now_ns);
}

/// **첫 제목은 debounce 없이 즉시 반영한다** (#364). 화면에는 탭 생성 시점부터
/// `Tab N` 이 있고 아직 화면에서 밀어낼 중간 제목이 없으므로, 150ms 를 기다리면
/// 지연만 생긴다. 두 번째 제목부터는 평소대로 trailing-edge debounce 를 탄다.
///
/// 전제 — 셸이 시작 직후 서로 다른 제목을 150ms 안에 두 번 이상 보내지 않는다.
/// Linux · Windows 실측에서 5개 셸 계열 (bash `/etc/bash.bashrc` PS1 /
/// zsh + Powerlevel10k / fish 기본 `fish_title` / Git Bash `git-prompt.sh` /
/// WSL Debian `~/.bashrc` PS1) 이 모두 "시작 직후 제목 1회 (구별 1)" 였다:
///   - https://github.com/ensky0/tildaz/issues/364#issuecomment-5151754093 (Linux)
///   - https://github.com/ensky0/tildaz/issues/364#issuecomment-5151857026 (Windows)
///
/// 이 전제를 깨는 두 경우를 알고 있다.
///   1. **macOS 는 미측정.** login shell (`-l`, #282 D5) 이라 rc 를 더 읽는다.
///   2. **Windows 시스템 conhost 경로** (kernel32 `CreatePseudoConsole`) 는
///      conhost 가 exe 경로를 첫 제목으로 보낸다 (`cmd` →
///      `C:\Windows\SYSTEM32\cmd.exe`). tildaz 는 번들 런타임만 쓰고 이
///      fallback 을 없앴으므로 (#339) 현행 코드엔 해당하지 않지만, **되살리면
///      즉시 반영이 exe 경로를 먼저 보여주므로 여기를 재검토해야 한다.**
fn flushAutomaticTitle(
    initial: *InitialTitleState,
    pending: *PendingTitle,
    dest: []u8,
    dest_len: *usize,
    now_ns: u64,
) bool {
    if (!pending.active) return false;
    const changed = pending.flush(dest, dest_len, now_ns, initial.waiting);
    if (!pending.active) initial.clear();
    return changed;
}

/// 탭 동시 존재 한도. 사용자 의도된 작업 흐름 + 탭바 가독성 + renderer
/// instance buffer 한도 균형. 도달 시 새 탭 단축키 / `+` 클릭 거부 + dialog
/// 안내 (cross-platform 동등).
pub const MAX_TABS: usize = 32;

const VisiblePaneMask = u16;

comptime {
    if (pane_layout.MAX_PANES_PER_TAB > @bitSizeOf(VisiblePaneMask))
        @compileError("VisiblePaneMask cannot represent every pane slot");
}

const VisibleDrainStep = union(enum) {
    pane: pane_layout.PaneId,
    hidden,
};

/// [#574](https://github.com/ensky0/tildaz/issues/574) — 활성 `TabGroup`의 pane을 한 번씩
/// 처리하는 논리 라운드. 4 ms `drainFrame` 호출이 라운드 중간에서 끝나도 `pending`과 다음
/// 위치를 보존하므로 다음 호출이 활성 pane부터 다시 시작하지 않는다.
const VisibleDrainRound = struct {
    const Phase = enum { visible, hidden };

    members: VisiblePaneMask = 0,
    pending: VisiblePaneMask = 0,
    next_index: usize = 0,
    phase: Phase = .visible,
    round_did_work: bool = false,
    /// 포커스만 바뀌었고 새 활성 pane이 이번 라운드 몫을 이미 썼을 때의 1회 우선권.
    /// `pending`은 그대로 두므로 사용자 동작이 남은 pane의 라운드를 폐기하지 않는다.
    focus_priority: ?pane_layout.PaneId = null,

    fn paneBit(id: pane_layout.PaneId) VisiblePaneMask {
        std.debug.assert(id < pane_layout.MAX_PANES_PER_TAB);
        return @as(VisiblePaneMask, 1) << @intCast(id);
    }

    fn reset(round: *VisibleDrainRound, members: VisiblePaneMask, active: pane_layout.PaneId) void {
        round.* = .{
            .members = members,
            .pending = members,
            .next_index = @intCast(active),
        };
    }

    fn ensure(round: *VisibleDrainRound, members: VisiblePaneMask, active: pane_layout.PaneId) void {
        if (round.members != members) round.reset(members, active);
    }

    /// 새 활성 pane을 남은 라운드 안에서 먼저 처리한다. 아직 `pending`이면 순서만 당기고,
    /// 이미 처리했으면 정확히 한 번의 우선권만 더한다.
    fn prioritize(round: *VisibleDrainRound, members: VisiblePaneMask, active: pane_layout.PaneId) void {
        round.ensure(members, active);
        if (round.pending & paneBit(active) != 0) {
            round.next_index = @intCast(active);
            round.focus_priority = null;
        } else {
            round.focus_priority = active;
        }
    }

    fn next(round: *VisibleDrainRound, members: VisiblePaneMask, active: pane_layout.PaneId) VisibleDrainStep {
        round.ensure(members, active);

        if (round.focus_priority) |id| {
            round.focus_priority = null;
            if (members & paneBit(id) != 0) return .{ .pane = id };
        }

        if (round.phase == .visible) {
            var scanned: usize = 0;
            while (scanned < pane_layout.MAX_PANES_PER_TAB) : (scanned += 1) {
                const i = (round.next_index + scanned) % pane_layout.MAX_PANES_PER_TAB;
                const id: pane_layout.PaneId = @intCast(i);
                const bit = paneBit(id);
                if (round.pending & bit == 0) continue;
                round.pending &= ~bit;
                round.next_index = (i + 1) % pane_layout.MAX_PANES_PER_TAB;
                return .{ .pane = id };
            }
            round.phase = .hidden;
        }
        return .hidden;
    }

    /// hidden 단계가 끝나면 라운드를 마치고 그 라운드에 실제 출력이 있었는지를 돌려준다.
    /// pane 단계면 아직 라운드 중이므로 null.
    fn complete(
        round: *VisibleDrainRound,
        step: VisibleDrainStep,
        did_work: bool,
        members: VisiblePaneMask,
        active: pane_layout.PaneId,
    ) ?bool {
        round.round_did_work = round.round_did_work or did_work;
        return switch (step) {
            .pane => null,
            .hidden => finished: {
                const result = round.round_did_work;
                round.reset(members, active);
                break :finished result;
            },
        };
    }
};

/// [#483](https://github.com/ensky0/tildaz/issues/483) 3단계 — 탭바의 탭 하나 = 화면 하나.
/// pane (`Tab`, 터미널 하나) 들을 분할 트리 (`pane_layout.Tree`) 로 배치한다. 지금은 항상
/// leaf 하나다 — 4단계가 `split` 을 부르기 전까지 host 가 보는 동작은 이전의 "탭 = 터미널
/// 하나" 와 같다.
///
/// `Tab` 이름은 그대로 둔다 (확정 설계 "pane = 지금의 Tab"). 이 파일에서 *pane* 이라고 적은
/// 것은 모두 `*Tab` 이다. 탭바 제목은 활성 pane 의 것이다.
pub const TabGroup = struct {
    /// leaf id 가 `panes` 의 index 다. host 가 아니라 이 struct 가 id 를 정한다.
    tree: pane_layout.Tree,
    panes: [pane_layout.MAX_PANES_PER_TAB]?*Tab = @splat(null),
    /// 키보드 · 붙여넣기 · 스크롤이 가는 pane. 탭바 제목도 이 pane 의 것이다.
    active_pane: pane_layout.PaneId = 0,
    /// #483 4c — 최대화된 pane. 있으면 `layout` 은 이 pane 하나가 영역 전체를 쓰고 다른 pane 은 그리지
    /// 않는다 (셸은 계속 돈다). 그 pane 이 닫히거나 pane 이 하나가 되면 풀린다 (`closePane`). 분할 ·
    /// 포커스 이동 · 크기 조절 · 균등은 먼저 푼다 (`unzoom`) — tmux 의 zoom 과 같은 규칙.
    zoomed: ?pane_layout.PaneId = null,
    /// #574 — 4 ms 호출 경계 밖까지 이어지는 활성 그룹 pane 드레인 라운드.
    visible_drain_round: VisibleDrainRound = .{},

    fn initSingle(alloc: std.mem.Allocator, tab: *Tab) !*TabGroup {
        const group = try alloc.create(TabGroup);
        group.* = .{ .tree = pane_layout.Tree.single(0) };
        group.panes[0] = tab;
        return group;
    }

    /// 그룹과 그 안의 pane 전부를 정리한다.
    fn deinit(group: *TabGroup, alloc: std.mem.Allocator) void {
        for (group.panes) |p| if (p) |tab| tab.deinit(alloc);
        alloc.destroy(group);
    }

    pub fn activeTab(group: *const TabGroup) *Tab {
        return group.panes[group.active_pane].?;
    }

    pub fn paneCount(group: *const TabGroup) usize {
        return group.tree.count();
    }

    fn drainMembers(group: *const TabGroup) VisiblePaneMask {
        var members: VisiblePaneMask = 0;
        for (group.panes, 0..) |pane, i| {
            if (pane != null) members |= VisibleDrainRound.paneBit(@intCast(i));
        }
        return members;
    }

    fn resetVisibleDrainRound(group: *TabGroup) void {
        group.visible_drain_round.reset(group.drainMembers(), group.active_pane);
    }

    fn prioritizeActiveDrain(group: *TabGroup) void {
        group.visible_drain_round.prioritize(group.drainMembers(), group.active_pane);
    }

    /// 이 그룹의 pane 배치 — 최대화 중이면 그 pane 하나가 `rect` 전체 (`pane_layout.leafRect`), 아니면
    /// 트리대로. host 와 `SessionCore` 의 모든 격자 · hit-test 가 이 함수를 거친다.
    pub fn layout(group: *const TabGroup, rect: pane_layout.Rect, m: pane_layout.Metrics, buf: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect) []pane_layout.PaneRect {
        if (group.zoomed) |z| {
            buf[0] = pane_layout.leafRect(z, rect, m);
            return buf[0..1];
        }
        return pane_layout.layout(&group.tree, rect, m, buf);
    }

    /// 회색 분할선 목록 — 최대화 중이면 없다.
    pub fn separators(group: *const TabGroup, rect: pane_layout.Rect, m: pane_layout.Metrics, buf: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator) []pane_layout.Separator {
        if (group.zoomed != null) return buf[0..0];
        return pane_layout.separators(&group.tree, rect, m, buf);
    }

    /// 최대화를 푼다. 풀 것이 있었으면 true — 호출처가 격자를 다시 맞춘다.
    fn unzoom(group: *TabGroup) bool {
        if (group.zoomed == null) return false;
        group.zoomed = null;
        return true;
    }

    /// `tab` 이 이 그룹의 pane 이면 그 id.
    /// 종료 알림의 값 (`Tab.exit_token`) 으로 pane 을 찾는다.
    fn paneIdOfExitToken(group: *const TabGroup, token: usize) ?pane_layout.PaneId {
        for (group.panes, 0..) |p, i| {
            if (p) |tab| if (tab.exit_token == token) return @intCast(i);
        }
        return null;
    }

    /// 비어 있는 pane 자리 — 새 pane 의 id. 꽉 찼으면 null (`MAX_PANES_PER_TAB`).
    fn freePaneId(group: *const TabGroup) ?pane_layout.PaneId {
        for (group.panes, 0..) |p, i| {
            if (p == null) return @intCast(i);
        }
        return null;
    }

    /// pane 하나를 닫는다 — 형제가 자리를 이어받고 포커스는 맞닿아 있던 pane 으로
    /// (`pane_layout.Tree.close`). **마지막 pane 은 닫지 않고 false** — 호출처가 그룹(탭)을
    /// 닫는다.
    fn closePane(group: *TabGroup, alloc: std.mem.Allocator, id: pane_layout.PaneId, cause: SessionCore.CloseCause) bool {
        const next = group.tree.close(id) catch return false;
        if (group.panes[id]) |tab| {
            tab.finishStressOutput(cause);
            tab.deinit(alloc);
        }
        group.panes[id] = null;
        if (group.active_pane == id) group.active_pane = next;
        // 최대화된 pane 이 닫혔거나 pane 이 하나만 남으면 최대화는 뜻이 없다.
        if (group.zoomed == id or group.paneCount() < 2) group.zoomed = null;
        group.resetVisibleDrainRound();
        return true;
    }
};

/// `Tab.exit_token` 을 나눠 준다. 0 은 쓰지 않는다 — 측정 하네스가 빈 자리 표시로 쓴다.
var next_exit_token: std.atomic.Value(usize) = .init(1);

pub const SessionCore = struct {
    /// #451 — 탭 생성이 `Io` 를 타므로 (`ghostty.Terminal.init` · `WriteQueue`) 세션이
    /// 들고 있다가 `Tab.init` 에 넘긴다. host 의 `run(rt, …)` 에서 내려온 값이다.
    rt: Runtime,
    allocator: std.mem.Allocator,
    shell_command: terminal.ShellCommand,
    max_scroll_lines: usize,
    theme: ?*const themes.Theme,
    /// 자식 셸에 inject 할 환경변수 (TERM / LANG / SHELL 등). 모든 탭이 같은
    /// 값. lifetime 은 호출자 책임 (process lifetime static 권장).
    extra_env: ?[]const terminal.ExtraEnv,
    tab_exit_fn: TabExitNotify,
    tab_exit_userdata: ?*anyopaque,
    /// #439 — host 깨우기. `setOutputWake` 로 넣는다 (`init` 인자가 아니다 — Windows 의
    /// `HWND` 와 macOS 의 `CFRunLoopSource` 는 세션보다 **뒤에** 준비된다).
    output_wake_fn: ?OutputWakeNotify = null,
    output_wake_userdata: ?*anyopaque = null,
    /// #728 — ring 이 찼다는 host 통보. `setOutputFull` 로 넣는다 (`Tab.output_full_fn` 주석).
    output_full_fn: ?OutputWakeNotify = null,
    output_full_userdata: ?*anyopaque = null,
    /// #266 — OSC 52 복사를 host 클립보드로. `setClipboardWrite` 로 넣는다.
    clipboard_write_fn: ?ClipboardWriteNotify = null,
    clipboard_write_userdata: ?*anyopaque = null,
    /// #483 3단계 — 탭바의 탭 (화면) 목록. 각 탭은 pane (`Tab`) 들의 그룹이다.
    tabs: std.ArrayList(*TabGroup) = .empty,
    active_tab: usize = 0,
    /// 보이지 않는 (활성 그룹 밖의) pane drain 의 다음 시작 위치 — 그 pane 들을 화면 순서로
    /// 편 flat index. 탭 close/reorder 뒤에는 drain 시점에 현재 개수로 정규화하므로 별도
    /// 보정이 필요 없다.
    inactive_drain_cursor: usize = 0,
    next_tab_id: usize = 1,

    /// 드레인 **한 번**이 UI thread 를 점유할 수 있는 공통 상한 = **최악 입력 지연 예산**
    /// (사양은 SPEC §13, #387). 처리량 상한이 아니다 — 얼마나 자주 드레인하는지는 host 가
    /// 정한다. 활성/비활성 탭이 이 예산을 함께 쓰므로 탭 수가 늘어도 총 점유는 그대로다.
    ///
    /// **4 ms 인 이유** (#387, 2026-08-05 결정). 세 platform 실측이 8 → 4 ms 에서 처리량
    /// 손실 없이 점유만 줄었다: Windows ② 60 Hz 는 처리량 유지(−4.1~+1.8 %)에 프레임 tick
    /// 점유 9.7 → 5.8 ms, Windows ① 120 Hz 는 tick fps 103 → 120, macOS 60 Hz 는 fps
    /// 56.7 → 60.0 · 처리량 +3.3 %, macOS 120 Hz 는 fps ×2.4, Linux 120 Hz 는 fps ×1.82.
    /// **하한은 4 ms 다** — macOS 120 Hz 의 3 ms 에서 duty 포화가 깨져 처리량이 23 % 떨어졌다.
    ///
    /// 이 값이 처리량과 무관해진 것은 사양 A (프레임 사이에도 드레인) 덕이다. 사양 A 가
    /// 꺼진 구조에서는 예산이 곧 처리량이라 (실측: 8 → 4 ms 에서 처리량 ×0.50) 값을 줄일
    /// 수 없었다.
    ///
    /// stress 하네스 (#371) 가 이 값을 읽어 예산 초과 프레임을 센다 — 하네스가 숫자를
    /// 따로 적어 두면 여기만 바뀌었을 때 조용히 다른 기준으로 판정한다.
    pub const DRAIN_FRAME_BUDGET_NS: u64 = 4 * std.time.ns_per_ms;

    const DrainFrameResult = struct {
        active_output: bool = false,
        active_output_pending: bool = false,
        title_changed: bool = false,
        /// #646 — 검색이 한 걸음 나아갔다. 매치 하이라이트가 달라질 수 있으므로
        /// 출력과 같은 자격의 "화면이 바뀌었다" 신호다.
        search_progressed: bool = false,
    };

    pub const TabExitNotify = *const fn (usize, ?*anyopaque) void;
    /// #439 — "PTY 출력이 ring 에 들어갔다" 는 host 통보. `Tab.output_wake_fn` 주석 참고.
    pub const OutputWakeNotify = *const fn (?*anyopaque) void;
    /// #266 — 프로그램이 쓴 클립보드. `primary` 는 가운데 클릭 저장소 (Linux 만 있다).
    pub const ClipboardTarget = enum { clipboard, primary };
    /// #266 — 글자는 이 호출 동안만 유효하다. host 는 동기로 복사하고 끝낸다.
    pub const ClipboardWriteNotify = *const fn (?*anyopaque, ClipboardTarget, [:0]const u8) void;
    pub const CloseResult = enum {
        none,
        changed,
        closed_last,
    };

    pub fn init(
        rt: Runtime,
        allocator: std.mem.Allocator,
        shell_command: terminal.ShellCommand,
        max_scroll_lines: usize,
        theme: ?*const themes.Theme,
        extra_env: ?[]const terminal.ExtraEnv,
        tab_exit_fn: TabExitNotify,
        tab_exit_userdata: ?*anyopaque,
    ) SessionCore {
        // #728 — 측정 인스턴스는 에코 표식을 환경변수로 바꿀 수 있다 (`perf.loadEchoMarker`).
        if (instance_context.isStress()) perf.loadEchoMarker(rt);
        return .{
            .rt = rt,
            .allocator = allocator,
            .shell_command = shell_command,
            .max_scroll_lines = max_scroll_lines,
            .theme = theme,
            .extra_env = extra_env,
            .tab_exit_fn = tab_exit_fn,
            .tab_exit_userdata = tab_exit_userdata,
        };
    }

    /// #439 — 유휴 깨우기 통보를 배선한다. host 가 자기 깨우기 장치를 만든 **뒤에**
    /// 부른다 (Windows `HWND` · macOS `CFRunLoopSource` 는 세션보다 뒤에 준비된다).
    ///
    /// 이미 만들어진 탭에도 전파한다 — 첫 탭은 보통 이 호출보다 먼저 생기는데, 거기만
    /// 통보가 없으면 *"첫 탭에서만 유휴 응답이 느린"* 조용한 비대칭이 된다.
    pub fn setOutputWake(self: *SessionCore, wake_fn: ?OutputWakeNotify, userdata: ?*anyopaque) void {
        self.output_wake_fn = wake_fn;
        self.output_wake_userdata = userdata;
        for (self.tabs.items) |group| {
            for (group.panes) |p| {
                const tab = p orelse continue;
                tab.output_wake_fn = wake_fn;
                tab.output_wake_userdata = userdata;
            }
        }
    }

    /// #728 — ring 이 찼다는 통보를 배선한다. `setOutputWake` 와 같은 이유로 이미 만들어진
    /// 탭에도 전파한다.
    pub fn setOutputFull(self: *SessionCore, full_fn: ?OutputWakeNotify, userdata: ?*anyopaque) void {
        self.output_full_fn = full_fn;
        self.output_full_userdata = userdata;
        for (self.tabs.items) |group| {
            for (group.panes) |p| {
                const tab = p orelse continue;
                tab.output_full_fn = full_fn;
                tab.output_full_userdata = userdata;
            }
        }
    }

    /// #266 — OSC 52 복사를 받을 host 함수를 배선한다. `setOutputWake` 처럼 이미 있는
    /// 탭에도 퍼뜨린다 — 첫 탭만 복사가 안 되는 비대칭을 막는다.
    pub fn setClipboardWrite(self: *SessionCore, write_fn: ?ClipboardWriteNotify, userdata: ?*anyopaque) void {
        self.clipboard_write_fn = write_fn;
        self.clipboard_write_userdata = userdata;
        for (self.tabs.items) |group| {
            for (group.panes) |p| {
                const tab = p orelse continue;
                tab.clipboard_write_fn = write_fn;
                tab.clipboard_write_userdata = userdata;
            }
        }
    }

    pub fn deinit(self: *SessionCore) void {
        for (self.tabs.items) |group| group.deinit(self.allocator);
        self.tabs.deinit(self.allocator);
    }

    /// 새 탭이 물려받을 시작 디렉토리 (#366). 활성 탭의 셸이 OSC 7 로 알린 위치를
    /// 쓴다. 값이 없거나 (셸이 OSC 7 을 안 보냄 / tmux 안이라 흡수됨 / ssh 원격
    /// 경로라 거부됨) 그리로 들어갈 수 없으면 `null` — 각 backend 가 홈에서 시작한다
    /// ([#265](https://github.com/ensky0/tildaz/issues/265) 의 기존 동작).
    ///
    /// 반환 slice 는 `buf` 안을 가리키므로 호출자의 `buf` 가 살아 있는 동안만 유효하다.
    fn inheritedCwd(self: *SessionCore, buf: []u8) ?[]const u8 {
        // 첫 탭은 물려받을 곳이 없다.
        if (self.tabs.items.len == 0 or self.active_tab >= self.tabs.items.len) return null;
        const tab = self.tabs.items[self.active_tab].activeTab();

        // 경로 표기는 **탭의 셸 기준** — WSL 탭은 host 가 Windows 여도 Linux 경로다.
        const wsl = terminal.isWslShell(self.shell_command);
        const style: pwd_uri.Style = if (builtin.target.os.tag == .windows and !wsl) .windows else .posix;

        // ① 셸이 OSC 7 로 알린 위치. 셸의 논리 경로 (`$PWD`) 라 symlink 를 따라 들어간
        //    사용자의 기대에 맞으므로 ② 보다 우선한다.
        if (tab.terminal.getPwd()) |payload| {
            var host_buf: [local_hostname.max_len]u8 = undefined;
            const hostname = local_hostname.get(&host_buf);
            if (pwd_uri.parse(payload, buf, .{ .hostname = hostname, .style = style })) |path| {
                if (usableDir(self.rt.io, path, wsl)) {
                    log.appendLine("cwd", "new tab cwd={s} (shell reported)", .{path});
                    return path;
                }
                log.appendLine("cwd", "shell-reported cwd unusable: {s}", .{path});
            } else {
                // 다른 머신 (ssh) 이거나 표기가 이 탭의 셸과 안 맞는 경우.
                log.appendLine(
                    "cwd",
                    "shell-reported pwd rejected: payload={s} style={s} hostname={s}",
                    .{ payload, @tagName(style), hostname },
                );
            }
        }

        // ② 셸이 알려주지 않으면 OS 에 직접 묻는다 (Linux · macOS 만 — Windows 는 항상
        //    null 이라 OSC 7 주입에 의존한다). 셸 종류 / rc 구성과 무관하게 동작한다.
        if (process_cwd.ofPid(self.rt.io, tab.backend.childPid(), buf)) |path| {
            if (usableDir(self.rt.io, path, wsl)) {
                log.appendLine("cwd", "new tab cwd={s} (process probe)", .{path});
                return path;
            }
        }

        log.appendLine("cwd", "no inheritable cwd, starting in home", .{});
        return null;
    }

    /// 시작 디렉토리로 실제 쓸 수 있는지. `access` 는 **파일도 통과시켜** spawn 이
    /// `ENOTDIR` 로 실패하므로 디렉토리로 열어 본다.
    ///
    /// WSL 탭만 예외로 확인 없이 통과시킨다 — 보고된 Linux 경로를 Windows 쪽에서 확인할
    /// 방법이 없어서 `wsl --cd` 에 위임한다. 그 경로가 없으면 wsl 이 에러 한 줄을 찍고
    /// 셸은 정상적으로 뜬다 (Windows 실기 확인, #366).
    fn usableDir(io: std.Io, path: []const u8, wsl: bool) bool {
        if (builtin.target.os.tag == .windows and wsl) return true;
        // #451 — `fs.openDirAbsolute` ➡️ `std.Io.Dir.openDirAbsolute` · `close(io)`.
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
        dir.close(io);
        return true;
    }

    pub fn createTab(self: *SessionCore, cols: u16, rows: u16) !void {
        const tab = try self.spawnTab(cols, rows, self.next_tab_id);
        errdefer tab.deinit(self.allocator);
        // #696 — 번호는 새 **탭**만 올린다. 분할은 갈라지는 pane 의 번호를 물려받는다.
        self.next_tab_id += 1;
        // #483 3단계 — 새 탭은 pane 하나짜리 그룹이다.
        const group = try TabGroup.initSingle(self.allocator, tab);
        errdefer self.allocator.destroy(group);
        try self.tabs.append(self.allocator, group);
        self.active_tab = self.tabs.items.len - 1;
        self.finishActiveGroupChange();
    }

    /// 터미널 하나 (pane) 를 만들어 셸을 띄운다 — 탭 (`createTab`) 과 분할 (`splitActive`) 의
    /// 공통 부분. 어느 그룹에도 넣지 않는다 — 호출처가 넣고, 넣지 못하면 `deinit` 한다.
    ///
    /// `title_id` 는 기본 제목 `Tab N` 의 N 이다. 호출처가 정한다 — 탭은 새 번호, 분할한
    /// pane 은 자기 탭의 번호다 (#696). 예전에는 여기서 카운터를 올려 분할할 때마다 번호가
    /// 하나씩 소비됐고, 탭바가 활성 pane 의 제목을 보여서 `Tab 2` 가 `Tab 3` 으로 바뀌었다.
    fn spawnTab(self: *SessionCore, cols: u16, rows: u16, title_id: usize) !*Tab {
        var cwd_buf: [pwd_uri.max_path_len]u8 = undefined;
        const cwd = self.inheritedCwd(&cwd_buf);

        const tab = try Tab.init(
            self.rt,
            self.allocator,
            cols,
            rows,
            self.shell_command,
            self.max_scroll_lines,
            self.theme,
            self.extra_env,
            cwd,
            self.tab_exit_fn,
            self.tab_exit_userdata,
        );
        errdefer tab.deinit(self.allocator);

        tab.beginInitialTitle(title_id);
        // #439 — read thread 가 돌기 **전에** 배선한다. 이 뒤에 대입하면 첫 바이트가
        // 통보 없이 지나갈 수 있다.
        tab.output_wake_fn = self.output_wake_fn;
        tab.output_wake_userdata = self.output_wake_userdata;
        tab.output_full_fn = self.output_full_fn;
        tab.output_full_userdata = self.output_full_userdata;
        tab.clipboard_write_fn = self.clipboard_write_fn;
        tab.clipboard_write_userdata = self.clipboard_write_userdata;
        try tab.backend.startReadThread(Tab.onPtyOutput, Tab.onPtyExit, Tab.onPtyEof, tab);
        return tab;
    }

    /// #741 — 탭 · pane 을 닫는 이유. 측정 인스턴스가 남은 출력을 마저 파싱하는 방법이
    /// 갈린다 (`Tab.finishStressOutput` 주석).
    pub const CloseCause = enum {
        /// 사용자가 닫았다 — 단축키 · 탭바 `×` · `⋯` 메뉴.
        user,
        /// 셸 (측정에서는 producer) 이 끝났다 — `tab_exit_fn` → `closeTabByExitToken`.
        pty_exited,
    };

    /// 사용자가 탭을 닫는다 (`CloseCause.user`).
    pub fn closeTab(self: *SessionCore, index: usize) CloseResult {
        return self.closeTabFor(index, .user);
    }

    fn closeTabFor(self: *SessionCore, index: usize, cause: CloseCause) CloseResult {
        if (index >= self.tabs.items.len) return .none;

        const remaining_len = self.tabs.items.len - 1;
        const next_active = nextActiveIndexAfterClose(self.active_tab, index, remaining_len);
        const group = self.tabs.orderedRemove(index);
        // #397 — 그룹 전체를 닫는 기존 측정 종료 보장. 실제 drain 로직은 #572 에서
        // closePane 과 공유하도록 Tab.finishStressOutput 으로 모았다.
        for (group.panes) |p| if (p) |tab| tab.finishStressOutput(cause);
        defer group.deinit(self.allocator);

        if (next_active) |active| {
            self.active_tab = active;
            self.finishActiveGroupChange();
            return .changed;
        }
        self.active_tab = 0;
        return .closed_last;
    }

    /// pane 의 PTY 가 끝났을 때 (`tab_exit_fn`) — 그 pane 을 찾아 닫는다. #483 3단계 — 그룹에
    /// pane 이 둘 이상이면 그 pane 만 (형제가 자리를 이어받음), 하나면 그룹(탭) 을 닫는다.
    /// 확정 설계 §② 의 "pane 이 여럿이면 활성 pane, 마지막 하나면 탭" 과 같은 규칙이다.
    ///
    /// `token` 은 그 pane 의 `exit_token` 이다. 이미 닫힌 pane 의 값이면 아무 일도 없다 (#877).
    pub fn closeTabByExitToken(self: *SessionCore, token: usize) CloseResult {
        for (self.tabs.items, 0..) |group, i| {
            const id = group.paneIdOfExitToken(token) orelse continue;
            if (group.paneCount() > 1 and group.closePane(self.allocator, id, .pty_exited)) return .changed;
            return self.closeTabFor(i, .pty_exited);
        }
        return .none;
    }

    /// #483 4a — 활성 pane 을 `dir` 쪽으로 갈라 새 pane (새 셸) 을 그쪽에 놓고 활성으로
    /// 한다. `rect` 는 탭바를 뺀 터미널 영역, `m` 은 host 의 격자 metrics — 트리가 최소
    /// 크기를 판정하고 (`pane_layout.Tree.split`) 새 pane 의 첫 격자를 정하는 데 쓴다.
    /// 성공하면 그룹의 pane 전부를 새 격자로 맞춘다 (`applyGroupLayout`).
    ///
    /// 거부 — `error.TooSmall` (최소 크기 아래) · `error.TooManyPanes` (`MAX_PANES_PER_TAB`)
    /// · `error.NoActiveTab`. host 가 셋을 다른 문구로 안내한다 (확정 설계 §② "거부 +
    /// 안내"). 셸을 띄우지 못하면 트리를 원복하고 그 오류를 그대로 낸다.
    pub fn splitActive(self: *SessionCore, dir: pane_layout.Direction, rect: pane_layout.Rect, m: pane_layout.Metrics) !void {
        const group = self.activeGroup() orelse return error.NoActiveTab;
        const new_id = group.freePaneId() orelse return error.TooManyPanes;
        _ = group.unzoom();
        group.tree.split(group.active_pane, dir, new_id, rect, m) catch |e| switch (e) {
            error.TooManyPanes, error.TooSmall => |narrow| return narrow,
            // `active_pane` 은 늘 트리에 있고 `new_id` 는 빈 자리다 — 둘 다 불변식 위반.
            error.UnknownPane, error.DuplicatePane => unreachable,
        };
        // `close` 는 형제를 부모 자리에 되돌리므로 갈라지기 전 모양이 된다.
        errdefer _ = group.tree.close(new_id) catch unreachable;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        const lay = group.layout(rect, m, &buf);
        const pr = pane_layout.find(lay, new_id) orelse unreachable;
        // #696 — 새 pane 은 갈라지는 pane 의 번호를 물려받는다 (아직 `active_pane` 이 그 pane).
        const tab = try self.spawnTab(pr.cols, pr.rows, group.activeTab().default_title_id);
        group.panes[new_id] = tab;
        group.active_pane = new_id;
        group.resetVisibleDrainRound();
        self.applyGroupLayout(group, lay);
    }

    /// 활성 pane 을 닫는다 — 그룹에 pane 이 둘 이상이면 그 pane 만 (형제가 자리를 이어받고
    /// 포커스는 맞닿아 있던 pane 으로), 마지막 하나면 탭을 닫는다. `closeTabByExitToken` 의 PTY
    /// 종료 경로와 같은 규칙이라, 셸에 `exit` 를 치는 것과 결과가 같다. 남은 pane 의 격자는
    /// host 가 `applyLayouts` 로 맞춘다 — 창 크기와 metrics 는 host 가 안다.
    ///
    /// #544 — 이것을 부르는 것은 액션 `close_pane` (`Ctrl+Shift+X` / `Shift+Cmd+X`) 뿐이다.
    /// `close_tab` 과 마우스 `×` · `⋯` 메뉴는 `closeTab` 으로 **탭 통째로** 닫는다. #483 이
    /// 잠깐 그 둘을 이 함수로 보냈는데, 액션 이름 · 라벨 · SPEC 이 모두 "탭" 이라 되돌렸다.
    pub fn closeActivePane(self: *SessionCore) CloseResult {
        const group = self.activeGroup() orelse return .none;
        if (group.paneCount() > 1 and group.closePane(self.allocator, group.active_pane, .user)) return .changed;
        return self.closeTab(self.active_tab);
    }

    /// 포커스를 `dir` 쪽 이웃 pane 으로 (확정 설계 축 3 — 기하 기반, `pane_layout.neighbor`).
    /// 광선의 위치는 활성 pane 커서의 화면 px — 좌우 이동이면 y, 상하면 x. 이웃이 없으면
    /// (그쪽이 창 가장자리) false 고 바뀌는 것이 없다.
    pub fn focusPane(self: *SessionCore, dir: pane_layout.Direction, rect: pane_layout.Rect, m: pane_layout.Metrics) bool {
        const group = self.activeGroup() orelse return false;
        if (group.paneCount() < 2) return false;
        // 최대화 중이면 먼저 푼다 — 이웃은 펼친 배치에서 찾는다. 이웃이 없어도 푼 것은 변화다.
        const was_zoomed = group.unzoom();
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        const lay = group.layout(rect, m, &buf);
        const anchor = cursorAnchor(group, lay, dir, m);
        group.active_pane = pane_layout.neighbor(lay, group.active_pane, dir, anchor) orelse return was_zoomed;
        group.prioritizeActiveDrain();
        return true;
    }

    /// 활성 pane 의 커서 셀 중심의 화면 px — `dir` 의 교차 축 (좌우면 y, 상하면 x). 커서는
    /// `render_state` 의 마지막 프레임 값이다 — 한 프레임 늦을 수 있지만 이웃을 고르는 데는
    /// 충분하다. 아직 한 번도 그리지 않았으면 null → `neighbor` 가 변의 중점을 쓴다.
    fn cursorAnchor(group: *const TabGroup, lay: []const pane_layout.PaneRect, dir: pane_layout.Direction, m: pane_layout.Metrics) ?i32 {
        const pr = pane_layout.find(lay, group.active_pane) orelse return null;
        const vp = group.activeTab().render_state.cursor.viewport orelse return null;
        return switch (dir.axis()) {
            .side_by_side => pr.grid_y + @as(i32, vp.y) * m.cell_h + @divTrunc(m.cell_h, 2),
            .stacked => pr.grid_x + @as(i32, vp.x) * m.cell_w + @divTrunc(m.cell_w, 2),
        };
    }

    /// 활성 pane 에 닿은 분할선을 `dir` 쪽으로 `cells` 셀 옮긴다 (`pane_layout.Tree.resize`
    /// 가 어느 분할선인지 정한다). 옮길 분할선이 없거나 최소 크기 아래로 내려가는 pane 이
    /// 생기면 false 고 바뀌는 것이 없다.
    pub fn resizeActivePane(self: *SessionCore, dir: pane_layout.Direction, cells: i32, rect: pane_layout.Rect, m: pane_layout.Metrics) bool {
        const group = self.activeGroup() orelse return false;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        // 최대화 중이면 첫 조작은 푸는 것으로 끝난다.
        if (group.unzoom()) {
            self.applyGroupLayout(group, group.layout(rect, m, &buf));
            return true;
        }
        if (!group.tree.resize(group.active_pane, dir, cells, rect, m)) return false;
        self.applyGroupLayout(group, group.layout(rect, m, &buf));
        return true;
    }

    /// 활성 탭의 분할 비율을 양쪽 leaf 수에 비례시켜 pane 마다 넓이가 같아지게 (확정 설계 §②
    /// `equalize`, `pane_layout.Tree.equalize` — 같은 축의 분할은 한 줄로 보고 칸 수로 나눔, tmux · iTerm2 의 n-ary
    /// 분할 "고르게" 와 같은 결과).
    pub fn equalizeActive(self: *SessionCore, rect: pane_layout.Rect, m: pane_layout.Metrics) void {
        const group = self.activeGroup() orelse return;
        _ = group.unzoom();
        group.tree.equalize(rect, m);
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        self.applyGroupLayout(group, group.layout(rect, m, &buf));
    }

    /// #483 4c — 활성 pane 최대화 토글 (`zoom_pane`). pane 이 하나면 할 일이 없어 false. 바뀌었으면 true —
    /// 호출처가 `applyLayouts` 로 격자를 맞춘다 (켜면 그 pane 이 전체 격자, 풀면 모두 원래 격자).
    pub fn toggleZoomActive(self: *SessionCore) bool {
        const group = self.activeGroup() orelse return false;
        if (group.unzoom()) return true;
        if (group.paneCount() < 2) return false;
        group.zoomed = group.active_pane;
        return true;
    }

    /// #483 4c — 분할선 드래그를 놓았을 때: 분할 노드 `node` (`Separator.node`) 의 분할선을 `px` 에
    /// (`pane_layout.Tree.setSeparatorPx`) 놓고 그룹 격자를 한 번 맞춘다.
    ///
    /// **놓인 자리** (clamp · 셀 스냅 뒤의 절대 px) 를 돌려주고, 바뀐 것이 없으면 `null` 이다. host 의 로그가
    /// 인자가 아니라 이 값을 적는다 (`Tree.setSeparatorPx` 주석의 근거).
    pub fn setSeparatorPx(self: *SessionCore, node: u8, px: i32, rect: pane_layout.Rect, m: pane_layout.Metrics) ?i32 {
        const group = self.activeGroup() orelse return null;
        const placed = group.tree.setSeparatorPx(node, px, rect, m) orelse return null;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        self.applyGroupLayout(group, group.layout(rect, m, &buf));
        return placed;
    }

    /// #483 4b — 픽셀 아래의 pane (`pane_layout.paneAt`, 마우스 클릭 포커스). 분할선 위 · 영역 밖 ·
    /// 탭 없음이면 null.
    pub fn paneIdAt(self: *SessionCore, px: i32, py: i32, rect: pane_layout.Rect, m: pane_layout.Metrics) ?pane_layout.PaneId {
        const group = self.activeGroup() orelse return null;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        return pane_layout.paneAt(group.layout(rect, m, &buf), px, py);
    }

    /// pane `id` 를 활성으로. 그 pane 이 없거나 이미 활성이면 false 고 바뀌는 것이 없다.
    pub fn setActivePane(self: *SessionCore, id: pane_layout.PaneId) bool {
        const group = self.activeGroup() orelse return false;
        if (id >= group.panes.len or group.panes[id] == null or group.active_pane == id) return false;
        group.active_pane = id;
        group.prioritizeActiveDrain();
        return true;
    }

    /// 모든 탭의 pane 격자를 `rect` · `m` 의 layout 에 맞춘다 — 창 크기 · 폰트가 바뀌었을 때,
    /// 그리고 pane 을 닫은 뒤. `resizeAll(cols, rows)` 를 대신한다 — pane 마다 격자가 다르므로
    /// host 가 격자 하나를 주는 대신 영역과 metrics 를 준다.
    pub fn applyLayouts(self: *SessionCore, rect: pane_layout.Rect, m: pane_layout.Metrics) void {
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        for (self.tabs.items) |group| {
            self.applyGroupLayout(group, group.layout(rect, m, &buf));
        }
    }

    /// 그룹의 pane 들을 layout 결과의 격자로 resize 한다. 이미 그 격자인 pane 은 건너뛴다 —
    /// 분할 · 크기 조절 뒤에는 대개 일부 pane 만 바뀐다.
    fn applyGroupLayout(self: *SessionCore, group: *TabGroup, lay: []const pane_layout.PaneRect) void {
        for (lay) |pr| {
            const tab = group.panes[pr.pane] orelse continue;
            if (tab.terminal.cols == pr.cols and tab.terminal.rows == pr.rows) continue;
            resizeTerminal(&tab.terminal, self.allocator, pr.cols, pr.rows, self.max_scroll_lines);
            tab.backend.resize(pr.cols, pr.rows) catch {};
        }
    }

    /// 탭바 순서의 탭 (그룹) 목록. 제목은 `group.activeTab().title`.
    pub fn tabsSlice(self: *SessionCore) []*TabGroup {
        return self.tabs.items;
    }

    pub fn count(self: *const SessionCore) usize {
        return self.tabs.items.len;
    }

    /// #483 — 모든 탭의 pane 을 합한 수 = 지금 살아 있는 셸 수. 종료 확인이 "몇 개가 사라지는가" 를
    /// 정확히 적으려면 탭 수 (`count`) 로는 모자란다 — 탭 하나가 pane 을 16 개까지 담는다.
    pub fn totalPaneCount(self: *const SessionCore) usize {
        var n: usize = 0;
        for (self.tabs.items) |group| n += group.paneCount();
        return n;
    }

    pub fn activeIndex(self: *const SessionCore) usize {
        return self.active_tab;
    }

    /// index 번째 탭의 **활성 pane**. #483 3단계 — 탭은 pane 그룹이라 "그 탭의 터미널" 은
    /// 활성 pane 을 뜻한다.
    pub fn tabAt(self: *SessionCore, index: usize) ?*Tab {
        if (index < self.tabs.items.len) return self.tabs.items[index].activeTab();
        return null;
    }

    /// #770 — 시간에 걸린 일을 처리하려면 언제 다시 `drainOutputForRender` 를 불러야 하는지
    /// (지금부터 남은 ns). 세 host 가 "그릴 것이 없으면 잔다" 로 돌 때 이 시각까지만 잔다.
    /// `null` 은 시간에 걸린 일이 없다는 뜻이다 — 출력 · 입력 같은 사건이 깨울 때까지 자도 된다.
    ///
    /// 두 가지를 본다. 둘 다 `drainFrame` 이 처리하는 일이고, 판정은 그쪽 조건과 같다.
    /// - 자동 제목의 debounce 마감 (`TITLE_DEBOUNCE_NS`) — 모든 탭 · pane
    /// - 활성 pane 의 검색 (debounce 마감 또는 아직 안 끝난 진행) — `drainFrame` 도 활성 pane 만 돈다
    ///
    /// 시계는 탭마다 다르다 (`title_clock`). 그래서 절대 시각이 아니라 남은 시간으로 돌려준다.
    pub fn nextWakeInNs(self: *SessionCore) ?u64 {
        var best: ?u64 = null;
        for (self.tabs.items) |g| {
            for (g.panes) |p| {
                const tab = p orelse continue;
                const w = tab.pending_title.wakeInNs(tab.title_clock.read(), tab.initial_title.waiting) orelse continue;
                best = if (best) |b| @min(b, w) else w;
            }
        }
        if (self.activeGroup()) |group| {
            const active = group.activeTab();
            if (active.search.wakeInNs(active.title_clock.read())) |w| {
                best = if (best) |b| @min(b, w) else w;
            }
        }
        return best;
    }

    pub fn activeGroup(self: *SessionCore) ?*TabGroup {
        if (self.active_tab < self.tabs.items.len) return self.tabs.items[self.active_tab];
        return null;
    }

    /// 활성 탭의 활성 pane — 키보드 · 붙여넣기 · 스크롤이 가는 터미널.
    pub fn activeTab(self: *SessionCore) ?*Tab {
        return self.tabAt(self.active_tab);
    }

    pub fn setActiveTab(self: *SessionCore, index: usize) bool {
        if (index >= self.tabs.items.len or index == self.active_tab) return false;
        self.active_tab = index;
        self.finishActiveGroupChange();
        return true;
    }

    /// 다음 탭 (마지막이면 0 으로 wrap). 탭이 1 개 이하면 false. Ctrl+Tab
    /// 핸들러용 (#125).
    pub fn activateNext(self: *SessionCore) bool {
        if (self.tabs.items.len <= 1) return false;
        self.active_tab = (self.active_tab + 1) % self.tabs.items.len;
        self.finishActiveGroupChange();
        return true;
    }

    /// 이전 탭 (0 이면 마지막으로 wrap). 탭이 1 개 이하면 false.
    pub fn activatePrev(self: *SessionCore) bool {
        if (self.tabs.items.len <= 1) return false;
        self.active_tab = if (self.active_tab == 0) self.tabs.items.len - 1 else self.active_tab - 1;
        self.finishActiveGroupChange();
        return true;
    }

    /// 활성 그룹이 바뀐 뒤 새 그룹은 활성 pane에서 논리 라운드를 시작하고, 다른 그룹의
    /// 렌더 스냅숏은 비운다. 활성 탭을 바꾸는 모든 진입점이 이 한 함수를 쓴다.
    fn finishActiveGroupChange(self: *SessionCore) void {
        if (self.activeGroup()) |group| group.resetVisibleDrainRound();
        self.releaseHiddenRenderStates();
    }

    /// #483 2단계 ① · 3단계 — 활성 그룹에 없는 (보이지 않는) pane 의 렌더 스냅숏을 비운다
    /// (`Tab.render_state` 주석). 활성 탭이 바뀌는 모든 자리에서 부른다. 활성 그룹의 pane 은
    /// 전부 보이는 것이라 남긴다.
    fn releaseHiddenRenderStates(self: *SessionCore) void {
        for (self.tabs.items, 0..) |group, i| {
            if (i == self.active_tab) continue;
            for (group.panes) |p| {
                const tab = p orelse continue;
                if (tab.render_state.row_data.len == 0 and tab.render_state.pending_styles.items.len == 0) continue;
                tab.releaseRenderState(self.allocator);
            }
        }
    }

    pub fn reorderTabs(self: *SessionCore, from: usize, to: usize) !bool {
        if (from >= self.tabs.items.len or to >= self.tabs.items.len or from == to) return false;

        const active_group = self.activeGroup();
        const moved = self.tabs.orderedRemove(from);
        try self.tabs.insert(self.allocator, to, moved);

        if (active_group) |active| {
            for (self.tabs.items, 0..) |group, i| {
                if (group == active) {
                    self.active_tab = i;
                    break;
                }
            }
        }
        return true;
    }

    /// 키 입력을 활성 탭의 PTY 로 보내고 viewport 를 맨 아래로 내린다 (#242 scroll-on-keystroke).
    ///
    /// #763 — **화면이 바뀌었는지 (viewport 가 움직였는지)** 를 돌려준다. 호출자는 이것이 참일 때만
    /// 그리기를 요청한다. 이미 맨 아래면 키 하나로 바뀌는 것이 없어서, 무조건 그리면 바뀐 것 없는 빈
    /// 프레임이 나가고 그 프레임이 곧 도착한 에코를 한 프레임 막는다 (#763 ① · ② · ⑤ · ⑥).
    pub fn queueInputToActive(self: *SessionCore, data: []const u8) bool {
        const tab = self.activeTab() orelse return false;
        tab.queueWrite(data);
        return scrollToBottomMoved(&tab.terminal);
    }

    /// #282 A8 — Ctrl+C 등 interrupt char 즉시 송신. `write_queue` 의 pending
    /// (대량 paste 등)을 폐기하고 backend 에 직접 write 해 SIGINT 가 큐 뒤에 밀려
    /// 늦게 도착("Ctrl+C 안 먹힘")하는 것을 막는다 + #242 로 viewport 를 맨 아래로.
    /// macOS host 가 쓰던 `Tab.interruptWrite` 경로를 세 platform 공통 진입점으로
    /// 캡슐화 — Windows / Linux 도 이 경로로 SIGINT 즉시성이 동등해진다.
    /// #763 — viewport 가 움직였는지를 돌려준다 (`queueInputToActive` 와 같다).
    pub fn interruptActive(self: *SessionCore, data: []const u8) bool {
        const tab = self.activeTab() orelse return false;
        tab.interruptWrite(data);
        return scrollToBottomMoved(&tab.terminal);
    }

    /// #242 — 활성 탭 viewport 를 맨 아래로(scroll-on-keystroke). PTY write 없이
    /// scroll 만 필요한 입력 경로용 — IME preedit(조합 중)은 PTY 로 안 가고 화면에
    /// inline 표시만 되므로, 스크롤백 올린 상태에서 조합 시작 시 cursor(맨 아래)로
    /// 내려와야 자기 조합이 보인다. 타이핑 commit 은 queueInputToActive 가 겸함.
    ///
    /// #763 — viewport 가 움직였는지를 돌려준다.
    pub fn scrollActiveToBottom(self: *SessionCore) bool {
        const tab = self.activeTab() orelse return false;
        return scrollToBottomMoved(&tab.terminal);
    }

    /// Paste 전용 — 활성 탭의 ghostty Terminal mode `.bracketed_paste` (DEC
    /// CSI 2004) 가 켜져 있으면 `\x1b[200~ <data> \x1b[201~` 로 wrap. 셸이
    /// paste 를 한 묶음으로 받아 매 newline 단위 즉시 실행 / prompt redraw 안
    /// 함 — 큰 paste (수만 라인) 의 cooked-mode line discipline 부담 제거.
    /// 일반 typing (`queueInputToActive`) 과 분리 — typing 은 wrap 하면 안 됨.
    ///
    /// #763 — viewport 가 움직였는지를 돌려준다.
    pub fn pasteToActive(self: *SessionCore, data: []const u8) bool {
        const tab = self.activeTab() orelse return false;
        // paste 줄바꿈 정규화 (#260). 붙여넣는 텍스트의 줄바꿈은 출처(다른 OS의
        // 클립보드 / 파일 / 웹)에 따라 CRLF·LF·CR 무엇이든 올 수 있으므로 전부
        // CR(\r) 하나로 통일한다 — CR 은 모든 OS 에서 터미널이 Enter 키로 보내는
        // 바이트라 OS 무관하게 옳다:
        //   - Windows: PowerShell/PSReadLine 은 paste 에 LF 가 섞이면 줄 순서를
        //     뒤집는 버그가 있음(PSReadLine #579). LF 를 남기지 않아야 함.
        //   - Unix(mac/Linux): PTY line discipline(ICRNL)이 CR→LF 로 바꿔주므로 정상.
        // CRLF 는 한 개로 합쳐 중복 빈 줄도 방지. *paste* 경로 전용 — 타이핑
        // (queueInputToActive)·프로그램 출력(progress bar 의 \r 등)은 안 건드림.
        const norm = normalizePasteNewlines(self.allocator, data, '\r');
        defer if (norm) |b| self.allocator.free(b);
        const out = norm orelse data; // 변환 불필요(또는 alloc 실패) 시 원본 그대로
        if (tab.terminal.modes.get(.bracketed_paste)) {
            tab.queueWrite("\x1b[200~");
            tab.queueWrite(out);
            tab.queueWrite("\x1b[201~");
        } else {
            tab.queueWrite(out);
        }
        return scrollToBottomMoved(&tab.terminal);
    }

    /// paste 데이터의 줄바꿈을 단일 `nl` 로 통일. CRLF·LF·CR 전부 `nl` 하나로
    /// (CRLF 는 한 개로 합침). 대량(수 MB) paste 도 빠르도록:
    ///  - `nl` 외의 줄바꿈 문자가 하나도 없으면 변환 불필요 → null 반환(복사 0,
    ///    호출부가 원본을 그대로 사용). 스캔은 SIMD memchr(`indexOfScalar`).
    ///  - 변환 시에도 줄바꿈 아닌 구간은 `@memcpy` 로 통째 복사(바이트 루프 회피).
    /// alloc 실패도 null.
    fn normalizePasteNewlines(alloc: std.mem.Allocator, data: []const u8, nl: u8) ?[]u8 {
        // nl 이 아닌 줄바꿈 문자(`other`)가 없으면 결과 == 입력 → 변환 생략.
        const other: u8 = if (nl == '\n') '\r' else '\n';
        if (std.mem.findScalar(u8, data, other) == null) return null;

        // CRLF만 2→1로 줄고, 단독 CR/LF와 나머지 byte는 모두 1→1이다.
        // 정확한 결과 길이로 할당해야 반환 slice를 그대로 free할 수 있다.
        // 입력 길이로 할당한 뒤 짧은 slice를 반환하면 allocator의 allocation/free
        // size가 달라져 paste 호출부와 테스트에서 invalid free가 된다 (#318).
        const normalized_len = data.len - std.mem.count(u8, data, "\r\n");
        const buf = alloc.alloc(u8, normalized_len) catch return null;
        var n: usize = 0;
        var i: usize = 0;
        while (i < data.len) {
            // 줄바꿈 아닌 구간을 통째 복사 (memcpy 속도).
            const start = i;
            while (i < data.len and data[i] != '\r' and data[i] != '\n') i += 1;
            if (i > start) {
                @memcpy(buf[n..][0 .. i - start], data[start..i]);
                n += i - start;
            }
            if (i >= data.len) break;
            buf[n] = nl;
            n += 1;
            // CRLF 는 2바이트 건너뜀, 나머지(CR/LF 단독)는 1바이트.
            i += if (data[i] == '\r' and i + 1 < data.len and data[i + 1] == '\n') 2 else 1;
        }
        return buf[0..n];
    }

    /// 모든 pane 을 같은 격자로. #483 — host 배선이 `applyLayouts` 로 넘어가면 (Linux 4b ·
    /// macOS · Windows 5단계) 지운다. 그때까지는 분할이 일어나지 않으므로 둘의 결과가 같다.
    pub fn resizeAll(self: *SessionCore, cols: u16, rows: u16) void {
        for (self.tabs.items) |group| {
            for (group.panes) |p| {
                const tab = p orelse continue;
                resizeTerminal(&tab.terminal, self.allocator, cols, rows, self.max_scroll_lines);
                tab.backend.resize(cols, rows) catch {};
            }
        }
    }

    pub fn scrollActive(self: *SessionCore, event: app_event.ScrollEvent, visible_rows: u16) bool {
        const tab = self.activeTab() orelse return false;
        scrollTab(tab, event, visible_rows);
        return true;
    }

    /// #483 6단계 — 픽셀 아래의 pane (`Tab`). 분할선 위 · 영역 밖 · 탭 없음이면 null. 휠의 대상이다 — 결정 B:
    /// **포인터 아래 pane 을 스크롤하고 포커스는 바꾸지 않는다** (키보드 pane 은 그대로, 눈으로 보는 pane 을 넘긴다).
    /// 페이지 키 (Shift+PgUp/PgDn) 는 키라 `scrollActive` 로 활성 pane 을 간다.
    pub fn paneTabAt(self: *SessionCore, px: i32, py: i32, rect: pane_layout.Rect, m: pane_layout.Metrics) ?*Tab {
        const group = self.activeGroup() orelse return null;
        const id = self.paneIdAt(px, py, rect, m) orelse return null;
        return group.panes[id];
    }

    /// `tab` 의 viewport 를 스크롤한다. `visible_rows` 는 그 pane 의 행 수 (페이지 단위).
    pub fn scrollTab(tab: *Tab, event: app_event.ScrollEvent, visible_rows: u16) void {
        // ghostty `scrollViewport(.delta = -X)` = older (scrollback up), `+X` = newer.
        // wheel: 사용자 의도 = wheel 위로 (양수 raw) → older. 그래서 공용 `-delta`
        //   로 반전 → scrollViewport(-X) = older.
        // page: `.up` = older (PgUp 의 사용자 mental model = scrollback). wheel
        //   convention 과 같이 *delta 양수 = 위로 의도* 로 통일. `.up` → +rows
        //   → 공용 `-delta` 후 scrollViewport(-rows) = older. 사용자 시연 발견
        //   정정 — 이전엔 `.up` 이 -rows 였어 최종 scrollViewport(+rows) = newer
        //   로 *반대* 동작 (Win/Linux 모두 영향, mac 은 직접 scrollViewport
        //   호출이라 무관).
        const delta: isize = switch (event) {
            .page => |dir| blk: {
                const rows: isize = @intCast(visible_rows);
                break :blk if (dir == .up) rows else -rows;
            },
            .wheel => |raw| @divTrunc(@as(isize, raw.delta), 40),
        };
        tab.terminal.scrollViewport(.{ .delta = -delta });
    }

    pub fn resetActive(self: *SessionCore) bool {
        const tab = self.activeTab() orelse return false;
        tab.terminal.fullReset();
        tab.queueWrite("\x0c");
        return true;
    }

    /// 보이지 않는 pane (활성 그룹 밖) 을 화면 순서로 편 flat index 와 함께 도는 iterator.
    const HiddenPaneIter = struct {
        session: *SessionCore,
        group: usize = 0,
        pane: usize = 0,
        flat: usize = 0,

        fn next(it: *HiddenPaneIter) ?struct { tab: *Tab, flat: usize } {
            while (it.group < it.session.tabs.items.len) {
                if (it.group == it.session.active_tab) {
                    it.group += 1;
                    it.pane = 0;
                    continue;
                }
                const group = it.session.tabs.items[it.group];
                while (it.pane < group.panes.len) {
                    const p = group.panes[it.pane];
                    it.pane += 1;
                    if (p) |tab| {
                        const flat = it.flat;
                        it.flat += 1;
                        return .{ .tab = tab, .flat = flat };
                    }
                }
                it.group += 1;
                it.pane = 0;
            }
            return null;
        }
    };

    fn hiddenPaneCount(self: *SessionCore) usize {
        var n: usize = 0;
        for (self.tabs.items, 0..) |group, i| {
            if (i == self.active_tab) continue;
            n += group.paneCount();
        }
        return n;
    }

    /// round-robin cursor 에서 시작해 출력이 있는 **보이지 않는 pane** 하나를 한 chunk 처리한다.
    /// 빈 pane 은 건너뛰고, 성공하면 다음 호출이 그 다음 pane 부터 찾도록 전진한다. #483 3단계 —
    /// 그룹마다 pane 이 하나면 이전의 "비활성 탭 라운드로빈" 과 같다.
    fn drainNextInactiveChunk(self: *SessionCore) bool {
        const total = self.hiddenPaneCount();
        if (total == 0) return false;

        const start = self.inactive_drain_cursor % total;
        // 두 바퀴 — start 부터 끝까지, 그다음 처음부터 start 앞까지 (원형 순회).
        var pass: u8 = 0;
        while (pass < 2) : (pass += 1) {
            var it = HiddenPaneIter{ .session = self };
            while (it.next()) |e| {
                const in_range = if (pass == 0) e.flat >= start else e.flat < start;
                if (!in_range) continue;
                if (e.tab.output_ring.isEmpty()) continue;
                self.inactive_drain_cursor = (e.flat + 1) % total;
                return e.tab.drainOutputChunk() > 0;
            }
        }
        self.inactive_drain_cursor = (start + 1) % total;
        return false;
    }

    /// 활성 `TabGroup`의 pane을 논리 라운드당 한 chunk씩 처리한 뒤 숨은 pane 하나를 처리한다.
    /// 라운드는 `drainFrame` 호출 경계를 넘어 이어지고, 활성 pane은 **매 호출**이 아니라 **매
    /// 논리 라운드**의 첫 순서다. 모든 탭은 하나의 `DRAIN_FRAME_BUDGET_NS` 예산을 공유한다.
    fn drainFrame(self: *SessionCore) DrainFrameResult {
        const group = self.activeGroup() orelse return .{};
        const active = group.activeTab();
        const started_ns = active.title_clock.read();
        var result: DrainFrameResult = .{};
        const members = group.drainMembers();

        while (active.title_clock.read() - started_ns < DRAIN_FRAME_BUDGET_NS) {
            // #574 — pane 사이에서 예산이 끝나도 `next`가 pending 위치를 보존한다. 마지막
            // 활성 그룹 pane 뒤에서 끝나면 hidden 단계 역시 다음 호출로 이월된다.
            const step = group.visible_drain_round.next(members, group.active_pane);
            const did_work = switch (step) {
                .pane => |id| pane: {
                    const tab = group.panes[id] orelse break :pane false;
                    const drained = tab.drainOutputChunk() > 0;
                    // #646 — 새 출력이 들어왔으면 그 pane 의 검색이 따라잡아야 한다. 검색이
                    // 이미 끝난 상태여도 마찬가지다 (끝난 뒤 찍힌 내용도 찾아야 한다).
                    if (drained) tab.search.markTerminalDirty();
                    result.active_output = result.active_output or drained;
                    break :pane drained;
                },
                .hidden => self.drainNextInactiveChunk(),
            };
            const completed_round = group.visible_drain_round.complete(
                step,
                did_work,
                members,
                group.active_pane,
            );

            if (active.title_clock.read() - started_ns >= DRAIN_FRAME_BUDGET_NS) break;
            if (completed_round != null and !completed_round.?) break;
        }

        // #646 — **남은 예산으로만** 검색을 진행한다. 출력 드레인이 먼저고 검색이
        // 나중인 이유는, 사용자가 친 명령의 출력이 검색 하이라이트보다 급하기 때문이다.
        // 예산을 다 썼으면 이번 프레임은 건너뛰고 다음 프레임이 이어받는다 — `tick` 이
        // 상태 기계라 중간에 멈춰도 진행이 보존된다.
        //
        // 활성 pane 하나만 돈다. 비활성 pane 의 하이라이트는 그리지 않기로 했으므로
        // (#646 정책) 그쪽 검색을 진행시킬 이유가 없다.
        if (active.search.is_open) {
            while (active.title_clock.read() - started_ns < DRAIN_FRAME_BUDGET_NS) {
                const now_ns = active.title_clock.read();
                const progressed = active.search.step(
                    self.allocator,
                    active.terminal.screens.active,
                    now_ns,
                ) catch |err| switch (err) {
                    // OOM 이면 이번 프레임만 포기한다 — 다음 프레임이 같은 자리에서
                    // 다시 시도하고, 그때까지 기존 결과는 그대로 쓸 수 있다.
                    error.OutOfMemory => false,
                };
                if (!progressed) break;
                result.search_progressed = true;
            }
        } else if (active.search.highlights_dirty) {
            // 검색을 **닫았는데 지울 강조가 남아 있는** 경우다. 강조를 실제로 지우는 것은
            // 렌더 루프 안의 `applyHighlights` 인데, 닫기만으로는 화면이 바뀌지 않아
            // "안 바뀌면 안 그린다" 게이트 (#388) 에 걸려 렌더가 돌지 않는다. 그러면 지운
            // 결과가 화면에 영영 안 나오고 매치가 칠해진 채로 남는다.
            //
            // 그래서 여기서 렌더를 한 번 요청한다. 다음 프레임의 `applyHighlights` 가
            // 지우고 `highlights_dirty` 를 내리므로 이 요청은 한 번으로 끝난다.
            result.search_progressed = true;
        }

        for (group.panes) |p| {
            const tab = p orelse continue;
            if (!tab.output_ring.isEmpty()) result.active_output_pending = true;
        }
        for (self.tabs.items) |g| {
            for (g.panes) |p| {
                const tab = p orelse continue;
                result.title_changed = tab.flushPendingTitle() or result.title_changed;
            }
        }
        return result;
    }

    /// 세 host 가 render 필요 여부를 판단하는 **공통 경로**. 비활성 탭의 본문 출력만
    /// 파싱한 경우 현재 화면은 변하지 않지만, 어느 탭이든 제목이 바뀌면 탭바를 다시
    /// 그려야 한다.
    ///
    /// 반환값은 **"화면이 바뀌었나" 하나**다. *"출력이 밀렸으니 이 프레임은 건너뛴다"*
    /// 는 판단을 여기서 하지 않는다 — 밀린 출력은 그릴 이유이지 안 그릴 이유가 아니다.
    /// 렌더를 줄이는 게이트는 #386 ② 의 "안 바뀌면 안 그린다" 하나뿐이다 (host 쪽
    /// `frame_gate.Gate`).
    ///
    /// #388 — 이전에는 Windows 만 이 함수 대신 `prepareActiveFrame` 을 거쳤고, 그 안에
    /// **밀린 출력이 있으면 직전 렌더 8 ms 안이면 렌더를 건너뛰는** throttle 이 있었다
    /// ([`619fa44`](https://github.com/ensky0/tildaz/commit/619fa44) 이 근거 없이 200 → 8 ms
    /// 로 바꾼 값). 지웠다. 근거:
    ///
    /// - **현행 예산에서 물릴 수 없었다.** throttle 은 `active_output_pending` 일 때만
    ///   상담되는데 그건 실질적으로 "예산을 다 썼다" 와 같고 (일찍 끝나면 ring 이 비어
    ///   pending 이 거짓), 그러면 `milliTimestamp` delta 가 예산 이상이라 문턱과 같은 값인
    ///   8 을 넘는다. Windows ①·② 의 8 ms 폭포 측정이 모두 `skip=0` 이었다.
    /// - **살아나면 거래가 나쁘다.** 문턱만 20 ms 로 올려 강제로 물린 실측(Windows ② ·
    ///   60 Hz)에서 그린 fps 가 60.0 → 30.4 로 반토막인데 처리량은 +0.7~4.3 % 였다.
    /// - **프레임 tick 만 막는 게 아니었다.** `render_fn` 은 `WM_SIZE` 즉시 렌더 ·
    ///   Alt+Enter 전환에서도 불리는데 그것들까지 no-op 이 될 수 있었다.
    /// - **Windows Terminal 도 터미널 렌더에 ms 게이트를 두지 않는다** — DXGI
    ///   frame-latency waitable + `_redraw` 플래그로 pacing 한다.
    pub fn drainOutputForRender(self: *SessionCore) bool {
        const drained = self.drainFrame();
        return drained.active_output or drained.active_output_pending or
            drained.title_changed or drained.search_progressed;
    }

    /// 아직 파싱하지 않은 PTY 출력이 어느 탭에든 남아 있으면 true.
    ///
    /// #436 — host 가 *"지금 자도 되나"* 를 판단하는 데 쓴다. `drainOutputForRender` 는
    /// **"화면이 바뀌었나" 하나**만 돌려주므로 (§13.4) 밀린 출력 여부를 알 수 없다.
    ///
    /// **활성 탭만 보지 않는다** — `drainFrame` 이 비활성 탭도 같은 예산 안에서 번갈아
    /// 파싱하므로 (§13, 탭 제목 갱신), 비활성 탭에 밀린 것이 있어도 계속 돌아야 한다.
    pub fn hasPendingOutput(self: *SessionCore) bool {
        for (self.tabs.items) |group| {
            for (group.panes) |p| {
                const tab = p orelse continue;
                if (!tab.output_ring.isEmpty()) return true;
            }
        }
        return false;
    }
};

fn nextActiveIndexAfterClose(active_index: usize, closed_index: usize, remaining_len: usize) ?usize {
    if (remaining_len == 0) return null;
    if (active_index > closed_index) return active_index - 1;
    if (active_index >= remaining_len) return remaining_len - 1;
    return active_index;
}

test "next active index shifts when closing earlier tab" {
    try std.testing.expectEqual(@as(?usize, null), nextActiveIndexAfterClose(0, 0, 0));
    try std.testing.expectEqual(@as(?usize, 0), nextActiveIndexAfterClose(1, 0, 2));
    try std.testing.expectEqual(@as(?usize, 1), nextActiveIndexAfterClose(2, 0, 2));
    try std.testing.expectEqual(@as(?usize, 1), nextActiveIndexAfterClose(1, 1, 2));
    try std.testing.expectEqual(@as(?usize, 1), nextActiveIndexAfterClose(1, 2, 2));
}

fn expectVisibleDrainPane(step: VisibleDrainStep, expected: pane_layout.PaneId) !void {
    switch (step) {
        .pane => |actual| try std.testing.expectEqual(expected, actual),
        .hidden => try std.testing.expect(false),
    }
}

fn takeVisibleDrainPane(
    round: *VisibleDrainRound,
    members: VisiblePaneMask,
    active: pane_layout.PaneId,
    expected: pane_layout.PaneId,
    did_work: bool,
) !void {
    const step = round.next(members, active);
    try expectVisibleDrainPane(step, expected);
    try std.testing.expectEqual(@as(?bool, null), round.complete(step, did_work, members, active));
}

fn finishVisibleDrainRound(
    round: *VisibleDrainRound,
    members: VisiblePaneMask,
    active: pane_layout.PaneId,
    hidden_did_work: bool,
) !bool {
    const step = round.next(members, active);
    switch (step) {
        .pane => try std.testing.expect(false),
        .hidden => {},
    }
    return round.complete(step, hidden_did_work, members, active).?;
}

test "#574 — 논리 드레인 라운드는 호출 경계를 넘어 이어진다" {
    const members: VisiblePaneMask = 0b1111;
    var round: VisibleDrainRound = .{};

    // 각 줄 사이가 4 ms 호출 경계라고 해도 A를 다시 넣지 않고 A, B | C, D로 이어진다.
    try takeVisibleDrainPane(&round, members, 0, 0, true);
    try takeVisibleDrainPane(&round, members, 0, 1, true);

    try takeVisibleDrainPane(&round, members, 0, 2, true);
    try takeVisibleDrainPane(&round, members, 0, 3, true);

    // 마지막 pane 직후 호출이 끝나도 hidden 차례가 사라지지 않는다.
    try std.testing.expect(try finishVisibleDrainRound(&round, members, 0, false));
    try takeVisibleDrainPane(&round, members, 0, 0, true);
}

test "#574 — 한 청크가 예산을 다 써도 두 pane이 번갈아 진행한다" {
    const members: VisiblePaneMask = 0b11;
    var round: VisibleDrainRound = .{};

    // 호출마다 한 단계만 실행하는 최악 조건: A | B | hidden, 그다음 라운드의 A.
    try takeVisibleDrainPane(&round, members, 0, 0, true);
    try takeVisibleDrainPane(&round, members, 0, 1, true);
    try std.testing.expect(try finishVisibleDrainRound(&round, members, 0, false));
    try takeVisibleDrainPane(&round, members, 0, 0, true);
}

test "#574 — 빈 slot과 포커스 우선권이 남은 라운드를 폐기하지 않는다" {
    const members = VisibleDrainRound.paneBit(0) |
        VisibleDrainRound.paneBit(2) |
        VisibleDrainRound.paneBit(5);
    var round: VisibleDrainRound = .{};

    try takeVisibleDrainPane(&round, members, 2, 2, true);
    // 아직 pending인 pane 0은 다음으로 당긴다.
    round.prioritize(members, 0);
    try takeVisibleDrainPane(&round, members, 0, 0, true);
    // 이미 처리한 pane 2는 한 번만 우선하고, pending pane 5는 그대로 남는다.
    round.prioritize(members, 2);
    try takeVisibleDrainPane(&round, members, 2, 2, true);
    try takeVisibleDrainPane(&round, members, 2, 5, true);
    try std.testing.expect(try finishVisibleDrainRound(&round, members, 2, false));
}

test "#574 — pane 구성 변경은 새 활성 pane에서 라운드를 다시 만든다" {
    var round: VisibleDrainRound = .{};
    try takeVisibleDrainPane(&round, 0b111, 0, 0, true);

    // pane 0이 닫히고 pane 1이 활성이 된 상태. 옛 pending을 이어 pane 1을 건너뛰지 않는다.
    try takeVisibleDrainPane(&round, 0b110, 1, 1, true);
    try takeVisibleDrainPane(&round, 0b110, 1, 2, true);
    try std.testing.expect(try finishVisibleDrainRound(&round, 0b110, 1, false));
}

test "#574 — 16 pane 라운드도 각 slot을 정확히 한 번 처리한다" {
    const members = std.math.maxInt(VisiblePaneMask);
    var round: VisibleDrainRound = .{};

    try takeVisibleDrainPane(&round, members, 15, 15, true);
    for (0..15) |i| {
        try takeVisibleDrainPane(&round, members, 15, @intCast(i), true);
    }
    try std.testing.expect(try finishVisibleDrainRound(&round, members, 15, false));
}

test "#574 — 출력이 없는 완전한 라운드는 유휴로 끝난다" {
    const members: VisiblePaneMask = 0b11;
    var round: VisibleDrainRound = .{};
    try takeVisibleDrainPane(&round, members, 0, 0, false);
    try takeVisibleDrainPane(&round, members, 0, 1, false);
    try std.testing.expect(!try finishVisibleDrainRound(&round, members, 0, false));
}

/// #763 — viewport 를 맨 아래로 내리고, **실제로 움직였는지**를 돌려준다.
///
/// ghostty 의 `scrollViewport(.bottom)` 은 `PageList.viewport` 를 `.active` 로 바꾼다. 그래서 바꾸기
/// 전에 `.active` 였으면 화면이 그대로다. 이 판정은 안전한 쪽으로만 틀린다 — 맨 아래인데 표기가
/// `.pin` 인 드문 경우에 한 프레임을 더 그릴 뿐, 필요한 그리기를 빠뜨리지 않는다.
pub fn scrollToBottomMoved(term: *ghostty.Terminal) bool {
    const was_bottom = term.screens.active.pages.viewport == .active;
    term.scrollViewport(.{ .bottom = {} });
    return !was_bottom;
}

test "#763 — 맨 아래에서는 움직이지 않았다고, 스크롤백을 올린 상태에서는 움직였다고 답한다" {
    var term = try ghostty.Terminal.init(std.testing.io, std.testing.allocator, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_lines = 100,
        .max_scrollback_bytes = null,
    });
    defer term.deinit(std.testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    for (0..20) |_| stream.nextSlice("line\r\n");

    // 출력만 받은 상태 — 이미 맨 아래다.
    try std.testing.expect(!scrollToBottomMoved(&term));

    // 스크롤백을 올리면 키 입력이 화면을 바꾼다.
    term.scrollViewport(.{ .delta = -3 });
    try std.testing.expect(scrollToBottomMoved(&term));
    try std.testing.expect(term.screens.active.pages.viewport == .active);

    // 내려온 뒤의 다음 키는 다시 바꾸는 것이 없다.
    try std.testing.expect(!scrollToBottomMoved(&term));
}

test "OSC 0 and 2 update automatic tab title and empty title restores default" {
    var terminal_state = try ghostty.Terminal.init(std.testing.io, std.testing.allocator, .{
        .cols = 80,
        .rows = 24,
    });
    defer terminal_state.deinit(std.testing.allocator);

    var stream = terminal_state.vtStream();
    defer stream.deinit();

    var title: [64]u8 = undefined;
    var title_len: usize = 0;
    writeDefaultTitle(&title, &title_len, 7);

    stream.nextSlice("\x1b]2;fish: ~/src\x1b\\");
    applyAutomaticTitle(&title, &title_len, 7, terminal_state.getTitle().?);
    try std.testing.expectEqualStrings("fish: ~/src", title[0..title_len]);

    stream.nextSlice("\x1b]0;vim main.zig\x07");
    applyAutomaticTitle(&title, &title_len, 7, terminal_state.getTitle().?);
    try std.testing.expectEqualStrings("vim main.zig", title[0..title_len]);

    stream.nextSlice("\x1b]2;\x1b\\");
    const reset_title: ?[]const u8 = if (terminal_state.getTitle()) |value| value else null;
    applyAutomaticTitle(&title, &title_len, 7, reset_title);
    try std.testing.expectEqualStrings("Tab 7", title[0..title_len]);
}

test "no fallback timer: default title is present from tab creation" {
    // #364 — 이전 구현은 1초 유예가 끝날 때 `Tab N` 을 썼다. 이제 탭 생성 시점
    // (`beginInitialTitle`) 에 이미 쓰여 있고, pending 이 없으면 시간이 얼마나
    // 흘러도 제목을 건드리지 않는다.
    var title: [64]u8 = undefined;
    var title_len: usize = 0;
    writeDefaultTitle(&title, &title_len, 7);
    var initial: InitialTitleState = .{};
    var pending: PendingTitle = .{};
    initial.begin();

    try std.testing.expect(!flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        5 * std.time.ns_per_s,
    ));
    try std.testing.expectEqualStrings("Tab 7", title[0..title_len]);
    try std.testing.expect(initial.waiting);
}

test "first OSC title applies immediately and the next one debounces" {
    var title: [64]u8 = undefined;
    var title_len: usize = 0;
    writeDefaultTitle(&title, &title_len, 7);
    var initial: InitialTitleState = .{};
    var pending: PendingTitle = .{};
    initial.begin();

    // bash 실측 (~9ms) — 도착한 frame 에서 바로 반영된다.
    const received_ns = 9 * std.time.ns_per_ms;
    queueAutomaticTitle(&pending, title[0..title_len], 7, "~", received_ns);
    try std.testing.expect(flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        received_ns,
    ));
    try std.testing.expectEqualStrings("~", title[0..title_len]);
    try std.testing.expect(!initial.waiting);

    // 두 번째 제목부터는 150ms debounce 를 다시 탄다 — 즉시 반영이 첫 회
    // 한정임을 고정한다 (이게 없으면 debounce 무력화 회귀를 못 잡는다).
    const second_ns = received_ns + 50 * std.time.ns_per_ms;
    queueAutomaticTitle(&pending, title[0..title_len], 7, "~/work", second_ns);
    try std.testing.expect(!flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        second_ns + TITLE_DEBOUNCE_NS - 1,
    ));
    try std.testing.expectEqualStrings("~", title[0..title_len]);
    try std.testing.expect(flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        second_ns + TITLE_DEBOUNCE_NS,
    ));
    try std.testing.expectEqualStrings("~/work", title[0..title_len]);
}

test "empty OSC keeps default title and a late first title still applies immediately" {
    var title: [64]u8 = undefined;
    var title_len: usize = 0;
    writeDefaultTitle(&title, &title_len, 7);
    var initial: InitialTitleState = .{};
    var pending: PendingTitle = .{};
    initial.begin();

    // 빈 OSC 의 후보는 `Tab N` 이고 그게 이미 표시 중이라 후보가 폐기된다
    // (초기 상태 전용 분기 없이 `PendingTitle.queue` 가 처리).
    queueAutomaticTitle(&pending, title[0..title_len], 7, null, 800 * std.time.ns_per_ms);
    try std.testing.expect(!pending.active);
    try std.testing.expect(!flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        900 * std.time.ns_per_ms,
    ));
    try std.testing.expectEqualStrings("Tab 7", title[0..title_len]);
    try std.testing.expect(initial.waiting);

    // WSL cold 실측 (2.15~2.26초) — 아무리 늦게 와도 첫 제목이면 즉시 반영.
    const late_ns = 2_200 * std.time.ns_per_ms;
    queueAutomaticTitle(&pending, title[0..title_len], 7, "ensky0@host: ~", late_ns);
    try std.testing.expect(flushAutomaticTitle(
        &initial,
        &pending,
        &title,
        &title_len,
        late_ns,
    ));
    try std.testing.expectEqualStrings("ensky0@host: ~", title[0..title_len]);
    try std.testing.expect(!initial.waiting);
}

test "automatic title debounce suppresses short command round trip" {
    var title: [64]u8 = undefined;
    var title_len = copyValidUtf8Title(&title, "~");
    var pending: PendingTitle = .{};

    pending.queue(title[0..title_len], "true ~", 0);
    try std.testing.expect(!pending.flush(&title, &title_len, 149 * std.time.ns_per_ms, false));
    try std.testing.expectEqualStrings("~", title[0..title_len]);

    // 32ms 뒤 fish prompt 가 원래 cwd 제목으로 돌아오면 command title 취소.
    pending.queue(title[0..title_len], "~", 32 * std.time.ns_per_ms);
    try std.testing.expect(!pending.active);
    try std.testing.expect(!pending.flush(&title, &title_len, 500 * std.time.ns_per_ms, false));
    try std.testing.expectEqualStrings("~", title[0..title_len]);
}

test "automatic title debounce applies stable title at exact boundary" {
    var title: [64]u8 = undefined;
    var title_len = copyValidUtf8Title(&title, "~");
    var pending: PendingTitle = .{};

    pending.queue(title[0..title_len], "sleep 3 ~", 0);
    // 같은 값 반복은 timestamp를 reset하지 않는다.
    pending.queue(title[0..title_len], "sleep 3 ~", 100 * std.time.ns_per_ms);
    try std.testing.expect(!pending.flush(&title, &title_len, 149 * std.time.ns_per_ms, false));
    try std.testing.expect(pending.flush(&title, &title_len, 150 * std.time.ns_per_ms, false));
    try std.testing.expectEqualStrings("sleep 3 ~", title[0..title_len]);

    pending.queue(title[0..title_len], "~", 3 * std.time.ns_per_s);
    try std.testing.expect(!pending.flush(&title, &title_len, 3 * std.time.ns_per_s + 149 * std.time.ns_per_ms, false));
    try std.testing.expect(pending.flush(&title, &title_len, 3 * std.time.ns_per_s + 150 * std.time.ns_per_ms, false));
    try std.testing.expectEqualStrings("~", title[0..title_len]);
}

test "#770 PendingTitle.wakeInNs — flush 가 반영할 수 있는 바로 그 시각을 가리킨다" {
    var title: [64]u8 = undefined;
    var title_len = copyValidUtf8Title(&title, "~");
    var pending: PendingTitle = .{};
    const ms = std.time.ns_per_ms;

    // 기다리는 제목이 없으면 깨울 이유가 없다.
    try std.testing.expectEqual(@as(?u64, null), pending.wakeInNs(0, false));

    pending.queue(title[0..title_len], "sleep 3 ~", 0);
    try std.testing.expectEqual(@as(?u64, 150 * ms), pending.wakeInNs(0, false));
    try std.testing.expectEqual(@as(?u64, 1 * ms), pending.wakeInNs(149 * ms, false));
    // 그 직전에는 flush 가 안 되고, 마감에 되는지 — wakeInNs 와 flush 가 같은 조건이다.
    try std.testing.expect(!pending.flush(&title, &title_len, 149 * ms, false));
    try std.testing.expectEqual(@as(?u64, 0), pending.wakeInNs(150 * ms, false));
    try std.testing.expectEqual(@as(?u64, 0), pending.wakeInNs(200 * ms, false));
    try std.testing.expect(pending.flush(&title, &title_len, 150 * ms, false));
    // 반영하고 나면 다시 깨울 이유가 없다.
    try std.testing.expectEqual(@as(?u64, null), pending.wakeInNs(150 * ms, false));

    // 첫 제목 (`immediate`) 은 기다리지 않는다.
    pending.queue(title[0..title_len], "vim", 300 * ms);
    try std.testing.expectEqual(@as(?u64, 0), pending.wakeInNs(300 * ms, true));
}

test "automatic title debounce supports default reset" {
    var title: [64]u8 = undefined;
    var title_len = copyValidUtf8Title(&title, "shell title");
    var candidate: [64]u8 = undefined;
    var candidate_len: usize = 0;
    applyAutomaticTitle(&candidate, &candidate_len, 7, null);

    var pending: PendingTitle = .{};
    pending.queue(title[0..title_len], candidate[0..candidate_len], 0);
    try std.testing.expect(pending.flush(&title, &title_len, TITLE_DEBOUNCE_NS, false));
    try std.testing.expectEqualStrings("Tab 7", title[0..title_len]);
}

/// #451 — 테스트는 `std.testing.io` 를 쓰고 환경변수는 안 본다 (세션은 셸 경로를
/// 인자로 받는다). 값이 고정되니 기계마다 결과가 갈리지도 않는다.
fn testRuntime() Runtime {
    return .{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };
}

fn expectStressCloseDrainsUnreadPane(session: *SessionCore) !void {
    const m: pane_layout.Metrics = .{ .cell_w = 19, .cell_h = 39, .pad = 12, .scrollbar_w = 20, .separator_w = 2 };
    const rect: pane_layout.Rect = .{ .x = 0, .y = 0, .w = 3052, .h = 1000 };
    try session.splitActive(.right, rect, m);
    const closing = session.activeTab().?;

    // PTY read thread 의 timing 에 기대지 않고, 닫는 순간 반드시 unread 인 marker 를
    // target pane 의 ring 에 직접 둔다. closeTabByExitToken 은 stress actual-app 에서 producer
    // 종료 통보가 타는 바로 그 경로다.
    const marker = "\x1b]0;close-pane-drain-regression\x07";
    try std.testing.expectEqual(marker.len, closing.output_ring.push(marker, null, null));
    try std.testing.expect(!closing.output_ring.isEmpty());
    _ = perf.snapshot(&perf.drain);
    defer _ = perf.snapshot(&perf.drain);

    const previous_role = instance_context.currentRole();
    instance_context.setRole(.stress);
    defer instance_context.setRole(previous_role);

    try std.testing.expectEqual(
        SessionCore.CloseResult.changed,
        session.closeTabByExitToken(closing.exit_token),
    );
    try std.testing.expectEqual(@as(usize, 1), session.activeGroup().?.paneCount());
    const drained = perf.snapshot(&perf.drain);
    try std.testing.expect(drained[2] >= marker.len);
}

/// #696 — 분할한 pane 은 자기 탭의 번호를 물려받고, 다음 새 탭은 번호를 건너뛰지 않는다.
/// `session` 에는 탭 하나 (`Tab 1`) 가 있어야 한다. 제목 문자열은 drain 전에만 본다 —
/// 셸이 OSC 제목을 보내는 구성에서도 흔들리지 않게 그 뒤는 `default_title_id` 로 본다.
fn expectSplitPaneKeepsTabNumber(session: *SessionCore) !void {
    const m: pane_layout.Metrics = .{ .cell_w = 19, .cell_h = 39, .pad = 12, .scrollbar_w = 20, .separator_w = 2 };
    const rect: pane_layout.Rect = .{ .x = 0, .y = 0, .w = 3052, .h = 1000 };

    try session.splitActive(.right, rect, m);
    {
        const group = session.activeGroup().?;
        try std.testing.expectEqual(@as(usize, 2), group.paneCount());
        // 탭바는 활성 pane (= 새 pane) 의 제목을 보여 준다 — 여전히 `Tab 1`.
        const active = group.activeTab();
        try std.testing.expectEqualStrings("Tab 1", active.title[0..active.title_len]);
        try std.testing.expectEqual(@as(usize, 1), group.panes[0].?.default_title_id);
        try std.testing.expectEqual(@as(usize, 1), group.panes[1].?.default_title_id);
    }

    try session.createTab(80, 24);
    {
        const tab = session.activeTab().?;
        try std.testing.expectEqualStrings("Tab 2", tab.title[0..tab.title_len]);
    }
    try session.splitActive(.down, rect, m);
    {
        const group = session.activeGroup().?;
        try std.testing.expectEqual(@as(usize, 2), group.paneCount());
        try std.testing.expectEqual(@as(usize, 2), group.activeTab().default_title_id);
    }

    try session.createTab(80, 24);
    try std.testing.expectEqual(@as(usize, 3), session.activeTab().?.default_title_id);
}

test "POSIX: new tab shows Tab N from creation, before any shell output" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    // #364 — 셸 출력과 무관한 불변식만 본다. `/bin/sh` 는 Linux · macOS 양쪽에
    // 있고 OSC 제목을 보내지 않으므로 (Linux 실측 5/5 미전송) 이 테스트는 어느
    // 머신의 rc 구성에도 흔들리지 않는다.
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();

    try session.createTab(80, 24);
    {
        const tab = session.activeTab().?;
        try std.testing.expectEqualStrings("Tab 1", tab.title[0..tab.title_len]);
    }
    try session.createTab(80, 24);
    {
        const tab = session.activeTab().?;
        try std.testing.expectEqualStrings("Tab 2", tab.title[0..tab.title_len]);
    }

    // 유예가 없으니 어느 시점에도 제목 자리가 비지 않는다. 셸이 제목을 보내는
    // 구성 (macOS 는 `sh -l` 이라 `~/.profile` 을 읽는다) 에서도 성립하도록
    // 같은 문자열이 아니라 **비어 있지 않음**을 본다.
    for (0..20) |_| {
        _ = session.drainOutputForRender();
        try std.testing.expect(session.tabAt(0).?.title_len > 0);
        try std.testing.expect(session.tabAt(1).?.title_len > 0);
        testRuntime().sleepNs(10 * std.time.ns_per_ms);
    }
}

test "POSIX: #696 — 분할한 pane 은 탭 번호를 물려받는다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();

    try session.createTab(80, 24);
    try expectSplitPaneKeepsTabNumber(&session);
}

test "POSIX: #483 3단계 — 탭은 pane 그룹이고 leaf 하나면 이전과 같다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();

    try session.createTab(80, 24);
    try session.createTab(80, 24);
    try std.testing.expectEqual(@as(usize, 2), session.count());
    try std.testing.expectEqual(@as(usize, 1), session.activeIndex());
    for (session.tabsSlice()) |group| {
        try std.testing.expectEqual(@as(usize, 1), group.paneCount());
        try std.testing.expectEqual(@as(pane_layout.PaneId, 0), group.active_pane);
    }
    // 활성 탭 = 활성 그룹의 활성 pane.
    const active = session.activeTab().?;
    try std.testing.expectEqual(active, session.activeGroup().?.activeTab());
    try std.testing.expectEqual(active, session.tabAt(1).?);

    // PTY 종료 경로 — leaf 하나인 그룹의 pane 이 끝나면 그룹(탭) 이 닫힌다.
    try std.testing.expectEqual(SessionCore.CloseResult.changed, session.closeTabByExitToken(active.exit_token));
    try std.testing.expectEqual(@as(usize, 1), session.count());
    try std.testing.expectEqual(@as(usize, 0), session.activeIndex());
    const last_token = session.activeTab().?.exit_token;
    try std.testing.expectEqual(SessionCore.CloseResult.closed_last, session.closeTabByExitToken(last_token));
    try std.testing.expectEqual(@as(usize, 0), session.count());
    try std.testing.expectEqual(@as(?*Tab, null), session.activeTab());
    // 이미 닫힌 pane 의 값은 무시한다 (#877 — 뒤늦게 온 종료 알림).
    try std.testing.expectEqual(SessionCore.CloseResult.none, session.closeTabByExitToken(last_token));
}

test "POSIX: #572 — stress 중간 pane 종료는 unread ring 을 마저 drain 한다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();

    try session.createTab(80, 24);
    try expectStressCloseDrainsUnreadPane(&session);
}

test "POSIX: #741 — stress 에서 출력이 쏟아지는 중에 사용자가 닫아도 바로 끝나고, 쌓인 것은 파싱한다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    const rt = testRuntime();
    var session = SessionCore.init(rt, std.testing.allocator, "/bin/sh", 100, null, null, &Exit.notify, null);
    defer session.deinit();
    try session.createTab(80, 24);
    const tab = session.activeTab().?;

    // 실제 셸이 쉬지 않고 쓰게 한다 — read thread 가 ring 을 계속 다시 채운다 (실제 앱의
    // 살아 있는 producer 와 같다). ring 이 차서 read thread 가 기다리기 시작할 때까지 둔다.
    // NUL 은 파서가 버리는 문자라 Debug 빌드에서도 빨리 소화된다 (글자 줄은 ring 하나에 6 초
    // 걸렸다).
    tab.queueWrite("exec cat /dev/zero\n");
    const timer: runtime.Timer = .start(rt);
    while (!tab.output_ring.producer_waiting.load(.acquire)) {
        if (timer.read() > 5 * std.time.ns_per_s) return error.RingNeverFilled;
        rt.sleepNs(std.time.ns_per_ms);
    }

    const previous_role = instance_context.currentRole();
    instance_context.setRole(.stress);
    defer instance_context.setRole(previous_role);
    _ = perf.snapshot(&perf.drain);
    defer _ = perf.snapshot(&perf.drain);

    // 고치기 전에는 여기서 끝나지 않았다 — `cat` 이 멈추지 않으니 ring 이 비지 않는다.
    try std.testing.expectEqual(SessionCore.CloseResult.closed_last, session.closeTab(session.active_tab));
    // 닫는 순간 쌓여 있던 것만 마저 파싱했다. 0 보다 크다 — 측정을 `Ctrl+Shift+W` 로 끝내는
    // 회차의 근거다. ring 하나를 넘지 않는다 — read thread 가 더는 채우지 못했다.
    const drained = perf.snapshot(&perf.drain)[2];
    try std.testing.expect(drained > 0);
    try std.testing.expect(drained <= RingBuffer.SIZE);
}

/// #744 — 셸이 SIGHUP 을 무시하는 배경 writer 를 남기고 먼저 끝난다. 셸이 끝난 뒤 0.3 초에
/// 받은 닫기 요청 수와, 그 뒤 5 초 안에 받은 닫기 요청 수를 돌려준다.
fn shellExitsBeforeOutput(role: instance_context.Role) ![2]u32 {
    const Exit = struct {
        var calls = std.atomic.Value(u32).init(0);
        fn notify(_: usize, _: ?*anyopaque) void {
            _ = calls.fetchAdd(1, .acq_rel);
        }
    };
    Exit.calls.store(0, .release);
    const previous_role = instance_context.currentRole();
    instance_context.setRole(role);
    defer instance_context.setRole(previous_role);

    const rt = testRuntime();
    var session = SessionCore.init(rt, std.testing.allocator, "/bin/sh", 100, null, null, &Exit.notify, null);
    defer session.deinit();
    try session.createTab(80, 24);
    const tab = session.activeTab().?;
    tab.queueWrite("trap '' HUP; (sleep 1; echo late) & exit\n");

    const timer: runtime.Timer = .start(rt);
    while (!tab.backend.pty.child_exited.load(.acquire)) {
        if (timer.read() > 5 * std.time.ns_per_s) return error.ShellNeverExited;
        rt.sleepNs(std.time.ns_per_ms);
    }
    rt.sleepNs(300 * std.time.ns_per_ms);
    const early = Exit.calls.load(.acquire);
    const t1 = timer.read();
    while (Exit.calls.load(.acquire) == 0 and timer.read() - t1 < 5 * std.time.ns_per_s) {
        rt.sleepNs(std.time.ns_per_ms);
    }
    return .{ early, Exit.calls.load(.acquire) };
}

test "POSIX: #744 — 측정 역할은 셸이 끝나도 출력이 끝날 때까지 탭을 닫지 않는다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const got = try shellExitsBeforeOutput(.stress);
    // 셸이 끝난 직후의 닫기 요청 수는 OS 마다 다르다.
    //
    // - Linux: 셸은 끝났지만 배경 writer 가 아직 slave 를 쥐고 있어 EOF 가 안 온다 — 닫지 않는다.
    // - macOS: 셸 (세션 리더) 이 끝나면 배경 writer 의 터미널도 막혀서 EOF 가 셸 종료와 함께
    //   온다. 남은 출력이 생기지 않으니 바로 닫는 것이 맞다. macOS 27.0.1 에서 python
    //   `pty.fork()` 로 같은 명령을 돌려 EOF 9 ms · 배경 `echo` 종료 코드 1 을 쟀다 (#744).
    const closed_at_shell_exit: u32 = if (comptime builtin.target.os.tag.isDarwin()) 1 else 0;
    try std.testing.expectEqual(closed_at_shell_exit, got[0]);
    // 어느 쪽이든 결국 한 번만 닫는다 — 두 신호 (셸 종료 · 출력 EOF) 가 함께 와도 두 번 닫지 않는다.
    try std.testing.expectEqual(@as(u32, 1), got[1]);
}

test "POSIX: #744 — 일반 역할은 지금처럼 셸이 끝나면 바로 닫는다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const got = try shellExitsBeforeOutput(.worker);
    try std.testing.expectEqual(@as(u32, 1), got[0]);
    try std.testing.expectEqual(@as(u32, 1), got[1]);
}

test "POSIX: #745 — 닫힌 ring 이 버린 byte 는 push 가 아니라 dropped 로 센다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(testRuntime(), std.testing.allocator, "/bin/sh", 100, null, null, &Exit.notify, null);
    defer session.deinit();
    try session.createTab(80, 24);
    const tab = session.activeTab().?;

    tab.output_ring.close();
    _ = perf.snapshot(&perf.push);
    _ = perf.snapshot(&perf.dropped);
    defer _ = perf.snapshot(&perf.push);
    defer _ = perf.snapshot(&perf.dropped);

    const teardown = "\x1b[?2004l\r";
    Tab.onPtyOutput(teardown, tab);
    // 셸의 read thread 도 그 사이 닫힌 ring 에 넣으려 할 수 있어 "적어도" 로 본다.
    try std.testing.expect(perf.snapshot(&perf.dropped)[2] >= teardown.len);
    try std.testing.expectEqual(@as(u64, 0), perf.snapshot(&perf.push)[2]);
}

test "POSIX: #483 4단계 — 분할 · 포커스 · 클릭 · 크기 · 최대화 · 분할선 드래그 · 닫기가 격자를 맞춘다" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();

    // macOS 2x 기준 metrics (`pane_layout` 테스트와 같은 값). 탭바를 뺀 영역 3052×1000 px.
    const m: pane_layout.Metrics = .{ .cell_w = 19, .cell_h = 39, .pad = 12, .scrollbar_w = 20, .separator_w = 2 };
    const rect: pane_layout.Rect = .{ .x = 0, .y = 0, .w = 3052, .h = 1000 };

    // 탭이 없으면 가를 곳이 없다.
    try std.testing.expectError(error.NoActiveTab, session.splitActive(.right, rect, m));

    try session.createTab(80, 24);
    try session.splitActive(.right, rect, m);
    const group = session.activeGroup().?;
    try std.testing.expectEqual(@as(usize, 2), group.paneCount());
    try std.testing.expectEqual(@as(usize, 1), session.count());
    // 새 pane (id 1) 이 활성이고, 두 pane 의 격자는 layout 과 같다 — 78 | 77 열 (1단계 결정 2:
    // 분할선은 앞 pane 의 셀 경계, 나머지는 뒤 pane), 25 줄.
    try std.testing.expectEqual(@as(pane_layout.PaneId, 1), group.active_pane);
    const left = group.panes[0].?;
    const right = group.panes[1].?;
    try std.testing.expectEqual(@as(u16, 78), left.terminal.cols);
    try std.testing.expectEqual(@as(u16, 77), right.terminal.cols);
    try std.testing.expectEqual(@as(u16, 25), right.terminal.rows);
    try expectGridMatchesLayout(group, rect, m);

    // 포커스: 왼쪽 → pane 0. 다시 왼쪽은 창 가장자리, 위는 그 축의 분할이 없다 → false.
    try std.testing.expect(session.focusPane(.left, rect, m));
    try std.testing.expectEqual(@as(pane_layout.PaneId, 0), group.active_pane);
    try std.testing.expect(!session.focusPane(.left, rect, m));
    try std.testing.expect(!session.focusPane(.up, rect, m));
    try std.testing.expectEqual(@as(pane_layout.PaneId, 0), group.active_pane);

    // 크기 조절: 분할선을 오른쪽으로 1셀 → 79 | 76. 상하로는 옮길 분할선이 없다.
    try std.testing.expect(session.resizeActivePane(.right, 1, rect, m));
    try std.testing.expectEqual(@as(u16, 79), left.terminal.cols);
    try std.testing.expectEqual(@as(u16, 76), right.terminal.cols);
    try expectGridMatchesLayout(group, rect, m);
    try std.testing.expect(!session.resizeActivePane(.up, 1, rect, m));
    // equalize → 다시 반씩.
    session.equalizeActive(rect, m);
    try std.testing.expectEqual(@as(u16, 78), left.terminal.cols);
    try std.testing.expectEqual(@as(u16, 77), right.terminal.cols);

    // 최대화 (4c): 활성 pane 0 이 영역 전체 — 배치는 pane 하나, 격자 158 열, 어느 픽셀도 pane 0. 다시
    // 누르면 풀리고 원래 격자로.
    try std.testing.expect(session.toggleZoomActive());
    try std.testing.expectEqual(@as(?pane_layout.PaneId, 0), group.zoomed);
    session.applyLayouts(rect, m);
    try std.testing.expectEqual(@as(u16, 158), left.terminal.cols);
    try std.testing.expectEqual(@as(?pane_layout.PaneId, 0), session.paneIdAt(2000, 500, rect, m));
    try std.testing.expect(session.toggleZoomActive());
    try std.testing.expectEqual(@as(?pane_layout.PaneId, null), group.zoomed);
    session.applyLayouts(rect, m);
    try std.testing.expectEqual(@as(u16, 78), left.terminal.cols);
    // 최대화 중 포커스 이동은 먼저 푼다 — 오른쪽 이웃 (pane 1) 으로 가고 격자는 펼친 것.
    try std.testing.expect(session.toggleZoomActive());
    try std.testing.expect(session.focusPane(.right, rect, m));
    try std.testing.expectEqual(@as(?pane_layout.PaneId, null), group.zoomed);
    try std.testing.expectEqual(@as(pane_layout.PaneId, 1), group.active_pane);
    try std.testing.expect(session.focusPane(.left, rect, m));

    // 분할선 드래그 (4c): x = 1000 에 놓으면 앞 pane 50 열 (셀 경계 스냅), 최소 크기 아래 (x = 100) 는 거부.
    var sbuf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
    const seps = group.separators(rect, m, &sbuf);
    try std.testing.expectEqual(@as(usize, 1), seps.len);
    try std.testing.expect(session.setSeparatorPx(seps[0].node, 1000, rect, m) != null);
    try std.testing.expectEqual(@as(u16, 50), left.terminal.cols);
    try expectGridMatchesLayout(group, rect, m);
    // 최소 크기 아래 자리는 한계에서 멈춘다 (clamp) — 앞 pane 20 열.
    try std.testing.expect(session.setSeparatorPx(seps[0].node, 100, rect, m) != null);
    try std.testing.expectEqual(@as(u16, 20), left.terminal.cols);
    try expectGridMatchesLayout(group, rect, m);
    session.equalizeActive(rect, m);
    try std.testing.expectEqual(@as(u16, 78), left.terminal.cols);

    // 클릭 포커스 (4b): 오른쪽 pane 의 픽셀 → id 1, 왼쪽 → 0, 분할선 (x = 1526 · 1527) 위는 null.
    try std.testing.expectEqual(@as(?pane_layout.PaneId, 1), session.paneIdAt(2000, 500, rect, m));
    try std.testing.expectEqual(@as(?pane_layout.PaneId, 0), session.paneIdAt(100, 500, rect, m));
    try std.testing.expectEqual(@as(?pane_layout.PaneId, null), session.paneIdAt(1527, 500, rect, m));
    try std.testing.expect(session.setActivePane(1));
    try std.testing.expectEqual(@as(pane_layout.PaneId, 1), group.active_pane);
    try std.testing.expect(!session.setActivePane(1));
    try std.testing.expect(!session.setActivePane(5));
    try std.testing.expect(session.setActivePane(0));
    // 휠 대상 (6단계 결정 B): 포인터 아래 pane 의 Tab, 분할선 위는 null — 활성 pane 은 그대로.
    try std.testing.expectEqual(@as(?*Tab, right), session.paneTabAt(2000, 500, rect, m));
    try std.testing.expectEqual(@as(?*Tab, null), session.paneTabAt(1527, 500, rect, m));
    try std.testing.expectEqual(@as(pane_layout.PaneId, 0), group.active_pane);

    // 최소 크기 아래로 내려가는 분할은 거부 — 트리 · pane 수 그대로.
    const narrow: pane_layout.Rect = .{ .x = 0, .y = 0, .w = 900, .h = 1000 };
    try std.testing.expectError(error.TooSmall, session.splitActive(.right, narrow, m));
    try std.testing.expectEqual(@as(usize, 2), group.paneCount());
    try std.testing.expectEqual(@as(pane_layout.PaneId, 0), group.active_pane);

    // pane 닫기: 활성 pane 0 → 남은 pane 1 이 활성, 탭은 그대로. 남은 pane 이 전체를 차지하는
    // 것은 host 가 `applyLayouts` 로 맞춘다 — 158 열.
    try std.testing.expectEqual(SessionCore.CloseResult.changed, session.closeActivePane());
    try std.testing.expectEqual(@as(usize, 1), group.paneCount());
    try std.testing.expectEqual(@as(pane_layout.PaneId, 1), group.active_pane);
    try std.testing.expectEqual(@as(usize, 1), session.count());
    try std.testing.expectEqual(@as(u16, 77), right.terminal.cols);
    session.applyLayouts(rect, m);
    try std.testing.expectEqual(@as(u16, 158), right.terminal.cols);
    try expectGridMatchesLayout(group, rect, m);

    // 마지막 pane 은 탭을 닫는다.
    try std.testing.expectEqual(SessionCore.CloseResult.closed_last, session.closeActivePane());
    try std.testing.expectEqual(@as(usize, 0), session.count());
    try std.testing.expectEqual(SessionCore.CloseResult.none, session.closeActivePane());
}

fn expectGridMatchesLayout(group: *TabGroup, rect: pane_layout.Rect, m: pane_layout.Metrics) !void {
    var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
    for (group.layout(rect, m, &buf)) |pr| {
        const tab = group.panes[pr.pane].?;
        try std.testing.expectEqual(pr.cols, tab.terminal.cols);
        try std.testing.expectEqual(pr.rows, tab.terminal.rows);
    }
}

test "POSIX: OSC 7 이 우선하고 쓸 수 없으면 프로세스 조회로 내려간다 (#366)" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        "/bin/sh",
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();
    try session.createTab(80, 24);

    var cwd_buf: [pwd_uri.max_path_len]u8 = undefined;

    // `/bin/sh` 는 OSC 7 을 보내지 않지만, POSIX 는 프로세스 조회 fallback 이 있어서
    // 셸의 현재 위치를 얻는다. 구체적인 값은 spawn 타이밍 (자식이 `chdir` 하기 전일
    // 수 있다) 에 따라 홈이거나 앱의 위치라 단정하지 않고, **절대 경로가 나온다**는
    // 것만 본다.
    {
        const probed = session.inheritedCwd(&cwd_buf) orelse return error.FallbackMissing;
        try std.testing.expect(std.Io.Dir.path.isAbsolute(probed));
    }

    // host 는 조회한 값을 그대로 써서 파서의 host 검사를 실제로 통과시킨다. 조회가
    // 실패해 빈 문자열이면 `file:///…` 형태가 되고 그것도 수락 대상이다.
    var host_buf: [local_hostname.max_len]u8 = undefined;
    const host = local_hostname.get(&host_buf);
    var payload: [local_hostname.max_len + 64]u8 = undefined;

    const tab = session.tabAt(0).?;

    // 셸이 알린 위치가 있으면 그것이 조회보다 우선한다. `/` 를 쓰는 이유는 어느 OS
    // 에서도 심볼릭 링크가 아니고 항상 있기 때문이다.
    tab.stream.nextSlice(try std.mem.print(&payload, "\x1b]7;file://{s}/\x1b\\", .{host}));
    try std.testing.expectEqualStrings("/", session.inheritedCwd(&cwd_buf).?);

    // 파싱은 되지만 열 수 없는 경로 → 조회로 내려간다 (그 경로를 그대로 쓰지 않는다).
    tab.stream.nextSlice(try std.mem.print(
        &payload,
        "\x1b]7;file://{s}/tz366-does-not-exist\x1b\\",
        .{host},
    ));
    {
        const probed = session.inheritedCwd(&cwd_buf) orelse return error.FallbackMissing;
        try std.testing.expect(!std.mem.eql(u8, probed, "/tz366-does-not-exist"));
        try std.testing.expect(std.Io.Dir.path.isAbsolute(probed));
    }

    // 다른 머신 (ssh 원격) → 거부되고 조회로 내려간다.
    tab.stream.nextSlice("\x1b]7;file://tz366-other-box/\x1b\\");
    {
        const probed = session.inheritedCwd(&cwd_buf) orelse return error.FallbackMissing;
        try std.testing.expect(std.Io.Dir.path.isAbsolute(probed));
    }
}

test "Windows ConPTY updates active and inactive tab titles without switching" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    // GitHub Actions 의 windows-2022 러너에서는 `cmd.exe /c title …` 의 제목이 ConPTY 를 지나 OSC 로 오지 않는다 —
    // 3 초 · 30 초 폴링 둘 다 두 탭 모두 `Tab N` 그대로였다 (#607 ① 첫 · 둘째 native 실행, 375 개 중 이것 하나).
    // 바로 아래 "without OSC keeps default title" 은 그 환경에서도 통과한다 — ConPTY 자체는 산다. 로컬 Windows
    // (이 머신들) 에서는 3 초 안에 늘 통과하므로 러너에서만 건너뛴다. 러너의 OpenConsole 이 제목 OSC 를 내지
    // 않는 이유는 따로 보지 않았다 (세션 0 · 대화형 콘솔 없음이 유력).
    //
    // `testRuntime().environ` 은 `.empty` 다 (테스트는 환경을 안 본다 — #451) — 그래서 처음 넣은
    // `testRuntime().envHas(...)` 는 러너에서도 늘 false 였다. 실제 환경은 Windows 의 전역 블록 (PEB) 으로 읽는다.
    const os_env: std.process.Environ = .{ .block = if (builtin.target.os.tag == .windows) .global else .empty };
    if (os_env.containsConstant("GITHUB_ACTIONS")) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    const shell = std.unicode.utf8ToUtf16LeStringLiteral(
        "cmd.exe /d /q /c \"title TILDAZ_OSC_TEST& ping -n 2 127.0.0.1 >nul\"",
    );
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        shell,
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();
    // 번들 _internal 런타임이 테스트 바이너리 옆에 없으면 ConPty 를 못 만든다
    // (fallback 제거, #339) — 그 환경에선 skip.
    session.createTab(80, 24) catch |err| switch (err) {
        error.ConptyRuntimeUnavailable => return error.SkipZigTest,
        else => return err,
    };
    try session.createTab(80, 24);
    try std.testing.expectEqual(@as(usize, 1), session.activeIndex());
    // #364 — 탭 생성 시점부터 `Tab N` 이 들어 있다 (이전엔 1초 동안 빈 제목).
    {
        const t0 = session.tabAt(0).?;
        const t1 = session.tabAt(1).?;
        try std.testing.expectEqualStrings("Tab 1", t0.title[0..t0.title_len]);
        try std.testing.expectEqualStrings("Tab 2", t1.title[0..t1.title_len]);
    }

    var active_observed = false;
    var inactive_observed = false;
    for (0..300) |_| {
        _ = session.drainOutputForRender();
        const inactive = session.tabAt(0).?;
        const active = session.tabAt(1).?;
        inactive_observed = std.mem.eql(
            u8,
            inactive.title[0..inactive.title_len],
            "TILDAZ_OSC_TEST",
        );
        active_observed = std.mem.eql(
            u8,
            active.title[0..active.title_len],
            "TILDAZ_OSC_TEST",
        );
        if (inactive_observed and active_observed) break;
        testRuntime().sleepNs(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(active_observed);
    try std.testing.expect(inactive_observed);
    try std.testing.expectEqual(@as(usize, 1), session.activeIndex());
}

test "Windows ConPTY without OSC keeps default title from tab creation" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    const shell = std.unicode.utf8ToUtf16LeStringLiteral(
        "cmd.exe /d /q /c \"ping -n 4 127.0.0.1 >nul\"",
    );
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        shell,
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();
    // 번들 _internal 런타임이 없으면 skip (fallback 제거, #339).
    session.createTab(80, 24) catch |err| switch (err) {
        error.ConptyRuntimeUnavailable => return error.SkipZigTest,
        else => return err,
    };
    // #364 — cmd 는 OSC 0/2 를 보내지 않는다 (Windows 실측 10/10 미전송). 생성
    // 직후부터 `Tab 1` 이고, 유예가 없으니 빈 제목 구간도 교체도 없다.
    {
        const tab = session.activeTab().?;
        try std.testing.expectEqualStrings("Tab 1", tab.title[0..tab.title_len]);
    }

    // 이후로도 제목 자리가 비지 않는다. 문자열을 고정하지 않는 이유: conhost 가
    // 종료 시점 등에 제목을 보낼지는 우리 계약이 아니라 환경 사실이다 (실측에서
    // cmd 는 10/10 미전송이었지만 그걸 테스트로 못 박지 않는다).
    var elapsed: runtime.Timer = .start(testRuntime());
    while (elapsed.read() < 1500 * std.time.ns_per_ms) {
        _ = session.drainOutputForRender();
        try std.testing.expect(session.activeTab().?.title_len > 0);
        testRuntime().sleepNs(10 * std.time.ns_per_ms);
    }
}

test "Windows: #696 — 분할한 pane 은 탭 번호를 물려받는다" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    const shell = std.unicode.utf8ToUtf16LeStringLiteral(
        "cmd.exe /d /q /c \"ping -n 2 127.0.0.1 >nul\"",
    );
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        shell,
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();
    session.createTab(80, 24) catch |err| switch (err) {
        error.ConptyRuntimeUnavailable => return error.SkipZigTest,
        else => return err,
    };

    try expectSplitPaneKeepsTabNumber(&session);
}

test "Windows: #572 — stress 중간 pane 종료는 unread ring 을 마저 drain 한다" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const Exit = struct {
        fn notify(_: usize, _: ?*anyopaque) void {}
    };
    const shell = std.unicode.utf8ToUtf16LeStringLiteral(
        "cmd.exe /d /q /c \"ping -n 2 127.0.0.1 >nul\"",
    );
    var session = SessionCore.init(
        testRuntime(),
        std.testing.allocator,
        shell,
        100,
        null,
        null,
        &Exit.notify,
        null,
    );
    defer session.deinit();
    session.createTab(80, 24) catch |err| switch (err) {
        error.ConptyRuntimeUnavailable => return error.SkipZigTest,
        else => return err,
    };

    try expectStressCloseDrainsUnreadPane(&session);
}

test "tab title truncation preserves valid UTF-8 boundary" {
    var long_ascii: [80]u8 = undefined;
    @memset(&long_ascii, 'a');
    var title: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 64), copyValidUtf8Title(&title, &long_ascii));

    var long_hangul: [66]u8 = undefined;
    for (0..22) |i| @memcpy(long_hangul[i * 3 ..][0..3], "한");
    const hangul_len = copyValidUtf8Title(&title, &long_hangul);
    try std.testing.expectEqual(@as(usize, 63), hangul_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(title[0..hangul_len]));

    const invalid_len = copyValidUtf8Title(&title, "abc\xffdef");
    try std.testing.expectEqual(@as(usize, 3), invalid_len);
    try std.testing.expectEqualStrings("abc", title[0..invalid_len]);
}

test "normalizePasteNewlines collapses CRLF/LF/CR and skips when unchanged" {
    const a = std.testing.allocator;
    { // CR target: CRLF·LF·CR 모두 단일 CR
        const out = SessionCore.normalizePasteNewlines(a, "1\r\n2\n3\r4", '\r').?;
        defer a.free(out);
        try std.testing.expectEqualStrings("1\r2\r3\r4", out);
    }
    { // LF target: 모두 단일 LF
        const out = SessionCore.normalizePasteNewlines(a, "1\r\n2\n3\r4", '\n').?;
        defer a.free(out);
        try std.testing.expectEqualStrings("1\n2\n3\n4", out);
    }
    // 변환 불필요 → null (복사 0). CR target 인데 LF 없음 / LF target 인데 CR 없음.
    try std.testing.expect(SessionCore.normalizePasteNewlines(a, "abc", '\r') == null);
    try std.testing.expect(SessionCore.normalizePasteNewlines(a, "a\rb\rc", '\r') == null);
    try std.testing.expect(SessionCore.normalizePasteNewlines(a, "a\nb\nc", '\n') == null);
    try std.testing.expect(SessionCore.normalizePasteNewlines(a, "", '\r') == null);
    { // 대량 입력 정확성 (memcpy 구간 + 줄바꿈 혼합). LF→CR 1:1 이라 길이 동일.
        var big: [10000]u8 = undefined;
        for (&big, 0..) |*c, idx| c.* = if (idx % 100 == 99) '\n' else 'x';
        const out = SessionCore.normalizePasteNewlines(a, &big, '\r').?;
        defer a.free(out);
        try std.testing.expectEqual(@as(usize, 10000), out.len);
        try std.testing.expectEqual(@as(u8, '\r'), out[99]);
        try std.testing.expectEqual(@as(u8, 'x'), out[100]);
    }
    { // CRLF 대량 → 길이 절반 가까이 축소 (\r\n → \r)
        var big: [200]u8 = undefined;
        var k: usize = 0;
        while (k < big.len) : (k += 2) {
            big[k] = '\r';
            big[k + 1] = '\n';
        }
        const out = SessionCore.normalizePasteNewlines(a, &big, '\r').?;
        defer a.free(out);
        try std.testing.expectEqual(@as(usize, 100), out.len); // 100 CRLF → 100 CR
    }
}
