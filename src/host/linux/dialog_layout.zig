//! Linux custom dialog의 content-driven layout 계산 (#306).
//!
//! renderer/Wayland 객체와 분리된 순수 계산만 둔다. 호출자는 output의 physical
//! viewport와 현재 scale에서 만든 physical pixel metrics를 전달한다.

const std = @import("std");
const test_text = @import("../../test_text.zig");
const display_width = @import("../../font/display_width.zig");
const font_validate = @import("../../font/validate.zig");
const hotkey_status = @import("../../hotkey_status.zig");
const messages = @import("../../messages.zig");
const ui_metrics = @import("../../ui_metrics.zig");
const dialog_fit = @import("../../dialog_fit.zig");

pub const Kind = enum { info, about, confirm, prompt };

/// 글자 폭 측정 (#407). 이 모듈은 renderer 객체를 못 부르므로 (파일 머리말) 폭을
/// 재는 수단만 함수 포인터로 받는다. 실기는 `font.Context` 의 glyph advance 를,
/// 테스트는 고정폭 측정기를 넘긴다 — **비례폭 dialog 와 고정폭 터미널이 같은
/// 레이아웃 코드를 쓰되 측정만 갈리게** 하는 자리다.
pub const Measure = struct {
    ctx: *const anyopaque,
    advanceFn: *const fn (ctx: *const anyopaque, cp: u21) i32,

    pub fn advance(self: Measure, cp: u21) i32 {
        return self.advanceFn(self.ctx, cp);
    }

    /// UTF-8 문자열의 픽셀 폭. 개행은 폭 0 으로 친다 (호출자가 줄 단위로 자른다).
    pub fn width(self: Measure, text: []const u8) i32 {
        var total: i32 = 0;
        var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
        while (iter.nextCodepoint()) |cp| {
            if (cp == '\n') continue;
            total += self.advance(@intCast(cp));
        }
        return total;
    }

    /// 최소 폭을 "글자 몇 개" 로 적기 위한 기준 advance. 비례폭에서 대표 폭으로
    /// 숫자 `0` 을 쓴다 (대부분의 폰트가 숫자를 고정폭으로 둔다).
    pub fn refAdvance(self: Measure) i32 {
        return @max(1, self.advance('0'));
    }
};

pub const Metrics = struct {
    body_cell_h: i32,
    title_cell_h: i32,
    padding: i32,
    shadow_margin: i32,
    viewport_margin: i32,
    icon_size: i32,
    icon_gap: i32,
    button_w: i32,
    button_h: i32,
    button_gap: i32,
    /// #793 — **글 영역** 의 기본 · 최대 폭이다. 창은 여기에 여백 · 그림자를 더한 만큼 넓다.
    preferred_w: i32,
    max_w: i32,
    /// #795 — 글 영역의 하한 (일반 · prompt). `ui_metrics.DIALOG_MIN_WIDTH_PT` ·
    /// `DIALOG_PROMPT_MIN_WIDTH_PT` 에 배율을 곱한 값이다. 예전에는 글자 30 · 42 개였다.
    min_w: i32,
    prompt_min_w: i32,
    /// #869 — prompt 의 쓰임새. 상태 칸에 나올 문구 후보가 이것으로 갈린다.
    prompt_purpose: hotkey_status.Purpose = .new_instance,
    scrollbar_w: i32,
    scrollbar_gap: i32,
};

pub const Size = struct { w: i32, h: i32 };

pub const Layout = struct {
    size: Size,
    /// 본문을 접는 폭 (**픽셀**). 렌더러가 같은 값으로 `WrappedLines` 를 다시 돌려야
    /// 측정과 그림이 일치한다.
    wrap_width: i32,
    message_rows: usize,
    visible_message_rows: usize,
    message_scroll_max: usize,
    show_icon: bool,
    fits: bool,
    /// #721 — prompt 상태 문구를 접는 폭 (**픽셀**). prompt 가 아니면 0. 렌더러가 이 폭으로
    /// `WrappedLines` 를 돌려 줄마다 가운데에 그린다.
    status_wrap_width: i32 = 0,
};

/// #721 — `hotkey_status.fit` 에 넘기는 Linux 측정기. 본문과 **같은 측정 · 같은 줄바꿈**을
/// 써서, 잰 높이와 그린 줄 수가 정확히 같다.
const StatusMeasurer = struct {
    measure: Measure,
    row_h: i32,

    pub fn naturalWidth(self: StatusMeasurer, text: []const u8) i32 {
        return self.measure.width(text);
    }

    pub fn wrappedHeight(self: StatusMeasurer, text: []const u8, width: i32) i32 {
        const rows = measureMessage(text, width, self.measure).rows;
        return @as(i32, @intCast(rows)) * self.row_h;
    }
};

/// 본문을 `max_width` (**픽셀**) 안에서 접는 iterator. 레이아웃 계산과 렌더링이
/// **같은 iterator 를 같은 폭으로** 돌려야 측정 행 수와 그린 행 수가 정확히 같다.
pub const WrappedLines = struct {
    msg: []const u8,
    max_width: i32,
    measure: Measure,
    pos: usize = 0,

    pub fn next(self: *WrappedLines) ?[]const u8 {
        if (self.pos >= self.msg.len) return null;
        const start = self.pos;
        var i = self.pos;
        var width: i32 = 0;
        var last_space: ?usize = null;
        var last_space_end: usize = start;
        const max_width = @max(self.max_width, 1);
        while (i < self.msg.len) {
            const b = self.msg[i];
            if (b == '\n') {
                self.pos = i + 1;
                return self.msg[start..i];
            }
            const seq = std.unicode.utf8ByteSequenceLength(b) catch 1;
            const end = @min(i + seq, self.msg.len);
            // #820 — `utf8Decode` 는 0.17 에서 deprecated (길이를 맞춰 넘겨야 하는 API). 예전에는
            // 글이 글자 중간에서 끝나면 짧은 조각을 넘겨, 길이별 함수의 첫 바이트 단언에 걸릴 수
            // 있었다. 잘린 글자는 U+FFFD 로 센다.
            const chunk = self.msg[i..end];
            const cp: u21 = if (chunk.len != seq) 0xFFFD else switch (seq) {
                1 => b,
                2 => std.unicode.utf8Decode2(chunk[0..2].*) catch 0xFFFD,
                3 => std.unicode.utf8Decode3(chunk[0..3].*) catch 0xFFFD,
                4 => std.unicode.utf8Decode4(chunk[0..4].*) catch 0xFFFD,
                else => unreachable,
            };
            const w: i32 = self.measure.advance(cp);
            if (cp == ' ') {
                last_space = i;
                last_space_end = end;
            }
            if (width + w > max_width and i > start) {
                if (last_space) |sp| {
                    self.pos = last_space_end;
                    return self.msg[start..sp];
                }
                self.pos = i;
                return self.msg[start..i];
            }
            width += w;
            i = end;
        }
        self.pos = i;
        return self.msg[start..i];
    }
};

const Measurement = struct {
    rows: usize,
    max_width: i32,
};

fn longestExplicitLineWidth(message: []const u8, m: Measure) i32 {
    var longest: i32 = 0;
    var current: i32 = 0;
    var iter = std.unicode.Utf8Iterator{ .bytes = message, .i = 0 };
    while (iter.nextCodepoint()) |cp| {
        if (cp == '\n') {
            longest = @max(longest, current);
            current = 0;
        } else {
            current += m.advance(@intCast(cp));
        }
    }
    return @max(longest, current);
}

fn measureMessage(message: []const u8, wrap_width: i32, m: Measure) Measurement {
    var result = Measurement{ .rows = 0, .max_width = 0 };
    var lines = WrappedLines{ .msg = message, .max_width = wrap_width, .measure = m };
    while (lines.next()) |line| {
        result.rows += 1;
        result.max_width = @max(result.max_width, m.width(line));
    }
    if (result.rows == 0) result.rows = 1;
    return result;
}

pub fn compute(
    title: []const u8,
    message: []const u8,
    kind: Kind,
    metrics: Metrics,
    body_measure: Measure,
    title_measure: Measure,
    viewport: Size,
) Layout {
    // 화면 가장자리 여백은 **상자** 기준이다 (#872). surface 는 상자 둘레에 그림자
    // 여백을 두르므로, 그림자가 그 여백보다 넓으면 surface 는 화면 끝까지 쓴다.
    const edge = @max(0, metrics.viewport_margin - metrics.shadow_margin);
    return computeWithinSurface(title, message, kind, metrics, body_measure, title_measure, .{
        .w = @max(1, viewport.w - edge * 2),
        .h = @max(1, viewport.h - edge * 2),
        // #655 — 본문 상한은 **화면** 기준이다. 여기서만 건다.
    }, ui_metrics.dialogBodyMaxHeightPx(viewport.h));
}

/// compositor가 요청과 다른 최종 surface 크기를 configure한 경우의 재계산.
/// `surface` 자체가 이미 output 바깥 여백을 제외한 값이므로 viewport margin을
/// 다시 빼지 않는다.
pub fn computeForSurface(
    title: []const u8,
    message: []const u8,
    kind: Kind,
    metrics: Metrics,
    body_measure: Measure,
    title_measure: Measure,
    surface: Size,
) Layout {
    // #655 — 여기서는 본문 상한을 **다시 걸지 않는다** (0 = 상한 없음). `surface` 는
    // compositor 가 확정한 크기라 `compute` 에서 이미 상한이 반영돼 있고, 한 번 더 걸면
    // configure 를 받을 때마다 본문이 절반씩 줄어든다.
    return computeWithinSurface(title, message, kind, metrics, body_measure, title_measure, .{
        .w = @max(1, surface.w),
        .h = @max(1, surface.h),
    }, 0);
}

fn computeWithinSurface(
    title: []const u8,
    message: []const u8,
    kind: Kind,
    metrics: Metrics,
    body_measure: Measure,
    title_measure: Measure,
    available_surface: Size,
    /// #655 — 본문 (메시지 행) 이 쓸 수 있는 최대 높이. `0` 이면 상한 없음.
    body_max_h: i32,
) Layout {
    std.debug.assert(metrics.body_cell_h > 0);
    std.debug.assert(metrics.title_cell_h > 0);
    std.debug.assert(metrics.preferred_w > 0);
    std.debug.assert(metrics.max_w >= metrics.preferred_w);

    // #793 — `preferred_w` · `max_w` 는 **글 영역** 폭이다 (SPEC §2.4, macOS 와 같다). 예전에는
    // 그림자까지 포함한 창 폭으로 써서 그림자 · 여백만큼 글이 좁았다. 화면 상한은 지금처럼 **창**
    // (`available_surface`) 기준이다.
    // 기준 advance — 최소 폭을 "글자 몇 개" 로 적기 위한 환산 단위다. 고정폭이던
    // 시절의 `body_cell_w` 자리를 대신한다 (#407).
    const ref_adv = body_measure.refAdvance();
    const chrome_w = metrics.shadow_margin * 2 + metrics.padding * 2;
    const max_content_room_w = @max(
        ref_adv,
        @min(metrics.max_w, available_surface.w - chrome_w),
    );
    const preferred_content_room_w = @max(
        ref_adv,
        @min(metrics.preferred_w, max_content_room_w),
    );
    const max_surface = Size{
        .w = @min(available_surface.w, max_content_room_w + chrome_w),
        .h = available_surface.h,
    };

    // #721 — prompt 는 입력 칸 (한 줄 + 위아래 반 줄) 과 상태 칸이다. 상태 칸은 나올 수
    // 있는 문구를 모두 재서 잡는다 — 짧으면 한 줄로 두고 창을 넓히되 본문 기본 폭까지,
    // 넘으면 그 폭에서 줄바꿈한다. 높이는 후보 중 최대라 키를 눌러도 창이 안 바뀐다.
    const status: hotkey_status.Fit(i32) = if (kind == .prompt)
        hotkey_status.fit(i32, StatusMeasurer{ .measure = body_measure, .row_h = metrics.body_cell_h }, preferred_content_room_w, metrics.prompt_purpose)
    else
        .{ .width = 0, .height = 0 };
    const prompt_h: i32 = if (kind == .prompt) metrics.body_cell_h * 2 + status.height else 0;
    const fixed_h = metrics.padding * 2 +
        metrics.title_cell_h +
        metrics.body_cell_h + // separator row
        metrics.body_cell_h + // message-to-button gap
        prompt_h +
        metrics.button_h +
        metrics.shadow_margin * 2;
    const icon_h = metrics.icon_size + metrics.icon_gap;
    const show_icon = true;

    // 본문 상한 — 화면에 남은 높이와 (`compute` 경로면) 화면 절반 중 작은 쪽이다.
    // prompt input과 button은 fixed_h에 포함되어 항상 viewport 밖에 고정된다.
    // #655 — 화면 절반 상한이 없으면 목록이 길수록 창이 화면 높이까지 자라서 (실측
    // 955/1000) 뒤의 config 와 대조할 수가 없었다.
    var row_room: i32 = @max(1, max_surface.h - fixed_h - icon_h);
    if (body_max_h > 0) row_room = @min(row_room, body_max_h);

    // #795 — 폭 · 넓히기 · 스크롤 판단은 세 OS 공통 (`dialog_fit.fit`). 예전 이 자리의 판단은
    // 창 **전체**가 화면을 넘을 때만 최대 폭으로 넓혀, 본문이 화면 절반만 넘는 경우 Windows ·
    // macOS 와 갈렸다. Linux 의 값만 넘긴다 — 줄 단위 높이, 그리고 글 영역 안에 서는 스크롤바.
    // 제목 · 상태 문구도 글 영역 안이라 자연 폭 · 하한에 넣는다 (Windows · macOS 와 같다).
    const title_w: i32 = title_measure.width(title);
    const measurer = struct {
        message: []const u8,
        measure: Measure,
        row_h: i32,
        natural: i32,

        pub fn naturalWidth(self: @This()) i32 {
            return self.natural;
        }

        pub fn wrappedHeight(self: @This(), w: i32) i32 {
            const rows = measureMessage(self.message, w, self.measure).rows;
            return @as(i32, @intCast(rows)) * self.row_h;
        }
    }{
        .message = message,
        .measure = body_measure,
        .row_h = metrics.body_cell_h,
        .natural = @max(longestExplicitLineWidth(message, body_measure), title_w),
    };
    const fitted = dialog_fit.fit(i32, measurer, .{
        .min_w = @max(if (kind == .prompt) metrics.prompt_min_w else metrics.min_w, status.width),
        .preferred_w = preferred_content_room_w,
        .max_w = max_content_room_w,
        .body_max_h = row_room,
        .scrollbar_w = metrics.scrollbar_w + metrics.scrollbar_gap,
    });
    const wrap_width = fitted.wrap_width;
    const measured = measureMessage(message, wrap_width, body_measure);
    const visible_message_rows = if (fitted.scroll)
        @min(measured.rows, @as(usize, @intCast(@max(1, @divTrunc(row_room, metrics.body_cell_h)))))
    else
        measured.rows;
    const message_scroll_max = measured.rows - visible_message_rows;

    // 창은 정해진 글 폭 그대로다 (Windows 의 EDIT · macOS 의 accessory 와 같다). 예전에는 실제로
    // 접힌 글 폭으로 줄여서, 하한이 줄바꿈에만 쓰이고 창에는 안 쓰였다.
    const inner_w = @max(@max(fitted.width, title_w), status.width);
    const buttons_w = switch (kind) {
        .info, .about => metrics.button_w,
        .confirm, .prompt => metrics.button_w * 2 + metrics.button_gap,
    };
    const box_w = @max(
        @max(inner_w + metrics.padding * 2, buttons_w + metrics.padding * 4),
        metrics.icon_size + metrics.padding * 2,
    );
    const desired_w = box_w + metrics.shadow_margin * 2;

    const visible_rows_h: i32 = @intCast(visible_message_rows * @as(usize, @intCast(metrics.body_cell_h)));
    const desired_h = fixed_h + visible_rows_h + (if (show_icon) icon_h else 0);

    return .{
        .size = .{
            .w = @min(desired_w, max_surface.w),
            .h = @min(desired_h, max_surface.h),
        },
        .wrap_width = wrap_width,
        .message_rows = measured.rows,
        .visible_message_rows = visible_message_rows,
        .message_scroll_max = message_scroll_max,
        .show_icon = show_icon,
        .fits = desired_w <= max_surface.w and desired_h <= max_surface.h,
        .status_wrap_width = status.width,
    };
}

test "current config error fits 640x480 logical viewport" {
    const message =
        \\Configuration: shell executable not found.
        \\
        \\"shell" value: "/definitely/missing/tildaz-306-shell"
        \\Lookup token: "/definitely/missing/tildaz-306-shell"
        \\
        \\Expects an absolute path to an executable. Examples:
        \\  "/bin/bash"
        \\  "/bin/zsh"
        \\  "/usr/bin/fish"
        \\
        \\Config path:
        \\/tmp/tildaz-306-current-home/.config/tildaz/config_98.json
    ;
    const f = testFonts(100);
    const layout = compute("TildaZ Config Error", message, .info, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 480 });
    if (!layout.fits) {
        std.debug.print(
            "current config layout: fits={} size={}x{} rows={} wrap_px={} longest_px={}\n",
            .{ layout.fits, layout.size.w, layout.size.h, layout.message_rows, layout.wrap_width, longestExplicitLineWidth(message, f.body()) },
        );
    }
    try std.testing.expect(layout.fits);
    // 여백 16 은 상자 기준이다 (#872) — surface 에서 그림자 여백을 빼고 잰다.
    const shadow = testMetrics(100).shadow_margin * 2;
    try std.testing.expect(layout.size.w - shadow <= 640 - 32);
    try std.testing.expect(layout.size.h - shadow <= 480 - 32);
}

test "same logical viewport fits at 1x 1.7x and 2x" {
    const message = "A moderately long dialog line that should keep the same logical layout at every output scale.";
    const scales = [_]u32{ 100, 170, 200 };
    for (scales) |scale_percent| {
        const f = testFonts(scale_percent);
        const layout = compute(
            "TildaZ",
            message,
            .info,
            testMetrics(scale_percent),
            f.body(),
            f.title(),
            .{
                .w = @divTrunc(640 * @as(i32, @intCast(scale_percent)), 100),
                .h = @divTrunc(480 * @as(i32, @intCast(scale_percent)), 100),
            },
        );
        try std.testing.expect(layout.fits);
    }
}

test "wide viewport is not limited to 72 cells" {
    const message = test_text.repeat("x", 100);
    // preferred 폭 (580) 에서는 3행이라 화면을 넘고, maximum 폭 (960) 에서는 2행으로
    // 들어오는 높이다. 과거 72-cell 상한이 되살아나면 이 경계가 실패한다.
    const f = testFonts(100);
    // 높이는 #872 로 커진 글꼴 · 여백에 맞췄다 (285 → 362). **경계가 좁다** — 낮으면
    // 스크롤 경로로 빠져 scrollbar 폭만큼 wrap 이 좁아지고, 높으면 preferred 폭에서
    // 이미 들어와 maximum 으로 확장하지 않는다. 현재 유효 범위는 345~366 다.
    const layout = compute("TildaZ", message, .info, testMetrics(100), f.body(), f.title(), .{ .w = 1600, .h = 362 });
    try std.testing.expect(layout.fits);
    try std.testing.expectEqual(@as(i32, @intCast(ui_metrics.DIALOG_MAX_WIDTH_PT)), layout.wrap_width);
    try std.testing.expectEqual(@as(usize, 0), layout.message_scroll_max);
    // 고정폭 측정기라 한 줄에 960 / 12 = 80 칸이다. 100 칸은 2행.
    try std.testing.expectEqual(@as(usize, 2), layout.message_rows);
}

test "compact layout keeps branded icon and scrolls only the message" {
    const message = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve";
    const f = testFonts(100);
    const layout = compute("TildaZ", message, .confirm, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 400 });
    try std.testing.expect(layout.fits);
    try std.testing.expect(layout.show_icon);
    try std.testing.expectEqual(@as(usize, 12), layout.message_rows);
    // #872 — 글꼴 (15 → 20 px) 과 여백이 커져 보이는 행이 8 → 4 가 됐다 (넘치는 행은 4 → 8).
    try std.testing.expectEqual(@as(usize, 4), layout.visible_message_rows);
    try std.testing.expectEqual(@as(usize, 8), layout.message_scroll_max);
}

test "final compositor surface size recomputes wrapping without viewport margin" {
    const message = "A compositor may configure a narrower final surface than the client initially requested for this dialog message.";
    const f = testFonts(100);
    const initial = compute("TildaZ", message, .info, testMetrics(100), f.body(), f.title(), .{ .w = 1280, .h = 720 });
    const configured = computeForSurface("TildaZ", message, .info, testMetrics(100), f.body(), f.title(), .{ .w = 480, .h = 448 });
    try std.testing.expect(configured.fits);
    try std.testing.expect(configured.wrap_width < initial.wrap_width);
    try std.testing.expect(configured.message_rows > initial.message_rows);
    try std.testing.expect(configured.size.w <= 480);
    try std.testing.expect(configured.size.h <= 448);
}

test "current Linux dialog messages fit the 640x480 logical minimum" {
    const themes = @import("../../themes.zig");

    // #483 — 가장 긴 종료 확인은 pane 을 함께 적는 쪽이고, 최악은 상한끼리 (`MAX_TABS` 32 × `MAX_PANES_PER_TAB` 16).
    var quit_buf: [128]u8 = undefined;
    const quit_msg = try std.mem.print(&quit_buf, messages.quit_confirm_panes_format, .{ 32, "s", 32 * 16 });

    var tab_limit_buf: [128]u8 = undefined;
    const tab_limit_msg = try std.mem.print(&tab_limit_buf, messages.tab_limit_format, .{32});

    // #682 — Tip 블록은 따로 조립된다. 가장 긴 쪽 (두 줄) 으로 잰다.
    var about_tip_buf: [256]u8 = undefined;
    const about_tip = try std.mem.print(&about_tip_buf, messages.about_tip_both_format, .{ "Ctrl+Shift+P", "Ctrl+Shift+L" });
    var about_buf: [2048]u8 = undefined;
    const about_msg = try std.mem.print(&about_buf, messages.about_format, .{
        "0.6.1",
        "/home/example/.local/bin/tildaz",
        123456,
        "/home/example/.config/tildaz/config_0.toml",
        "/home/example/.local/state/tildaz/tildaz0.log",
        about_tip,
    });

    // #495 — 경로는 이 본문에 없다. `configErrorMessageAlloc` 이 첫 줄로 붙이므로,
    // 레이아웃 검사도 그 조립 결과를 흉내내야 실제와 같은 높이가 된다.
    //
    // #758 — 문법이 깨진 config 는 fatal 이 아니라 기본값 안내다 (`showLoadNoticeText`). 제목이
    // `config_not_loaded_title` 이고, 파서가 위치를 주는 흔한 경우는 줄 · 열이 든 판이라 한 줄
    // 길다. 둘 중 긴 쪽으로 잰다.
    var parse_buf: [512]u8 = undefined;
    const parse_body = try std.mem.print(&parse_buf, messages.config_parse_failed_at_format, .{ 12345, 678, "UnexpectedToken" });
    var parse_full_buf: [640]u8 = undefined;
    const parse_msg = try std.mem.print(&parse_full_buf, messages.config_error_with_path_format, .{
        "/home/example/.config/tildaz/config_0.toml",
        parse_body,
    });

    var hotkey_invalid_buf: [384]u8 = undefined;
    const hotkey_invalid_msg = try std.mem.print(
        &hotkey_invalid_buf,
        messages.config_hotkey_invalid_format,
        .{"shift+t"},
    );

    var theme_buf: [512]u8 = undefined;
    var theme_stream: std.Io.Writer = .fixed(&theme_buf);
    const theme_writer = &theme_stream;
    try theme_writer.print(messages.config_unknown_theme_header_format, .{"Not A Theme"});
    for (themes.themes, 0..) |theme, i| {
        if (i > 0) try theme_writer.writeAll(", ");
        try theme_writer.writeAll(theme.name);
    }
    const theme_msg = theme_stream.buffered();

    var shell_buf: [1024]u8 = undefined;
    const shell_msg = try std.mem.print(&shell_buf, messages.shell_executable_not_found_format, .{
        "/opt/example/TildaZ Shell/bin/example-shell",
        "/opt/example/TildaZ Shell/bin/example-shell",
        messages.shell_examples_posix,
        "/home/example/.config/tildaz/config_98.json",
    });

    var new_tab_buf: [1024]u8 = undefined;
    const new_tab_msg = try std.mem.print(&new_tab_buf, messages.shell_new_tab_not_found_format, .{
        "/opt/example/TildaZ Shell/bin/example-shell",
        "/home/example/.config/tildaz/config_98.json",
    });

    var font_buf: [2048]u8 = undefined;
    const font_families = [_][]const u8{
        "Missing Example Font",
        "Noto Sans Mono CJK KR",
        "Noto Color Emoji",
        "Symbols Nerd Font Mono",
        "DejaVu Sans Mono",
        "Liberation Mono",
        "Unifont",
        "FreeMono",
    };
    const font_msg = font_validate.notFoundMessageForPath(
        &font_buf,
        font_families[0],
        &font_families,
        "/home/example/.config/tildaz/config_98.json",
        null,
    );

    var takeover_buf: [512]u8 = undefined;
    const takeover_msg = try std.mem.print(&takeover_buf, messages.hotkey_takeover_format, .{
        "Ctrl+Shift+Space",
        "KWin",
        "Show Desktop Grid",
    });

    var prompt_buf: [256]u8 = undefined;
    const prompt_msg = try std.mem.print(&prompt_buf, messages.new_instance_hotkey_prompt_format, .{32});

    var create_error_buf: [512]u8 = undefined;
    const create_error_msg = try std.mem.print(
        &create_error_buf,
        messages.new_instance_create_failed_format,
        .{"RequestEndpointReadyTimeout"},
    );

    // #758 — 시작 안내 (`showConfigNotice`). 실제 조립 함수로 만든다 — 꼬리 · 빈 줄 규칙까지 실제와
    // 같아야 높이가 맞는다. 목록은 Linux 실기 (L2) 에서 본 다섯 줄이다. 이 다이얼로그는 예전에 케이스가
    // 없어서 제목 (50 칸) 이 640x480 을 넘는 것을 몰랐다.
    const config_mod = @import("../../config.zig");
    var notice_list_buf: [1024]u8 = undefined;
    var notice_list: std.Io.Writer = .fixed(&notice_list_buf);
    try notice_list.print(messages.config_notice_key_contested_format ++ "\n", .{ "split_right", "ctrl+shift+f11", "split_down" });
    try notice_list.print(messages.config_notice_key_contested_format ++ "\n", .{ "split_down", "ctrl+shift+f11", "split_right" });
    try notice_list.print(messages.config_notice_key_conflict_format ++ "\n", .{ "close_tab", "ctrl+shift+w", "new_tab" });
    try notice_list.print(messages.config_notice_font_replaced_format ++ "\n", .{ "NoSuchMono758", "monospace" });
    try notice_list.print(messages.config_notice_font_dropped_format ++ "\n", .{"NoSuchEmoji758"});
    var notice_buf: [2048]u8 = undefined;
    const notice_msg = config_mod.configNoticeMessage(&notice_buf, "/home/example/.config/tildaz/config_1.toml", .{
        .repaired = notice_list.buffered(),
        .removable = "",
        .count = 5,
        .truncated = false,
    });

    // #758 — 일반 파일이 아닌 config 의 안내 (`config.readFailedNoticeAlloc`). 경로가 첫 줄이다.
    var odd_full_buf: [768]u8 = undefined;
    const odd_msg = try std.mem.print(&odd_full_buf, messages.config_error_with_path_format, .{
        "/home/example/.config/tildaz/config_0.toml",
        messages.config_not_a_file_msg,
    });

    const Case = struct {
        title: []const u8,
        message: []const u8,
        kind: Kind,
        standard_scroll_by_scale: [3]usize = .{ 0, 0, 0 },
    };
    const cases = [_]Case{
        .{ .title = messages.quit_confirm_title, .message = quit_msg, .kind = .confirm },
        .{ .title = messages.tab_limit_title, .message = tab_limit_msg, .kind = .info },
        // #872 — 글꼴이 15 → 20 px 로 커져 640x480 에서는 긴 본문이 스크롤로 들어간다 (아래 표의 0 아닌 값들).
        .{ .title = messages.about_title, .message = about_msg, .kind = .about, .standard_scroll_by_scale = .{ 8, 9, 8 } },
        .{ .title = messages.config_not_loaded_title, .message = parse_msg, .kind = .info, .standard_scroll_by_scale = .{ 4, 5, 4 } },
        // #895 — 0/2/0 → 0/0/0. "ctrl, alt or super" 문장을 첫 줄로 합쳐 본문이 한 줄 짧아졌다.
        .{ .title = messages.config_error_title, .message = hotkey_invalid_msg, .kind = .info, .standard_scroll_by_scale = .{ 0, 0, 0 } },
        .{ .title = messages.config_error_title, .message = theme_msg, .kind = .info, .standard_scroll_by_scale = .{ 1, 2, 1 } },
        // 여백을 폰트 비례로 넓히면서 (#407) 1.7x 에서만 행이 넘친다 — 고정 chrome
        // 반올림이 그 배율에서 한 행을 더 먹는다 (font 오류 주석과 같은 이유).
        //
        // #577 — 2 → 1. 경로를 맨 끝 `Config path:` 에서 첫 줄 `Config: ` 로 옮기면서
        // 문구가 한 줄 짧아졌다 (예전 footer 는 빈 줄 + 라벨 줄 + 경로 줄 셋이었다).
        .{ .title = messages.config_error_title, .message = shell_msg, .kind = .info, .standard_scroll_by_scale = .{ 6, 8, 6 } },
        .{ .title = messages.shell_new_tab_error_title, .message = new_tab_msg, .kind = .info, .standard_scroll_by_scale = .{ 0, 2, 0 } },
        // branded icon을 고정하면 최대 8-entry font 오류는 640x480에서
        // 본문만 overflow한다. 여백을 폰트 비례로 넓히며 (#407) 3/4/3 → 5/5/5 가 됐다.
        //
        // #577 — 5/5/5 → 4/4/4. 위 shell 과 같은 이유다 — 경로가 맨 끝 3 줄 footer 에서
        // 첫 줄 2 줄 접두로 옮겨져 문구가 한 줄 짧아졌다. 세 배율이 함께 줄었다.
        //
        // #758 — 4/4/4 → 5/5/5. 이 안내는 이제 OS 의 고정폭 폰트마저 못 쓸 때만 뜨고, 마지막
        // 문장이 한 줄 (*"All families … must be installed"*) 에서 두 줄 (시작할 수 없다 · 고정폭
        // 폰트를 깔라) 이 됐다. 세 배율이 함께 늘었다.
        .{ .title = messages.config_error_title, .message = font_msg, .kind = .info, .standard_scroll_by_scale = .{ 11, 13, 11 } },
        .{ .title = messages.hotkey_takeover_title, .message = takeover_msg, .kind = .confirm },
        .{ .title = messages.new_instance_title, .message = prompt_msg, .kind = .prompt },
        .{ .title = messages.new_instance_title, .message = create_error_msg, .kind = .info },
        .{ .title = messages.error_title, .message = messages.request_endpoint_unavailable_msg, .kind = .info },
        .{ .title = messages.error_title, .message = messages.worker_exited_before_endpoint_ready_msg, .kind = .info },
        .{ .title = messages.error_title, .message = messages.request_endpoint_ready_timeout_msg, .kind = .info },
        .{ .title = messages.config_not_loaded_title, .message = odd_msg, .kind = .info, .standard_scroll_by_scale = .{ 2, 3, 2 } },
        // #758 — 시작 안내는 `Open Config` · `OK` 두 버튼이라 confirm 이다 (`dialogShowNoticeActionCb`).
        // 목록이 길어 640x480 에서는 본문이 넘치고 스크롤로 들어간다 — 정상이다 (모든 다이얼로그 공통 규칙).
        //
        // #781 — 4/4/4 → 6/6/6. 항목마다 키 줄과 설명 줄을 나눠 (줄바꿈된 줄이 왼쪽 끝에서 시작하던
        // 것을 없애려고) 목록이 길어졌다. 세 배율이 함께 늘었다.
        .{ .title = messages.config_notice_title, .message = notice_msg, .kind = .confirm, .standard_scroll_by_scale = .{ 15, 16, 15 } },
    };

    for (cases) |case| try expectFitsLogicalMinimum(case.title, case.message, case.kind, case.standard_scroll_by_scale);
}

test "#758 the title limit (messages.dialog_title_max_width) fits the 640x480 logical minimum" {
    // `messages.zig` 의 컴파일 가드가 제목을 이 한도로 막는다. 이 테스트는 그 한도의 **근거**다 —
    // 다이얼로그 치수 (여백 · 그림자 · 글꼴) 가 바뀌어 한도만큼의 제목이 더는 안 들어가면 여기서 실패한다.
    // 측정기가 `칸 폭 × 글자 폭` 이라 어느 한 칸 글자로 채워도 같다. 버튼이 둘인 confirm 도 함께 본다.
    const title = test_text.repeat("W", messages.dialog_title_max_width);
    try expectFitsLogicalMinimum(title, "x", .info, .{ 0, 0, 0 });
    try expectFitsLogicalMinimum(title, "x", .confirm, .{ 0, 0, 0 });
}

test "#721 prompt status widens the box up to the preferred width and wraps beyond it" {
    var prompt_buf: [256]u8 = undefined;
    const prompt_msg = try std.mem.print(&prompt_buf, messages.new_instance_hotkey_prompt_format, .{2});
    const m = testMetrics(100);
    const viewport = Size{ .w = 1280, .h = 800 };
    // #793 — 기본 폭은 글 영역 폭 그대로다.
    const room = m.preferred_w;
    // 가장 긴 후보 — 문구가 바뀌어도 테스트가 따라가게 후보 목록에서 고른다.
    var longest: []const u8 = "";
    for (hotkey_status.candidates) |c| {
        if (c.len > longest.len) longest = c;
    }
    const statusRows = struct {
        fn f(width: i32, measure: Measure) usize {
            var rows: usize = 0;
            for (hotkey_status.candidates) |c| rows = @max(rows, measureMessage(c, width, measure).rows);
            return rows;
        }
    }.f;

    // 기본 글꼴 — 가장 긴 후보가 기본 폭 안에 든다. 한 줄이고, 본문보다 길어서 창이 그
    // 문구만큼 넓어진다.
    const f = testFonts(100);
    const one = compute(messages.new_instance_title, prompt_msg, .prompt, m, f.body(), f.title(), viewport);
    try std.testing.expect(test_body_cw * @as(i32, @intCast(longest.len)) < room);
    try std.testing.expectEqual(test_body_cw * @as(i32, @intCast(longest.len)), one.status_wrap_width);
    try std.testing.expectEqual(@as(usize, 1), statusRows(one.status_wrap_width, f.body()));
    try std.testing.expect(one.size.w >= one.status_wrap_width + m.padding * 2 + m.shadow_margin * 2);
    try std.testing.expect(longestExplicitLineWidth(prompt_msg, f.body()) < one.status_wrap_width);

    // 넓은 글꼴 — 기본 폭을 넘는다. 그 폭에서 줄바꿈하고, 늘어난 줄만큼 창이 높다. 본문도
    // 같은 글꼴이라 함께 줄이 늘 수 있어, 높이 차이는 본문 줄 차이와 상태 줄 차이의 합이다.
    const wide = testFontsWithCellWidths(100, 15, 18);
    const wrapped = compute(messages.new_instance_title, prompt_msg, .prompt, m, wide.body(), wide.title(), viewport);
    try std.testing.expectEqual(room, wrapped.status_wrap_width);
    const rows = statusRows(room, wide.body());
    try std.testing.expect(rows > 1);
    const extra_rows = (wrapped.visible_message_rows - one.visible_message_rows) + (rows - 1);
    try std.testing.expectEqual(@as(i32, @intCast(extra_rows)) * m.body_cell_h, wrapped.size.h - one.size.h);

    // prompt 가 아니면 상태 칸이 없다.
    const info = compute(messages.new_instance_title, prompt_msg, .info, m, f.body(), f.title(), viewport);
    try std.testing.expectEqual(@as(i32, 0), info.status_wrap_width);
}

fn expectFitsLogicalMinimum(
    title: []const u8,
    message: []const u8,
    kind: Kind,
    standard_scroll_by_scale: [3]usize,
) !void {
    const scales = [_]u32{ 100, 170, 200 };
    for (scales, 0..) |scale_percent, scale_index| {
        const metric_cases = [_]Metrics{
            testMetrics(scale_percent),
            testWideCellMetrics(scale_percent),
        };
        const font_cases = [_]TestFonts{
            testFonts(scale_percent),
            testFontsWithCellWidths(scale_percent, 15, 18),
        };
        for (metric_cases, font_cases, 0..) |metrics, fonts, metric_index| {
            const layout = compute(
                title,
                message,
                kind,
                metrics,
                fonts.body(),
                fonts.title(),
                .{
                    .w = @divTrunc(640 * @as(i32, @intCast(scale_percent)), 100),
                    .h = @divTrunc(480 * @as(i32, @intCast(scale_percent)), 100),
                },
            );
            if (!layout.fits) {
                std.debug.print(
                    "dialog does not fit: title={s} scale={d}% body_cw={} size={}x{} rows={} wrap_px={} message_len={} preview={s}\n",
                    .{ title, scale_percent, fonts.body_cw, layout.size.w, layout.size.h, layout.message_rows, layout.wrap_width, message.len, message[0..@min(message.len, 80)] },
                );
            }
            try std.testing.expect(layout.fits);
            try std.testing.expect(layout.show_icon);
            // 표준 dialog font는 producer별 정확한 overflow 경계를 확인한다.
            // 보수적인 wide-cell 조건은 더 많은 wrap 행이 생길 수 있다.
            if (metric_index == 0 and standard_scroll_by_scale[scale_index] != layout.message_scroll_max) {
                // #758 — 어느 케이스 · 배율인지 적는다. 숫자만으로는 표의 어느 줄인지 몰라 찾아야 했다.
                std.debug.print("standard scroll mismatch: title={s} scale={d}% expected={d} found={d}\n", .{
                    title, scale_percent, standard_scroll_by_scale[scale_index], layout.message_scroll_max,
                });
            }
            if (metric_index == 0) try std.testing.expectEqual(standard_scroll_by_scale[scale_index], layout.message_scroll_max);
        }
    }
}

/// 테스트용 **고정폭** 측정기. 실기의 비례폭과 달리 `cell_w × display_width` 라
/// 고정폭 시절과 같은 값이 나온다 — 그래서 아래 기대값들이 그대로 유효하다 (#407).
fn fixedAdvance(ctx: *const anyopaque, cp: u21) i32 {
    const cell_w: *const i32 = @ptrCast(@alignCast(ctx));
    return cell_w.* * @as(i32, @intCast(display_width.codepointWidth(cp)));
}

const TestFonts = struct {
    body_cw: i32,
    title_cw: i32,

    fn body(self: *const TestFonts) Measure {
        return .{ .ctx = &self.body_cw, .advanceFn = fixedAdvance };
    }
    fn title(self: *const TestFonts) Measure {
        return .{ .ctx = &self.title_cw, .advanceFn = fixedAdvance };
    }
};

fn testScaleValue(v: i32, percent: u32) i32 {
    return @divTrunc(v * @as(i32, @intCast(percent)) + 99, 100);
}

/// #872 — 보통 글꼴의 글자 폭. 본문 20 px · 제목 24 px 의 0.6 em 이다 (예전 15 · 18 px 때는 9 · 11).
/// 넓은 글꼴 (15 · 18) 은 그대로 둔다 — 새 크기에서 0.75 em 이라 여전히 실제 라틴 글꼴보다 넓다
/// (DejaVu Sans 평균 0.55 em, 고정폭 0.6 em). 예전의 1 em 은 dialog 를 터미널 글꼴로 그리던 때의 값이다.
const test_body_cw = 12;
const test_title_cw = 15;

fn testFonts(scale_percent: u32) TestFonts {
    return testFontsWithCellWidths(scale_percent, test_body_cw, test_title_cw);
}

fn testFontsWithCellWidths(scale_percent: u32, body_cw: i32, title_cw: i32) TestFonts {
    return .{
        .body_cw = testScaleValue(body_cw, scale_percent),
        .title_cw = testScaleValue(title_cw, scale_percent),
    };
}

fn testMetrics(scale_percent: u32) Metrics {
    return testMetricsWithCellWidths(scale_percent, test_body_cw, test_title_cw);
}

fn testWideCellMetrics(scale_percent: u32) Metrics {
    return testMetricsWithCellWidths(scale_percent, 15, 18);
}

fn testMetricsWithCellWidths(scale_percent: u32, body_cell_w: i32, title_cell_w: i32) Metrics {
    _ = body_cell_w;
    _ = title_cell_w;
    const scale = struct {
        fn value(v: i32, percent: u32) i32 {
            return @divTrunc(v * @as(i32, @intCast(percent)) + 99, 100);
        }
    }.value;
    return .{
        // #872 — 실기 (`software_terminal.zig`) 와 같은 값이다. 줄 높이는 글자 20 · 24 px 의 1.1 배.
        .body_cell_h = scale(22, scale_percent),
        .title_cell_h = scale(27, scale_percent),
        .padding = scale(@intCast(ui_metrics.DIALOG_BODY_FONT_PT * 9 / 5), scale_percent),
        .shadow_margin = scale(24, scale_percent),
        .viewport_margin = scale(16, scale_percent),
        .icon_size = scale(@intCast(ui_metrics.DIALOG_ICON_SIZE_PT), scale_percent),
        .icon_gap = scale(@intCast(ui_metrics.DIALOG_ICON_GAP_PT), scale_percent),
        .button_w = scale(@intCast(ui_metrics.DIALOG_BUTTON_MIN_WIDTH_PT), scale_percent),
        .button_h = scale(@intCast(ui_metrics.DIALOG_BUTTON_HEIGHT_PT), scale_percent),
        .button_gap = scale(@intCast(ui_metrics.DIALOG_BODY_FONT_PT * 8 / 5), scale_percent),
        .preferred_w = scale(@intCast(ui_metrics.DIALOG_PREFERRED_WIDTH_PT), scale_percent),
        .max_w = scale(@intCast(ui_metrics.DIALOG_MAX_WIDTH_PT), scale_percent),
        .min_w = scale(@intCast(ui_metrics.DIALOG_MIN_WIDTH_PT), scale_percent),
        .prompt_min_w = scale(@intCast(ui_metrics.DIALOG_PROMPT_MIN_WIDTH_PT), scale_percent),
        .scrollbar_w = scale(10, scale_percent),
        .scrollbar_gap = scale(8, scale_percent),
    };
}

test "dialogs use overflow rows only when content exceeds viewport" {
    const ordinary = "TildaZ v0.6.1\n\nexe: /home/example/tildaz\nconfig: /home/example/config.json";
    const f = testFonts(100);
    const ordinary_layout = compute("About TildaZ", ordinary, .about, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 480 });
    try std.testing.expect(ordinary_layout.fits);
    try std.testing.expectEqual(@as(usize, 0), ordinary_layout.message_scroll_max);
    try std.testing.expectEqual(ordinary_layout.message_rows, ordinary_layout.visible_message_rows);

    const long_message = test_text.repeat("/home/" ++ test_text.repeat("x", 500) ++ "\n", 4);
    const overflow = compute("About TildaZ", long_message, .about, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 480 });
    try std.testing.expect(overflow.fits);
    try std.testing.expect(overflow.show_icon);
    try std.testing.expect(overflow.message_scroll_max > 0);
    try std.testing.expect(overflow.visible_message_rows < overflow.message_rows);
    // 여백 16 은 상자 기준이다 (#872).
    const shadow = testMetrics(100).shadow_margin * 2;
    try std.testing.expect(overflow.size.w - shadow <= 640 - 32);
    try std.testing.expect(overflow.size.h - shadow <= 480 - 32);

    const info_overflow = compute("TildaZ Error", long_message, .info, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 480 });
    try std.testing.expect(info_overflow.fits);
    try std.testing.expect(info_overflow.show_icon);
    try std.testing.expect(info_overflow.message_scroll_max > 0);

    const prompt_overflow = compute("TildaZ", long_message, .prompt, testMetrics(100), f.body(), f.title(), .{ .w = 640, .h = 480 });
    try std.testing.expect(prompt_overflow.fits);
    try std.testing.expect(prompt_overflow.show_icon);
    try std.testing.expect(prompt_overflow.message_scroll_max > 0);
}

test "dialogs use common preferred then maximum width in logical points" {
    const f = testFonts(100);
    const compact = compute(
        "Quit TildaZ?",
        "1 terminal tab is still running. Quit TildaZ?",
        .confirm,
        testMetrics(100),
        f.body(),
        f.title(),
        .{ .w = 1400, .h = 900 },
    );
    // #793 — 580 · 960 은 글 영역 폭이다. 창은 여백 · 그림자만큼 더 넓다.
    try std.testing.expect(compact.wrap_width <= @as(i32, @intCast(ui_metrics.DIALOG_PREFERRED_WIDTH_PT)));

    const message = test_text.repeat("x", 2000);
    const scales = [_]u32{ 100, 170, 200 };
    for (scales) |scale_percent| {
        const sf = testFonts(scale_percent);
        const layout = compute(
            "About TildaZ",
            message,
            .about,
            testMetrics(scale_percent),
            sf.body(),
            sf.title(),
            .{
                .w = @divTrunc(2200 * @as(i32, @intCast(scale_percent)), 100),
                // preferred 580pt에서는 넘지만 maximum 960pt에서는 자연
                // 높이로 들어오는 경계를 모든 scale에서 동일하게 만든다.
                .h = @divTrunc(650 * @as(i32, @intCast(scale_percent)), 100),
            },
        );
        const preferred = @divTrunc(@as(i32, @intCast(ui_metrics.DIALOG_PREFERRED_WIDTH_PT)) * @as(i32, @intCast(scale_percent)) + 99, 100);
        const maximum = @divTrunc(@as(i32, @intCast(ui_metrics.DIALOG_MAX_WIDTH_PT)) * @as(i32, @intCast(scale_percent)) + 99, 100);
        try std.testing.expect(layout.wrap_width > preferred);
        try std.testing.expect(layout.wrap_width <= maximum);
        // 창은 글 폭에 여백 · 그림자를 더한 만큼이다 (예전에는 창이 960 안에 들어야 했다).
        const m = testMetrics(scale_percent);
        try std.testing.expect(layout.size.w <= maximum + m.shadow_margin * 2 + m.padding * 2);
    }
}

test "#820 a message cut inside a character wraps without decoding a short sequence" {
    // 글이 글자 중간에서 끝나면 (`가` 의 앞 두 바이트) 예전에는 짧은 조각을 `utf8Decode` 에 넘겨
    // 길이별 함수의 첫 바이트 단언에 걸릴 수 있었다. 이제 잘린 글자는 U+FFFD 한 칸으로 센다.
    const f = testFonts(100);
    const msg = "abc" ++ "가"[0..2];
    var lines: WrappedLines = .{ .msg = msg, .max_width = 10_000, .measure = f.body() };
    try std.testing.expectEqualStrings(msg, lines.next().?);
    try std.testing.expect(lines.next() == null);
}

test "#793 the preferred width is the text area on an ample screen" {
    // 기본 폭을 넘는 한 줄 — 창이 화면을 넘지 않으니 기본 폭에서 줄바꿈한다. 그 폭이 글 영역 폭
    // (`preferred_w`) 그대로여야 한다. 예전에는 그림자 · 여백을 뺀 폭 (580pt 창에 글 약 520) 이었다.
    const f = testFonts(100);
    const m = testMetrics(100);
    const layout = compute("Some Settings Replaced", test_text.repeat("x", 200), .info, m, f.body(), f.title(), .{ .w = 1920, .h = 1080 });
    const chrome_w = m.shadow_margin * 2 + m.padding * 2;
    try std.testing.expectEqual(m.preferred_w, layout.wrap_width);
    // 창은 글 영역보다 넓다 — 예전 코드는 창 전체가 `preferred_w` 안이었다.
    try std.testing.expect(layout.size.w > m.preferred_w);
    try std.testing.expect(layout.size.w <= m.preferred_w + chrome_w);
}
