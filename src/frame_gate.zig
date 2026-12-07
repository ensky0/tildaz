//! [#887](https://github.com/ensky0/tildaz/issues/887) — 그리기 게이트. "이번 tick 에 그릴까" 를
//! 세 host 가 같은 규칙으로 정한다.
//!
//! 규칙은 둘이다.
//!
//! 1. **그릴 이유는 모두 게이트에 넣는다.** 출력 · blink · 로컬 변화 (키 · 마우스 · 창) 를 tick 의
//!    지역 변수로만 들고 있으면, 그 tick 이 그리지 못했을 때 이유가 사라진다.
//! 2. **게이트는 그리기 시작할 때 닫고, 못 그렸으면 다시 연다.** 그리는 도중에 들어온 요청은
//!    닫은 뒤에 열리므로 남는다.
//!
//! 예전에는 host 마다 따로 구현했고 두 번 어긋났다 — macOS 는 미룬 프레임 뒤에 게이트를 다시 열지
//! 않았고 (#769), Windows 는 swap chain 이 준비 안 돼 건너뛴 tick 의 출력 이유를 잃었다 (#887 —
//! 다음 메시지가 올 때까지 화면이 옛 그림에 멈췄다).
//!
//! 깨우는 일 (Windows 프레임 clock · macOS display link · Linux `poll`) 은 host 가 한다. 언제까지
//! 자도 되는지는 `frame_wake.zig` 가 정한다. 여기는 순수한 상태만 둔다.

const std = @import("std");
const ui_metrics = @import("ui_metrics.zig");

pub const Gate = struct {
    /// 그릴 이유가 남아 있는가. 기본이 "그린다" 다 (첫 프레임).
    open: bool = true,
    /// 마지막 `tick` 의 blink 위상 (`ui_metrics.blinkFaintPhase`). 렌더러에도 이 값을 넘긴다 —
    /// 게이트 판정과 화면이 500 ms 경계에서 갈리지 않는다 (#451).
    blink_phase: bool = false,

    pub const Tick = struct {
        /// `SessionCore.drainOutputForRender()` 의 반환값 — 이번 tick 에 화면이 바뀌었는가.
        had_output: bool,
        /// host 의 ms 시계 (`runtime.nowMs`).
        now_ms: i64,
        /// 직전 프레임에 blink 셀이 보였는가 (`renderer.saw_blink_cell`).
        saw_blink_cell: bool,
        /// 그 밖에 이번 tick 에 생긴 이유 (예: 드래그 자동 스크롤).
        force: bool = false,
    };

    /// 다음 프레임을 그리게 한다. 깨우는 것은 host 몫이다.
    pub fn request(self: *Gate) void {
        self.open = true;
    }

    /// tick 마다 한 번 부른다. 이번 tick 의 이유를 게이트에 넣고, 그려야 하면 참을 돌려준다.
    ///
    /// #376 — blink 는 위상이 뒤집힌 **그 tick 에만**, 직전 프레임에 blink 셀이 실제로 보였을 때만
    /// 연다. 둘을 함께 봐야 blink 이 없는 화면에서 초당 2 프레임을 공짜로 그리지 않는다.
    pub fn tick(self: *Gate, in: Tick) bool {
        const phase = ui_metrics.blinkFaintPhase(in.now_ms);
        if (phase != self.blink_phase and in.saw_blink_cell) self.open = true;
        self.blink_phase = phase;
        if (in.had_output or in.force) self.open = true;
        return self.open;
    }

    /// 그리기 시작한다 — 게이트를 닫는다.
    pub fn begin(self: *Gate) void {
        self.open = false;
    }

    /// `begin` 뒤에 프레임을 내지 못했다 — 다시 연다.
    pub fn notDrawn(self: *Gate) void {
        self.open = true;
    }
};

const testing = std.testing;
const half = ui_metrics.BLINK_HALF_PERIOD_MS;

test "#887 유휴 tick 은 닫힌 게이트를 열지 않는다" {
    var g: Gate = .{ .open = false };
    try testing.expect(!g.tick(.{ .had_output = false, .now_ms = 10, .saw_blink_cell = false }));
    try testing.expect(!g.tick(.{ .had_output = false, .now_ms = 20, .saw_blink_cell = true }));
}

test "#887 출력 이유는 그리지 못한 tick 뒤에도 남는다" {
    var g: Gate = .{ .open = false };
    // 출력을 해석했는데 그리지 못했다 (Windows: swap chain 이 준비 안 됨). `begin` 을 부르지 않는다.
    try testing.expect(g.tick(.{ .had_output = true, .now_ms = 10, .saw_blink_cell = false }));
    // 다음 tick 에는 새 출력이 없어도 그려야 한다.
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 20, .saw_blink_cell = false }));
    g.begin();
    try testing.expect(!g.tick(.{ .had_output = false, .now_ms = 30, .saw_blink_cell = false }));
}

test "#887 그리다 미룬 프레임은 다시 연다" {
    var g: Gate = .{};
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 10, .saw_blink_cell = false }));
    g.begin();
    g.notDrawn();
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 20, .saw_blink_cell = false }));
}

test "#887 그리는 도중의 요청은 남는다" {
    var g: Gate = .{};
    g.begin();
    g.request();
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 10, .saw_blink_cell = false }));
}

test "#376 blink 는 위상이 뒤집힌 tick 에만, blink 셀이 보였을 때만 연다" {
    var g: Gate = .{ .open = false };
    _ = g.tick(.{ .had_output = false, .now_ms = 0, .saw_blink_cell = true });
    g.begin();
    // 같은 위상 — 열지 않는다.
    try testing.expect(!g.tick(.{ .had_output = false, .now_ms = half - 1, .saw_blink_cell = true }));
    // 위상이 뒤집혔지만 blink 셀이 없다 — 열지 않는다. 위상은 기억한다.
    try testing.expect(!g.tick(.{ .had_output = false, .now_ms = half, .saw_blink_cell = false }));
    try testing.expectEqual(ui_metrics.blinkFaintPhase(half), g.blink_phase);
    // 다시 뒤집히고 blink 셀이 있다 — 연다.
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 2 * half, .saw_blink_cell = true }));
}

test "#245 force 는 그 tick 에 연다" {
    var g: Gate = .{ .open = false };
    try testing.expect(g.tick(.{ .had_output = false, .now_ms = 10, .saw_blink_cell = false, .force = true }));
}
