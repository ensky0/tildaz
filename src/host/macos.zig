// macOS host — drop-down terminal entry point.
//
// 진행 상태는 이슈 #108 참고.
//
//   M1 — host 골격 + fail-fast 메시지 (5a336db).
//   M2 — NSWindow + CAMetalLayer 빈 화면 + Cmd+Q (ae2328b).
//   M3 — borderless + dock rect + F1 글로벌 핫키 토글. (현재)
//   M3.5 — config.zig platform-leak 정리, NSAlert 기반 config 에러.
//   M4 — 모니터/DPI 변화 시 재적용.
//   M5 — POSIX PTY + ghostty-vt + CoreText/Metal 글리프.
//   M6 — 한글 IME.
//
// M3 의 검증 포인트 (옵션 D 핵심 가설):
//   F1 두 번 → 윈도우 hide/show 토글에서 잔상 / 깜박임 없음.
//   사용자 드래그 리사이즈는 borderless + non-resizable styleMask 로 OS 차단.
//   #75 가 6번 시도해도 못 풀던 \"드래그 중 잔상\" 시나리오를 원천 회피.

const std = @import("std");
const run_options = @import("../run_options.zig");
const Runtime = @import("../runtime.zig").Runtime;
const app_version = @import("../version.zig");
const objc = @import("../macos_objc.zig");
const config = @import("../config.zig");
const physical_key = @import("../physical_key.zig");
const ghostty = @import("ghostty-vt");
const mouse_report = @import("../mouse_report.zig");
const key_encode = @import("../key_encode.zig");
const display_width = @import("../font/display_width.zig");
const renderer_module = @import("../renderer.zig");
const terminal_size = @import("../font/terminal_size.zig");
const font_spec = @import("../font/spec.zig");
// macOS 전용 host — render present/합성 게이트(#255 Phase 2) free 함수 직접 접근.
const mac_renderer = @import("../renderer/macos.zig");
const ui_metrics = @import("../ui_metrics.zig");
const scrollbar = @import("../scrollbar.zig");
const terminal = @import("../terminal.zig");
const terminal_interaction = @import("../terminal_interaction.zig");
const link = @import("../link.zig");
const tab_interaction = @import("../tab_interaction.zig");
const tab_layout = @import("../tab_layout.zig");
const tab_actions = @import("../tab_actions.zig");
const app_actions = @import("../app_actions.zig");
const input_policy = @import("../input_policy.zig");
const session_core = @import("../session_core.zig");
const pane_layout = @import("../pane_layout.zig");
const themes = @import("../themes.zig");
const dialog = @import("../dialog.zig");
const messages = @import("../messages.zig");
const command_menu = @import("../command_menu.zig");
const search_bar = @import("../search_bar.zig");
const search_input = @import("../search_input.zig");
const about = @import("../about.zig");
const log = @import("../log.zig");
const key_tool = @import("../key_tool.zig");
const perf = @import("../perf.zig");
const frame_wake = @import("../frame_wake.zig");
const frame_gate = @import("../frame_gate.zig");
const instance_context = @import("../instance_context.zig");
const instances = @import("../instances.zig");

pub fn showPanic(msg: []const u8, addr: usize, _: ?*std.lang.StackTrace) noreturn {
    log.logPanic(msg, addr);
    var buf: [512]u8 = undefined;
    const text = std.mem.print(&buf, messages.panic_format, .{ msg, addr }) catch messages.panic_fallback_msg;
    dialog.showError(g_rt, messages.crash_title, text);
    std.process.exit(1);
}

/// #869 — `tildaz --key`. 창 없이 캡처 다이얼로그 하나만 띄우고, 닫힐 때까지 돈다.
///
/// `run()` 의 앞부분과 같은 준비다 — `NSApplication` 을 얻고 Accessory 로 둔 뒤 다이얼로그
/// backend 를 연다. 그 뒤로는 `run()` 을 거치지 않는다.
pub fn runKeyTool(rt: Runtime, allocator: std.mem.Allocator) void {
    const NSApplication = objc.getClass("NSApplication");
    const sharedApp = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const app = sharedApp(NSApplication, objc.sel("sharedApplication")) orelse return;
    const setActivationPolicy = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) bool);
    _ = setActivationPolicy(app, objc.sel("setActivationPolicy:"), NSApplicationActivationPolicyAccessory);
    @import("../dialog/macos.zig").markNSAppReady();
    const Copy = struct {
        fn copy(_: *anyopaque, text: [:0]const u8) void {
            // 복사 경로는 host 인자를 쓰지 않는다 (`NSPasteboard.general` 에 바로 쓴다).
            macHostClipboardCopy(undefined, text);
        }
    };
    var ctx: u8 = 0;
    key_tool.run(rt, allocator, .{ .copier = .{ .ctx = &ctx, .copy_fn = Copy.copy }, .echo = true });
}

pub fn showFatalRunError(rt: Runtime, allocator: std.mem.Allocator, err: anyerror) void {
    // #577 — `rt` 를 인자로 받는다. `g_rt` 는 `run()` 안에서만 심어지는데 launcher 실패
    // 경로는 `run()` 을 거치지 않아 `undefined` 를 읽었다 (Windows host 주석 참고).
    _ = allocator;
    log.logRunFailed(err);
    var buf: [256]u8 = undefined;
    const config_notice = config.pendingFatalNotice();
    const text = messages.runFailureMessage(&buf, err, config_notice);
    dialog.showError(rt, messages.error_title, text);
}

// AppKit / Metal 상수.
const NSWindowStyleMaskBorderless: c_ulong = 0;
const NSWindowStyleMaskTitled: c_ulong = 1 << 0;
const NSWindowStyleMaskFullSizeContentView: c_ulong = 1 << 15;
const NSBackingStoreBuffered: c_ulong = 2;
// `Regular` (0) = Dock + Cmd+Tab + 메뉴바 등장 (일반 앱).
// `Accessory` (1) = Dock / Cmd+Tab 안 보임, 메뉴바도 우리 앱 메뉴 안 뜸. drop-down
//   터미널 정체성. Info.plist 의 LSUIElement = true 와 같은 효과지만 코드 레벨이라
//   LaunchServices 캐시 / 직접 실행 / open 실행 무관하게 즉시 적용된다.
const NSApplicationActivationPolicyAccessory: c_long = 1;
const MTLPixelFormatBGRA8Unorm: c_ulong = 80;
// `standardWindowButton:` 인덱스 — close=0, miniaturize=1, zoom=2.
const NSWindowCloseButton: c_long = 0;
const NSWindowMiniaturizeButton: c_long = 1;
const NSWindowZoomButton: c_long = 2;
// `setTitleVisibility:` 의 NSWindowTitleHidden = 1.
const NSWindowTitleHidden: c_long = 1;

// CGEventFlags modifier 마스크 (CGEventTypes.h). Carbon modifier (1<<8 등) 와
// 다른 비트 위치. 예: command = 1<<20.
const kCGEventFlagMaskCommand: u64 = 0x00100000;
const kCGEventFlagMaskShift: u64 = 0x00020000;
const kCGEventFlagMaskAlternate: u64 = 0x00080000; // = Option
const kCGEventFlagMaskControl: u64 = 0x00040000;
const kCGEventFlagsAllModifiers: u64 = kCGEventFlagMaskCommand | kCGEventFlagMaskShift | kCGEventFlagMaskAlternate | kCGEventFlagMaskControl;

const CGFloat = f64;
const NSRect = extern struct { origin: NSPoint, size: NSSize };
const NSPoint = extern struct { x: CGFloat, y: CGFloat };
const NSSize = extern struct { width: CGFloat, height: CGFloat };

// CGEventTap FFI (CoreGraphics).
//
// Apple DTS 권장 패턴: CGEventTapCreate 로 system-wide 키보드 이벤트 가로채기
// + CFRunLoopAddSource 로 NSApp 의 main run loop 에 통합. Carbon RegisterEvent
// HotKey 와 달리 Apple Developer 인증서 sign 없이도 동작 (단 \"Input Monitoring\"
// 권한 필요 — 사용자가 시스템 설정에서 활성화).
//
// 참고: ghostty Quick Terminal 의 GlobalEventTap.swift 도 같은 길.
const CGEventRef = ?*anyopaque;
const CFMachPortRef = ?*anyopaque;
const CFRunLoopSourceRef = ?*anyopaque;
const CFRunLoopRef = ?*anyopaque;
const CFStringRef = ?*anyopaque;

const CGEventTapLocation = c_int;
const CGEventTapPlacement = c_int;
const CGEventTapOptions = c_int;
const CGEventMask = u64;
const CGEventField = u32;
const CGEventType = c_int;

const kCGSessionEventTap: CGEventTapLocation = 1;
const kCGHeadInsertEventTap: CGEventTapPlacement = 0;
const kCGEventTapOptionDefault: CGEventTapOptions = 0;
const kCGEventKeyDown: CGEventType = 10;
// CGEventTap 이 OS 에 의해 자동 비활성화될 때 callback 으로 들어오는 special
// type (#146). callback 응답 timeout 또는 user input race 시 발생. -1 / -2 의
// signed 값이라 c_int (= CGEventType).
const kCGEventTapDisabledByTimeout: CGEventType = -2;
const kCGEventTapDisabledByUserInput: CGEventType = -1;
const kCGKeyboardEventKeycode: CGEventField = 9;

const CGEventTapCallBack = *const fn (
    proxy: ?*anyopaque,
    event_type: CGEventType,
    event: CGEventRef,
    userInfo: ?*anyopaque,
) callconv(.c) CGEventRef;

extern fn CGEventTapCreate(
    tap: CGEventTapLocation,
    place: CGEventTapPlacement,
    options: CGEventTapOptions,
    eventsOfInterest: CGEventMask,
    callback: CGEventTapCallBack,
    userInfo: ?*anyopaque,
) CFMachPortRef;

extern fn CGEventTapEnable(tap: CFMachPortRef, enable: bool) void;

extern fn CGEventGetIntegerValueField(event: CGEventRef, field: CGEventField) i64;
extern fn CGEventGetFlags(event: CGEventRef) u64;

// #496 항목 2 — 라벨 표를 만들 때 keycode 마다 이벤트를 하나씩 지어 `NSEvent` 로
// 바꾼다. `CGEventKeyboardGetUnicodeString` 은 쓰지 않는다 — 그쪽은 **프로세스가
// 시작할 때의 layout 에 고정**되어 전환을 못 따라온다 (실측). 우리가 쓰는
// `charactersByApplyingModifiers:` 는 이벤트가 어느 source 에서 났든 *지금* layout
// 으로 번역하므로, 여기서 만든 source 가 낡아도 결과가 맞다.
const kCGEventSourceStateHIDSystemState: u32 = 1;
extern fn CGEventSourceCreate(state_id: u32) ?*anyopaque;
extern fn CGEventCreateKeyboardEvent(source: ?*anyopaque, virtual_key: u16, key_down: bool) CGEventRef;

extern fn CFMachPortCreateRunLoopSource(
    allocator: ?*anyopaque,
    port: CFMachPortRef,
    order: usize,
) CFRunLoopSourceRef;

extern fn CFRunLoopGetMain() CFRunLoopRef;
extern fn CFRunLoopAddSource(runloop: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef) void;
extern fn CFRunLoopRemoveSource(runloop: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef) void;
extern fn CFMachPortInvalidate(port: CFMachPortRef) void;

// #387 — 사양 A 의 macOS 쪽 지점. run loop 이 **잠들기 직전** (= 처리할 이벤트가 없다) 에
// 밀린 PTY 출력을 한 번 더 파싱한다. Windows 의 "`PeekMessage` 가 비었다" 와 같은 의미이고,
// `CADisplayLink` 는 run loop source 라 vsync 마다 먼저 서비스되므로 렌더가 굶지 않는다.
const CFRunLoopObserverRef = ?*anyopaque;
const CFOptionFlags = usize; // CFOptionFlags = unsigned long
const CFIndex = isize; // CFIndex = signed long
/// `CFRunLoopActivity` 의 `kCFRunLoopBeforeWaiting` (Apple 의 CFRunLoop.h — `1 << 5`).
const kCFRunLoopBeforeWaiting: CFOptionFlags = 1 << 5;
const CFRunLoopObserverCallBack = *const fn (
    observer: CFRunLoopObserverRef,
    activity: CFOptionFlags,
    info: ?*anyopaque,
) callconv(.c) void;
extern fn CFRunLoopObserverCreate(
    allocator: ?*anyopaque,
    activities: CFOptionFlags,
    repeats: u8, // CoreFoundation `Boolean` = unsigned char
    order: CFIndex,
    callout: CFRunLoopObserverCallBack,
    context: ?*anyopaque,
) CFRunLoopObserverRef;
extern fn CFRunLoopAddObserver(runloop: CFRunLoopRef, observer: CFRunLoopObserverRef, mode: CFStringRef) void;
extern fn CFRunLoopWakeUp(runloop: CFRunLoopRef) void;

// #770 — 다음 마감에 display link 를 다시 켜는 타이머 (Apple `CFRunLoop.h`).
const CFRunLoopTimerRef = ?*anyopaque;
const CFRunLoopTimerCallBack = *const fn (timer: CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void;
extern fn CFRunLoopTimerCreate(
    allocator: ?*anyopaque,
    fire_date: f64, // CFAbsoluteTime
    interval: f64, // CFTimeInterval
    flags: CFOptionFlags,
    order: CFIndex,
    callout: CFRunLoopTimerCallBack,
    context: ?*anyopaque,
) CFRunLoopTimerRef;
extern fn CFRunLoopAddTimer(runloop: CFRunLoopRef, timer: CFRunLoopTimerRef, mode: CFStringRef) void;
extern fn CFRunLoopTimerSetNextFireDate(timer: CFRunLoopTimerRef, fire_date: f64) void;
extern fn CFAbsoluteTimeGetCurrent() f64;

// #439 — PTY 출력 도착을 main run loop 에 알리는 **version 0 custom source**.
//
// 이것이 없던 동안 유휴에서는 `CADisplayLink` 의 vsync fire 가 유일한 깨우기였고, 그래서
// 프레임 주기가 그대로 응답 지연이 됐다 (실측 평균 5.83 ms · 최악 9.51 ms · 120 Hz).
//
// **`CFRunLoopSourceSignal` + `CFRunLoopWakeUp` 은 다른 스레드에서 불러도 된다** (Apple 의
// CFRunLoop.h 가 CFRunLoop 계열 중 이 둘을 thread-safe 로 명시한다). 그래서 PTY read thread
// 가 직접 부를 수 있고, 실제 처리는 main thread 의 `perform` 콜백에서 일어난다.
//
// version 0 source 는 `signal` 된 뒤 run loop 이 한 번 돌 때 `perform` 이 불리고 자동으로
// 신호가 내려간다 — 우리가 따로 지울 것이 없고, 연달아 signal 해도 perform 은 한 번이라
// **coalescing 이 공짜**다 (Windows 는 `output_wake_pending` 으로 직접 해야 했다).
const CFRunLoopSourceContext = extern struct {
    version: CFIndex = 0,
    info: ?*anyopaque = null,
    retain: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque = null,
    release: ?*const fn (?*const anyopaque) callconv(.c) void = null,
    copyDescription: ?*const fn (?*const anyopaque) callconv(.c) CFStringRef = null,
    equal: ?*const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) u8 = null,
    hash: ?*const fn (?*const anyopaque) callconv(.c) usize = null,
    schedule: ?*const fn (?*anyopaque, CFRunLoopRef, CFStringRef) callconv(.c) void = null,
    cancel: ?*const fn (?*anyopaque, CFRunLoopRef, CFStringRef) callconv(.c) void = null,
    perform: ?*const fn (?*anyopaque) callconv(.c) void = null,
};
extern fn CFRunLoopSourceCreate(
    allocator: ?*anyopaque,
    order: CFIndex,
    context: *CFRunLoopSourceContext,
) CFRunLoopSourceRef;
extern fn CFRunLoopSourceSignal(source: CFRunLoopSourceRef) void;

// GCD — 콜백 안에서 tap 자기 자신을 destroy 하기 위해 main run loop 의
// 다음 turn 으로 작업 deferral. `dispatch_get_main_queue()` 는 macOS 헤더에
// static inline 이라 link symbol 없음 — 실제 export 되는 `_dispatch_main_q`
// 글로벌 변수의 주소를 dispatch_queue_t 로 직접 사용 (Apple SDK 가 헤더에서
// 그렇게 풀어내는 것과 동일).
extern var _dispatch_main_q: anyopaque;
const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;
extern fn dispatch_async_f(queue: *anyopaque, ctx: ?*anyopaque, work: dispatch_function_t) void;

// render 는 CADisplayLink (`NSWindow.displayLink(target:selector:)`, macOS 14+)
// 가 vsync 마다 main thread 에서 구동한다. 시스템이 합성 타이밍/재생률을 관리
// 하고, 창이 디스플레이에 없으면(hidden) AppKit 이 link 를 자동 suspend 해
// idle 시 render 0 — 옛 CFRunLoopTimer(60fps 무조건 fire)를 대체 (#255).

// kCFRunLoopCommonModes 는 CFString 상수 (Apple 의 CFRunLoop.h). NSString 과
// toll-free bridge 라 NSRunLoop addToRunLoop:forMode: 의 mode 로도 쓴다.
extern const kCFRunLoopCommonModes: CFStringRef;

// Input Monitoring 권한 (macOS 10.15+).
/// 이 Mac 의 macOS 메이저 버전. 못 읽으면 0.
///
/// `NSProcessInfo` 대신 `sysctlbyname` 을 쓴다 — `operatingSystemVersion` 은 구조체를
/// 주고받아 objc 호출의 ABI 를 타지만, 이쪽은 평범한 C 함수라 확인할 것이 적다.
/// `kern.osproductversion` 은 제품 버전 문자열 ("27.0") 을 그대로 준다.
fn macosMajorVersion() u32 {
    var buf: [64]u8 = undefined;
    var len: usize = buf.len;
    if (std.c.sysctlbyname("kern.osproductversion", &buf, &len, null, 0) != 0) return 0;
    if (len == 0) return 0;
    const text = buf[0 .. len - 1]; // 끝의 NUL 제외
    const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
    return std.fmt.parseInt(u32, text[0..dot], 10) catch 0;
}

/// 사용자 화면에 실제로 있는 권한 이름 ([#674](https://github.com/ensky0/tildaz/issues/674)).
///
/// macOS 27 이 `Accessibility` 를 `Device Control and Data Access` 로 바꿨다. 두 문자열은
/// 그 OS 의 `SecurityPrivacyExtension` 리소스에서 읽은 값이고, 경계가 27 인 것은 macOS 26 의
/// Apple 지원 문서에 새 이름이 없는 것으로 확인했다.
///
/// **버전을 못 읽으면 새 이름을 쓴다.** 앞으로 27 이상이 다수가 되고, 틀렸을 때 잃는 것이
/// 양쪽 다 "없는 메뉴 이름을 읽는 것" 으로 같기 때문이다.
fn accessibilityPermissionLabel() []const u8 {
    const major = macosMajorVersion();
    if (major != 0 and major < 27) return messages.macos_accessibility_label_legacy;
    return messages.macos_accessibility_label_modern;
}

extern fn CGPreflightListenEventAccess() bool;
extern fn CGRequestListenEventAccess() bool;

// Accessibility (손쉬운 사용) 권한 — `kCGEventTapOptionDefault` (active tap)
// 으로 이벤트 변경 / 삼키기 시 macOS 가 추가로 요구. ListenOnly 면 Input
// Monitoring 만으로 충분하지만, 우리는 F1/Cmd+Q 를 다른 앱에 전달 안 되게
// consume 해야 하므로 active 가 필수.
extern fn AXIsProcessTrusted() bool;

// #909 — 권한이 없을 때 macOS 가 앱을 목록에 넣고 안내 창을 띄우게 하는 요청이다.
// `AXIsProcessTrusted` 는 묻기만 해서 목록에 아무것도 남지 않는다. `AXUIElement.h` 는
// `kAXTrustedCheckOptionPrompt` 를 "앱을 시작할 때 늘 경고하는 데" 쓰라고 적고, 알림은
// 비동기라 반환값과 무관하다고 적는다. Ghostty 의 전역 단축키도 같은 호출 뒤 1 초마다
// 다시 확인한다 (`macos/Sources/Features/Global Keybinds/GlobalEventTap.swift`).
extern fn AXIsProcessTrustedWithOptions(options: ?*const anyopaque) bool;
extern const kAXTrustedCheckOptionPrompt: ?*const anyopaque;
extern const kCFBooleanTrue: ?*const anyopaque;
extern const kCFTypeDictionaryKeyCallBacks: opaque {};
extern const kCFTypeDictionaryValueCallBacks: opaque {};
extern fn CFDictionaryCreate(
    allocator: ?*anyopaque,
    keys: [*]const ?*const anyopaque,
    values: [*]const ?*const anyopaque,
    count: CFIndex,
    key_callbacks: *const anyopaque,
    value_callbacks: *const anyopaque,
) ?*anyopaque;
extern fn CFRunLoopTimerInvalidate(timer: CFRunLoopTimerRef) void;
extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;

/// `atexit` 핸들러 — Cmd+Q (NSApp `terminate:`) 가 defer 거치지 않고 `exit()`
/// 직행하므로 run() 의 `defer logStop` 이 안 불린다. `atexit` 는 `exit()`
/// 호출되면 동작하니 여기서 [exit] 라인 기록.
fn atExitLogStop() callconv(.c) void {
    // #396 — 측정 인스턴스면 종료 직전에 perf 스냅숏을 남긴다. Linux · Windows 는
    // `run()` 의 `defer` 로 같은 일을 하지만, 여기는 Cmd+Q 가 `exit()` 직행이라
    // defer 가 안 불려서 이 핸들러 안에 둔다 — 이 함수가 존재하는 이유와 같다.
    // 로그 파일이 닫히기 전이어야 하므로 `logStop` 앞이다. worker 는 no-op.
    perf.dumpOnExit(g_rt);
    log.logStop(app_version.string);
}

// NSApplication delegate — `applicationShouldTerminate:` 한 메서드만 구현.
// 모든 `terminate:` 호출 (`quit` 단축키 / 마지막 탭 종료) 가 진입하기 전에
// macOS 가 이 hook 을 거치게 해 사용자에게 confirm 을 물음 (#116).
const NSTerminateCancel: c_long = 0;
const NSTerminateNow: c_long = 1;

/// 종료 직전 confirm. count == 0 (마지막 탭 PTY exit 후 자동 종료) 만 skip —
/// 이미 사용자 의도된 종료 path. 단일 탭 (count==1) 도 confirm — 사용자 정책.
fn applicationShouldTerminate(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) c_long {
    // #317 — programmatic `terminate:`도 confirm 전에 공통 shortcut 정책을
    // 적용한다. `quit` 단축키는 `runKeyAction` 에서 먼저 적용하므로 여기서는 no-op이고,
    // Cancel 뒤 재시도도 첫 호출에서 pending 상태가 이미 비어 no-op이다.
    applyShortcutInputPolicy(.quit);
    const n = g_session.count();
    if (n == 0) return NSTerminateNow;
    var msg_buf: [256]u8 = undefined;
    const msg = dialog.quitConfirmMessage(&msg_buf, n, g_session.totalPaneCount()) orelse return NSTerminateNow;
    return if (dialog.showConfirm(g_rt, messages.quit_confirm_title, msg)) NSTerminateNow else NSTerminateCancel;
}

/// #195 — 다른 app 활성화 시 우리 NSWindow level 을 normal (0) 로 떨어뜨림.
/// 그 app 이 z-order 상 위로 올라오고, 우리는 *visible 유지* (drop-down 본분 —
/// hide 안 함, 다른 app 뒤에 보임). 다시 우리 app 활성화 (`DidBecomeActive`)
/// 시 popUpMenu (101) 로 복귀 — dock / menu bar 위에 우리가 다시 자리잡음.
///
/// IME 후보 panel (`lowerWindowForImePanel`) 경로와는 별개 — 그쪽은 우리 app
/// 활성 + IME 후보 표시 시 floating (3) 으로 잠깐 낮춤. `setPopupWindowLevel`
/// 호출 시 `g_ime_panel_window_lowered=false` 까지 한 번 reset — IME 가 다시
/// 후보 띄울 때 `lowerWindowForImePanel` 재호출.
fn applicationDidResignActive(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    if (!g_visible) return;
    // #390 — z-order 양보와 같은 지점에서 열린 command menu 도 닫는다. 창 *밖*
    // 클릭은 mouseDown 이 우리에게 오지 않으므로 (native menu 의 pointer grab 이
    // 우리 overlay 에는 없다) focus 상실이 유일한 훅이다. 이 delegate 는 다른
    // *앱* 활성화에만 오므로 (같은 앱의 NSAlert 는 안 옴) 오탐이 없다.
    if (g_command_menu_open) closeCommandMenu();
    if (g_config.always_on_top) return; // #929 — 양보하지 않는다
    const NSNormalWindowLevel: c_int = 0;
    setMainWindowLevel(NSNormalWindowLevel);
}

fn applicationDidBecomeActive(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    if (!g_visible) return;
    // #794 — 모달 다이얼로그가 떠 있으면 올리지 않는다. 다이얼로그는 띄우기 전에 터미널을 보통
    // 높이로 낮추는데 (`dialog/macos.zig` 의 `lowerHostLevel`), 앱이 비활성일 때 뜬 다이얼로그 (권한
    // 안내 등) 는 모달 안에서 앱을 활성화하고, 그때 여기서 터미널을 팝업 높이로 되올려 다이얼로그를
    // 덮었다 (2026-10-19 macOS 27.0.1 실측). 다이얼로그가 닫히면 `restoreHostLevel` 이 되올린다.
    if (g_app) |app| {
        const getObj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        if (getObj(app, objc.sel("modalWindow")) != null) return;
    }
    setPopupWindowLevel();
}

fn createNewInstance() void {
    // #382 — 측정 인스턴스는 새 instance 요청을 처리하지 않는다. 처리하면
    // `new_instance.handle` 이 launcher lock 을 잡고 프롬프트를 띄우며, 사용자가 키를
    // 누르면 config 생성 · `shortcut_sync` · `autostart` · `spawnWorker` 까지 간다 —
    // 측정 프로세스가 worker 를 spawn 하는 것은 그 자체로 잘못이다.
    //
    // **실기로 확인한 문제다** (macOS, 2026-08-04): 측정 인스턴스만 띄운 상태에서 새
    // instance 알림을 보내니 측정 프로세스의 스택이 `dialog.promptHotkey` →
    // `-[NSAlert runModal]` 이었다. worker 가 함께 떠 있을 때 드러나지 않았던 이유는
    // worker 가 launcher lock 을 먼저 잡아 측정 쪽이 `acquireLauncherLock` 에서 대기만
    // 했기 때문이다 — 조건이 조금 달라지면 측정 쪽이 프롬프트를 띄운다.
    //
    // 아래 observer 미등록과 중복이 아니다. 이 함수는 `applicationShouldHandleReopen`
    // (Dock 클릭 · `open`) 으로도 불리고, 그 경로는 observer 와 무관하다.
    if (@import("../instance_context.zig").isStress()) return;
    if (@import("../instance_context.zig").requireWorkerIndex() == 0) {
        repositionWindow();
        showWindow();
        @import("../new_instance.zig").handle(g_rt, g_rt.gpa);
    } else {
        @import("../instance_request.zig").send(g_rt) catch {};
    }
}

fn applicationShouldHandleReopen(_: objc.id, _: objc.SEL, _: objc.id, _: bool) callconv(.c) bool {
    createNewInstance();
    return false;
}

fn newInstanceNotification(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    if (@import("../instance_context.zig").requireWorkerIndex() == 0) createNewInstance();
}

fn hotkeyCaptureBeginNotification(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    @import("../hotkey_capture/macos.zig").setSuspended(true);
}

fn hotkeyCaptureEndNotification(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    @import("../hotkey_capture/macos.zig").setSuspended(false);
}

var g_app_delegate_class: ?objc.Class = null;
var g_app_delegate_instance: objc.id = null;
var g_new_instance_observer_registered = false;

// #732 — `contents` 를 바꿀 때 Core Animation 의 기본 애니메이션 (0.25 초 페이드) 이 붙지
// 않게 하는 `CALayer` 서브클래스. `actionForKey:` 가 늘 `NSNull` 을 돌려준다 — ghostty
// `IOSurfaceLayer.zig` 의 `getSubclass` 와 같다.
extern "QuartzCore" const kCAGravityTopLeft: objc.id;
var g_surface_layer_class: ?objc.Class = null;

fn surfaceLayerActionForKey(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) objc.id {
    const NSNull = objc.getClass("NSNull");
    return objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id)(NSNull, objc.sel("null"));
}

fn surfaceLayerClass() !objc.Class {
    if (g_surface_layer_class) |c| return c;
    const CALayer = objc.getClass("CALayer");
    const cls = objc.objc_allocateClassPair(CALayer, "TildazSurfaceLayer", 0) orelse
        return error.MetalLayerAllocFailed;
    if (!objc.class_addMethod(cls, objc.sel("actionForKey:"), @ptrCast(&surfaceLayerActionForKey), "@@:@"))
        return error.MetalLayerAllocFailed;
    objc.objc_registerClassPair(cls);
    g_surface_layer_class = cls;
    return cls;
}

fn installAppDelegate() !void {
    if (g_app_delegate_instance != null) return;
    const NSObject = objc.getClass("NSObject");
    const cls = objc.objc_allocateClassPair(NSObject, "TildazAppDelegate", 0) orelse
        return error.AppDelegateAllocFailed;
    // 시그니처: 반환 NSApplicationTerminateReply (NSUInteger 호환 c_long),
    //         self (id) + _cmd (SEL) + sender (NSApplication id).
    if (!objc.class_addMethod(cls, objc.sel("applicationShouldTerminate:"), @ptrCast(&applicationShouldTerminate), "Q@:@"))
        return error.AppDelegateAddMethodFailed;
    // #195 — focus loss / regain z-order toggle. visible 유지, level 만 조정.
    if (!objc.class_addMethod(cls, objc.sel("applicationDidResignActive:"), @ptrCast(&applicationDidResignActive), "v@:@"))
        return error.AppDelegateAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("applicationDidBecomeActive:"), @ptrCast(&applicationDidBecomeActive), "v@:@"))
        return error.AppDelegateAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("applicationShouldHandleReopen:hasVisibleWindows:"), @ptrCast(&applicationShouldHandleReopen), "B@:@B"))
        return error.AppDelegateAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("newInstanceNotification:"), @ptrCast(&newInstanceNotification), "v@:@"))
        return error.AppDelegateAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("hotkeyCaptureBeginNotification:"), @ptrCast(&hotkeyCaptureBeginNotification), "v@:@"))
        return error.AppDelegateAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("hotkeyCaptureEndNotification:"), @ptrCast(&hotkeyCaptureEndNotification), "v@:@"))
        return error.AppDelegateAddMethodFailed;
    objc.objc_registerClassPair(cls);
    g_app_delegate_class = cls;

    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const inst = init_obj(alloc(cls, objc.sel("alloc")) orelse return error.AppDelegateInitFailed, objc.sel("init")) orelse
        return error.AppDelegateInitFailed;
    g_app_delegate_instance = inst;

    const setDelegate = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setDelegate(g_app, objc.sel("setDelegate:"), inst);

    const Center = objc.getClass("NSDistributedNotificationCenter");
    const getCenter = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    if (getCenter(Center, objc.sel("defaultCenter"))) |center| {
        const addObserver = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.SEL, objc.id, objc.id) callconv(.c) void);
        // #382 — 측정 인스턴스는 이 알림을 **받지 않는다.** `instance_request.send` 는
        // 세션 전역 이름으로 broadcast 하므로 (index 가 이름에 없다) 등록해 두면 worker 와
        // 함께 받는다. Windows 는 창 타이틀로 찾아서 (`FindWindowW`) 정체 분리로 막히고
        // Linux 는 socket listener 를 만들지 않아 막히는데, macOS 만 이 경로가 열려 있었다.
        //
        // `installAppDelegate` 을 통째로 건너뛰면 안 된다 — `applicationShouldTerminate`
        // 훅 등 측정에도 필요한 것을 함께 설치한다. 그래서 등록 지점만 가드한다.
        if (!instance_context.isStress()) {
            addObserver(
                center,
                objc.sel("addObserver:selector:name:object:"),
                inst,
                objc.sel("newInstanceNotification:"),
                objc.nsString(@import("../instance_request/macos.zig").notification_name),
                null,
            );
            g_new_instance_observer_registered = true;
        }
        const capture = @import("../hotkey_capture/macos.zig");
        addObserver(center, objc.sel("addObserver:selector:name:object:"), inst, objc.sel("hotkeyCaptureBeginNotification:"), objc.nsString(capture.begin_notification_name), null);
        addObserver(center, objc.sel("addObserver:selector:name:object:"), inst, objc.sel("hotkeyCaptureEndNotification:"), objc.nsString(capture.end_notification_name), null);
    }
}

extern fn MTLCreateSystemDefaultDevice() objc.id;

// 글로벌 toggle 상태 — CGEventTap 콜백 (C 시그니처) 이 NSApp / window / config
// 에 접근하려면 어딘가 보관해야 함. M3 단계에서 host 가 한 인스턴스만 띄우므로
// 모듈 전역으로 충분. M5 이후 multi-window / multi-tab 으로 확장 시 userdata
// 포인터 패턴으로 옮길 예정.
var g_app: objc.id = null;
var g_window: objc.id = null;
var g_visible: bool = false;
var g_config: config.Config = .{};
/// #693 — 터미널 글자 크기. renderer 를 만들기 직전에 `g_config` 로 채운다.
var g_font_size: terminal_size.TerminalFontSize = undefined;

// --- #496 항목 2 — 라벨 매칭이 쓰는 layout 상태 ---
//
// 라벨 binding (`cmd+w`) 은 *지금 layout 이 그 자리에 둔 글자*와 비교한다. 그런데
// 키릴 · 한글처럼 **라틴 글자를 한 자도 못 내는** layout 에서는 비교 대상이 아예
// 없어서 글자 단축키가 전부 죽는다 (실측: `ru` · 2-Set Korean 모두 라틴 0 개).
// 그래서 Linux 와 같은 라틴 fallback 을 둔다 — 그 layout 에서만 US 자리로 매칭한다.
//
// 판정에 쓰는 표는 layout 이 바뀔 때만 다시 만든다. 바뀌었는지는
// `NSTextInputContext.selectedKeyboardInputSource` 로 안다 — 헤더가 *"The ID
// corresponds to the kTISPropertyInputSourceID attribute"* 라고 적는 값이고,
// **Carbon 을 링크하지 않고** 현재 layout 을 식별할 수 있는 유일한 길이다.

/// 마지막으로 본 입력 소스 ID (`com.apple.keylayout.French` 등).
var g_layout_id: [192]u8 = undefined;
var g_layout_id_len: usize = 0;
/// 한 번이라도 표를 만들었는가. ID 조회가 실패해도 첫 회에는 표를 만들어야 한다.
var g_layout_table_built: bool = false;

/// 지금 layout 이 낼 수 있는 라벨 (인쇄 가능 ASCII, 소문자 정규화). **Shift 를 눌러야
/// 나오는 글자도 담는다** — AZERTY 숫자열이 그렇다 (무시프트는 `&é"'(-è_çà`).
var g_layout_labels: [128]bool = @splat(false);

/// binding 별 라틴 fallback 자리. `null` = fallback 없음 (= 그 라벨을 낼 수 있는 layout).
var g_binding_fallbacks: [config.MAX_KEY_BINDINGS]?config.PhysicalCode =
    @splat(null);
/// #451 — 진입점이 만든 `Io` · 환경변수. macOS host 는 Cocoa 콜백이 전역에서 도는
/// 구조라 (`g_host` · `g_config` 와 같은 자리) 여기 보관한다. `run(rt, …)` 이 심는다.
var g_rt: Runtime = undefined;
/// 멀티탭 컬렉션 (#111 M11.1). 현재 단계는 데이터 모델만 도입 — 실제로는
/// 단일 탭만 생성. PTY / Terminal / Stream / 마우스 selection 은 모두 활성
/// 탭의 필드. host 코드는 `g_session.activeTab().?.{pty,terminal,...}` 로 access.
///
/// thread safety (M5.1 노트): UI thread 가 terminal 을 안 읽으므로 PTY read
/// thread 가 직접 stream parsing 해도 race 없음. 멀티탭 도입해도 활성 탭만
/// 렌더링 + 입력 받으니 동일 — 단 closeTab 은 read thread 가 살아 있을 때
/// 위험하므로 후속 milestone 에서 join 처리.
var g_session: session_core.SessionCore = undefined;

/// #382 — 측정용 실행 옵션. `run()` 이 받아 여기 저장하고, 아래 네 지점이 참조한다:
/// 전역 핫키 등록 · 창 표시 · 창 크기 (`dockRect`) · 첫 탭의 셸.
var g_run_opts: run_options.RunOptions = .{};
/// PTY 자식 종료 시 read thread 가 enqueue, main thread (renderFrameTick) 가
/// drain. session_core 의 tab_exit_fn 이 read thread context 에서 불리는데
/// 거기서 closeTabByExitToken 직접 호출하면 self-join deadlock — read thread 가
/// 자기 자신을 join 하게 됨. Windows 의 PostMessage 패턴과 같은 의도이지만
/// CFRunLoop 우회 — 단순 mutex-protected queue 로 충분 (renderFrameTick 가
/// main thread 에서 매 frame drain).
var g_pending_close_buf: std.ArrayList(usize) = .empty;
/// #451 — `Thread.Mutex` ➡️ `Io.Mutex` (릴리즈 노트 *Sync Primitives*). 잠그는 쪽이
/// read thread 라 취소 개념이 없어 `lockUncancelable` 을 쓴다 — `g_rt.io` 는 진입점이
/// 이미 채워 둔 값이다.
var g_pending_close_mutex: std.Io.Mutex = .init;
/// #255 Phase 2 — visible-but-idle render skip. displayLink 가 vsync 마다 fire 해도
/// 변화 없으면 그릴 게 없다. 렌더 필요 = ① PTY 출력(drainOutputForRender 반환)
/// ② 로컬 UI 변화(키/마우스/창 — 이 플래그) ③ preedit/autoscroll(force_render).
/// 셋 다 아니고 화면 표시까지 확정(frameWasPresented)되면 그 frame 의 render 작업을
/// skip(GPU 안 씀) — displayLink 는 visible 동안 계속 돌아 다음 변화를 다음 frame 이
/// 즉시 잡는다. 입력 핸들러·renderFrameTick 모두 main thread 라 atomic 불필요.
/// init=열림(첫 프레임). requestRender() 로 열고, 그리기 시작할 때 닫는다.
///
/// 규칙은 세 host 공통이다 (`frame_gate.zig`, #887). blink 위상 (#376) 도 여기가 기억한다.
var g_gate: frame_gate.Gate = .{};

/// #245 — drag-select auto-scroll (mac). 선택 드래그 중 포인터가 grid 위/아래 경계
/// 밖이면 방향(-1=위/older, +1=아래/newer, 0=비활성) + 마지막 drag px 저장. 60fps
/// 렌더 tick(renderFrameTick)이 이 동안 viewport 스크롤 + selection.update 재호출
/// → 포인터를 멈춰 둬도 연속 스크롤 + scrollback 까지 선택 연장. mouseUp 에서 0.
var g_sel_autoscroll_dir: i8 = 0;
var g_sel_autoscroll_next_ms: i64 = 0;
var g_last_drag_x: f32 = 0;
var g_last_drag_y: f32 = 0;

/// 윈도우 표시 모드 (#162). Windows `FullscreenMode` 와 동등 — cross-platform.
///   - .none: dock rect (config.dock_position / width / height / offset 기반)
///   - .monitor: NSScreen.frame 통째 = 메뉴바 + dock 까지 덮음 ("전체화면")
///   - .workarea: NSScreen.visibleFrame = 메뉴바 + dock 회피 ("풀스크린")
///
/// 토글 정책: 들어간 키로만 나옴 (self-symmetric). Cmd+Enter 로 .monitor 진입
/// 시 같은 키로만 dock 복귀, Shift+Cmd+Enter 는 no-op. 같은 패턴으로 .workarea.
/// `.monitor ↔ .workarea` 직접 transition 없음.
const FullscreenMode = enum { none, monitor, workarea };
var g_fullscreen_mode: FullscreenMode = .none;
/// 탭 drag-and-drop reorder state (#111 M11.6a). Windows `tab_interaction.DragState`
/// 그대로 사용 — cross-platform 모듈.
var g_drag: tab_interaction.DragState = .{};
/// 탭바 스크롤 오프셋 (픽셀, #117). 탭바 총 너비가 viewport 너비를 초과하면
/// 활성 탭이 보이도록 자동 이동. Windows `App.tab_scroll_x` 와 동일 정책 — 매
/// frame `renderFrameTick` 에서 `ensureActiveTabVisible` 가 갱신, drag 중에는
/// `tildazMouseDragged` 가 직접 갱신.
var g_tab_scroll_x_px: f32 = 0;
/// #268 2b — 탭바 컨트롤 버튼 (`<` `>` `×` `+`) 의 hover 대상. mouseMoved:
/// 마다 갱신, 변경 시에만 재렌더. 렌더러가 hover 배경 박스를 그림.
var g_tab_hover: tab_layout.Area = .none;
/// #329 command/shortcut menu 표시 상태.
var g_command_menu_open: bool = false;
/// #682 — 명령 메뉴 · About Tip 의 단축키 글자. 재료 (`[keys]` · hotkey) 가 config 를 읽을 때만
/// 정해지므로 `g_config` 를 읽은 직후 한 번 만든다 — 프레임마다 다시 만들 이유가 없다.
var g_menu_hints: command_menu.Hints = .{};
var g_command_menu_hover: ?command_menu.Command = null;
/// #329 — 메뉴 keyboard focus (Up/Down/Home/End/Tab 이동, Enter/Space 실행).
var g_command_menu_focus: ?command_menu.Command = null;
/// #329 — 작은 viewport 에서 entry 단위 scroll 의 첫 표시 entry 인덱스.
var g_command_menu_first: usize = 0;
/// #334 — 메뉴 wheel delta 누적 (트랙패드 과민 방지 — 12pt 당 1 entry).
var g_command_menu_scroll_accum: f64 = 0;
/// 사용자가 `<` / `>` 화살표를 눌러 viewport 를 옮긴 상태 (#117). 이 동안
/// `ensureActiveTabVisible` skip — 활성 탭 가려져도 그대로 (Firefox).
/// 활성 탭 변경 / drag reorder 끝 / 새 탭 생성 시 false 로 리셋.
var g_tab_scroll_user_override: bool = false;
/// `tab_actions.Host` 인스턴스 — module-level state (g_session 등) 를 cross-
/// platform helper API 로 노출. 모든 콜백은 mac specific (NSPasteboard, NSApp
/// terminate). invalidate 는 noop — mac 60fps timer 가 자동 redraw.
var g_host: tab_actions.Host = .{
    .session = &g_session,
    .override_ptr = &g_tab_scroll_user_override,
    .invalidate = macHostInvalidate,
    .clipboard_copy = macHostClipboardCopy,
    .terminate = macHostTerminate,
    .keep_alive = macHostKeepAlive,
};

fn macHostInvalidate(_: *tab_actions.Host) void {
    // #763 — 탭 전환 · reset 같은 탭 동작이 화면을 바꾼다. displayLink 는 vsync 마다 불리지만
    // 그리기 게이트 (`g_gate`) 가 닫혀 있으면 그리지 않는다. 예전에는 단축키가 지나는
    // `commitPendingInput` 의 요청에 우연히 기대고 있었다.
    requestRender();
}

/// NSPasteboard.general → clearContents → setString:forType:NSPasteboardTypeString.
/// text 는 caller 가 비어있지 않음 보장 (`tab_actions.copyActiveSelection` 가
/// len==0 검사 후 호출).
fn macHostClipboardCopy(_: *tab_actions.Host, text: [:0]const u8) void {
    const NSPasteboard = objc.getClass("NSPasteboard");
    const get_general = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const pb = get_general(NSPasteboard, objc.sel("generalPasteboard"));
    if (pb == null) return;
    const clear = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    _ = clear(pb, objc.sel("clearContents"));

    // text 가 std.heap allocator 에서 온 non-null-terminated slice — NSString
    // 의 stringWithBytes:length:encoding: 사용 (UTF8 = 4).
    const NSString = objc.getClass("NSString");
    const stringWithBytes = objc.objcSend(fn (objc.Class, objc.SEL, [*]const u8, usize, c_ulong) callconv(.c) objc.id);
    const ns_text = stringWithBytes(NSString, objc.sel("stringWithBytes:length:encoding:"), text.ptr, text.len, NSUTF8StringEncoding);
    if (ns_text == null) return;

    const setString = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id) callconv(.c) bool);
    const ns_type = objc.nsString("public.utf8-plain-text"); // = NSPasteboardTypeString
    _ = setString(pb, objc.sel("setString:forType:"), ns_text, ns_type);
}

/// #266 — 프로그램이 OSC 52 로 쓴 글자. 마우스 복사와 같은 NSPasteboard 경로다. macOS 에는
/// PRIMARY (가운데 클릭 저장소) 가 없어 `s` · `p` 대상은 버린다 — ghostty 도 그 대상을
/// 지원하지 않는다고 답한다 (`apprt/embedded.zig` 의 `supportsClipboard(.primary)`).
fn macClipboardWrite(_: ?*anyopaque, target: session_core.SessionCore.ClipboardTarget, text: [:0]const u8) void {
    if (target != .clipboard) return;
    macHostClipboardCopy(&g_host, text);
}

/// #877 — 마지막 탭이 닫혔을 때 숨김 설정이면 새 셸로 이어 간다.
fn macHostKeepAlive(_: *tab_actions.Host) bool {
    const h = actionHost() orelse return false;
    return app_actions.keepAliveAfterLastTab(h, g_config.on_last_tab_close);
}

fn macHostTerminate(_: *tab_actions.Host) void {
    log.appendLine("tab", "last tab closed, terminating tildaz", .{});
    const terminate_sel = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    terminate_sel(g_app, objc.sel("terminate:"), null);
}
/// 새 탭 생성 시 재사용할 PTY 파라미터들. 첫 탭 init 시 채우고 그 후 변동 없음.
var g_shell_path: []const u8 = "";
var g_extra_env: [5]terminal.ExtraEnv = undefined;

// M5.3 — Metal 렌더러 + timer + cell metrics. cell_width/height 는 폰트의
// 'M' advance / ascent+descent+leading 으로 동적 측정 (Windows 와 동일 패턴).
var g_metal_layer: objc.id = null;
var g_renderer: ?renderer_module.RendererBackend = null;
/// CADisplayLink (NSWindow.displayLink) — vsync render driver. null = 미생성.
var g_display_link: objc.id = null;
/// #770 — display link 를 `paused` 로 둔 상태인가. 그릴 것도, 가까운 마감도 없는 유휴 프레임이
/// 세우고 (`sleepFrameClock`), 할 일이 생기면 `wakeFrameClock` 이 내린다.
var g_frame_clock_paused: bool = false;
/// #811 — 마지막 키 입력 뒤 이 시간 동안은 쉬어도 display link 를 멈추지 않는다.
///
/// display link 가 멈추면 ProMotion 화면이 주사율을 낮춰서, 그 뒤 키의 에코가 화면에 늦게 나간다
/// (#811 실측: 120 Hz ProMotion 에서 멈추는 판 21.15 · 안 멈추는 판 17.94 ms, 60 Hz 고정에서는
/// 차이가 1 ms 로 줄었다). Zed 도 같은 이유로 마지막 입력 뒤 1 초 동안 계속 돈다
/// (zed.dev/blog/120fps). 쉬는 프레임은 그대로 그리지 않는다 — 돌기만 해도 빨랐다.
const FRAME_CLOCK_INPUT_HOLD_MS: i64 = 1000;
/// #811 — 이 시각 (`g_rt.nowMs`) 까지는 `sleepFrameClock` 이 멈추지 않는다.
var g_frame_clock_hold_until_ms: i64 = 0;
/// #770 — 시간에 걸린 일 (제목 · 검색 debounce, blink, 드래그 자동 스크롤) 의 다음 마감에
/// display link 를 다시 켜는 타이머. 하나를 만들어 두고 `CFRunLoopTimerSetNextFireDate` 로
/// 다시 맞춰 쓴다 — 불규칙한 시각에 여러 번 쏘는 타이머에 Apple 문서가 권하는 방식이다.
var g_wake_timer: CFRunLoopTimerRef = null;
/// #570 — 첫 displayLink callback과 screen 변경 뒤 첫 callback에서 실제
/// `targetTimestamp - timestamp`를 읽어 현재 합성 cadence를 기록한다.
var g_display_timing_pending: bool = true;
/// #439 — PTY 출력 도착 통보 source. `null` = 미설치 (그때는 `CADisplayLink` 가 지금까지
/// 처럼 다음 vsync 에 집는다 — 예전 동작 그대로라 회귀가 아니다).
var g_output_source: CFRunLoopSourceRef = null;
/// #439 — 직전 프레임 tick 이 **그릴 것이 없어 skip 했는가** (= 유휴인가). `renderFrameTick`
/// 이 갱신하고 read thread 가 읽어 통보 여부를 정한다 (`macOutputWake` — 폭포에서 통보하면
/// 오히려 크게 느려진다).
var g_frame_idle: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// #439 — 출력 통보 coalescing. 유휴에서도 여러 탭이 동시에 통보할 수 있어 한 번으로 줄인다.
var g_output_wake_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// #387 — `kCFRunLoopBeforeWaiting` observer. 프레임 사이에도 VT 를 드레인해 드레인 예산이
/// 처리량 상한으로 굳지 않게 한다 (`idleDrainObserver` 주석). null = 미생성.
///
/// 앱 수명 동안 유지되므로 remove 경로를 두지 않는다 — `g_runloop_source` (event tap) 는
/// 재등록 / 해제가 있어 `CFRunLoopRemoveSource` 가 필요하지만, 이 observer 는 한 번 붙이면
/// 프로세스가 끝날 때까지 그대로다.
var g_idle_drain_observer: CFRunLoopObserverRef = null;
// 터미널 영역 안쪽 padding — `ui_metrics.zig` 의 공통 상수. Windows /
// macOS 동일 값으로 시각적 일관성 유지. pixel 변환은 init 시 retina scale 곱.
const TERMINAL_PADDING_PT = ui_metrics.TERMINAL_PADDING_PT;
const TAB_BAR_HEIGHT_PT = ui_metrics.TAB_BAR_HEIGHT_PT;

/// 탭바가 현재 차지하는 픽셀 높이. 탭이 ≤ 1 개면 0 (자리 안 띄움) — 단일 탭
/// 사용자가 위쪽 빈 공간 거슬려 함 (#111 M11.4 사용자 보고).
/// 탭 ≥ 2 개로 전환 시 자리 등장 + 모든 탭 cols/rows 재계산은 호출처 책임
/// (`syncTerminalGeometry` 가 통합 처리).
fn tabBarHeightPx(scale: f32) i32 {
    if (g_session.count() < 2) return 0;
    return @intCast(ui_metrics.tabBarHeightPx(scale));
}

/// #329 — terminal grid y-offset과 분리된 scrollbar 전용 top inset. 단일
/// 탭에서도 항상-visible control strip 아래부터 track이 시작한다.
fn scrollbarTopInsetPx(scale: f32) i32 {
    return if (g_session.count() > 0) @intCast(ui_metrics.tabBarHeightPx(scale)) else 0;
}

/// #483 5단계 — pane 격자 계산 입력 (Linux `Client.paneMetrics` 상당). `terminalGrid` 와 같은 반올림
/// (`scaledPx`) 에 분할선 두께를 더한 것.
fn paneMetricsMac() pane_layout.Metrics {
    const r = &g_renderer.?;
    return .{
        .cell_w = @intCast(r.font.cell_width_px),
        .cell_h = @intCast(r.font.cell_height_px),
        .pad = ui_metrics.scaledPx(i32, TERMINAL_PADDING_PT, r.scale),
        .scrollbar_w = ui_metrics.scaledPx(i32, ui_metrics.SCROLLBAR_W_PT, r.scale),
        .separator_w = @intFromFloat(ui_metrics.linePx(ui_metrics.PANE_SEPARATOR_W_PT, r.scale)),
    };
}

/// #483 5단계 — 탭바를 뺀 터미널 영역 (`pane_layout.layout` 의 `rect`).
fn paneAreaMac() pane_layout.Rect {
    const r = &g_renderer.?;
    const tab_bar = tabBarHeightPx(r.scale);
    return .{ .x = 0, .y = tab_bar, .w = @intCast(r.vp_width), .h = @as(i32, @intCast(r.vp_height)) - tab_bar };
}

/// #483 5단계 — 활성 탭의 pane 배치 (최대화 반영, `TabGroup.layout`). renderer 나 탭이 없으면 빈 slice.
fn activeLayoutMac(buf: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect) []pane_layout.PaneRect {
    if (g_renderer == null) return buf[0..0];
    const group = g_session.activeGroup() orelse return buf[0..0];
    return group.layout(paneAreaMac(), paneMetricsMac(), buf);
}

/// 활성 pane 의 배치 (영역 · 격자 · 격자 원점). 없으면 null.
fn activePaneRectMac() ?pane_layout.PaneRect {
    if (g_renderer == null) return null;
    const group = g_session.activeGroup() orelse return null;
    var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
    return pane_layout.find(activeLayoutMac(&buf), group.active_pane);
}

/// 활성 pane 의 첫 셀 좌상 px (f32 — 이 host 의 hit-test 좌표가 f32 다). pane 이 없으면 pane 하나일
/// 때의 값 (`pad` · `tab_bar_h + pad`).
fn activeGridOriginPx() struct { x: f32, y: f32 } {
    if (activePaneRectMac()) |pr| return .{ .x = @floatFromInt(pr.grid_x), .y = @floatFromInt(pr.grid_y) };
    const scale: f32 = if (g_renderer) |r| r.scale else 1.0;
    const pad: f32 = @floatFromInt(ui_metrics.scaledPx(i32, TERMINAL_PADDING_PT, scale));
    return .{ .x = pad, .y = @as(f32, @floatFromInt(tabBarHeightPx(scale))) + pad };
}

/// #483 5단계 — pane 의 scrollbar track inset. 단일 탭 컨트롤 스트립 (#329) 은 오른쪽 위에 얹히므로
/// 그 모서리를 가진 pane 만 (pane 하나면 이전의 `scrollbarTopInsetPx − tab_bar` 와 같은 값).
fn paneScrollbarTopInsetMac(rect: pane_layout.Rect, area: pane_layout.Rect) i32 {
    const scale = g_renderer.?.scale;
    const inset = scrollbarTopInsetPx(scale) - tabBarHeightPx(scale);
    if (inset <= 0) return 0;
    return if (rect.y == area.y and rect.x + rect.w == area.x + area.w) inset else 0;
}

/// #483 5단계 — 분할선 드래그 상태 (Linux `Client.sep_drag` 상당). 놓을 때만 트리에 적용한다 — 드래그
/// 중엔 `renderFrameTick` 이 트리 복사본에 놓아 본 자리에 amber 고스트를 그린다.
const SepDrag = struct { node: u8, axis: pane_layout.Axis, px: i32 };
var g_sep_drag: ?SepDrag = null;

/// 포인터 아래의 분할선 (양쪽 `PANE_SEPARATOR_HIT_SLOP_PT`). 메뉴가 떠 있으면 null.
fn separatorAtMac(x: f32, y: f32) ?pane_layout.Separator {
    if (g_renderer == null or g_command_menu_open) return null;
    const group = g_session.activeGroup() orelse return null;
    var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
    const seps = group.separators(paneAreaMac(), paneMetricsMac(), &buf);
    const slop = ui_metrics.scaledPx(i32, ui_metrics.PANE_SEPARATOR_HIT_SLOP_PT, g_renderer.?.scale);
    return pane_layout.separatorAt(seps, @intFromFloat(@floor(x)), @intFromFloat(@floor(y)), slop);
}

/// 포인터가 활성 pane 의 scrollbar 자리 (오른쪽 `scrollbar_w`, pane 높이 전체) 안인가. pane 하나면
/// 이전의 `x >= vp_w − sbw` 와 같다.
fn inActiveScrollbarColumnMac(x: f32, y: f32) bool {
    const pr = activePaneRectMac() orelse return false;
    const sbw = ui_metrics.scaledPxF(ui_metrics.SCROLLBAR_W_PT, g_renderer.?.scale);
    const right: f32 = @floatFromInt(pr.rect.x + pr.rect.w);
    const top: f32 = @floatFromInt(pr.rect.y);
    const bottom: f32 = @floatFromInt(pr.rect.y + pr.rect.h);
    return x >= right - sbw and x < right and y >= top and y < bottom;
}

/// 픽셀 단위 탭 너비 (DPI scale 적용). hit-test / drag / scroll 모두 같은 값.
fn tabWidthPx() f32 {
    if (g_renderer == null) return 0;
    return ui_metrics.scaledPxF(ui_metrics.TAB_WIDTH_PT, g_renderer.?.scale);
}

/// `tab_layout.Layout` alias — 본문 정의는 cross-platform 모듈 (#159 Phase 1).
const TabBarLayout = tab_layout.Layout;

/// `Inputs` 채워서 tab_layout.compute 호출. host 별로 g_renderer.scale /
/// g_session.count / g_tab_scroll_x_px 같은 글로벌을 인자로 변환만 함.
fn tabBarLayoutInputs() ?tab_layout.Inputs {
    if (g_renderer == null) return null;
    const r = &g_renderer.?;
    // #329 정책 변경 (2026-07-22) — count >= MAX_TABS 여도 `+` 는 자리를
    // 유지하고 비활성 색 + click noop. `[+][×][…]` 세 버튼이 항상 같은 자리.
    // 단축키 경로의 한도 dialog 는 그대로.
    const at_limit = g_session.count() >= session_core.MAX_TABS;
    return .{
        .viewport_w = @floatFromInt(r.vp_width),
        .tab_count = @intCast(g_session.count()),
        .tab_w = tabWidthPx(),
        .arrow_w = ui_metrics.scaledPxF(ui_metrics.TAB_ARROW_W_PT, r.scale),
        .plus_w = ui_metrics.scaledPxF(ui_metrics.TAB_PLUS_W_PT, r.scale),
        .plus_enabled = !at_limit,
        .close_w = ui_metrics.scaledPxF(ui_metrics.TAB_CLOSE_W_PT, r.scale),
        .more_w = ui_metrics.scaledPxF(ui_metrics.TAB_MORE_W_PT, r.scale),
        .scroll_x = g_tab_scroll_x_px,
    };
}

fn tabBarLayout() TabBarLayout {
    const inputs = tabBarLayoutInputs() orelse return .{
        .tab_area_x = 0,
        .tab_area_w = 0,
        .arrows_visible = false,
        .arrow_w = 0,
        .plus_w = 0,
        .plus_x = 0,
        .close_w = 0,
        .close_x = 0,
        .more_w = 0,
        .more_x = 0,
    };
    return tab_layout.compute(inputs);
}

/// 활성 탭이 viewport 안에 보이도록 `g_tab_scroll_x_px` 갱신 (#117 정책 b).
/// drag / 사용자 화살표 override 중에는 호출 안 함.
fn ensureActiveTabVisible() void {
    const inputs = tabBarLayoutInputs() orelse {
        g_tab_scroll_x_px = 0;
        return;
    };
    const layout = tab_layout.compute(inputs);
    g_tab_scroll_x_px = tab_layout.ensureActiveVisible(inputs, layout, @intCast(g_session.active_tab));
}

/// `<` / `>` 화살표 클릭 처리 (#117). viewport 한 step (= 1 탭 너비) 이동 +
/// user_override 활성. 양 끝 clamp.
fn scrollTabsByArrow(dir: tab_layout.ArrowDir) void {
    const inputs = tabBarLayoutInputs() orelse return;
    const layout = tab_layout.compute(inputs);
    if (tab_layout.scrollByArrow(inputs, layout, dir)) |sx| {
        g_tab_scroll_x_px = sx;
        g_tab_scroll_user_override = true;
    }
}

/// #352 — 터미널 격자 크기. 계산은 공통 `ui_metrics` 가 한다 (열 수 #350 / 행 수 #352).
///
/// **세 호출처의 9줄 복붙을 없애려고 둔 지역 helper 다.** `syncTerminalGeometry` ·
/// `syncGeometryAfterScreenChange` · 첫 탭 생성 세 곳이 `cell_w` / `cell_h` / `pad` /
/// `tab_bar` / `top_reserved` / `usable_h` / `sb_px` / `cols` / `rows` 를 똑같이 적어
/// 두고 있었고, 실질 입력은 `(vp_w, vp_h, scale)` 셋뿐이었다. Linux `Client.gridSize` ·
/// Windows `App.getTerminalGridSize` 와 같은 모양이 된다.
///
/// `cell_*` 는 `g_renderer` 에서 읽는다 — 세 호출처가 모두 renderer 가 있는 시점이고,
/// 같은 파일의 `tabBarHeightPx` 도 이미 `g_session` 전역을 읽는다 (탭 < 2 면 0, #127).
fn terminalGrid(vp_w: u32, vp_h: u32, scale: f32) struct { cols: u16, rows: u16 } {
    const font = &g_renderer.?.font;
    const pad: u32 = ui_metrics.scaledPx(u32, TERMINAL_PADDING_PT, scale);
    const sb_px: u32 = ui_metrics.scaledPx(u32, ui_metrics.SCROLLBAR_W_PT, scale);
    return .{
        .cols = ui_metrics.terminalCols(vp_w, pad, sb_px, font.cell_width_px),
        .rows = ui_metrics.terminalRows(vp_h, tabBarHeightPx(scale), pad, font.cell_height_px),
    };
}

/// 현재 viewport / cell 크기 + 탭 수에 따른 cols/rows 재계산 후 모든 탭의
/// terminal + pty 동기화. 탭 1↔2 전환 시 탭바 등장/사라짐으로 cell 영역이
/// 변하므로 호출 필요. screen change / 탭 추가 / 탭 닫기 모두 같은 함수 사용.
fn syncTerminalGeometry() void {
    if (g_renderer == null) return;
    if (g_session.count() == 0) return;

    // #483 5단계 — pane 마다 격자가 다르다. 창 · 탭바 · metrics 로 layout 을 펴서 모든 탭의 pane 에 준다
    // (`applyLayouts` 는 같은 격자면 건너뛴다). pane 하나면 `terminalGrid` 와 같은 값이다.
    g_session.applyLayouts(paneAreaMac(), paneMetricsMac());
}

// NSWindow subclass — `canBecomeKeyWindow` 를 YES 로 override 해서 borderless
// styleMask 에서도 key window 가능하게. Default NSWindow 는 borderless 면
// canBecomeKey=NO 라 키 이벤트 (`performKeyEquivalent:` · `keyDown:`) 가 우리 view 로
// 오지 않음. ghostty Quick Terminal
// 의 `class QuickTerminalWindow: NSPanel { override var canBecomeKey: Bool { true } }`
// 와 동일 효과.
fn tildazCanBecomeKey(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn tildazCanBecomeMain(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn registerTildazWindowClass() !objc.Class {
    const NSWindow = objc.getClass("NSWindow");
    const cls = objc.objc_allocateClassPair(NSWindow, "TildazWindow", 0) orelse
        return error.WindowSubclassAllocFailed;
    // Method signature: "B@:" = bool 반환, self (id) + _cmd (SEL) 만 인자.
    if (!objc.class_addMethod(cls, objc.sel("canBecomeKeyWindow"), @ptrCast(&tildazCanBecomeKey), "B@:"))
        return error.WindowSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("canBecomeMainWindow"), @ptrCast(&tildazCanBecomeMain), "B@:"))
        return error.WindowSubclassAddMethodFailed;
    objc.objc_registerClassPair(cls);
    return cls;
}

// TildazView = NSView subclass — keyDown / acceptsFirstResponder override.
// `acceptsFirstResponder` YES 안 하면 NSWindow 가 firstResponder 로 안 잡아
// 키 이벤트가 view 에 안 옴. keyDown: 에서 NSEvent.characters 추출 → PTY 로
// write. 특수 키 (화살표, F-key) 는 별도 escape sequence 매핑 필요 (M5.4b).
fn tildazAcceptsFirstResponder(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

/// #391 — 비활성 창의 첫 mouse-down 을 view 가 받는다 (click-through). AppKit
/// 기본값은 NO 이고, 그러면 그 클릭은 창을 앞으로 가져와 key 로 만드는 데만 쓰이고
/// view 로 오지 않는다 — 다른 앱에 focus 가 있을 때 탭바 `+`/`×`/`…` 가 두 번
/// 눌러야 동작했던 이유다. Apple 문서가 override 예로 드는 것이 바로 창 title-bar
/// 버튼의 click-through 다.
///
/// 탭바만이 아니라 **view 전체**에 YES 다. tildaz 는 focus 를 잃어도 숨지 않고
/// visible 로 남는 drop-down 이라 (#195 — z-order 만 양보) "비활성인데 화면에
/// 보이는 창" 이 정상 상태이고, 그 상태의 첫 클릭을 버리면 모든 클릭이 두 번이
/// 된다. Linux 는 pointer event 가 keyboard focus 와 무관하게 커서 아래 surface
/// 로 가고 Windows 는 `WM_MOUSEACTIVATE` 기본값 `MA_ACTIVATE` 가 클릭을
/// 통과시키므로, 이 override 가 세 platform 동등을 만든다.
///
/// 좌클릭만 영향받는다 — 우클릭 paste (#119) 는 macOS 가 비활성 창에도
/// `rightMouseDown:` 을 전달해 이 메서드를 거치지 않는다.
fn tildazAcceptsFirstMouse(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) bool {
    return true;
}

/// #317 — AppKit은 Command key equivalent를 keyDown:보다 먼저 key window의
/// view hierarchy에 보낸다. terminal marked input이 Cmd 조합을 소비하기 전에 custom
/// NSTextInputClient인 이 view가 공통 입력 정책을 적용한다 (`runKeyAction`).
///
/// #682 — **Cmd 조합의 `[keys]` 조회도 여기서 한다.** `⇧⌘/` 는 이 메서드까지는 오지만
/// `keyDown:` 에는 오지 않는다 (실측 — AppKit 이 `⌘?` 를 Help 단축키로 따로 다루는 것으로
/// 보인다).
///
/// #713 — `quit` (`⌘Q`) 도 여기서 `[keys]` 로 받는다. 예전에는 보이지 않는 mainMenu 의
/// *Quit* 항목과 이 자리의 `⌘Q` 고정 검사가 받아서, 사용자가 `quit` 을 바꿔도 새 키는
/// 안 먹고 `⌘Q` 는 계속 먹었다. 메뉴 막대가 없는 Accessory 앱이라 (`LSUIElement`) mainMenu 를
/// 지웠다. 종료는 다음 차례에 한다 (`MacActionHost.quit`) — #317 의 순서 그대로다.
fn tildazPerformKeyEquivalent(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) bool {
    if (event == null) return false;

    const get_flags = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const flags = get_flags(event, objc.sel("modifierFlags"));
    const NSEventModifierFlagShift: c_ulong = 1 << 17;
    const NSEventModifierFlagControl: c_ulong = 1 << 18;
    const NSEventModifierFlagOption: c_ulong = 1 << 19;
    const NSEventModifierFlagCommand: c_ulong = 1 << 20;
    const relevant = NSEventModifierFlagShift |
        NSEventModifierFlagControl |
        NSEventModifierFlagOption |
        NSEventModifierFlagCommand;
    const get_kc = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
    const kc = get_kc(event, objc.sel("keyCode"));

    // #130 · #713 — `⌃⌘Space` = Show Emoji & Symbols. macOS 표준 자리라 `[keys]` 가 아니라 여기서
    // 받는다. 예전에는 보이지 않는 mainMenu 의 Edit 항목이 keyEquivalent 로 받았다.
    if (flags & relevant == (NSEventModifierFlagControl | NSEventModifierFlagCommand) and kc == 0x31) { // kVK_Space
        showEmojiPicker();
        return true;
    }

    // #658 — `Ctrl+Tab` · `Ctrl+Esc` 는 이 메서드까지만 오고 `keyDown:` 에는 오지 않는다. 여기서
    // `false` 를 돌려주면 AppKit 이 가져간다 (실측 — 네 모드 모두 `keyDown:` 0 번). 그래서 여기서
    // `keyDown:` 으로 넘긴다. ghostty 도 `performKeyEquivalent:` 에서 이벤트를 `keyDown:` 으로
    // 다시 넣는다 (`SurfaceView_AppKit.swift` 의 `lastPerformKeyEvent`). 다른 Ctrl 조합은 원래
    // `keyDown:` 까지 오므로 여기서 넘기면 두 번 처리된다 — 두 키만 넘긴다.
    if (flags & (NSEventModifierFlagControl | NSEventModifierFlagCommand) == NSEventModifierFlagControl and
        (kc == 0x30 or kc == 0x35)) // kVK_Tab · kVK_Escape
    {
        tildazKeyDown(self_view, objc.sel("keyDown:"), event);
        return true;
    }

    if (flags & NSEventModifierFlagCommand == 0) return false;
    // 명령 메뉴가 열려 있으면 Cmd 는 메뉴를 닫는다 — 예전에 `keyDown:` 이 하던 일이다.
    if (g_command_menu_open) closeCommandMenu();
    const action = macLookupAction(self_view, event, kc, flags) orelse return false;
    return runKeyAction(action);
}

const NSEventTypeKeyDown: c_long = 10;
const NSUTF8StringEncoding: usize = 4;

/// #533 — 이 이벤트에서 `Option` 이 Alt(Meta) 로 취급되는가.
///
/// 좌우 판정은 device-dependent 비트를 본다 (`IOLLEvent.h` 의 `NX_DEVICEL/RALTKEYMASK`).
/// `NSEventModifierFlagOption` 만으로는 어느 쪽인지 알 수 없다.
fn optionActsAsAlt(flags: c_ulong) bool {
    const NX_DEVICELALTKEYMASK: c_ulong = 0x000020;
    const NX_DEVICERALTKEYMASK: c_ulong = 0x000040;
    return switch (g_config.macos_option_as_alt) {
        .none => false,
        .both => true,
        .left => (flags & NX_DEVICELALTKEYMASK) != 0,
        .right => (flags & NX_DEVICERALTKEYMASK) != 0,
    };
}

/// #533 — `Option` 을 뺀 채 이 키가 내는 글자. Option 을 Alt 로 쓸 때 `ESC` 뒤에 붙일
/// 글자다 (`Option+a` → `a`, `Shift+Option+a` → `A`).
///
/// Shift 는 남긴다 — 그것은 진짜로 글자를 바꾸는 modifier 다.
fn macCharsWithoutOption(event: objc.id, flags: c_ulong, kc: c_ushort, buf: []u8) []const u8 {
    const NSEventModifierFlagShiftLocal: c_ulong = 1 << 17;
    return macCharsApplying(event, flags & NSEventModifierFlagShiftLocal, kc, buf);
}

/// #533 — 이 키를 `mods` 만 적용해 번역한 글자. 지금 layout 으로 해석된다.
///
/// ⚠️ `charactersByApplyingModifiers:` 에 modifier keycode 를 넘기면 nil 이 아니라
/// `abort()` 다 (#496 실측). `macEventLabel` 과 같은 이유로 먼저 거른다.
fn macCharsApplying(event: objc.id, mods: c_ulong, kc: c_ushort, buf: []u8) []const u8 {
    if (kc >= 0x36 and kc <= 0x3F) return "";

    const apply = objc.objcSend(fn (objc.id, objc.SEL, c_ulong) callconv(.c) objc.id);
    const text = apply(event, objc.sel("charactersByApplyingModifiers:"), mods);
    if (text == null) return "";

    const get_len = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
    const len = get_len(text, objc.sel("lengthOfBytesUsingEncoding:"), NSUTF8StringEncoding);
    if (len == 0 or len > buf.len) return "";

    const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
    const cstr = get_utf8(text, objc.sel("UTF8String"));
    @memcpy(buf[0..len], cstr[0..len]);
    return buf[0..len];
}

/// #533 — UTF-8 조각의 첫 코드포인트. 없으면 0.
fn firstCodepoint(text: []const u8) u21 {
    if (text.len == 0) return 0;
    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    return it.nextCodepoint() orelse 0;
}

/// #533 — NSEvent 하나를 `key_encode` 로 인코딩해 PTY 로 보낸다. 보낼 것이
/// 없으면 (modifier 키 등) 아무것도 하지 않고 `false` 를 준다.
///
/// `utf8` 은 이 키가 만든 문자다 — 특수키 경로는 빈 문자열을 준다. 제어문자는
/// `key_encode` 가 걸러 내므로 (`textForEncoding`) 호출부가 신경 쓰지 않아도 된다.
/// #538 — `NSEvent.isARepeat`. 길게 눌러 OS 가 만든 반복이면 `.repeat` 이다.
///
/// 뗌에는 쓰지 않는다 — `keyUp:` 의 이벤트에는 의미가 없다. 호출처가 누름 갈래에서만 쓴다.
fn macKeyAction(event: objc.id) key_encode.Action {
    if (event == null) return .press;
    const is_repeat = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) bool);
    return if (is_repeat(event, objc.sel("isARepeat"))) .repeat else .press;
}

fn sendEncodedKeyMac(tab: anytype, event: objc.id, utf8: []const u8, action: key_encode.Action) bool {
    if (event == null) return false;
    const get_flags = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const get_keycode = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
    const flags = get_flags(event, objc.sel("modifierFlags"));
    const keycode = get_keycode(event, objc.sel("keyCode"));

    const shift = (flags & (1 << 17)) != 0;
    const ctrl = (flags & (1 << 18)) != 0;
    const option = (flags & (1 << 19)) != 0;
    const cmd = (flags & (1 << 20)) != 0;
    const option_as_alt = optionActsAsAlt(flags);

    // #533 — **제어문자는 Ctrl 을 뺀 글자로 바꿔서 넘긴다.** `NSEvent.characters` 는
    // Ctrl 을 적용해 `Ctrl+A` 에 `"\x01"` 을 주는데, 그대로 넘기면 인코더가 CSI u 로
    // 감싸고 비워서 넘기면 **물리 키의 US 글자**로 제어문자를 만든다 — French 자판의
    // `Ctrl+A`(물리 `Q` 자리) 가 `\x11` XOFF 가 된다. ghostty 의 계약(`NSEvent+
    // Extension.swift` 의 `characters(byApplyingModifiers: mods − control)`) 을 따른다.
    var ctrl_free_buf: [16]u8 = undefined;
    var text = utf8;
    if (text.len == 1 and (text[0] < 0x20 or text[0] == 0x7f)) {
        const NSEventModifierFlagControlLocal: c_ulong = 1 << 18;
        text = macCharsApplying(event, flags & ~NSEventModifierFlagControlLocal, keycode, &ctrl_free_buf);
    }

    // #533 — 수식키를 다 뺀 글자. kitty keyboard protocol 의 항목 `code` 이고, 0 이면
    // 그 프로토콜에서 Ctrl · Alt 조합이 통째로 사라진다 (항목도 utf8 도 없어 바이트 0 개).
    var unshifted_buf: [16]u8 = undefined;
    const unshifted = firstCodepoint(macCharsApplying(event, 0, keycode, &unshifted_buf));

    var out_buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out_buf);
    const outcome = key_encode.encode(&writer, .{
        .code = physical_key.fromMacKeyCode(keycode),
        .mods = .{ .shift = shift, .ctrl = ctrl, .alt = option, .super = cmd },
        // #533 — macOS 는 "문자를 만드는 데 쓴 modifier" 를 정확히 알려 주는 API 가
        // 없다. ghostty 도 몇 년째 같은 휴리스틱을 쓴다 — ctrl 과 cmd 는 문자 번역에
        // 기여하지 않고, 나머지(shift · option)는 기여했다고 본다.
        //
        // 단 Option 을 Alt 로 쓰기로 했으면 그 키는 글자를 만드는 데 쓰이지 **않았다** —
        // 호출부가 Option 을 뺀 글자를 넘기기 때문이다. consumed 로 두면 인코더가
        // ESC 를 빼 버려 `Alt+a` 가 그냥 `a` 가 된다.
        .consumed_mods = .{ .shift = shift, .alt = option and !option_as_alt },
        .utf8 = text,
        .unshifted_codepoint = unshifted,
        .action = action,
    }, keyEncodeOptionsMac(option_as_alt)) catch return false;

    const bytes = writer.buffered();
    // #648 — 판정은 `key_encode.hostAction` 한 곳에 있다. 세 host 가 같은 함수를 쓴다
    // — 여기서 조건을 다시 적었다가 억제와 "낼 것이 없음" 이 섞여 `Ctrl+Shift+F` 가
    // `characters` 직송으로 `^F` 가 됐다 (2026-09-11 실기).
    switch (key_encode.hostAction(outcome, bytes)) {
        .consume => return true,
        .fallback => return false,
        .write => {},
    }
    // #282 A8 — Ctrl+C(ETX) 만 write queue 를 우회해 즉시 보낸다. 대량 paste 로 큐가
    // 차 있으면 SIGINT 가 뒤에 밀려 "Ctrl+C 가 안 먹는다" 로 보인다.
    if (bytes.len == 1 and bytes[0] == 0x03) {
        tab.interruptWrite(bytes);
        // #242 — Ctrl+C 도 사용자 입력이라 맨 아래로 (^C 와 새 prompt 가 보이게).
        // #763 — 움직였을 때만 그린다 (`writeUserInput` 과 같다).
        if (session_core.scrollToBottomMoved(&tab.terminal)) requestRender();
    } else {
        writeUserInput(tab, bytes);
    }
    return true;
}

/// #533 — 인코딩 옵션. 일곱 개는 터미널 상태가 정하고, `macos_option_as_alt` 만
/// 앱이 정한다 (`[input] macos_option_as_alt`).
///
/// 좌우 갈래(`left` · `right`)는 호출부가 이미 이 이벤트에 대해 판정했으므로 여기서는
/// 참/거짓으로 좁혀 넘긴다 — 인코더가 좌우를 다시 보려면 `mods.sides` 를 채워야 하는데,
/// 판정이 두 곳에 있으면 갈라진다.
fn keyEncodeOptionsMac(option_as_alt: bool) key_encode.Options {
    const tab = g_session.activeTab() orelse return .{};
    var opts = key_encode.Options.fromTerminal(&tab.terminal);
    opts.macos_option_as_alt = if (option_as_alt) .true else .false;
    return opts;
}

/// #658 — `interpretKeyEvents:` 가 지금 처리하는 키 이벤트. IME 가 그 키를 selector 로
/// 돌려줄 때 (`imeDoCommand`) 이것으로 인코더를 부른다. selector 에는 수식키가 없어서,
/// 예전에는 `Shift+Tab` 에 `ESC[Z` 를 박아 두는 표로 바이트를 만들었고 kitty 를 켠 앱도
/// 그 값을 받았다. ghostty 도 selector 로 바이트를 만들지 않는다 (`doCommand(by:)` 가 비어
/// 있고 `keyDown:` 이 이벤트를 인코딩한다).
var g_interpreting_key_event: objc.id = null;

fn interpretSingleKeyEvent(self_view: objc.id, event: objc.id) void {
    const prev_event = g_interpreting_key_event;
    g_interpreting_key_event = event;
    defer g_interpreting_key_event = prev_event;
    const NSArray = objc.getClass("NSArray");
    const arrayWithObject = objc.objcSend(fn (objc.Class, objc.SEL, objc.id) callconv(.c) objc.id);
    const array = arrayWithObject(NSArray, objc.sel("arrayWithObject:"), event);
    const interpretKeyEvents = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    interpretKeyEvents(self_view, objc.sel("interpretKeyEvents:"), array);
}

/// #296 — 현재 입력 상태를 공통 입력 정책(input_policy)용으로.
fn macInputState() input_policy.State {
    return .{
        // 조합 중 글자가 검색 입력칸으로 갈 때는 *터미널* preedit 이 아니다 — sink 가
        // 다르므로 `search_active` 쪽으로 센다 (`input_policy.State` 주석).
        .terminal_preedit_active = g_marked_len > 0 and !searchFocused(),
        .search_active = searchFocused(),
    };
}

/// #646 — 검색바 배치 입력. **여기 한 곳에서 재고** renderer 는 결과만 쓴다.
///
/// 여백이 pt 상수가 아니라 터미널 셀 단위라 (`search_bar.Geometry`) 여기서 셀 크기를
/// 넘겨야 한다. 스크롤바는 떠 있을 때만 폭을 빼는데, 판정은 그것을 그리는 쪽과 같은
/// 기준이다 — 스크롤백이 보이는 영역보다 길면 뜬다 (`scrollbar.geom` 의 `total <= len`).
///
/// 바는 **활성 pane** 의 오른쪽 아래에 뜬다 (#675). 스크롤바도 pane 마다 그 pane 의 오른쪽
/// 끝에 있으니, 활성 pane 의 스크롤바를 보면 바와 짝이 맞는다.
fn searchGeometry(tab: anytype, scale: f32, pane_px: pane_layout.Rect, grid_bottom_px: ?i32) search_bar.Geometry {
    const r = &g_renderer.?;
    const sb = tab.terminal.screens.active.pages.scrollbar();
    return .{
        .pane = search_bar.paneRectPt(pane_px.x, pane_px.y, pane_px.w, pane_px.h, scale),
        .cell_w_pt = @as(f32, @floatFromInt(r.font.cell_width_px)) / scale,
        .cell_h_pt = @as(f32, @floatFromInt(r.font.cell_height_px)) / scale,
        .scrollbar_w_pt = if (sb.total > sb.len)
            @as(f32, @floatFromInt(ui_metrics.SCROLLBAR_W_PT))
        else
            0,
        .grid_bottom_pt = if (grid_bottom_px) |px| @as(f32, @floatFromInt(px)) / scale else 0,
    };
}

/// #646 — 마지막 프레임의 검색바 배치. **히트 테스트가 그린 것과 같은 사각형을 봐야 하므로**
/// 다시 재지 않고 그릴 때 쓴 값을 그대로 둔다 — 격자 바닥은 pane 배치를 돌아야 나오는 값이라
/// 마우스 경로에서 다시 구하면 어긋날 여지가 생긴다.
var g_search_geom: search_bar.Geometry = .{};

/// #646 — pointer 가 올라간 검색바 컨트롤.
var g_search_hover: ?search_bar.Control = null;

/// #646 — 지금 화면에 있는 검색바의 배치. 안 떠 있으면 `null`.
fn searchBarViewNow() ?search_bar.View {
    const tab = g_session.activeTab() orelse return null;
    if (!tab.search.is_open) return null;
    if (g_search_geom.pane.w <= 0) return null; // 아직 한 프레임도 안 그렸다
    return search_bar.view(g_search_geom);
}

/// #646 — 검색바 위 클릭 · 이동을 처리한다. **처리했으면 `true`** — 그때 호출자는 터미널
/// 경로로 넘기지 않는다.
///
/// 이 가로채기가 없으면 바가 터미널 셀 **위에 떠 있는** 탓에 바 위에서 드래그하면 터미널
/// 선택이 시작되고, 마우스 리포팅을 켠 앱 (vim · htop) 에는 클릭 좌표가 그대로 전송된다.
/// 커맨드 메뉴가 같은 이유로 같은 자리에서 가로챈다.
fn searchBarMouseDown(px: f64, py: f64) bool {
    const v = searchBarViewNow() orelse return false;
    const scale: f32 = g_renderer.?.scale;
    const x: f32 = @as(f32, @floatCast(px)) / scale;
    const y: f32 = @as(f32, @floatCast(py)) / scale;
    if (!search_bar.contains(v, x, y)) return false;

    const tab = g_session.activeTab() orelse return true;
    if (search_bar.hit(v, x, y)) |c| {
        // 버튼은 같은 이름의 키와 **같은 함수**를 탄다 (`search_input.control`).
        const eff = search_input.control(&tab.search, g_rt.gpa, c, tab.title_clock.read()) catch return true;
        applySearchEffect(eff);
        return true;
    }

    // 입력칸을 눌렀으면 caret 을 그 자리로. 바의 빈 자리는 삼키기만 한다.
    if (x >= v.field.x and x < v.field.x + v.field.w) {
        const cw = @as(f32, @floatFromInt(g_renderer.?.tab_font.cell_width_px)) / scale;
        tab.search.caret = search_bar.fieldCaret(
            tab.search.needle.items,
            cw,
            tab.search.field_scroll_px,
            x - v.field.x,
        );
        requestRender();
    }
    return true;
}

/// #646 — 검색바가 키보드를 갖고 있는가. `input_policy.State.search_active` 가 곧 이 값이다.
///
/// **바가 열려 있으면 언제나 참이다** (2026-09-16 사용자 결정). 터미널을 클릭해도 넘어가지
/// 않는다 — 포커스를 둘로 나누면 *사람이 어디에 있는지 볼 수 없다.* 입력칸의 caret 은 1 px
/// 세로선이고 명령을 치려는 순간 시선은 프롬프트에 있다. 잘못 알면 검색어가 셸로 가고
/// 이어진 Enter 가 그것을 **실행한다** — 그래서 구별할 상태 자체를 두지 않는다.
///
/// 터미널에 원래 "클릭해서 포커스를 옮긴다" 는 개념이 없다는 것도 같은 방향이다. 창에
/// 포커스가 있으면 프롬프트가 키를 갖고, 클릭은 선택일 뿐이다.
///
/// 그래도 `input_policy` 의 축은 `is_open` 과 **따로** 둔다 — 나중에 둘을 가를 이유가
/// 생기면 이 함수 하나만 바뀐다.
fn searchFocused() bool {
    const tab = g_session.activeTab() orelse return false;
    return tab.search.is_open;
}

/// #646 — 검색 입력칸에 키 하나를 적용한다. 의미는 `search_input` 이 정하고, 여기는 활성
/// pane 과 시계를 붙이기만 한다.
fn searchApplyKey(k: search_input.Key) void {
    const tab = g_session.activeTab() orelse return;
    const eff = search_input.key(&tab.search, g_rt.gpa, k, tab.title_clock.read()) catch return;
    applySearchEffect(eff);
}

/// #646 — 검색 입력이 만든 변화를 화면에 반영한다. 닫힘은 **커서 영역까지** 되돌려야 한다 —
/// 바가 사라진 자리는 다시 터미널이라 I-beam 이어야 하고, 마우스를 안 움직이면 AppKit 이
/// 스스로 다시 계산하지 않는다 (#193 의 커맨드 메뉴와 같은 자리).
fn applySearchEffect(eff: search_input.Effect) void {
    if (eff.closed) {
        g_search_hover = null;
        invalidateCursorRects();
    }
    if (eff.redraw) requestRender();
}

/// #646 — needle 의 `[from, to)` 를 `text` 로 갈아 끼우고 caret 을 그 뒤에 둔다.
///
/// `NSTextInputClient.insertText:replacementRange:` 가 요구하는 그대로다 — 범위를 지우고
/// 그 자리에 넣는다. 편집 자체는 `search_input` 의 것을 쓴다 (caret 규칙이 한 곳이다).
fn searchSpliceText(from: usize, to: usize, text: []const u8) void {
    const tab = g_session.activeTab() orelse return;
    const len = tab.search.needle.items.len;
    const start = @min(from, len);
    const end = @min(@max(to, start), len);

    // 지울 것이 있으면 caret 을 끝에 두고 그만큼 지운다.
    tab.search.caret = end;
    var remaining = std.unicode.utf8CountCodepoints(tab.search.needle.items[start..end]) catch (end - start);
    while (remaining > 0) : (remaining -= 1) searchApplyKey(.backspace);
    searchInsertText(text);
}

/// #646 — 확정된 글자를 검색어에 끼운다. `insertText:` · paste · preedit commit 이 모두
/// 이리로 온다.
fn searchInsertText(text: []const u8) void {
    const tab = g_session.activeTab() orelse return;
    const eff = search_input.insertText(&tab.search, g_rt.gpa, text, tab.title_clock.read()) catch return;
    if (eff.redraw) requestRender();
}

/// #646 — macOS keyCode → 검색 입력칸이 뜻을 두는 키. `null` 이면 입력칸이 안 쓰는 키다.
fn macSearchKey(kc: c_ushort, shift: bool) ?search_input.Key {
    return switch (kc) {
        0x35 => .close, // Esc
        // Return / KP Enter — 기본은 **아래로**, Shift 면 위로.
        0x24, 0x4C => if (shift) .match_up else .match_down,
        0x33 => .backspace,
        0x75 => .delete, // forward delete
        0x7B => .left,
        0x7C => .right,
        0x73 => .home,
        0x77 => .end,
        else => null,
    };
}

/// #646 — 한 줄 입력칸이 뜻을 두지 않는 나브키. 삼키지 않으면 검색어를 치는 동안 방향키
/// escape sequence 가 셸로 새어 히스토리가 넘어간다 (#282 A9 와 같은 샘).
fn macSearchNavKey(kc: c_ushort) bool {
    return switch (kc) {
        0x7E, 0x7D, 0x74, 0x79, 0x72 => true, // up / down / page up / page down / help
        else => false,
    };
}

/// #317 — macOS의 모든 shortcut 진입점이 같은 pending 입력 정책을 적용한다.
/// `keyDown:` · `performKeyEquivalent:` 의 단축키 (`runKeyAction` — Cmd+Q 포함)뿐 아니라
/// `applicationShouldTerminate:`, F1 event tap도 이 helper를 action 전에 호출한다.
/// read-only copy/perf의 `.leave`와 상태변경 action의 `.commit` 구분은 오직
/// `input_policy.resolve`가 결정한다.
fn applyShortcutInputPolicy(shortcut: input_policy.Shortcut) void {
    const disposition = input_policy.resolve(.{ .shortcut = shortcut }, macInputState());
    switch (disposition.pending) {
        .leave => {},
        .commit => {
            if (g_window == null) return;
            const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
            const cv = contentView_get(g_window, objc.sel("contentView"));
            if (cv != null) commitPendingInput(cv);
        },
        // shortcut 정책에는 discard 가 없다. Ctrl+C interrupt의 discard는
        // tildazKeyDown의 별도 IME/SIGINT 순서가 담당한다.
        .discard => unreachable,
    }
}

/// #340 — paste semantic entry 의 pending 정책 적용. Cmd+V / 우클릭 공통 —
/// 예전엔 우클릭(tildazRightMouseDown)이 정책 없이 handlePaste 직행이라 터미널
/// 조합 중 우클릭 paste 가 'X하' 순서가 될 수 있었다 (#333 의 macOS 형제).
/// terminal preedit(.commit): 전체 commit (preedit → PTY flush) 후 payload 가
/// 이어져 '하X' (native textbox 동등).
fn applyPasteInputPolicy() void {
    const disposition = input_policy.resolve(.paste, macInputState());
    if (g_window == null) return;
    const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const cv = contentView_get(g_window, objc.sel("contentView"));
    if (cv == null) return;
    switch (disposition.pending) {
        .leave => {},
        .commit => commitPendingInput(cv),
        // paste 정책에 discard 없음 (input_policy.resolve 참고).
        .discard => unreachable,
    }
}

/// #493 3-c — NSEvent 의 keyCode + modifier flags 를 `[keys]` 와 맞춘다. 예전엔
/// `macCmdShortcut` 이 `kc == 8` 같은 상수 열두 줄로 같은 일을 했다.
///
/// macOS 는 `keyCode` 자체가 **물리 위치**다. 예전에는 그것 하나로 매칭해서 위치
/// binding (`[KeyW]`) 과 라벨 binding (`w`) 이 같은 값을 냈고, 그 대가로 AZERTY
/// 사용자는 `Z` 라고 새겨진 키를 눌러야 `close_tab` 이 됐다. **#496 항목 2 에서
/// 갈랐다** — 라벨 binding 은 `macEventLabel` 이 뽑은 *지금 layout 의 글자*와,
/// 위치 binding 은 `PhysicalCode` 와 비교한다.
///
/// modifier 비트가 우연히 같다: `MacHotkey.MOD_*` 는 `kCGEventFlagMask*` 값이고
/// `NSEventModifierFlag*` 도 같은 비트 자리를 쓴다 (shift 1<<17 · control 1<<18 ·
/// option 1<<19 · command 1<<20). 그래도 마스크를 명시해 옮긴다 — 두 상수 집합이
/// 같다는 사실에 조용히 기대지 않는다.
fn macLookupAction(view: objc.id, event: objc.id, kc: c_ushort, flags: c_ulong) ?config.KeyAction {
    // layout 이 바뀌었으면 라벨 표와 fallback 을 다시 만든다 (대개는 문자열 비교
    // 한 번으로 끝난다).
    macSyncLayout(view);

    const ns_shift: c_ulong = 1 << 17;
    const ns_control: c_ulong = 1 << 18;
    const ns_option: c_ulong = 1 << 19;
    const ns_command: c_ulong = 1 << 20;

    var modifiers: u64 = 0;
    if ((flags & ns_shift) != 0) modifiers |= config.Hotkey.MOD_SHIFT;
    if ((flags & ns_control) != 0) modifiers |= config.Hotkey.MOD_CTRL;
    if ((flags & ns_option) != 0) modifiers |= config.Hotkey.MOD_ALT;
    if ((flags & ns_command) != 0) modifiers |= config.Hotkey.MOD_SUPER;

    return config.lookupActionWithFallback(
        g_config.key_bindings[0..g_config.key_binding_count],
        g_binding_fallbacks[0..g_config.key_binding_count],
        .{
            .keycode = kc,
            .modifiers = modifiers,
            .label = macEventLabel(event, flags, kc),
            // #483 6단계 — Shift 를 누른 채면 Shift 없는 라벨도 (US 의 `⇧0` = `)` 가 `0` 과 만나게).
            .unshifted = if ((flags & ns_shift) != 0) macEventLabel(event, 0, kc) else 0,
        },
        physical_key.fromMacKeyCode(kc),
    );
}

/// #496 항목 2 — keycode 하나가 지금 layout 에서 내는 라벨. 라벨 표를 만들 때만 쓴다
/// (실제 키 이벤트는 `macEventLabel` 이 그 이벤트를 직접 본다).
fn macLabelForKeycode(source: ?*anyopaque, kc: u16, shift: c_ulong) u32 {
    const cg = CGEventCreateKeyboardEvent(source, kc, true) orelse return 0;
    defer CFRelease(cg);
    const ns_event_class = objc.getClass("NSEvent");
    const with_cg = objc.objcSend(fn (objc.Class, objc.SEL, CGEventRef) callconv(.c) objc.id);
    const ns = with_cg(ns_event_class, objc.sel("eventWithCGEvent:"), cg);
    if (ns == null) return 0;
    return macEventLabel(ns, shift, @intCast(kc));
}

/// 지금 layout 이 낼 수 있는 라벨을 전부 모은다. `Shift` 를 눌러야 나오는 글자도
/// 담는 것이 중요하다 — AZERTY 는 숫자열이 그렇고, 안 담으면 `cmd+1` 이 그 layout
/// 에서 "낼 수 없는 라벨" 로 잘못 판정돼 쓸데없는 fallback 이 생긴다.
fn macRebuildLayoutLabels() void {
    g_layout_labels = @splat(false);

    const source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    defer if (source) |src| CFRelease(src);

    const NSEventModifierFlagShiftTable: c_ulong = 1 << 17;
    var kc: u16 = 0;
    while (kc < 128) : (kc += 1) {
        // modifier 자리는 `macEventLabel` 이 어차피 거른다 (넘기면 abort 한다).
        if (kc >= 0x36 and kc <= 0x3F) continue;
        const base = macLabelForKeycode(source, kc, 0);
        if (base != 0 and base < g_layout_labels.len) g_layout_labels[base] = true;
        const shifted = macLabelForKeycode(source, kc, NSEventModifierFlagShiftTable);
        if (shifted != 0 and shifted < g_layout_labels.len) g_layout_labels[shifted] = true;
    }
}

/// binding 별로 라틴 fallback 을 둘지 정한다. Linux 의 `resolveBindingFallbacks` 와
/// 같은 규칙이다.
///
/// **"낼 수 없을 때만" 이 요점이다.** 지금 layout 이 그 글자를 낼 수 있으면 항목을
/// 만들지 않는다 — AZERTY 는 `w` 를 내므로 fallback 이 없고, 따라서 US `w` 자리
/// (`Z` 라 인쇄된 키) 가 `close_tab` 을 발동시키지 **않는다.** 무조건 2 차 pass 를
/// 돌리면 그 layout 에서 한 동작에 키가 둘 생기고 사용자가 설명할 수 없다.
fn macResolveBindingFallbacks() void {
    const bindings = g_config.key_bindings[0..g_config.key_binding_count];
    var resolved: usize = 0;
    for (bindings, 0..) |b, i| {
        if (i >= g_binding_fallbacks.len) break;
        g_binding_fallbacks[i] = null;
        const candidate = config.fallbackCandidate(b.hotkey) orelse continue;
        if (candidate.keysym < g_layout_labels.len and g_layout_labels[candidate.keysym]) continue;
        g_binding_fallbacks[i] = candidate.code;
        resolved += 1;
    }
    if (resolved > 0) {
        // 이 로그가 있어야 "왜 이 키가 저 동작을 했는가" 를 사후에 설명할 수 있다.
        log.appendLine("keys", "latin fallback active for {d} binding(s) — layout cannot type their labels", .{resolved});
    }
}

/// 입력 소스가 바뀌었으면 라벨 표와 fallback 을 다시 만든다.
///
/// `NSTextInputContext.selectedKeyboardInputSource` 는 헤더가 *"The ID corresponds to
/// the kTISPropertyInputSourceID attribute"* 라고 적는 값이다 — **Carbon 을 링크하지
/// 않고** 현재 layout 을 식별할 수 있다. 값이 그대로면 문자열 비교 한 번으로 끝나므로
/// 키 이벤트마다 불러도 싸다.
fn macSyncLayout(view: objc.id) void {
    var id_buf: [192]u8 = undefined;
    var id_len: usize = 0;

    const get_ic = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const ic = get_ic(view, objc.sel("inputContext"));
    if (ic != null) {
        const get_source = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        const src = get_source(ic, objc.sel("selectedKeyboardInputSource"));
        if (src != null) {
            const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) ?[*:0]const u8);
            if (get_utf8(src, objc.sel("UTF8String"))) |cstr| {
                const text = std.mem.span(cstr);
                id_len = @min(text.len, id_buf.len);
                @memcpy(id_buf[0..id_len], text[0..id_len]);
            }
        }
    }

    // ID 를 못 읽었으면 표를 유지한다. "바뀌었다" 로 읽으면 키를 누를 때마다 이벤트
    // 128 개를 다시 지어 헛돈다. 단 **첫 회에는 만들어야 한다** — 표가 비어 있으면
    // 모든 라벨이 "낼 수 없음" 이 되어 fallback 이 전부 켜진다.
    if (g_layout_table_built and id_len == 0) return;
    if (g_layout_table_built and id_len == g_layout_id_len and
        std.mem.eql(u8, g_layout_id[0..g_layout_id_len], id_buf[0..id_len]))
    {
        return;
    }

    if (id_len > 0) @memcpy(g_layout_id[0..id_len], id_buf[0..id_len]);
    g_layout_id_len = id_len;
    macRebuildLayoutLabels();
    macResolveBindingFallbacks();
    g_layout_table_built = true;
    log.appendLine("keys", "keyboard layout changed: {s}", .{g_layout_id[0..g_layout_id_len]});
}

/// #496 항목 2 — 이 이벤트가 **지금 활성 layout 에서 실제로 내는 글자**. 라벨
/// binding (`w` · `` ` ``) 은 이 값과 비교한다. `0` 은 "쓸 라벨이 없다" 는 뜻이고,
/// 그때 `lookupAction` 은 keycode 로 매칭한다 (`F1` 같은 layout 무관 키가 그렇다).
///
/// `charactersByApplyingModifiers:` 를 쓴다. `UnicodeUtilities.h` 가 `UCKeyTranslate`
/// 대신 권하는 API 이고, 실측에서 **`TIS` + `UCKeyTranslate` 와 128 개 중 118 개가
/// 일치**했다 (차이는 아래 modifier 범위뿐). Carbon 을 링크하지 않아도 되고, dead key
/// 자리도 제대로 낸다.
///
/// **Shift 는 반영하고 나머지 modifier 는 뺀다.** Linux 가 비교하는 keysym 과 같은
/// 상태를 만들기 위해서다. AZERTY 는 숫자열이 Shift 를 눌러야 숫자가 나오므로
/// (무시프트는 `&é"'(-è_çà`) Shift 까지 빼고 뽑으면 `cmd+1` 이 그 layout 에서 영영
/// 매칭되지 않는다 — #482 가 둔 숫자 예외가 무력해진다.
fn macEventLabel(event: objc.id, flags: c_ulong, kc: c_ushort) u32 {
    // ⚠️ `charactersByApplyingModifiers:` 는 **modifier keycode 를 넘기면 죽는다.**
    // `NSEvent.h` 는 *"If there is invalid data in this event, ... will return nil"*
    // 이라고 적지만, 실기에서는 nil 이 아니라 `NSAssertionHandler` 를 거쳐 `abort()`
    // 다 (#496 실측, macOS 26.6.2 · SDK 26.5). `kVK_RightCommand`(0x36) ~
    // `kVK_Function`(0x3F) 이 그 범위다. 여기서 거르지 않으면 **Shift 를 누르는 것만
    // 으로 앱이 죽는다.**
    if (kc >= 0x36 and kc <= 0x3F) return 0;

    const NSEventModifierFlagShiftLabel: c_ulong = 1 << 17;
    const shift_only = flags & NSEventModifierFlagShiftLabel;

    const apply = objc.objcSend(fn (objc.id, objc.SEL, c_ulong) callconv(.c) objc.id);
    const text = apply(event, objc.sel("charactersByApplyingModifiers:"), shift_only);
    if (text == null) return 0;

    // 라벨은 글자 하나다. 두 글자 이상이 나오는 자리 (일부 layout 의 합자) 는 우리
    // 라벨 집합에 없으므로 keycode 매칭으로 넘긴다.
    const get_len = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) usize);
    if (get_len(text, objc.sel("length")) != 1) return 0;

    const char_at = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) u16);
    const unit = char_at(text, objc.sel("characterAtIndex:"), 0);

    // 라벨로 쓸 수 있는 것은 인쇄 가능한 ASCII 뿐이다. function key 는 `NSEvent` 가
    // private 영역 (`0xF700`~) 을 내는데, 그런 키는 layout 무관이라 keycode 로
    // 매칭하는 편이 맞다 (`config.MacHotkey.label` 주석).
    if (unit < 0x20 or unit > 0x7E) return 0;

    // 대소문자는 소문자로 모은다 — binding 쪽 라벨이 소문자이고, `shift+w` 는 이
    // 함수가 `W` 를 내기 때문이다. Linux 도 대소문자 두 keysym 을 모두 본다.
    return std.ascii.toLower(@intCast(unit));
}

/// #493 3-c — 액션 실행. 예전엔 `tildazKeyDown` 의 switch 가 `keyCode` 를 다시 읽어
/// (`keycodeToTabIndex(kc).?`, `if (shift) .workarea`) 분기했다. 분류와 실행 두 곳에
/// 같은 키 표가 있었다는 뜻이고, 그 이중 기술이 갈라지는 것이 #484 의 원인이었다.
///
/// `true` = 소비했다. `false` 면 호출자가 기존 경로로 흘린다.
fn runKeyAction(action: config.KeyAction) bool {
    const mapped = config.inputForAction(action);
    // #282 A3 / #340 — paste 는 조합을 먼저 확정하고 payload 를 잇는다. pending 적용은
    // 우클릭과 공통 helper 한 곳이다. #831 — `paste_selection` 도 여기로 온다. macOS 에는
    // 선택 영역이 없어 `paste_source` 와 무관하게 클립보드다.
    if (mapped.input == .paste) {
        applyPasteInputPolicy();
        handlePaste();
        return true;
    }
    applyShortcutInputPolicy(mapped.input.shortcut);
    // #692 — 실행은 공통 처리부.
    return app_actions.run(actionHost() orelse return true, mapped);
}

/// #538 — `keyUp:`. kitty keyboard protocol 의 `report_events` 를 켠 앱에만 의미가 있다.
///
/// **`keyDown:` 의 경로를 재사용하지 않는다.** 그쪽은 커맨드 메뉴 · Cmd 단축키 · IME
/// (`interpretKeyEvents:`) 가 엮여 있어서 뗌을 흘리면 단축키가 두 번 발동한다. 뗌에
/// 필요한 것은 인코딩뿐이라 `sendEncodedKeyMac` 으로 직행한다.
///
/// 모드 검사는 하지 않는다 — 인코더가 거른다 (`key_encode.Event.action` 주석).
/// 대신 **press 가 PTY 로 가지 않은 상황**에서는 보내지 않는다.
///
///   * 커맨드 메뉴가 열려 있을 때 — 그때 press 는 메뉴가 삼킨다.
///   * IME 조합 중 (`g_marked_len > 0`) — 그때 글자는 `insertText:` 로 확정되지
///     `keyDown:` 의 인코더 경로로 나가지 않는다. 뗌만 내보내면 짝이 안 맞는다.
fn tildazKeyUp(_: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    if (event == null) return;
    if (g_command_menu_open) return;
    if (g_marked_len > 0) return;
    const tab = g_session.activeTab() orelse return;
    _ = sendEncodedKeyMac(tab, event, "", .release);
}

/// #606 — modifier 단독 누름 · 뗌. AppKit 은 Shift · Control · Option · Command 를 `keyDown:` 이 아니라
/// `flagsChanged:` 로 준다 — 그래서 kitty `report_all` 을 켠 앱 (kitty 자체의 `kitten show-key -m kitty`,
/// helix 등) 이 `CSI 57441 u` 를 못 받았다 (macOS 만 그랬던 것이 아니라 세 platform 다 — 표에 modifier 가
/// 없었다). 어느 쪽인지는 keyCode 로, 누름인지 뗌인지는 그 키의 **device 비트** (`NX_DEVICELSHIFTKEYMASK`
/// 등 — 양쪽 Shift 를 함께 누른 뒤 하나만 떼면 일반 비트는 그대로라 좌우 비트가 필요하다) 로 가른다.
/// 글자 번역은 `macCharsApplying` 이 modifier keyCode 를 미리 걸러 `""` 를 주므로 `sendEncodedKeyMac`
/// 을 그대로 쓴다. `report_all` 이 아니면 인코더가 걸러 바이트 0 개.
///
/// CapsLock (0x39) 은 뺀다 — 토글 키라 `flagsChanged:` 가 누름에만 오고 뗌이 없어 kitty 의 누름 · 뗌
/// 짝을 못 맞춘다. `keyUp:` 과 같은 가드 (command menu · IME 조합 중).
fn tildazFlagsChanged(_: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    if (event == null) return;
    // #647 — `⌘` 를 누르거나 뗀 그 순간 링크 판정을 다시 한다. 마우스가 가만히 있으면
    // motion 이 오지 않아서, 이것이 없으면 포인터를 흔들어야 밑줄 · 손 커서가 따라온다
    // (2026-09-11 사용자 제안). 앱이 마우스를 잡은 동안에만 실제로 달라진다 — 평소에는
    // `active` 가 수식키와 무관해 `needsUpdate` 가 걸러 낸다.
    refreshLinkHoverMac();
    if (g_command_menu_open) return;
    if (g_marked_len > 0) return;
    const tab = g_session.activeTab() orelse return;
    const get_keycode = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
    const get_flags = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const keycode = get_keycode(event, objc.sel("keyCode"));
    const flags = get_flags(event, objc.sel("modifierFlags"));
    // IOKit `IOLLEvent.h` 의 device-dependent 비트. `kVK_Shift` 0x38 … `kVK_RightCommand` 0x36.
    const device_mask: c_ulong = switch (keycode) {
        0x38 => 0x0002, // NX_DEVICELSHIFTKEYMASK
        0x3C => 0x0004, // NX_DEVICERSHIFTKEYMASK
        0x3B => 0x0001, // NX_DEVICELCTLKEYMASK
        0x3E => 0x2000, // NX_DEVICERCTLKEYMASK
        0x3A => 0x0020, // NX_DEVICELALTKEYMASK
        0x3D => 0x0040, // NX_DEVICERALTKEYMASK
        0x37 => 0x0008, // NX_DEVICELCMDKEYMASK
        0x36 => 0x0010, // NX_DEVICERCMDKEYMASK
        else => return,
    };
    const action: key_encode.Action = if ((flags & device_mask) != 0) .press else .release;
    _ = sendEncodedKeyMac(tab, event, "", action);
}

fn tildazKeyDown(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    perf.markInput(); // #441 축 ② — 응답 지연은 여기서 시작한다.
    holdFrameClockForInput();
    // #763 — 여기서 무조건 그리지 않는다. 키가 화면을 바꾸는 자리 (맨 아래로 스크롤 · 조합 표시가
    // 사라짐 · Shift+PgUp/PgDn · 메뉴 · 검색바) 가 각자 요청한다. 무조건 그리면 바뀐 것 없는 빈 프레임이
    // 나가 곧 온 에코의 출력 통보를 막고, 그 키는 한 프레임 늦는다 (#763 ⑥).
    const tab = g_session.activeTab() orelse return;
    if (event == null) return;

    // Cmd+C / Cmd+V 우선 — IME 와 무관하게 처리.
    const get_flags = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const flags = get_flags(event, objc.sel("modifierFlags"));

    // #329 — command menu 가 열려 있으면: Cmd 단축키와 Ctrl 조합(Ctrl+C
    // interrupt — 2026-07-23 사용자 확정 (a): 메뉴 닫고 정상 실행)은 메뉴를
    // 닫고 아래 기존 경로로 진행, 그 외 모든 키는 메뉴 계층이 소비 (Esc 닫기
    // / 화살표·Tab 이동 / Enter·Space 실행 / 그 외 noop). Option 조합은 특수
    // 문자·한자 입력이라 소비 유지. PTY 로 새지 않음 — SPEC §5.3.
    if (g_command_menu_open) {
        const NSEventModifierFlagControl: c_ulong = 1 << 18;
        if ((flags & ((1 << 20) | NSEventModifierFlagControl)) != 0) {
            closeCommandMenu();
        } else {
            const get_menu_kc = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
            const menu_kc = get_menu_kc(event, objc.sel("keyCode"));
            const menu_shift = (flags & (1 << 17)) != 0;
            handleCommandMenuKey(switch (menu_kc) {
                0x35 => .escape,
                0x7E => .up,
                0x7D => .down,
                0x73 => .home,
                0x77 => .end,
                0x30 => if (menu_shift) command_menu.MenuKey.shift_tab else .tab,
                0x24, 0x4C => .enter, // Return / KP Enter
                0x31 => .space,
                else => command_menu.MenuKey.other,
            });
            return;
        }
    }

    const NSEventModifierFlagCommand: c_ulong = 1 << 20;
    const cmd = (flags & NSEventModifierFlagCommand) != 0;
    if (cmd) {
        // #296 — 단축키의 preedit commit 여부는 입력 정책 (`input_policy.resolve`)
        // 한 곳에서 결정한다. copy / perf 는 read-only 라 터미널 preedit 을 자모
        // 보존 위해 flush 하고, 그 외 단축키는 commit 후 실행한다 (SPEC §4.1).
        // `runKeyAction` 이 그 helper 를 부른다.
        //
        // #493 3-c — 어느 조합이 어느 액션인지는 `[keys]` 가 정한다. Shift 를 여기서
        // 따로 읽지 않는다 — 예전엔 `fullscreen` 하나를 놓고 Shift 로 workarea 를
        // 갈랐지만 이제 두 액션이 별 항목이다.
        //
        // #682 — 조회는 `tildazPerformKeyEquivalent` 가 이미 했다. 여기 온 Cmd 조합은
        // binding 이 없는 것이라 PTY 로 보내지 않고 끝낸다 — 기존 동작이다.
        return;
    }

    const NSEventModifierFlagShift: c_ulong = 1 << 17;
    const NSEventModifierFlagOption: c_ulong = 1 << 19;
    const shift = (flags & NSEventModifierFlagShift) != 0;
    const option = (flags & NSEventModifierFlagOption) != 0;
    const get_keycode = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);

    // #493 3-c — Cmd 없는 조합도 `[keys]` 를 본다. 이것이 없으면 사용자가 `[keys]` 에
    // 적은 `ctrl+shift+t` 같은 binding 이 macOS 에서만 **조용히 무동작**이 된다 —
    // 세 platform 이 한 config 를 공유하는데 한 곳만 말없이 무시하는 것은 #208 이
    // 막으려던 종류의 실패다.
    //
    // config 가 아래 macOS 고유 경로보다 **앞선다.** 그래서 사용자가 `alt+enter` 를
    // 바인딩하면 Option+Enter 한자 재변환이 가려진다. 의도한 우선순위다 — Linux ·
    // Windows 도 config 가 먼저이고, 무엇이 이겼는지 설명할 수 있어야 한다.
    // 기본 macOS config 는 전부 `cmd` 조합이라 기본 사용자에게는 변화가 없다.
    if (flags & (NSEventModifierFlagShift | NSEventModifierFlagOption | (1 << 18)) != 0) {
        if (macLookupAction(self_view, event, get_keycode(event, objc.sel("keyCode")), flags)) |action| {
            if (runKeyAction(action)) return;
        }
    }
    const keycode = get_keycode(event, objc.sel("keyCode"));

    // #646 — 검색바가 포커스를 가지면 키는 입력칸이 먹는다. **여기서 하는 것은 분류뿐**
    // 이고, 어디로 갈지는 `input_policy.resolve` 가, 무엇을 할지는 `search_input` 이
    // 정한다 — 세 host 가 각자 판정하다 어긋난 것이 #282 의 결함이었다.
    //
    // 자리가 여기인 이유가 둘이다. 위의 Cmd · `[keys]` 조회보다 **뒤**라 검색 중에도
    // 단축키가 그대로 돈다 (검색바 포커스 중 pane 이동 — 2026-09-11 사용자 결정).
    // 아래 IME · PTY 경로보다 **앞**이라 편집키가 셸로 새지 않는다.
    if (searchFocused()) {
        const ctrl_search = (flags & (1 << 18)) != 0;
        const cmd_search = (flags & NSEventModifierFlagCommand) != 0;
        // **조합 중에는 편집키가 IME 의 것이다.** native 텍스트 필드와 같은 규칙이고,
        // `NSTextInputClient` 의 전제이기도 하다 — 조합 글자는 document 안에 있고
        // (`fillSearchImeSnapshot`) 그것을 편집 · 확정 · 취소하는 것은 IME 다.
        //
        //   - `Return` — 조합 확정 (후보가 떠 있으면 고른 후보 확정)
        //   - `Esc` — 조합 취소 (검색바 닫기가 아니다)
        //   - `Option+Return` — 한자 변환
        //   - 방향키 · `Backspace` — 후보 이동 · 조합 편집
        //
        // 우리가 가로채면 이것이 전부 막힌다. 조합이 끝나면 (`g_marked_len == 0`) 아래
        // 분류가 평소대로 돈다.
        if (g_marked_len > 0) {
            // 아래 IME 경로로 흘린다.
        } else if (macSearchKey(keycode, shift)) |k| {
            if (input_policy.resolve(.edit_key, macInputState()).target == .search_field) {
                searchApplyKey(k);
                return;
            }
        } else if (ctrl_search and !cmd_search) {
            // Ctrl 조합은 한 줄 입력칸이 쓰지 않는다. Ctrl+C 는 `interrupt`, 나머지는
            // `nav_key` 로 분류되는데 검색 중에는 **둘 다 `drop`** 이라 결과가 같다.
            // 삼키지 않으면 검색어를 치다가 셸이 SIGINT 를 받는다.
            if (input_policy.resolve(.interrupt, macInputState()).target == .drop) return;
        } else if (macSearchNavKey(keycode)) {
            if (input_policy.resolve(.nav_key, macInputState()).target == .drop) return;
        }
        // 그 밖의 키는 문자다 — 아래 IME 경로 (`interpretKeyEvents:` → `insertText:`) 로
        // 내려가고, 확정되는 자리에서 `text` 로 다시 판정한다.
    }

    if (option and keycode == 0x24) {
        const had_marked_text = g_marked_len > 0 and g_preedit_len > 0;
        clearHanjaState();
        g_hanja_preedit_commit_requested = had_marked_text;
        defer g_hanja_preedit_commit_requested = false;

        if (!had_marked_text) _ = beginHanjaReconversionTarget();
        interpretSingleKeyEvent(self_view, event);

        if (had_marked_text and g_hanja_pending_commit_active) {
            g_hanja_reconversion_active = true;
            g_hanja_reconversion_range = g_hanja_pending_commit_range;
            g_hanja_reconversion_delete_count = g_hanja_pending_commit_delete_count;
            interpretSingleKeyEvent(self_view, event);
            if (!g_hanja_candidate_active) cancelHanjaState();
        }
        return;
    }

    // Ctrl+key (#121) — ASCII control char (예: Ctrl+C = 0x03 SIGINT).
    // Windows `WM_CHAR` 가 자동 변환하는 패턴을 macOS 는 직접. NSEvent 의
    // `characters` 가 modifier 적용된 char — Ctrl+C 누르면 characters="\x03".
    //
    // **IME 조합 중에도** Ctrl+key 는 그대로 PTY 로 보낸다 — shell 의 Ctrl+C
    // 는 "현재 입력 라인 버리기" 의도라 한글 조합도 같이 버리는 게 자연스러움.
    // IME 의 markedText 는 `discardMarkedText` 로 reset 한 후 PTY write.
    // (이전 분기는 g_marked_len==0 일 때만 했어서 한글 조합 중 Ctrl+C 가 IME
    // 의 interpretKeyEvents 로 흘러 SIGINT 안 갔음.)
    const NSEventModifierFlagControl: c_ulong = 1 << 18;
    const NSEventModifierFlagCommandKD: c_ulong = 1 << 20;
    const ctrl = (flags & NSEventModifierFlagControl) != 0;
    const cmd_too = (flags & NSEventModifierFlagCommandKD) != 0;

    // Cmd 가 같이 눌린 ctrl+cmd 조합은 macOS system shortcut (Ctrl+Cmd+Space =
    // Show Emoji & Symbols 등) 의 표식 — PTY 로 안 흘린다. `⌃⌘Space` 는
    // `tildazPerformKeyEquivalent` 가 먼저 받는다 (#130 · #713). 일반 Ctrl+C (Cmd 없음)
    // 는 그대로 PTY 직송.
    if (ctrl and !cmd_too) {
        const get_chars = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        const chars = get_chars(event, objc.sel("characters"));
        if (chars != null) {
            const get_len = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
            const len = get_len(chars, objc.sel("lengthOfBytesUsingEncoding:"), NSUTF8StringEncoding);
            if (len > 0) {
                const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
                const cstr = get_utf8(chars, objc.sel("UTF8String"));
                const ctrl_c = (len == 1 and cstr[0] == 0x03);
                if (g_marked_len > 0) {
                    // Ctrl+C 는 line abort 의미라 preedit *discard*. 다른
                    // Ctrl+key (Ctrl+A/E/L/D 등) 은 *commit* — 입력 중인 자모
                    // 보존 후 Ctrl char 발신 (native textbox / iTerm2 동등).
                    if (!ctrl_c) {
                        tab.queueWrite(g_preedit_buf[0..g_preedit_len]);
                    }
                    const get_ic = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
                    const ic = get_ic(self_view, objc.sel("inputContext"));
                    if (ic != null) {
                        const discard = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);
                        discard(ic, objc.sel("discardMarkedText"));
                    }
                    g_marked_len = 0;
                    g_preedit_len = 0;
                    clearHanjaState();
                    requestRender(); // #763 — 조합 표시가 사라진다
                }
                // Ctrl+C (SIGINT) 만 큐 우회 + 큐 reset — paste 등으로 가득찬
                // write_queue 뒤에 enqueue 되면 셸이 SIGINT 늦게 받아 "Ctrl+C
                // 안 먹힌다" 로 보임.
                // #533 — 인코더가 code + mods 로 제어문자를 만든다. `characters` 를
                // 그대로 넘겨도 `textForEncoding` 이 제어문자를 걸러 내므로 이중으로
                // 나가지 않는다. Ctrl+C 의 큐 우회도 인코더 결과를 보고 판정한다.
                if (!sendEncodedKeyMac(tab, event, cstr[0..len], macKeyAction(event))) {
                    // 인코더가 낼 것이 없으면 예전 경로 그대로 — 우리가 모르는 keycode 의
                    // Ctrl 조합이 조용히 사라지지 않게 한다.
                    if (ctrl_c) {
                        tab.interruptWrite(cstr[0..len]);
                        // #242 — Ctrl+C 도 사용자 입력 → 맨 아래로(^C/새 prompt 보이게).
                        if (session_core.scrollToBottomMoved(&tab.terminal)) requestRender(); // #763
                    } else {
                        writeUserInput(tab, cstr[0..len]);
                    }
                }
                return;
            }
        }
    }

    // IME 가 조합 중이 아니면 화살표 / F-key / nav 는 직접 escape sequence
    // (성능 + 정확성). 조합 중이면 interpretKeyEvents 로 보내 IME 가 음절
    // commit 후 doCommandBySelector 로 우리에게 위임 — 우리 imeDoCommand 가
    // escape sequence write.
    if (g_marked_len == 0) {
        // Esc — emoji picker 가 떠 있으면 dismiss (#130 follow-up). modifier
        // 없는 단순 Esc 만 — Cmd / ctrl 은 위 분기에서 처리 끝 (cmd 는 `tildazPerformKeyEquivalent`,
        // ctrl-only 는 PTY 직송). shift / option 도 없을 때만. picker 의 visibility
        // 는 `isEmojiPickerOpen()` 이 NSApp.orderedWindows 직접 query — boolean
        // 추적의 stale 문제 회피.
        if (keycode == 53 and !shift and (flags & NSEventModifierFlagOption) == 0 and isEmojiPickerOpen()) {
            const orderFront = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
            orderFront(g_app, objc.sel("orderFrontCharacterPalette:"), null);
            return;
        }

        // Shift+PgUp / Shift+PgDn — viewport scrollback. Windows
        // `session_core.scrollActive` 와 같은 *한 페이지 (visible rows)* 단위.
        // PTY 로 안 흘림.
        if (shift) {
            const rows: isize = @intCast(tab.terminal.rows);
            if (keycode == 116) { // kVK_PageUp — 위쪽 (older).
                tab.terminal.scrollViewport(.{ .delta = -rows });
                requestRender(); // #763 — 키가 그리기를 무조건 열지 않으니 직접 요청한다
                return;
            }
            if (keycode == 121) { // kVK_PageDown — 아래쪽 (newer).
                tab.terminal.scrollViewport(.{ .delta = rows });
                requestRender(); // #763
                return;
            }
        }

        // #533 — 특수키를 인코더로 보낸다. 예전엔 modifier 를 싣지 않는 고정 표
        // (`keyCodeToEscape`) 라 Shift+← · Alt+← 가 아무것도 내지 않았다. 다루는 키
        // 집합은 그대로다 — `isNavOrFunction` 이 글자 키를 걸러, 문자 입력이
        // `interpretKeyEvents:` 를 건너뛰어 한글 조합이 깨지는 일을 막는다.
        if (physical_key.fromMacKeyCode(keycode)) |code| {
            if (key_encode.isNavOrFunction(code) and sendEncodedKeyMac(tab, event, "", macKeyAction(event))) return;
        }

        // #533 — `[input] macos_option_as_alt` 가 Option 을 Alt 로 쓰라고 하면 **글자
        // 키도** 인코더로 보낸다. 그러지 않으면 `interpretKeyEvents:` 가 OS 가 만든
        // 글자(`Option+a` → `å`)를 주고, 우리가 정한 "Option 은 Alt" 가 무시된다.
        //
        // 넘기는 글자는 Option 을 뺀 것이다 (`a`). 인코더가 그 앞에 ESC 를 붙인다.
        // IME 가 조합 중이면 (`g_marked_len > 0`) 이 블록에 들어오지 않으므로 한글
        // 조합은 건드리지 않는다.
        if (option and optionActsAsAlt(flags)) {
            var option_chars: [16]u8 = undefined;
            var plain = macCharsWithoutOption(event, flags, keycode, &option_chars);
            // #533 후속 — 입력원이 곧 배열인 macOS 에서 한글 2벌식 · 러시아어를 쓰면 이 글자가 자모다
            // (`ㅁ`). 그대로 넘기면 인코더가 ESC 를 붙일 ASCII 를 못 찾아 자모가 그냥 나가서
            // `Alt+n` (zellij) 이 안 닿는다. 물리 키의 US 글자로 되짚는다 (2026-08-29 실기).
            var us: [1]u8 = undefined;
            if (plain.len != 1 or plain[0] > 0x7f) {
                if (key_encode.usAscii(physical_key.fromMacKeyCode(keycode))) |c| {
                    us[0] = if (shift and c >= 'a' and c <= 'z') c - 32 else c;
                    plain = us[0..1];
                }
            }
            if (sendEncodedKeyMac(tab, event, plain, macKeyAction(event))) return;
        }
    }

    // preedit 활성 + nav 키 (Home/End/Arrows/PgUp/PgDn 등) — interpretKeyEvents
    // 가 Home/End 같은 일부 키에 doCommandBySelector dispatch 안 하는 케이스
    // (IME 가 finalize 만 하고 selector 안 보냄). 직접 keyCode 검사 후 preedit
    // commit + escape 발신.
    if (g_marked_len > 0) {
        const get_keycode2 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
        const keycode2 = get_keycode2(event, objc.sel("keyCode"));
        if (physical_key.fromMacKeyCode(keycode2)) |code| {
            if (key_encode.isNavOrFunction(code)) {
                if (g_hanja_candidate_active) {
                    interpretSingleKeyEvent(self_view, event);
                    return;
                }
                commitPreeditToSink(self_view);
                _ = sendEncodedKeyMac(tab, event, "", macKeyAction(event));
                return;
            }
        }
    }

    // #636 — kitty `report_all` 이 켜져 있으면 **글자 키와 Return 도 인코더로** 보낸다 (Windows #602 와 같다).
    // 그러지 않으면 아래 `interpretKeyEvents:` 가 글자는 `imeInsertText` 로, Return 은 `insertNewline:` 으로
    // 원바이트를 내서 — 놓을 때는 `keyUp:` 이 인코더로 직행해 `CSI u` 인데 **누를 때만 옛 바이트**가 됐다 (실측:
    // `a` → `61` + `CSI 97;1:3 u`). 조합 중 (`g_marked_len > 0`) 에는 들어오지 않는다 — IME 가 키를 소비해야
    // 하고, 확정된 글자는 지금처럼 텍스트로 나간다 (Windows 의 dead key `é` 와 같은 처리). `report_all` 이
    // 꺼진 앱에서는 이 분기에 들어오지 않아 평소 동작 (IME 경로) 그대로다. Return 의 `isNavOrFunction` 이
    // false 인 것도 그대로다 — 한글 조합의 Return 확정이 그 경로다.
    if (g_marked_len == 0 and keyEncodeOptionsMac(optionActsAsAlt(flags)).kitty_flags.report_all) {
        var report_all_buf: [16]u8 = undefined;
        const text = macCharsApplying(event, flags, keycode, &report_all_buf);
        if (sendEncodedKeyMac(tab, event, text, macKeyAction(event))) return;
    }

    interpretSingleKeyEvent(self_view, event);
}

// IME (NSTextInputClient) 상태 — 조합 중 (preedit) 텍스트 buffer.
const NSRange = extern struct { location: usize, length: usize };
const CGRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
const NSNotFound: usize = @as(usize, @intCast(std.math.maxInt(isize)));
var g_marked_len: usize = 0;
var g_marked_selected_range: NSRange = .{ .location = 0, .length = 0 };
var g_preedit_buf: [128]u8 = undefined;
var g_preedit_len: usize = 0;
var g_hanja_reconversion_active: bool = false;
var g_hanja_reconversion_range: NSRange = .{ .location = 0, .length = 0 };
var g_hanja_reconversion_delete_count: usize = 0;
var g_hanja_candidate_active: bool = false;
var g_hanja_candidate_range: NSRange = .{ .location = 0, .length = 0 };
var g_hanja_candidate_delete_count: usize = 0;
var g_hanja_preedit_commit_requested: bool = false;
var g_hanja_pending_commit_active: bool = false;
var g_hanja_pending_commit_buf: [128]u8 = undefined;
var g_hanja_pending_commit_len: usize = 0;
var g_hanja_pending_commit_range: NSRange = .{ .location = 0, .length = 0 };
var g_hanja_pending_commit_delete_count: usize = 0;
var g_ime_panel_window_lowered: bool = false;

const ImeRectPx = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

const ImeSnapshot = struct {
    text: std.ArrayList(u8) = .empty,
    utf16_to_byte: std.ArrayList(usize) = .empty,
    positions: std.ArrayList(ImeRectPx) = .empty,
    selected: NSRange = .{ .location = 0, .length = 0 },

    fn deinit(self: *ImeSnapshot, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
        self.utf16_to_byte.deinit(allocator);
        self.positions.deinit(allocator);
    }

    fn utf16Len(self: *const ImeSnapshot) usize {
        return if (self.utf16_to_byte.items.len == 0) 0 else self.utf16_to_byte.items.len - 1;
    }

    fn initPositions(self: *ImeSnapshot, allocator: std.mem.Allocator, initial: ImeRectPx) !void {
        try self.utf16_to_byte.append(allocator, 0);
        try self.positions.append(allocator, initial);
    }

    fn appendCodepoint(self: *ImeSnapshot, allocator: std.mem.Allocator, cp: u21, start: ImeRectPx, end: ImeRectPx) !void {
        var encoded: [4]u8 = undefined;
        const encoded_len = try std.unicode.utf8Encode(cp, &encoded);
        const byte_start = self.text.items.len;
        try self.text.appendSlice(allocator, encoded[0..encoded_len]);
        const byte_end = self.text.items.len;

        const units: usize = if (cp >= 0x10000) 2 else 1;
        for (0..units) |i| {
            const is_last = i + 1 == units;
            try self.utf16_to_byte.append(allocator, if (is_last) byte_end else byte_start);
            try self.positions.append(allocator, if (is_last) end else start);
        }
    }

    fn appendCluster(self: *ImeSnapshot, allocator: std.mem.Allocator, base: u21, extras: []const u21, start: ImeRectPx, end: ImeRectPx) !void {
        if (extras.len == 0) {
            try self.appendCodepoint(allocator, base, start, end);
            return;
        }
        try self.appendCodepoint(allocator, base, start, start);
        for (extras, 0..) |cp, i| {
            try self.appendCodepoint(allocator, cp, start, if (i + 1 == extras.len) end else start);
        }
    }

    fn clampRange(self: *const ImeSnapshot, proposed: NSRange) NSRange {
        const len = self.utf16Len();
        if (proposed.location == NSNotFound) return .{ .location = @min(self.selected.location, len), .length = 0 };
        const start = @min(proposed.location, len);
        const available = len - start;
        const wanted = if (proposed.length > available) available else proposed.length;
        return .{ .location = start, .length = wanted };
    }
};

fn isValidRange(range: NSRange) bool {
    return range.location != NSNotFound;
}

fn isReplacingRange(range: NSRange) bool {
    return isValidRange(range) and range.length > 0;
}

fn clearHanjaReconversionTarget() void {
    g_hanja_reconversion_active = false;
    g_hanja_reconversion_range = .{ .location = 0, .length = 0 };
    g_hanja_reconversion_delete_count = 0;
}

fn clearHanjaCandidateTarget() void {
    const was_active = g_hanja_candidate_active;
    g_hanja_candidate_active = false;
    g_hanja_candidate_range = .{ .location = 0, .length = 0 };
    g_hanja_candidate_delete_count = 0;
    if (was_active) restoreWindowLevelAfterImePanel();
}

fn clearHanjaPendingCommit() void {
    g_hanja_pending_commit_active = false;
    g_hanja_pending_commit_len = 0;
    g_hanja_pending_commit_range = .{ .location = 0, .length = 0 };
    g_hanja_pending_commit_delete_count = 0;
}

fn clearHanjaState() void {
    clearHanjaReconversionTarget();
    clearHanjaCandidateTarget();
    clearHanjaPendingCommit();
    restoreWindowLevelAfterImePanel();
}

fn cancelHanjaState() void {
    clearImeMarkedState();
    clearHanjaState();
}

fn setMainWindowLevel(level: c_int) void {
    if (g_window == null) return;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(g_window, objc.sel("setLevel:"), level);
}

/// 새로 뜨는 앱 (config / log 를 여는 편집기, 브라우저) 이 **우리 위로 오게** 잠시 비켜
/// 준다. 다음 `showWindow` 가 popup level 로 되돌린다 (거기 `setLevel:` 이 있다).
///
/// #655 — Windows 는 `Window.yieldTopmostUntilNextShow` 로 예전부터 하고 있었고
/// (*"시연 중 발견 — editor 가 우리 창 뒤로 가려져 안 보였던 사고"*), **macOS 에는 없었다.**
/// 우리 창은 `NSPopUpMenuWindowLevel` (101) 이라 편집기가 뒤에 열려 사용자 눈에 띄지 않는다.
/// 메뉴의 `Open Config` 도 같은 증상이었는데, config 안내의 `Open Config` 버튼이 그것을
/// 드러냈다 — 버튼을 눌렀는데 아무 일도 안 일어난 것처럼 보였다.
fn yieldTopmostUntilNextShow() void {
    const NSNormalWindowLevel: c_int = 0;
    setMainWindowLevel(NSNormalWindowLevel);
}

fn setPopupWindowLevel() void {
    const NSPopUpMenuWindowLevel: c_int = 101;
    setMainWindowLevel(NSPopUpMenuWindowLevel);
    g_ime_panel_window_lowered = false;
}

fn lowerWindowForImePanel() void {
    // Candidate panels sit below TildaZ's drop-down popup level. Lower only
    // while the IME asks for a candidate anchor rect, not when Option+Return
    // is merely pressed.
    const NSFloatingWindowLevel: c_int = 3;
    setMainWindowLevel(NSFloatingWindowLevel);
    g_ime_panel_window_lowered = true;
}

fn restoreWindowLevelAfterImePanel() void {
    if (!g_ime_panel_window_lowered) return;
    setPopupWindowLevel();
}

fn utf16LenOfUtf8Prefix(text: []const u8, byte_limit: usize) usize {
    var len: usize = 0;
    var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (iter.i < byte_limit) {
        const before = iter.i;
        const cp = iter.nextCodepoint() orelse break;
        if (before >= byte_limit) break;
        len += if (cp >= 0x10000) 2 else 1;
        if (iter.i >= byte_limit) break;
    }
    return len;
}

fn isHangulSyllable(cp: u21) bool {
    return cp >= 0xAC00 and cp <= 0xD7A3;
}

fn isOnlyHangulSyllables(text: []const u8) bool {
    var saw = false;
    var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (iter.nextCodepoint()) |cp| {
        if (!isHangulSyllable(cp)) return false;
        saw = true;
    }
    return saw;
}

fn hangulRunBeforeCursor(text: []const u8, cursor_utf16: usize) ?NSRange {
    var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    var utf16_pos: usize = 0;
    var run_start: ?usize = null;
    var run_end: usize = 0;

    while (iter.nextCodepoint()) |cp| {
        const units: usize = if (cp >= 0x10000) 2 else 1;
        const start = utf16_pos;
        const end = start + units;
        if (end > cursor_utf16) break;

        if (isHangulSyllable(cp)) {
            if (run_start == null or start != run_end) run_start = start;
            run_end = end;
        } else {
            run_start = null;
            run_end = end;
        }
        utf16_pos = end;
    }

    const start = run_start orelse return null;
    if (run_end != cursor_utf16 or run_end <= start) return null;
    return .{ .location = start, .length = run_end - start };
}

test "hangul run before cursor selects contiguous syllables" {
    const text = "abc 한국";
    const cursor = utf16LenOfUtf8Prefix(text, text.len);
    const range = hangulRunBeforeCursor(text, cursor).?;
    try std.testing.expectEqual(@as(usize, 4), range.location);
    try std.testing.expectEqual(@as(usize, 2), range.length);
}

test "hangul run before cursor ignores non-hangul suffix" {
    const text = "가x";
    const cursor = utf16LenOfUtf8Prefix(text, text.len);
    try std.testing.expect(hangulRunBeforeCursor(text, cursor) == null);
}

fn storeHanjaPendingCommit(commit: []const u8, range_start: usize) bool {
    if (commit.len == 0 or commit.len > g_hanja_pending_commit_buf.len) return false;
    const range_len = utf16LenOfUtf8Prefix(commit, commit.len);
    if (range_len == 0) return false;
    @memcpy(g_hanja_pending_commit_buf[0..commit.len], commit);
    g_hanja_pending_commit_len = commit.len;
    g_hanja_pending_commit_range = .{ .location = range_start, .length = range_len };
    g_hanja_pending_commit_delete_count = utf8CodepointCount(commit);
    g_hanja_pending_commit_active = true;
    return true;
}

fn appendUtf8ToSnapshot(
    allocator: std.mem.Allocator,
    snap: *ImeSnapshot,
    text: []const u8,
    start_x: f32,
    y: f32,
    cw: f32,
    ch: f32,
) !f32 {
    var x = start_x;
    var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (iter.nextCodepoint()) |cp| {
        const advance = @as(f32, @floatFromInt(display_width.codepointWidth(cp))) * cw;
        const start = ImeRectPx{ .x = x, .y = y, .w = @max(advance, cw), .h = ch };
        x += advance;
        const end = ImeRectPx{ .x = x, .y = y, .w = cw, .h = ch };
        try snap.appendCodepoint(allocator, cp, start, end);
    }
    return x;
}

fn appendPendingHanjaCommitToSnapshot(
    allocator: std.mem.Allocator,
    snap: *ImeSnapshot,
    start_x: f32,
    y: f32,
    cw: f32,
    ch: f32,
) !f32 {
    if (!g_hanja_pending_commit_active or g_hanja_pending_commit_len == 0) return start_x;
    return appendUtf8ToSnapshot(
        allocator,
        snap,
        g_hanja_pending_commit_buf[0..g_hanja_pending_commit_len],
        start_x,
        y,
        cw,
        ch,
    );
}

fn beginHanjaReconversionTarget() bool {
    var snap = buildImeSnapshot(g_rt.gpa) orelse return false;
    defer snap.deinit(g_rt.gpa);

    const cursor = @min(snap.selected.location + snap.selected.length, snap.utf16Len());
    const range = hangulRunBeforeCursor(snap.text.items, cursor) orelse return false;
    g_hanja_reconversion_range = range;
    if (replacementByteRange(&snap, range)) |r| {
        g_hanja_reconversion_delete_count = utf8CodepointCount(snap.text.items[r.byte_start..r.byte_end]);
    } else {
        g_hanja_reconversion_delete_count = range.length;
    }
    g_hanja_reconversion_active = true;
    return true;
}

fn nsAttributedStringFromUtf8(text: []const u8) objc.id {
    const NSString = objc.getClass("NSString");
    const stringWithBytes = objc.objcSend(fn (objc.Class, objc.SEL, [*]const u8, usize, c_ulong) callconv(.c) objc.id);
    const empty: [1]u8 = .{0};
    const ptr = if (text.len > 0) text.ptr else empty[0..0].ptr;
    const ns_text = stringWithBytes(NSString, objc.sel("stringWithBytes:length:encoding:"), ptr, text.len, NSUTF8StringEncoding);
    if (ns_text == null) return null;

    const NSAttributedString = objc.getClass("NSAttributedString");
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const initWithString = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) objc.id);
    const obj = initWithString(alloc(NSAttributedString, objc.sel("alloc")) orelse return null, objc.sel("initWithString:"), ns_text);
    if (obj == null) return null;
    const autorelease = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    return autorelease(obj, objc.sel("autorelease"));
}

fn localTopDownPxToScreenRect(self_view: objc.id, rect: ImeRectPx) CGRect {
    if (g_renderer == null or self_view == null) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const scale = g_renderer.?.scale;
    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const bounds = get_rect(self_view, objc.sel("bounds"));
    const local = NSRect{
        .origin = .{
            .x = @as(f64, @floatCast(rect.x / scale)),
            .y = bounds.size.height - @as(f64, @floatCast((rect.y + rect.h) / scale)),
        },
        .size = .{
            .width = @as(f64, @floatCast(rect.w / scale)),
            .height = @as(f64, @floatCast(rect.h / scale)),
        },
    };

    const convertRect = objc.objcSend(fn (objc.id, objc.SEL, NSRect, objc.id) callconv(.c) NSRect);
    const window_rect = convertRect(self_view, objc.sel("convertRect:toView:"), local, @as(objc.id, null));
    const get_window = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    var window = get_window(self_view, objc.sel("window"));
    if (window == null) window = g_window;
    if (window == null) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };

    const convertToScreen = objc.objcSend(fn (objc.id, objc.SEL, NSRect) callconv(.c) NSRect);
    const screen_rect = convertToScreen(window, objc.sel("convertRectToScreen:"), window_rect);
    return .{
        .x = screen_rect.origin.x,
        .y = screen_rect.origin.y,
        .w = screen_rect.size.width,
        .h = screen_rect.size.height,
    };
}

fn screenPointToLocalTopDownPx(self_view: objc.id, point: NSPoint) ?struct { x: f32, y: f32 } {
    if (g_renderer == null or self_view == null) return null;
    const get_window = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    var window = get_window(self_view, objc.sel("window"));
    if (window == null) window = g_window;
    if (window == null) return null;

    const convertFromScreen = objc.objcSend(fn (objc.id, objc.SEL, NSRect) callconv(.c) NSRect);
    const window_rect = convertFromScreen(window, objc.sel("convertRectFromScreen:"), .{
        .origin = point,
        .size = .{ .width = 0, .height = 0 },
    });
    const convertPoint = objc.objcSend(fn (objc.id, objc.SEL, NSPoint, objc.id) callconv(.c) NSPoint);
    const view_point = convertPoint(self_view, objc.sel("convertPoint:fromView:"), window_rect.origin, @as(objc.id, null));
    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const bounds = get_rect(self_view, objc.sel("bounds"));
    const scale = g_renderer.?.scale;
    return .{
        .x = @as(f32, @floatCast(view_point.x)) * scale,
        .y = @as(f32, @floatCast(bounds.size.height - view_point.y)) * scale,
    };
}

/// 활성 탭 cursor row 를 NSTextInputClient 용 snapshot 으로 채운다. 실패 시
/// `snap` 은 *부분 생성 상태* 로 남으므로 호출자(`buildImeSnapshot`)가 정리한다.
/// #646 — 검색 입력칸을 IME 가 보는 **document** 로 만든다.
///
/// `NSTextInputClient` 는 client 가 하나의 document 를 들고 있다고 본다. 헤더가 그것을
/// 못박는다 — `selectedRange` 는 *"valid location is from 0 to **the document length**"*,
/// `markedRange` 는 그 document 안의 범위이고, `attributedSubstringForProposedRange:` 는
/// 그 범위를 **실제 글자로 돌려줄 수 있어야** 한다.
///
/// 그래서 **조합 중 글자 (marked text) 가 document 에 들어 있어야 한다.** 헤더의
/// `setMarkedText:` 설명도 같다 — *"the receiver **inserts** string replacing the content
/// specified by replacementRange"*. 조합은 document 밖의 무엇이 아니라 document 안에 끼워진
/// 글자다.
///
/// 이것을 안 지키면 조합 · 확정 같은 단순 흐름은 그럭저럭 되지만 **한자 재변환은 안 된다** —
/// IME 가 `markedRange` 를 받아 그 범위의 글자를 물었는데 document 에 없으면 후보를 띄우지
/// 않는다 (2026-09-16 실기: 터미널에서는 뜨고 검색바에서는 안 떴다).
///
/// 그래서 document 는 **needle 에 preedit 을 caret 자리로 끼운 것**이다:
///
///     needle[0..caret] + preedit + needle[caret..]
///
/// `selected.location` 은 그 preedit 이 시작하는 자리다 (= marked range 의 시작).
/// 되돌리는 사상은 `searchDocToNeedleByte` 가 든다.
///
/// (탭 inline rename 도 같은 자리에서 같은 일을 했다 — `buildRenameImeSnapshot`, #341 로
/// 제거. 다만 그쪽은 preedit 을 document 에 넣지 않아 한자 재변환에 별도 장치가 필요했다.)
fn fillSearchImeSnapshot(allocator: std.mem.Allocator, snap: *ImeSnapshot) !bool {
    if (!searchFocused()) return false;
    const v = searchBarViewNow() orelse return false;
    const tab = g_session.activeTab() orelse return false;
    const r = &g_renderer.?;

    const needle = tab.search.needle.items;
    const caret = @min(tab.search.caret, needle.len);
    const preedit: []const u8 = if (g_preedit_len > 0) g_preedit_buf[0..g_preedit_len] else &.{};

    const scale = r.scale;
    const cw: f32 = @floatFromInt(r.tab_font.cell_width_px);
    const ch: f32 = @floatFromInt(r.tab_font.cell_height_px);
    const field_x = v.field.x * scale;
    const text_y_top = v.field.y * scale + (v.field.h * scale - ch) * 0.5;

    var x = field_x - tab.search.field_scroll_px * scale;
    snap.* = .{};
    try snap.initPositions(allocator, .{ .x = x, .y = text_y_top, .w = cw, .h = ch });

    // 세 조각을 순서대로 넣는다. `selected` 는 preedit 이 시작하는 자리 — 조합이 없으면
    // 그냥 caret 이다.
    const Emit = struct {
        fn run(sn: *ImeSnapshot, alloc: std.mem.Allocator, bytes: []const u8, xp: *f32, top: f32, w: f32, h: f32) !void {
            var it = std.unicode.Utf8Iterator{ .bytes = bytes, .i = 0 };
            while (it.nextCodepoint()) |cp| {
                const advance = @as(f32, @floatFromInt(display_width.codepointWidth(cp))) * w;
                const start = ImeRectPx{ .x = xp.*, .y = top, .w = @max(advance, w), .h = h };
                xp.* += advance;
                try sn.appendCodepoint(alloc, cp, start, .{ .x = xp.*, .y = top, .w = w, .h = h });
            }
        }
    };

    try Emit.run(snap, allocator, needle[0..caret], &x, text_y_top, cw, ch);
    snap.selected = .{ .location = snap.utf16Len(), .length = 0 };
    try Emit.run(snap, allocator, preedit, &x, text_y_top, cw, ch);
    try Emit.run(snap, allocator, needle[caret..], &x, text_y_top, cw, ch);
    return true;
}

/// #646 — document (needle + preedit) 의 byte offset → **needle** 의 byte offset.
///
/// preedit 은 needle 에 없으므로 그 구간은 전부 caret 으로 접힌다. IME 가 marked text 를
/// 덮어쓰라고 주는 범위 (한자 변환이 그렇다) 가 정확히 그 구간이라, 이 사상이 있어야
/// "조합한 글자를 지우고 한자를 넣는다" 가 성립한다.
fn searchDocToNeedleByte(doc_off: usize, caret: usize, preedit_len: usize) usize {
    if (doc_off <= caret) return doc_off;
    if (doc_off <= caret + preedit_len) return caret;
    return doc_off - preedit_len;
}

fn fillImeSnapshot(allocator: std.mem.Allocator, snap: *ImeSnapshot) !bool {
    // #646 — 검색바가 키보드를 가지면 IME 가 보는 문서는 터미널이 아니라 입력칸이다.
    if (fillSearchImeSnapshot(allocator, snap) catch false) return true;

    if (g_renderer == null) return false;
    const tab = g_session.activeTab() orelse return false;
    const r = &g_renderer.?;
    // #483 2단계 ① — 스냅숏은 탭의 것이다. 프레임 밖에서 갱신해도 다음 프레임의
    // `update` 가 이어받는다 (dirty 가 소비된 상태라 증분).
    try tab.render_state.update(allocator, &tab.terminal);
    const vp = tab.render_state.cursor.viewport orelse return false;

    const row_slice = tab.render_state.row_data.slice();
    const all_cells = row_slice.items(.cells);
    if (vp.y >= all_cells.len) return false;
    const cells = all_cells[vp.y].slice();
    const raws = cells.items(.raw);
    const graphemes = cells.items(.grapheme);

    const cw: f32 = @floatFromInt(r.font.cell_width_px);
    const ch: f32 = @floatFromInt(r.font.cell_height_px);
    // #483 5단계 — 활성 pane 의 격자 원점 (pane 하나면 `pad` · `tab_bar_h + pad`).
    const origin = activeGridOriginPx();
    const grid_x: f32 = origin.x;
    const row_y = origin.y + @as(f32, @floatFromInt(vp.y)) * ch;
    const cursor_col: usize = if (vp.wide_tail and vp.x > 0) vp.x - 1 else vp.x;

    var last_text_end: usize = 0;
    for (raws, 0..) |raw, x| {
        if (raw.hasText() and raw.wide != .spacer_tail and raw.wide != .spacer_head and raw.codepoint() != 0) {
            const width: usize = if (raw.wide == .wide) 2 else 1;
            last_text_end = @max(last_text_end, x + width);
        }
    }
    const limit = @min(@max(last_text_end, cursor_col), raws.len);

    snap.* = .{};
    try snap.initPositions(allocator, .{
        .x = grid_x,
        .y = row_y,
        .w = cw,
        .h = ch,
    });

    var selected_set = false;
    var pending_hanja_inserted = false;
    var x: usize = 0;
    while (x < limit) {
        if (!selected_set and cursor_col <= x) {
            snap.selected = .{ .location = snap.utf16Len(), .length = 0 };
            selected_set = true;
            const insert_x = grid_x + @as(f32, @floatFromInt(cursor_col)) * cw;
            _ = try appendPendingHanjaCommitToSnapshot(allocator, snap, insert_x, row_y, cw, ch);
            pending_hanja_inserted = true;
        }

        const raw = raws[x];
        const cell_x = grid_x + @as(f32, @floatFromInt(x)) * cw;
        if (raw.hasText() and raw.wide != .spacer_tail and raw.wide != .spacer_head and raw.codepoint() != 0) {
            const width_cells: usize = if (raw.wide == .wide) 2 else 1;
            const start = ImeRectPx{ .x = cell_x, .y = row_y, .w = @as(f32, @floatFromInt(width_cells)) * cw, .h = ch };
            const end = ImeRectPx{ .x = cell_x + @as(f32, @floatFromInt(width_cells)) * cw, .y = row_y, .w = cw, .h = ch };
            const extras = if (raw.hasGrapheme() and x < graphemes.len) graphemes[x] else &.{};
            try snap.appendCluster(allocator, raw.codepoint(), extras, start, end);
            x += width_cells;
            continue;
        }

        const start = ImeRectPx{ .x = cell_x, .y = row_y, .w = cw, .h = ch };
        const end = ImeRectPx{ .x = cell_x + cw, .y = row_y, .w = cw, .h = ch };
        try snap.appendCodepoint(allocator, ' ', start, end);
        x += 1;
    }

    if (!selected_set) {
        snap.selected = .{ .location = snap.utf16Len(), .length = 0 };
    }
    if (!pending_hanja_inserted) {
        const insert_x = grid_x + @as(f32, @floatFromInt(cursor_col)) * cw;
        _ = try appendPendingHanjaCommitToSnapshot(allocator, snap, insert_x, row_y, cw, ch);
    }
    return true;
}

/// NSTextInputClient 진입점들의 공용 snapshot 빌더. 실패하면 부분 생성물을
/// 정리하고 null.
///
/// `fillImeSnapshot` 과 분리된 채로 둔다 — 이 정리 계약을 한 함수로 합칠 수 없다.
/// `errdefer` 는 `error` 반환에만 걸리고 `return null` 에는 안 걸리므로, 합치면
/// 실패 경로마다 수동 deinit 을 흩뿌려야 하고 하나 빠지면 누수다. (#341 로 rename
/// snapshot 분기가 사라져 호출 대상이 하나뿐이지만, 그게 병합 근거는 아니다.)
fn buildImeSnapshot(allocator: std.mem.Allocator) ?ImeSnapshot {
    var snap = ImeSnapshot{};
    if (fillImeSnapshot(allocator, &snap) catch false) return snap;
    snap.deinit(allocator);
    return null;
}

fn markedRangeStart() usize {
    var snap = buildImeSnapshot(g_rt.gpa) orelse return 0;
    defer snap.deinit(g_rt.gpa);
    return @min(snap.selected.location, snap.utf16Len());
}

fn clearImeMarkedState() void {
    // #763 — 조합 표시가 있었으면 사라지니 그린다. 키 · IME 콜백이 무조건 그리지 않게 된 뒤로는
    // `unmarkText` · 한자 후보 취소 · 빈 확정이 이 자리에서만 화면을 바꾼다.
    if (g_preedit_len > 0 or g_marked_len > 0) requestRender();
    g_marked_len = 0;
    g_marked_selected_range = .{ .location = 0, .length = 0 };
    g_preedit_len = 0;
}

fn replacementByteRange(snap: *const ImeSnapshot, replacement: NSRange) ?struct {
    range: NSRange,
    byte_start: usize,
    byte_end: usize,
} {
    if (replacement.location == NSNotFound) return null;
    const range = snap.clampRange(replacement);
    const byte_start = snap.utf16_to_byte.items[range.location];
    const byte_end = snap.utf16_to_byte.items[range.location + range.length];
    return .{
        .range = range,
        .byte_start = byte_start,
        .byte_end = @max(byte_start, byte_end),
    };
}

fn utf8CodepointCount(bytes: []const u8) usize {
    // #298 — 자체 Utf8Iterator 루프 → std. 입력은 내부 생성 valid UTF-8 이라
    // 실패 경로 없음(만약을 위해 byte 수 fallback — never-fail 계약 유지).
    return std.unicode.utf8CountCodepoints(bytes) catch bytes.len;
}

fn queueBackspaces(tab: anytype, count: usize) void {
    var remaining = count;
    const chunk: [32]u8 = @splat(0x7f);
    while (remaining > 0) {
        const n = @min(remaining, chunk.len);
        tab.queueWrite(chunk[0..n]);
        remaining -= n;
    }
}

/// #242 — 사용자 키 입력을 PTY 로 보내고 viewport 를 맨 아래로 (scroll-on-keystroke).
/// Linux/Windows 의 `session_core.queueInputToActive` 와 동등 — macOS parity
/// (SPEC §0). scroll-on-output(program 출력) / terminal 자동응답 write 와 구분해
/// *사용자 키 입력* 경로에서만 호출한다.
///
/// #763 — viewport 가 실제로 움직였을 때만 그리기를 요청한다 (판정은 세 host 공통의
/// `session_core.scrollToBottomMoved`). 이미 맨 아래면 바뀌는 것이 없고, 에코는 PTY 출력이라
/// 출력 통보가 그린다. 예전에는 `keyDown:` 이 무조건 그리기를 요청해 이 함수는 요청하지 않았다.
fn writeUserInput(tab: anytype, bytes: []const u8) void {
    tab.queueWrite(bytes);
    if (session_core.scrollToBottomMoved(&tab.terminal)) requestRender();
}

/// NSAttributedString 이거나 NSString 인 input → NSString 추출.
fn imeStringFromInput(text: objc.id) objc.id {
    if (text == null) return text;
    const NSAttributedString = objc.getClass("NSAttributedString");
    const isKindOf = objc.objcSend(fn (objc.id, objc.SEL, objc.Class) callconv(.c) bool);
    if (isKindOf(text, objc.sel("isKindOfClass:"), NSAttributedString)) {
        const get_str = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
        return get_str(text, objc.sel("string"));
    }
    return text;
}

/// IME 가 글자 commit 시 호출 (한글 음절 완성, 일본어 conversion 확정 등).
/// PTY 로 write + preedit buffer clear.
fn imeInsertText(_: objc.id, _: objc.SEL, text: objc.id, replacement: NSRange) callconv(.c) void {
    // #763 — 무조건 그리지 않는다. 조합 표시가 사라지면 `clearImeMarkedState` 가, 확정 글자로
    // 화면이 내려가면 `writeUserInput` 이, 검색어가 바뀌면 `searchSpliceText` 가 요청한다. 확정 글자
    // 자체는 에코로 온다.
    const tab = g_session.activeTab() orelse return;
    const str = imeStringFromInput(text);
    if (str == null) {
        clearImeMarkedState();
        clearHanjaState();
        return;
    }
    const get_len = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
    const len = get_len(str, objc.sel("lengthOfBytesUsingEncoding:"), NSUTF8StringEncoding);
    if (len == 0) {
        clearImeMarkedState();
        clearHanjaState();
        return;
    }
    const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
    const cstr = get_utf8(str, objc.sel("UTF8String"));
    const commit = cstr[0..len];

    // #646 — 검색바가 포커스를 가지면 확정 글자는 PTY 가 아니라 검색어로 간다.
    //
    // **여기는 터미널 경로의 backspace 흉내를 쓰지 않는다.** 그 우회책 (`queueBackspaces` ·
    // `storeHanjaPendingCommit` · `g_hanja_reconversion_*`) 이 있는 이유는 터미널에 *범위를
    // 고치는 API 가 없어서* 다 — 끝에 바이트를 붙이거나 backspace 를 보내는 것뿐이다.
    // 검색 입력칸은 진짜 편집 버퍼라 `replacementRange` 를 **그대로 splice** 하면 된다.
    // 그래서 한자 변환도 IME 의 평범한 흐름 그대로 성립한다.
    if (searchFocused()) {
        const tab_s = g_session.activeTab() orelse return;
        const caret_before = @min(tab_s.search.caret, tab_s.search.needle.items.len);
        const preedit_len_before = g_preedit_len;

        // 치환 범위는 **document** (needle + preedit) 좌표다. needle 좌표로 되돌린다.
        var from = caret_before;
        var to = caret_before;
        if (replacement.location != NSNotFound) {
            var dsnap = buildImeSnapshot(g_rt.gpa);
            defer if (dsnap) |*sn| sn.deinit(g_rt.gpa);
            if (dsnap) |*sn| {
                if (replacementByteRange(sn, replacement)) |r| {
                    from = searchDocToNeedleByte(r.byte_start, caret_before, preedit_len_before);
                    to = searchDocToNeedleByte(r.byte_end, caret_before, preedit_len_before);
                }
            }
        }

        clearImeMarkedState();
        clearHanjaState();
        searchSpliceText(from, to, commit);
        return;
    }

    var snap = buildImeSnapshot(g_rt.gpa);
    defer if (snap) |*s| s.deinit(g_rt.gpa);
    const should_reconvert_committed_preedit = g_hanja_preedit_commit_requested and isOnlyHangulSyllables(commit);
    const pending_range_start = if (snap) |*s| @min(s.selected.location, s.utf16Len()) else 0;
    const candidate_delete_count = if (g_hanja_candidate_active) g_hanja_candidate_delete_count else 0;
    clearImeMarkedState();
    if (should_reconvert_committed_preedit) {
        _ = storeHanjaPendingCommit(commit, pending_range_start);
    }
    if (candidate_delete_count > 0) {
        queueBackspaces(tab, candidate_delete_count);
    } else if (snap) |*s| {
        if (replacementByteRange(s, replacement)) |r| {
            // 터미널은 arbitrary range edit API 가 없으므로, IME 가 보통 한자 변환
            // 시 보내는 "cursor 직전 텍스트 치환" 만 안전하게 backspace+insert 로
            // 구현한다. 그 외 range 는 기존 입력 보존을 위해 단순 insert 로 fallback.
            if (r.range.length > 0 and r.range.location + r.range.length == s.selected.location) {
                const delete_count = utf8CodepointCount(s.text.items[r.byte_start..r.byte_end]);
                queueBackspaces(tab, delete_count);
            }
        }
    }
    writeUserInput(tab, commit);
    if (!should_reconvert_committed_preedit) clearHanjaState();
}

/// NSResponder 의 1-arg insertText: (legacy). 일부 IME 가 이걸 호출.
fn imeInsertTextSimple(self_view: objc.id, sel_: objc.SEL, text: objc.id) callconv(.c) void {
    imeInsertText(self_view, sel_, text, .{ .location = NSNotFound, .length = 0 });
}

/// IME 조합 중 텍스트 — preedit buffer 에 저장. PTY 에는 안 보냄. metal
/// renderer 가 cursor 위치 위에 overlay (M6.2).
fn imeSetMarkedText(_: objc.id, _: objc.SEL, text: objc.id, selected_range: NSRange, replacement_range: NSRange) callconv(.c) void {
    // #763 — 조합 표시가 실제로 바뀔 때만 그린다 (아래 `preedit_changed`). 빈 조합은
    // `clearImeMarkedState` 가 맡는다.
    const reconversion_delete_count = g_hanja_reconversion_delete_count;
    clearHanjaReconversionTarget();
    const str = imeStringFromInput(text);
    if (str == null) {
        clearImeMarkedState();
        clearHanjaState();
        return;
    }
    // #646 — **`replacementRange` 를 지킨다.** 헤더가 못박은 계약이다 — *"the receiver
    // inserts string replacing the content specified by replacementRange"*.
    //
    // 한자 재변환이 정확히 이 길로 온다 (2026-09-16 로그로 확인): IME 는 조합을 먼저
    // `insertText` 로 확정한 뒤, **그 글자를 document 범위로 지목해 다시 marked 로 가져간다**
    // (`setMarked … repl=(0,1)`). 이 인자를 무시하면 확정본이 needle 에 남은 채 조합이 겹쳐
    // 보이고, 변환 결과까지 붙어 `한韓` 이 된다.
    //
    // 터미널 쪽은 이 인자를 못 쓴다 — 범위를 되돌릴 API 가 없어 `g_hanja_candidate_*` 로
    // 삭제 개수를 세는 우회책을 쓴다. 검색 입력칸은 진짜 버퍼라 그냥 지우면 된다.
    if (searchFocused() and isReplacingRange(replacement_range)) {
        if (g_session.activeTab()) |tab_m| {
            const caret_now = @min(tab_m.search.caret, tab_m.search.needle.items.len);
            const pre_now = g_preedit_len;
            var msnap = buildImeSnapshot(g_rt.gpa);
            defer if (msnap) |*sn| sn.deinit(g_rt.gpa);
            if (msnap) |*sn| {
                if (replacementByteRange(sn, replacement_range)) |rr| {
                    const from = searchDocToNeedleByte(rr.byte_start, caret_now, pre_now);
                    const to = searchDocToNeedleByte(rr.byte_end, caret_now, pre_now);
                    searchSpliceText(from, to, &.{});
                }
            }
        }
    }

    const get_length = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) usize);
    g_marked_len = get_length(str, objc.sel("length"));
    g_marked_selected_range = selected_range;

    const get_len = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
    const len = get_len(str, objc.sel("lengthOfBytesUsingEncoding:"), NSUTF8StringEncoding);
    if (len == 0) {
        clearImeMarkedState();
        clearHanjaState();
        return;
    }
    const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
    const cstr = get_utf8(str, objc.sel("UTF8String"));
    const copy_len = @min(len, g_preedit_buf.len);
    const preedit_changed = copy_len != g_preedit_len or !std.mem.eql(u8, g_preedit_buf[0..copy_len], cstr[0..copy_len]);
    @memcpy(g_preedit_buf[0..copy_len], cstr[0..copy_len]);
    g_preedit_len = copy_len;
    // #242 — preedit(조합 중)도 사용자 입력 → 맨 아래로(scroll-on-keystroke).
    // composition 은 cursor(맨 아래 live line)에 inline 표시되므로, 스크롤백 올린
    // 상태에서 조합 시작 시 안 내려가면 자기 조합이 안 보임. commit 은
    // imeInsertText 가 scroll.
    //
    // #646 — 검색 중에는 조합이 터미널이 아니라 검색바 안에 보이므로 스크롤할 이유가
    // 없다. 오히려 검색 결과를 보려고 올려 둔 화면을 맨 아래로 끌어내린다.
    const moved = !searchFocused() and g_session.scrollActiveToBottom();
    // 한자 후보가 열리면 셀 위의 조합 표시를 숨긴다 (`renderFrameTick` 의 `cell_preedit`).
    if (preedit_changed or moved or isReplacingRange(replacement_range)) requestRender();
    if (isReplacingRange(replacement_range)) {
        g_hanja_candidate_active = true;
        g_hanja_candidate_range = replacement_range;
        g_hanja_candidate_delete_count = if (reconversion_delete_count > 0)
            reconversion_delete_count
        else
            replacement_range.length;

        // #646 — 후보 panel 은 우리 drop-down 보다 낮은 level 이라 **가려진다.** 터미널
        // 경로는 이벤트를 두 번 먹이면서 두 번째 패스의 `firstRect` 에서 낮추는데
        // (`g_hanja_reconversion_active`), 검색 경로는 IME 가 한 번에 끝내 그 시점이 없다.
        // 후보 세션이 열리는 **바로 이 자리**에서 낮춘다 — 복구는 `clearHanjaCandidateTarget`
        // 이 이미 맡고 있어 짝이 맞는다.
        if (searchFocused()) lowerWindowForImePanel();
    }
}

fn imeUnmarkText(_: objc.id, _: objc.SEL) callconv(.c) void {
    if (g_hanja_candidate_active) {
        cancelHanjaState();
        return;
    }
    clearImeMarkedState();
    clearHanjaState();
}

fn imeHasMarkedText(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return g_marked_len > 0;
}

fn imeMarkedRange(_: objc.id, _: objc.SEL) callconv(.c) NSRange {
    if (g_marked_len > 0 and g_hanja_candidate_active) {
        return .{ .location = g_hanja_candidate_range.location, .length = g_marked_len };
    }
    if (g_marked_len > 0) return .{ .location = markedRangeStart(), .length = g_marked_len };
    return .{ .location = NSNotFound, .length = 0 };
}

fn imeSelectedRange(_: objc.id, _: objc.SEL) callconv(.c) NSRange {
    var snap = buildImeSnapshot(g_rt.gpa) orelse return .{ .location = 0, .length = 0 };
    defer snap.deinit(g_rt.gpa);
    const base = @min(snap.selected.location, snap.utf16Len());
    if (g_marked_len == 0 and g_hanja_reconversion_active) {
        return snap.clampRange(g_hanja_reconversion_range);
    }
    if (g_marked_len == 0) return .{ .location = base, .length = snap.selected.length };

    const marked_sel_loc = if (g_marked_selected_range.location == NSNotFound)
        g_marked_len
    else
        @min(g_marked_selected_range.location, g_marked_len);
    const remaining = g_marked_len - marked_sel_loc;
    const marked_sel_len = @min(g_marked_selected_range.length, remaining);
    if (g_hanja_candidate_active) {
        const range = snap.clampRange(g_hanja_candidate_range);
        return .{ .location = range.location + marked_sel_loc, .length = marked_sel_len };
    }
    return .{ .location = base + marked_sel_loc, .length = marked_sel_len };
}

fn imeValidAttributes(_: objc.id, _: objc.SEL) callconv(.c) objc.id {
    const NSArray = objc.getClass("NSArray");
    const array = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    return array(NSArray, objc.sel("array"));
}

fn imeAttrSubstring(_: objc.id, _: objc.SEL, proposed: NSRange, actual: ?*NSRange) callconv(.c) objc.id {
    var snap = buildImeSnapshot(g_rt.gpa) orelse {
        if (actual) |a| a.* = .{ .location = NSNotFound, .length = 0 };
        return null;
    };
    defer snap.deinit(g_rt.gpa);

    const range = snap.clampRange(proposed);
    if (actual) |a| a.* = range;
    const byte_start = snap.utf16_to_byte.items[range.location];
    const byte_end = snap.utf16_to_byte.items[range.location + range.length];
    return nsAttributedStringFromUtf8(snap.text.items[byte_start..@max(byte_start, byte_end)]);
}

fn imeCharIndex(self_view: objc.id, _: objc.SEL, point: NSPoint) callconv(.c) usize {
    var snap = buildImeSnapshot(g_rt.gpa) orelse return NSNotFound;
    defer snap.deinit(g_rt.gpa);
    const local = screenPointToLocalTopDownPx(self_view, point) orelse return NSNotFound;
    const len = snap.utf16Len();
    if (snap.positions.items.len == 0) return NSNotFound;
    if (len == 0) {
        const p = snap.positions.items[0];
        return if (local.y >= p.y and local.y <= p.y + p.h) 0 else NSNotFound;
    }

    var row_match: ?usize = null;
    for (0..len) |i| {
        const p = snap.positions.items[i];
        const next = snap.positions.items[i + 1];
        if (local.y < p.y or local.y > p.y + p.h) continue;
        row_match = i + 1;
        const mid = (p.x + next.x) * 0.5;
        if (local.x < mid) return i;
    }
    return row_match orelse NSNotFound;
}

fn imeFirstRect(self_view: objc.id, _: objc.SEL, proposed: NSRange, actual: ?*NSRange) callconv(.c) CGRect {
    // #646 — 검색 중에도 여기를 그대로 탄다. 스냅숏이 이미 **입력칸**을 가리키므로
    // (`fillSearchImeSnapshot`) 자리가 저절로 검색바 caret 이 된다 — 특수 분기를 두면
    // 그 하나만 맞고 나머지 표면 (`markedRange` 등) 은 어긋난 채로 남는다.
    var snap = buildImeSnapshot(g_rt.gpa) orelse {
        if (actual) |a| a.* = .{ .location = NSNotFound, .length = 0 };
        return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    };
    defer snap.deinit(g_rt.gpa);

    const range = snap.clampRange(proposed);
    if (actual) |a| a.* = range;
    const idx = @min(range.location, snap.positions.items.len - 1);
    if (g_hanja_reconversion_active or g_hanja_candidate_active) lowerWindowForImePanel();
    return localTopDownPxToScreenRect(self_view, snap.positions.items[idx]);
}

/// IME 가 모르는 special key (Return, Backspace, Tab, 화살표 등) 을
/// interpretKeyEvents 가 selector 형태로 보냄. escape sequence 매핑.
fn imeDoCommand(_: objc.id, _: objc.SEL, cmd_sel: objc.SEL) callconv(.c) void {
    // #763 — 무조건 그리지 않는다. 아래 길은 모두 `sendEncodedKeyMac` · `writeUserInput` 을 지나고
    // 그 둘이 화면이 바뀔 때만 요청한다. 한자 후보 취소는 `clearImeMarkedState` 가 맡는다.
    const tab = g_session.activeTab() orelse return;

    if (g_hanja_candidate_active and cmd_sel == objc.sel("cancelOperation:")) {
        cancelHanjaState();
        return;
    }

    // #658 — selector 가 지금 키에서 왔으면 그 키 이벤트를 인코더로 보낸다. 그래야
    // `Shift+Tab` · `Shift+Enter` · `Shift+Esc` 가 kitty · modifyOtherKeys 를 따른다.
    // legacy 값은 아래 표와 같다 (`key_encode` 의 #653 테스트).
    //
    // 키가 맞는지 보는 이유 — 같은 selector 가 다른 키에서도 온다. `⌘.` 는
    // `cancelOperation:` 을 만들지만 Esc 키가 아니다. 그런 경우와 이벤트가 없는 경우는
    // 아래 표가 지금처럼 맡는다.
    const event = g_interpreting_key_event;
    if (event != null) {
        const get_keycode = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ushort);
        if (physical_key.fromMacKeyCode(get_keycode(event, objc.sel("keyCode")))) |code| {
            if (commandSelectorIsKey(cmd_sel, code) and sendEncodedKeyMac(tab, event, "", macKeyAction(event))) return;
        }
    }

    const bytes: ?[]const u8 = if (cmd_sel == objc.sel("insertNewline:"))
        "\r"
    else if (cmd_sel == objc.sel("insertTab:"))
        "\t"
    else if (cmd_sel == objc.sel("insertBacktab:"))
        "\x1b[Z"
    else if (cmd_sel == objc.sel("deleteBackward:"))
        "\x7f"
    else if (cmd_sel == objc.sel("deleteForward:"))
        "\x1b[3~"
    else if (cmd_sel == objc.sel("cancelOperation:"))
        "\x1b"
    else if (cmd_sel == objc.sel("moveUp:"))
        "\x1b[A"
    else if (cmd_sel == objc.sel("moveDown:"))
        "\x1b[B"
    else if (cmd_sel == objc.sel("moveLeft:"))
        "\x1b[D"
    else if (cmd_sel == objc.sel("moveRight:"))
        "\x1b[C"
        // Home/End 키 (preedit 활성 → IME finalize 후 nav selector 로 dispatch).
        // Document/Line/Paragraph 셋 다 매핑 — 사용자 키보드 / 키바인딩에 따라 다른
        // selector 가 dispatch 될 수 있음.
    else if (cmd_sel == objc.sel("moveToBeginningOfDocument:"))
        "\x1b[H"
    else if (cmd_sel == objc.sel("moveToEndOfDocument:"))
        "\x1b[F"
    else if (cmd_sel == objc.sel("moveToBeginningOfLine:"))
        "\x1b[H"
    else if (cmd_sel == objc.sel("moveToEndOfLine:"))
        "\x1b[F"
    else if (cmd_sel == objc.sel("moveToBeginningOfParagraph:"))
        "\x1b[H"
    else if (cmd_sel == objc.sel("moveToEndOfParagraph:"))
        "\x1b[F"
    else
        null;
    if (bytes) |b| {
        writeUserInput(tab, b);
    }
}

/// #658 — `imeDoCommand` 가 받은 selector 가 그 물리 키의 것인지. 맞을 때만 이벤트를
/// 인코딩한다. 화살표 · Home · End 는 넣지 않았다 — 조합 중이면 `keyDown:` 이 확정 뒤 직접
/// 인코딩하고, 아니면 `interpretKeyEvents:` 앞에서 이미 인코더로 나가서 여기 오지 않는다.
fn commandSelectorIsKey(cmd_sel: objc.SEL, code: physical_key.PhysicalCode) bool {
    if (cmd_sel == objc.sel("insertNewline:")) return code == .enter or code == .numpad_enter;
    if (cmd_sel == objc.sel("insertTab:") or cmd_sel == objc.sel("insertBacktab:")) return code == .tab;
    if (cmd_sel == objc.sel("cancelOperation:")) return code == .escape;
    if (cmd_sel == objc.sel("deleteBackward:")) return code == .backspace;
    if (cmd_sel == objc.sel("deleteForward:")) return code == .delete;
    return false;
}

/// 모니터 / DPI / dock auto-hide / 해상도 변경 시 호출. NSApplicationDidChange
/// ScreenParameters / NSWindowDidChangeScreen / NSWindowDidChangeBackingProperties
/// notification 모두 같은 handler. 윈도우 frame 재계산 + layer / drawable /
/// renderer / Terminal / PTY 의 cols/rows 재동기화.
fn tildazScreenChanged(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    // notification 자체에는 refresh 정보가 없다. 창에 귀속된 CADisplayLink가 새
    // screen을 반영한 다음 callback에서 timing을 읽는다 (#570).
    g_display_timing_pending = true;
    syncGeometryAfterScreenChange();
}

fn syncGeometryAfterScreenChange() void {
    requestRender(); // #255 Phase2 — 리사이즈/모니터 변경 → 렌더.
    if (g_renderer == null) return;
    const tab = g_session.activeTab() orelse return;

    // #859 — 모니터가 모두 빠지면 창이 어느 화면에도 없어 배율이 0 으로 올 수 있다. 그 값으로
    // 글꼴을 다시 만들면 0 으로 나눈다. 화면이 돌아오면 같은 알림이 다시 오니 그때 맞춘다.
    const scale_pt = windowBackingScale() orelse {
        log.appendLine("geom", "screen changed but the window has no screen — geometry sync deferred until one returns (#859)", .{});
        return;
    };

    // 1. 새 visibleFrame 기준으로 윈도우 위치 / 크기 재설정.
    repositionWindow();

    // 2. contentView bounds + backingScaleFactor 다시 읽기 (DPI 변경 시 scale
    //    바뀜). layer.frame / contentsScale 갱신 (그릴 크기는 3 의 `resize`, #732).
    const get_cv = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const content_view = get_cv(g_window, objc.sel("contentView")) orelse return;
    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const cv_bounds = get_rect(content_view, objc.sel("bounds"));
    const set_layer_frame = objc.objcSend(fn (objc.id, objc.SEL, NSRect) callconv(.c) void);
    set_layer_frame(g_metal_layer, objc.sel("setFrame:"), cv_bounds);
    const set_contents_scale = objc.objcSend(fn (objc.id, objc.SEL, f64) callconv(.c) void);
    set_contents_scale(g_metal_layer, objc.sel("setContentsScale:"), scale_pt);
    // #732 — 그릴 크기는 아래 `renderer.resize` 가 정한다 (표시 대상을 그 크기로 다시 만든다).

    // 3. Renderer viewport 갱신 + (#253) scale 이 실제로 바뀌었으면 폰트 cell
    //    재측정 + glyph atlas 재구성 + renderer scale 갱신. 다른 scale(DPI) 모니터로
    //    이동하면 cell/glyph/UI metric 이 init scale 에 고정돼 글자·탭바가 배율만큼
    //    틀어지므로 여기서 보정 (세 platform 공통 `rebuildFonts`).
    //    같은 scale 이동은 viewport 만 바꾸면 됨(atlas 재생성 낭비 회피).
    const vp_w_px: u32 = @trunc(cv_bounds.size.width * scale_pt);
    const vp_h_px: u32 = @trunc(cv_bounds.size.height * scale_pt);
    if (@as(f32, @floatCast(scale_pt)) != g_renderer.?.scale) {
        g_renderer.?.rebuildFonts(g_font_size.spec(), @floatCast(scale_pt)) catch |err| {
            log.appendLine("geom", "rebuildFonts failed: {s} — skipping cell re-measure", .{@errorName(err)});
        };
    }
    g_renderer.?.resize(vp_w_px, vp_h_px);

    // 4. 새 viewport 에 맞춰 cols/rows 재계산. cell 크기 같으면 viewport 만
    //    변경. ghostty Terminal + PTY 도 같은 cols/rows 로 resize.
    const before_cols = tab.terminal.cols;
    const before_rows = tab.terminal.rows;
    // #483 5단계 — pane 마다 격자가 다르다 (`applyLayouts`, 같은 격자면 건너뜀).
    //
    // #555 — 예전에는 `-size` 측정 인스턴스만 `resizeAll` 로 갈랐다 (#382). 근거가 *"측정
    // 인스턴스에는 창 안 단축키가 없어 분할이 일어나지 않는다"* 였는데 그 전제가 거짓이라
    // (AGENTS.md `# config_N.toml 이 없는 실행에는 …`) 분할된 상태에서 pane 이 분할선을 넘어
    // 그려졌다. pane 하나면 `applyLayouts` 가 `terminalGrid` 와 같은 값을 내므로 (그 등식은
    // `pane_layout.zig` 의 단일 pane 테스트가 단언한다) 갈래를 없애도 측정은 그대로다.
    g_session.applyLayouts(paneAreaMac(), paneMetricsMac());
    if (tab.terminal.cols != before_cols or tab.terminal.rows != before_rows) {
        log.appendLine("geom", "screen changed: vp={d}x{d}px scale={d:.2} cols={d} rows={d}", .{
            vp_w_px, vp_h_px, scale_pt, tab.terminal.cols, tab.terminal.rows,
        });
    }
}

/// NSEvent 위치 → 윈도우 좌상단 기준 pixel 좌표 (top-down). 탭바 / cell hit
/// test 에서 공용. 윈도우 밖이면 그대로 반환 (호출처가 음수 / 초과 처리).
fn eventToWindowPx(self_view: objc.id, event: objc.id) struct { x: f32, y: f32 } {
    const get_loc = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSPoint);
    const win_loc = get_loc(event, objc.sel("locationInWindow"));
    const convertPoint = objc.objcSend(fn (objc.id, objc.SEL, NSPoint, objc.id) callconv(.c) NSPoint);
    const view_loc = convertPoint(self_view, objc.sel("convertPoint:fromView:"), win_loc, @as(objc.id, null));

    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const cv_bounds = get_rect(self_view, objc.sel("bounds"));
    const view_h_pt = cv_bounds.size.height;
    const scale = if (g_renderer) |*r| r.scale else 1.0;

    return .{
        .x = @as(f32, @floatCast(view_loc.x)) * scale,
        .y = @as(f32, @floatCast(view_h_pt - view_loc.y)) * scale,
    };
}

/// NSEvent 의 window 좌표 (Y-up) → terminal grid cell 좌표.
/// `null` = window 밖 또는 padding 영역.
fn eventToCell(self_view: objc.id, event: objc.id) ?terminal_interaction.Cell {
    const px = eventToWindowPx(self_view, event);
    return cellFromPx(px.x, px.y);
}

/// `eventToCell` 의 본체 — 좌표만 받는다. **키 이벤트에는 마우스 좌표가 없어서** 링크 판정이
/// 마지막 포인터 위치 (`g_link_pointer_*`) 로 같은 계산을 해야 한다 (#647).
fn cellFromPx(px_x: f32, px_y: f32) ?terminal_interaction.Cell {
    if (g_renderer == null) return null;
    const tab = g_session.activeTab() orelse return null;

    const cell_w_px = g_renderer.?.font.cell_width_px;
    const cell_h_px = g_renderer.?.font.cell_height_px;
    // #483 5단계 — 활성 pane 의 격자 원점 (pane 하나면 `pad` · `tab_bar_h + pad`).
    const origin = activeGridOriginPx();

    // 격자 원점 앞 (padding · 탭바) 은 cell 이 아니다 (탭바 클릭은 별도 dispatch).
    if (px_x < origin.x or px_y < origin.y) return null;
    const x_in: f32 = px_x - origin.x;
    const y_in: f32 = px_y - origin.y;

    const col_f = x_in / @as(f32, @floatFromInt(cell_w_px));
    const row_f = y_in / @as(f32, @floatFromInt(cell_h_px));
    if (col_f < 0 or row_f < 0) return null;

    const cols = tab.terminal.cols;
    const rows = tab.terminal.rows;
    const col: u16 = @intCast(@min(@as(u32, @trunc(col_f)), @as(u32, cols) - 1));
    const row: u16 = @intCast(@min(@as(u32, @trunc(row_f)), @as(u32, rows) - 1));
    return .{ .col = col, .row = row };
}

/// #245 — drag px → (clamp 된 선택 cell, 경계 방향). `eventToCell`(클릭용, 위/왼쪽
/// 경계 null)과 달리 경계 밖이어도 가장자리로 clamp + 위/아래 경계 dir 반환. event
/// 없이 px 만 받아 mouseDragged 와 렌더-타이머 tick 둘 다 호출.
fn cellAndDirFromPx(x: f32, y: f32) ?struct { cell: terminal_interaction.Cell, dir: i8 } {
    if (g_renderer == null) return null;
    const tab = g_session.activeTab() orelse return null;
    const cell_w_px = g_renderer.?.font.cell_width_px;
    const cell_h_px = g_renderer.?.font.cell_height_px;
    // #483 5단계 — 활성 pane 의 격자 원점.
    const origin = activeGridOriginPx();
    const col_i: i32 = @floor((x - origin.x) / @as(f32, @floatFromInt(cell_w_px)));
    const row_i: i32 = @floor((y - origin.y) / @as(f32, @floatFromInt(cell_h_px)));
    return .{
        .cell = terminal_interaction.clampCell(col_i, row_i, tab.terminal.cols, tab.terminal.rows),
        .dir = terminal_interaction.edgeScrollDir(row_i, tab.terminal.rows),
    };
}

/// #502 — mouse reporting 의 macOS 기하. 계산은 cross-platform
/// `terminal_interaction.reportEvent` 한 곳 (세 host 공용) 이고 여기서는 macOS 의
/// 값만 채운다.
fn reportGeometryMac() ?terminal_interaction.ReportGeometry {
    if (g_renderer == null) return null;
    const tab = g_session.activeTab() orelse return null;
    // #483 5단계 — 격자 원점은 활성 pane 의 것.
    const pr = activePaneRectMac() orelse return null;
    return .{
        .cell_w = @intCast(g_renderer.?.font.cell_width_px),
        .cell_h = @intCast(g_renderer.?.font.cell_height_px),
        .cols = @intCast(tab.terminal.cols),
        .rows = @intCast(tab.terminal.rows),
        .grid_x = pr.grid_x,
        .grid_y = pr.grid_y,
    };
}

/// NSEvent 의 modifier → 인코더 `Cb` modifier. Command 는 프로토콜에 자리가 없어
/// 싣지 않는다 (xterm 의 shift / meta / ctrl 3 비트만 존재).
// ── #647 링크 (Ctrl · ⌘ + 클릭으로 브라우저 열기) ────────────────────────────

/// 지금 가리키는 링크. **창 하나에 하나** — 포인터가 하나라서 pane 이 여럿이어도 한 곳이다.
/// Windows `App.link_hover` · Linux `Client.link_hover` 와 같은 것이다.
var g_link_hover: link.Hover = .{};

/// 마지막으로 본 포인터 위치 (물리 px). **키 이벤트에는 마우스 좌표가 없어서** `⌘` 를 눌렀을
/// 때 "지금 포인터가 링크 위인가" 를 이 값으로 판정한다 (2026-09-11 사용자 제안).
var g_link_pointer_x: f32 = 0;
var g_link_pointer_y: f32 = 0;
var g_link_pointer_valid: bool = false;

/// 지금 `⌘` 가 눌려 있는가. `NSEvent` 의 클래스 메서드라 **이벤트 없이도** 읽을 수 있다 —
/// 키 이벤트 · 마우스 이벤트 어디서든 같은 값이다.
fn linkModsNowMac() bool {
    const NSEvent = objc.getClass("NSEvent");
    const get_flags = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) c_ulong);
    return (get_flags(NSEvent, objc.sel("modifierFlags")) & (1 << 20)) != 0;
}

/// 포인터 아래에 맞는 커서를 **즉시** 지정한다.
///
/// **`addCursorRect:cursor:` 로는 안 된다** — AppKit 은 마우스가 그 사각형에 *들어올 때* 커서를
/// 바꾸는데, hover 중에는 포인터가 이미 그 자리에 있어서 rect 를 다시 만들어도 (그래서
/// `invalidateCursorRects` 를 불러도) 진입 이벤트가 없다. 2026-09-11 실기에서 밑줄은 뜨는데
/// 손 커서만 안 나온 원인이 이것이었다.
///
/// 그래서 링크 위에서는 `NSCursor.set` 으로 직접 지정하고, 벗어나면 셀 영역의 기본값
/// (I-beam) 으로 되돌린다. 셀 밖 (탭바 · padding · 스크롤바) 은 건드리지 않는다 — 그쪽은
/// `tildazResetCursorRects` 의 rect 가 이미 맞게 잡아 준다.
fn applyLinkCursorMac() void {
    const NSCursor = objc.getClass("NSCursor");
    const get = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const set = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);

    if (g_link_hover.hit != null) {
        if (get(NSCursor, objc.sel("pointingHandCursor"))) |hand| set(hand, objc.sel("set"));
        return;
    }
    // 링크를 벗어났다 — 셀 위면 I-beam 으로 되돌린다.
    if (!g_link_pointer_valid) return;
    if (cellFromPx(g_link_pointer_x, g_link_pointer_y) == null) return;
    if (get(NSCursor, objc.sel("IBeamCursor"))) |ibeam| set(ibeam, objc.sel("set"));
}

/// 마지막 포인터 위치로 링크 판정을 다시 한다. `⌘` 를 누르거나 뗀 순간에 부른다 — 그때
/// 마우스는 가만히 있으므로 motion 이 오지 않는다.
fn refreshLinkHoverMac() void {
    if (!g_link_pointer_valid) return;
    const tab = g_session.activeTab() orelse return;
    const cell = cellFromPx(g_link_pointer_x, g_link_pointer_y);
    const probe: link.Hover.Probe = .{
        .cell = if (cell) |c| .{ .x = c.col, .y = c.row } else null,
        .active = linkActiveNowMac(),
        .pane = @intFromPtr(tab),
    };
    if (!g_link_hover.needsUpdate(probe)) return;

    const allocator = g_rt.gpa;
    tab.render_state.update(allocator, &tab.terminal) catch return;
    const changed = g_link_hover.update(allocator, &tab.render_state, probe) catch return;
    if (changed) requestRender();
    // 커서는 **바뀌지 않았어도 매번** 지정한다 — AppKit 이 cursor rect 평가로 I-beam 을
    // 되돌릴 수 있어서, 한 번만 set 하면 다음 motion 에 사라진다.
    applyLinkCursorMac();
}

/// 지금 이 클릭이 링크로 갈 수 있는가 — 앱이 마우스를 잡지 않았거나 `⌘` 가 눌렸을 때.
///
/// 앱이 mouse tracking 을 켠 동안 (vim · htop) 클릭은 앱 것이라, 그때 밑줄을 보여 주면
/// "보이는데 안 열리는" 어긋남이 된다. kitty 의 `ungrabbed` 조건과 같다 (#647).
fn linkActiveNowMac() bool {
    const tab = g_session.activeTab() orelse return false;
    if (terminal_interaction.reportTracking(&tab.terminal) == .none) return true;
    return linkModsNowMac();
}

/// 포인터가 있는 셀과 "지금 링크로 갈 수 있는가".
fn linkProbeMac(self_view: objc.id, event: objc.id) link.Hover.Probe {
    const cell = eventToCell(self_view, event);
    return .{
        .cell = if (cell) |c| .{ .x = c.col, .y = c.row } else null,
        .active = linkActiveNowMac(),
        // 활성 탭(pane)을 가리키는 값이면 된다 — 포인터가 곧 그 pane 의 화면을 본다.
        .pane = if (g_session.activeTab()) |t| @intFromPtr(t) else 0,
    };
}

/// 포인터 · 수식키가 바뀌었을 때 판정을 갱신한다.
///
/// **`render_state.update` 를 여기서 부른다.** `link.hitTest` 가 `RenderState.Row.pin` 을
/// 역참조하는데 그 pin 은 마지막 `update` 이후 터미널이 바뀌지 않았을 때만 유효해서, 이벤트
/// 시점에 스냅숏을 맞춰 두고 판정해야 한다. 프레임 밖 갱신이 안전한 근거는 `fillImeSnapshot`
/// 과 같다 — *"다음 프레임의 `update` 가 이어받는다 (dirty 가 소비된 상태라 증분)"*.
fn updateLinkHoverMac(self_view: objc.id, event: objc.id) void {
    const tab = g_session.activeTab() orelse return;

    // 키 이벤트가 나중에 같은 자리를 다시 판정할 수 있게 좌표를 기억한다.
    if (event != null) {
        const px = eventToWindowPx(self_view, event);
        g_link_pointer_x = px.x;
        g_link_pointer_y = px.y;
        g_link_pointer_valid = true;
    }

    const probe = linkProbeMac(self_view, event);
    // **커서는 판정이 그대로여도 매번 다시 지정한다.** 같은 셀 안에서 마우스가 움직이면
    // `needsUpdate` 가 false 라 아래에서 빠져나가는데, 그 사이 AppKit 이 cursor rect 평가로
    // I-beam 을 되돌린다 — 2026-09-11 실기에서 손 커서가 셀 경계를 넘을 때만 한 순간
    // 떴다 사라진 원인이 이것이었다.
    if (!g_link_hover.needsUpdate(probe)) {
        applyLinkCursorMac();
        return;
    }

    const allocator = g_rt.gpa;
    tab.render_state.update(allocator, &tab.terminal) catch return;
    const changed = g_link_hover.update(allocator, &tab.render_state, probe) catch return;
    if (changed) {
        requestRender();
        applyLinkCursorMac();
    }
}

/// 포인터 아래 링크의 URL. 없으면 `null`. 판정을 먼저 갱신하므로 포인터를 움직이지 않고
/// 누른 경우에도 맞는다.
///
/// 반환이 `null` 이 아니면 **밑줄이 그려져 있다는 뜻** 이기도 하다 (`Hover.urlAt` 주석) —
/// 그래서 이것만 보면 "보이는 것과 되는 것" 이 저절로 맞는다.
fn linkUrlMac(self_view: objc.id, event: objc.id) ?[]const u8 {
    updateLinkHoverMac(self_view, event);
    const cell = eventToCell(self_view, event) orelse return null;
    return g_link_hover.urlAt(.{ .x = cell.col, .y = cell.row });
}

fn eventMouseMods(event: objc.id) mouse_report.Mods {
    if (event == null) return .{};
    const get_flags = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_ulong);
    const flags = get_flags(event, objc.sel("modifierFlags"));
    return .{
        .shift = (flags & (1 << 17)) != 0,
        .ctrl = (flags & (1 << 18)) != 0,
        .alt = (flags & (1 << 19)) != 0,
    };
}

/// 셀 영역 pointer 이벤트를 앱에 보낼지 결정하고, 보낼 것이면 PTY 로 보낸다.
/// 반환값 = **우리 기존 동작을 계속해야 하는지** (Windows `routeMouseToApp` 동등).
fn routeMouseMac(
    action: mouse_report.Action,
    button: ?mouse_report.Button,
    x: f32,
    y: f32,
    mods: mouse_report.Mods,
    any_button: bool,
) bool {
    const tab = g_session.activeTab() orelse return true;
    const geom = reportGeometryMac() orelse return true;
    const ev = terminal_interaction.reportEvent(
        action,
        button,
        mods,
        @intFromFloat(x),
        @intFromFloat(y),
        geom,
        any_button,
    );
    var buf: [mouse_report.max_len]u8 = undefined;
    return switch (terminal_interaction.routeMouse(&buf, &tab.terminal, &tab.interaction, ev)) {
        .local => true,
        .swallow => false,
        .report => |bytes| blk: {
            tab.queueWrite(bytes);
            break :blk false;
        },
    };
}

/// #502 — 휠 notch 누적. 연속 delta (트랙패드) 와 tick (마우스 휠) 은 단위가 달라
/// 따로 모은다. 나머지를 보존해야 작은 delta 가 버려지지도 부풀려지지도 않는다
/// (command menu 의 wheel 처리 · Linux `report_wheel_accum` 과 같은 패턴).
var g_report_wheel_accum_pt: f64 = 0;
var g_report_wheel_accum_tick: f64 = 0;

/// 이벤트 하나가 만드는 notch 수. 남는 값은 다음 이벤트로 넘긴다.
///
/// **`hasPreciseScrollingDeltas` 로 갈라야 한다.** 트랙패드는 `scrollingDeltaY` 가
/// **논리 pt** 로, 마우스 휠은 **tick 수** 로 온다 (실측: `line` 1 notch → 1.0 ·
/// `pixel` 10 → 10.0). 구분 없이 한 배율을 곱하면 한쪽이 반드시 어긋난다 — 이전 판은
/// 둘 다 `* 2.0` + `ceil` 이라 **마우스 휠 한 칸이 2 notch**, **트랙패드 한 번
/// 훑기가 수십 notch** 였다 (#502 macOS 실기에서 66~86 개).
fn wheelNotches(delta_y: f64, precise: bool, cell_h_pt: f64) i64 {
    if (precise) {
        // 트랙패드 — cell 높이만큼 손가락이 움직이면 한 줄. pt 단위로 비교해야
        // HiDPI 에서도 같은 손놀림이 같은 줄 수가 된다 (delta 는 논리 pt).
        g_report_wheel_accum_pt += delta_y;
        const n = @trunc(g_report_wheel_accum_pt / cell_h_pt);
        g_report_wheel_accum_pt -= n * cell_h_pt;
        return @intFromFloat(n);
    }
    // 마우스 휠 — macOS 는 non-precision 이벤트의 크기도 스크롤 속도에 따라 줄여서,
    // 아주 느리게 한 칸 돌리면 `0.1` 처럼 온다. 최소 한 tick 으로 올려 **한 칸이
    // 반드시 한 notch** 가 되게 한다 (ghostty `Surface.zig` 의 macOS 특례와 같은 이유).
    const ticks = if (delta_y > 0) @max(delta_y, 1.0) else @min(delta_y, -1.0);
    g_report_wheel_accum_tick += ticks;
    const n = @trunc(g_report_wheel_accum_tick);
    g_report_wheel_accum_tick -= n;
    return @intFromFloat(n);
}

/// 휠을 앱이 가져가야 하면 보내고 true. false 면 기존 scrollback 스크롤.
///
/// notch 는 `wheelNotches` 가 장치 단위에 맞춰 센다. **아래 scrollback 경로의
/// multiplier 2 와는 다르다** — 그 값은 우리 화면을 굴리는 체감용이고, 앱에게는
/// `1 notch = 보고 1 건` 으로 보내야 Linux · Windows 와 같아진다 (SPEC §3).
fn routeWheelMac(delta_y: f64, precise: bool, x: f32, y: f32, mods: mouse_report.Mods) bool {
    const tab = g_session.activeTab() orelse return false;
    if (delta_y == 0) return false;

    const tracking = terminal_interaction.reportTracking(&tab.terminal);
    const alt_scroll = tracking == .none and
        tab.terminal.screens.active_key == .alternate and
        tab.terminal.modes.get(.mouse_alternate_scroll);
    if (tracking == .none and !alt_scroll) return false;

    // Shift bypass — Shift+휠은 우리 scrollback 스크롤로 남긴다.
    if (mods.shift and terminal_interaction.reportShiftCapture(&tab.terminal) != .app) return false;

    // 앱 것으로 판정된 뒤라 여기서 false 를 주면 우리 스크롤로 새어 나간다 —
    // 아래 `reportGeometryMac() orelse return true` 와 같은 방향으로 소비한다.
    if (g_renderer == null) return true;
    const cell_h_pt: f64 = @as(f64, @floatFromInt(g_renderer.?.font.cell_height_px)) /
        @as(f64, g_renderer.?.scale);
    const steps = wheelNotches(delta_y, precise, cell_h_pt);
    // 앱 것이지만 아직 한 notch 가 안 찼다 — 소비하고 우리 스크롤도 하지 않는다.
    if (steps == 0) return true;
    const n: usize = @intCast(@abs(steps));
    const up = steps > 0;

    if (alt_scroll) {
        // xterm 은 notch 당 3 줄을 보낸다 (SPEC §3 · Linux `routeWheelLinux` 와 동일).
        const key = mouse_report.alternateScrollKey(up, tab.terminal.modes.get(.cursor_keys));
        var i: usize = 0;
        while (i < n * 3) : (i += 1) tab.queueWrite(key);
        return true;
    }

    const geom = reportGeometryMac() orelse return true;
    var buf: [mouse_report.max_len]u8 = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ev = terminal_interaction.reportEvent(
            .press,
            if (up) .wheel_up else .wheel_down,
            mods,
            @intFromFloat(x),
            @intFromFloat(y),
            geom,
            false,
        );
        switch (terminal_interaction.routeMouse(&buf, &tab.terminal, &tab.interaction, ev)) {
            .report => |bytes| tab.queueWrite(bytes),
            .local, .swallow => {},
        }
    }
    return true;
}

/// #502 — 가운데 버튼 (`otherMouseDown:` / `otherMouseDragged:` / `otherMouseUp:`).
/// chrome 에 역할이 없어 reporting 전용이다. `buttonNumber` 2 = 가운데, 그 밖
/// (뒤로/앞으로 등) 은 무시.
///
/// Cocoa 는 버튼별로 다른 selector 를 보낸다 — 가운데 드래그는 `mouseDragged:` 가
/// 아니라 **`otherMouseDragged:`** 로만 온다. 그래서 이것을 등록하지 않으면 A9 /
/// M2 의 `Cb 33` (1 + 32) 이 아예 나오지 않는다. 오른쪽 (`rightMouseDragged:`) 을
/// 등록하지 않는 것은 *의도*지만 (우클릭은 motion 도 보내지 않는다 — M1) 가운데는
/// 보내야 한다.
fn tildazOtherMouseDown(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    otherMouseReport(self_view, event, .press);
}

fn tildazOtherMouseDragged(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    otherMouseReport(self_view, event, .motion);
}

fn tildazOtherMouseUp(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    otherMouseReport(self_view, event, .release);
}

fn otherMouseReport(self_view: objc.id, event: objc.id, action: mouse_report.Action) void {
    if (event == null) return;
    const get_button = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    if (get_button(event, objc.sel("buttonNumber")) != 2) return;
    const xy = eventToWindowPx(self_view, event);
    requestRender();
    // `any_button_pressed` — motion 도 **버튼이 눌린 상태**다 (드래그 중에만 온다).
    // 이 값이 false 면 인코더가 viewport 밖 motion 을 버려서 (창 밖으로 끌고 나간
    // 드래그를 앱이 못 본다) `.release` 만 false 여야 한다.
    _ = routeMouseMac(action, .middle, xy.x, xy.y, eventMouseMods(event), action != .release);
}

/// #245 — drag-select auto-scroll tick (mac, renderFrameTick 에서 매 frame 호출).
/// 포인터가 grid 경계 밖(dir!=0)이고 선택 활성이면 40ms 마다 viewport 한 step
/// 스크롤 + 마지막 drag px(clamp cell)로 selection.update → 멈춰 있어도 연속.
/// 이번 frame 에 스크롤했으면 true 반환(force render).
fn maybeAutoScrollSelectionMac() bool {
    if (g_sel_autoscroll_dir == 0) return false;
    const tab = g_session.activeTab() orelse {
        g_sel_autoscroll_dir = 0;
        return false;
    };
    if (!tab.interaction.selection.active) {
        g_sel_autoscroll_dir = 0;
        return false;
    }
    const now = g_rt.nowMs();
    if (now < g_sel_autoscroll_next_ms) return false;
    const step: isize = 3;
    tab.terminal.scrollViewport(.{ .delta = if (g_sel_autoscroll_dir < 0) -step else step });
    if (cellAndDirFromPx(g_last_drag_x, g_last_drag_y)) |sc| {
        tab.interaction.selection.update(tab.terminal.screens.active, sc.cell, .{ .x = g_last_drag_x, .y = g_last_drag_y });
    }
    g_sel_autoscroll_next_ms = now + 40;
    return true;
}

const TabBarArea = tab_layout.Area;

/// 탭바 영역 hit-area 분기 (#117). 화살표 / `+` / `x` 영역에서는 별도 처리,
/// tab_area 안에서는 `tabBarTabHitTest` 가 탭 인덱스 계산.
fn tabBarHitArea(px: f32, py: f32, layout: TabBarLayout) TabBarArea {
    if (g_renderer == null) return .none;
    const r = &g_renderer.?;
    const tab_bar_h: f32 = @floatFromInt(tabBarHeightPx(r.scale));
    return tab_layout.hitArea(px, py, tab_bar_h, layout);
}

fn singleControlHit(px: f32, py: f32) TabBarArea {
    if (g_renderer == null or g_session.count() != 1) return .none;
    const h: f32 = @floatFromInt(scrollbarTopInsetPx(g_renderer.?.scale));
    return switch (tab_layout.hitArea(px, py, h, tabBarLayout())) {
        .plus, .close, .more => |a| a,
        else => .none,
    };
}

/// #329 — 현재 viewport / scroll 기준의 menu View (renderer 와 같은 계산).
/// 호출 전 `g_renderer != null` 확인 필수.
fn commandMenuViewNow() command_menu.View {
    const r = &g_renderer.?;
    return command_menu.view(
        @as(f32, @floatFromInt(r.vp_width)) / r.scale,
        @as(f32, @floatFromInt(r.vp_height)) / r.scale,
        @floatFromInt(ui_metrics.TAB_BAR_HEIGHT_PT),
        g_command_menu_first,
    );
}

/// #329 — 메뉴 닫기 공통 지점. focus / scroll 까지 초기화해 다음 열기가
/// 항상 처음 상태에서 시작한다.
fn closeCommandMenu() void {
    g_command_menu_open = false;
    g_command_menu_hover = null;
    g_command_menu_focus = null;
    g_command_menu_first = 0;
    g_command_menu_scroll_accum = 0;
    invalidateCursorRects();
    requestRender();
}

fn commandMenuHit(px: f32, py: f32) ?command_menu.Command {
    if (!g_command_menu_open or g_renderer == null) return null;
    const scale = g_renderer.?.scale;
    return command_menu.hit(commandMenuViewNow(), px / scale, py / scale);
}

/// #329 — 메뉴가 열린 동안의 키 입력. 모든 키를 메뉴 계층이 소비한다
/// (native menu 동등) — PTY 로 보내지 않는다.
fn handleCommandMenuKey(menu_key: command_menu.MenuKey) void {
    switch (command_menu.onKey(menu_key, &g_command_menu_focus)) {
        .consumed => {
            // #334 — 키보드를 쓰는 순간 pointer hover 강조를 지운다. 마우스가
            // 항목 위에 머물러 있으면 hover 가 focus 를 덮어 키보드 이동이
            // 화면에 안 보였다 (사용자 시연 발견). 마우스를 다시 움직이면
            // hover 가 재적용되며 focus 도 동기화된다.
            g_command_menu_hover = null;
            if (g_command_menu_focus) |focused| {
                if (g_renderer != null) {
                    const r = &g_renderer.?;
                    g_command_menu_first = command_menu.ensureVisible(
                        @as(f32, @floatFromInt(r.vp_width)) / r.scale,
                        @as(f32, @floatFromInt(r.vp_height)) / r.scale,
                        @floatFromInt(ui_metrics.TAB_BAR_HEIGHT_PT),
                        g_command_menu_first,
                        focused,
                    );
                }
            }
            requestRender();
        },
        .close => closeCommandMenu(),
        .activate => |command| {
            // keyboard 실행도 outside click 과 동일 — pending 입력 commit 후.
            if (g_window != null) {
                const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
                const cv = contentView_get(g_window, objc.sel("contentView"));
                if (cv != null) commitPendingInput(cv);
            }
            executeCommandMenu(command);
        },
    }
}

fn executeCommandMenu(command: command_menu.Command) void {
    closeCommandMenu();
    // #692 — 실행은 공통 처리부. 조합은 호출자가 먼저 확정했다 (`commitPendingInput`).
    if (actionHost()) |h| app_actions.runMenuCommand(h, command);
    requestRender();
}

/// tab_area 안에서 px → 탭 인덱스. 호출자가 먼저 hit-area 가 `.tab_area` 인지
/// 검사. (#268 — per-tab close 제거로 인덱스만.)
fn tabBarTabHitTest(px: f32, layout: TabBarLayout) ?usize {
    if (g_renderer == null) return null;
    const r = &g_renderer.?;
    const tab_w_px = ui_metrics.scaledPxF(ui_metrics.TAB_WIDTH_PT, r.scale);
    return tab_layout.hitTab(
        px,
        layout,
        tab_w_px,
        g_tab_scroll_x_px,
        @intCast(g_session.count()),
    );
}

/// IME preedit (g_preedit_buf) 을 **지금의 sink** 로 commit + IME 상태 클리어.
/// 호출 후 typing 계속 가능. #763 — 조합 표시가 사라지니 여기서 그리기를 요청한다 (예전에는
/// `keyDown:` 이 무조건 요청해서 맡기지 않았다). `commitPendingInput` 의 요청은 그대로 둔다 (#317).
///
/// #646 — sink 는 검색바가 포커스를 가지면 검색어, 아니면 PTY 다. `input_policy` 의
/// `Pending.commit` 이 뜻하는 것이 바로 이 "지금의 sink 로 flush" 이고, 그래서 단축키 ·
/// paste 처럼 commit 을 요구하는 경로가 검색 중에도 자모를 흘리지 않는다.
fn commitPreeditToSink(self_view: objc.id) void {
    if (g_preedit_len == 0) return;
    if (searchFocused())
        searchInsertText(g_preedit_buf[0..g_preedit_len])
    else
        _ = g_session.queueInputToActive(g_preedit_buf[0..g_preedit_len]); // 아래에서 어차피 그린다
    g_preedit_len = 0;
    requestRender();
    g_marked_len = 0;
    clearHanjaState();
    const get_ic = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const ic = get_ic(self_view, objc.sel("inputContext"));
    if (ic != null) {
        const discard = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);
        discard(ic, objc.sel("discardMarkedText"));
    }
}

/// 진행 중인 IME preedit 을 활성 탭 PTY 로 확정 + IME 상태 클리어. focus
/// 이탈 / 단축키 등 "지금 멈춰" 시점에 호출. native textbox / Win IME 동등
/// 동작 (cancel 아님).
/// (#164 follow-up — mac Cocoa markedText 는 click / 단축키 시 자동 cancel 안 함)
fn commitPendingInput(self_view: objc.id) void {
    commitPreeditToSink(self_view);
    // applicationShouldTerminate: (종료 확인) 는 keyDown:/mouseDown: 을
    // 우회한다. 내부 marked state 만 지우고 render 를 요청하지 않으면
    // 마지막 보라색 preedit frame 이 화면에 남으므로, 상태 변경의 공통 지점에서
    // 반드시 다음 frame 을 요청한다 (#317).
    requestRender();
}

/// #193 — OS mouse cursor shape. NSView 의 `resetCursorRects` override. SPEC.md
/// §3.1: cell 영역 → I-beam, 그 외 → arrow.
/// NSView default coordinate (Y-up, bottom-left origin) 라 paint 좌표계 (Y-down)
/// 와 flip 변환.
///
/// resetCursorRects 자동 호출 경로: view bounds 변경 (`setFrame:`) / mouse 가
/// view 위로 들어옴 / `[window invalidateCursorRectsForView:]`. command menu
/// 열림/닫힘 시 명시 invalidate 필요 (`invalidateCursorRects`).
fn tildazResetCursorRects(self_view: objc.id, _: objc.SEL) callconv(.c) void {
    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const bounds = get_rect(self_view, objc.sel("bounds"));
    const w: f64 = bounds.size.width;
    const h: f64 = bounds.size.height;

    // PT (logical points) — bounds 자체 PT 단위라 scale 곱 불필요.
    const pad: f64 = @floatFromInt(TERMINAL_PADDING_PT);
    const sbw: f64 = @floatFromInt(ui_metrics.SCROLLBAR_W_PT);

    const NSCursor = objc.getClass("NSCursor");
    const get_ibeam = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const ibeam = get_ibeam(NSCursor, objc.sel("IBeamCursor"));
    if (ibeam == null) return;
    const arrow = get_ibeam(NSCursor, objc.sel("arrowCursor"));
    const add_rect = objc.objcSend(fn (objc.id, objc.SEL, NSRect, objc.id) callconv(.c) void);

    // #483 5단계 — pane 마다 셀 영역 (Y-up flip): x=[rect.x+pad, rect.right−pad−sbw], y 는 pane 의 위·아래
    // padding 안쪽. pane 하나면 이전의 `[pad, w−pad−sbw] × [pad, h−tab_bar_h−pad]` 와 같다. 분할선 위는
    // 리사이즈 커서 (±slop) — 셀 rect 뒤에 얹어 우선한다.
    if (g_renderer != null) {
        const s: f64 = @floatCast(g_renderer.?.scale);
        var rect_buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        for (activeLayoutMac(&rect_buf)) |pr| {
            const rx: f64 = @as(f64, @floatFromInt(pr.rect.x)) / s;
            const ry: f64 = @as(f64, @floatFromInt(pr.rect.y)) / s;
            const rw: f64 = @as(f64, @floatFromInt(pr.rect.w)) / s;
            const rh: f64 = @as(f64, @floatFromInt(pr.rect.h)) / s;
            const cell_w = rw - 2.0 * pad - sbw;
            const cell_h = rh - 2.0 * pad;
            if (cell_w <= 0 or cell_h <= 0) continue;
            const cell_rect = NSRect{
                .origin = .{ .x = rx + pad, .y = h - (ry + rh) + pad },
                .size = .{ .width = cell_w, .height = cell_h },
            };
            add_rect(self_view, objc.sel("addCursorRect:cursor:"), cell_rect, ibeam);
        }
        const lr = get_ibeam(NSCursor, objc.sel("resizeLeftRightCursor"));
        const ud = get_ibeam(NSCursor, objc.sel("resizeUpDownCursor"));
        const slop: f64 = @floatFromInt(ui_metrics.PANE_SEPARATOR_HIT_SLOP_PT);
        var sep_buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
        if (g_session.activeGroup()) |group| {
            for (group.separators(paneAreaMac(), paneMetricsMac(), &sep_buf)) |sp| {
                const cursor = if (sp.axis == .side_by_side) lr else ud;
                if (cursor == null) continue;
                const sx: f64 = @as(f64, @floatFromInt(sp.rect.x)) / s;
                const sy: f64 = @as(f64, @floatFromInt(sp.rect.y)) / s;
                const sw: f64 = @as(f64, @floatFromInt(sp.rect.w)) / s;
                const sh: f64 = @as(f64, @floatFromInt(sp.rect.h)) / s;
                const sep_rect = if (sp.axis == .side_by_side)
                    NSRect{ .origin = .{ .x = sx - slop, .y = h - (sy + sh) }, .size = .{ .width = sw + 2 * slop, .height = sh } }
                else
                    NSRect{ .origin = .{ .x = sx, .y = h - (sy + sh) - slop }, .size = .{ .width = sw, .height = sh + 2 * slop } };
                add_rect(self_view, objc.sel("addCursorRect:cursor:"), sep_rect, cursor);
            }
        }
    }

    // 단일 탭 control strip과 열린 command menu는 terminal 위 overlay라 cell
    // I-beam rect와 겹친다. 뒤에 arrow rect를 추가해 버튼 의미를 우선한다.
    if (arrow != null and g_session.count() == 1) {
        const controls_w: f64 = @floatFromInt(ui_metrics.TAB_PLUS_W_PT + ui_metrics.TAB_CLOSE_W_PT + ui_metrics.TAB_MORE_W_PT);
        const controls = NSRect{
            .origin = .{ .x = @max(0, w - controls_w), .y = @max(0, h - @as(f64, @floatFromInt(TAB_BAR_HEIGHT_PT))) },
            .size = .{ .width = @min(w, controls_w), .height = @min(h, @as(f64, @floatFromInt(TAB_BAR_HEIGHT_PT))) },
        };
        add_rect(self_view, objc.sel("addCursorRect:cursor:"), controls, arrow);
    }
    // #646 — 검색바. 입력칸은 I-beam 그대로 두고 (터미널 영역이 이미 그렇다) **나머지만**
    // 화살표로 덮는다. 겹치는 cursor rect 의 우선순위는 AppKit 이 보장하지 않으므로, 입력칸
    // 위에 I-beam 을 다시 얹는 대신 좌우 두 조각으로 나눠 겹치지 않게 한다.
    if (arrow != null) {
        if (searchBarViewNow()) |v| {
            const flip = struct {
                fn y(win_h: f64, top: f32, height: f32) f64 {
                    return @max(0, win_h - @as(f64, top + height));
                }
            };
            const pieces = [_]struct { x: f32, w: f32 }{
                .{ .x = v.rect.x, .w = @max(0, v.field.x - v.rect.x) },
                .{
                    .x = v.field.x + v.field.w,
                    .w = @max(0, (v.rect.x + v.rect.w) - (v.field.x + v.field.w)),
                },
            };
            for (pieces) |piece| {
                if (piece.w <= 0) continue;
                const r = NSRect{
                    .origin = .{ .x = piece.x, .y = flip.y(h, v.rect.y, v.rect.h) },
                    .size = .{ .width = piece.w, .height = @min(h, @as(f64, v.rect.h)) },
                };
                add_rect(self_view, objc.sel("addCursorRect:cursor:"), r, arrow);
            }
        }
    }

    if (arrow != null and g_command_menu_open and g_renderer != null) {
        const menu = commandMenuViewNow().rect;
        const menu_rect = NSRect{
            .origin = .{ .x = menu.x, .y = @max(0, h - @as(f64, menu.y + menu.h)) },
            .size = .{ .width = menu.w, .height = @min(h, @as(f64, menu.h)) },
        };
        add_rect(self_view, objc.sel("addCursorRect:cursor:"), menu_rect, arrow);
    }
}

/// #193 — cursor rect 재계산 (command menu 열림/닫힘 등 state 변화 직후).
/// mouse 안 움직여도 변경 적용.
fn invalidateCursorRects() void {
    if (g_window == null) return;
    const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const cv = contentView_get(g_window, objc.sel("contentView"));
    if (cv == null) return;
    const invalidate = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    invalidate(g_window, objc.sel("invalidateCursorRectsForView:"), cv);
}

fn tildazMouseDown(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    requestRender(); // #255 Phase2 — 마우스 → 렌더 (선택/탭/스크롤바 등).
    if (event == null) return;
    // #483 5단계 — 누름이 다른 pane 으로 포커스를 옮기면 아래에서 다시 잡는다.
    var tab = g_session.activeTab() orelse return;

    // 어떤 클릭이든 진행 중 preedit / marked text 우선 commit — terminal
    // click 시 cell preedit 으로 옮겨가지 않게.
    commitPendingInput(self_view);

    if (g_command_menu_open) {
        const xy = eventToWindowPx(self_view, event);
        // #334 — 스크롤 표시 행 클릭 = 한 entry 스크롤, 메뉴 유지.
        if (g_renderer != null) {
            const menu_view = commandMenuViewNow();
            const s = g_renderer.?.scale;
            if (command_menu.hitScrollIndicator(menu_view, xy.x / s, xy.y / s)) |dir| {
                g_command_menu_first = command_menu.scrollStep(menu_view, dir == .down);
                requestRender();
                return;
            }
        }
        const hit = commandMenuHit(xy.x, xy.y);
        closeCommandMenu();
        if (hit) |command| executeCommandMenu(command);
        return;
    }

    // #646 — 검색바가 터미널 셀 위에 떠 있다. 터미널로 넘기기 **전에** 가로챈다.
    //
    // **새 누름마다 플래그를 다시 정한다.** 뗌에서만 풀면, 뗌이 오지 않는 경로 (창 밖에서
    // 떼기 · pointer leave) 에서 참으로 걸린 채 남아 터미널 마우스가 죽는다.
    g_search_press = false;
    if (g_renderer != null) {
        const xy = eventToWindowPx(self_view, event);
        if (searchBarMouseDown(xy.x, xy.y)) {
            // 눌림이 바에서 시작했으니 이어질 drag · up 도 터미널 선택을 만들면 안 된다.
            tab.interaction.cancelPointerModes();
            g_search_press = true;
            return;
        }
    }

    if (g_session.count() == 1 and g_renderer != null) {
        const xy = eventToWindowPx(self_view, event);
        switch (singleControlHit(xy.x, xy.y)) {
            .plus => {
                tab.interaction.cancelPointerModes();
                handlePlusClick(event);
                return;
            },
            .close => {
                tab.interaction.cancelPointerModes();
                if (actionHost()) |h| app_actions.closeTab(h);
                return;
            },
            .more => {
                tab.interaction.cancelPointerModes();
                g_command_menu_open = !g_command_menu_open;
                g_command_menu_hover = null;
                invalidateCursorRects();
                requestRender();
                return;
            },
            else => {},
        }
    }

    // 탭바 영역 클릭 (멀티탭 시) → 화살표 / + / × / 탭 전환 / drag-begin.
    // Windows (app_controller mouse_down) / Linux (handlePointerButton)
    // 와 동일하게 **탭바 분기가 스크롤바보다 먼저** (#268 — 우측 끝 × 버튼이
    // 스크롤바 x 밴드와 겹치므로 순서가 정답. 탭바 안 클릭은 여기서 전부
    // return 하고, .none (= 탭바 밖) 만 아래로 fallthrough).
    if (g_session.count() >= 2 and g_renderer != null) {
        const xy = eventToWindowPx(self_view, event);
        const layout = tabBarLayout();
        const hit_area = tabBarHitArea(xy.x, xy.y, layout);
        // 탭바 영역 (어떤 sub-area 든) 클릭 = 새 mode 시작 의도. 기존 활성
        // 탭의 진행 중 pointer mode (selection / scrollbar drag) cleanup —
        // Windows app_controller.zig:814 동등. β 정책에 따라 highlight 는 보존.
        if (hit_area != .none) {
            tab.interaction.cancelPointerModes();
        }
        switch (hit_area) {
            .left_arrow => {
                if (layout.left_enabled) scrollTabsByArrow(.left);
                return;
            },
            .right_arrow => {
                if (layout.right_enabled) scrollTabsByArrow(.right);
                return;
            },
            .plus => {
                // #329 — MAX_TABS 도달 시 비활성 `+` 클릭은 완전 noop (dialog
                // 없음 — 비활성 overflow 화살표와 같은 관례).
                if (layout.plus_enabled) handlePlusClick(event);
                return;
            },
            // #268 — 우측 끝 `x` = 활성 탭 닫기 (per-tab close 대체).
            .close => {
                if (actionHost()) |h| app_actions.closeTab(h);
                return;
            },
            .more => {
                g_command_menu_open = !g_command_menu_open;
                g_command_menu_hover = null;
                invalidateCursorRects();
                requestRender();
                return;
            },
            .none => {
                // 탭바 영역 *밖* = 터미널 영역 (tab_layout.hitArea 의 `py >= tab_bar_h`
                // 케이스). 아래 cell selection / 더블클릭 분기로 fallthrough — return
                // 하면 멀티탭 상태에서 모든 터미널 클릭이 무시됨 (#172).
            },
            .tab_area => {
                if (tabBarTabHitTest(xy.x, layout)) |hit_index| {
                    const get_count = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
                    const click_count = get_count(event, objc.sel("clickCount"));
                    // 더블클릭은 소비만 (rename 은 #341 로 제거 — Windows
                    // mouse_double_click noop 동등).
                    if (click_count >= 2) return;
                    // 본체 클릭 → 활성 전환 + drag-begin. DragState world 좌표.
                    _ = g_session.setActiveTab(hit_index);
                    g_tab_scroll_user_override = false;
                    const tab_w_int: c_int = ui_metrics.scaledPx(c_int, ui_metrics.TAB_WIDTH_PT, g_renderer.?.scale);
                    const world_x: f32 = (xy.x - layout.tab_area_x) + g_tab_scroll_x_px;
                    _ = g_drag.begin(@trunc(world_x), tab_w_int, g_session.count());
                    return;
                }
                // tab_area 안인데 탭에는 안 맞음 (마지막 탭 우측 빈 공간 등). 무시.
                return;
            },
        }
    }
    // 스크롤바 영역 클릭 (#123) — Windows app_controller mouse_down 과 동일
    // 순서: 탭바 분기가 위에서 먼저 처리되므로 여기 도달한 클릭은 탭바 밖
    // (y ≥ tab_bar_h). cell selection 보다는 우선.
    if (g_renderer != null) {
        const xy = eventToWindowPx(self_view, event);
        // #483 5단계 — 분할선 (±slop) 누름 = 드래그 시작 (pane 판정보다 먼저 — Linux 와 같은 순서).
        if (separatorAtMac(xy.x, xy.y)) |s| {
            tab.interaction.cancelPointerModes();
            g_drag.reset();
            g_sep_drag = .{ .node = s.node, .axis = s.axis, .px = @intFromFloat(@floor(if (s.axis == .side_by_side) xy.x else xy.y)) };
            return;
        }
        // 다른 pane 을 눌렀으면 먼저 그 pane 으로 포커스 (preedit 은 위에서 확정했다) 하고, 그 pane 기준으로
        // 아래 scrollbar · 셀 판정을 이어 간다 (포커스 이동과 선택 시작이 한 클릭).
        if (focusPaneUnderPointer(xy.x, xy.y)) tab = g_session.activeTab() orelse return;
        if (inActiveScrollbarColumnMac(xy.x, xy.y)) {
            // 새 scrollbar drag 시작 = 기존 selection drag 정리 (Windows
            // app_controller.zig 동등). selection.cancel 은 active flag
            // 만 리셋, screen 의 highlight 는 보존.
            tab.interaction.selection.cancel();
            g_drag.reset();
            tab.interaction.scrollbar.begin(scrollbarGrabAt(xy.y));
            scrollbarScrollToY(xy.y);
            return;
        }
    }

    // #647 — 링크 위 누름은 **앱에 보내지 않는다** (이 클릭은 링크 것이다). 열기는 뗌에서
    // 한다 — 드래그로 선택한 경우와 갈라야 해서다. 아래 selection 은 그대로 시작하므로
    // 링크 위에서 드래그해 글자를 고르는 것도 된다.
    const on_link = linkUrlMac(self_view, event) != null;

    const cell = eventToCell(self_view, event) orelse return;
    // #502 — 앱이 mouse tracking 을 켰으면 셀 영역 클릭은 앱 것이다. Shift 를 누르면
    // 우리 selection 으로 돌아온다 (bypass). 더블클릭의 *의미* 도 앱이 정하므로
    // word selection 으로 가로채지 않는다 (Windows mouse_double_click 동등).
    if (!on_link) {
        const px = eventToWindowPx(self_view, event);
        if (!routeMouseMac(.press, .left, px.x, px.y, eventMouseMods(event), true)) return;
    }
    // double-click → word selection. 선택이 끝난 것이라 드래그를 놓을 때와 같은 곳을 부른다 (#656).
    const get_count = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_long);
    const click_count = get_count(event, objc.sel("clickCount"));
    if (click_count >= 2) {
        if (terminal_interaction.selectWord(tab.terminal.screens.active, cell)) {
            handleSelectionFinished();
        }
        tab.interaction.selection.cancel(); // word selection 자체 완료, drag 모드 X.
        return;
    }
    const down_px = eventToWindowPx(self_view, event);
    tab.interaction.selection.begin(tab.terminal.screens.active, cell, .{ .x = down_px.x, .y = down_px.y }, selectionSlopMac(), on_link);
}

/// #483 6단계 — 선택 시작 문턱 (물리 px). 배율 · 셀 크기가 바뀌면 따라 바뀐다.
fn selectionSlopMac() f32 {
    const r = g_renderer orelse return 0;
    return ui_metrics.selectionDragSlopPx(@floatFromInt(r.font.cell_width_px), r.scale);
}

/// #646 — 이번 누름이 검색바에서 시작했는가. 시작했으면 이어지는 drag · up 을 터미널이
/// 보면 안 된다 (바 위에서 뗐다 해도 셀 좌표로 해석돼 선택이 생긴다).
var g_search_press: bool = false;

fn tildazMouseDragged(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    if (g_search_press) return;
    requestRender(); // #255 Phase2
    if (event == null) return;
    const tab = g_session.activeTab() orelse return;

    // #483 5단계 — 분할선 드래그 중: 좌표만 기억, 고스트는 프레임이 그린다. 트리는 놓을 때.
    if (g_sep_drag) |*d| {
        const xy = eventToWindowPx(self_view, event);
        d.px = @intFromFloat(@floor(if (d.axis == .side_by_side) xy.x else xy.y));
        return;
    }

    // 스크롤바 drag (#123) — mouseDown 에서 begin 했으면 mouseDragged 마다
    // scrollToY 로 thumb 위치 동기화.
    if (tab.interaction.scrollbar.active) {
        const xy = eventToWindowPx(self_view, event);
        scrollbarScrollToY(xy.y);
        return;
    }

    // 탭 drag (#111 M11.6a) 가 활성이면 drag 만 처리 — cell selection 무관.
    if (g_drag.active) {
        const xy = eventToWindowPx(self_view, event);
        // #117 drag auto-scroll. mouse_x 가 *탭 영역* 의 좌/우 끝 가까이면 scroll
        // 한 step 이동. drag.move 에는 *갱신된* world 좌표 (= local + scroll).
        const layout = tabBarLayout();
        if (g_renderer) |*r| {
            const tab_w = tabWidthPx();
            const total = tab_w * @as(f32, @floatFromInt(g_session.count()));
            const vp = layout.tab_area_w;
            if (vp > 0 and total > vp) {
                const max_sx = total - vp;
                const edge: f32 = 32 * r.scale;
                const step: f32 = 16 * r.scale;
                const local_x = xy.x - layout.tab_area_x;
                if (local_x < edge and g_tab_scroll_x_px > 0) {
                    g_tab_scroll_x_px = @max(0, g_tab_scroll_x_px - step);
                } else if (local_x > vp - edge and g_tab_scroll_x_px < max_sx) {
                    g_tab_scroll_x_px = @min(max_sx, g_tab_scroll_x_px + step);
                }
            }
        }
        const world_x = (xy.x - layout.tab_area_x) + g_tab_scroll_x_px;
        _ = g_drag.move(@trunc(world_x));
        return;
    }

    if (!tab.interaction.selection.active) {
        // #502 — 우리 pointer mode 가 아무것도 아닌 드래그는 앱의 드래그다 (press 를
        // 앱이 가져갔다는 뜻).
        const px = eventToWindowPx(self_view, event);
        _ = routeMouseMac(.motion, .left, px.x, px.y, eventMouseMods(event), true);
        return;
    }
    // #245 — 경계 밖이어도 clamp cell 로 선택 연장 + 위/아래 경계면 auto-scroll arm.
    // 마지막 drag px 저장 (렌더-타이머 tick 이 멈춰 있어도 연속 스크롤에 사용).
    const xy = eventToWindowPx(self_view, event);
    g_last_drag_x = xy.x;
    g_last_drag_y = xy.y;
    if (cellAndDirFromPx(xy.x, xy.y)) |sc| {
        tab.interaction.selection.update(tab.terminal.screens.active, sc.cell, .{ .x = xy.x, .y = xy.y });
        const prev = g_sel_autoscroll_dir;
        g_sel_autoscroll_dir = sc.dir;
        if (sc.dir != 0 and prev == 0) g_sel_autoscroll_next_ms = 0;
    }
}

fn tildazMouseUp(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    if (g_search_press) {
        g_search_press = false;
        return;
    }
    requestRender(); // #255 Phase2
    const tab = g_session.activeTab() orelse return;
    // #245 — 어떤 release 든 drag-select auto-scroll 해제 (선택 끝/취소).
    g_sel_autoscroll_dir = 0;

    // #483 5단계 — 분할선 드래그 끝: 여기서 한 번만 트리에 적용.
    if (g_sep_drag) |d| {
        g_sep_drag = null;
        finishSeparatorDrag(d);
        return;
    }

    // 스크롤바 drag 종료 (#123).
    if (tab.interaction.scrollbar.active) {
        tab.interaction.scrollbar.end();
        return;
    }

    // 탭 drag 완료 (#111 M11.6a). dragging 임계 (5px) 넘었으면 reorder.
    if (g_drag.active) {
        if (g_renderer) |*r| {
            const tab_w_int: c_int = ui_metrics.scaledPx(c_int, ui_metrics.TAB_WIDTH_PT, r.scale);
            if (g_drag.finish(tab_w_int, g_session.count())) |req| {
                _ = g_session.reorderTabs(req.from, req.to) catch |err| {
                    log.logTabReorderFailed(err);
                };
                // drag reorder 끝 — 활성 탭 위치 변경, ensure 재가동 (#117).
                g_tab_scroll_user_override = false;
            }
        } else {
            g_drag.reset();
        }
        return;
    }

    // #647 — 드래그로 고르지 않은 **순수 클릭**이 링크 위면 연다. 뗌에서 하는 이유가
    // 이것이다 — 누름에서 열면 링크 위에서 글자를 끌어 고를 수 없다. 앱에는 보내지 않는다
    // (누름도 안 보냈다).
    {
        const plain_click = tab.interaction.selection.active and !tab.interaction.selection.armed;
        if (plain_click) {
            if (linkUrlMac(self_view, event)) |url| {
                _ = tab.interaction.selection.finish();
                link.open(g_rt, g_rt.gpa, url);
                return;
            }
        }
    }

    // #502 — 뗌은 앱에게 먼저. viewport 밖에서 놓아도 항상 보내야 앱이 버튼 상태를
    // 잃지 않는다 (그 규칙은 인코더가 갖는다).
    if (event != null) {
        const px = eventToWindowPx(self_view, event);
        if (!routeMouseMac(.release, .left, px.x, px.y, eventMouseMods(event), false)) return;
    }

    // 셀 selection finish (#122). CLIPBOARD 에 넣을지는 `[input] copy_on_select` 가 정한다 (#656).
    if (tab.interaction.selection.finish()) {
        handleSelectionFinished();
    }
}

/// #268 2b — NSTrackingArea 의 mouseMoved:. 탭바 컨트롤 버튼 (`<` `>` `×`
/// `+`) 위에서만 hover, 탭 본체 / 탭바 밖은 .none. 변경 시에만 재렌더.
fn tildazMouseMoved(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    if (g_renderer == null) return;
    if (g_command_menu_open) {
        const xy = eventToWindowPx(self_view, event);
        const hover = commandMenuHit(xy.x, xy.y);
        if (hover != g_command_menu_hover or g_tab_hover != .none) {
            g_command_menu_hover = hover;
            // #329 — pointer 가 항목 위로 오면 keyboard focus 도 동기화 (표준
            // 메뉴 동작). 안 하면 마우스로 건너뛴 뒤 ↑↓ 가 옛 위치에서 출발.
            if (hover) |h| g_command_menu_focus = h;
            g_tab_hover = .none;
            requestRender();
        }
        return;
    }
    g_command_menu_hover = null;

    // #646 — 검색바 컨트롤 hover. 바 위에 있으면 탭바 hover 는 꺼 둔다 (바가 위에 있다).
    {
        const xy = eventToWindowPx(self_view, event);
        const sv = searchBarViewNow();
        const scale: f32 = g_renderer.?.scale;
        const hx: f32 = @as(f32, @floatCast(xy.x)) / scale;
        const hy: f32 = @as(f32, @floatCast(xy.y)) / scale;
        const on_bar = if (sv) |v| search_bar.contains(v, hx, hy) else false;
        const new_search_hover: ?search_bar.Control = if (sv) |v| search_bar.hit(v, hx, hy) else null;
        if (new_search_hover != g_search_hover) {
            g_search_hover = new_search_hover;
            requestRender();
        }
        if (on_bar) {
            if (g_tab_hover != .none) {
                g_tab_hover = .none;
                requestRender();
            }
            return;
        }
    }

    const new_hover: tab_layout.Area = blk: {
        const xy = eventToWindowPx(self_view, event);
        if (g_session.count() == 1) break :blk singleControlHit(xy.x, xy.y);
        if (g_session.count() < 2) break :blk .none;
        const layout = tabBarLayout();
        break :blk switch (tabBarHitArea(xy.x, xy.y, layout)) {
            // #329 — 비활성 `+` 는 hover 강조도 없음.
            .plus => if (layout.plus_enabled) tab_layout.Area.plus else .none,
            .left_arrow, .right_arrow, .close, .more => |a| a,
            .tab_area, .none => .none,
        };
    };
    if (new_hover != g_tab_hover) {
        g_tab_hover = new_hover;
        requestRender();
    }

    // #502 — 버튼 없는 hover 는 `?1003` (any) 만 받는다. 그 판정과 같은 cell 중복
    // 제거는 인코더가 하고, 탭바 위 hover 는 viewport 밖이라 저절로 걸러진다.
    {
        const px = eventToWindowPx(self_view, event);
        _ = routeMouseMac(.motion, null, px.x, px.y, eventMouseMods(event), false);
    }

    // #647 — 링크 판정. 셀이 바뀌지 않았으면 `needsUpdate` 가 걸러서 스냅숏 갱신까지
    // 건너뛴다 (motion 은 픽셀마다 온다).
    updateLinkHoverMac(self_view, event);
}

/// #268 2b — 마우스가 view 밖으로 나가면 hover 해제 (안 하면 박스가 남음).
fn tildazMouseExited(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    if (g_tab_hover != .none) {
        g_tab_hover = .none;
        requestRender();
    }
    // #647 — 포인터가 나가면 링크 hover 도 푼다 (탭바 hover 와 같은 이유 — 안 그러면 밑줄이 남는다).
    g_link_pointer_valid = false;
    if (g_link_hover.clear(g_rt.gpa)) requestRender();
    // #334 재감사 — 메뉴 항목 hover 도 창 이탈 시 해제 (keyboard focus 는
    // 유지 — 표준 메뉴의 마지막 selection 기억과 동일).
    if (g_command_menu_hover != null) {
        g_command_menu_hover = null;
        requestRender();
    }
    // #646 — 검색바 컨트롤 hover 도 같은 이유로 푼다. Linux 에는 있고 여기만 빠져 있었다.
    if (g_search_hover != null) {
        g_search_hover = null;
        requestRender();
    }
}

/// 우클릭 paste (#119). cmd.exe console 표준 패턴 — Windows 의 WM_RBUTTONDOWN
/// (변경 후) 와 동일.
fn tildazRightMouseDown(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    // #329 — 열린 menu 는 pointer button 보다 우선: 우클릭은 메뉴만 닫고
    // paste 하지 않는다 (SPEC §5.3).
    if (g_command_menu_open) {
        closeCommandMenu();
        return;
    }
    // #340 — Cmd+V 와 같은 pending 정책 적용 (조합 확정 후 payload — '하X').
    applyPasteInputPolicy();
    // #483 5단계 — 비활성 pane 우클릭은 포커스만 옮기고 붙여넣지 않는다 (확정 설계 축 3).
    if (event != null) {
        const xy = eventToWindowPx(self_view, event);
        if (focusPaneUnderPointer(xy.x, xy.y)) return;
    }
    // #656 — `copy_on_select` 가 꺼져 있고 선택이 있으면 붙여넣지 않고 복사한다 (Windows Terminal 과 같다).
    if (tab_actions.rightClickCopiesSelection(&g_host, g_rt.gpa, g_config.copy_on_select)) return;
    handlePaste();
}

/// 현재 활성 탭의 scrollbar `Hit` (track + thumb geometry). 스크롤백이 없거나
/// thumb 여유가 없으면 null. 렌더러(`renderer/macos.zig`)와 같은 `scrollbar.hit`
/// 입력을 써서 그림 영역과 클릭 영역을 일치시킨다 (#259).
fn scrollbarHit() ?scrollbar.Hit {
    const tab = g_session.activeTab() orelse return null;
    if (g_renderer == null) return null;
    const r = &g_renderer.?;
    // #483 5단계 — track 은 활성 pane 기준 (렌더러 `thumbRect` 인자와 같은 값 — pane 하나면 이전과 같다).
    const pr = activePaneRectMac() orelse return null;
    const sb = tab.terminal.screens.active.pages.scrollbar();
    return scrollbar.hit(
        sb.total,
        sb.len,
        sb.offset,
        @floatFromInt(pr.rect.y + pr.rect.h),
        @floatFromInt(pr.rect.y + paneScrollbarTopInsetMac(pr.rect, paneAreaMac())),
        ui_metrics.scaledPxF(TERMINAL_PADDING_PT, r.scale),
        ui_metrics.scaledPxF(ui_metrics.SCROLLBAR_MIN_THUMB_H_PT, r.scale),
    );
}

/// mouse-down 시 grab offset (#259). 스크롤바 없으면 0.
fn scrollbarGrabAt(mouse_y_px: f32) f64 {
    const h = scrollbarHit() orelse return 0;
    return h.grab(mouse_y_px);
}

/// 스크롤바 드래그 시 thumb 위치 따라 viewport scroll (#123). grab offset 은
/// down 때 `scrollbar.begin` 으로 저장된 값을 사용 — thumb 어디를 잡아도 그 지점이
/// 커서 아래 고정돼 따라온다 (#259, 이전엔 thumb 윗변이 커서로 점프).
/// `mouse_y_px` 는 윈도우 좌상 기준 top-down pixel.
fn scrollbarScrollToY(mouse_y_px: f32) void {
    const tab = g_session.activeTab() orelse return;
    const h = scrollbarHit() orelse return;
    const target_row = h.target(mouse_y_px, tab.interaction.scrollbar.grab_offset);
    const delta = @as(isize, @intCast(target_row)) - @as(isize, @intCast(h.offset));
    if (delta != 0) {
        tab.terminal.scrollViewport(.{ .delta = delta });
    }
}

/// #483 5단계 — pane 배치가 바뀐 뒤의 공통 마무리: 커서 rect (I-beam · 리사이즈 커서 자리) 갱신 + 렌더.
fn afterPaneLayoutChange() void {
    invalidateCursorRects();
    requestRender();
}

/// #692 — `app_actions` 에 넘기는 host 어댑터. renderer 가 아직 없으면 null — 액션이 할 일이 없다.
fn actionHost() ?MacActionHost {
    if (g_renderer == null) return null;
    return .{};
}

/// #692 — 공통 액션 처리부 (`app_actions.zig`) 가 부르는 macOS 쪽 훅. 상태가 module-level
/// (`g_session` 등) 이라 필드가 없다.
const MacActionHost = struct {
    pub fn session(_: MacActionHost) *session_core.SessionCore {
        return &g_session;
    }
    pub fn tabs(_: MacActionHost) *tab_actions.Host {
        return &g_host;
    }
    pub fn rt(_: MacActionHost) Runtime {
        return g_rt;
    }
    pub fn allocator(_: MacActionHost) std.mem.Allocator {
        return g_rt.gpa;
    }
    pub fn shell(_: MacActionHost) []const u8 {
        return g_config.shell;
    }
    pub fn paneArea(_: MacActionHost) pane_layout.Rect {
        return paneAreaMac();
    }
    pub fn paneMetrics(_: MacActionHost) pane_layout.Metrics {
        return paneMetricsMac();
    }
    /// 조합 주체가 OS (`NSTextInputClient`) 라 앱이 정리할 것이 없다 (#536). marked text 는
    /// dispatch 전에 입력 정책이 확정한다.
    pub fn leaveShell(_: MacActionHost) void {}
    pub fn stopAutoScroll(_: MacActionHost) void {
        g_sel_autoscroll_dir = 0;
    }
    pub fn syncGrids(_: MacActionHost) void {
        syncTerminalGeometry();
    }
    pub fn syncAfterTabCountChange(_: MacActionHost) void {
        syncGeometryAfterTabCountChange();
    }
    pub fn layoutChanged(_: MacActionHost) void {
        afterPaneLayoutChange();
    }
    /// `-size` 회차는 창을 요청 격자에 맞추므로 글자 크기가 바뀌면 격자를 지킬 수 없다.
    pub fn fixedGrid(_: MacActionHost) bool {
        return g_run_opts.grid != null;
    }
    pub fn fontSize(_: MacActionHost) *terminal_size.TerminalFontSize {
        return &g_font_size;
    }
    pub fn cellSize(_: MacActionHost) app_actions.CellSize {
        const r = &g_renderer.?;
        return .{ .w = @intCast(r.font.cell_width_px), .h = @intCast(r.font.cell_height_px) };
    }
    /// 배율 변경과 같은 함수 (`MetalRenderer.rebuildFonts`) — 지금 배율 그대로 다시 만든다.
    pub fn rebuildFonts(_: MacActionHost, spec: font_spec.Spec) !void {
        const r = &g_renderer.?;
        try r.rebuildFonts(spec, r.scale);
    }
    pub fn yieldTopmost(_: MacActionHost) void {
        yieldTopmostUntilNextShow();
    }
    pub fn fullscreenKind(_: MacActionHost) ?app_actions.FullscreenKind {
        return switch (g_fullscreen_mode) {
            .none => null,
            .monitor => .screen,
            .workarea => .workarea,
        };
    }
    pub fn toggleFullscreen(_: MacActionHost, kind: app_actions.FullscreenKind) void {
        toggleFullscreenMode(switch (kind) {
            .screen => .monitor,
            .workarea => .workarea,
        });
    }
    pub fn toggleVisibility(_: MacActionHost) void {
        toggleWindow();
    }
    pub fn hideWindow(_: MacActionHost) void {
        if (g_visible) toggleWindowVisible();
    }
    pub fn windowVisible(_: MacActionHost) bool {
        return g_visible;
    }
    pub fn showAbout(_: MacActionHost) void {
        about.showAboutDialog(g_rt, &g_menu_hints);
    }
    /// 메뉴 경로의 붙여넣기. 키 경로는 `runKeyAction` 이 입력 정책 (`applyPasteInputPolicy`) 을
    /// 먼저 적용하고 `handlePaste` 를 직접 부른다.
    pub fn paste(_: MacActionHost) void {
        handlePaste();
    }
    /// #831 — macOS 에는 선택 영역 (PRIMARY) 이 없어 클립보드를 붙여넣는다.
    pub fn pasteSelection(_: MacActionHost) void {
        handlePaste();
    }
    /// #713 — `terminate:` 는 다음 차례에 부른다. 입력 정책은 `runKeyAction` 이 이미 적용했고,
    /// 지금의 key event dispatch 가 끝난 뒤 확인 창을 띄워야 조합 중이던 글자가 두 번 들어가지
    /// 않는다 (#317).
    pub fn quit(_: MacActionHost) void {
        dispatch_async_f(&_dispatch_main_q, null, quitTrampoline);
    }
};

/// `+` 클릭 — Option(Alt) 을 누르고 있으면 새 탭 대신 활성 pane 분할 (Windows Terminal 의 Alt+클릭 선례).
/// 방향은 pane 모양대로 — 넓으면 오른쪽, 높으면 아래.
fn handlePlusClick(event: objc.id) void {
    const h = actionHost() orelse return;
    if (!eventMouseMods(event).alt) return app_actions.newTab(h);
    const pr = activePaneRectMac() orelse return;
    app_actions.split(h, if (pr.rect.w >= pr.rect.h) .right else .down);
}

/// 포인터 아래 pane 이 활성 pane 이 아니면 그 pane 으로 포커스를 옮기고 true (Linux `focusPaneUnderPointer`).
/// 호출처가 preedit 을 **먼저** 확정했다 (`tildazMouseDown` 첫 줄 · 우클릭의 `applyPasteInputPolicy`) —
/// 순서가 바뀌면 자모가 새 pane 의 PTY 로 간다.
fn focusPaneUnderPointer(x: f32, y: f32) bool {
    if (g_renderer == null) return false;
    const group = g_session.activeGroup() orelse return false;
    const id = g_session.paneIdAt(@intFromFloat(@floor(x)), @intFromFloat(@floor(y)), paneAreaMac(), paneMetricsMac()) orelse return false;
    if (id == group.active_pane) return false;
    group.activeTab().interaction.cancelPointerModes();
    g_sel_autoscroll_dir = 0;
    _ = g_session.setActivePane(id);
    log.logPaneFocusByClick(id);
    afterPaneLayoutChange();
    return true;
}

/// 분할선 드래그를 놓았다 — 여기서 한 번만 트리에 적용 + 격자 (PTY resize 한 번, 확정 설계 축 2).
fn finishSeparatorDrag(d: SepDrag) void {
    if (g_renderer == null) return;
    const axis = if (d.axis == .side_by_side) "x" else "y";
    if (g_session.setSeparatorPx(d.node, d.px, paneAreaMac(), paneMetricsMac())) |placed| {
        log.logPaneSeparatorMoved(d.node, axis, placed);
    } else {
        log.logPaneSeparatorUnchanged(d.node);
    }
    afterPaneLayoutChange();
}

/// #656 — 마우스 선택이 끝났을 때. macOS 에는 PRIMARY 가 없어 `copy_on_select` 만 본다.
fn handleSelectionFinished() void {
    tab_actions.selectionFinished(&g_host, g_rt.gpa, g_config.copy_on_select);
}

fn handlePaste() void {
    const NSPasteboard = objc.getClass("NSPasteboard");
    const get_general = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const pb = get_general(NSPasteboard, objc.sel("generalPasteboard"));
    if (pb == null) return;

    const stringForType = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) objc.id);
    const ns_type = objc.nsString("public.utf8-plain-text");
    const ns_text = stringForType(pb, objc.sel("stringForType:"), ns_type);
    if (ns_text == null) return;

    const get_len = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) usize);
    const len = get_len(ns_text, objc.sel("lengthOfBytesUsingEncoding:"), NSUTF8StringEncoding);
    if (len == 0) return;

    const get_utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) [*:0]const u8);
    const cstr = get_utf8(ns_text, objc.sel("UTF8String"));

    // #646 — 검색바가 포커스를 가지면 payload 는 검색어로 간다 (`input_policy` 의
    // `.paste` → `.search_field`). 조합 확정은 `applyPasteInputPolicy` 가 이미 같은
    // sink 로 했으므로 여기서는 잇기만 하면 '하X' 순서가 그대로 성립한다.
    if (searchFocused()) {
        searchInsertText(cstr[0..len]);
        return;
    }

    // PTY paste (bracketed paste + wrap 은 session.pasteToActive 가).
    tab_actions.routePaste(&g_host, cstr[0..len]);
}

/// 마우스 휠 / 트랙패드 스크롤 → ghostty Terminal 의 viewport scroll. 양수
/// deltaY (콘텐츠가 아래로 = 손가락 위로) 면 scrollback 의 위쪽 (오래된 내용)
/// 보임. trackpad 의 작은 precise delta 도 그대로 1+ row 단위로 변환.
fn tildazScrollWheel(self_view: objc.id, _: objc.SEL, event: objc.id) callconv(.c) void {
    requestRender(); // #255 Phase2 — 휠 스크롤 → 렌더 (viewport 변경, 출력 없음).
    const tab = g_session.activeTab() orelse return;
    if (event == null) return;

    const get_delta = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
    const delta_y = get_delta(event, objc.sel("scrollingDeltaY"));
    if (delta_y == 0) return;

    // #329 — 열린 menu 는 wheel 도 소비한다. 작은 viewport 에서 잘린 항목
    // 도달 경로 (entry 단위 scroll). terminal scrollback 으로 안 보냄.
    // #334 — delta 누적 + 나머지 보존: 이벤트당 1 entry 는 트랙패드(초당
    // 수십 개의 작은 delta)에서 과민했다 (재감사 발견). 12pt 당 1 entry 는
    // 시작값 — 시연 튜닝.
    if (g_command_menu_open) {
        if (g_renderer == null) return;
        const step_unit: f64 = 12.0;
        g_command_menu_scroll_accum += delta_y;
        var steps: i64 = @trunc(@divTrunc(g_command_menu_scroll_accum, step_unit));
        g_command_menu_scroll_accum -= @as(f64, @floatFromInt(steps)) * step_unit;
        while (steps != 0) {
            const down = steps < 0; // deltaY 음수 = 아래로 스크롤
            const next = command_menu.scrollStep(commandMenuViewNow(), down);
            if (next == g_command_menu_first) break;
            g_command_menu_first = next;
            requestRender();
            steps += if (down) @as(i64, 1) else -1;
        }
        return;
    }

    // #502 — 앱이 tracking 을 켰으면 휠은 앱 것 (`Cb` 64/65). 안 켰지만 alt screen
    // + `?1007` 이면 화살표 키로 바꿔 보낸다 (alt screen 은 scrollback 이 없어서
    // 그대로 두면 휠이 무동작이다).
    {
        const px = eventToWindowPx(self_view, event);
        // 트랙패드 (연속 pt) 와 마우스 휠 (tick) 은 delta 의 단위가 다르다.
        const get_bool = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) bool);
        const precise = get_bool(event, objc.sel("hasPreciseScrollingDeltas"));
        if (routeWheelMac(delta_y, precise, px.x, px.y, eventMouseMods(event))) return;
    }

    // ceil/floor 로 작은 값도 1 line 으로. multiplier 1.0 이면 약간 느려서
    // 평소 trackpad 사용감 기준 multiplier ~2.
    const scaled = delta_y * 2.0;
    const lines: isize = if (scaled > 0)
        @as(isize, @ceil(scaled))
    else
        @as(isize, @floor(scaled));
    if (lines == 0) return;

    // delta 부호: 양수 deltaY (위로) → scrollback 위쪽 (older) = delta 음수
    // (ghostty `scrollViewport(.{.delta = -N})` 가 위쪽).
    // #483 6단계 결정 B — 휠은 **포인터 아래 pane** 을 스크롤하고 포커스는 바꾸지 않는다. 분할선 위나 pane
    // 밖이면 활성 pane.
    const target = blk: {
        if (g_renderer == null) break :blk tab;
        const px = eventToWindowPx(self_view, event);
        break :blk g_session.paneTabAt(@intFromFloat(@floor(px.x)), @intFromFloat(@floor(px.y)), paneAreaMac(), paneMetricsMac()) orelse tab;
    };
    target.terminal.scrollViewport(.{ .delta = -lines });
}

fn registerTildazViewClass() !objc.Class {
    const NSView = objc.getClass("NSView");
    const cls = objc.objc_allocateClassPair(NSView, "TildazView", 0) orelse
        return error.ViewSubclassAllocFailed;
    if (!objc.class_addMethod(cls, objc.sel("acceptsFirstResponder"), @ptrCast(&tildazAcceptsFirstResponder), "B@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("performKeyEquivalent:"), @ptrCast(&tildazPerformKeyEquivalent), "B@:@"))
        return error.ViewSubclassAddMethodFailed;
    // #391 — "B@:@" = BOOL 반환, self + _cmd + NSEvent id (그 mouse-down event).
    if (!objc.class_addMethod(cls, objc.sel("acceptsFirstMouse:"), @ptrCast(&tildazAcceptsFirstMouse), "B@:@"))
        return error.ViewSubclassAddMethodFailed;
    // "v@:@" = void 반환, self + _cmd + 한 인자 (NSEvent id).
    if (!objc.class_addMethod(cls, objc.sel("keyDown:"), @ptrCast(&tildazKeyDown), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("keyUp:"), @ptrCast(&tildazKeyUp), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // #606 — modifier 단독 (kitty `report_all`). AppKit 은 이것을 `keyDown:` 으로 주지 않는다.
    if (!objc.class_addMethod(cls, objc.sel("flagsChanged:"), @ptrCast(&tildazFlagsChanged), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("scrollWheel:"), @ptrCast(&tildazScrollWheel), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // 마우스 selection (drag).
    if (!objc.class_addMethod(cls, objc.sel("mouseDown:"), @ptrCast(&tildazMouseDown), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("mouseDragged:"), @ptrCast(&tildazMouseDragged), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("mouseUp:"), @ptrCast(&tildazMouseUp), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // 우클릭 paste (#119) — cmd.exe console 표준 패턴.
    if (!objc.class_addMethod(cls, objc.sel("rightMouseDown:"), @ptrCast(&tildazRightMouseDown), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // #502 — 가운데 버튼은 chrome 에 역할이 없어 mouse reporting 전용.
    if (!objc.class_addMethod(cls, objc.sel("otherMouseDown:"), @ptrCast(&tildazOtherMouseDown), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // 가운데 드래그는 `mouseDragged:` 가 아니라 이 selector 로만 온다 — 빠지면
    // `Cb 33` 이 안 나온다. `rightMouseDragged:` 미등록은 의도 (M1).
    if (!objc.class_addMethod(cls, objc.sel("otherMouseDragged:"), @ptrCast(&tildazOtherMouseDragged), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("otherMouseUp:"), @ptrCast(&tildazOtherMouseUp), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // #268 2b — 탭바 컨트롤 버튼 hover 추적. NSTrackingArea (아래 attach) 가
    // mouseMoved: / mouseExited: 를 보내준다.
    if (!objc.class_addMethod(cls, objc.sel("mouseMoved:"), @ptrCast(&tildazMouseMoved), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("mouseExited:"), @ptrCast(&tildazMouseExited), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // #193 — OS mouse cursor shape. cell 영역 I-beam.
    if (!objc.class_addMethod(cls, objc.sel("resetCursorRects"), @ptrCast(&tildazResetCursorRects), "v@:"))
        return error.ViewSubclassAddMethodFailed;
    // 모니터 / DPI / dock auto-hide 등 screen parameter 변경 알림 handler.
    if (!objc.class_addMethod(cls, objc.sel("screenChanged:"), @ptrCast(&tildazScreenChanged), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    // CADisplayLink (#255) target — vsync 마다 render. 인자는 CADisplayLink id.
    if (!objc.class_addMethod(cls, objc.sel("displayLinkFire:"), @ptrCast(&displayLinkFire), "v@:@"))
        return error.ViewSubclassAddMethodFailed;

    // NSTextInputClient protocol — IME (한글 / 일본어 / 중국어). 등록한 13
    // 메서드는 ghostty / Terminal.app / 표준 NSView terminal 패턴. `NSRange`
    // = `{_NSRange=QQ}` (location, length 둘 다 unsigned long). `CGRect`
    // = `{CGRect={CGPoint=dd}{CGSize=dd}}`.
    if (!objc.class_addMethod(cls, objc.sel("insertText:replacementRange:"), @ptrCast(&imeInsertText), "v@:@{_NSRange=QQ}"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("insertText:"), @ptrCast(&imeInsertTextSimple), "v@:@"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("setMarkedText:selectedRange:replacementRange:"), @ptrCast(&imeSetMarkedText), "v@:@{_NSRange=QQ}{_NSRange=QQ}"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("unmarkText"), @ptrCast(&imeUnmarkText), "v@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("hasMarkedText"), @ptrCast(&imeHasMarkedText), "B@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("markedRange"), @ptrCast(&imeMarkedRange), "{_NSRange=QQ}@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("selectedRange"), @ptrCast(&imeSelectedRange), "{_NSRange=QQ}@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("validAttributesForMarkedText"), @ptrCast(&imeValidAttributes), "@@:"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("attributedSubstringForProposedRange:actualRange:"), @ptrCast(&imeAttrSubstring), "@@:{_NSRange=QQ}^{_NSRange=QQ}"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("characterIndexForPoint:"), @ptrCast(&imeCharIndex), "Q@:{CGPoint=dd}"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("firstRectForCharacterRange:actualRange:"), @ptrCast(&imeFirstRect), "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}"))
        return error.ViewSubclassAddMethodFailed;
    if (!objc.class_addMethod(cls, objc.sel("doCommandBySelector:"), @ptrCast(&imeDoCommand), "v@::"))
        return error.ViewSubclassAddMethodFailed;

    // protocol 채택 — 이거 안 하면 inputContext 가 view 를 NSTextInputClient
    // 로 인식 안 해서 interpretKeyEvents 가 routing 안 됨.
    if (objc.objc_getProtocol("NSTextInputClient")) |proto| {
        _ = objc.class_addProtocol(cls, proto);
    } else {
        log.appendLine("ime", "WARNING: NSTextInputClient protocol not found", .{});
    }

    objc.objc_registerClassPair(cls);
    return cls;
}

/// #758 — `Config.resolveFonts` 에 넘기는 macOS 판정. 렌더러가 쓰는 판정 (`isFamilyUsable`) 그대로다.
fn macosFontAvailability(_: void, name: []const u8) config.FontAvailability {
    return if (@import("../font/macos/font.zig").isFamilyUsable(name)) .installed else .missing;
}

/// 첫 실행 시점에 disk config 에 명시할 shell path 결정.
///   - `$SHELL` env 가 있으면 그 값 (사용자 환경 그대로 보존).
///   - 없으면 `config.Defaults.shell` (= `/bin/bash`).
///
/// 반환 string 은 owned — `Config.load` 가 소유권 인수 (disk 정상 경로서 free,
/// fail 경로서 `Config.shell` 로 보관, #218). fallback 도 dupe 해 항상 owned.
/// (macOS 는 terminate 가 exit 직행이라 `Config.deinit` 미호출 — 그래도 load 의
/// disk 경로 free 가 owned 를 기대하므로 dupe 필요.)
fn resolveShell(rt: Runtime, allocator: std.mem.Allocator) []const u8 {
    if (rt.envAlloc(allocator, "SHELL") catch null) |s| return s;
    return allocator.dupe(u8, config.Defaults.shell) catch config.Defaults.shell;
}

pub fn run(rt: Runtime, opts: run_options.RunOptions) !void {
    g_rt = rt;
    g_run_opts = opts;
    // 통합 로그 파일에 boot/exit 라인을 남긴다 (`log.zig`). macOS 는
    // `~/Library/Logs/tildaz_N.log` — Console.app 이 자동 인덱싱해 GUI 에서
    // 바로 열람 가능.
    log.logStart(rt.io, app_version.string);
    // #197 — env TILDAZ_VERBOSE 면 protocol/timing/detail 로그까지 (기본은 lifecycle).
    log.setVerbose(rt.envHas("TILDAZ_VERBOSE"));
    // Cmd+Q (NSApp terminate:) 는 `exit()` 직행 — defer 안 불림. atexit 등록.
    _ = atexit(&atExitLogStop);

    // 0. NSApplication. config fatal이 긴 경로를 포함해도 osascript의 8192-byte
    //    bootstrap buffer로 떨어지지 않고 NSAlert + overflow scroll을 쓸 수 있도록
    //    config 읽기 전에 AppKit dialog backend부터 준비한다 (#316).
    const NSApplication = objc.getClass("NSApplication");
    const sharedApp = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    g_app = sharedApp(NSApplication, objc.sel("sharedApplication")) orelse return error.NSApplicationFailed;

    const setActivationPolicy = objc.objcSend(fn (objc.id, objc.SEL, c_long) callconv(.c) bool);
    _ = setActivationPolicy(g_app, objc.sel("setActivationPolicy:"), NSApplicationActivationPolicyAccessory);
    @import("../dialog/macos.zig").markNSAppReady();

    // 1. Config 읽기 — 잘못된 값 발견 시 config.zig 가 dialog.showFatal 로
    //    다이얼로그를 띄우고 즉시 종료 (Windows host 와 동일 정책).
    //
    // shell_resolved: 첫 실행 시 disk 에 명시될 shell path. `$SHELL` env 가
    // 있으면 사용자 환경값을 그대로, 없으면 `Defaults.shell` (= `/bin/bash`).
    // 이후 실행은 disk 의 명시값만 사용 — runtime fallback 분기 없음.
    const shell_resolved = resolveShell(rt, g_rt.gpa);
    g_config = config.Config.load(rt, g_rt.gpa, shell_resolved);
    log.logConfigLoaded(g_config);
    {
        var hotkey_buf: [64]u8 = undefined;
        g_menu_hints = config.commandMenuHints(
            g_config.key_bindings[0..g_config.key_binding_count],
            config.hotkeyDisplay(&hotkey_buf, g_config.hotkey),
        );
    }

    // #577 — config 오류가 담겨 있으면 여기서 안내하고 종료한다. `Config.load` 는
    // 더 이상 그 자리에서 죽지 않고 문구를 담아 기본값으로 돌아온다 (Linux 에서
    // 파싱 시점에는 다이얼로그를 그릴 수 없기 때문이다 — `config.zig` 의
    // `recordConfigFatalMsg` 주석). macOS 는 `NSAlert` 가 modal 이라 창을 세우기
    // 전 이 자리에서 그대로 띄울 수 있다.
    //
    // **shell 검증보다 앞이다** — 세 platform 같은 순서다 (Windows host 주석 참고).
    config.showFatalNoticeIfAny(g_rt);

    // shell executable 이 실제 존재하고 실행 가능한지 검증. PTY 단계까지 가서
    // execve 실패하면 generic 에러로 끝나 사용자에게 어디 고쳐야 할지 안내 안
    // 됨 — config 로드 직후 fatal 로 종료. Windows host 와 같은 정책.
    @import("../shell_validate.zig").validateOrFatal(g_rt, g_rt.gpa, g_config.shell);

    // #758 — 없는 폰트는 시작을 막지 않는다. 주 폰트는 Menlo 로 바꾸고 대체 폰트는 뺀다
    // (`Config.resolveFonts` — 세 OS 공통 규칙). Menlo 마저 못 쓸 때만 안내 후 종료한다.
    // 아래 `showLoadNotice` · `showConfigNotice` 보다 **먼저** 불러야 바꾼 내용이 시작 안내에 담긴다.
    g_config.resolveFonts(g_rt.gpa, {}, macosFontAvailability);
    if (g_config.font_unusable) {
        @import("../font/validate.zig").showNotFoundFatal(
            g_rt,
            g_config.font_families[0],
            g_config.font_families[0..g_config.font_family_count],
        );
    }

    // macOS "Press and Hold" 기능 끔 — 영어 키 길게 눌러도 accent picker
    // (à á â) 안 뜨고 정상 key repeat 발생. 한글 자모는 IME 경로라 영향
    // 없지만, 영어/숫자/기호는 system 이 repeat 을 막아 *키 한 번* 만 들어옴.
    // ghostty / iTerm2 / Alacritty 모두 같은 방식 — 우리 앱 도메인의
    // NSUserDefaults 에 false 로 set.
    {
        const NSUserDefaults = objc.getClass("NSUserDefaults");
        const stdDefaults = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
        const defaults = stdDefaults(NSUserDefaults, objc.sel("standardUserDefaults"));
        if (defaults != null) {
            const setBoolForKey = objc.objcSend(fn (objc.id, objc.SEL, bool, objc.id) callconv(.c) void);
            setBoolForKey(defaults, objc.sel("setBool:forKey:"), false, objc.nsString("ApplePressAndHoldEnabled"));
        }
    }

    // applicationShouldTerminate: hook (#116) — 다중 탭에서 `quit` (기본 Cmd+Q)
    // 시 confirm 다이얼로그. NSApp.terminate 모든 path 를 한 곳에서 가로챔
    // (`quit` 단축키 + 마지막 탭 닫힘 자동 terminate). 마지막 탭 종료 후
    // 자동 호출되는 path (drainExitedTabs / app_actions.closeTab /
    // handleTabBarClick) 는 count == 0 이라 자동 통과.
    try installAppDelegate();

    // 2. NSWindow (TildazWindow subclass) — borderless styleMask. Default
    //    NSWindow 가 borderless 일 때 `canBecomeKeyWindow == NO` 라서 키 이벤트가
    //    view 로 오지 않는 문제가 있는데, subclass 에서 그 method 를
    //    YES 로 override 해 우회. titlebar 자체가 없어 위쪽 32pt offset 도
    //    사라진다 (이게 위 padding 비대칭의 진짜 원인 — Titled mask 가 위쪽
    //    titlebar 영역의 layer drawing 을 시스템이 막던 것).
    const TildazWindow = try registerTildazWindowClass();
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const window_alloc = alloc(TildazWindow, objc.sel("alloc")) orelse return error.NSWindowAllocFailed;

    const initWindow = objc.objcSend(fn (objc.id, objc.SEL, NSRect, c_ulong, c_ulong, bool) callconv(.c) objc.id);
    // 초기 rect 는 placeholder — 곧이어 dock rect 로 덮어쓴다.
    const placeholder = NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 800, .height = 400 } };
    const style_mask = NSWindowStyleMaskBorderless;
    g_window = initWindow(
        window_alloc,
        objc.sel("initWithContentRect:styleMask:backing:defer:"),
        placeholder,
        style_mask,
        NSBackingStoreBuffered,
        false,
    ) orelse return error.NSWindowInitFailed;

    // #801 — 시작 안내 (`showLoadNotice` · `showConfigNotice`) 는 터미널이 뜨고 그려질 준비가
    // 끝난 뒤, 이벤트 루프 직전에 알린다 (아래 "7. 이벤트 루프"). 예전에는 여기 — 창을 만든
    // 직후 · 표시 전 — 여서 안내 뒤에 터미널이 없었다.

    // 사용자 드래그 / 이동 OS 차단.
    const setMovable = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setMovable(g_window, objc.sel("setMovable:"), false);
    // Window level = popUpMenu (101) — dock + menu bar + 다른 앱 위에 표시.
    // floating(3) 은 dock 보다 낮아서 dock 이 우리 윈도우 좌측 (또는 dock
    // 위치) 일부를 가려 padding 비대칭으로 보임. ghostty QuickTerminal 도
    // 동일 이유로 popUpMenu 사용 (QuickTerminalController.swift:435 주석
    // "only popUpMenu and above do what we want").
    const NSPopUpMenuWindowLevel: c_int = 101;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(g_window, objc.sel("setLevel:"), NSPopUpMenuWindowLevel);

    // dialog/macos 가 alert 띄울 때 우리 윈도우 level 을 잠깐 normal 로 낮추도록
    // 등록 (alert 가 popup 위에 표시되도록).
    @import("../dialog/macos.zig").setHostWindow(g_window);

    // 윈도우 자체를 opaque=NO + backgroundColor=clear 로 — borderless 라
    // titlebar 자체는 없지만 system 의 default window background (흰색) 가
    // 보일 수 있다. clear 로 하면 metal layer 가 윈도우 전체에 그대로 보임.
    const setOpaque = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setOpaque(g_window, objc.sel("setOpaque:"), false);
    const NSColor = objc.getClass("NSColor");
    const clearColor_get = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const clear_color = clearColor_get(NSColor, objc.sel("clearColor"));
    const setBackgroundColor = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setBackgroundColor(g_window, objc.sel("setBackgroundColor:"), clear_color);

    // config.opacity (0..255) → NSWindow.alphaValue (0.0..1.0). Windows
    // tildaz 의 layered window alpha 와 동일 의미 — 윈도우 전체 (cell grid +
    // 탭바) 가 그 alpha 만큼 반투명. opacity = 255 (default) 면 alpha = 1.0
    // 완전 불투명.
    const alpha_value: f64 = @as(f64, @floatFromInt(g_config.opacity_alpha)) / 255.0;
    const setAlphaValue = objc.objcSend(fn (objc.id, objc.SEL, f64) callconv(.c) void);
    setAlphaValue(g_window, objc.sel("setAlphaValue:"), alpha_value);

    // 3. CAMetalLayer + Metal 렌더러. ghostty 의 layer-hosting 패턴 차용:
    //    `setLayer:` 를 먼저 호출하고 그 *다음* `setWantsLayer:YES` — 이러면
    //    NSView 가 우리 layer 를 직접 host (자동 backing layer 안 만들고).
    //
    //    contentView 를 TildazView 로 교체 — keyDown 받아 PTY 로 forwarding.
    //    default NSView 는 keyDown override 안 되어 키 입력 처리 불가. NSWindow
    //    의 default contentView 는 setContentView: 로 바꿀 수 있다.
    //
    //    참고 — 위쪽 32pt 패딩 비대칭의 진짜 원인은 **PTY non-login shell +
    //    `~/.hushlogin` → row 0 empty** 였고 `argv = {shell, "-l"}` 로 해결됨
    //    (`macos_pty.zig`). Borderless styleMask + safeAreaInsets workaround
    //    는 그 때 무관한 회피책이었어서 이번에 정리. Borderless 라 시스템 top
    //    inset 자체가 0 이라 `additionalSafeAreaInsets` 무력화 코드 불필요.
    const TildazView = try registerTildazViewClass();
    const view_alloc = alloc(TildazView, objc.sel("alloc")) orelse return error.ViewAllocFailed;
    const view_init = objc.objcSend(fn (objc.id, objc.SEL, NSRect) callconv(.c) objc.id);
    const tildaz_view = view_init(view_alloc, objc.sel("initWithFrame:"), placeholder) orelse
        return error.ViewInitFailed;
    const setContentView = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setContentView(g_window, objc.sel("setContentView:"), tildaz_view);

    // #268 2b — mouseMoved: 수신용 NSTrackingArea. options:
    //   MouseEnteredAndExited(0x01) | MouseMoved(0x02) | ActiveAlways(0x80)
    //   | InVisibleRect(0x200) — InVisibleRect 라 rect 인자 무시 + view resize
    //   자동 추적 (updateTrackingAreas 재부착 불필요).
    {
        const NSTrackingArea = objc.getClass("NSTrackingArea");
        const ta_alloc = alloc(NSTrackingArea, objc.sel("alloc")) orelse return error.TrackingAreaAllocFailed;
        const ta_init = objc.objcSend(fn (objc.id, objc.SEL, NSRect, c_ulong, objc.id, objc.id) callconv(.c) objc.id);
        const tracking_area = ta_init(
            ta_alloc,
            objc.sel("initWithRect:options:owner:userInfo:"),
            placeholder,
            0x01 | 0x02 | 0x80 | 0x200,
            tildaz_view,
            null,
        ) orelse return error.TrackingAreaInitFailed;
        const addTA = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
        addTA(tildaz_view, objc.sel("addTrackingArea:"), tracking_area);
    }

    const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const content_view = contentView_get(g_window, objc.sel("contentView")) orelse return error.ContentViewMissing;

    // #732 — `CAMetalLayer` 가 아니라 `CALayer` 다. 렌더러가 IOSurface 에 그려 `contents` 에
    // 넣는다 (`renderer/macos/surface_target.zig`).
    const SurfaceLayer = try surfaceLayerClass();
    const init_obj = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const layer_alloc = alloc(SurfaceLayer, objc.sel("alloc")) orelse return error.MetalLayerAllocFailed;
    const layer = init_obj(layer_alloc, objc.sel("init")) orelse return error.MetalLayerInitFailed;
    // 크기를 바꿀 때 새 프레임이 그려지기 전의 contents 가 늘어나 보이지 않게 왼쪽 위에 붙인다
    // (ghostty `IOSurfaceLayer.zig` 와 같다).
    objc.msgSendVoid1(layer, objc.sel("setContentsGravity:"), kCAGravityTopLeft);

    const device = MTLCreateSystemDefaultDevice() orelse return error.MetalDeviceMissing;

    const setLayer = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    setLayer(content_view, objc.sel("setLayer:"), layer);
    const setWantsLayer = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setWantsLayer(content_view, objc.sel("setWantsLayer:"), true);
    // layer 가 view bounds 를 넘으면 자르기 — drawable 이 view 보다 살짝
    // 커도 화면 밖으로 그려지지 않게 (ghostty Metal.zig 패턴).
    const setClipsToBounds = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    setClipsToBounds(content_view, objc.sel("setClipsToBounds:"), true);
    g_metal_layer = layer;

    // 4. 첫 dock rect 적용 후 표시. #900 — 로그인 자동 실행 + `auto_start_hidden` 이면 표시를
    //    생략한다 (첫 hotkey 까지 숨김). 사람이 띄운 실행 · 측정 (#382) 은 늘 보인다
    //    (`RunOptions.startHidden`). Windows `windows.zig` 의 같은 자리와 같은 규칙이다.
    repositionWindow();
    // #801 — 시작 안내가 뜰 차례면 숨길 차례여도 띄운다. 다이얼로그 뒤에는 터미널이
    // 보여야 한다. 안내를 닫은 뒤에도 그대로 둔다 (사용자 결정 — 다시 숨길 일이 아니다).
    const notice_pending = config.hasStartupNotice(&g_config);
    const start_hidden = g_run_opts.startHidden(g_config.auto_start_hidden);
    if (!start_hidden or notice_pending) {
        if (start_hidden) log.logStartVisibility(.shown_for_notice);
        showWindow();
    } else {
        log.logStartVisibility(.hidden);
    }

    // 4.5. screen parameter 변경 알림 등록 — 모니터 추가/제거, 해상도 변경,
    //      DPI 변경, dock auto-hide 토글 모두 syncGeometryAfterScreenChange
    //      한 곳에서 처리.
    {
        const NSNotificationCenter = objc.getClass("NSNotificationCenter");
        const get_center = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
        const center = get_center(NSNotificationCenter, objc.sel("defaultCenter"));
        if (center != null) {
            const notif_names = [_][:0]const u8{
                "NSApplicationDidChangeScreenParametersNotification",
                "NSWindowDidChangeScreenNotification",
                "NSWindowDidChangeBackingPropertiesNotification",
            };
            for (notif_names) |name| {
                const ns_name = objc.nsString(name);
                objc.msgSendVoid4(
                    center,
                    objc.sel("addObserver:selector:name:object:"),
                    tildaz_view,
                    objc.sel("screenChanged:"),
                    ns_name,
                    @as(objc.id, null),
                );
            }
        }
    }

    // layer geometry 동기화. additionalSafeAreaInsets 로 시스템 inset 무력화
    // 했으므로 layer 가 cv_bounds 전체 (titlebar 영역 포함) 를 그대로 사용.
    const get_rect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    // #382 — `-size` 가 있으면 renderer 초기화 뒤에 창을 격자에 맞추고 이 값을 다시 읽는다.
    var cv_bounds = get_rect(content_view, objc.sel("bounds"));
    const set_layer_frame = objc.objcSend(fn (objc.id, objc.SEL, NSRect) callconv(.c) void);
    set_layer_frame(layer, objc.sel("setFrame:"), cv_bounds);

    // #859 — 화면 없이 시작하면 (모니터 없는 맥미니의 자동 로그인 · 자동 시작) 배율이 없다.
    // 1.0 으로 시작하고, 화면이 생기면 `syncGeometryAfterScreenChange` 가 진짜 배율로 다시 만든다.
    const scale_pt = windowBackingScale() orelse 1.0;
    const set_contents_scale = objc.objcSend(fn (objc.id, objc.SEL, f64) callconv(.c) void);
    set_contents_scale(layer, objc.sel("setContentsScale:"), scale_pt);

    // 5. CGEventTap 으로 이 worker config의 글로벌 hotkey 등록. Cmd+Q 는 여기서
    //    잡지 않는다 — 우리 창이 key 일 때 `[keys]` 의 `quit` 으로 받는다 (#153 — 글로벌
    //    hook 이었던 시절엔 다른 앱 frontmost 일 때도 가로챘음. #713).
    //    Carbon RegisterEventHotKey 는 우리 환경 (macOS Tahoe + ad-hoc sign) 에서
    //    silently fail 하므로 Apple DTS 권장 modern API 인 CGEventTap 사용.
    //    Input Monitoring 권한 필요 — 사용자가 시스템 설정에서 활성화.
    // 측정 모드는 전역 핫키를 등록하지 않는다 (#382) — 평소 쓰는 TildaZ 와 F1 이
    // 겹쳐 두 프로세스가 같은 키에 반응한다.
    if (!g_run_opts.isStressRun()) try installEventTap();

    const allocator = g_rt.gpa;

    // 6. Metal 렌더러 (font 측정 포함). terminal Font Spec 의 logical size와
    //    ratio로 cell_width/height 자동 계산 — Windows / Linux 와 동일 계약.
    //
    //    `TILDAZ_FONT` 환경변수로 config 보다 우선 — 빠르게 다른 폰트 시험.
    //    config.font.family 는 *glyph fallback chain* (codepoint 별로 chain 순회).
    const tildaz_font_env = g_rt.envAlloc(allocator, "TILDAZ_FONT") catch null;
    defer if (tildaz_font_env) |s| allocator.free(s);
    var env_chain: [1][]const u8 = undefined;
    const font_family_slice: []const []const u8 = if (tildaz_font_env) |s| blk: {
        env_chain[0] = s;
        break :blk env_chain[0..1];
    } else g_config.font_families[0..g_config.font_family_count];

    // active terminal 에 background가 없는 예외에 쓸 renderer fallback.
    // 정상 frame은 terminal의 현재 값(OSC 11 포함)을 renderTabBar에 전달한다.
    const theme_bg: ?[3]u8 = if (g_config.theme) |t| .{ t.background.r, t.background.g, t.background.b } else null;
    g_font_size = terminal_size.TerminalFontSize.init(g_config.terminalFontSpec());
    g_renderer = renderer_module.RendererBackend.init(
        g_rt,
        allocator,
        device,
        layer,
        font_family_slice,
        g_font_size.spec(),
        theme_bg,
        @floatCast(scale_pt),
    ) catch |err| switch (err) {
        // chain 모두 lookup 실패 — 시도한 폰트 list 명시 (Windows 의
        // `font_not_found_format` 와 같은 의도, multi-font 메시지).
        error.FontCreateFailed => {
            var buf: [1024]u8 = undefined;
            var fbs: std.Io.Writer = .fixed(&buf);
            const w = &fbs;
            w.writeAll(messages.font_chain_all_failed_msg) catch {};
            for (font_family_slice) |fam| w.print("\n  - {s}", .{fam}) catch {};
            dialog.showFatal(g_rt, messages.config_error_title, fbs.buffered());
        },
        else => return err,
    };
    // #527 — 첫 글리프를 그리기 전에 넣는다.
    if (g_renderer) |*r| r.setFontSmoothing(g_config.macos_font_smoothing);
    // #382 — renderer 가 생겨 셀 크기를 알므로 여기서 `-size` 를 적용한다. 창을 격자에
    // 맞추고 layer / bounds 를 새 크기로 되돌린다 (그릴 크기는 아래 `resize` 가 정한다). 아래 `terminalGrid` 가 그
    // 창에서 격자를 다시 계산하므로, 요청한 셀 수가 그대로 나오는지 그 값으로 확인된다.
    if (g_run_opts.grid != null) {
        // #506 — 요청 격자를 이 화면에서 끝까지 지킬 수 있는지 **첫 탭 · PTY 를 만들기
        // 전에** 확인한다. 못 지키면 여기서 실행이 끝난다.
        guardRequestedGridFits();
        repositionWindow();
        cv_bounds = get_rect(content_view, objc.sel("bounds"));
        set_layer_frame(layer, objc.sel("setFrame:"), cv_bounds);
    }

    // viewport / cell metrics 모두 pixel 단위로 통일 — pt/px mixing 시 글리프
    // 가 cell 일부만 차지해 깨져 보이는 문제 회피 (#75 댓글 6 의 정정 패턴).
    const vp_w_px: u32 = @trunc(cv_bounds.size.width * scale_pt);
    const vp_h_px: u32 = @trunc(cv_bounds.size.height * scale_pt);
    g_renderer.?.resize(vp_w_px, vp_h_px);

    const cell_w_px: u32 = g_renderer.?.font.cell_width_px;
    const cell_h_px: u32 = g_renderer.?.font.cell_height_px;
    const pad_px: u32 = ui_metrics.scaledPx(u32, TERMINAL_PADDING_PT, @floatCast(scale_pt));
    log.appendLine("startup", "renderer init: vp={d}x{d}px scale={d:.2} cell={d}x{d}px pad={d}px font={s}", .{
        vp_w_px,
        vp_h_px,
        scale_pt,
        cell_w_px,
        cell_h_px,
        pad_px,
        g_renderer.?.font.font_family,
    });

    // 7. PTY + ghostty-vt Terminal (M5.0 + M5.1). cols/rows 는 (viewport −
    //    좌우 padding) ÷ cell. Windows app_controller 의 size − 2*pad 패턴.
    // shell path — disk 명시값 그대로. 첫 실행 시 host 의 `resolveShell` 이
    // `$SHELL` 또는 `Defaults.shell` 로 disk 에 적었고, 이후 실행은 그 값을
    // 그대로 읽음. 빈 문자열은 `shell_validate.validateOrFatal` 가 잡음.
    const shell_path: []const u8 = g_config.shell;

    const grid = terminalGrid(vp_w_px, vp_h_px, @floatCast(scale_pt));
    const term_cols = grid.cols;
    const term_rows = grid.rows;

    // 자식 셸 환경변수. macOS .app launch 시 부모 environ 에 없을 수 있어 명시
    // 설정. TERM = xterm-256color, LANG = en_US.UTF-8 (bash readline multi-byte
    // 활성화 — 안 하면 한글 byte 를 받아도 echo 안 함). COLORFGBG = TUI dark/
    // light 자동 판별 (Windows `host/windows.zig` 의 buildExtraEnv 와 동등).
    // SHELL = 우리가 spawn 한 셸 path (부모의 SHELL 과 어긋남 방지).
    const colorfgbg_value: []const u8 = if (g_config.theme) |t|
        themes.colorFgBg(t)
    else
        "15;0";
    g_shell_path = try allocator.dupe(u8, shell_path);
    g_extra_env = .{
        .{ .name = "TERM", .value = "xterm-256color" },
        .{ .name = "LANG", .value = "en_US.UTF-8" },
        .{ .name = "LC_CTYPE", .value = "en_US.UTF-8" },
        .{ .name = "COLORFGBG", .value = colorfgbg_value },
        .{ .name = "SHELL", .value = g_shell_path },
    };

    g_session = session_core.SessionCore.init(
        g_rt,
        allocator,
        // `-e <실행파일>` 이면 셸 대신 그것을 띄운다 (#382). 인자는 넘길 수 없다 —
        // POSIX 는 PTY 자식의 argv 가 고정이다 (`terminal/posix/pty.zig`).
        g_run_opts.command orelse g_shell_path,
        // #381 — `-scrollback N` 이면 config 를 무시한다 (측정용 override).
        g_run_opts.scrollLines(g_config.max_scroll_lines),
        g_config.theme,
        &g_extra_env,
        onSessionTabExit,
        null,
    );

    try g_session.createTab(term_cols, term_rows);
    log.appendLine("startup", "initial tab created: shell={s} cols={d} rows={d} max_scroll_lines={d}", .{
        shell_path,
        term_cols,
        term_rows,
        g_run_opts.scrollLines(g_config.max_scroll_lines),
    });
    // #381 — override 가 먹었는지 확인 가능하게 (Windows host 와 같은 이유).
    if (g_run_opts.scrollback) |n| {
        log.logScrollbackOverride(n, g_config.max_scroll_lines);
    }

    // CADisplayLink (#255) — vsync render driver. `NSWindow.displayLink`
    // (macOS 14+) 가 contentView(tildaz_view)의 displayLinkFire: 를 매 vsync
    // main thread 에서 호출. CFRunLoopTimer(60fps 무조건 fire)와 달리 시스템이
    // 합성 타이밍/재생률을 관리하고, 창이 hidden 이면 AppKit 이 자동 suspend
    // 해 idle render 0. common modes 로 등록 — 리사이즈/모달 tracking 중에도 fire.
    {
        const display_link_for = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.SEL) callconv(.c) objc.id);
        g_display_link = display_link_for(
            g_window,
            objc.sel("displayLinkWithTarget:selector:"),
            tildaz_view,
            objc.sel("displayLinkFire:"),
        );
        if (g_display_link == null) return error.DisplayLinkCreateFailed;

        const NSRunLoop = objc.getClass("NSRunLoop");
        const main_run_loop = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
        const run_loop = main_run_loop(NSRunLoop, objc.sel("mainRunLoop"));
        // mode: kCFRunLoopCommonModes (CFStringRef) ↔ NSRunLoopCommonModes (NSString)
        // toll-free bridge — 그대로 전달.
        const add_to_run_loop = objc.objcSend(fn (objc.id, objc.SEL, objc.id, CFStringRef) callconv(.c) void);
        add_to_run_loop(g_display_link, objc.sel("addToRunLoop:forMode:"), run_loop, kCFRunLoopCommonModes);
        log.appendLine("startup", "CADisplayLink installed (vsync render driver)", .{});

        // #770 — 마감 타이머. 아주 먼 시각 · 아주 긴 간격으로 만들어 두고 쓸 때마다 다시 맞춘다.
        // display link 와 같은 common modes — 리사이즈 · 모달 tracking 중에도 마감을 놓치지 않는다.
        g_wake_timer = CFRunLoopTimerCreate(null, CFAbsoluteTimeGetCurrent() + WAKE_TIMER_FAR_S, WAKE_TIMER_FAR_S, 0, 0, &wakeTimerFire, null);
        if (g_wake_timer != null) {
            CFRunLoopAddTimer(CFRunLoopGetMain(), g_wake_timer, kCFRunLoopCommonModes);
        } else {
            log.appendLine("startup", "wake timer creation failed — the frame clock keeps running while idle", .{});
        }
    }

    // #266 — OSC 52 복사. 첫 탭이 이미 있어도 `setClipboardWrite` 가 퍼뜨린다.
    g_session.setClipboardWrite(macClipboardWrite, null);

    // #439 — PTY 출력 도착 통보 source. displayLink 와 같은 자리에 두는 이유도 같다 —
    // `g_session` 과 첫 탭이 준비된 뒤여야 한다. common modes 로 등록해 리사이즈 / 모달
    // tracking 중에도 통보가 이어진다 (그 구간에도 셸 출력은 계속 온다).
    {
        var ctx = CFRunLoopSourceContext{ .perform = outputWakePerform };
        g_output_source = CFRunLoopSourceCreate(null, 0, &ctx);
        if (g_output_source) |source| {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            g_session.setOutputWake(macOutputWake, null);
            log.logOutputWakeInstalled();
        } else {
            // 만들지 못해도 앱은 정상이다 — 유휴 응답이 예전처럼 다음 vsync 를 기다릴 뿐이다.
            log.appendLine("startup", "output wake unavailable — idle output waits for vsync", .{});
        }
    }

    // #387 — 사양 A. run loop 이 잠들기 직전에 밀린 출력을 한 번 더 파싱한다
    // (`idleDrainObserver` 주석에 근거). `g_session` 과 첫 탭이 준비된 뒤여야 하므로
    // displayLink 설치와 같은 지점에 둔다 — displayLink 도 같은 전제로 여기 있다.
    // common modes 로 등록해 리사이즈 / 모달 tracking 중에도 드레인이 이어진다.
    {
        // repeats=1 — 매번 부른다. order 는 다른 observer 와의 우선순위인데 우리 것만
        // 있으므로 0.
        g_idle_drain_observer = CFRunLoopObserverCreate(
            null,
            kCFRunLoopBeforeWaiting,
            1,
            0,
            idleDrainObserver,
            null,
        );
        if (g_idle_drain_observer == null) return error.RunLoopObserverCreateFailed;
        CFRunLoopAddObserver(CFRunLoopGetMain(), g_idle_drain_observer, kCFRunLoopCommonModes);
        log.appendLine("startup", "idle drain observer installed (frame-independent VT drain)", .{});
        // #728 — ring 이 차면 이 observer 를 다시 돌게 깨운다 (`macOutputFull` 주석).
        // observer 가 있어야 뜻이 있으므로 그 뒤에 배선한다.
        g_session.setOutputFull(macOutputFull, null);
    }

    // #501 — config 를 읽지 못했거나 만들지 못했으면 여기서 한 번 알린다. **fatal 이
    // 아니다** — 기본값으로 계속 돈다.
    // #801 — 터미널 창 · 렌더러 · 첫 탭 · display link · event tap 이 모두 준비된 **뒤**에
    // 알린다. 안내 뒤에 터미널이 보이고, `runModal` 의 모달 루프에서도 common modes 로 건
    // display link 가 그 터미널을 계속 그린다. 전역 hotkey 도 이미 걸려 있어 안내 중에 누르면
    // 다른 다이얼로그와 똑같이 안내가 앞으로 온다 (`toggleWindow`). Linux 는 원래 창이 뜬 뒤
    // 이벤트 루프에서 알린다.
    config.showLoadNotice(rt, &g_config);
    // #655 — config 에서 고친 자리가 있으면 여기서 **한 번** 알린다. 위 안내와 같은
    // 시점인 것도 같은 이유다. `-e` 로 명령을 실행하는 인스턴스는 다이얼로그 앞에서
    // 멈추면 안 되므로 로그로만 남긴다.
    config.showConfigNotice(rt, g_rt.gpa, g_run_opts.isStressRun(), yieldTopmostUntilNextShow);

    // 7. 이벤트 루프.
    // #304 — observer뿐 아니라 window, renderer, 첫 tab, display link까지 준비된
    // 시점이다. distributed notification center가 없으면 앱은 계속 실행하되
    // launcher가 요청을 보내지 않도록 unavailable을 기록한다.
    //
    // #382 — 측정 인스턴스는 기록하지 않는다. Windows 실기에서 확인된 문제인데
    // (`host/windows.zig` 의 같은 지점 주석) `instances.recordEndpointState` 가 공유
    // helper 라 세 host 에 똑같이 있었다 — 측정 인스턴스가 worker 와 같은 index 의
    // 상태를 자기 PID 로 덮으면, 측정이 끝난 뒤 사용자의 새 instance 요청이
    // `RequestEndpointReadyTimeout` 으로 실패한다.
    if (!g_run_opts.isStressRun()) try instances.recordEndpointState(
        g_rt,
        allocator,
        instance_context.requireWorkerIndex(),
        if (g_new_instance_observer_registered) .ready else .unavailable,
    );
    log.appendLine("startup", "enter NSApp run loop", .{});
    const runApp = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) void);
    runApp(g_app, objc.sel("run"));
    log.appendLine("startup", "NSApp run loop exited", .{});
}

/// session_core 의 tab_exit_fn — read thread 에서 호출. read thread 안에서
/// closeTabByExitToken 직접 호출하면 self-join deadlock (Tab.deinit 이 read_thread
/// .join 부름) → 글로벌 queue 에 enqueue 만 하고 main thread (renderFrameTick)
/// 가 매 frame 시작 시 drain. Windows 의 PostMessage 패턴과 동등 의도.
fn onSessionTabExit(tab_ptr: usize, _: ?*anyopaque) void {
    {
        g_pending_close_mutex.lockUncancelable(g_rt.io);
        defer g_pending_close_mutex.unlock(g_rt.io);
        g_pending_close_buf.append(g_rt.gpa, tab_ptr) catch {};
    }
    // #770 — display link 가 멈춰 있어도 (유휴 · 창 숨김) 탭을 닫게 main thread 를 깨운다.
    // 출력 통보 source 를 그대로 쓴다 — `outputWakePerform` 이 `renderFrameTick` 을 부르고, 그
    // 첫 줄이 `drainExitedTabs` 다. signal 과 wakeup 은 다른 스레드에서 불러도 된다.
    if (g_output_source) |source| {
        CFRunLoopSourceSignal(source);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }
}

/// 매 프레임 시작 시 pending close queue drain. main thread 에서 호출되므로
/// closeTabByExitToken → Tab.deinit → read_thread.join 이 deadlock 없이 진행.
/// `tab_actions.closeByPtr` 가 마지막 탭 → terminate 자동 호출 (#117 helper)
/// — 호출처는 .changed 만 분기.
fn drainExitedTabs() bool {
    g_pending_close_mutex.lockUncancelable(g_rt.io);
    const closes = g_pending_close_buf.toOwnedSlice(g_rt.gpa) catch &.{};
    g_pending_close_mutex.unlock(g_rt.io);
    defer g_rt.gpa.free(closes);

    var any_changed = false;
    for (closes) |ptr| switch (tab_actions.closeByPtr(&g_host, ptr) orelse continue) {
        .ended => {
            log.appendLine("tab", "last tab exited — terminating tildaz", .{});
            return true;
        },
        .changed => {
            // per-tab close 는 session_core 의 cross-platform "[tab] shell exited" 가 이미 기록.
            log.appendLineVerbose("pty", "tab ptr=0x{x} exited, closed", .{ptr});
            any_changed = true;
        },
    };

    // 2 → 1 전환 시 탭바 사라짐 → cell 영역 늘어남. 모든 탭 resize.
    if (any_changed) {
        syncGeometryAfterTabCountChange();
        invalidateCursorRects();
        requestRender(); // #255 Phase2 — 탭 닫힘 후 새 레이아웃 렌더 (idle 재pause 전).
    }
    return false;
}

/// CADisplayLink (#255) fire — vsync 마다 main thread 호출. ObjC method
/// signature: (self, _cmd, CADisplayLink*).
fn displayLinkFire(_: objc.id, _: objc.SEL, display_link: objc.id) callconv(.c) void {
    if (g_display_timing_pending and display_link != null) {
        // Apple이 정의한 실제 frame duration은 targetTimestamp - timestamp다.
        // NSWindow가 만든 link라 현재 창이 올라간 screen을 자동으로 따른다 (#570).
        const get_time = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
        const timestamp = get_time(display_link, objc.sel("timestamp"));
        const target_timestamp = get_time(display_link, objc.sel("targetTimestamp"));
        const frame_duration = target_timestamp - timestamp;
        if (std.math.isFinite(frame_duration) and frame_duration > 0.0) {
            log.logDisplayTiming(1.0 / frame_duration);
            g_display_timing_pending = false;
        }
    }
    renderFrameTick();
}

/// #439 — 출력 통보의 main thread 쪽 처리. `CFRunLoopSourceSignal` 로 예약되고 run loop 이
/// 서비스할 때 불린다 — 여기부터는 `displayLinkFire` 와 같은 main thread 다.
fn outputWakePerform(_: ?*anyopaque) callconv(.c) void {
    // coalescing 해제는 **렌더 전** 에 한다 (Windows `WM_PTY_OUTPUT` 핸들러와 같은 이유) —
    // 그리는 동안 도착한 출력이 다음 통보를 만들 수 있어야 한다.
    g_output_wake_pending.store(false, .release);
    renderFrameTick();
}

/// #439 — PTY 출력이 ring 에 들어갔다는 통보. **PTY read thread 에서 불린다.**
///
/// `CFRunLoopSourceSignal` 과 `CFRunLoopWakeUp` 은 다른 스레드에서 불러도 되는 둘이라
/// (위 `CFRunLoopSourceContext` 주석) 여기서 바로 부른다. 실제 드레인 · 렌더는 main thread
/// 의 `outputWakePerform` 이 한다.
///
/// ⚠ **유휴일 때만 보낸다 (`g_frame_idle`). 이것이 없으면 폭포에서 크게 느려진다.**
///
/// `kCFRunLoopBeforeWaiting` 은 run loop 이 **잠들기 직전**에만 발생하는데, source 가 signal
/// 되어 있으면 run loop 은 처리할 일이 있다고 보아 잠들지 않는다. 그러면 #387 사양 A 의
/// [`idleDrainObserver`](이 파일의 `installIdleDrainObserver`) 가 돌지 못하고, 프레임 밖에서
/// 하던 드레인이 통째로 `renderFrameTick` 안으로 밀려든다. 실측 A/B 에서 폭포 중
/// `onrender` 총 시간이 **272 → 7212 ms** (회당 0.31 → 8.3 ms) 로 뛰었고 입력 지연이
/// **1.5 → 8.2 ms** 로 나빠졌다 (`render` · `drain` 총 시간은 둘 다 그대로였다 — 일이 는 게
/// 아니라 *자리가 바뀐* 것이다).
///
/// coalescing (`g_output_wake_pending`) 만으로는 못 막는다 — 프레임당 한 번만 보내도 그
/// 한 번이 `BeforeWaiting` 을 막기 때문이다 (그것도 실측으로 확인했다).
///
/// 그래서 **타이머가 이미 매 프레임 그리고 있으면 통보하지 않는다.** 그때는 통보가 할 일이
/// 없다 — 다음 vsync 가 어차피 즉시 집는다. 통보가 필요한 것은 *아무도 안 깨우는* 유휴뿐이다.
fn macOutputWake(_: ?*anyopaque) void {
    if (!g_frame_idle.load(.acquire)) return;
    const source = g_output_source orelse return;
    if (g_output_wake_pending.swap(true, .acq_rel)) return;
    CFRunLoopSourceSignal(source);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/// #728 — ring 이 차서 read thread 가 기다리기 시작했다는 통보. **PTY read thread 에서
/// 불린다.**
///
/// 폭포 중에는 `macOutputWake` 가 깨우지 않는다. 그래서 `idleDrainObserver` 가 ring 을 다
/// 비우고 run loop 이 잠들면 다음 vsync 까지 아무도 ring 을 비우지 않는다. 그동안 ring 이
/// 차면 read thread 는 기다리기만 한다 — 한 프레임에 들어오는 양보다 ring 이 작으면 처리량이
/// *ring 크기 × 주사율* 에 묶였다 (#728 실측: 256 KiB `plain` 이 120 Hz +79 % · 60 Hz +205 %).
///
/// **source 를 signal 하지 않고 `CFRunLoopWakeUp` 만 부른다.** signal 된 source 가 있으면
/// run loop 이 잠들지 않아 `kCFRunLoopBeforeWaiting` 이 오지 않는다 (`macOutputWake` 가
/// 폭포에서 멈추는 이유). 깨우기만 하면 run loop 은 처리할 source 없이 한 바퀴 돌고
/// 잠들기 직전에 `idleDrainObserver` 를 다시 부른다 — 그 observer 가 남은 출력이 있을 때
/// 스스로 쓰는 방법과 같다.
fn macOutputFull(_: ?*anyopaque) void {
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/// #255 Phase 2 — "그릴 게 생겼다" 신호 (main thread 전용, 입력/창 핸들러가 호출).
/// 이 플래그가 다음 frame 에 *render 작업을 할지* 를 가른다.
///
/// #770 — display link 가 유휴로 멈춰 있으면 다시 켠다. 그릴 것이 생기는 길은 전부 여기를
/// 지나야 한다 — 플래그만 세우면 다음 vsync 가 오지 않아 화면이 안 바뀐다.
fn requestRender() void {
    g_gate.request();
    wakeFrameClock();
}

/// #770 — 마감 타이머의 "꺼 둠" 시각 (초). 약 300 년 — 사실상 쏘지 않는다.
const WAKE_TIMER_FAR_S: f64 = 1.0e10;

/// #770 — display link 를 다시 켠다 (main thread). 이미 돌고 있으면 아무것도 안 한다.
fn wakeFrameClock() void {
    if (!g_frame_clock_paused) return;
    g_frame_clock_paused = false;
    setDisplayLinkPaused(false);
}

/// #770 — 유휴 프레임이 display link 를 멈춘다. `wake_in_ns` 는 시간에 걸린 일의 다음 마감
/// (`idleWakeInNs`) 이고, 있으면 그 시각에 타이머가 다시 켠다. `0` 이면 지금 할 일이 있으니
/// 멈추지 않는다.
///
/// 깨우는 길 (출력 통보 source · 마감 타이머) 중 하나라도 없으면 멈추지 않는다 — 멈추면
/// 다시 켤 길이 없어서다. 그때는 예전처럼 vsync 마다 돈다.
fn sleepFrameClock(wake_in_ns: ?u64) void {
    if (g_output_source == null or g_wake_timer == null or g_display_link == null) return;
    // #811 — 키 입력 직후다. 계속 돌면 vsync 마다 마감도 집으니 타이머를 맞출 필요가 없다.
    if (g_rt.nowMs() < g_frame_clock_hold_until_ms) return;
    if (wake_in_ns) |ns| {
        if (ns == 0) return;
        const secs = @as(f64, @floatFromInt(ns)) / @as(f64, std.time.ns_per_s);
        CFRunLoopTimerSetNextFireDate(g_wake_timer, CFAbsoluteTimeGetCurrent() + secs);
    } else {
        CFRunLoopTimerSetNextFireDate(g_wake_timer, CFAbsoluteTimeGetCurrent() + WAKE_TIMER_FAR_S);
    }
    if (g_frame_clock_paused) return;
    g_frame_clock_paused = true;
    setDisplayLinkPaused(true);
}

/// #811 — 키 입력이 왔다. display link 를 바로 켜고 `FRAME_CLOCK_INPUT_HOLD_MS` 동안 멈추지 않게
/// 한다. 에코보다 먼저 켜서, 오래 쉰 뒤 첫 키도 에코가 오는 동안 화면이 깨어날 시간을 번다.
/// 그리기는 요청하지 않는다 — 바뀐 것 없는 빈 프레임은 에코를 한 프레임 막는다 (#763).
fn holdFrameClockForInput() void {
    g_frame_clock_hold_until_ms = g_rt.nowMs() + FRAME_CLOCK_INPUT_HOLD_MS;
    wakeFrameClock();
}

fn setDisplayLinkPaused(paused: bool) void {
    const set_paused = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    set_paused(g_display_link, objc.sel("setPaused:"), paused);
}

/// #770 — 마감 타이머. display link 를 켜면 다음 vsync 의 `renderFrameTick` 이 마감된 일
/// (제목 반영 · 검색 시작 · blink · 자동 스크롤) 을 처리한다.
fn wakeTimerFire(_: CFRunLoopTimerRef, _: ?*anyopaque) callconv(.c) void {
    wakeFrameClock();
}

/// #770 — 유휴 프레임에서, 시간에 걸린 일의 다음 마감까지 남은 시간 (ns). `null` 이면 그런
/// 일이 없다 — 출력 · 입력 같은 사건이 깨울 때까지 자도 된다. 판정은 세 host 공통
/// (`frame_wake.idleWakeInNs`) 이고 macOS 는 키 반복을 OS 가 해서 넘기지 않는다.
fn idleWakeInNs() ?u64 {
    return frame_wake.idleWakeInNs(.{
        // 비활성 탭에만 출력이 남아 있어도 계속 돈다 — `idleDrainObserver` 는 활성 탭 화면이
        // 바뀌었을 때만 다시 깨우므로, 여기서 멈추면 그 출력이 다음 사건까지 남는다.
        .pending_output = g_session.hasPendingOutput(),
        .session_wake_ns = g_session.nextWakeInNs(),
        .now_ms = g_rt.nowMs(),
        .saw_blink_cell = if (g_renderer) |r| r.saw_blink_cell else false,
        // 드래그 선택이 창 밖에 머물러 있으면 40 ms 마다 스크롤한다 (#245).
        .autoscroll_next_ms = if (g_sel_autoscroll_dir != 0) g_sel_autoscroll_next_ms else null,
    });
}

/// #387 — 사양 A ("드레인 한 번이 UI 를 예산 이상 잡지 않는다") 의 macOS 쪽 구현.
///
/// `DRAIN_FRAME_BUDGET_NS` 는 `drainFrame` **한 번의 호출**에 걸리는 응답성 상한이고
/// 처리량 상한이 아니다. 그런데 드레인이 `renderFrameTick` (displayLink 콜백) 안에만 있으면
/// vsync 당 1 회로 묶여 duty 상한이 `예산 / 프레임간격` 이 된다 — **화면 주사율이 처리량을
/// 결정**한다 (Windows 실측, 당시 예산 8 ms: 60 Hz 48 % · 120 Hz 88 %). Linux 는 드레인이
/// poll loop 에 있어 주사율과 무관하다 (`cjk` duty 가 60 · 120 Hz 에서 77.8 / 77.9 %).
///
/// `kCFRunLoopBeforeWaiting` 은 run loop 이 잠들기 직전이라 **입력 · displayLink source 가
/// 모두 처리된 뒤**다. 즉 Windows 의 `PeekMessage` 가 빈 순간과 같은 의미이고, 입력과 렌더가
/// 항상 이 드레인보다 우선한다. 드레인 한 번은 예산을 넘지 않으므로 입력 지연 상한도 그대로다.
///
/// **스핀하지 않는 근거**: `drainOutputForRender` 가 참이면 실제로 파싱했거나 ring 에 남아
/// 있다는 뜻이고 (`drainOutputChunk` 은 `output_ring.pop() == 0` 이면 false), 남아 있으면
/// 다음 호출이 반드시 진행한다. ring 이 비면 참이 안 나와 `CFRunLoopWakeUp` 을 부르지 않고
/// 그대로 잠들어 **#255 의 유휴 절전이 유지**된다.
fn idleDrainObserver(_: CFRunLoopObserverRef, _: CFOptionFlags, _: ?*anyopaque) callconv(.c) void {
    if (!g_session.drainOutputForRender()) return;
    // 렌더는 여기서 하지 않는다 — 게이트만 열고 실제 그리기는 다음 vsync 의
    // `renderFrameTick` 이 한다 (displayLink 의 규칙적 cadence 를 깨지 않기 위해).
    requestRender();
    // 남은 출력이 있으니 잠들지 말고 한 번 더 돌게 한다. 이 호출이 없으면 다음 vsync 까지
    // 기다려서 프레임당 1 회로 되돌아간다 — 즉 이 줄이 사양 A 의 핵심이다.
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/// render tick. 윈도우 hidden 이거나 renderer 미초기화면 skip. cell_w/h 는
/// font 가 측정한 pixel 단위 (Retina backing scale 이미 적용됨).
fn renderFrameTick() void {
    // #473 · #481 ② — 대기 중이던 키 · 출력이 이 프레임까지 기다린 시간 (Windows 의
    // 같은 자리와 대응). macOS 는 구조가 Windows 와 같은데 (게이트 → CADisplayLink)
    // 실측 값이 반 프레임을 안 따라서, 그 이유를 이 계측이 가른다 (#473 코멘트).
    perf.noteFrameTick();

    // Per-tab PTY exit 처리 — 마지막 탭이 정리되면 NSApp.terminate (이번 frame
    // 은 더 진행 안 함).
    if (drainExitedTabs()) return;

    // #160 — onrender(프레임 tick 전체) 계측. Windows app_controller 동등.
    const onrender_t0 = perf.now();
    defer perf.addTimed(&perf.onrender, onrender_t0);

    // #245 — drag-select auto-scroll tick (포인터가 grid 경계 밖에 머물면 연속).
    // 스크롤했으면 이번 frame 강제 렌더.
    const did_autoscroll = maybeAutoScrollSelectionMac();

    // #255 Phase 2 / #269 — 모든 탭 output ring을 공통 예산 안에서 drain + parse.
    // 반환값은 활성 탭 본문 또는 어느 탭이든 제목이 바뀌어 현재 화면 redraw가
    // 필요한지 나타낸다. 비활성 탭 본문만 바뀌면 parse하되 GPU render는 생략한다.
    const had_output = g_session.drainOutputForRender();
    // 렌더 게이트: ① PTY 출력 ② 로컬 UI 변화(`requestRender`) ③ autoscroll
    // ④ blink 위상 전환 (#376).
    //
    // #770 — 예전에는 조합 (preedit) 이 열려 있는 동안 매 vsync 그렸다 (`g_preedit_len > 0`).
    // 그리기 요청 게이트가 생기기 전 (#245 시절 `renderTimerFire`) 의 잔재다. #763 이 조합 표시가
    // 바뀌는 자리마다 `requestRender` 를 부르게 해서 더 필요 없고, 남겨 두면 한글을 치는 동안
    // display link 가 멈추지 못하고 120 fps 로 그린다.
    //
    // #887 — 이유를 모두 게이트에 넣는다 (`frame_gate.zig`, 세 host 공통). blink 는 위상이
    // 뒤집힌 그 프레임에만, 직전 프레임에 blink 셀이 실제로 보였을 때만 연다 (#376).
    const want_render = g_gate.tick(.{
        .had_output = had_output,
        .now_ms = g_rt.nowMs(),
        .saw_blink_cell = if (g_renderer) |r| r.saw_blink_cell else false,
        .force = did_autoscroll,
    });
    if (!want_render) {
        // 변화 없음(idle) → 비싼 render 작업(GPU encode/present) skip. displayLink
        // 는 계속 돌므로 다음 출력/입력은 다음 frame 이 즉시 잡는다(별도 wake 불필요).
        // 단 show 직후 화면 표시(합성)가 확정되기 *전* 이면 skip 하지 않고 정적
        // 내용이라도 계속 그려 합성 완료시킨다 — 합성 전 1프레임만 그리고 멈추면 빈
        // 화면(#252 의 근본). presentedTime(결정적 신호, 매직넘버 없음)으로 표시
        // 확정되면 그때부터 idle skip 시작.
        if (mac_renderer.frameWasPresented()) {
            perf.incExtra(&perf.onrender); // #255 — idle skip frame (render 안 함).
            // #439 — 이 프레임에 그릴 것이 없었다 = 유휴다. 다음 PTY 출력은 통보로 깨워야
            // 화면에 빨리 닿는다 (`macOutputWake`).
            g_frame_idle.store(true, .release);
            // #770 — 할 일이 없으면 다음 마감까지 display link 를 멈춘다. ghostty 의
            // `syncDisplayLink` (`should_run = visible and (cells_rebuilt or animation)`) 와 같은 원칙이다.
            sleepFrameClock(idleWakeInNs());
            return;
        }
        // 표시 미확정 → fall through 해 한 프레임 더 그림(present handler 재부착).
    } else {
        g_gate.begin();
    }
    // #439 — 여기부터는 실제로 그린다 = 타이머가 이미 화면을 몰고 있다. 통보를 멈춘다.
    g_frame_idle.store(false, .release);
    // #770 — 일을 한 프레임이면 다음 vsync 도 돈다 (이어지는 출력은 통보 없이 vsync 가 집는다 —
    // `macOutputWake` 는 유휴일 때만 깨운다). 출력 통보 · 탭 종료로 멈춘 채 들어온 경우도 여기서 켠다.
    wakeFrameClock();

    if (!g_visible) return;
    if (g_renderer == null) return;
    const tab = g_session.activeTab() orelse return;

    // #117 — 활성 탭이 viewport 에 보이도록 scroll 갱신. drag / 사용자 화살표
    // override 중에는 skip.
    if (!g_drag.active and !g_tab_scroll_user_override) ensureActiveTabVisible();
    const cell_w_px: i32 = @intCast(g_renderer.?.font.cell_width_px);
    const cell_h_px: i32 = @intCast(g_renderer.?.font.cell_height_px);
    const pad_px: i32 = ui_metrics.scaledPx(i32, TERMINAL_PADDING_PT, g_renderer.?.scale);

    // 탭 제목 stack-allocated slice. 매 프레임 만들지만 alloc 없음. session_core
    // .MAX_TABS = 32 한도와 일치 (cross-platform 동등, Windows 도 [32]).
    var titles_buf: [session_core.MAX_TABS][]const u8 = undefined;
    const tab_count = @min(g_session.count(), titles_buf.len);
    for (g_session.tabs.items[0..tab_count], 0..) |group, i| {
        // #483 3단계 — 탭바 제목은 그 탭의 활성 pane 의 것.
        const t = group.activeTab();
        titles_buf[i] = t.title[0..t.title_len];
    }
    const titles = titles_buf[0..tab_count];

    // IME preedit (`g_preedit_buf`) — cell grid 의 cursor 위치 inline overlay.
    //
    // #646 — 검색바가 포커스를 가지면 같은 버퍼를 **검색 입력칸 안**에 그린다. 조합이
    // 보이는 자리는 하나여야 하므로 목적지를 여기서 가른다.
    const search_focused_now = searchFocused();
    const cell_preedit: []const u8 =
        if (!search_focused_now and g_preedit_len > 0 and !g_hanja_candidate_active)
            g_preedit_buf[0..g_preedit_len]
        else
            &.{};
    const search_preedit: []const u8 =
        if (search_focused_now and g_preedit_len > 0) g_preedit_buf[0..g_preedit_len] else &.{};

    g_renderer.?.renderTabBar(
        titles,
        g_session.active_tab,
        tab.terminal.colors.background.get(),
        g_drag.view(),
        g_tab_scroll_x_px,
        tabBarLayout(),
        g_tab_hover,
    );
    // #483 5단계 — 활성 탭의 pane 마다 `drawPane` (`TabGroup.layout` 순서 — 최대화면 하나). rect 는
    // 탭바를 뺀 영역을 트리로 나눈 것 (pane 하나면 2단계와 같은 값). scrollbar 폭 · thumb 최소 높이는
    // 이전과 같은 `scaledPxF` 값 (f32).
    const r_scale = g_renderer.?.scale;
    const group = g_session.activeGroup().?;
    const area = paneAreaMac();
    const m = paneMetricsMac();
    var rect_buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
    const lay = group.layout(area, m, &rect_buf);
    var active_rect: ?pane_layout.Rect = null;
    // #646 — 검색바가 맨 아랫줄 (프롬프트) 을 가리지 않도록 활성 pane 격자의 아래 가장자리를
    // 잰다. `rect.h` 가 아니라 **줄 수 × 셀 높이**인 이유는, 격자가 pane 높이에 딱 안 떨어져
    // 아래에 한 줄이 안 되는 자투리가 남기 때문이다.
    var active_grid_bottom_px: ?i32 = null;
    // #675 — 검색바는 활성 pane 의 오른쪽 아래에 뜬다. 그 pane 의 사각형.
    var active_pane_px: ?pane_layout.Rect = null;
    for (lay) |pr| {
        const t = group.panes[pr.pane].?;
        const is_active = pr.pane == group.active_pane;
        if (is_active) {
            active_pane_px = pr.rect;
            active_grid_bottom_px = pr.rect.y + pad_px + @as(i32, @intCast(t.terminal.rows)) * cell_h_px;
        }
        // 최대화 중이면 pane 하나여도 넘긴다 — 네 변 amber 가 최대화 표시다 (2026-08-27 결정 A).
        if (is_active and (lay.len > 1 or group.zoomed != null)) active_rect = pr.rect;
        g_renderer.?.drawPane(.{
            .terminal = &t.terminal,
            .state = &t.render_state,
            .rect = pr.rect,
            .cell_w = cell_w_px,
            .cell_h = cell_h_px,
            .pad = pad_px,
            .scrollbar_w = ui_metrics.scaledPxF(ui_metrics.SCROLLBAR_W_PT, r_scale),
            .scrollbar_min_thumb_h = ui_metrics.scaledPxF(ui_metrics.SCROLLBAR_MIN_THUMB_H_PT, r_scale),
            // 단일 탭의 컨트롤 스트립 (#329) 아래로 track 을 내린다 — 오른쪽 위 pane 만.
            .scrollbar_top_inset = paneScrollbarTopInsetMac(pr.rect, area),
            // IME 조합 글자는 키보드가 가는 pane (활성) 에만.
            .preedit_utf8 = if (is_active) cell_preedit else &.{},
            .search = &t.search,
            // #647 — hover 는 창에 하나뿐이라 활성 pane 에만 싣는다.
            .link_hover = if (is_active) &g_link_hover else null,
            .is_active = is_active,
            // #376 — 위쪽 게이트가 이미 구한 위상을 그대로 내린다. 렌더러가 시계를 다시
            // 읽으면 500 ms 경계에서 둘이 갈릴 수 있다.
            .blink_faint = g_gate.blink_phase,
        });
    }
    // 분할선 · amber · 드래그 고스트 (Linux 와 같은 규칙). 고스트는 트리 복사본에 놓아 본 자리 —
    // 스냅 · 최소 크기 판정을 실제 놓기와 같은 함수가 한다.
    var sep_buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
    const seps = group.separators(area, m, &sep_buf);
    var ghost: ?pane_layout.Rect = null;
    if (g_sep_drag) |d| {
        var trial = group.tree;
        if (trial.setSeparatorPx(d.node, d.px, area, m) != null) {
            var gbuf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
            for (pane_layout.separators(&trial, area, m, &gbuf)) |s| {
                if (s.node == d.node) ghost = s.rect;
            }
        }
    }
    // #646 — 이번 프레임의 검색바 배치를 재서 **남겨 둔다.** 마우스 히트 테스트가 그린 것과
    // 같은 사각형을 봐야 하는데, 격자 바닥은 pane 배치를 돌아야 나오는 값이라 마우스 경로에서
    // 다시 구하면 어긋날 여지가 생긴다.
    g_search_geom = searchGeometry(group.activeTab(), r_scale, active_pane_px orelse area, active_grid_bottom_px);

    g_renderer.?.drawPaneChrome(seps, area, active_rect, ghost, group.zoomed != null);
    g_renderer.?.endFrame(
        .{
            .open = g_command_menu_open,
            .hover = g_command_menu_hover,
            .focused = g_command_menu_focus,
            .first_visible = g_command_menu_first,
            .fullscreen_workarea = g_fullscreen_mode == .workarea,
        },
        &g_menu_hints,
        // #646 — 검색바는 활성 pane 의 상태를 비춘다.
        search_bar.uiFrom(
            &group.activeTab().search,
            search_preedit,
            search_focused_now,
            g_search_hover,
            @as(f32, @floatFromInt(g_renderer.?.tab_font.cell_width_px)) / r_scale,
            g_search_geom,
        ),
    );
    // #769 — 표시 대상이 다 잡혀 있어 렌더러가 이 프레임을 미뤘다. 게이트는 위에서 이미 닫았으니
    // 다시 열어야 다음 vsync 가 그린다 (display link 는 이 프레임에서 이미 켜져 있다).
    if (g_renderer.?.takeFrameDeferred()) {
        g_gate.notDrawn();
        wakeFrameClock();
    }

    // #255 · #591 — 예전에는 "이번 frame 에 처음 본 글리프는 다음 frame 에 올라간다" (2-frame)
    // 라 atlas 가 dirty 면 한 frame 을 더 요청했다. 이제 `endFrame` 이 본문 · 탭 atlas 를 모두
    // draw **앞에** 올리므로 처음 본 글리프도 같은 frame 에 보이고, 그 재요청은 필요 없다.
}

/// CGEventTap 생성 + run loop source 등록 + 활성화.
///
/// #909 — 권한이 없으면 두 권한을 macOS 에 요청하고, 안내 다이얼로그를 띄우고, **끝내지
/// 않고** 권한이 켜지기를 기다린다 (`startPermissionPoll`). 켜지면 그 자리에서 tap 을
/// 만든다. #510 때는 안내를 닫으면 종료했는데, 그러면 우리 안내 아래에 가려진 macOS 의
/// 권한 창이 답을 받기 전에 앱이 끝나 **두 목록 어디에도 TildaZ 가 남지 않았다** —
/// 사용자는 `+` 로 앱을 찾아 넣어야 했다 (2026-12-10 v0.11.0 실기).
fn installEventTap() !void {
    // active CGEventTap 은 두 권한이 모두 필요: Input Monitoring (preflight) +
    // Accessibility (이벤트 consume / 변조). 한쪽만 있으면 CGEventTapCreate 가
    // null 반환.
    const has_input = CGPreflightListenEventAccess();
    const has_ax = AXIsProcessTrusted();
    if (!has_input or !has_ax) {
        if (!has_input) _ = CGRequestListenEventAccess();
        if (!has_ax) requestAccessibilityPrompt();
        // 다이얼로그로 사용자에게 안내 + 로그 한 줄. stdout 으로 안 찍어 — 사용자가
        // .app 으로 띄우면 stdout 안 보고 다이얼로그를 봐야 함.
        var hotkey_buf: [64]u8 = undefined;
        const hotkey = config.hotkeyDisplay(&hotkey_buf, g_config.hotkey);
        const ax_label = accessibilityPermissionLabel();
        var msg_buf: [2048]u8 = undefined;
        const msg = std.mem.print(
            &msg_buf,
            messages.macos_permission_required_format,
            .{
                hotkey,
                ax_label,
                ax_label,
                if (has_input) messages.permission_status_granted else messages.permission_status_missing,
                ax_label,
                if (has_ax) messages.permission_status_granted else messages.permission_status_missing,
            },
        ) catch messages.macos_permission_required_fallback_msg;

        log.appendLine("perm", "missing — input_monitoring={s} accessibility={s}", .{
            if (has_input) "OK" else "missing",
            if (has_ax) "OK" else "missing",
        });
        // #249 — installEventTap 은 `[NSApp run]` *전* 에 호출된다. 이 시점에 곧장
        // showInfo 를 부르면 run loop 가 없어 활성화(activateIgnoringOtherApps)가
        // 적용 안 되고 alert 가 key window 가 못 돼 키보드를 못 받는다. 그래서
        // main queue 로 dispatch 해 run loop 시작 *후* 에 띄운다 — 그때는 앱이
        // active 가 돼 런타임 다이얼로그와 똑같이 key 를 얻는다 (실측 확인).
        g_perm_msg_len = @min(msg.len, g_perm_msg_buf.len);
        @memcpy(g_perm_msg_buf[0..g_perm_msg_len], msg[0..g_perm_msg_len]);
        startPermissionPoll();
        dispatch_async_f(&_dispatch_main_q, null, showPermDialogTrampoline);
        return;
    }

    try createAndRegisterEventTap(true);
}

/// #909 — 기기 제어 (Accessibility) 권한을 "물어보기" 로 요청한다. macOS 가 TildaZ 를 그
/// 목록에 넣고 자기 안내 창을 띄운다. 반환값은 보지 않는다 (알림이 비동기라서다).
fn requestAccessibilityPrompt() void {
    const keys = [_]?*const anyopaque{kAXTrustedCheckOptionPrompt};
    const values = [_]?*const anyopaque{kCFBooleanTrue};
    const options = CFDictionaryCreate(
        null,
        &keys,
        &values,
        keys.len,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks,
    ) orelse {
        log.appendLine("perm", "accessibility prompt skipped — could not build the options", .{});
        return;
    };
    defer CFRelease(options);
    _ = AXIsProcessTrustedWithOptions(options);
}

/// 권한이 켜지기를 기다리는 타이머 (#909). 1 초마다 `permissionPollFire` 가 돈다.
var g_perm_timer: CFRunLoopTimerRef = null;
const PERM_POLL_INTERVAL_S: f64 = 1.0;

/// 공통 모드에 붙여서 우리 안내 다이얼로그가 떠 있는 동안 (modal) 에도 돈다.
fn startPermissionPoll() void {
    if (g_perm_timer != null) return;
    g_perm_timer = CFRunLoopTimerCreate(
        null,
        CFAbsoluteTimeGetCurrent() + PERM_POLL_INTERVAL_S,
        PERM_POLL_INTERVAL_S,
        0,
        0,
        &permissionPollFire,
        null,
    );
    if (g_perm_timer == null) {
        log.appendLine("perm", "permission poll timer creation failed — restart TildaZ after granting", .{});
        return;
    }
    CFRunLoopAddTimer(CFRunLoopGetMain(), g_perm_timer, kCFRunLoopCommonModes);
}

/// 기기 제어 권한이 생기면 tap 만들기를 시도한다. 입력 모니터링은 `CGPreflightListenEventAccess`
/// 대신 **tap 이 실제로 만들어지는지**로 판정한다 — 그 확인 함수는 결과가 프로세스 안에 남아
/// 늦게 바뀔 수 있다 (#902). 두 권한이 다 없으면 `CGEventTapCreate` 가 null 을 돌려준다.
fn permissionPollFire(_: CFRunLoopTimerRef, _: ?*anyopaque) callconv(.c) void {
    if (!AXIsProcessTrusted()) return;
    createAndRegisterEventTap(false) catch return;
    CFRunLoopTimerInvalidate(g_perm_timer);
    CFRelease(g_perm_timer);
    g_perm_timer = null;
    log.appendLine("perm", "granted — global hotkey active", .{});
}

/// CGEventTapCreate + run loop source 등록 + Enable. Permission preflight 는
/// 호출자 (`installEventTap` 또는 recreate path) 가 책임. 실패 시 module-level
/// `g_event_tap` / `g_runloop_source` 는 null 인 채로 남음. `log_failure` 가 false 면 tap 을
/// 못 만든 것을 로그에 남기지 않는다 — 권한을 기다리며 1 초마다 시도하는 자리 (#909) 다.
fn createAndRegisterEventTap(log_failure: bool) !void {
    const mask: u64 = @as(u64, 1) << @as(u6, @intCast(kCGEventKeyDown));
    g_event_tap = CGEventTapCreate(
        kCGSessionEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        eventTapCallback,
        null,
    );
    if (g_event_tap == null) {
        if (log_failure) log.appendLine("hotkey", "CGEventTapCreate failed — permissions may need to be renewed", .{});
        return error.TapCreateFailed;
    }

    g_runloop_source = CFMachPortCreateRunLoopSource(null, g_event_tap, 0);
    if (g_runloop_source == null) {
        CFMachPortInvalidate(g_event_tap);
        CFRelease(@ptrCast(g_event_tap));
        g_event_tap = null;
        return error.RunLoopSourceFailed;
    }

    CFRunLoopAddSource(CFRunLoopGetMain(), g_runloop_source, kCFRunLoopCommonModes);
    CGEventTapEnable(g_event_tap, true);
}

/// CGEventTapEnable(true) 만으로 안 살아나는 OS-invalidated tap 을 destroy
/// 후 새로 만들어 등록. 콜백 안에서 자기 자신을 invalidate 하면 안 되므로
/// `dispatch_async_f` 로 main run loop 다음 turn 에서 호출되도록 dispatch.
/// (#152)
fn recreateEventTap() void {
    if (g_runloop_source != null) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), g_runloop_source, kCFRunLoopCommonModes);
        CFRelease(@ptrCast(g_runloop_source));
        g_runloop_source = null;
    }
    if (g_event_tap != null) {
        CFMachPortInvalidate(g_event_tap);
        CFRelease(@ptrCast(g_event_tap));
        g_event_tap = null;
    }
    createAndRegisterEventTap(true) catch |err| {
        log.appendLine("hotkey", "recreateEventTap failed: {s}", .{@errorName(err)});
        return;
    };
    log.appendLine("hotkey", "CGEventTap recreated", .{});
}

/// `dispatch_async_f` 트램폴린 — context 무시하고 recreateEventTap 호출.
fn recreateEventTapTrampoline(_: ?*anyopaque) callconv(.c) void {
    recreateEventTap();
}

/// `dispatch_async_f` 트램폴린 — run loop 시작 후 권한 안내 다이얼로그 표시 (#249).
/// 인자를 못 받아 메시지는 module-level `g_perm_msg_buf` 에서 읽는다.
///
/// #909 — **닫아도 끝내지 않는다.** #510 은 여기서 종료했다 (부를 수 없는 드롭다운은 쓸모가
/// 없다는 이유였다). 그런데 이 안내는 macOS 자기 권한 창 위에 뜨고, 안내를 닫자마자 앱이
/// 끝나면 그 창이 답을 받지 못해 권한 목록에 TildaZ 가 아예 남지 않았다. macOS 는 Windows ·
/// Linux 와 달리 실행 중에 권한이 켜지므로, 끝내는 대신 `permissionPollFire` 가 기다렸다가
/// hotkey 를 켠다.
fn showPermDialogTrampoline(_: ?*anyopaque) callconv(.c) void {
    dialog.showInfo(g_rt, messages.macos_permission_required_title, g_perm_msg_buf[0..g_perm_msg_len]);
}

/// CGEventTap 콜백 — keycode + modifier 검사해서 config.hotkey 면
/// \"이벤트 삼킴\" (null 반환), 아니면 그대로 passthrough (event 반환). Cmd+Q 는
/// #153 에서 뺐다 — 우리 창이 key 일 때 `[keys]` 의 `quit` 으로 받는다 (#713).
///
/// macOS 가 tap 을 timeout / user-input race 로 자동 비활성화하면 special
/// event type 이 들어옴 (#146). 처리 안 하면 다시 활성화 안 되어 F1 hotkey
/// 영원히 안 옴 — 다른 앱으로 focus 갔다 돌아왔을 때 흔히 재현.
///
/// 1차 시도: `CGEventTapEnable(true)` 로 re-enable (단발 timeout 대부분 OK).
/// 짧은 시간 (REPEAT_WINDOW_MS) 안에 disable 이 반복되면 OS 가 tap 을 truly
/// invalidate 한 케이스 (#152) — `Enable(true)` 가 boolean 성공처럼 리턴해도
/// events 안 옴. tap 을 destroy + recreate 해야 살아남. 콜백 안에서 invalidate
/// 하면 안 되므로 main queue 로 dispatch.
fn eventTapCallback(
    _: ?*anyopaque,
    event_type: CGEventType,
    event: CGEventRef,
    _: ?*anyopaque,
) callconv(.c) CGEventRef {
    if (event_type == kCGEventTapDisabledByTimeout or event_type == kCGEventTapDisabledByUserInput) {
        const REPEAT_WINDOW_MS: i64 = 30_000;
        const now_ms = g_rt.nowMs();
        const recent = (now_ms - g_last_tap_disable_ms) < REPEAT_WINDOW_MS;
        g_last_tap_disable_ms = now_ms;
        if (recent) {
            log.appendLine("hotkey", "CGEventTap disabled (type={d}) — repeat within {d}s, scheduling recreate", .{ event_type, @divTrunc(REPEAT_WINDOW_MS, 1000) });
            dispatch_async_f(&_dispatch_main_q, null, recreateEventTapTrampoline);
        } else {
            log.appendLine("hotkey", "CGEventTap disabled (type={d}) — re-enabling", .{event_type});
            if (g_event_tap != null) CGEventTapEnable(g_event_tap, true);
        }
        return event;
    }
    const keycode_i64 = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    const flags = CGEventGetFlags(event);
    const mods = flags & kCGEventFlagsAllModifiers;
    const keycode: u32 = @intCast(keycode_i64);

    // 단축키 입력 dialog 동안에는 기존 worker 의 hotkey 를 통과시켜 local
    // NSEvent monitor 가 실제 조합을 받게 한다.
    if (@import("../hotkey_capture/macos.zig").isSuspended()) return event;

    // 사용자 toggle hotkey (config.hotkey).
    if (keycode == g_config.hotkey.keycode and mods == g_config.hotkey.modifiers) {
        toggleWindow();
        return null;
    }

    // Cmd+Q 글로벌 가로채기는 #153 에서 제거. `quit` 은 우리 창이 key 일 때
    // `tildazPerformKeyEquivalent` 가 `[keys]` 로 받는다 (#713). TildazWindow 가
    // `canBecomeKeyWindow` YES override 라 borderless 여도 key 가 된다. 글로벌 hook 이 있던 시절엔 다른 앱이
    // frontmost 일 때 Cmd+Q 가 그 앱이 아니라 tildaz 종료 dialog 를 띄우는
    // 버그가 있었음.

    return event; // passthrough.
}

/// 현재 메인 스크린의 dock rect 를 `g_config` 의 `dock_position` / `width` /
/// `height` / `offset` 으로 계산해 윈도우에 적용. macOS 좌표계는
/// **bottom-up** — top dock 은 y = (usable max y) - h.
///
/// Dock 처리:
///   - `visibleFrame` 은 메뉴바 + (보이는) Dock 을 뺀 영역.
///   - Dock 자동 숨김 모드 (또는 좌/우/우측 dock) 면 visibleFrame.minY 가
///     frame.minY 와 거의 같아짐 (4pt 미만의 reserved sliver 제외). 그 경우
///     사용자가 \"화면 끝까지 와 줘\" 라고 지정했으므로 frame.minY 까지 사용.
///   - 메뉴바는 어떤 경우에도 회피해야 하므로 `frame.maxY - visibleFrame.maxY`
///     만큼 위쪽을 빼고 사용.
/// #240 — drop-down 이 뜰 스크린 = 마우스 커서가 있는 스크린 (drop-down 표준 UX,
/// SPEC §1 '표시 모니터'). `NSScreen.mainScreen` 은 키 윈도우/메뉴바 스크린이라 공식적으론
/// 커서 모니터가 아님 (Windows `MonitorFromPoint(GetCursorPos)` / Linux current_monitor 동등).
/// `NSEvent.mouseLocation`(global, NSScreen.frame 과 같은 좌표 공간)을 포함하는 NSScreen 을
/// 찾고, 없으면 mainScreen fallback. 경계는 half-open [origin, origin+size) — 두 모니터
/// 인접 경계에서 한쪽만 claim.
/// 창의 배율 (`backingScaleFactor`). 0 이하면 null — 창이 어느 화면에도 없을 때다 (#859).
/// Apple 문서는 그 경우를 적지 않았지만 SDL · GTK 가 실제로 0 을 받았다
/// (SDL bug 4822 · GTK quartz `get_scale_factor` NULL 검사).
fn windowBackingScale() ?f64 {
    const backing = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
    const s = backing(g_window, objc.sel("backingScaleFactor"));
    return if (s > 0) s else null;
}

fn screenForCursor() objc.id {
    const NSScreen = objc.getClass("NSScreen");
    const NSEvent = objc.getClass("NSEvent");
    const mouseLoc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) NSPoint);
    const cursor = mouseLoc(NSEvent, objc.sel("mouseLocation"));

    const getScreens = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const screens = getScreens(NSScreen, objc.sel("screens"));
    if (screens != null) {
        const countMsg = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) u64);
        const objAt = objc.objcSend(fn (objc.id, objc.SEL, u64) callconv(.c) objc.id);
        const getRect = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
        const n = countMsg(screens, objc.sel("count"));
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            const s = objAt(screens, objc.sel("objectAtIndex:"), i) orelse continue;
            const f = getRect(s, objc.sel("frame"));
            if (cursor.x >= f.origin.x and cursor.x < f.origin.x + f.size.width and
                cursor.y >= f.origin.y and cursor.y < f.origin.y + f.size.height)
            {
                return s;
            }
        }
    }
    const mainScreen = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    return mainScreen(NSScreen, objc.sel("mainScreen"));
}

/// [#506](https://github.com/ensky0/tildaz/issues/506) — `repositionWindow` 와
/// `guardRequestedGridFits` 가 **같은 화면 기준**을 쓰도록 뽑은 계산. 두 곳이 각자 dock
/// 판정을 하면 기준이 갈려 "판정은 통과했는데 창이 안 맞는" 상태가 생긴다 (AGENTS.md 의
/// single definition).
const ScreenArea = struct {
    /// visibleFrame 의 x / width — 좌·우 dock 은 visibleFrame 이 이미 빼 준다.
    sx: f64,
    sw: f64,
    /// 메뉴바는 항상 빼고 dock 은 보일 때만 뺀 세로 영역.
    usable_min_y: f64,
    usable_max_y: f64,
    usable_height: f64,
    /// fullscreen 모드가 그대로 쓰는 원본 rect.
    frame: NSRect,
    visible: NSRect,
};

fn screenUsableArea() ?ScreenArea {
    const screen = screenForCursor() orelse return null;

    // arm64 macOS 의 NSRect 반환은 일반 레지스터 ABI — stret variant 불필요.
    const getRectSel = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) NSRect);
    const visible = getRectSel(screen, objc.sel("visibleFrame"));
    const frame = getRectSel(screen, objc.sel("frame"));

    // Dock 이 화면 하단에 보이고 있는지 추정. 자동 숨김 모드는 4pt 정도의
    // \"reserved sliver\" 가 visibleFrame 에 남는 경우가 있어 임계값 10pt.
    const dock_bottom_height = visible.origin.y - frame.origin.y;
    const dock_visible_at_bottom = dock_bottom_height >= 10.0;

    // 사용 가능한 세로 영역 — 메뉴바는 항상 빼고, Dock 은 보일 때만 빼기.
    const usable_max_y = visible.origin.y + visible.size.height; // = frame.maxY - menubarH
    const usable_min_y = if (dock_visible_at_bottom) visible.origin.y else frame.origin.y;

    return .{
        // 가로는 visibleFrame 그대로 — 좌/우 dock 의 경우 visibleFrame.width 가
        // 자동으로 줄어 있음.
        .sx = visible.origin.x,
        .sw = visible.size.width,
        .usable_min_y = usable_min_y,
        .usable_max_y = usable_max_y,
        .usable_height = usable_max_y - usable_min_y,
        .frame = frame,
        .visible = visible,
    };
}

/// #506 — `-size` 요청을 이 화면에서 지킬 수 있는지. Linux 의 같은 이름 함수와 같은
/// 규칙이다 — **탭바를 포함해 재고**, 못 지키면 실행하지 않는다. 탭바를 미리 넣는 이유는
/// `ui_metrics.gridFitsScreen` 주석에 있다.
///
/// **boot 에서 한 번만 부른다.** 실행 중에 다른 모니터로 옮겼다고 이미 돌고 있는 터미널을
/// 죽이는 것은 이 가드의 일이 아니다 — 막으려는 것은 *처음부터 성립하지 않는 측정* 이다.
fn guardRequestedGridFits() void {
    const want = g_run_opts.grid orelse return;
    if (g_renderer == null) return;
    const r = &g_renderer.?;
    const area = screenUsableArea() orelse return;

    const backing = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
    const scale = backing(g_window, objc.sel("backingScaleFactor"));
    const scale_f: f32 = @floatCast(scale);
    // 화면은 pt, viewport 는 physical px 이다 — `repositionWindow` 가 창 크기를 정할 때
    // 쓰는 것과 같은 scale 로 맞춰야 판정과 실제 창이 어긋나지 않는다.
    const screen_w_px: i64 = @intFromFloat(@floor(area.sw * scale));
    const screen_h_px: i64 = @intFromFloat(@floor(area.usable_height * scale));

    const fit = ui_metrics.gridFitsScreen(
        want.cols,
        want.rows,
        ui_metrics.scaledPx(i64, TERMINAL_PADDING_PT, scale_f),
        ui_metrics.scaledPx(i64, ui_metrics.SCROLLBAR_W_PT, scale_f),
        // **탭 수와 무관한** 탭바 높이 — 이 시점엔 탭이 아직 없어서 `tabBarHeightPx` 는
        // 0 을 내지만, 사용자는 언제든 탭을 둘로 만든다.
        ui_metrics.tabBarHeightPx(scale_f),
        r.font.cell_width_px,
        r.font.cell_height_px,
        screen_w_px,
        screen_h_px,
    );
    if (fit.fits) return;
    run_options.exitSizeDoesNotFit(want, fit.needed_w, fit.needed_h, screen_w_px, screen_h_px);
}

/// #506 — 탭 수가 1↔2 로 바뀌었을 때의 geometry 재동기화.
///
/// 평소에는 창 크기가 그대로이므로 격자만 다시 계산하면 된다. `-size` 는 반대다 —
/// **격자가 기준**이라 탭바가 생긴 만큼 창을 키워야 요청 격자가 유지되므로, 창 위치 ·
/// 크기부터 다시 잡는 전체 경로 (`syncGeometryAfterScreenChange`) 를 탄다. 그 함수가
/// `repositionWindow` → layer / drawable → renderer viewport → 모든 탭 resize 를 한 번에
/// 한다.
fn syncGeometryAfterTabCountChange() void {
    if (g_run_opts.grid != null) {
        syncGeometryAfterScreenChange();
        return;
    }
    syncTerminalGeometry();
}

fn repositionWindow() void {
    const area = screenUsableArea() orelse return;
    const visible = area.visible;
    const frame = area.frame;
    const usable_max_y = area.usable_max_y;
    const usable_min_y = area.usable_min_y;
    const usable_height = area.usable_height;
    const sw = area.sw;
    const sx = area.sx;

    const width_percent: f64 = @floatCast(g_config.width_percent);
    const height_percent: f64 = @floatCast(g_config.height_percent);
    const offset_percent: f64 = @floatCast(g_config.offset_percent);

    var w = sw * width_percent / 100.0;
    var h = usable_height * height_percent / 100.0;

    // #382 — `-size COLSxROWS` 는 config 의 퍼센트를 무시하고 **셀 개수**로 창을 만든다.
    // 셀 크기는 폰트 metrics 에서 나오므로 renderer 초기화 뒤에만 계산할 수 있다. 그
    // 전에 불린 호출은 퍼센트로 두고 (창이 잠깐 다른 크기로 뜬다), 초기화 직후 이 함수를
    // 다시 불러 맞춘다 — `run()` 의 renderer init 뒤 블록이 그 일을 한다.
    if (g_run_opts.grid) |want| {
        if (g_renderer) |r| {
            const backing = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) f64);
            const scale = backing(g_window, objc.sel("backingScaleFactor"));
            const scale_f: f32 = @floatCast(scale);
            const vp = ui_metrics.viewportForGrid(
                want.cols,
                want.rows,
                ui_metrics.scaledPx(i64, TERMINAL_PADDING_PT, scale_f),
                ui_metrics.scaledPx(i64, ui_metrics.SCROLLBAR_W_PT, scale_f),
                tabBarHeightPx(scale_f),
                r.font.cell_width_px,
                r.font.cell_height_px,
            );
            // viewport 는 physical px, 창 frame 은 logical pt 다.
            w = @as(f64, @floatFromInt(vp.w)) / scale;
            h = @as(f64, @floatFromInt(vp.h)) / scale;
        }
    }

    // dock_position 별로 x / y 결정. macOS 의 bottom-up 좌표계 주의.
    const x: f64 = switch (g_config.dock_position) {
        .left => sx,
        .right => sx + sw - w,
        .top, .bottom => sx + (sw - w) * offset_percent / 100.0,
    };
    const y: f64 = switch (g_config.dock_position) {
        .top => usable_max_y - h,
        .bottom => usable_min_y,
        .left, .right => usable_min_y + (usable_height - h) * offset_percent / 100.0,
    };

    // Fullscreen 모드별 rect 결정 (#162). dock 모드는 위에서 계산한 rect.
    const final_rect = switch (g_fullscreen_mode) {
        .none => NSRect{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } },
        .monitor => frame, // 메뉴바 + dock 까지 덮음
        .workarea => visible, // 메뉴바 + dock 회피
    };
    const setFrameDisplay = objc.objcSend(fn (objc.id, objc.SEL, NSRect, bool) callconv(.c) void);
    setFrameDisplay(g_window, objc.sel("setFrame:display:"), final_rect, true);
}

/// 단축키 (Cmd+Enter / Shift+Cmd+Enter) 핸들러. self-symmetric 토글 — 들어간
/// 키로만 나옴 (Windows `Window.toggleFullscreenMode` 와 동등).
fn toggleFullscreenMode(target: FullscreenMode) void {
    requestRender(); // #255 Phase2 — 전체화면 토글 → 렌더.
    if (g_fullscreen_mode == target) {
        g_fullscreen_mode = .none;
    } else if (g_fullscreen_mode == .none) {
        g_fullscreen_mode = target;
    } else {
        return; // 다른 모드 → no-op
    }
    // 풀-패스 재동기화 — repositionWindow 만 부르면 window frame 만 변경되어
    // cell metric 그대로 → 글자만 늘어나 보임 (시연 회귀). syncGeometryAfter
    // ScreenChange 가 frame 변경 + drawable + renderer viewport + 각 탭의
    // ghostty Terminal / PTY winsize 까지 새 cols/rows 로 resize. 모니터 변경
    // path 와 같음.
    syncGeometryAfterScreenChange();
}

fn showWindow() void {
    mac_renderer.resetFramePresented(); // #255 Phase2 — hidden→visible 재합성: 표시 확정 리셋.
    requestRender();
    // popup level 복구 — emoji picker / dialog 같은 path 가 잠시 normal 로
    // 낮춘 후 다음 toggle 시 popup 으로 자동 복귀.
    const NSPopUpMenuWindowLevel: c_int = 101;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(g_window, objc.sel("setLevel:"), NSPopUpMenuWindowLevel);

    const makeKeyAndOrderFront = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    makeKeyAndOrderFront(g_window, objc.sel("makeKeyAndOrderFront:"), null);

    const activate = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    activate(g_app, objc.sel("activateIgnoringOtherApps:"), true);

    restoreContentViewFocus();
    g_visible = true;
}

/// contentView (TildazView) 를 firstResponder 로 강제. NSAlert.runModal 후
/// firstResponder 가 dialog OK 버튼에 잡혀 우리 view 로 안 돌아오는 케이스
/// 회피 — 권한 dialog 닫고 사용자가 마우스 클릭 안 해도 바로 타이핑 가능.
fn restoreContentViewFocus() void {
    const contentView_get = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const cv = contentView_get(g_window, objc.sel("contentView"));
    if (cv != null) {
        const makeFirstResponder = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) bool);
        _ = makeFirstResponder(g_window, objc.sel("makeFirstResponder:"), cv);
    }
}

fn hideWindow() void {
    const orderOut = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    orderOut(g_window, objc.sel("orderOut:"), null);
    g_visible = false;
}

/// 전역 hotkey 와 메뉴의 Show / Hide. 보이는 창은 숨기지만, 다른 앱에 z-order 를 양보한 창
/// (#195) 은 앞으로 가져온다 (#929) — 가려진 창을 부르려고 두 번 누르지 않게 한다. event tap 은
/// 앱을 활성화하지 않으므로 `isActive` 는 누르기 직전의 상태다. `always_on_top` 이면 양보한 적이
/// 없으니 늘 숨긴다.
fn toggleWindow() void {
    if (g_visible and !g_config.always_on_top and !dialog.isOpen()) {
        const isActive = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) bool);
        if (!isActive(g_app, objc.sel("isActive"))) {
            log.logToggleRaise();
            showWindow();
            return;
        }
    }
    toggleWindowVisible();
}

/// 보이면 숨기고 숨었으면 띄운다. 앞으로 가져오는 갈래가 없다 — 마지막 탭이 닫혀 숨길 때
/// (#877) 도 쓴다.
fn toggleWindowVisible() void {
    if (g_visible) {
        // #801 — 다이얼로그가 떠 있으면 숨기지 않고 다이얼로그를 앞으로. event tap 은
        // `runModal` 안에서도 불리고 `hideWindow` 는 우리 창만 내려서, 예전에는 alert 만 남았다.
        if (dialog.isOpen()) {
            log.logToggleKeptForDialog();
            dialog.bringToFront();
            return;
        }
        // #175/#317 — F1 hide도 공통 shortcut 정책의 focus_loss = commit.
        applyShortcutInputPolicy(.toggle_visibility);
        // #329 — 열린 menu 는 hide 때 닫는다. 다음 show 에 남지 않게.
        if (g_command_menu_open) closeCommandMenu();
        // per-toggle — verbose (#197 Option B, 3 플랫폼 공통 category "toggle").
        log.logToggle(false);
        hideWindow();
    } else {
        // 화면 / Dock 변화 대비해 매번 dock rect 재계산.
        log.logToggle(true);
        repositionWindow();
        showWindow();
        // #801 — 숨은 채 다이얼로그가 떠 있었으면 터미널을 그 뒤에 띄우고 다이얼로그를 앞에
        // 둔다. `showWindow` 가 터미널을 key window 로 올려서 그대로 두면 다이얼로그가 뒤로 밀린다.
        if (dialog.isOpen()) dialog.bringToFront();
    }
}

// CGEventTap 보관용 module-level 변수. CFRunLoopAddSource 후에도 OS 가 mach
// port 와 source 를 참조하므로 process 수명동안 살아 있어야 한다.
var g_event_tap: CFMachPortRef = null;
var g_runloop_source: CFRunLoopSourceRef = null;

// 마지막 tap-disable 이벤트의 wall-clock millis. 짧은 시간 안에 재발하면
// `CGEventTapEnable(true)` 만으로는 안 살아나는 케이스라 destroy + recreate
// path 로 escalate (#152).
var g_last_tap_disable_ms: i64 = 0;

// #249 — installEventTap 의 권한 안내 메시지를 run loop 시작 후 dispatch 로 띄우려
// 임시 보관. dispatch 트램폴린은 인자를 못 받아 module-level 에 둔다.
var g_perm_msg_buf: [2048]u8 = undefined;
var g_perm_msg_len: usize = 0;

/// #682 — About 의 Tip 도 메뉴와 같은 표에서 읽는다.
fn showAbout() void {
    about.showAboutDialog(g_rt, &g_menu_hints);
}

/// `quit` 의 실제 종료. 표준 `terminate:` 를 key event 안에서 바로 부르면
/// applicationShouldTerminate: 안에서 commit한 뒤 원래 key event의 IME 후속
/// `insertText:`가 Cancel 복귀 시 terminal로 한 번 더 들어간다 (#317). 그래서
/// 공통 정책을 먼저 적용하고 다음 차례에 terminate:를 호출한다. delegate의 두 번째
/// 적용은 pending이 비어 no-op이다.
fn requestApplicationQuit(sender: objc.id) void {
    const terminate = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    terminate(g_app, objc.sel("terminate:"), sender);
}

/// #713 — `MacActionHost.quit` 이 다음 차례로 미룬 종료. 정책은 `runKeyAction` 이 이미
/// 적용했고 여기서 한 번 더 부르는 것은 no-op 이다 (예전 `⌘Q` 경로와 같은 순서).
fn quitTrampoline(_: ?*anyopaque) callconv(.c) void {
    applyShortcutInputPolicy(.quit);
    requestApplicationQuit(null);
}

/// Ctrl+Cmd+Space — Show Emoji & Symbols picker (#130). `tildazPerformKeyEquivalent` 가
/// 부른다 (#713 — 예전에는 보이지 않는 mainMenu 의 Edit 항목이었다). 우리 popup-level
/// (101) 윈도우가 emoji panel 위에 가리는 문제 회피 위해 잠시 normal level
/// 로 낮춤. 다음 toggle (F1 / hotkey) 시 `showWindow` 가 popup 으로 복구.
///
/// 2026-07-13 실기 (macOS 26.5.2 + v0.6.1) 기준 picker 는 cursor-anchored
/// popover 로 뜨고 focus loss 에 자동 dismiss 됨 (SPEC.md §5.2). 과거엔
/// floating panel + no auto-dismiss 였음 — 원인 미확정 (SPEC.md 부록 B
/// 이력 노트). 아래 Esc dismiss 보강은 구 동작 환경 대비로 유지.
///
/// Esc 로 dismiss 가능 — `tildazKeyDown` 이 `isEmojiPickerOpen()` 으로 panel
/// 의 *실제 visibility* 를 매번 query (NSApp.orderedWindows 순회 + class name
/// 매칭) → picker 떠 있을 때 modifier 없는 Esc 면 다시 `orderFrontCharacterPalette:`
/// 호출 (toggle 닫힘). picker 가 외부 path 로 닫혀도 stale 안 됨 — boolean
/// 추적이 아닌 직접 query.
fn showEmojiPicker() void {
    const NSNormalWindowLevel: c_int = 0;
    const setLevel = objc.objcSend(fn (objc.id, objc.SEL, c_int) callconv(.c) void);
    setLevel(g_window, objc.sel("setLevel:"), NSNormalWindowLevel);
    const activate = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    activate(g_app, objc.sel("activateIgnoringOtherApps:"), true);
    const orderFront = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    orderFront(g_app, objc.sel("orderFrontCharacterPalette:"), null);
}

// CoreGraphics window list — 모든 process 의 onscreen 윈도우 query (#130).
// emoji picker 는 별도 process (`com.apple.CharacterPaletteIM` 등 Apple Input
// Method bundle) 가 호스팅 → 우리 NSApp.orderedWindows 로는 안 보임.
const CGWindowListOption = u32;
const kCGWindowListOptionOnScreenOnly: CGWindowListOption = 1 << 0;
const kCGWindowListExcludeDesktopElements: CGWindowListOption = 1 << 4;
const kCGNullWindowID: u32 = 0;
extern fn CGWindowListCopyWindowInfo(option: CGWindowListOption, relativeToWindow: u32) objc.id;
extern fn CFRelease(cf: ?*anyopaque) void;
extern const kCGWindowOwnerPID: objc.id;

/// Show Emoji & Symbols panel 이 현재 떠 있는지 — `CGWindowListCopyWindowInfo`
/// 로 onscreen 윈도우 순회, 각 owner PID 를 NSRunningApplication 으로 풀어
/// `bundleIdentifier` 매칭. owner name 은 localized 라 (한글: "이모지 및 기호",
/// 영어: "Emoji & Symbols") bundle ID 로 식별 — locale-independent.
///
/// 매칭 prefix `com.apple.Character` — 현재 macOS 의 `com.apple.CharacterPaletteIM`
/// + 다른 Apple Character* 변형 (`CharacterPicker` / `CharacterViewer` 등 미래
/// 가능성) cover. 권한: `kCGWindowOwnerPID` 는 Screen Recording 권한 불필요.
///
/// 매 Esc keyDown 마다 호출 — CGWindowListCopyWindowInfo 자체는 fast (us 단위),
/// 보통 onscreen 윈도우 ~20 개라 iteration 부담 없음.
fn isEmojiPickerOpen() bool {
    const info = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID,
    );
    if (info == null) return false;
    defer CFRelease(@ptrCast(info));

    const get_count = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) usize);
    const obj_at = objc.objcSend(fn (objc.id, objc.SEL, usize) callconv(.c) objc.id);
    const dict_get = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) objc.id);
    const utf8 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) ?[*:0]const u8);
    const get_int = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) c_int);
    const ra_for_pid = objc.objcSend(fn (objc.Class, objc.SEL, c_int) callconv(.c) objc.id);
    const ra_send = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);

    const NSRunningApplication = objc.getClass("NSRunningApplication");
    const count = get_count(info, objc.sel("count"));

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const dict = obj_at(info, objc.sel("objectAtIndex:"), i);
        if (dict == null) continue;
        const pid_obj = dict_get(dict, objc.sel("objectForKey:"), kCGWindowOwnerPID);
        if (pid_obj == null) continue;
        const pid = get_int(pid_obj, objc.sel("intValue"));
        const ra = ra_for_pid(NSRunningApplication, objc.sel("runningApplicationWithProcessIdentifier:"), pid);
        if (ra == null) continue;
        const bid = ra_send(ra, objc.sel("bundleIdentifier"));
        if (bid == null) continue;
        const b_cstr = utf8(bid, objc.sel("UTF8String")) orelse continue;
        const b_slice = std.mem.span(b_cstr);
        if (std.mem.startsWith(u8, b_slice, "com.apple.Character")) return true;
    }
    return false;
}
