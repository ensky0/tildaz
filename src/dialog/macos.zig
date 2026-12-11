//! macOS 의 dialog 구현 — 두 path:
//!
//! 1. **NSAlert** (NSApp init 후): native TildaZ icon/modal panel은 유지하고,
//!    18pt title + orange separator + 15pt read-only NSTextView + 48pt native
//!    NSButton(AccessoryBar bezel, 15pt) action row를 모든 정상
//!    info/error/confirm/About/prompt에 사용한다.
//!    화면을 넘을 때만 본문 NSScrollView에 세로 scroller가 나타난다.
//! 2. **`osascript display dialog`** (NSApp init 전 fallback): config 에러
//!    같이 부트스트랩 실패 시. NSApp 무관 별도 process 라 항상 동작.
//!
//! `dialog.zig` 에서 comptime 으로 select. `markNSAppReady()` 를 host run
//! 안에서 한 번 호출 — 그 이후는 NSAlert path.
//!
//! 가시성 trick: 우리 NSWindow 가 popup level (101) 인데 NSAlert.runModal 의
//! panel 은 default modal level (8). 그대로면 alert 가 우리 윈도우 뒤에 가려.
//! `[alert window]` 의 setLevel 로 panel 을 popup+1 로 올리는 시도는 panel
//! lazy-create + runModal 내부 setup race 로 효과 없음 (실측). 또 `runModal`
//! 을 우회해 직접 panel 표시 + `runModalForWindow:` 부르는 패턴은 NSAlert 의
//! 내부 setup (panel 위치 / NSPanel default 버튼 hide / suppression off) 을
//! 통째 우회 → panel 깨짐 (실측).
//!
//! 결국 가장 안전한 우회: **alert 띄우는 동안 우리 NSWindow level 을 normal
//! (0) 로 낮추고 `runModal` 끝나면 popup (101) 복구**. alert 의 modal level
//! (8) 이 normal (0) 보다 높아 자연 위에 표시. NSAlert 내부 setup 모두 그대로.
//! 결합 (host window 알아야 함) 비용은 있지만 panel 시각이 표준.

const std = @import("std");
const Runtime = @import("../runtime.zig").Runtime;
const config = @import("../config.zig");
const physical_key = @import("../physical_key.zig");
const objc = @import("../macos_objc.zig");
const dialog = @import("../dialog.zig");
const hotkey_status = @import("../hotkey_status.zig");
const log = @import("../log.zig");
const messages = @import("../messages.zig");
const ui_metrics = @import("../ui_metrics.zig");
const dialog_fit = @import("../dialog_fit.zig");

var nsapp_ready: bool = false;
/// 우리 NSWindow (popup level) — alert 띄우는 동안만 normal level 로 낮춰야
/// alert 가 가려지지 않음. host 가 init 후 등록.
var host_window: objc.id = null;

/// host run() 의 NSApp setActivationPolicy 후 한 번 호출. 그 이후 dialog 가
/// NSAlert path 사용.
pub fn markNSAppReady() void {
    nsapp_ready = true;
}

/// host 의 NSWindow 등록. alert 띄우는 동안 popup → normal 로 낮춰서 alert 가
/// 그 위로 자연 표시되게.
pub fn setHostWindow(window: objc.id) void {
    host_window = window;
}

const NSPopUpMenuWindowLevel: c_int = 101;
const NSNormalWindowLevel: c_int = 0;

/// host window 를 popup → normal 로 잠깐 낮춰 modal alert 가 그 위에 표시되게.
/// caller 의 `runModal` 끝나면 popup 복구. host_window 가 null 이면 no-op.
fn lowerHostLevel() void {
    if (host_window == null) return;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(host_window, objc.sel("setLevel:"), NSNormalWindowLevel);
}
fn restoreHostLevel() void {
    if (host_window == null) return;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(host_window, objc.sel("setLevel:"), NSPopUpMenuWindowLevel);
}

fn sharedApp() objc.id {
    const NSApplication = objc.getClass("NSApplication");
    const shared = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    return shared(NSApplication, objc.sel("sharedApplication"));
}

/// #249 — 단일 버튼(OK 하나) alert 의 키보드 닫기. NSAlert 의 기본 동작만으론 두 가지가
/// 빠진다:
///   1. Esc: NSAlert 는 제목이 "Cancel" 인 버튼에만 Esc(`\x1b`)를 자동 부여하고 OK
///      하나짜리엔 안 묶는다([NSAlert.buttons]).
///   2. Enter: 보통 기본 버튼(OK)이 Return 을 받지만, About 처럼 selectable NSTextView
///      accessoryView 가 있으면 그 text view 가 first responder 라 Return 을 먼저 먹어
///      Enter 를 두 번 눌러야 닫힌다(NSButton 은 Full Keyboard Access 가 꺼져 있으면
///      first responder 가 안 돼 makeFirstResponder 로도 못 돌린다).
/// 그래서 runModal 동안 NSEvent local key monitor 를 달아 Esc(53)·Return(36)·키패드
/// Enter(76)를 *first responder 와 무관하게* 직접 가로채 `stopModalWithCode:` 로 닫는다.
/// 단일 버튼 alert 은 어느 키든 결과가 "닫기" 하나라 stopModal 로 충분(반환값 무시).
/// alert window 를 안 건드려 위치 race 없음. runModal 종료 후 removeMonitor: 로 해제.
///
/// [NSAlert.buttons]: https://developer.apple.com/documentation/appkit/nsalert/1532992-buttons
///
/// ObjC block 을 Zig 에서 직접 구성한다. captures 없는 *global* block 이라 isa 는
/// `_NSConcreteGlobalBlock`, flags 는 `BLOCK_IS_GLOBAL`. addLocalMonitor 내부의
/// Block_copy 는 global block 을 그대로 돌려주므로 정적 인스턴스로 안전하다.
const BlockDescriptor = extern struct {
    reserved: c_ulong = 0,
    size: c_ulong,
};
const DismissMonitorBlock = extern struct {
    isa: ?*const anyopaque,
    flags: c_int,
    reserved: c_int = 0,
    invoke: *const fn (*DismissMonitorBlock, objc.id) callconv(.c) objc.id,
    descriptor: *const BlockDescriptor,
};
extern const _NSConcreteGlobalBlock: anyopaque;
extern const NSFontWeightMedium: f64;
extern const NSFontWeightSemibold: f64;
const BLOCK_IS_GLOBAL: c_int = 1 << 28;
const NSEventMaskKeyDown: u64 = 1 << 10;
/// 수식키 변화 (`flagsChanged`) 의 마스크와 이벤트 종류 (#869).
const NSEventMaskFlagsChanged: u64 = 1 << 12;
const NSEventTypeFlagsChanged: c_ulong = 12;
const kVK_Return: u16 = 36;
const kVK_Escape: u16 = 53;
const kVK_KeypadEnter: u16 = 76;

const KeyboardDismissMode = enum {
    none,
    single,
    confirm,
};

var keyboard_dismiss_mode: KeyboardDismissMode = .none;

/// local monitor block 의 invoke — 닫기 키(Esc/Return/키패드 Enter)면 modal 종료 + 이벤트
/// 삼킴(null 반환), 아니면 그대로 통과(event 반환).
fn dismissMonitorInvoke(_: *DismissMonitorBlock, event: objc.id) callconv(.c) objc.id {
    if (event == null) return event;
    const keyCodeOf = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) u16);
    const code = keyCodeOf(event, objc.sel("keyCode"));
    if (code == kVK_Escape or code == kVK_Return or code == kVK_KeypadEnter) {
        const response: c_long = switch (keyboard_dismiss_mode) {
            .none => return event,
            .single => 1000,
            .confirm => if (code == kVK_Escape) 1001 else 1000,
        };
        const app = sharedApp();
        if (app != null) {
            const stopModal = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
            stopModal(app, objc.sel("stopModalWithCode:"), response);
        }
        return null;
    }
    return event;
}

var dismiss_block_descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(DismissMonitorBlock) };
var dismiss_block: DismissMonitorBlock = .{
    .isa = null, // 런타임에 _NSConcreteGlobalBlock 로 설정 (extern 주소는 comptime 불가).
    .flags = BLOCK_IS_GLOBAL,
    .reserved = 0,
    .invoke = &dismissMonitorInvoke,
    .descriptor = &dismiss_block_descriptor,
};

/// runModal 동안만 닫기 키를 가로채는 local monitor 등록. 반환값은 removeDismissMonitor 로 해제.
fn addDismissMonitor() objc.id {
    dismiss_block.isa = &_NSConcreteGlobalBlock;
    const NSEvent = objc.getClass("NSEvent");
    const add = objc.objcSend(fn (objc.Class, objc.SEL, u64, *DismissMonitorBlock) callconv(.c) objc.id);
    return add(NSEvent, objc.sel("addLocalMonitorForEventsMatchingMask:handler:"), NSEventMaskKeyDown, &dismiss_block);
}
fn removeDismissMonitor(monitor: objc.id) void {
    if (monitor == null) return;
    const NSEvent = objc.getClass("NSEvent");
    const rm = objc.objcSend(fn (objc.Class, objc.SEL, objc.id) callconv(.c) void);
    rm(NSEvent, objc.sel("removeMonitor:"), monitor);
}

var prompt_field: objc.id = null;
var prompt_status: objc.id = null;
var prompt_create_button: objc.id = null;
var prompt_capture_buf: [64]u8 = undefined;
var prompt_capture_len: usize = 0;
/// #869 — 캡처 칸에 지금 보이는 것과 마지막으로 본 수식키 상태. 수식키를 눌렀는지 뗐는지,
/// 뗄 때 칸을 건드려도 되는지를 가른다 (`hotkey_status.onModifiers`).
var prompt_field_kind: hotkey_status.FieldKind = .empty;
var prompt_modifiers: u32 = 0;
var prompt_validator: ?dialog.HotkeyValidator = null;
/// #869 — 창에 지금 보이는 글자의 사본. 검사 도구가 읽는 로그 줄 (`logPromptState`) 에만 쓴다.
/// 창을 직접 그려서 밖에서는 칸의 글자를 읽을 수 없다.
var prompt_shown_field_buf: [64]u8 = undefined;
var prompt_shown_field_len: usize = 0;
var prompt_shown_status_buf: [256]u8 = undefined;
var prompt_shown_status_len: usize = 0;
var prompt_shown_tone: hotkey_status.Tone = .notice;
var prompt_shown_accept: bool = false;

/// 캡처 창에 지금 보이는 것을 자세한 로그에 남긴다 (`log.logPromptState` — 검사 도구가 읽는다).
fn logPromptState() void {
    log.logPromptState(
        prompt_shown_field_buf[0..prompt_shown_field_len],
        @tagName(prompt_field_kind),
        prompt_shown_status_buf[0..prompt_shown_status_len],
        @tagName(prompt_shown_tone),
        prompt_shown_accept,
    );
}

/// 상태 줄을 비우고 primary 버튼을 막는다 — 고를 것이 없는 상태다.
fn clearPromptStatus() void {
    setPromptCreateEnabled(false);
    setPromptStatusText("");
    logPromptState();
}

fn updatePromptValidation() bool {
    if (prompt_capture_len == 0) {
        clearPromptStatus();
        return false;
    }
    const result = if (prompt_validator) |validator|
        validator.validate(prompt_capture_buf[0..prompt_capture_len])
    else
        dialog.HotkeyValidation.check_failed;
    return setPromptStatus(result);
}

/// 캡처 창의 상태 칸과 primary 버튼을 한 결과로 맞춘다. 반환 = primary 를 누를 수 있는가.
fn setPromptStatus(result: dialog.HotkeyValidation) bool {
    const available = hotkey_status.accepts(result);
    setPromptCreateEnabled(available);
    var status_buf: [256]u8 = undefined;
    const status = dialog.hotkeyValidationMessage(&status_buf, result);
    setPromptStatusTone(hotkey_status.tone(result));
    setPromptStatusText(status);
    logPromptState();
    return available;
}

/// #869 — 상태 문구의 색. 문제는 빨강, 안내는 본문 색 (`labelColor`) 이다.
fn setPromptStatusTone(status_tone: hotkey_status.Tone) void {
    prompt_shown_tone = status_tone;
    if (prompt_status == null) return;
    const NSColor = objc.getClass("NSColor");
    const getColor = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const name: [*:0]const u8 = switch (status_tone) {
        .problem => "systemRedColor",
        .notice => "labelColor",
    };
    const color = getColor(NSColor, objc.sel(name)) orelse return;
    const setColor = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setColor(prompt_status, objc.sel("setTextColor:"), color);
}

/// #919 — 상태 칸의 글자를 서식째 넣는다. 쓰임 줄 (`TildaZ 0: new_tab`) 은 이름만 굵게 그린다
/// (`hotkey_status.styledLine` — 세 OS 공통 규칙). 서식 있는 글자는 칸의 글꼴 · 색 · 가운데 맞춤을
/// 따르지 않아서 셋을 모두 글자에 붙인다. 글꼴 크기는 칸의 글꼴 (본문 크기) 에서 읽는다.
fn setStatusFieldText(field: objc.id, text: []const u8, status_tone: hotkey_status.Tone) void {
    const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const getClassObj = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const setObj = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    const regular = getObj(field, objc.sel("font")) orelse return;
    const pointSize = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
    const size = pointSize(regular, objc.sel("pointSize"));
    const NSFont = objc.getClass("NSFont");
    const boldOf = objc.objcSend(fn (objc.Class, objc.SEL, f64) callconv(.c) objc.id);
    const bold = boldOf(NSFont, objc.sel("boldSystemFontOfSize:"), size) orelse regular;
    const color = getClassObj(objc.getClass("NSColor"), objc.sel(switch (status_tone) {
        .problem => "systemRedColor",
        .notice => "labelColor",
    })) orelse return;
    const paragraph = getClassObj(objc.getClass("NSMutableParagraphStyle"), objc.sel("new")) orelse return;
    const setAlign = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
    setAlign(paragraph, objc.sel("setAlignment:"), 1); // NSTextAlignmentCenter

    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const raw = alloc(objc.getClass("NSMutableAttributedString"), objc.sel("alloc")) orelse return;
    const initStr = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) objc.id);
    const attributed = initStr(raw, objc.sel("initWithString:"), nsStringFromSlice(text)) orelse return;
    const Range = extern struct { location: usize, length: usize };
    const addAttr = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id, Range) callconv(.c) void);
    const whole: Range = .{ .location = 0, .length = std.unicode.calcUtf16LeLen(text) catch text.len };
    addAttr(attributed, objc.sel("addAttribute:value:range:"), nsStringFromSlice("NSFont"), regular, whole);
    addAttr(attributed, objc.sel("addAttribute:value:range:"), nsStringFromSlice("NSColor"), color, whole);
    addAttr(attributed, objc.sel("addAttribute:value:range:"), nsStringFromSlice("NSParagraphStyle"), paragraph, whole);
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const styled = hotkey_status.styledLine(line);
        if (styled.strong.len > 0) {
            const start = offset + (std.unicode.calcUtf16LeLen(styled.plain) catch styled.plain.len);
            const len = std.unicode.calcUtf16LeLen(styled.strong) catch styled.strong.len;
            addAttr(attributed, objc.sel("addAttribute:value:range:"), nsStringFromSlice("NSFont"), bold, .{ .location = start, .length = len });
        }
        offset += (std.unicode.calcUtf16LeLen(line) catch line.len) + 1;
    }
    setObj(field, objc.sel("setAttributedStringValue:"), attributed);
    const release = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);
    release(attributed, objc.sel("release"));
    release(paragraph, objc.sel("release"));
}

/// #869 — 캡처 창의 primary (버튼 · Return) 를 **창을 닫지 않고** 처리했는가. 키 이름 도구가
/// 이 길이다: 그 자리에서 복사하고 다음 키를 기다린다. false 면 호출자가 예전대로 창을 닫는다.
fn promptAcceptedInPlace() bool {
    const validator = prompt_validator orelse return false;
    if (validator.accept_fn == null) return false;
    // 잡힌 키가 없으면 아무 일도 하지 않는다 — 상태 칸의 안내 ("쓸 수 없는 키") 를 지우지 않는다.
    if (prompt_capture_len == 0) return true;
    if (!updatePromptValidation()) return true; // 누를 수 없는 상태 — 닫지도 않는다.
    _ = validator.acceptInPlace(prompt_capture_buf[0..prompt_capture_len]);
    _ = setPromptStatus(.copied);
    return true;
}

fn promptMonitorInvoke(_: *DismissMonitorBlock, event: objc.id) callconv(.c) objc.id {
    if (event == null) return null;
    // #869 — 수식키 변화 (`flagsChanged`). 키 이름 도구만 쓴다: 누른 순간 칸에 수식키를 보인다.
    // 규칙은 `hotkey_status.onModifiers` 가 정한다. 이벤트는 그대로 흘려보낸다.
    const typeOf = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    if (typeOf(event, objc.sel("type")) == NSEventTypeFlagsChanged) {
        const purpose_now: hotkey_status.Purpose = if (prompt_validator) |v| v.purpose else .new_instance;
        if (purpose_now == .identify) {
            const flagsNow = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
            const now = captureModifiers(flagsNow(event, objc.sel("modifierFlags")));
            const old = prompt_modifiers;
            prompt_modifiers = now;
            switch (hotkey_status.onModifiers(prompt_field_kind, old, now)) {
                .keep => {},
                .show => {
                    var buf: [32]u8 = undefined;
                    prompt_capture_len = 0;
                    setPromptFieldText(config.modifiersText(&buf, now));
                    prompt_field_kind = .modifiers;
                    _ = setPromptStatus(.modifiers_held);
                },
                .clear => {
                    prompt_capture_len = 0;
                    setPromptFieldText("");
                    prompt_field_kind = .empty;
                    clearPromptStatus();
                },
            }
        }
        return event;
    }
    const keyCodeOf = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) u16);
    const keycode = keyCodeOf(event, objc.sel("keyCode"));
    const app = sharedApp();
    const flagsOf = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const modifiers = captureModifiers(flagsOf(event, objc.sel("modifierFlags")));
    // #869 — Enter · Esc · Delete 는 창을 조작한다. 키 이름 도구는 수식키 없이 누를 때만 그렇고,
    // 수식키와 함께면 아래에서 이름으로 잡는다 (`hotkey_status.isControlKey`).
    const control_purpose: hotkey_status.Purpose = if (prompt_validator) |v| v.purpose else .new_instance;
    if (hotkey_status.isControlKey(control_purpose, modifiers)) {
        if (keycode == kVK_Escape) {
            if (app != null) {
                const stopModal = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
                stopModal(app, objc.sel("stopModalWithCode:"), 1001);
            }
            return null;
        }
        if (keycode == kVK_Return or keycode == kVK_KeypadEnter) {
            if (promptAcceptedInPlace()) return null;
            if (updatePromptValidation() and app != null) {
                const stopModal = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
                stopModal(app, objc.sel("stopModalWithCode:"), 1000);
            }
            return null;
        }
        if (keycode == 51) { // kVK_Delete
            prompt_capture_len = 0;
            prompt_field_kind = .empty;
            setPromptFieldText("");
            _ = updatePromptValidation();
            return null;
        }
    }
    // #869 — 받는 키는 창의 쓰임새가 정한다 (새 인스턴스 · 키 이름 도구).
    const purpose: hotkey_status.Purpose = if (prompt_validator) |v| v.purpose else .new_instance;
    // macOS 의 keyCode 는 자리다 — 라벨 이름이 없는 키는 그 자리로 이름을 낸다.
    switch (config.captureKey(&prompt_capture_buf, keycode, modifiers, physical_key.fromMacKeyCode(keycode), purpose)) {
        .name => |captured| {
            prompt_capture_len = captured.len;
            prompt_field_kind = .name;
            setPromptFieldText(captured);
            _ = updatePromptValidation();
        },
        // 수식키는 keyDown 으로 오지 않는다 — `flagsChanged` 가 따로 알린다 (위).
        .ignore, .modifier => {},
        .unsupported => {
            // 무슨 키였는지는 보여 준다 — 칸이 비면 눌린 것인지조차 알 수 없다. 음량 키는
            // Linux · Windows 와 같은 이름으로 보인다 (`config.macUnnamedKeyLabel`). macOS 는 키
            // 이름을 주는 API 가 없어 나머지는 키 코드를 적는다. `prompt_capture_len` 은 0 으로
            // 둔다 — 칸의 글자는 config 이름이 아니라서 고를 수 없다.
            prompt_capture_len = 0;
            prompt_field_kind = .unusable;
            var name_buf: [32]u8 = undefined;
            const key_name = config.macUnnamedKeyLabel(keycode) orelse
                (std.mem.print(&name_buf, messages.key_tool_unnamed_key_format, .{keycode}) catch "");
            // 누르고 있는 수식키를 앞에 붙인다 (`ctrl+key code 10`) — `config.unusableKeyText`.
            var shown_buf: [96]u8 = undefined;
            setPromptFieldText(config.unusableKeyText(&shown_buf, modifiers, key_name));
            _ = setPromptStatus(.unsupported_key);
        },
    }
    return null;
}

/// `NSEvent.modifierFlags` → `config.CAPTURE_MOD_*`.
fn captureModifiers(flags: c_ulong) u32 {
    var modifiers: u32 = 0;
    if ((flags & (1 << 19)) != 0) modifiers |= config.CAPTURE_MOD_ALT;
    if ((flags & (1 << 18)) != 0) modifiers |= config.CAPTURE_MOD_CTRL;
    if ((flags & (1 << 17)) != 0) modifiers |= config.CAPTURE_MOD_SHIFT;
    if ((flags & (1 << 20)) != 0) modifiers |= config.CAPTURE_MOD_PRIMARY;
    return modifiers;
}

var prompt_monitor_descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(DismissMonitorBlock) };
var prompt_monitor_block: DismissMonitorBlock = .{
    .isa = null,
    .flags = BLOCK_IS_GLOBAL,
    .reserved = 0,
    .invoke = &promptMonitorInvoke,
    .descriptor = &prompt_monitor_descriptor,
};

fn addPromptMonitor() objc.id {
    prompt_monitor_block.isa = &_NSConcreteGlobalBlock;
    const NSEvent = objc.getClass("NSEvent");
    const add = objc.objcSend(fn (objc.Class, objc.SEL, u64, *DismissMonitorBlock) callconv(.c) objc.id);
    // #869 — 수식키 변화도 받는다. 키 이름 도구가 "수식키만 누르고 있다" 를 알리는 데 쓴다.
    return add(NSEvent, objc.sel("addLocalMonitorForEventsMatchingMask:handler:"), NSEventMaskKeyDown | NSEventMaskFlagsChanged, &prompt_monitor_block);
}

fn setPromptFieldText(text: []const u8) void {
    prompt_shown_field_len = @min(text.len, prompt_shown_field_buf.len);
    @memcpy(prompt_shown_field_buf[0..prompt_shown_field_len], text[0..prompt_shown_field_len]);
    if (prompt_field == null) return;
    const set = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    set(prompt_field, objc.sel("setStringValue:"), nsStringFromSlice(text));
}

fn setPromptStatusText(text: []const u8) void {
    prompt_shown_status_len = @min(text.len, prompt_shown_status_buf.len);
    @memcpy(prompt_shown_status_buf[0..prompt_shown_status_len], text[0..prompt_shown_status_len]);
    if (prompt_status == null) return;
    setStatusFieldText(prompt_status, text, prompt_shown_tone);
    const redraw = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    redraw(prompt_status, objc.sel("setNeedsDisplay:"), true);
}

/// #249 — alert 가 key window 가 아니면 강제로 key 로 승격한다(이미 key 면 no-op).
/// 키보드는 *key window* 로만 가는데, 키 입력에 두 갈래가 있다:
///   - Esc: 우리 local monitor 가 앱 이벤트 스트림에서 가로채 key window 와 *무관* 하게 동작.
///   - Enter: NSAlert 기본 버튼(OK/Quit)의 Return 응답이라 alert 가 *key 여야만* 동작.
/// 그래서 alert 가 key 가 아니면 "Esc 는 되는데 Enter 만 안 되는" 증상이 난다. alert 가
/// key 가 못 되는 경우: ① startup 권한창(앱이 백그라운드 launch 직후라 active 아님) ②
/// 앱이 어떤 이유로 frontmost 를 놓친 상태. 단순 `activateIgnoringOtherApps:` 는 background
/// 앱에서 거부되므로, 창을 직접 앞으로 내미는 makeKeyAndOrderFront 로 활성화한다 — 이게
/// background accessory 앱의 *정당한* 활성화 경로라 앱이 active 가 되고 alert 가 key 가
/// 된다(이어서 activate 도 호출해 frontmost 확정). `runModal` *전* 이 아니라 modal 루프
/// (`NSModalPanelRunLoopMode`) 안 = 중앙배치 *후* 라 위치 race 도 없다.
fn dialogForceKeyFn(_: objc.id, _: objc.SEL, alert: objc.id) callconv(.c) void {
    forceAlertKey(alert);
}

fn forceAlertKey(alert: objc.id) void {
    if (alert == null) return;
    const getWin = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const w = getWin(alert, objc.sel("window")) orelse return;
    const isKey = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) bool);
    if (isKey(w, objc.sel("isKeyWindow"))) return; // 이미 key — 런타임 정상 경로는 무변경.
    const mkf = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    mkf(w, objc.sel("makeKeyAndOrderFront:"), null);
    const app = sharedApp();
    if (app != null) {
        const act = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
        act(app, objc.sel("activateIgnoringOtherApps:"), true);
    }
}
var force_key_instance: objc.id = null;

/// #801 — `runModalOverHost` 가 돌리는 alert. 모든 NSAlert 다이얼로그가 그 함수를 지나므로 이것이
/// 곧 "다이얼로그가 떠 있는가" 다. `osascript` fallback 은 다른 프로세스라 세지 않는다.
var g_modal_alert: objc.id = null;

pub fn isOpen() bool {
    return g_modal_alert != null;
}

/// event tap 은 `kCFRunLoopCommonModes` 라 `runModal` 안에서도 불린다 — 그 자리에서 alert 를
/// key 로 올린다 (`dialogForceKeyFn` 과 같은 호출).
///
/// 숨은 터미널을 띄운 직후에도 불린다 (host 의 `toggleWindow`). `showWindow` 가 창을 popup level
/// 로 되돌려 alert 를 덮으므로, `runModalOverHost` 처럼 다시 normal 로 낮춘다. 낮춘 level 은 그
/// 함수의 `restoreHostLevel` 이 모달이 끝날 때 되돌린다.
pub fn bringToFront() void {
    if (g_modal_alert == null) return;
    lowerHostLevel();
    forceAlertKey(g_modal_alert);
}

fn dialogBodyCanBecomeKeyView(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return false;
}

var dialog_body_text_view_class: ?objc.Class = null;

/// #794 — 다이얼로그 본문용 NSTextView. 키보드 포커스 대상 (key view) 이 되지 않는다는 것만 다르다.
///
/// 모달 창이 뜰 때 macOS 의 포커스 시스템이 첫 key view 에 포커스를 주고 그 보기가 보이게 스크롤한다
/// (`-[NSApplication _orderFrontModalWindow:]` → `-[NSFocusController initializeKeyViewLoop]` →
/// `-[NSFocusController _tryToScrollForUpdateContext:]` → `-[NSClipView _scrollRectToVisible:…]`,
/// 2026-10-19 · macOS 27.0.1 lldb 로 확인). 본문이 스크롤 칸보다 크면 그 보기를 가운데로 맞추느라
/// 첫 줄이 가려진 채 열렸다 (504pt 본문 · 474.5pt 칸 → 14.5pt 아래). key view 가 아니면 포커스가 OK
/// 버튼으로 가서 그 스크롤이 일어나지 않는다. 마우스 선택 · 자동 복사는 key view 와 무관하다.
/// Enter · Esc 는 별도 감시자 (`addDismissMonitor`) 가 처리해 포커스 자리와 상관없다.
fn dialogBodyTextViewClass() objc.Class {
    if (dialog_body_text_view_class) |cls| return cls;
    const NSTextView = objc.getClass("NSTextView");
    const cls = objc.objc_allocateClassPair(NSTextView, "TildazDialogBodyTextView", 0) orelse return NSTextView;
    _ = objc.class_addMethod(cls, objc.sel("canBecomeKeyView"), @ptrCast(&dialogBodyCanBecomeKeyView), "B@:");
    objc.objc_registerClassPair(cls);
    dialog_body_text_view_class = cls;
    return cls;
}
/// `dialogForceKeyFn` 을 modal 루프 안에서 실행되도록 예약(중앙배치 후). 0 / 0.1s 두 시점에
/// idempotent 하게 — 비동기 activate 가 한 번에 적용 안 될 때 대비(이미 key 면 둘 다 no-op).
fn scheduleForceKey(alert: objc.id) void {
    if (force_key_instance == null) {
        const NSObject = objc.getClass("NSObject");
        const cls = objc.objc_allocateClassPair(NSObject, "TildazDialogKeyer", 0) orelse return;
        _ = objc.class_addMethod(cls, objc.sel("forceKey:"), @ptrCast(&dialogForceKeyFn), "v@:@");
        objc.objc_registerClassPair(cls);
        const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
        const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        force_key_instance = init_obj(alloc(cls, objc.sel("alloc")) orelse return, objc.sel("init"));
    }
    const NSArray = objc.getClass("NSArray");
    const arrayWith = objc.objcSend(fn (objc.Class, objc.SEL, objc.id) callconv(.c) objc.id);
    const modes = arrayWith(NSArray, objc.sel("arrayWithObject:"), objc.nsString("NSModalPanelRunLoopMode"));
    const perform = objc.objcSend(fn (objc.id, objc.SEL, objc.SEL, objc.id, f64, objc.id) callconv(.c) void);
    const delays = [_]f64{ 0.0, 0.1 };
    for (delays) |d| {
        perform(force_key_instance, objc.sel("performSelector:withObject:afterDelay:inModes:"), objc.sel("forceKey:"), alert, d, modes);
    }
}
/// runModal 종료 후 아직 안 fire 한 forceKey 예약을 취소 — 다음 다이얼로그(다른 alert)로
/// stale 참조가 새지 않게.
fn cancelForceKey() void {
    if (force_key_instance == null) return;
    const NSObject = objc.getClass("NSObject");
    const cancel = objc.objcSend(fn (objc.Class, objc.SEL, objc.id) callconv(.c) void);
    cancel(NSObject, objc.sel("cancelPreviousPerformRequestsWithTarget:"), force_key_instance);
}

/// 새 NSAlert 인스턴스 (alloc + init). null 반환은 caller 가 fail-soft 로 무시.
fn newAlert() ?objc.id {
    const NSAlert = objc.getClass("NSAlert");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const a = alloc(NSAlert, objc.sel("alloc")) orelse return null;
    const alert = init_obj(a, objc.sel("init")) orelse return null;

    // 모든 안내·오류·확인·prompt·About이 system severity icon 대신 bundle의
    // TildaZ icon을 사용한다. 각 entry가 모두 newAlert()를 거치므로 단일 지점.
    setAlertIcon(alert, applicationIcon());
    return alert;
}

fn applicationIcon() objc.id {
    const app = sharedApp();
    if (app == null) return null;
    const getIcon = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    return getIcon(app, objc.sel("applicationIconImage"));
}

fn setAlertIcon(alert: objc.id, icon: objc.id) void {
    const setIcon = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setIcon(alert, objc.sel("setIcon:"), icon);
}

/// NSAlert 의 `setMessageText:`. nil-safe.
fn setMessage(alert: objc.id, text: []const u8) void {
    const setText = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setText(alert, objc.sel("setMessageText:"), nsStringFromSlice(text));
}

/// NSAlert 의 `setInformativeText:`. nil-safe.
fn setInformative(alert: objc.id, text: []const u8) void {
    const setText = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setText(alert, objc.sel("setInformativeText:"), nsStringFromSlice(text));
}

/// NSAlert 의 `addButtonWithTitle:` — branded content 생성 실패 시 native fallback,
/// 그리고 NSAlert 자체 modal button model을 유지하는 데 사용한다. Branded 성공
/// 시 이 button들은 hidden 처리하고 accessory의 40pt native NSButton만 표시한다.
fn addButton(alert: objc.id, title: []const u8) objc.id {
    const add = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) objc.id);
    return add(alert, objc.sel("addButtonWithTitle:"), nsStringFromSlice(title));
}

fn setNativeButtonsHidden(alert: objc.id, hidden: bool) void {
    const get_buttons = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const buttons = get_buttons(alert, objc.sel("buttons")) orelse return;
    const get_count = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) usize);
    const count = get_count(buttons, objc.sel("count"));
    const obj_at = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) objc.id);
    const set_hidden = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    for (0..count) |i| {
        const button = obj_at(buttons, objc.sel("objectAtIndex:"), i) orelse continue;
        set_hidden(button, objc.sel("setHidden:"), hidden);
    }
}

/// #655 — **창을 닫지 않는** 버튼의 응답 코드. 다른 코드는 모두 modal 을 끝낸다.
const dialog_inline_response: c_long = 1002;
/// 그 버튼을 눌렀을 때 실행할 일. modal 이 한 번에 하나라 전역 하나로 충분하다.
var dialog_inline_action: ?*const fn () void = null;

fn dialogActionPressed(_: objc.id, _: objc.SEL, sender: objc.id) callconv(.c) void {
    if (sender == null) return;
    const get_tag = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    const response = get_tag(sender, objc.sel("tag"));

    // 창을 **그대로 둔다.** config 안내의 `Open Config` 가 이 길인데, 목록을 보면서
    // 파일을 고쳐야 하므로 편집기를 띄우자마자 목록이 사라지면 안 된다. 창은
    // `확인` · Esc 로만 닫힌다.
    if (response == dialog_inline_response) {
        if (dialog_inline_action) |run| run();
        return;
    }

    // #869 — 키 이름 도구의 `Copy`. 복사하고 창을 그대로 둔다.
    if (response == 1000 and promptAcceptedInPlace()) return;

    const app = sharedApp();
    if (app == null) return;
    const stop_modal = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
    stop_modal(app, objc.sel("stopModalWithCode:"), response);
}

var dialog_action_target_class: ?objc.Class = null;
var dialog_action_target_instance: objc.id = null;

fn dialogActionTarget() ?objc.id {
    if (dialog_action_target_instance != null) return dialog_action_target_instance;
    if (dialog_action_target_class == null) {
        const NSObject = objc.getClass("NSObject");
        const cls = objc.objc_allocateClassPair(NSObject, "TildazDialogActionTarget", 0) orelse return null;
        if (!objc.class_addMethod(cls, objc.sel("dialogActionPressed:"), @ptrCast(&dialogActionPressed), "v@:@")) return null;
        objc.objc_registerClassPair(cls);
        dialog_action_target_class = cls;
    }
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    dialog_action_target_instance = init_obj(alloc(dialog_action_target_class.?, objc.sel("alloc")) orelse return null, objc.sel("init")) orelse return null;
    return dialog_action_target_instance;
}

const NSAlertStyleWarning: c_long = 0;
const NSAlertStyleInformational: c_long = 1;

fn setStyle(alert: objc.id, style: c_long) void {
    const set = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
    set(alert, objc.sel("setAlertStyle:"), style);
}

fn alertStyleFor(severity: dialog.Severity) c_long {
    return switch (severity) {
        .info => NSAlertStyleInformational,
        // Apple의 critical style은 caution icon에 app icon을 badge한다. Branded
        // error는 title/body로 severity를 전달하고 warning style을 사용해
        // standalone TildaZ icon을 보존한다.
        .err => NSAlertStyleWarning,
    };
}

test "macOS branded error avoids the critical caution badge" {
    try std.testing.expectEqual(NSAlertStyleInformational, alertStyleFor(.info));
    try std.testing.expectEqual(NSAlertStyleWarning, alertStyleFor(.err));
}

/// host window level 을 잠깐 normal 로 낮춰 alert 가 위에 표시되게 한 뒤 `runModal`
/// 호출. 끝나면 popup level 로 복구. 결과 modal response 반환.
///
/// 포커스(alert 가 key window 가 되는 것)는 `scheduleForceKey` 한 곳이 책임진다 — accessory
/// 앱은 active 가 아니면 alert 가 key 가 못 돼 키보드를 못 받기 때문(#249).
/// `keyboard_mode`가 single/confirm이면 runModal 동안 local monitor가 first
/// responder와 무관하게 Enter/Esc를 정확한 modal response로 변환한다. Prompt는
/// key capture monitor가 같은 역할을 하므로 none을 사용한다.
fn runModalOverHost(alert: objc.id, keyboard_mode: KeyboardDismissMode) c_long {
    g_modal_alert = alert;
    defer g_modal_alert = null;
    lowerHostLevel();
    defer restoreHostLevel();
    // #249 — alert 가 key 가 아니면(권한창 등) 키보드를 못 받으므로 modal 루프 안에서 key 로
    // 승격. 이미 key 인 런타임 다이얼로그는 dialogForceKeyFn 이 no-op.
    scheduleForceKey(alert);
    defer cancelForceKey();
    keyboard_dismiss_mode = keyboard_mode;
    defer keyboard_dismiss_mode = .none;
    const monitor: objc.id = if (keyboard_mode != .none) addDismissMonitor() else null;
    defer if (keyboard_mode != .none) removeDismissMonitor(monitor);
    const runModal = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    return runModal(alert, objc.sel("runModal"));
}

pub fn show(rt: Runtime, severity: dialog.Severity, title: []const u8, message: []const u8) void {
    if (nsapp_ready) {
        showNSAlert(severity, title, message);
    } else {
        showOsascript(rt, severity, title, message);
    }
}

/// NSAlert.runModal — 표준 path 그대로. NSAlert 내부 setup (panel 위치 중앙
/// 정렬 / NSPanel default 버튼 hide / suppression button off) 모두 보존.
/// 가시성은 `runModal` 호출 *직전* 우리 NSWindow level 을 normal 로 낮추고
/// runModal 종료 후 popup 복구하는 우회로 처리 (헤더 주석 참고).
fn showNSAlert(severity: dialog.Severity, title: []const u8, message: []const u8) void {
    const alert = newAlert() orelse return;
    setMessage(alert, title);
    _ = addButton(alert, messages.button_ok);
    setStyle(alert, alertStyleFor(severity));
    const actions = [_]DialogAction{.{ .title = messages.button_ok, .response = 1000, .key_equivalent = "\r" }};
    _ = attachBrandedContent(alert, title, message, 0, dialog_min_accessory_w, actions[0..]);
    _ = runModalOverHost(alert, .single);
}

const NSAlertRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
const NSAlertSize = extern struct { w: f64, h: f64 };
const NSAlertRange = extern struct { location: usize, length: usize };

const BrandedHeaderGeometry = struct {
    separator_y: f64,
    separator_h: f64,
    title_y: f64,
    title_h: f64,
    total_h: f64,
};

fn brandedHeaderGeometry(body_top: f64) BrandedHeaderGeometry {
    const separator_h: f64 = @floatFromInt(ui_metrics.DIALOG_SEPARATOR_THICKNESS_PT);
    const separator_row_h: f64 = @floatFromInt(ui_metrics.DIALOG_BODY_FONT_PT + 8);
    const title_h: f64 = @floatFromInt(ui_metrics.DIALOG_TITLE_FONT_PT + 8);
    const separator_y = body_top + (separator_row_h - separator_h) / 2.0;
    const title_y = body_top + separator_row_h;
    return .{
        .separator_y = separator_y,
        .separator_h = separator_h,
        .title_y = title_y,
        .title_h = title_h,
        .total_h = title_y + title_h,
    };
}

test "macOS branded dialog header uses common logical point metrics" {
    const header = brandedHeaderGeometry(100.0);
    try std.testing.expectEqual(@as(f64, 2.0), header.separator_h);
    try std.testing.expect(header.separator_y >= 100.0);
    try std.testing.expect(header.separator_y + header.separator_h <= header.title_y);
    try std.testing.expectEqual(@as(f64, 26.0), header.title_h);
    try std.testing.expectEqual(header.title_y + header.title_h, header.total_h);
}

fn dialogTextNaturalSize(tv: objc.id, layout_manager: objc.id, text_container: objc.id, minimum: NSAlertSize) NSAlertSize {
    if (layout_manager == null or text_container == null) return minimum;
    const ensureLayout = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    ensureLayout(layout_manager, objc.sel("ensureLayoutForTextContainer:"), text_container);
    const usedRect = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) NSAlertRect);
    const used = usedRect(layout_manager, objc.sel("usedRectForTextContainer:"), text_container);
    const getSize = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertSize);
    const inset = getSize(tv, objc.sel("textContainerInset"));
    return .{
        .w = @max(minimum.w, @ceil(used.w + inset.w * 2.0)),
        .h = @max(minimum.h, @ceil(used.h + inset.h * 2.0)),
    };
}

const dialog_screen_horizontal_margin_pt: f64 = 96.0;

extern "AppKit" const NSFontAttributeName: objc.id;

/// #795 — 본문에서 가장 긴 줄의 폭 (줄 조각 여백 · 안쪽 여백 포함). 본문 보기 (`NSTextView`) 의
/// 레이아웃에서 읽지 않고 줄마다 같은 글꼴로 직접 잰다. `usedRectForTextContainer:` 는 본문이
/// `\n` 으로 끝나면 컨테이너 폭 전체를 돌려주고, 처음 잴 때도 한 번 그랬다 (2026-10-19 · macOS
/// 27.0.1 실측 — 시작 안내 · About 이 늘 기본 폭에서 접혔고, 짧은 확인창은 하한까지 안 좁아졌다).
fn dialogLongestLineWidth(body: []const u8, font: objc.id, tv: objc.id, text_container: objc.id) f64 {
    // 글꼴이 없으면 잴 수 없다 — 최대 폭보다 큰 값을 돌려 기본 폭에서 접게 한다 (`dialog_fit` 규칙 2).
    if (font == null) return std.math.floatMax(f64);
    const NSDictionary = objc.getClass("NSDictionary");
    const dictWith = objc.objcSend(fn (objc.Class, objc.SEL, objc.id, objc.id) callconv(.c) objc.id);
    const attrs = dictWith(NSDictionary, objc.sel("dictionaryWithObject:forKey:"), font, NSFontAttributeName);
    const sizeWith = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) NSAlertSize);
    var longest: f64 = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const text = nsStringFromSlice(line) orelse continue;
        longest = @max(longest, sizeWith(text, objc.sel("sizeWithAttributes:"), attrs).w);
    }
    const getFloat = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
    const padding = if (text_container != null) getFloat(text_container, objc.sel("lineFragmentPadding")) else 0;
    const getSize = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertSize);
    const inset = getSize(tv, objc.sel("textContainerInset"));
    return @ceil(longest + padding * 2.0 + inset.w * 2.0);
}

/// #795 — 스크롤할 때 세로 scroller 가 글 자리를 차지하는 폭. 이 스크롤 보기의 scroller 방식
/// (`scrollerStyle` — 시스템 설정 "스크롤 막대 보기" 와 입력 장치가 정한다) 으로 AppKit 에 물어,
/// scroller 가 있을 때와 없을 때의 글 폭 차이를 쓴다
/// (`+[NSScrollView contentSizeForFrameSize:horizontalScrollerClass:verticalScrollerClass:borderType:controlSize:scrollerStyle:]`).
/// 겹쳐 뜨는 scroller 는 자리를 차지하지 않아 0 이 나온다.
fn dialogVerticalScrollerWidth(scroll: objc.id) f64 {
    if (scroll == null) return 0;
    const getStyle = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) isize);
    const style = getStyle(scroll, objc.sel("scrollerStyle"));
    const NSScrollView = objc.getClass("NSScrollView");
    const NSScroller = objc.getClass("NSScroller");
    const contentSizeFor = objc.objcSend(fn (objc.Class, objc.SEL, NSAlertSize, ?objc.Class, ?objc.Class, usize, usize, isize) callconv(.c) NSAlertSize);
    const sel = objc.sel("contentSizeForFrameSize:horizontalScrollerClass:verticalScrollerClass:borderType:controlSize:scrollerStyle:");
    const frame = NSAlertSize{ .w = 1000, .h = 1000 };
    // NSNoBorder (0) · NSControlSizeRegular (0) — 본문 스크롤 보기 설정과 같다.
    const with = contentSizeFor(NSScrollView, sel, frame, null, NSScroller, 0, 0, style);
    const without = contentSizeFor(NSScrollView, sel, frame, null, null, 0, 0, style);
    return @max(0, without.w - with.w);
}

/// #795 — 세 OS 공통 하한 (`ui_metrics`). 예전에는 호출부마다 320 · 360 리터럴이었다.
const dialog_min_accessory_w: f64 = @floatFromInt(ui_metrics.DIALOG_MIN_WIDTH_PT);
const dialog_prompt_min_accessory_w: f64 = @floatFromInt(ui_metrics.DIALOG_PROMPT_MIN_WIDTH_PT);

fn dialogMaxAccessoryWidth(visible_frame_w: f64) f64 {
    const common_max: f64 = @floatFromInt(ui_metrics.DIALOG_MAX_WIDTH_PT);
    return @max(1.0, @min(common_max, visible_frame_w - dialog_screen_horizontal_margin_pt));
}

fn dialogPreferredAccessoryWidth(visible_frame_w: f64) f64 {
    const common_preferred: f64 = @floatFromInt(ui_metrics.DIALOG_PREFERRED_WIDTH_PT);
    return @min(common_preferred, dialogMaxAccessoryWidth(visible_frame_w));
}

fn dialogBodyNeedsScroller(natural_h: f64, maximum_h: f64) bool {
    return natural_h > maximum_h;
}

/// 본문이 쓸 수 있는 화면 세로 비율의 상한.
///
/// 예전에는 이 상한이 **없었다** — 남은 화면 전부 (`visible_frame.h - base - reserved`)
/// 를 본문에 줬고, 주석은 *"화면 비율 상수로 일찍 자르지 않아 큰 화면에서는 자연 높이를
/// 더 많이 보존한다"* 고 적어 두었다. 그 의도가 뒤집힌 자리가 #655 다: config 안내가
/// 45 줄이 되자 본문 한도가 **1059pt / 화면 1320pt** 라 820pt 짜리 목록이 "들어간다" 고
/// 판정됐다. 스크롤러는 `natural_h > maximum_h` 일 때만 나오므로 **나오지 않았고**,
/// 다이얼로그가 화면의 80% 를 덮었다 (실측).
///
/// 모달 경고창은 화면을 덮는 물건이 아니다. 넘치면 **잘라서 스크롤**하는 것이 맞고,
/// 그래야 목록을 하나도 잃지 않으면서 창이 읽을 만한 크기로 남는다.
/// 값은 [`ui_metrics.DIALOG_BODY_MAX_SCREEN_PERCENT`](../ui_metrics.zig) 한 곳에 있다 —
/// Linux · Windows 도 같은 규칙을 쓰므로 세 host 가 갈리면 안 된다 (#655 Linux 회차에서
/// 이 상한이 macOS 에만 있어 Linux 가 화면의 95.5 % 를 덮고 있던 것이 드러났다).
const dialog_body_max_screen_ratio: f64 =
    @as(f64, @floatFromInt(ui_metrics.DIALOG_BODY_MAX_SCREEN_PERCENT)) / 100.0;

fn dialogBodyMaxHeight(visible_frame_h: f64, base_alert_h: f64, reserved_h: f64) f64 {
    const remaining = visible_frame_h - base_alert_h - reserved_h - 32.0;
    return @max(32.0, @min(remaining, visible_frame_h * dialog_body_max_screen_ratio));
}

/// 본문 · 제목 · 구분선을 상자 가장자리에서 띄우는 여백. 예전에는 셋 다 `x = 0` 에
/// 전체 폭으로 놓여 **글자가 창에 붙어 있었다** (#655 실기 지적).
const dialog_content_pad_pt: f64 = 20.0;
/// 제목 위 여백. 없으면 NSAlert 이 그리는 앱 아이콘과 제목이 **겹친다** — 본문이 짧을
/// 때는 AppKit 이 알아서 띄워 주지만, 본문이 길어지면 제목이 상자 맨 위로 올라붙는다.
const dialog_content_top_pad_pt: f64 = 16.0;

test "#655 본문 높이는 화면 비율 상한에 걸린다 — 안 그러면 스크롤이 안 나온다" {
    // 실측값 (5120x2880 외장 모니터, logical 1320pt): 예전 식이면 1059pt 가 나와
    // 820pt 짜리 45 줄 목록이 스크롤 없이 화면을 덮었다.
    const max_h = dialogBodyMaxHeight(1320.0, 116.0, 113.0);
    try std.testing.expectEqual(@as(f64, 660.0), max_h);
    try std.testing.expect(dialogBodyNeedsScroller(820.0, max_h));

    // 작은 화면에서는 남은 높이가 비율보다 작다 — 그쪽이 이긴다.
    try std.testing.expectEqual(@as(f64, 219.0), dialogBodyMaxHeight(480.0, 116.0, 113.0));

    // 짧은 본문은 예전과 똑같이 스크롤러가 없다 (#237 — 불필요한 scroller 금지).
    try std.testing.expect(!dialogBodyNeedsScroller(120.0, max_h));
}

test "macOS dialog width uses the common cap and preserves screen margins" {
    try std.testing.expectEqual(@as(f64, 580.0), dialogPreferredAccessoryWidth(2560.0));
    try std.testing.expectEqual(@as(f64, 580.0), dialogPreferredAccessoryWidth(1512.0));
    try std.testing.expectEqual(@as(f64, 580.0), dialogPreferredAccessoryWidth(800.0));
    try std.testing.expectEqual(@as(f64, 1.0), dialogPreferredAccessoryWidth(80.0));
    try std.testing.expectEqual(@as(f64, 960.0), dialogMaxAccessoryWidth(2560.0));
    try std.testing.expectEqual(@as(f64, 960.0), dialogMaxAccessoryWidth(1512.0));
    try std.testing.expectEqual(@as(f64, 704.0), dialogMaxAccessoryWidth(800.0));
    try std.testing.expectEqual(@as(f64, 1.0), dialogMaxAccessoryWidth(80.0));
    try std.testing.expect(!dialogBodyNeedsScroller(54.0, 54.0));
    try std.testing.expect(dialogBodyNeedsScroller(55.0, 54.0));
}

/// About 다이얼로그 NSTextView 의 delegate — selection 변경 시 즉시
/// selected text 를 clipboard 로 (#122 의 selection auto-copy 패턴과 일관).
/// NSTextView 의 cmd+c 가 NSAlert modal 안에서 firstResponder 라우팅 안
/// 되는 문제도 같이 회피.
fn aboutTextDidChangeSelection(_: objc.id, _: objc.SEL, notification: objc.id) callconv(.c) void {
    if (notification == null) return;
    const get_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const tv = get_obj(notification, objc.sel("object"));
    if (tv == null) return;

    const get_range = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertRange);
    const range = get_range(tv, objc.sel("selectedRange"));
    if (range.length == 0) return; // 빈 selection 이면 clipboard 안 건드림.

    const get_str = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const full = get_str(tv, objc.sel("string"));
    if (full == null) return;
    const substr = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRange) callconv(.c) objc.id);
    const sel = substr(full, objc.sel("substringWithRange:"), range);
    if (sel == null) return;

    const NSPasteboard = objc.getClass("NSPasteboard");
    const pb_get = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const pb = pb_get(NSPasteboard, objc.sel("generalPasteboard"));
    if (pb == null) return;
    const clear = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    _ = clear(pb, objc.sel("clearContents"));
    const set_str = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id) callconv(.c) bool);
    const ns_type = objc.nsString("public.utf8-plain-text");
    _ = set_str(pb, objc.sel("setString:forType:"), sel, ns_type);
}

var about_delegate_class: ?objc.Class = null;
var about_delegate_instance: objc.id = null;

fn registerAboutDelegate() ?objc.id {
    if (about_delegate_instance != null) return about_delegate_instance;
    if (about_delegate_class == null) {
        const NSObject = objc.getClass("NSObject");
        const cls = objc.objc_allocateClassPair(NSObject, "TildazAboutDelegate", 0) orelse return null;
        if (!objc.class_addMethod(cls, objc.sel("textViewDidChangeSelection:"), @ptrCast(&aboutTextDidChangeSelection), "v@:@")) return null;
        objc.objc_registerClassPair(cls);
        about_delegate_class = cls;
    }
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const inst = init_obj(alloc(about_delegate_class.?, objc.sel("alloc")) orelse return null, objc.sel("init")) orelse return null;
    about_delegate_instance = inst;
    return inst;
}

const DialogBodyView = struct {
    view: objc.id,
    width: f64,
    height: f64,
};

fn measureDialogBodyAtWidth(
    scroll: objc.id,
    tv: objc.id,
    layout_manager: objc.id,
    text_container: objc.id,
    width: f64,
    viewport_h: f64,
    minimum: NSAlertSize,
) NSAlertSize {
    const set_size = objc.objcSend(fn (objc.id, objc.SEL, NSAlertSize) callconv(.c) void);
    const get_size = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertSize);
    set_size(scroll, objc.sel("setFrameSize:"), .{ .w = width, .h = viewport_h });
    const content = get_size(scroll, objc.sel("contentSize"));
    set_size(tv, objc.sel("setFrameSize:"), .{ .w = content.w, .h = @max(minimum.h, content.h) });
    if (text_container != null) {
        set_size(text_container, objc.sel("setContainerSize:"), .{ .w = content.w, .h = 10_000_000 });
    }
    const natural = dialogTextNaturalSize(tv, layout_manager, text_container, minimum);
    set_size(tv, objc.sel("setFrameSize:"), .{ .w = content.w, .h = @max(natural.h, content.h) });
    return dialogTextNaturalSize(tv, layout_manager, text_container, minimum);
}

/// 다이얼로그가 뜰 화면의 가용 영역. 터미널 창이 있으면 그 화면, 없으면 주 화면이다.
/// 본문 폭 (`makeDialogBody`) 과 prompt 상태 칸 폭 (#721) 이 같은 화면을 봐야 해서 한 곳에 둔다.
fn dialogVisibleFrame() NSAlertRect {
    const getScreen = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    var screen: objc.id = if (host_window != null) getScreen(host_window, objc.sel("screen")) else null;
    if (screen == null) {
        const NSScreen = objc.getClass("NSScreen");
        const mainScreen = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
        screen = mainScreen(NSScreen, objc.sel("mainScreen"));
    }
    if (screen == null) return .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    const getRect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertRect);
    return getRect(screen, objc.sel("visibleFrame"));
}

/// #721 — `hotkey_status.fit` 에 넘기는 macOS 측정기. 화면에 놓일 상태 칸 `NSTextField`
/// 자체의 셀로 재서, 잰 글꼴 · 여백과 그려질 것이 같다. 재는 동안 글자를 바꾸므로 끝나면
/// 호출자가 비워 둔다.
const StatusFieldMeasurer = struct {
    field: objc.id,

    fn sizeAt(self: StatusFieldMeasurer, text: []const u8, width: f64) NSAlertSize {
        // #919 — 그릴 때와 같은 서식 (이름만 굵게) 으로 잰다.
        setStatusFieldText(self.field, text, .notice);
        const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        const cell = getObj(self.field, objc.sel("cell")) orelse return .{ .w = 0, .h = 0 };
        const cellSize = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) NSAlertSize);
        const size = cellSize(cell, objc.sel("cellSizeForBounds:"), .{ .x = 0, .y = 0, .w = width, .h = 10_000_000 });
        return .{ .w = @ceil(size.w), .h = @ceil(size.h) };
    }

    pub fn naturalWidth(self: StatusFieldMeasurer, text: []const u8) f64 {
        return self.sizeAt(text, 10_000_000).w;
    }

    pub fn wrappedHeight(self: StatusFieldMeasurer, text: []const u8, width: f64) f64 {
        return self.sizeAt(text, width).h;
    }
};

/// 모든 정상 다이얼로그의 본문 NSScrollView + NSTextView. `reserved_h`는
/// branded header와 prompt input/status처럼 accessoryView 안에 고정할 높이다.
/// 짧은 본문은 자연 높이를 사용하고 scroller가 숨으며, 화면을 넘을 때만 본문
/// viewport가 줄어든다. NSTextView라 read-only selection/copy도 모든 길이에서 같다.
fn makeDialogBody(alert: objc.id, body: []const u8, reserved_h: f64, minimum_w: f64) ?DialogBodyView {
    // accessoryView: 세로 NSScrollView + NSTextView. 평소에는 본문 자연 높이,
    // 화면 가용 높이를 넘을 때만 AppKit scroller가 나타난다.
    const visible_frame = dialogVisibleFrame();
    const max_accessory_w = dialogMaxAccessoryWidth(visible_frame.w);
    const preferred_accessory_w = dialogPreferredAccessoryWidth(visible_frame.w);
    const min_accessory_w = @min(minimum_w, max_accessory_w);
    var accessory_w = @max(min_accessory_w, preferred_accessory_w);

    // 제목·icon·button을 배치한 NSAlert의 실제 base 높이를 먼저 재고, visible
    // screen에서 그 높이와 prompt 고정 영역, 16pt 상하 여백을 뺀 나머지를 본문
    // 상한으로 쓴다. 화면 비율 상수로 일찍 자르지 않아 큰 화면에서는 자연 높이를
    // 더 많이 보존한다.
    const layoutAlert = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);
    layoutAlert(alert, objc.sel("layout"));
    const getObjForWindow = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const alert_window = getObjForWindow(alert, objc.sel("window")) orelse return null;
    const getRect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertRect);
    const base_alert_h = getRect(alert_window, objc.sel("frame")).h;
    const max_accessory_h = dialogBodyMaxHeight(visible_frame.h, base_alert_h, reserved_h);

    const NSScrollView = objc.getClass("NSScrollView");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const scroll_alloc = alloc(NSScrollView, objc.sel("alloc")) orelse return null;
    const tv_alloc = alloc(dialogBodyTextViewClass(), objc.sel("alloc")) orelse return null;
    const initWithFrame = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) objc.id);
    const initial_body_h: f64 = @floatFromInt(ui_metrics.DIALOG_BODY_FONT_PT + 8);
    const scroll_owned = initWithFrame(scroll_alloc, objc.sel("initWithFrame:"), .{ .x = 0, .y = 0, .w = accessory_w, .h = initial_body_h }) orelse return null;
    const autorelease = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const scroll = autorelease(scroll_owned, objc.sel("autorelease"));

    const setBool = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    // 실제 overflow가 확인되기 전에는 scroller 자체를 만들지 않는다. enabled
    // button의 AppKit re-layout 때 exact-fit body에도 auto-hide overlay가 잠깐
    // 나타나던 원인이 hasVerticalScroller=true의 선설정이었다(#237).
    setBool(scroll, objc.sel("setHasVerticalScroller:"), false);
    setBool(scroll, objc.sel("setHasHorizontalScroller:"), false);
    setBool(scroll, objc.sel("setAutohidesScrollers:"), true);
    setBool(scroll, objc.sel("setDrawsBackground:"), false);
    const setBorder = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) void);
    setBorder(scroll, objc.sel("setBorderType:"), 0); // NSNoBorder

    const getSize = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSAlertSize);
    const initial_content = getSize(scroll, objc.sel("contentSize"));
    const tv_owned = initWithFrame(tv_alloc, objc.sel("initWithFrame:"), .{ .x = 0, .y = 0, .w = initial_content.w, .h = initial_content.h }) orelse return null;
    const tv = autorelease(tv_owned, objc.sel("autorelease"));

    setBool(tv, objc.sel("setEditable:"), false);
    setBool(tv, objc.sel("setSelectable:"), true);
    setBool(tv, objc.sel("setDrawsBackground:"), false);
    setBool(tv, objc.sel("setRichText:"), false);
    setBool(tv, objc.sel("setVerticallyResizable:"), true);
    setBool(tv, objc.sel("setHorizontallyResizable:"), false);

    const setSize = objc.objcSend(fn (objc.id, objc.SEL, NSAlertSize) callconv(.c) void);
    setSize(tv, objc.sel("setMinSize:"), .{ .w = 0, .h = initial_content.h });
    setSize(tv, objc.sel("setMaxSize:"), .{ .w = 10_000_000, .h = 10_000_000 });
    const setMask = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) void);
    setMask(tv, objc.sel("setAutoresizingMask:"), 2); // NSViewWidthSizable

    const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const text_container = getObj(tv, objc.sel("textContainer"));
    if (text_container != null) {
        setSize(text_container, objc.sel("setContainerSize:"), .{ .w = initial_content.w, .h = 10_000_000 });
        setBool(text_container, objc.sel("setWidthTracksTextView:"), true);
    }

    const NSFont = objc.getClass("NSFont");
    const fixedFont = objc.objcSend(fn (objc.Class, objc.SEL, f64) callconv(.c) objc.id);
    const font = fixedFont(NSFont, objc.sel("userFixedPitchFontOfSize:"), @floatFromInt(ui_metrics.DIALOG_BODY_FONT_PT));
    if (font != null) {
        const setFont = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        setFont(tv, objc.sel("setFont:"), font);
    }

    const setStr = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setStr(tv, objc.sel("setString:"), nsStringFromSlice(body));

    const layout_manager = getObj(tv, objc.sel("layoutManager"));
    const setDocument = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setDocument(scroll, objc.sel("setDocumentView:"), tv);

    // #795 — 폭 · 넓히기 · 스크롤 판단은 세 OS 공통 (`dialog_fit.fit`). 여기서는 AppKit 의 값만
    // 넘긴다 — 줄마다 잰 가장 긴 줄 (`dialogLongestLineWidth`, 경계에서 접히지 않게 4pt 여유), 그리고
    // 그 폭에서 접은 높이 (scroller 없이). 스크롤할 때 scroller 가 글 자리를 차지하는 폭은
    // `dialogVerticalScrollerWidth` 가 이 스크롤 보기의 scroller 방식으로 재서 넘긴다 — 공통 규칙 4 가
    // 그만큼 글 영역을 넓혀 접는 폭을 지킨다 (#795). NSScrollView 는 scroller 를 켜면 스스로 content
    // 폭을 그만큼 줄이고, 아래에서 scroller 를 켠 뒤 다시 잰다.
    const minimum_size = NSAlertSize{ .w = min_accessory_w, .h = initial_body_h };
    const measurer = struct {
        scroll: objc.id,
        tv: objc.id,
        layout_manager: objc.id,
        text_container: objc.id,
        viewport_h: f64,
        minimum: NSAlertSize,
        body: []const u8,
        font: objc.id,

        pub fn naturalWidth(self: @This()) f64 {
            return dialogLongestLineWidth(self.body, self.font, self.tv, self.text_container) + 4.0;
        }

        pub fn wrappedHeight(self: @This(), width: f64) f64 {
            return measureDialogBodyAtWidth(
                self.scroll,
                self.tv,
                self.layout_manager,
                self.text_container,
                width,
                self.viewport_h,
                self.minimum,
            ).h;
        }
    }{
        .scroll = scroll,
        .tv = tv,
        .layout_manager = layout_manager,
        .text_container = text_container,
        .viewport_h = max_accessory_h,
        .minimum = minimum_size,
        .body = body,
        .font = font,
    };
    const fitted = dialog_fit.fit(f64, measurer, .{
        .min_w = min_accessory_w,
        .preferred_w = preferred_accessory_w,
        .max_w = max_accessory_w,
        .body_max_h = max_accessory_h,
        .scrollbar_w = dialogVerticalScrollerWidth(scroll),
    });
    accessory_w = fitted.width;
    var natural = measureDialogBodyAtWidth(
        scroll,
        tv,
        layout_manager,
        text_container,
        accessory_w,
        max_accessory_h,
        minimum_size,
    );

    const overflow = dialogBodyNeedsScroller(natural.h, max_accessory_h);
    setBool(scroll, objc.sel("setHasVerticalScroller:"), overflow);
    if (overflow) {
        // scroller가 차지하는 실제 content 폭에서 다시 wrap해 마지막 줄까지
        // document frame에 포함한다.
        natural = measureDialogBodyAtWidth(
            scroll,
            tv,
            layout_manager,
            text_container,
            accessory_w,
            max_accessory_h,
            minimum_size,
        );
    }
    const accessory_h = @min(natural.h, max_accessory_h);
    setSize(scroll, objc.sel("setFrameSize:"), .{ .w = accessory_w, .h = accessory_h });
    const final_content = getSize(scroll, objc.sel("contentSize"));
    setSize(tv, objc.sel("setFrameSize:"), .{ .w = final_content.w, .h = @max(natural.h, final_content.h) });
    if (text_container != null) {
        setSize(text_container, objc.sel("setContainerSize:"), .{ .w = final_content.w, .h = 10_000_000 });
    }

    // selection 자동 copy — #122 의 터미널 selection finish auto-copy 와
    // 일관. NSAlert modal 안에서 cmd+c 라우팅 안 되는 문제도 회피.
    if (registerAboutDelegate()) |delegate| {
        const setDelegate = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        setDelegate(tv, objc.sel("setDelegate:"), delegate);
    }

    return .{ .view = scroll, .width = accessory_w, .height = accessory_h };
}

const BrandedContent = struct {
    view: objc.id,
    width: f64,
    height: f64,
};

const DialogAction = struct {
    title: []const u8,
    response: c_long,
    key_equivalent: []const u8,
};

const BrandedContentWithActions = struct {
    content: BrandedContent,
    primary_button: objc.id,
};

const dialog_action_group_width_pt: f64 = 230.0;
const dialog_action_gap_pt: f64 = 12.0;
const dialog_action_body_gap_pt: f64 = 16.0;
const NSControlSizeLarge: c_ulong = 3;
const NSControlSizeExtraLarge: c_ulong = 4;
/// Swift의 `.recessed`가 현재 AppKit header에서 매핑되는 공식 enum 이름.
const NSBezelStyleAccessoryBar: c_ulong = 13;

const NSOperatingSystemVersion = extern struct {
    major: c_long,
    minor: c_long,
    patch: c_long,
};

fn dialogActionControlSize(extra_large_available: bool) c_ulong {
    return if (extra_large_available) NSControlSizeExtraLarge else NSControlSizeLarge;
}

fn dialogActionUsesAccent(response: c_long) bool {
    return response == 1000;
}

/// ExtraLarge는 macOS 26.0부터 제공된다. 이전 macOS에는 알 수 없는 enum 값을
/// 넘기지 않고 같은 48pt frame에 Large를 사용한다(#237 사용자 결정).
fn supportsExtraLargeControlSize() bool {
    const NSProcessInfo = objc.getClass("NSProcessInfo");
    const process_info = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const info = process_info(NSProcessInfo, objc.sel("processInfo")) orelse return false;
    const is_at_least = objc.objcSend(fn (objc.id, objc.SEL, NSOperatingSystemVersion) callconv(.c) bool);
    return is_at_least(
        info,
        objc.sel("isOperatingSystemAtLeastVersion:"),
        .{ .major = 26, .minor = 0, .patch = 0 },
    );
}

const DialogActionRowGeometry = struct {
    group_x: f64,
    button_w: f64,
};

fn dialogActionRowGeometry(content_w: f64, action_count: usize) ?DialogActionRowGeometry {
    if (action_count == 0 or action_count > 2 or content_w <= 0) return null;
    const group_w = @min(content_w, dialog_action_group_width_pt);
    const gap_count: f64 = @floatFromInt(action_count - 1);
    const usable_w = group_w - dialog_action_gap_pt * gap_count;
    if (usable_w <= 0) return null;
    return .{
        .group_x = (content_w - group_w) / 2.0,
        .button_w = usable_w / @as(f64, @floatFromInt(action_count)),
    };
}

fn dialogActionReservedHeight() f64 {
    return @as(f64, @floatFromInt(ui_metrics.DIALOG_ACTION_BUTTON_HEIGHT_PT)) + dialog_action_body_gap_pt;
}

test "macOS branded action row uses a 48pt centered native button group" {
    const single = dialogActionRowGeometry(580.0, 1).?;
    try std.testing.expectEqual(@as(f64, 175.0), single.group_x);
    try std.testing.expectEqual(@as(f64, 230.0), single.button_w);

    const pair = dialogActionRowGeometry(580.0, 2).?;
    try std.testing.expectEqual(@as(f64, 175.0), pair.group_x);
    try std.testing.expectEqual(@as(f64, 109.0), pair.button_w);
    try std.testing.expectEqual(@as(f64, 64.0), dialogActionReservedHeight());
    try std.testing.expectEqual(NSControlSizeLarge, dialogActionControlSize(false));
    try std.testing.expectEqual(NSControlSizeExtraLarge, dialogActionControlSize(true));
    try std.testing.expect(dialogActionUsesAccent(1000));
    try std.testing.expect(!dialogActionUsesAccent(1001));
}

/// primary action만 현재 system accent를 사용한다. Prompt Create가 disabled면
/// nil로 되돌려 neutral native disabled 표현을 유지하고, enabled 때 다시 적용한다.
fn setDialogPrimaryAccent(button: objc.id, accented: bool) void {
    if (button == null) return;
    const set_bezel_color = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    if (!accented) {
        set_bezel_color(button, objc.sel("setBezelColor:"), null);
        return;
    }
    const NSColor = objc.getClass("NSColor");
    const get_accent = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const accent = get_accent(NSColor, objc.sel("controlAccentColor"));
    if (accent != null) set_bezel_color(button, objc.sel("setBezelColor:"), accent);
}

fn addDialogActionRow(content: BrandedContent, actions: []const DialogAction) ?objc.id {
    const geometry = dialogActionRowGeometry(content.width, actions.len) orelse return null;
    const target = dialogActionTarget() orelse return null;
    const NSButton = objc.getClass("NSButton");
    const button_with_title = objc.objcSend(fn (objc.Class, objc.SEL, objc.id, objc.id, objc.SEL) callconv(.c) objc.id);
    const set_frame = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) void);
    const set_control_size = objc.objcSend(fn (objc.id, objc.SEL, c_ulong) callconv(.c) void);
    const set_bezel_style = objc.objcSend(fn (objc.id, objc.SEL, c_ulong) callconv(.c) void);
    const set_font = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    const set_tag = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
    const set_key = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    const add_subview = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    const button_h: f64 = @floatFromInt(ui_metrics.DIALOG_ACTION_BUTTON_HEIGHT_PT);
    const control_size = dialogActionControlSize(supportsExtraLargeControlSize());
    const NSFont = objc.getClass("NSFont");
    const system_font = objc.objcSend(fn (objc.Class, objc.SEL, f64, f64) callconv(.c) objc.id);
    const button_font = system_font(
        NSFont,
        objc.sel("systemFontOfSize:weight:"),
        @floatFromInt(ui_metrics.DIALOG_BODY_FONT_PT),
        NSFontWeightMedium,
    );

    var primary_button: objc.id = null;
    for (actions, 0..) |action, i| {
        const button = button_with_title(
            NSButton,
            objc.sel("buttonWithTitle:target:action:"),
            nsStringFromSlice(action.title),
            target,
            objc.sel("dialogActionPressed:"),
        ) orelse return null;
        const x = geometry.group_x + @as(f64, @floatFromInt(i)) * (geometry.button_w + dialog_action_gap_pt);
        set_frame(button, objc.sel("setFrame:"), .{ .x = x, .y = 0, .w = geometry.button_w, .h = button_h });
        set_control_size(button, objc.sel("setControlSize:"), control_size);
        set_bezel_style(button, objc.sel("setBezelStyle:"), NSBezelStyleAccessoryBar);
        if (button_font != null) set_font(button, objc.sel("setFont:"), button_font);
        set_tag(button, objc.sel("setTag:"), action.response);
        set_key(button, objc.sel("setKeyEquivalent:"), nsStringFromSlice(action.key_equivalent));
        if (dialogActionUsesAccent(action.response)) setDialogPrimaryAccent(button, true);
        add_subview(content.view, objc.sel("addSubview:"), button);
        if (action.response == 1000) primary_button = button;
    }
    return if (primary_button != null) primary_button else null;
}

fn restoreNativeAlertContent(alert: objc.id, title: []const u8, body: []const u8) void {
    setNativeButtonsHidden(alert, false);
    setAlertIcon(alert, applicationIcon());
    setMessage(alert, title);
    setInformative(alert, body);
}

/// NSAlert의 modal panel/icon은 유지하고 content/action을 공통 visual language로
/// 구성한다. AppKit 좌표는 logical point라 backing scale 변환은 OS가 한다.
fn makeBrandedContent(alert: objc.id, title: []const u8, body: []const u8, reserved_bottom_h: f64, minimum_w: f64) ?BrandedContent {
    const icon = applicationIcon();
    if (icon == null) return null;

    // NSAlert.icon=nil은 icon 숨김이 아니라 app icon 복원이다(Apple 공식 문서).
    // 빈 image dummy 없이 native TildaZ icon을 유지하고 message/informative 영역만
    // 비워 제목/font/separator/body를 accessory hierarchy에서 한 번만 표시한다.
    setAlertIcon(alert, icon);
    setMessage(alert, "");
    setInformative(alert, "");

    const header_at_zero = brandedHeaderGeometry(0.0);
    const body_view = makeDialogBody(alert, body, header_at_zero.total_h + reserved_bottom_h, minimum_w) orelse return null;
    const body_y = reserved_bottom_h;
    const header = brandedHeaderGeometry(body_y + body_view.height);
    // #655 — 본문 폭은 그대로 두고 **상자를 여백만큼 넓힌다.** 안쪽 뷰를 좁히면 방금
    // 그 폭으로 잰 wrap 높이가 어긋나 마지막 줄이 잘린다.
    const pad = dialog_content_pad_pt;
    const content_w = body_view.width + pad * 2.0;
    const inner_w = body_view.width;

    const NSView = objc.getClass("NSView");
    const NSTextField = objc.getClass("NSTextField");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const initWithFrame = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) objc.id);
    const autorelease = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);

    const container_owned = initWithFrame(alloc(NSView, objc.sel("alloc")) orelse return null, objc.sel("initWithFrame:"), .{ .x = 0, .y = 0, .w = content_w, .h = header.total_h + dialog_content_top_pad_pt }) orelse return null;
    const container = autorelease(container_owned, objc.sel("autorelease"));

    const title_owned = initWithFrame(alloc(NSTextField, objc.sel("alloc")) orelse return null, objc.sel("initWithFrame:"), .{
        .x = pad,
        .y = header.title_y,
        .w = inner_w,
        .h = header.title_h,
    }) orelse return null;
    const title_view = autorelease(title_owned, objc.sel("autorelease"));
    const setBool = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setBool(title_view, objc.sel("setEditable:"), false);
    setBool(title_view, objc.sel("setSelectable:"), false);
    setBool(title_view, objc.sel("setBezeled:"), false);
    setBool(title_view, objc.sel("setDrawsBackground:"), false);
    setBool(title_view, objc.sel("setUsesSingleLineMode:"), true);
    const setString = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setString(title_view, objc.sel("setStringValue:"), nsStringFromSlice(title));
    const NSFont = objc.getClass("NSFont");
    const systemFont = objc.objcSend(fn (objc.Class, objc.SEL, f64) callconv(.c) objc.id);
    const title_font = systemFont(NSFont, objc.sel("systemFontOfSize:"), @floatFromInt(ui_metrics.DIALOG_TITLE_FONT_PT));
    if (title_font != null) {
        const setFont = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        setFont(title_view, objc.sel("setFont:"), title_font);
    }

    const separator_owned = initWithFrame(alloc(NSView, objc.sel("alloc")) orelse return null, objc.sel("initWithFrame:"), .{
        .x = pad,
        .y = header.separator_y,
        .w = inner_w,
        .h = header.separator_h,
    }) orelse return null;
    const separator = autorelease(separator_owned, objc.sel("autorelease"));
    setBool(separator, objc.sel("setWantsLayer:"), true);
    const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const layer = getObj(separator, objc.sel("layer"));
    if (layer == null) return null;
    const color = ui_metrics.DIALOG_SEPARATOR_COLOR;
    const NSColor = objc.getClass("NSColor");
    const makeColor = objc.objcSend(fn (objc.Class, objc.SEL, f64, f64, f64, f64) callconv(.c) objc.id);
    const orange = makeColor(
        NSColor,
        objc.sel("colorWithSRGBRed:green:blue:alpha:"),
        @as(f64, @floatFromInt(color.r)) / 255.0,
        @as(f64, @floatFromInt(color.g)) / 255.0,
        @as(f64, @floatFromInt(color.b)) / 255.0,
        1.0,
    );
    if (orange == null) return null;
    const cg_color = getObj(orange, objc.sel("CGColor"));
    if (cg_color == null) return null;
    const setColor = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setColor(layer, objc.sel("setBackgroundColor:"), cg_color);

    const setOrigin = objc.objcSend(fn (objc.id, objc.SEL, NSAlertSize) callconv(.c) void);
    setOrigin(body_view.view, objc.sel("setFrameOrigin:"), .{ .w = pad, .h = body_y });
    const addSubview = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    addSubview(container, objc.sel("addSubview:"), body_view.view);
    addSubview(container, objc.sel("addSubview:"), separator);
    addSubview(container, objc.sel("addSubview:"), title_view);

    const getWindow = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    if (getWindow(alert, objc.sel("window"))) |window| {
        setString(window, objc.sel("setTitle:"), nsStringFromSlice(title));
    }
    return .{ .view = container, .width = content_w, .height = header.total_h };
}

fn attachBrandedContent(
    alert: objc.id,
    title: []const u8,
    body: []const u8,
    extra_reserved_bottom_h: f64,
    minimum_w: f64,
    actions: []const DialogAction,
) ?BrandedContentWithActions {
    // NSAlert는 addButton 호출이 없어도 기본 OK를 한 개 만든다. Public hidden
    // state를 layout 전에 적용하면 AppKit이 native footer 높이도 함께 회수한다.
    setNativeButtonsHidden(alert, true);
    const content = makeBrandedContent(
        alert,
        title,
        body,
        dialogActionReservedHeight() + extra_reserved_bottom_h,
        minimum_w,
    ) orelse {
        restoreNativeAlertContent(alert, title, body);
        return null;
    };
    const primary_button = addDialogActionRow(content, actions) orelse {
        restoreNativeAlertContent(alert, title, body);
        return null;
    };
    const setAccessory = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setAccessory(alert, objc.sel("setAccessoryView:"), content.view);
    return .{ .content = content, .primary_button = primary_button };
}

fn showAboutText(title: []const u8, body: []const u8) bool {
    if (!nsapp_ready) return false;
    const alert = newAlert() orelse return false;
    setMessage(alert, title);
    setStyle(alert, alertStyleFor(.info));
    _ = addButton(alert, messages.button_ok);
    const actions = [_]DialogAction{.{ .title = messages.button_ok, .response = 1000, .key_equivalent = "\r" }};
    _ = attachBrandedContent(alert, title, body, 0, dialog_min_accessory_w, actions[0..]);

    // #249 — NSTextView 가 first responder 라 Enter 를 먹던 문제는 runModalOverHost 의
    // dismiss monitor 가 Enter 를 직접 가로채 해결(keyboard mode=single).
    _ = runModalOverHost(alert, .single);
    return true;
}

pub fn showAboutAlert(rt: Runtime, title: []const u8, body: []const u8) void {
    if (!showAboutText(title, body)) show(rt, .info, title, body);
}

/// fatal도 같은 branded NSAlert content를 사용하고, 화면을 넘을 때만 본문을
/// scroll해 전체 경로와 마지막 줄을 보존한다 (#316, #237).
pub fn showFatal(rt: Runtime, title: []const u8, body: []const u8) void {
    show(rt, .err, title, body);
}

/// OK / Cancel 두 버튼의 확인 다이얼로그. #250 — 표준 매핑: Enter=OK,
/// Esc=Cancel. Visible accessory button과 local monitor가 같은 modal response
/// (1000/1001)를 사용한다. 반환: OK → true.
pub fn showConfirm(rt: Runtime, title: []const u8, message: []const u8) bool {
    // #282 C6 — bootstrap(NSApp 미준비) 단계에도 조용히 false 반환하지 않고
    // `show` 와 동일하게 osascript 로 실제 2-버튼 confirm 을 띄운다 (Windows
    // MessageBoxW / Linux overlay 처럼 backend 미가용에도 안내 후 사용자 선택).
    if (!nsapp_ready) return confirmOsascript(rt, title, message);

    const alert = newAlert() orelse {
        log.userFacing("dialog", "NSAlert creation failed — falling back to osascript for confirmation");
        return confirmOsascript(rt, title, message);
    };
    setMessage(alert, title);
    setStyle(alert, 1); // Informational
    _ = addButton(alert, messages.button_ok);
    _ = addButton(alert, messages.button_cancel);
    setButtonEsc(alert, 1); // Cancel(두 번째 버튼) → Esc.
    const actions = [_]DialogAction{
        .{ .title = messages.button_cancel, .response = 1001, .key_equivalent = "\x1b" },
        .{ .title = messages.button_ok, .response = 1000, .key_equivalent = "\r" },
    };
    _ = attachBrandedContent(alert, title, message, 0, dialog_min_accessory_w, actions[0..]);

    const result = runModalOverHost(alert, .confirm);
    return result == 1000;
}

/// #655 — 안내 + 그 자리에서 할 수 있는 일. `showConfirm` 과 뼈대가 같지만 뜻이 다르다:
/// **행동 버튼을 눌러도 창이 닫히지 않는다.** 창은 `확인` · Esc 로만 닫힌다.
fn showNoticeWithActionImpl(rt: Runtime, title: []const u8, message: []const u8, action_label: []const u8, on_action: *const fn () void) void {
    if (!nsapp_ready) return noticeActionOsascript(rt, title, message, action_label);

    const alert = newAlert() orelse {
        log.userFacing("dialog", "NSAlert creation failed — falling back to osascript for the notice");
        return noticeActionOsascript(rt, title, message, action_label);
    };
    setMessage(alert, title);
    setStyle(alert, 1); // Informational
    _ = addButton(alert, messages.button_ok);
    _ = addButton(alert, action_label);
    // Esc 는 **primary (확인)** 다. `showConfirm` 은 Esc 를 두 번째 버튼에 걸지만
    // 거기서는 그것이 "아무 일도 하지 않음" 이고, 여기서는 반대로 *행동* 이다.
    setButtonEsc(alert, 0);

    dialog_inline_action = on_action;
    defer dialog_inline_action = null;
    const actions = [_]DialogAction{
        .{ .title = action_label, .response = dialog_inline_response, .key_equivalent = "" },
        .{ .title = messages.button_ok, .response = 1000, .key_equivalent = "\r" },
    };
    const branded = attachBrandedContent(alert, title, message, 0, dialog_min_accessory_w, actions[0..]);

    // **`.confirm` 이 아니라 `.single` 이다.** `.confirm` 은 Esc 를 두 번째 버튼으로
    // 보내는데 (`dismissMonitorInvoke`), 거기서는 그것이 "아무 일도 하지 않음" 이고
    // 여기서는 *행동* 이다. `.single` 은 Esc · Enter 를 모두 primary 로 보낸다.
    const result = runModalOverHost(alert, .single);

    // branded content 를 못 붙인 경우만 native 버튼이 보인다. 그 버튼은 modal 을
    // 끝내 버리므로 (`addButton` 순서상 두 번째가 `1001`) 행동을 **닫힌 뒤에** 돌린다 —
    // 창이 남지는 않지만 사용자가 누른 일은 일어난다.
    if (branded == null and result == 1001) on_action();
}

pub fn showNoticeWithAction(rt: Runtime, title: []const u8, message: []const u8, action_label: []const u8, on_action: *const fn () void) void {
    showNoticeWithActionImpl(rt, title, message, action_label, on_action);
}

/// NSApp 이 아직 없을 때 (bootstrap) 의 안내. **행동 버튼은 내지 않는다.**
///
/// `display dialog` 로 두 버튼을 내면 어느 쪽을 눌렀는지는 stdout 의
/// `button returned:` 를 읽어야 아는데, 그러려면 여기서 자식 프로세스의 출력을 받아
/// 파싱해야 한다. 그 machinery 를 **닿지 않는 경로**에 두지 않는다 — 이 함수를 쓰는
/// 유일한 호출자 (config 안내) 는 창이 뜬 뒤에 불려서 `nsapp_ready` 가 참이다.
/// 안내 자체는 잃지 않고 (한 버튼으로 뜬다), 행동만 없는 것으로 낮춘다.
fn noticeActionOsascript(rt: Runtime, title: []const u8, message: []const u8, action_label: []const u8) void {
    _ = action_label;
    log.appendLine("dialog", "NSApp not ready — notice shown without its action button", .{});
    showOsascript(rt, .info, title, message);
}

/// osascript 2-버튼 confirm — OK → true, Cancel/닫기 → false (#282 C6).
/// `display dialog` 는 Cancel 시 exit code 1 (user canceled -128), OK 시 0.
fn confirmOsascript(rt: Runtime, title: []const u8, message: []const u8) bool {
    // #821 — 본체 할당자 (`Runtime.gpa`). 예전에는 `page_allocator` 를 직접 썼다 —
    // 할당마다 OS 페이지를 받고, 개발 빌드의 누수 검사 밖이었다.
    const allocator = rt.gpa;
    // #451 — `ArrayList.writer` 가 없어졌다. 늘어나는 버퍼에 쓰는 자리는
    // `Io.Writer.Allocating` 이다 (릴리즈 노트 *Io.Writer.Allocating Alignment Field*).
    var script_buf: std.Io.Writer.Allocating = .init(allocator);
    defer script_buf.deinit();
    const w = &script_buf.writer;
    w.writeAll("display dialog \"") catch return false;
    appendEscaped(w, message) catch return false;
    w.writeAll("\" buttons {\"Cancel\", \"OK\"} default button \"OK\" cancel button \"Cancel\"") catch return false;
    if (!(appendBundleIconClause(w) catch return false)) {
        log.appendLine("dialog", "bundle AppIcon.icns unavailable — osascript confirm without icon", .{});
    }
    w.writeAll(" with title \"") catch return false;
    appendEscaped(w, title) catch return false;
    w.writeAll("\"") catch return false;
    const script = script_buf.written();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "/usr/bin/osascript", "-e", script },
    }) catch {
        log.userFacing("dialog", "osascript confirmation failed — treating it as Cancel");
        return false;
    };
    const term = child.wait(rt.io) catch {
        log.userFacing("dialog", "osascript confirmation failed — treating it as Cancel");
        return false;
    };
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

pub fn promptHotkey(rt: Runtime, allocator: std.mem.Allocator, title: []const u8, message: []const u8, validator: dialog.HotkeyValidator) ?[]u8 {
    _ = rt;
    // #282 C6 — hotkey 캡처는 키 이벤트 modal 이라 osascript 로 대체 불가.
    // backend 미가용 시 조용히 null 대신 안내 로그 후 null (호출부가 기존
    // hotkey 유지 등 안전 처리).
    if (!nsapp_ready) {
        log.userFacing("dialog", "Hotkey capture dialog is not ready (NSApp unavailable) — cancelling the change");
        return null;
    }
    const alert = newAlert() orelse {
        log.userFacing("dialog", "Hotkey capture dialog creation failed — cancelling the change");
        return null;
    };
    setMessage(alert, title);
    setStyle(alert, 1);
    _ = addButton(alert, hotkey_status.primaryLabel(validator.purpose));
    _ = addButton(alert, hotkey_status.secondaryLabel(validator.purpose));
    setButtonEsc(alert, 1);

    const NSTextField = objc.getClass("NSTextField");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const field_alloc = alloc(NSTextField, objc.sel("alloc")) orelse return null;
    const status_alloc = alloc(NSTextField, objc.sel("alloc")) orelse return null;
    const initWithFrame = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) objc.id);
    const zero = NSAlertRect{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const field = initWithFrame(field_alloc, objc.sel("initWithFrame:"), zero) orelse return null;
    const status = initWithFrame(status_alloc, objc.sel("initWithFrame:"), zero) orelse return null;
    const setBool = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    for ([_]objc.id{ field, status }) |label| {
        setBool(label, objc.sel("setEditable:"), false);
        setBool(label, objc.sel("setSelectable:"), false);
        setBool(label, objc.sel("setBezeled:"), false);
        setBool(label, objc.sel("setDrawsBackground:"), false);
    }
    // 글꼴은 Windows 와 같은 크기 · 굵기다 — 키 이름 칸은 조금 크고 약간 굵게, 상태 줄은 본문
    // 크기. 정하지 않으면 AppKit 기본 (13pt) 이라 본문 (15pt) 보다 작게 나온다 (#869). 상태 줄의
    // 글꼴은 아래 `hotkey_status.fit` 이 재기 **전에** 정한다 — 잰 글꼴과 그릴 글꼴이 같아야 한다.
    {
        const NSFont = objc.getClass("NSFont");
        const weighted = objc.objcSend(fn (objc.Class, objc.SEL, f64, f64) callconv(.c) objc.id);
        const plain = objc.objcSend(fn (objc.Class, objc.SEL, f64) callconv(.c) objc.id);
        const setFont = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        if (weighted(NSFont, objc.sel("systemFontOfSize:weight:"), @floatFromInt(ui_metrics.DIALOG_CAPTURE_FONT_PT), NSFontWeightSemibold)) |font| {
            setFont(field, objc.sel("setFont:"), font);
        }
        if (plain(NSFont, objc.sel("systemFontOfSize:"), @floatFromInt(ui_metrics.DIALOG_BODY_FONT_PT))) |font| {
            setFont(status, objc.sel("setFont:"), font);
        }
    }
    const setAlignment = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) void);
    setAlignment(field, objc.sel("setAlignment:"), 1); // NSTextAlignmentCenter
    setAlignment(status, objc.sel("setAlignment:"), 1);
    const NSColor = objc.getClass("NSColor");
    const getColor = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const red = getColor(NSColor, objc.sel("systemRedColor"));
    if (red != null) {
        const setColor = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        setColor(status, objc.sel("setTextColor:"), red);
    }

    // #721 — 상태 칸은 여러 줄을 허용한다. 예전에는 한 줄 (높이 22) 이라 긴 문구가 잘렸다.
    const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    if (getObj(status, objc.sel("cell"))) |status_cell| {
        setBool(status_cell, objc.sel("setUsesSingleLineMode:"), false);
        setBool(status_cell, objc.sel("setWraps:"), true);
        const setLineBreak = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) void);
        setLineBreak(status_cell, objc.sel("setLineBreakMode:"), 0); // NSLineBreakByWordWrapping
    }
    // 세 OS 공통 규칙으로 자리를 정한다 — 짧으면 한 줄로 두고 창을 그만큼 넓히되 본문 기본
    // 폭까지, 넘으면 그 폭에서 줄바꿈. 높이는 후보 중 최대라 키를 눌러도 창이 안 바뀐다.
    const status_cap = dialogPreferredAccessoryWidth(dialogVisibleFrame().w);
    const status_fit = hotkey_status.fit(f64, StatusFieldMeasurer{ .field = status }, status_cap, validator.purpose);
    // 재느라 바꾼 글자를 비워 둔다 — 첫 키를 누르기 전에는 상태 문구가 없다.
    const setStr = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setStr(status, objc.sel("setStringValue:"), nsStringFromSlice(""));
    const status_h = @max(22.0, status_fit.height);

    const field_h = 26.0;
    const field_gap = 4.0;
    const prompt_controls_h = status_h + field_gap + field_h;
    const prompt_body_gap = 16.0;
    const actions = [_]DialogAction{
        .{ .title = hotkey_status.secondaryLabel(validator.purpose), .response = 1001, .key_equivalent = "\x1b" },
        .{ .title = hotkey_status.primaryLabel(validator.purpose), .response = 1000, .key_equivalent = "\r" },
    };
    const attached = attachBrandedContent(
        alert,
        title,
        message,
        prompt_controls_h + prompt_body_gap,
        @max(dialog_prompt_min_accessory_w, status_fit.width),
        actions[0..],
    ) orelse return null;
    const branded = attached.content;
    const container_w = branded.width;
    const prompt_controls_y = dialogActionReservedHeight();

    const setFrame = objc.objcSend(fn (objc.id, objc.SEL, NSAlertRect) callconv(.c) void);
    setFrame(field, objc.sel("setFrame:"), .{ .x = 0, .y = prompt_controls_y + status_h + field_gap, .w = container_w, .h = field_h });
    // 상태 칸은 본문 기본 폭을 넘지 않고 가운데다 — 높이를 그 폭에서 쟀다.
    const status_w = @min(container_w, status_cap);
    setFrame(status, objc.sel("setFrame:"), .{ .x = (container_w - status_w) / 2.0, .y = prompt_controls_y, .w = status_w, .h = status_h });
    const addSubview = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    addSubview(branded.view, objc.sel("addSubview:"), field);
    addSubview(branded.view, objc.sel("addSubview:"), status);
    prompt_field = field;
    prompt_status = status;
    prompt_create_button = attached.primary_button;
    prompt_capture_len = 0;
    prompt_field_kind = .empty;
    prompt_modifiers = 0;
    prompt_validator = validator;
    defer prompt_validator = null;
    prompt_shown_field_len = 0;
    prompt_shown_status_len = 0;
    prompt_shown_tone = .notice;
    setPromptCreateEnabled(false);

    // #869 — 검사 도구가 창이 뜨고 닫힌 때를 안다. Linux 캡처 창이 남기는 줄과 같은 글자다.
    log.appendLineVerbose("dialog", "open prompt title={s}", .{title});
    defer log.appendLineVerbose("dialog", "dismiss kind=prompt", .{});

    const monitor = addPromptMonitor();
    defer removeDismissMonitor(monitor);
    defer {
        prompt_field = null;
        prompt_status = null;
        prompt_create_button = null;
    }
    while (true) {
        const result = runModalOverHost(alert, .none);
        if (result != 1000) return null;
        if (updatePromptValidation()) return allocator.dupe(u8, prompt_capture_buf[0..prompt_capture_len]) catch null;
    }
}

fn setPromptCreateEnabled(enabled: bool) void {
    prompt_shown_accept = enabled;
    if (prompt_create_button == null) return;
    const setEnabled = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setDialogPrimaryAccent(prompt_create_button, enabled);
    setEnabled(prompt_create_button, objc.sel("setEnabled:"), enabled);
}

/// NSAlert.buttons[index] 의 keyEquivalent 를 Esc(`\x1b`)로 설정. NSAlert 가 Cancel
/// 버튼에 Esc 를 자동 부여하지 않으므로 명시 (#250).
fn setButtonEsc(alert: objc.id, index: u64) void {
    const get_buttons = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const buttons = get_buttons(alert, objc.sel("buttons")) orelse return;
    const obj_at = objc.objcSend(fn (objc.id, objc.SEL, u64) callconv(.c) objc.id);
    const btn = obj_at(buttons, objc.sel("objectAtIndex:"), index) orelse return;
    const set_keyeq = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    set_keyeq(btn, objc.sel("setKeyEquivalent:"), objc.nsString("\x1b"));
}

/// AppleScript fallback — NSApp 무관, config 에러 같이 부트스트랩 실패 시.
///
/// #451 — 이 fallback 두 개 (`confirmOsascript` · 여기) 는 자식 프로세스를 띄우므로
/// `Io` 가 필요하다. `dialog` 의 공개 API 가 `rt` 를 받아 여기까지 흘려보낸다 — 프로세스
/// 전체가 진입점이 만든 `Io` 하나를 쓴다.
fn showOsascript(rt: Runtime, severity: dialog.Severity, title: []const u8, message: []const u8) void {
    _ = severity;
    // #821 — 본체 할당자 (`Runtime.gpa`). 예전에는 `page_allocator` 를 직접 썼다 —
    // 할당마다 OS 페이지를 받고, 개발 빌드의 누수 검사 밖이었다.
    const allocator = rt.gpa;
    var script_buf: std.Io.Writer.Allocating = .init(allocator);
    defer script_buf.deinit();
    const w = &script_buf.writer;

    w.writeAll("display dialog \"") catch return;
    appendEscaped(w, message) catch return;
    w.writeAll("\" buttons {\"OK\"} default button \"OK\"") catch return;
    if (!(appendBundleIconClause(w) catch return)) {
        log.appendLine("dialog", "bundle AppIcon.icns unavailable — osascript alert without icon", .{});
    }
    w.writeAll(" with title \"") catch return;
    appendEscaped(w, title) catch return;
    w.writeAll("\"") catch return;

    const script = script_buf.written();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "/usr/bin/osascript", "-e", script },
    }) catch return;
    _ = child.wait(rt.io) catch {};
}

/// signed app bundle의 AppIcon.icns 절대경로. osascript fallback도 NSAlert와
/// 같은 TildaZ icon을 쓰기 위해 NSBundle의 실제 resource lookup을 사용한다.
fn bundleIconPath() ?[]const u8 {
    const NSBundle = objc.getClass("NSBundle");
    const getBundle = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const bundle = getBundle(NSBundle, objc.sel("mainBundle")) orelse return null;
    const getPath = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id) callconv(.c) objc.id);
    const path = getPath(bundle, objc.sel("pathForResource:ofType:"), objc.nsString("AppIcon"), objc.nsString("icns"));
    if (path == null) return null;
    const getLen = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
    const len = getLen(path, objc.sel("lengthOfBytesUsingEncoding:"), 4); // NSUTF8StringEncoding
    if (len == 0) return null;
    const getUtf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
    const utf8 = getUtf8(path, objc.sel("UTF8String"));
    return utf8[0..len];
}

fn appendBundleIconClause(w: anytype) !bool {
    const path = bundleIconPath() orelse return false;
    try w.writeAll(" with icon POSIX file \"");
    try appendEscaped(w, path);
    try w.writeAll("\"");
    return true;
}

fn appendEscaped(w: anytype, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(c),
    };
}

/// `[]const u8` slice → NSString (UTF-8). 길이를 함께 전달하므로 NUL 종료나
/// 고정 stack buffer가 필요 없고, NSString이 전체 byte를 자기 storage로 복사한다.
fn nsStringFromSlice(s: []const u8) objc.id {
    const NSString = objc.getClass("NSString");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const raw = alloc(NSString, objc.sel("alloc")) orelse return null;
    const initBytes = objc.objcSend(fn (objc.id, objc.SEL, [*]const u8, usize, usize) callconv(.c) objc.id);
    const value = initBytes(raw, objc.sel("initWithBytes:length:encoding:"), s.ptr, s.len, 4) orelse return null; // NSUTF8StringEncoding
    const autorelease = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    return autorelease(value, objc.sel("autorelease"));
}
