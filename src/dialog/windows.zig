//! Windows dialog 구현. 모든 정상 info/error/confirm/About/prompt는 TildaZ
//! branded custom modal window로 표시한다. custom window 생성 실패 때만
//! `MessageBoxIndirectW + MB_USERICON`을 비상 fallback으로 사용한다.
//! `dialog.zig` 에서 comptime 으로 select.

const std = @import("std");
const test_text = @import("../test_text.zig");
const Runtime = @import("../runtime.zig").Runtime;
const config = @import("../config.zig");
const physical_key = @import("../physical_key.zig");
const dialog = @import("../dialog.zig");
const hotkey_status = @import("../hotkey_status.zig");
const log = @import("../log.zig");
const messages = @import("../messages.zig");
const ui_metrics = @import("../ui_metrics.zig");
const dialog_fit = @import("../dialog_fit.zig");

const WCHAR = u16;
const HWND = ?*anyopaque;
const HINSTANCE = ?*anyopaque;
const HMENU = ?*anyopaque;
const HDC = ?*anyopaque;
const HBRUSH = ?*anyopaque;
const HFONT = ?*anyopaque;
const HICON = ?*anyopaque;
const HMONITOR = ?*anyopaque;
const UINT = c_uint;
const WPARAM = usize;
const LPARAM = isize;
const LRESULT = isize;
const DWORD = u32;

const WNDCLASSEXW = extern struct {
    cbSize: UINT,
    style: UINT,
    lpfnWndProc: *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.c) LRESULT,
    cbClsExtra: c_int,
    cbWndExtra: c_int,
    hInstance: HINSTANCE,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: ?[*:0]const WCHAR,
    lpszClassName: [*:0]const WCHAR,
    hIconSm: ?*anyopaque,
};
const MSG = extern struct { hwnd: HWND, message: UINT, wParam: WPARAM, lParam: LPARAM, time: DWORD, pt_x: c_long, pt_y: c_long, lPrivate: DWORD };

extern "kernel32" fn GetModuleHandleW(?[*:0]const WCHAR) callconv(.c) HINSTANCE;
extern "kernel32" fn GetCurrentProcessId() callconv(.c) DWORD;
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.c) u16;
extern "user32" fn CreateWindowExW(DWORD, [*:0]const WCHAR, [*:0]const WCHAR, DWORD, c_int, c_int, c_int, c_int, HWND, HMENU, HINSTANCE, ?*anyopaque) callconv(.c) HWND;
extern "user32" fn DefWindowProcW(HWND, UINT, WPARAM, LPARAM) callconv(.c) LRESULT;
extern "user32" fn DestroyWindow(HWND) callconv(.c) c_int;
extern "user32" fn ShowWindow(HWND, c_int) callconv(.c) c_int;
extern "imm32" fn ImmAssociateContext(HWND, ?*anyopaque) callconv(.c) ?*anyopaque;
extern "user32" fn GetKeyNameTextW(c_long, [*]WCHAR, c_int) callconv(.c) c_int;
extern "user32" fn GetKeyboardLayout(DWORD) callconv(.c) ?*anyopaque;
extern "user32" fn SetFocus(HWND) callconv(.c) HWND;
extern "user32" fn HideCaret(HWND) callconv(.c) c_int;
extern "user32" fn GetFocus() callconv(.c) HWND;
extern "user32" fn GetNextDlgTabItem(HWND, HWND, c_int) callconv(.c) HWND;
extern "user32" fn GetMessageW(*MSG, HWND, UINT, UINT) callconv(.c) c_int;
extern "user32" fn TranslateMessage(*const MSG) callconv(.c) c_int;
extern "user32" fn DispatchMessageW(*const MSG) callconv(.c) LRESULT;
extern "user32" fn IsDialogMessageW(HWND, *MSG) callconv(.c) c_int;
extern "user32" fn GetWindowTextLengthW(HWND) callconv(.c) c_int;
extern "user32" fn GetWindowTextW(HWND, [*]WCHAR, c_int) callconv(.c) c_int;
extern "user32" fn SetWindowTextW(HWND, [*:0]const WCHAR) callconv(.c) c_int;
extern "user32" fn EnableWindow(HWND, c_int) callconv(.c) c_int;
extern "user32" fn GetKeyState(c_int) callconv(.c) i16;
extern "user32" fn GetDpiForSystem() callconv(.c) UINT;
extern "user32" fn GetDpiForWindow(HWND) callconv(.c) UINT;
extern "user32" fn GetSystemMetrics(c_int) callconv(.c) c_int;
extern "user32" fn GetSystemMetricsForDpi(c_int, UINT) callconv(.c) c_int;
extern "user32" fn GetForegroundWindow() callconv(.c) HWND;
extern "user32" fn SetForegroundWindow(HWND) callconv(.c) c_int;
extern "user32" fn GetWindowThreadProcessId(HWND, ?*DWORD) callconv(.c) DWORD;
extern "user32" fn MonitorFromWindow(HWND, DWORD) callconv(.c) HMONITOR;
extern "user32" fn GetMonitorInfoW(HMONITOR, *MONITORINFO) callconv(.c) c_int;
extern "user32" fn SendMessageW(HWND, UINT, WPARAM, LPARAM) callconv(.c) LRESULT;
extern "user32" fn LoadCursorW(HINSTANCE, ?*const anyopaque) callconv(.c) ?*anyopaque;
extern "gdi32" fn CreateFontW(c_int, c_int, c_int, c_int, c_int, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, [*:0]const WCHAR) callconv(.c) HFONT;
extern "gdi32" fn CreateSolidBrush(DWORD) callconv(.c) HBRUSH;
extern "gdi32" fn DeleteObject(?*anyopaque) callconv(.c) c_int;
extern "gdi32" fn SelectObject(HDC, ?*anyopaque) callconv(.c) ?*anyopaque;
extern "gdi32" fn SetBkColor(HDC, DWORD) callconv(.c) DWORD;
extern "user32" fn GetDC(HWND) callconv(.c) HDC;
extern "user32" fn ReleaseDC(HWND, HDC) callconv(.c) c_int;
extern "user32" fn DrawTextW(HDC, [*]const WCHAR, c_int, *RECT, UINT) callconv(.c) c_int;
// AdjustWindowRectExForDpi — Win10 1607+. 원하는 client 사각형 → 창 전체 사각형
// (title bar / 테두리를 실제 DPI 기준으로 더함). 이 프로세스는 이미 per-monitor
// DPI aware 라 사용 가능.
extern "user32" fn AdjustWindowRectExForDpi(*RECT, DWORD, c_int, DWORD, UINT) callconv(.c) c_int;
// #540 — 배율이 바뀌면 창과 자식을 다시 놓는다. `GetWindowLongPtrW` 계열은 64-bit
// 전용 export 인데 우리 Windows 타겟은 x86_64 · aarch64 뿐이라 (`build.zig` 의
// `check_targets`) 그대로 쓴다.
extern "user32" fn SetWindowPos(HWND, HWND, c_int, c_int, c_int, c_int, UINT) callconv(.c) c_int;
extern "user32" fn GetWindowLongPtrW(HWND, c_int) callconv(.c) isize;
extern "user32" fn SetWindowLongPtrW(HWND, c_int, isize) callconv(.c) isize;
extern "user32" fn InvalidateRect(HWND, ?*const RECT, c_int) callconv(.c) c_int;
extern "user32" fn FillRect(HDC, *const RECT, HBRUSH) callconv(.c) c_int;
extern "user32" fn GetSysColor(c_int) callconv(.c) DWORD;

const RECT = extern struct { left: c_long, top: c_long, right: c_long, bottom: c_long };
const MONITORINFO = extern struct {
    cbSize: DWORD,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: DWORD,
};
const MSGBOXPARAMSW = extern struct {
    cbSize: UINT,
    hwndOwner: HWND,
    hInstance: HINSTANCE,
    lpszText: [*:0]const WCHAR,
    lpszCaption: [*:0]const WCHAR,
    dwStyle: DWORD,
    // MB_USERICON이면 문자열 pointer 대신 MAKEINTRESOURCE low-word 값도 받는다.
    // opaque pointer로 선언해야 resource ID 1의 의도된 비정렬 주소를 보존한다.
    lpszIcon: ?*const anyopaque,
    dwContextHelpId: usize,
    lpfnMsgBoxCallback: ?*const anyopaque,
    dwLanguageId: DWORD,
};
const DT_CALCRECT: UINT = 0x0400;
const DT_SINGLELINE: UINT = 0x0020;
const DT_WORDBREAK: UINT = 0x0010;
const DT_EDITCONTROL: UINT = 0x2000;
const DT_NOPREFIX: UINT = 0x0800;
extern "gdi32" fn SetBkMode(HDC, c_int) callconv(.c) c_int;
extern "gdi32" fn SetTextColor(HDC, DWORD) callconv(.c) DWORD;

extern "user32" fn MessageBoxIndirectW(*const MSGBOXPARAMSW) callconv(.c) c_int;
extern "user32" fn LoadIconW(HINSTANCE, ?*const anyopaque) callconv(.c) HICON;
extern "user32" fn LoadImageW(HINSTANCE, ?*const anyopaque, UINT, c_int, c_int, UINT) callconv(.c) HICON;
extern "user32" fn DestroyIcon(HICON) callconv(.c) c_int;

const MB_OK: c_uint = 0x0;
const MB_OKCANCEL: c_uint = 0x1;
const MB_USERICON: c_uint = 0x80;
const MB_DEFBUTTON2: c_uint = 0x100;
/// 다이얼로그 자체에 `WS_EX_TOPMOST` 부여 — 우리 메인 창이 topmost 라
/// 일반 z-order 의 MessageBox 가 그 뒤에 가려져 버튼을 누를 수 없는 사고
/// 방지. 메인 창과 같은 topmost 그룹 안에서 modal 다이얼로그가 더 늦게
/// 만들어진 쪽이 위로 올라옴.
const MB_TOPMOST: c_uint = 0x40000;

const IDOK: c_int = 1;
const IDCANCEL: usize = 2;
const WM_COMMAND: UINT = 0x0111;
const WM_CLOSE: UINT = 0x0010;
const WM_NEXTDLGCTL: UINT = 0x0028;
/// #540 — per-monitor v2 프로세스라 창이 다른 배율의 모니터로 옮겨가거나 사용자가
/// 배율을 바꾸면 이 메시지가 온다. `wParam` 하위 워드가 새 DPI, `lParam` 이 OS 가
/// 제안하는 창 rect (화면 좌표) 다.
const WM_DPICHANGED: UINT = 0x02E0;
const WM_KEYDOWN: UINT = 0x0100;
const WM_SYSKEYDOWN: UINT = 0x0104;
const WM_KEYUP: UINT = 0x0101;
const WM_SYSKEYUP: UINT = 0x0105;
const WM_SETFONT: UINT = 0x0030;
const WM_CTLCOLORSTATIC: UINT = 0x0138;
const VK_BACK: usize = 0x08;
const VK_RETURN: usize = 0x0D;
const VK_SHIFT: usize = 0x10;
const VK_CONTROL: usize = 0x11;
const VK_MENU: usize = 0x12;
const VK_ESCAPE: usize = 0x1B;
const VK_LWIN: usize = 0x5B;
const VK_RWIN: usize = 0x5C;
const WS_VISIBLE: DWORD = 0x10000000;
const WS_CHILD: DWORD = 0x40000000;
const WS_POPUP: DWORD = 0x80000000;
const WS_TABSTOP: DWORD = 0x00010000;
const WS_BORDER: DWORD = 0x00800000;
const WS_VSCROLL: DWORD = 0x00200000;
const SS_CENTER: DWORD = 0x00000001;
/// #919 — 상태 칸을 우리가 그린다 (`drawPromptStatus`). 이름만 굵게 그리려면 글꼴 둘이 필요한데
/// 일반 `STATIC` 은 글꼴 하나로만 그린다.
const SS_OWNERDRAW: DWORD = 0x0000000D;
const COLOR_WINDOWTEXT: c_int = 8;
const SS_ICON: DWORD = 0x00000003;
const SS_REALSIZECONTROL: DWORD = 0x00000040;
const SS_NOPREFIX: DWORD = 0x00000080;
const SS_CENTERIMAGE: DWORD = 0x00000200;
const ES_MULTILINE: DWORD = 0x0004;
const ES_AUTOVSCROLL: DWORD = 0x0040;
const ES_NOHIDESEL: DWORD = 0x0100;
const ES_READONLY: DWORD = 0x0800;
const WS_EX_TOPMOST: DWORD = 0x00000008;
const SW_SHOW: c_int = 5;
const SM_CXSCREEN: c_int = 0;
const SM_CYSCREEN: c_int = 1;
const TRANSPARENT: c_int = 1;
const OPAQUE: c_int = 2;
const CLEARTYPE_QUALITY: DWORD = 5;
const FW_NORMAL: c_int = 400;
const FW_SEMIBOLD: c_int = 600;
const FW_BOLD: c_int = 700;
const IDC_ARROW: ?*const anyopaque = @ptrFromInt(32512);
const EM_SETSEL: UINT = 0x00B1;
const EM_GETRECT: UINT = 0x00B2;
const EM_SETMARGINS: UINT = 0x00D3;
const EC_LEFTMARGIN: WPARAM = 0x0001;
const EC_RIGHTMARGIN: WPARAM = 0x0002;
const EN_SETFOCUS: WPARAM = 0x0100;
const STM_SETIMAGE: UINT = 0x0172;
const IMAGE_ICON: UINT = 1;
const LR_DEFAULTCOLOR: UINT = 0;
const MONITOR_DEFAULTTONEAREST: DWORD = 2;
const GWL_STYLE: c_int = -16;
const SWP_NOZORDER: UINT = 0x0004;
const SWP_NOACTIVATE: UINT = 0x0010;
const SWP_FRAMECHANGED: UINT = 0x0020;
const SWP_NOOWNERZORDER: UINT = 0x0200;
const tildaz_icon_resource: ?*const anyopaque = @ptrFromInt(1);

/// 두 다이얼로그 창이 같은 frame 을 쓴다 — 예전엔 두 함수가 각자 지역 상수로
/// 들고 있었다. `AdjustWindowRectExForDpi` 에 넘기는 값이라 한 곳에 둔다.
///
/// #884 — 제목 줄 · 닫기 버튼 · 테두리가 없는 창이다 (`WS_POPUP`). Linux · macOS 의
/// 다이얼로그가 틀 없는 둥근 상자라서 맞췄다. 닫기는 버튼 · Esc · Alt+F4 로 하고,
/// 옮기기는 `dialogHitTest` 가 맡는다. 둥근 모서리는 `applyDialogFrameLook` 이 청한다.
const dialog_frame_style: DWORD = WS_POPUP;
const dialog_frame_ex_style: DWORD = WS_EX_TOPMOST;

// dwmapi.h (SDK 10.0.28000) 의 값이다. 둘 다 Windows 11 (build 22000) 부터 있고, 그 전
// 판은 `E_INVALIDARG` 를 돌려준다 — 그때는 각진 모서리로 남는다.
const HRESULT = c_long;
extern "dwmapi" fn DwmSetWindowAttribute(HWND, DWORD, *const anyopaque, DWORD) callconv(.c) HRESULT;
const DWMWA_WINDOW_CORNER_PREFERENCE: DWORD = 33;
const DWMWA_BORDER_COLOR: DWORD = 34;
const DWMWCP_ROUND: DWORD = 2;
const DWMWA_COLOR_NONE: DWORD = 0xFFFFFFFE;

/// #884 — 틀 없는 창의 모서리를 둥글게, 테두리 선을 없게 청한다. MS 문서가 틀 없는 창을
/// "opt-in 대상" 으로 적고 *"a hint to the system and does not guarantee rounding"* 이라고
/// 한다 (Apply rounded corners in desktop apps). 그래서 결과를 보지 않는다.
fn applyDialogFrameLook(hwnd: HWND) void {
    const corner: DWORD = DWMWCP_ROUND;
    _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, @sizeOf(DWORD));
    const border: DWORD = DWMWA_COLOR_NONE;
    _ = DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border, @sizeOf(DWORD));
}

const WM_NCHITTEST: UINT = 0x0084;
const HTCLIENT: LRESULT = 1;
const HTCAPTION: LRESULT = 2;

/// #884 — Tab 으로 본문에서 버튼으로 넘어간다. 여러 줄 `EDIT` 은 Tab 을 자기가 받고 부모에게
/// `WM_NEXTDLGCTL` 을 보낸다. 표준 다이얼로그 창은 그것을 처리하지만 우리 창은 직접 만든
/// 클래스라 처리하는 곳이 없었고, 그래서 포커스가 본문에 머물렀다.
/// `lparam` 의 아래 word 가 0 이면 `wparam` 은 방향 (0 = 다음), 아니면 포커스를 줄 컨트롤이다.
fn dialogNextControl(hwnd: HWND, wparam: WPARAM, lparam: LPARAM) void {
    const target: HWND = if ((lparam & 0xffff) != 0)
        @ptrFromInt(wparam)
    else
        GetNextDlgTabItem(hwnd, GetFocus(), if (wparam != 0) 1 else 0);
    if (target != null) _ = SetFocus(target);
}

/// #884 — 제목 줄이 없으니 창의 빈 자리를 잡고 끌어 옮기게 한다. 창 바탕을 제목 줄이라고
/// 답하면 Windows 가 옮기기를 맡는다. STATIC 컨트롤 (아이콘 · 제목 · 구분선) 은 스스로
/// `HTTRANSPARENT` 를 답해 이 창으로 넘어오므로 그 위에서도 끌린다. 본문 EDIT 과 버튼은
/// 자기가 받아서 글자 선택 · 누르기가 그대로다.
fn dialogHitTest(hwnd: HWND, wparam: WPARAM, lparam: LPARAM) LRESULT {
    const hit = DefWindowProcW(hwnd, WM_NCHITTEST, wparam, lparam);
    return if (hit == HTCLIENT) HTCAPTION else hit;
}

// ---- #884 — 창 바탕색과 직접 그리는 버튼 --------------------------------------
//
// 틀이 없어지니 표준 회색 바탕 · 각진 표준 버튼이 Linux · macOS 와 가장 다른 곳으로 남았다.
// 색과 버튼 크기는 Linux 와 같은 값이다 (`ui_metrics.zig` 의 `DIALOG_BG_COLOR` 이하).
// 버튼은 여전히 `BUTTON` 컨트롤이다 — 글자 · 활성 여부 · 누르기 · Tab 이동이 그대로라
// 검사 도구 (`key-tool-check_windows.ps1`) 가 읽는 것도 그대로다. 그리기만 우리가 한다.

// 값은 WinUser.h (SDK 10.0.28000) 에서 읽었다.
const BS_OWNERDRAW: DWORD = 0x000B;
const WM_DRAWITEM: UINT = 0x002B;
const WM_GETFONT: UINT = 0x0031;
const ODS_SELECTED: UINT = 0x0001;
const ODS_DISABLED: UINT = 0x0004;
const ODS_FOCUS: UINT = 0x0010;
const ODS_NOFOCUSRECT: UINT = 0x0200;
const DT_CENTER: UINT = 0x0001;
const DT_VCENTER: UINT = 0x0004;
const DRAWITEMSTRUCT = extern struct {
    CtlType: UINT,
    CtlID: UINT,
    itemID: UINT,
    itemAction: UINT,
    itemState: UINT,
    hwndItem: HWND,
    hDC: HDC,
    rcItem: RECT,
    itemData: usize,
};
const BITMAPINFOHEADER = extern struct {
    biSize: DWORD,
    biWidth: c_long,
    biHeight: c_long,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: DWORD,
    biSizeImage: DWORD,
    biXPelsPerMeter: c_long,
    biYPelsPerMeter: c_long,
    biClrUsed: DWORD,
    biClrImportant: DWORD,
};
extern "gdi32" fn SetDIBitsToDevice(HDC, c_int, c_int, DWORD, DWORD, c_int, c_int, UINT, UINT, *const anyopaque, *const BITMAPINFOHEADER, UINT) callconv(.c) c_int;

const Rgb = struct { r: u8, g: u8, b: u8 };

fn dialogBackgroundColor() DWORD {
    const c = ui_metrics.DIALOG_BG_COLOR;
    return rgb(c.r, c.g, c.b);
}

/// 창 바탕 브러시. 창 클래스가 들고 있어서 프로세스가 끝날 때까지 지우지 않는다.
var dialog_bg_brush: HBRUSH = null;
fn dialogBackgroundBrush() HBRUSH {
    if (dialog_bg_brush == null) dialog_bg_brush = CreateSolidBrush(dialogBackgroundColor());
    return dialog_bg_brush;
}

const ButtonLook = struct { fill: Rgb, text: Rgb };

/// 버튼의 바탕 · 글자 색. 기본 버튼 (IDOK — OK · Create · Copy) 은 파랑, 나머지는 회색이다.
/// 누르고 있는 동안은 바탕을 조금 어둡게 한다.
fn dialogButtonLook(primary: bool, disabled: bool, pressed: bool) ButtonLook {
    const m = ui_metrics;
    var look: ButtonLook = if (disabled)
        .{ .fill = toRgb(m.DIALOG_DISABLED_BUTTON_COLOR), .text = toRgb(m.DIALOG_DISABLED_BUTTON_TEXT_COLOR) }
    else if (primary)
        .{ .fill = toRgb(m.DIALOG_BUTTON_COLOR), .text = toRgb(m.DIALOG_BUTTON_TEXT_COLOR) }
    else
        .{ .fill = toRgb(m.DIALOG_SECONDARY_BUTTON_COLOR), .text = toRgb(m.DIALOG_SECONDARY_BUTTON_TEXT_COLOR) };
    if (pressed and !disabled) look.fill = mixRgb(look.fill, .{ .r = 0, .g = 0, .b = 0 }, 0.14);
    return look;
}

fn toRgb(c: anytype) Rgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

fn mixRgb(a: Rgb, b: Rgb, t: f32) Rgb {
    return .{ .r = mixChannel(a.r, b.r, t), .g = mixChannel(a.g, b.g, t), .b = mixChannel(a.b, b.b, t) };
}

fn mixChannel(a: u8, b: u8, t: f32) u8 {
    const v = @as(f32, @floatFromInt(a)) + (@as(f32, @floatFromInt(b)) - @as(f32, @floatFromInt(a))) * t;
    return @intFromFloat(@min(255.0, @max(0.0, @round(v))));
}

/// 알약 (양끝이 반원인 사각형) 이 픽셀 `(x, y)` 를 덮는 정도, 0..1. `inset` 만큼 안으로 줄인
/// 알약을 잰다. 가장자리 한 픽셀이 부분값이라 계단이 안 보인다 — GDI 의 `RoundRect` 는
/// 계단이 진다.
fn pillCoverage(x: c_int, y: c_int, w: c_int, h: c_int, inset: f32) f32 {
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    const half = @min(fw, fh) / 2.0;
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    // 가운데 선분 (양끝 반원의 중심을 잇는다) 까지의 거리에서 반지름을 뺀다.
    const cx = @min(@max(px, half), @max(half, fw - half));
    const dx = px - cx;
    const dy = py - fh / 2.0;
    const d = @sqrt(dx * dx + dy * dy) - (half - inset);
    return @min(1.0, @max(0.0, 0.5 - d));
}

/// `WM_DRAWITEM` — 버튼 하나를 그린다. 한 줄씩 만들어 보낸다 (할당이 없다).
fn drawDialogButton(lparam: LPARAM) void {
    const dis: *const DRAWITEMSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const w = dis.rcItem.right - dis.rcItem.left;
    const h = dis.rcItem.bottom - dis.rcItem.top;
    if (w <= 0 or h <= 0 or dis.hDC == null) return;

    const disabled = (dis.itemState & ODS_DISABLED) != 0;
    const look = dialogButtonLook(dis.CtlID == IDOK, disabled, (dis.itemState & ODS_SELECTED) != 0);
    const bg = toRgb(ui_metrics.DIALOG_BG_COLOR);
    // Tab 으로 버튼에 온 것을 알약 안쪽의 가는 선으로 보인다 (표준 버튼의 점선 자리).
    const focus = (dis.itemState & ODS_FOCUS) != 0 and (dis.itemState & ODS_NOFOCUSRECT) == 0;
    const dpi = GetDpiForWindow(dis.hwndItem);
    const ring_inset: f32 = @floatFromInt(scaled(3, dpi));
    const ring_w: f32 = @floatFromInt(@max(1, scaled(1, dpi)));

    var row: [2048]u32 = undefined;
    const draw_w: c_int = @min(w, @as(c_int, @intCast(row.len)));
    const header = BITMAPINFOHEADER{
        .biSize = @sizeOf(BITMAPINFOHEADER),
        .biWidth = draw_w,
        .biHeight = 1,
        .biPlanes = 1,
        .biBitCount = 32,
        .biCompression = 0,
        .biSizeImage = 0,
        .biXPelsPerMeter = 0,
        .biYPelsPerMeter = 0,
        .biClrUsed = 0,
        .biClrImportant = 0,
    };
    var y: c_int = 0;
    while (y < h) : (y += 1) {
        var x: c_int = 0;
        while (x < draw_w) : (x += 1) {
            var c = mixRgb(bg, look.fill, pillCoverage(x, y, w, h, 0));
            if (focus) {
                const ring = pillCoverage(x, y, w, h, ring_inset) - pillCoverage(x, y, w, h, ring_inset + ring_w);
                c = mixRgb(c, look.text, @max(0.0, ring));
            }
            row[@intCast(x)] = (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
        }
        _ = SetDIBitsToDevice(dis.hDC, dis.rcItem.left, dis.rcItem.top + y, @intCast(draw_w), 1, 0, 0, 0, 1, &row, &header, 0);
    }

    var text: [128]WCHAR = undefined;
    const len = GetWindowTextW(dis.hwndItem, &text, text.len);
    if (len <= 0) return;
    const font: HFONT = @ptrFromInt(@as(usize, @bitCast(SendMessageW(dis.hwndItem, WM_GETFONT, 0, 0))));
    const previous = if (font != null) SelectObject(dis.hDC, font) else null;
    _ = SetBkMode(dis.hDC, TRANSPARENT);
    _ = SetTextColor(dis.hDC, rgb(look.text.r, look.text.g, look.text.b));
    var rect = dis.rcItem;
    _ = DrawTextW(dis.hDC, &text, len, &rect, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    if (previous != null) _ = SelectObject(dis.hDC, previous);
}

/// 버튼 폭 — 글자 폭에 양옆 여백을 더한 값, 다만 가장 좁은 폭보다 좁지 않다 (Linux 의
/// `dialogButtonWidth` 와 같은 규칙). 못 재면 가장 좁은 폭이다.
fn dialogButtonWidth(dc: HDC, font: HFONT, label: [*:0]const WCHAR, dpi: UINT) c_int {
    const min_w = scaled(@intCast(ui_metrics.DIALOG_BUTTON_MIN_WIDTH_PT), dpi);
    if (dc == null or font == null) return min_w;
    const previous = SelectObject(dc, font);
    defer {
        if (previous != null) _ = SelectObject(dc, previous);
    }
    const text = std.mem.span(label);
    var rect = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = DrawTextW(dc, text.ptr, @intCast(text.len), &rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
    return @max(min_w, (rect.right - rect.left) + 2 * scaled(@intCast(ui_metrics.DIALOG_BUTTON_PAD_PT), dpi));
}

fn scaled(value: c_int, dpi: UINT) c_int {
    return @intCast(@divTrunc(@as(i64, value) * dpi + 48, 96));
}

fn dialogIconSize(dpi: UINT) c_int {
    return scaled(@intCast(ui_metrics.DIALOG_ICON_SIZE_PT), dpi);
}

fn dialogSeparatorHeight(dpi: UINT) c_int {
    return @max(1, scaled(@intCast(ui_metrics.DIALOG_SEPARATOR_THICKNESS_PT), dpi));
}

const DialogHeaderGeometry = struct {
    title_y: c_int,
    title_h: c_int,
    separator_y: c_int,
    separator_h: c_int,
    body_y: c_int,
};

fn dialogHeaderGeometry(icon_y: c_int, title_h: c_int, body_line_h: c_int, dpi: UINT) DialogHeaderGeometry {
    const title_y = icon_y + dialogIconSize(dpi) + scaled(@intCast(ui_metrics.DIALOG_ICON_GAP_PT), dpi);
    const separator_h = dialogSeparatorHeight(dpi);
    const separator_row_h = @max(body_line_h, separator_h);
    const separator_y = title_y + title_h + @divTrunc(separator_row_h - separator_h, 2);
    return .{
        .title_y = title_y,
        .title_h = title_h,
        .separator_y = separator_y,
        .separator_h = separator_h,
        .body_y = title_y + title_h + separator_row_h,
    };
}

fn dialogSeparatorColor() DWORD {
    const color = ui_metrics.DIALOG_SEPARATOR_COLOR;
    return rgb(color.r, color.g, color.b);
}

fn dialogBodyEditStyle(overflow: bool, preserve_selection: bool) DWORD {
    return WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_MULTILINE | ES_AUTOVSCROLL | ES_READONLY |
        (if (preserve_selection) ES_NOHIDESEL else 0) |
        (if (overflow) WS_VSCROLL else 0);
}

/// DrawTextW의 wrap 폭과 실제 multiline EDIT의 formatting 폭을 동일하게 한다.
/// EDIT의 기본 inset은 DPI/font에 따라 정해지므로 logical pixel 상수로 추정하지
/// 않고, 동일 font/style의 숨은 control에서 EM_GETRECT로 직접 측정한다.
fn dialogEditHorizontalInset(hinstance: HINSTANCE, parent_class: [*:0]const WCHAR, font: HFONT, dpi: UINT, work: RECT) ?c_int {
    const scratch_w = scaled(512, dpi);
    const scratch_h = scaled(128, dpi);
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    const parent = CreateWindowExW(0, parent_class, empty, 0, work.left, work.top, scratch_w, scratch_h, null, null, hinstance, null) orelse return null;
    defer _ = DestroyWindow(parent);
    const edit = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        empty,
        dialogBodyEditStyle(false, false) & ~@as(DWORD, WS_VISIBLE),
        0,
        0,
        scratch_w,
        scratch_h,
        parent,
        null,
        hinstance,
        null,
    ) orelse return null;
    setBodyEditFont(edit, font);

    var formatting = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = SendMessageW(edit, EM_GETRECT, 0, @bitCast(@intFromPtr(&formatting)));
    const format_w = formatting.right - formatting.left;
    if (format_w <= 0 or format_w > scratch_w) return null;
    return scratch_w - format_w;
}

/// dialog 안쪽 여백 — **본문 폰트 크기에 비례**한다 (#407). 절대값을 박으면 폰트가
/// 커져도 여백이 그대로라 답답해 보인다. 1.8 배 (예전 24 는 1.6 배였다).
fn dialog_margin_px(dpi: UINT) c_int {
    return scaled(@intCast(ui_metrics.DIALOG_BODY_FONT_PT * 9 / 5), dpi);
}

/// confirm / prompt 의 두 버튼 사이 간격 — 같은 기준으로 **폰트 크기의 1.6 배**다.
/// 예전 8 은 0.53 배라 두 버튼이 붙어 보였고, 1.0 배도 좁다는 사용자 지적으로
/// 넓혔다. Linux 의 `dialog_button_gap_pt` 와 같은 비율이다.
fn dialog_button_gap_px(dpi: UINT) c_int {
    return scaled(@intCast(ui_metrics.DIALOG_BODY_FONT_PT * 8 / 5), dpi);
}

/// #540 — client 좌표의 자식 컨트롤 자리. `CreateWindowExW` 와 `SetWindowPos` 가
/// 둘 다 (x, y, w, h) 를 받으므로 Win32 `RECT` 가 아니라 이 모양으로 둔다.
const ControlRect = struct {
    x: c_int = 0,
    y: c_int = 0,
    w: c_int = 0,
    h: c_int = 0,
};

/// `AdjustWindowRectExForDpi` 가 client 사각형에 더하는 테두리 · 제목 표시줄 두께.
/// 더하는 양이 입력 rect 와 무관한 순수 inset 이라, 빈 rect 로 한 번 재어 두면
/// `win_w = client_w + w` 가 항상 성립한다 — 덕분에 배치 계산이 user32 를 부르지
/// 않아도 되고 그래서 단위 테스트가 된다.
const FrameMetrics = struct { w: c_int, h: c_int };

fn dialogFrameMetrics(dpi: UINT) FrameMetrics {
    var frame = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = AdjustWindowRectExForDpi(&frame, dialog_frame_style, 0, dialog_frame_ex_style, dpi);
    return .{ .w = frame.right - frame.left, .h = frame.bottom - frame.top };
}

/// work area 와 frame 만으로 정해지는 폭 후보들. **실측보다 먼저** 정해지므로
/// 텍스트를 재는 쪽과 배치를 계산하는 쪽이 같은 값을 본다.
const DialogWidths = struct {
    margin: c_int,
    max_content_w: c_int,
    preferred_content_w: c_int,
};

/// #793 — 580 · 960 은 **글 영역** 폭이다 (SPEC §2.4, macOS 와 같다). 예전에는 창 전체 폭으로 써서
/// 테두리와 양옆 여백만큼 글이 좁았다 (580pt 창에 글 약 510pt). 화면이 좁을 때의 상한은 지금처럼
/// **창** 기준이다 — 창이 화면 밖으로 나가면 안 되므로.
fn dialogWidths(dpi: UINT, work: RECT, frame: FrameMetrics) DialogWidths {
    const screen_w = work.right - work.left;
    const viewport_margin = scaled(16, dpi);
    const margin = dialog_margin_px(dpi);
    const available_window_w = @max(1, screen_w - viewport_margin * 2);
    const available_content_w = @max(1, available_window_w - frame.w - margin * 2);
    const max_content_w = @min(scaled(@intCast(ui_metrics.DIALOG_MAX_WIDTH_PT), dpi), available_content_w);
    return .{
        .margin = margin,
        .max_content_w = max_content_w,
        .preferred_content_w = @min(scaled(@intCast(ui_metrics.DIALOG_PREFERRED_WIDTH_PT), dpi), max_content_w),
    };
}

const SM_CXVSCROLL: c_int = 2;

/// #795 — `EDIT` 의 세로 스크롤바 폭 (그 DPI 의 시스템 값). 못 얻으면 기본 17 DIP 에 배율을 곱한다.
fn editScrollbarWidth(dpi: UINT) c_int {
    const w = GetSystemMetricsForDpi(SM_CXVSCROLL, dpi);
    return if (w > 0) w else scaled(17, dpi);
}

/// client 높이 상한 — work area 에서 viewport 여백과 frame 을 뺀 값.
fn dialogMaxClientHeight(dpi: UINT, work: RECT, frame: FrameMetrics) c_int {
    const screen_h = work.bottom - work.top;
    const viewport_margin = scaled(16, dpi);
    const max_window_h = @max(1, screen_h - viewport_margin * 2);
    return @max(1, max_window_h - frame.h);
}

/// 두 다이얼로그가 공통으로 재는 값. 나머지 실측 (본문 자연 폭 등) 은 쓰는 쪽이
/// 따로 넘긴다 — prompt 는 자연 폭을 쓰지 않는다.
const TextMetrics = struct {
    title_h: c_int,
    body_line_h: c_int,
    /// #884 — 버튼 폭 (`dialogButtonWidth`). 0 은 "못 쟀다" 이고 가장 좁은 폭으로 간다.
    /// `accept` 는 오른쪽 버튼 (OK · Create · Copy), `secondary` 는 그 왼쪽 버튼이다.
    accept_w: c_int = 0,
    secondary_w: c_int = 0,
};

const ButtonSizes = struct { h: c_int, accept_w: c_int, secondary_w: c_int };

fn dialogButtonSizes(metrics: TextMetrics, dpi: UINT) ButtonSizes {
    const min_w = scaled(@intCast(ui_metrics.DIALOG_BUTTON_MIN_WIDTH_PT), dpi);
    // 버튼이 둘이면 긴 쪽에 맞춰 같은 폭이다 (Linux `dialogButtonWidth` 와 같은 규칙).
    const w = @max(min_w, @max(metrics.accept_w, metrics.secondary_w));
    return .{
        .h = scaled(@intCast(ui_metrics.DIALOG_BUTTON_HEIGHT_PT), dpi),
        .accept_w = w,
        .secondary_w = w,
    };
}

/// 본문 폭이 정해져야 wrap 높이가 나오므로 콜백으로 받는다. 지금 코드도 **필요할
/// 때만** 두 번째 측정을 하고, 그 동작을 그대로 보존한다. 0 은 "못 쟀다" 는 뜻이고
/// 호출측이 기본값으로 간다 (예전 `dc == null` 경로와 같다).
const WrapMeasurer = struct {
    ctx: *anyopaque,
    height_fn: *const fn (ctx: *anyopaque, content_w: c_int) c_int,

    fn height(self: WrapMeasurer, content_w: c_int) c_int {
        return self.height_fn(self.ctx, content_w);
    }
};

/// GDI 로 실제 wrap 높이를 재는 measurer. `dc` 에 본문 폰트가 이미 select 돼 있어야
/// 한다 — 예전 코드가 한 DC 안에서 재던 것과 같다.
const DcWrapMeasurer = struct {
    dc: HDC,
    text: [:0]const WCHAR,
    inset: c_int,

    fn measure(ctx: *anyopaque, content_w: c_int) c_int {
        const self: *DcWrapMeasurer = @ptrCast(@alignCast(ctx));
        if (self.dc == null) return 0;
        return wrappedDialogTextHeight(self.dc, self.text, content_w, self.inset);
    }

    fn measurer(self: *DcWrapMeasurer) WrapMeasurer {
        return .{ .ctx = self, .height_fn = measure };
    }
};

/// #721 — `hotkey_status.fit` 에 넘기는 Windows 측정기. `dc` 에 상태 칸 글꼴 (본문 글꼴)
/// 이 select 돼 있어야 한다. 줄바꿈은 상태 칸 `STATIC` (`SS_CENTER`) 이 쓰는 것과 같은
/// `DT_WORDBREAK` 로 잰다.
const DcStatusMeasurer = struct {
    dc: HDC,

    fn wide(buf: []WCHAR, text: []const u8) []const WCHAR {
        const len = std.unicode.utf8ToUtf16Le(buf, text) catch 0;
        return buf[0..len];
    }

    pub fn naturalWidth(self: DcStatusMeasurer, text: []const u8) c_int {
        var buf: [256]WCHAR = undefined;
        const w = wide(&buf, text);
        var rect = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        _ = DrawTextW(self.dc, w.ptr, @intCast(w.len), &rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        return @max(0, rect.right);
    }

    pub fn wrappedHeight(self: DcStatusMeasurer, text: []const u8, width: c_int) c_int {
        var buf: [256]WCHAR = undefined;
        const w = wide(&buf, text);
        var rect = RECT{ .left = 0, .top = 0, .right = @max(1, width), .bottom = 0 };
        _ = DrawTextW(self.dc, w.ptr, @intCast(w.len), &rect, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
        return @max(0, rect.bottom);
    }
};

/// 자식 하나를 자리에 놓는다. z-order 와 활성화는 건드리지 않는다 — 배치만 바꾼다.
fn moveControl(control: HWND, rect: ControlRect, extra_flags: UINT) void {
    if (control == null) return;
    _ = SetWindowPos(control, null, rect.x, rect.y, rect.w, rect.h, SWP_NOZORDER | SWP_NOACTIVATE | extra_flags);
}

/// 본문 `EDIT` 의 세로 scrollbar 유무를 맞춘다. 배율이 바뀌면 다시 wrap 하므로
/// overflow 판정이 뒤집힐 수 있고, 그때는 style 을 갈아야 scrollbar 가 생기거나
/// 사라진다. 반환 = 바뀌었는지 (바뀌었으면 `SWP_FRAMECHANGED` 가 필요하다).
///
/// **`WS_VSCROLL` 비트만 만진다.** style 전체를 우리가 만든 값으로 덮으면 그 사이
/// OS 나 컨트롤이 세운 비트를 지운다.
fn setDialogBodyOverflow(body: HWND, overflow: bool) bool {
    if (body == null) return false;
    const vscroll: isize = @intCast(WS_VSCROLL);
    const current = GetWindowLongPtrW(body, GWL_STYLE);
    const want = if (overflow) current | vscroll else current & ~vscroll;
    if (want == current) return false;
    _ = SetWindowLongPtrW(body, GWL_STYLE, want);
    return true;
}

fn dialogEditFormatWidth(control_w: c_int, horizontal_inset: c_int) c_int {
    return @max(1, control_w - horizontal_inset);
}

fn dialogControlBackgroundMode(child: HWND, body: HWND) c_int {
    return if (child == body) OPAQUE else TRANSPARENT;
}

fn dialogControlBrush(dc: HDC, child: HWND, body: HWND) HBRUSH {
    const mode = dialogControlBackgroundMode(child, body);
    _ = SetBkMode(dc, mode);
    if (mode == OPAQUE) _ = SetBkColor(dc, dialogBackgroundColor());
    return dialogBackgroundBrush();
}

fn brandedMessageBoxStyle(flags: c_uint) DWORD {
    return flags | MB_USERICON;
}

fn loadDialogIcon(hinstance: HINSTANCE, dpi: UINT) HICON {
    const size = dialogIconSize(dpi);
    return LoadImageW(hinstance, tildaz_icon_resource, IMAGE_ICON, size, size, LR_DEFAULTCOLOR);
}

/// 아이콘 그림을 컨트롤에 건다. `SS_REALSIZECONTROL` 이라 그려지는 크기는 컨트롤
/// 자리가 정하지만, 리소스 자체는 배율에 맞는 픽셀 크기로 불러야 또렷하다 —
/// 그래서 배율이 바뀌면 `loadDialogIcon` 을 다시 하고 이 함수로 갈아 끼운다 (#540).
fn setDialogIconImage(control: HWND, icon: HICON) void {
    if (control == null or icon == null) return;
    const icon_param: LPARAM = @bitCast(@intFromPtr(icon.?));
    _ = SendMessageW(control, STM_SETIMAGE, IMAGE_ICON, icon_param);
}

/// 자식은 **자리를 0 으로** 만들고 `applyScrollLayout` / `applyPromptLayout` 이 놓는다.
/// 좌표를 적는 자리가 코드에 한 곳뿐이어야 생성 경로와 `WM_DPICHANGED` 가 어긋나지
/// 않는다 (#540).
fn createDialogIconControl(parent: HWND, hinstance: HINSTANCE, icon: HICON) HWND {
    if (parent == null or icon == null) return null;
    const control = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        WS_CHILD | WS_VISIBLE | SS_ICON | SS_REALSIZECONTROL,
        0,
        0,
        0,
        0,
        parent,
        null,
        hinstance,
        null,
    ) orelse return null;
    setDialogIconImage(control, icon);
    return control;
}

fn createDialogSeparatorControl(parent: HWND, hinstance: HINSTANCE) HWND {
    return CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        WS_CHILD | WS_VISIBLE,
        0,
        0,
        0,
        0,
        parent,
        null,
        hinstance,
        null,
    );
}

fn createDialogFont(dpi: UINT, point_size: u32, weight: c_int) HFONT {
    const height: c_int = -@as(c_int, @intCast(@divTrunc(@as(u64, point_size) * dpi + 36, 72)));
    return CreateFontW(
        height,
        0,
        0,
        0,
        weight,
        0,
        0,
        0,
        1, // DEFAULT_CHARSET
        0,
        0,
        CLEARTYPE_QUALITY,
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"),
    );
}

fn setControlFont(control: HWND, font: HFONT) void {
    if (control == null or font == null) return;
    _ = SendMessageW(control, WM_SETFONT, @intFromPtr(font.?), 1);
}

/// #884 — 본문 `EDIT` 의 글꼴을 정하고 좌우 여백을 0 으로 둔다. 기본 여백이 있으면 본문이
/// 제목 · 구분선보다 안쪽에서 시작한다 (Linux · macOS 는 같은 선이다). `WM_SETFONT` 가 여백을
/// 글꼴 기준으로 되돌리므로 글꼴을 정한 **뒤에** 보낸다. 폭을 재는 숨은 `EDIT`
/// (`dialogEditHorizontalInset`) 도 이 함수를 써야 잰 폭과 실제 폭이 같다.
fn setBodyEditFont(edit: HWND, font: HFONT) void {
    if (edit == null) return;
    setControlFont(edit, font);
    _ = SendMessageW(edit, EM_SETMARGINS, EC_LEFTMARGIN | EC_RIGHTMARGIN, 0);
}

/// #884 — 읽기 전용 본문에 깜빡이는 커서를 보이지 않는다. `EDIT` 은 포커스를 받을 때 커서를
/// 만들고 잃을 때 없애므로, 받을 때마다 한 번 숨긴다. 선택 강조와 복사는 그대로다.
fn hideBodyCaret(wparam: WPARAM, lparam: LPARAM) bool {
    if (((wparam >> 16) & 0xffff) != EN_SETFOCUS) return false;
    const edit: HWND = @ptrFromInt(@as(usize, @bitCast(lparam)));
    _ = HideCaret(edit);
    return true;
}

fn rgb(r: u8, g: u8, b: u8) DWORD {
    return @as(DWORD, r) | (@as(DWORD, g) << 8) | (@as(DWORD, b) << 16);
}

/// UTF-8 을 WCHAR 버퍼에 codepoint 경계에서 잘라 인코딩 — buf 를 넘는 부분은
/// 버린다 (#282 C5). NUL 자리 위해 마지막 1칸을 비워 둠. 반환 = 기록된 WCHAR
/// 수(NUL 제외). 불완전/오류 byte 는 U+FFFD 로 치환해 항상 뭔가 표시.
/// UTF-16 units ≤ UTF-8 bytes 라 truncate 는 codepoint 를 쪼개지 않는다.
fn encodeTruncated(dst: []WCHAR, src: []const u8) usize {
    var out: usize = 0;
    var i: usize = 0;
    while (i < src.len and out + 2 < dst.len) { // +2: 최대 surrogate pair + NUL 여유
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            dst[out] = 0xFFFD;
            out += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) break;
        // #820 — `utf8Decode` (길이를 맞춰 넘겨야 하는 API) 는 0.17 에서 deprecated. 길이는 위에서
        // 확인했으니 그 길이의 함수를 고른다.
        const seq = src[i..];
        const decoded = switch (seq_len) {
            1 => seq[0],
            2 => std.unicode.utf8Decode2(seq[0..2].*),
            3 => std.unicode.utf8Decode3(seq[0..3].*),
            4 => std.unicode.utf8Decode4(seq[0..4].*),
            else => unreachable,
        };
        const cp = decoded catch {
            dst[out] = 0xFFFD;
            out += 1;
            i += 1;
            continue;
        };
        i += seq_len;
        if (cp < 0x10000) {
            if (out + 1 >= dst.len) break;
            dst[out] = @intCast(cp);
            out += 1;
        } else {
            // astral plane → UTF-16 surrogate pair.
            if (out + 2 >= dst.len) break;
            const v = cp - 0x10000;
            dst[out] = @intCast(0xD800 + (v >> 10));
            dst[out + 1] = @intCast(0xDC00 + (v & 0x3FF));
            out += 2;
        }
    }
    return out;
}

/// UTF-8 title / message 를 NUL-terminated WCHAR 버퍼에 인코딩 후
/// MessageBoxIndirectW + PE resource ID 1의 TildaZ icon으로 표시한다.
/// 호출. 한도 초과 시 잘라서라도 항상 표시 (#282 C5 — macOS 8KB / Linux 4096B
/// truncate 와 정합). 이전엔 overflow 시 dialog 없이 default 반환이라 긴
/// 메시지(예: config 검증 상세)에서 아무것도 안 떴다.
const message_box_text_capacity: usize = 4096;

fn messageBox(title: []const u8, message: []const u8, flags: c_uint) c_int {
    var title_buf: [256]WCHAR = undefined;
    var msg_buf: [message_box_text_capacity]WCHAR = undefined;
    const tlen = encodeTruncated(&title_buf, title);
    const mlen = encodeTruncated(&msg_buf, message);
    title_buf[tlen] = 0;
    msg_buf[mlen] = 0;

    const params = MSGBOXPARAMSW{
        .cbSize = @sizeOf(MSGBOXPARAMSW),
        .hwndOwner = null,
        .hInstance = GetModuleHandleW(null),
        .lpszText = @ptrCast(msg_buf[0..mlen :0]),
        .lpszCaption = @ptrCast(title_buf[0..tlen :0]),
        .dwStyle = brandedMessageBoxStyle(flags),
        .lpszIcon = tildaz_icon_resource,
        .dwContextHelpId = 0,
        .lpfnMsgBoxCallback = null,
        .dwLanguageId = 0,
    };
    return MessageBoxIndirectW(&params);
}

fn showNative(severity: dialog.Severity, title: []const u8, message: []const u8) void {
    _ = severity;
    _ = messageBox(title, message, MB_OK | MB_TOPMOST);
}

test "Windows native and custom dialog icon metrics are branded and DPI-aware" {
    try std.testing.expect((brandedMessageBoxStyle(MB_OK) & MB_USERICON) != 0);
    try std.testing.expectEqual(@as(c_int, 56), dialogIconSize(96));
    try std.testing.expectEqual(@as(c_int, 84), dialogIconSize(144));
    try std.testing.expectEqual(@as(c_int, 112), dialogIconSize(192));

    const dpis = [_]UINT{ 96, 144, 192 };
    const separator_heights = [_]c_int{ 2, 3, 4 };
    for (dpis, separator_heights) |dpi, expected_height| {
        const icon_y = scaled(20, dpi);
        const title_h = scaled(24, dpi);
        const body_line_h = scaled(20, dpi);
        const header = dialogHeaderGeometry(icon_y, title_h, body_line_h, dpi);
        try std.testing.expectEqual(expected_height, dialogSeparatorHeight(dpi));
        try std.testing.expectEqual(icon_y + dialogIconSize(dpi) + scaled(@intCast(ui_metrics.DIALOG_ICON_GAP_PT), dpi), header.title_y);
        try std.testing.expectEqual(title_h, header.title_h);
        try std.testing.expect(header.separator_y >= header.title_y + header.title_h);
        try std.testing.expect(header.separator_y + header.separator_h <= header.body_y);
        try std.testing.expect(header.body_y > header.title_y + header.title_h);
    }
    try std.testing.expectEqual(@as(DWORD, 0), dialogBodyEditStyle(false, true) & WS_BORDER);
    try std.testing.expectEqual(@as(DWORD, 0), dialogBodyEditStyle(true, false) & WS_BORDER);
    try std.testing.expect((dialogBodyEditStyle(false, true) & WS_VSCROLL) == 0);
    try std.testing.expect((dialogBodyEditStyle(true, false) & WS_VSCROLL) != 0);
}

pub fn show(rt: Runtime, severity: dialog.Severity, title: []const u8, message: []const u8) void {
    if (showScrollableText(rt.gpa, title, message, false) == null) {
        showNative(severity, title, message);
    }
}

var scroll_done = false;
var scroll_result = false;
var scroll_class_registered = false;
const scroll_class_name = std.unicode.utf8ToUtf16LeStringLiteral("TildaZScrollableDialogWindow");

/// 본문 다이얼로그의 자식 컨트롤들.
const ScrollControls = struct {
    icon: HWND = null,
    title: HWND = null,
    separator: HWND = null,
    body: HWND = null,
    ok: HWND = null,
    cancel: HWND = null,
};

/// 제목 · 본문 · 버튼 폰트 세 벌. 배율마다 새로 만든다.
const ScrollFonts = struct {
    title: HFONT = null,
    body: HFONT = null,
    button: HFONT = null,
};

fn createScrollFonts(dpi: UINT) ScrollFonts {
    return .{
        .title = createDialogFont(dpi, ui_metrics.DIALOG_TITLE_FONT_PT, FW_NORMAL),
        .body = createDialogFont(dpi, ui_metrics.DIALOG_BODY_FONT_PT, FW_NORMAL),
        // #884 — 버튼 글자는 본문 크기 · 약간 굵게다 (Linux 는 본문 크기 · 굵게).
        .button = createDialogFont(dpi, ui_metrics.DIALOG_BODY_FONT_PT, FW_BOLD),
    };
}

/// 배율 변화 경로에서만 본다. **세 벌이 다 있어야 갈아 끼운다** — 하나라도 null 이면
/// 그 컨트롤은 옛 폰트를 그대로 쓰는데 우리는 곧 그 폰트를 지우므로 dangling 이 된다.
/// (생성 경로는 예전처럼 null 을 허용한다. 그때는 지울 옛 폰트가 없다.)
fn scrollFontsComplete(fonts: ScrollFonts) bool {
    return fonts.title != null and fonts.body != null and fonts.button != null;
}

fn destroyScrollFonts(fonts: ScrollFonts) void {
    if (fonts.title != null) _ = DeleteObject(fonts.title);
    if (fonts.body != null) _ = DeleteObject(fonts.body);
    if (fonts.button != null) _ = DeleteObject(fonts.button);
}

fn setScrollFonts(controls: ScrollControls, fonts: ScrollFonts) void {
    setControlFont(controls.title, fonts.title);
    setBodyEditFont(controls.body, fonts.body);
    setControlFont(controls.ok, fonts.button);
    setControlFont(controls.cancel, fonts.button);
}

/// #540 — 창 프로시저가 배율 변화에 다시 배치하려면 생성 때 쓴 재료가 전부 필요하다.
/// 프로시저는 `callconv(.c)` 라 userdata 를 못 받으므로 모듈 전역에 둔다 (예전에도
/// `scroll_body` · `scroll_separator` 가 같은 이유로 전역이었다). 다이얼로그가 modal
/// 이라 한 번에 하나만 산다.
///
/// **GDI 자원의 소유자가 여기 하나다.** 지역 변수에 두고 `defer` 로 지우면, 배율
/// 변화가 폰트 · 아이콘을 바꿔치기한 뒤 그 지역 변수가 이미 지워진 핸들을 다시
/// 지운다 (double free). 텍스트는 `showScrollableText` 의 지역 버퍼를 가리키는데,
/// ctx 가 그 함수보다 오래 살지 않으므로 (`defer scroll_ctx = null`) dangling 이 없다.
const ScrollContext = struct {
    hwnd: HWND = null,
    hinstance: HINSTANCE,
    dpi: UINT,
    confirm: bool,
    /// #655 — Cancel 자리에 세울 글자. `null` 이면 표준 `Cancel`. 다이얼로그가 modal
    /// 이라 한 번에 하나만 살고, 이 버퍼는 `showScrollableText` 가 도는 동안만 쓰인다.
    secondary_label: ?[:0]const WCHAR = null,
    title_text: [:0]const WCHAR,
    body_text: [:0]const WCHAR,
    fonts: ScrollFonts,
    icon: HICON = null,
    separator_brush: HBRUSH = null,
    controls: ScrollControls = .{},
};

var scroll_ctx: ?ScrollContext = null;

/// #801 — 지금 떠 있는 우리 다이얼로그 창. 두 ctx 는 모달 루프 동안만 살아서 (`defer
/// scroll_ctx = null`) 이것이 곧 "다이얼로그가 떠 있는가" 다. `messageBox` fallback 은 OS 창이라
/// 세지 않는다.
fn activeDialogWindow() HWND {
    if (scroll_ctx) |ctx| if (ctx.hwnd != null) return ctx.hwnd;
    if (prompt_ctx) |ctx| if (ctx.hwnd != null) return ctx.hwnd;
    return null;
}

pub fn isOpen() bool {
    return activeDialogWindow() != null;
}

/// 전역 hotkey 를 받은 직후라 이 프로세스가 foreground 를 넘겨받을 수 있다 (`WM_HOTKEY`).
pub fn bringToFront() void {
    const hwnd = activeDialogWindow();
    if (hwnd == null) return;
    _ = SetForegroundWindow(hwnd);
}

/// #655 — 안내 모드에서 `IDCANCEL` 자리 버튼이 할 일. `null` 이면 그 버튼은 평소대로
/// 창을 닫는 취소다.
var scroll_inline_action: ?*const fn () void = null;

fn scrollWndProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(.c) LRESULT {
    if (msg == WM_COMMAND) {
        if (hideBodyCaret(wparam, lparam)) return 0;
        const id = wparam & 0xffff;
        if (id == IDOK) {
            scroll_result = true;
            scroll_done = true;
            return 0;
        }
        if (id == IDCANCEL) {
            // #655 — 안내 모드면 이 버튼이 취소가 아니라 **행동**이고, 창을 **닫지 않는다**.
            // 사용자는 목록을 보면서 파일을 고친다 — 편집기를 띄우자마자 무엇을 고쳐야
            // 하는지가 사라지면 안 된다.
            if (scroll_inline_action) |run| {
                run();
                return 0;
            }
            scroll_result = false;
            scroll_done = true;
            return 0;
        }
    }
    if (msg == WM_CLOSE) {
        scroll_result = false;
        scroll_done = true;
        return 0;
    }
    if (msg == WM_NEXTDLGCTL) {
        dialogNextControl(hwnd, wparam, lparam);
        return 0;
    }
    if (msg == WM_NCHITTEST) return dialogHitTest(hwnd, wparam, lparam);
    if (msg == WM_DRAWITEM) {
        drawDialogButton(lparam);
        return 1;
    }
    if (msg == WM_DPICHANGED) {
        // 우리 다이얼로그일 때만 다시 놓는다. 같은 클래스로 만드는 inset 측정용
        // scratch 창 (`dialogEditHorizontalInset`) 도 이 프로시저를 쓰므로 hwnd 를
        // 대조한다 — 그쪽은 보이지 않는 창이라 기본 처리로 충분하다.
        if (scroll_ctx) |*ctx| {
            if (ctx.hwnd == hwnd and ctx.hwnd != null) {
                const suggested: *const RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                relayoutScrollForDpi(ctx, @intCast(wparam & 0xffff), suggested.*);
                return 0;
            }
        }
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    if (msg == WM_CTLCOLORSTATIC) {
        const child: HWND = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const body: HWND = if (scroll_ctx) |ctx| blk: {
            if (child == ctx.controls.separator and ctx.separator_brush != null) {
                return @bitCast(@intFromPtr(ctx.separator_brush.?));
            }
            break :blk ctx.controls.body;
        } else null;
        const brush = dialogControlBrush(@ptrFromInt(wparam), child, body) orelse return 0;
        return @bitCast(@intFromPtr(brush));
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// #540 — 본문 다이얼로그의 배치 전체. **GDI 를 부르지 않는다** — 실측값은 인자로
/// 받고 wrap 높이만 `wrap` 으로 되묻는다. 생성 경로와 `WM_DPICHANGED` 가 이 함수
/// 하나를 쓰므로 두 경로의 배치가 어긋날 수 없고, 순수 함수라 단위 테스트가 된다.
fn scrollLayout(
    dpi: UINT,
    work: RECT,
    frame: FrameMetrics,
    metrics: TextMetrics,
    title_natural_w: c_int,
    body_natural_w: c_int,
    edit_inset: c_int,
    wrap: WrapMeasurer,
    confirm: bool,
    /// #795 — 세로 스크롤바 폭 (`editScrollbarWidth`). 스크롤이 생기면 `EDIT` 안에서 글 자리를
    /// 차지하므로 공통 규칙 4 가 그만큼 창을 넓힌다.
    scrollbar_w: c_int,
) ScrollLayout {
    const widths = dialogWidths(dpi, work, frame);
    const margin = widths.margin;

    const top = scaled(20, dpi);
    const header = dialogHeaderGeometry(top, metrics.title_h, metrics.body_line_h, dpi);
    const body_y = header.body_y;
    const gap = scaled(16, dpi);
    const buttons = dialogButtonSizes(metrics, dpi);
    const button_h = buttons.h;
    const bottom = scaled(20, dpi);
    const max_client_h = dialogMaxClientHeight(dpi, work, frame);
    // #655 — 본문은 화면의 절반을 넘지 않는다. 넘치면 EDIT 이 스크롤하므로 목록은
    // 하나도 잃지 않는다. 그 상한이 없으면 항목이 늘수록 창이 work area 높이까지
    // 자라서 뒤에 있는 config 와 대조할 수가 없다 (Linux 실측 955/1000 — #655 회차).
    // 상한은 **본문** 기준이다 — 창 전체를 자르면 고정 chrome 이 본문을 더 밀어낸다.
    const max_body_h = @min(
        @max(1, max_client_h - body_y - gap - button_h - bottom),
        ui_metrics.dialogBodyMaxHeightPx(work.bottom - work.top),
    );

    // #795 — 폭 · 넓히기 · 스크롤 판단은 세 OS 공통 (`dialog_fit.fit`). 여기서는 Windows 의
    // 값만 넘긴다 — EDIT 의 border/formatting inset 만큼 control 폭을 더 잡은 자연 폭, 그리고
    // 그 폭에서 잰 wrap 높이 (경계의 마지막 줄도 보존하려고 6 을 더한다), 그리고 세로 스크롤바
    // 폭. EDIT 은 스크롤바를 글 자리 안에 세워서, 예전처럼 0 을 넘기면 스크롤이 생길 때 가장 긴
    // 줄이 그만큼 모자라 접혔다 (#795 Windows 실측 — 경로 줄이 두 줄로).
    const measurer = struct {
        natural: c_int,
        wrap: WrapMeasurer,
        dpi: UINT,

        pub fn naturalWidth(self: @This()) c_int {
            return self.natural;
        }

        pub fn wrappedHeight(self: @This(), w: c_int) c_int {
            const measured = self.wrap.height(w);
            return if (measured > 0) measured + scaled(6, self.dpi) else scaled(130, self.dpi);
        }
    }{
        .natural = @max(title_natural_w, body_natural_w + edit_inset),
        .wrap = wrap,
        .dpi = dpi,
    };
    const fitted = dialog_fit.fit(c_int, measurer, .{
        .min_w = scaled(@intCast(ui_metrics.DIALOG_MIN_WIDTH_PT), dpi),
        .preferred_w = widths.preferred_content_w,
        .max_w = widths.max_content_w,
        .body_max_h = max_body_h,
        .scrollbar_w = scrollbar_w,
    });
    const content_w = fitted.width;
    const wrapped_h = fitted.height;
    const body_h = fitted.visible_height;
    const client_w = margin + content_w + margin;
    const button_y = body_y + body_h + gap;
    const client_h = button_y + button_h + bottom;
    const win_w = client_w + frame.w;
    const win_h = client_h + frame.h;
    const icon_size = dialogIconSize(dpi);
    // #884 — 버튼은 늘 가운데다 (Linux 와 같다). 둘이면 보조 버튼이 왼쪽이다.
    const pair_w = buttons.secondary_w + dialog_button_gap_px(dpi) + buttons.accept_w;
    const ok_x = if (confirm)
        @divTrunc(client_w - pair_w, 2) + pair_w - buttons.accept_w
    else
        @divTrunc(client_w - buttons.accept_w, 2);

    return .{
        .win_x = work.left + @divTrunc((work.right - work.left) - win_w, 2),
        .win_y = work.top + @divTrunc((work.bottom - work.top) - win_h, 2),
        .win_w = win_w,
        .win_h = win_h,
        .client_w = client_w,
        .client_h = client_h,
        // #805 — 아이콘은 제목 · 본문과 같은 왼쪽 선 (macOS NSAlert 와 같은 자리).
        .icon = .{ .x = margin, .y = top, .w = icon_size, .h = icon_size },
        .title = .{ .x = margin, .y = header.title_y, .w = content_w, .h = header.title_h },
        .separator = .{ .x = margin, .y = header.separator_y, .w = content_w, .h = header.separator_h },
        .body = .{ .x = margin, .y = body_y, .w = content_w, .h = body_h },
        .ok = .{ .x = ok_x, .y = button_y, .w = buttons.accept_w, .h = button_h },
        .cancel = if (confirm) .{
            .x = ok_x - dialog_button_gap_px(dpi) - buttons.secondary_w,
            .y = button_y,
            .w = buttons.secondary_w,
            .h = button_h,
        } else .{},
        .overflow = wrapped_h > body_h,
    };
}

const ScrollLayout = struct {
    win_x: c_int,
    win_y: c_int,
    win_w: c_int,
    win_h: c_int,
    client_w: c_int,
    client_h: c_int,
    icon: ControlRect,
    title: ControlRect,
    separator: ControlRect,
    body: ControlRect,
    ok: ControlRect,
    cancel: ControlRect,
    overflow: bool,
};

/// 실측 + 배치. GDI 는 전부 여기서 하고 계산은 `scrollLayout` 이 한다.
/// null = `EDIT` 의 formatting inset 을 못 쟀다 (예전과 같은 실패 조건).
fn measureScrollLayout(
    hinstance: HINSTANCE,
    dpi: UINT,
    work: RECT,
    title_w: [:0]const WCHAR,
    body_w: [:0]const WCHAR,
    fonts: ScrollFonts,
    confirm: bool,
    /// 보조 버튼의 글자. `null` 이면 표준 `Cancel` (`confirm` 일 때만 버튼이 있다).
    secondary_label: ?[:0]const WCHAR,
) ?ScrollLayout {
    const edit_inset = dialogEditHorizontalInset(hinstance, scroll_class_name, fonts.body, dpi, work) orelse return null;
    const frame = dialogFrameMetrics(dpi);
    const widths = dialogWidths(dpi, work, frame);

    var metrics = TextMetrics{ .title_h = scaled(24, dpi), .body_line_h = scaled(20, dpi) };
    var title_natural_w: c_int = 0;
    var body_natural_w: c_int = 0;
    var wrap_ctx = DcWrapMeasurer{ .dc = null, .text = body_w, .inset = edit_inset };

    const dc = GetDC(null);
    var previous: ?*anyopaque = null;
    if (dc != null) {
        metrics.accept_w = dialogButtonWidth(dc, fonts.button, std.unicode.utf8ToUtf16LeStringLiteral(messages.button_ok), dpi);
        if (confirm) metrics.secondary_w = dialogButtonWidth(dc, fonts.button, scrollSecondaryLabel(secondary_label), dpi);
        previous = if (fonts.title != null)
            SelectObject(dc, fonts.title)
        else if (fonts.body != null)
            SelectObject(dc, fonts.body)
        else
            null;
        var title_rect = RECT{ .left = 0, .top = 0, .right = widths.max_content_w, .bottom = 0 };
        _ = DrawTextW(dc, title_w.ptr, @intCast(title_w.len), &title_rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        if (title_rect.bottom > 0) metrics.title_h = @intCast(title_rect.bottom);
        title_natural_w = @max(0, title_rect.right - title_rect.left);

        if (fonts.body != null) _ = SelectObject(dc, fonts.body);
        var body_line_rect = RECT{ .left = 0, .top = 0, .right = widths.max_content_w, .bottom = 0 };
        const body_line_sample = std.unicode.utf8ToUtf16LeStringLiteral("Ag");
        _ = DrawTextW(dc, body_line_sample, 2, &body_line_rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        if (body_line_rect.bottom > 0) metrics.body_line_h = @intCast(body_line_rect.bottom);
        body_natural_w = longestExplicitLineWidth(dc, body_w);
        // 본문 폰트가 select 된 채로 넘긴다 — wrap 측정이 같은 DC 를 쓴다.
        wrap_ctx.dc = dc;
    }

    const layout = scrollLayout(
        dpi,
        work,
        frame,
        metrics,
        title_natural_w,
        body_natural_w,
        edit_inset,
        wrap_ctx.measurer(),
        confirm,
        editScrollbarWidth(dpi),
    );

    if (dc != null) {
        if (previous != null) _ = SelectObject(dc, previous);
        _ = ReleaseDC(null, dc);
    }
    return layout;
}

/// 보조 버튼의 글자 — 안내 다이얼로그는 `Open Config` (#655), 그 밖은 `Cancel`.
fn scrollSecondaryLabel(label: ?[:0]const WCHAR) [*:0]const WCHAR {
    return if (label) |l| l.ptr else std.unicode.utf8ToUtf16LeStringLiteral(messages.button_cancel);
}

fn applyScrollLayout(hwnd: HWND, controls: ScrollControls, layout: ScrollLayout) void {
    _ = SetWindowPos(
        hwnd,
        null,
        layout.win_x,
        layout.win_y,
        layout.win_w,
        layout.win_h,
        SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
    );
    moveControl(controls.icon, layout.icon, 0);
    moveControl(controls.title, layout.title, 0);
    moveControl(controls.separator, layout.separator, 0);
    const body_style_changed = setDialogBodyOverflow(controls.body, layout.overflow);
    moveControl(controls.body, layout.body, if (body_style_changed) SWP_FRAMECHANGED else 0);
    moveControl(controls.ok, layout.ok, 0);
    moveControl(controls.cancel, layout.cancel, 0);
}

/// #540 — 배율이 바뀌었을 때 창과 자식을 새 DPI 로 다시 놓는다.
///
/// **실패하면 아무것도 바꾸지 않는다.** 폰트 · 아이콘 · 배치를 모두 만들어 본 뒤에야
/// 옛 자원을 놓아주므로, 중간에 실패해도 다이얼로그는 이전 배율 그대로 쓸 수 있다.
/// (자식을 파괴하고 다시 만드는 방식이었다면 그 자리에서 빈 창이 남고, 이 이슈가
/// 고치려는 "마우스로 닫을 수 없다" 가 그대로 재현된다.)
fn relayoutScrollForDpi(ctx: *ScrollContext, new_dpi: UINT, suggested: RECT) void {
    // ① 제안 rect 로 먼저 옮긴다. 창이 새 모니터에 올라가야 `dialogWorkArea` 가 그
    //    모니터의 work area 를 준다 — 크기는 ③에서 다시 정하므로 여기서는 자리만
    //    맞으면 된다.
    _ = SetWindowPos(
        ctx.hwnd,
        null,
        suggested.left,
        suggested.top,
        suggested.right - suggested.left,
        suggested.bottom - suggested.top,
        SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
    );

    // ② 새 배율의 GDI 자원.
    const fonts = createScrollFonts(new_dpi);
    if (!scrollFontsComplete(fonts)) {
        destroyScrollFonts(fonts);
        return;
    }
    const icon = loadDialogIcon(ctx.hinstance, new_dpi) orelse {
        destroyScrollFonts(fonts);
        return;
    };

    // ③ 새 폰트로 다시 재고 배치를 계산한다.
    const work = dialogWorkArea(ctx.hwnd);
    const layout = measureScrollLayout(
        ctx.hinstance,
        new_dpi,
        work,
        ctx.title_text,
        ctx.body_text,
        fonts,
        ctx.confirm,
        ctx.secondary_label,
    ) orelse {
        _ = DestroyIcon(icon);
        destroyScrollFonts(fonts);
        return;
    };

    // ④ 새 폰트를 컨트롤에 건 **뒤에** 옛 것을 지운다 — 쓰이는 중인 GDI 객체를 지우면
    //    안 된다.
    const old_fonts = ctx.fonts;
    const old_icon = ctx.icon;
    ctx.fonts = fonts;
    ctx.icon = icon;
    ctx.dpi = new_dpi;
    setScrollFonts(ctx.controls, fonts);
    setDialogIconImage(ctx.controls.icon, icon);
    applyScrollLayout(ctx.hwnd, ctx.controls, layout);
    _ = InvalidateRect(ctx.hwnd, null, 1);
    destroyScrollFonts(old_fonts);
    if (old_icon != null) _ = DestroyIcon(old_icon);
}

fn ensureScrollClass(hinstance: HINSTANCE) bool {
    if (scroll_class_registered) return true;
    const class_icon = LoadIconW(hinstance, tildaz_icon_resource);
    const wc = WNDCLASSEXW{
        .cbSize = @sizeOf(WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = scrollWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = class_icon,
        .hCursor = LoadCursorW(null, IDC_ARROW),
        .hbrBackground = dialogBackgroundBrush(),
        .lpszMenuName = null,
        .lpszClassName = scroll_class_name,
        .hIconSm = class_icon,
    };
    if (RegisterClassExW(&wc) == 0) return false;
    scroll_class_registered = true;
    return true;
}

fn dialogEditTextAlloc(allocator: std.mem.Allocator, body: []const u8) ![:0]WCHAR {
    var extra: usize = 0;
    for (body, 0..) |byte, i| {
        if (byte == '\n' and (i == 0 or body[i - 1] != '\r')) extra += 1;
    }
    const normalized = try allocator.alloc(u8, body.len + extra);
    defer allocator.free(normalized);

    var out: usize = 0;
    for (body, 0..) |byte, i| {
        if (byte == '\n' and (i == 0 or body[i - 1] != '\r')) {
            normalized[out] = '\r';
            out += 1;
        }
        normalized[out] = byte;
        out += 1;
    }
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, normalized);
}

test "#314 Windows About conversion preserves long UTF-8 and normalizes line endings" {
    const body = "첫째 줄\n" ++ test_text.repeat("경로", 800) ++ "\n마지막 줄";
    const wide = try dialogEditTextAlloc(std.testing.allocator, body);
    defer std.testing.allocator.free(wide);
    const round_trip = try std.unicode.utf16LeToUtf8Alloc(std.testing.allocator, wide);
    defer std.testing.allocator.free(round_trip);

    try std.testing.expect(round_trip.len > 2048);
    try std.testing.expect(std.mem.startsWith(u8, round_trip, "첫째 줄\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, round_trip, "\r\n마지막 줄"));
}

fn longestExplicitLineWidth(dc: HDC, text: []const WCHAR) c_int {
    var longest: c_int = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i < text.len and text[i] != '\r' and text[i] != '\n') continue;
        var line = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        _ = DrawTextW(dc, text.ptr + start, @intCast(i - start), &line, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        longest = @max(longest, @as(c_int, @intCast(line.right)));
        if (i < text.len and text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
        start = i + 1;
    }
    return longest;
}

fn wrappedDialogTextHeight(dc: HDC, text: []const WCHAR, content_w: c_int, horizontal_inset: c_int) c_int {
    var rect = RECT{
        .left = 0,
        .top = 0,
        .right = dialogEditFormatWidth(content_w, horizontal_inset),
        .bottom = 0,
    };
    _ = DrawTextW(dc, text.ptr, @intCast(text.len), &rect, DT_CALCRECT | DT_WORDBREAK | DT_EDITCONTROL | DT_NOPREFIX);
    return @max(0, rect.bottom);
}

fn dialogWorkArea(owner: HWND) RECT {
    const monitor = MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST);
    if (monitor != null) {
        var info = MONITORINFO{
            .cbSize = @sizeOf(MONITORINFO),
            .rcMonitor = undefined,
            .rcWork = undefined,
            .dwFlags = 0,
        };
        if (GetMonitorInfoW(monitor, &info) != 0) return info.rcWork;
    }
    return .{
        .left = 0,
        .top = 0,
        .right = GetSystemMetrics(SM_CXSCREEN),
        .bottom = GetSystemMetrics(SM_CYSCREEN),
    };
}

fn dialogOwner() HWND {
    const candidate = GetForegroundWindow();
    if (candidate == null) return null;
    var process_id: DWORD = 0;
    _ = GetWindowThreadProcessId(candidate, &process_id);
    return if (process_id == GetCurrentProcessId()) candidate else null;
}

/// null이면 본문이 화면 안에 들어오거나 custom window 준비에 실패해 caller가
/// native 경로를 사용해야 한다. 값이 있으면 window를 표시했으며 confirm 여부에
/// 따라 OK(true) / Cancel(false) 결과를 돌려준다.
fn showScrollableText(gpa: std.mem.Allocator, title: []const u8, body: []const u8, confirm: bool) ?bool {
    return showScrollableTextLabeled(gpa, title, body, confirm, null);
}

/// #655 — `secondary_label` 은 Cancel 자리의 글자. `null` 이면 표준 `Cancel`.
fn showScrollableTextLabeled(gpa: std.mem.Allocator, title: []const u8, body: []const u8, confirm: bool, secondary_label: ?[]const u8) ?bool {
    // #821 — 본체 할당자 (`Runtime.gpa`). 예전에는 `page_allocator` 를 직접 썼다 —
    // 할당마다 OS 페이지를 받고, 개발 빌드의 누수 검사 밖이었다.
    const allocator = gpa;
    const title_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, title) catch return null;
    defer allocator.free(title_w);
    const body_w = dialogEditTextAlloc(allocator, body) catch return null;
    defer allocator.free(body_w);

    const hinstance = GetModuleHandleW(null);
    if (!ensureScrollClass(hinstance)) return null;

    // 현재 TildaZ window만 owner로 삼는다. focus가 다른
    // process로 넘어간 찰나에 그 앱 window를 disable하는 일은 없어야 한다.
    const owner = dialogOwner();
    const window_dpi = if (owner != null) GetDpiForWindow(owner) else 0;
    const dpi = if (window_dpi != 0) window_dpi else GetDpiForSystem();

    // #540 — GDI 자원의 소유를 ctx 한 곳으로 모은다. 여기부터의 모든 `return null` 이
    // 아래 defer 하나로 정리되고, 배율 변화가 폰트 · 아이콘을 바꿔치기해도 *마지막*
    // 값이 지워진다 (지역 변수에 두면 바꿔치기된 뒤 이미 지운 핸들을 또 지운다).
    const secondary_w: ?[:0]const WCHAR = if (secondary_label) |label|
        (std.unicode.utf8ToUtf16LeAllocZ(allocator, label) catch null)
    else
        null;
    defer if (secondary_w) |w| allocator.free(w);

    scroll_ctx = .{
        .hinstance = hinstance,
        .dpi = dpi,
        .confirm = confirm,
        .secondary_label = secondary_w,
        .title_text = title_w,
        .body_text = body_w,
        .fonts = createScrollFonts(dpi),
    };
    defer {
        if (scroll_ctx) |leftover| {
            destroyScrollFonts(leftover.fonts);
            if (leftover.icon != null) _ = DestroyIcon(leftover.icon);
            if (leftover.separator_brush != null) _ = DeleteObject(leftover.separator_brush);
        }
        scroll_ctx = null;
    }
    const ctx = &scroll_ctx.?;

    const work = dialogWorkArea(owner);
    const layout = measureScrollLayout(hinstance, dpi, work, title_w, body_w, ctx.fonts, confirm, ctx.secondary_label) orelse return null;

    ctx.icon = loadDialogIcon(hinstance, dpi) orelse return null;
    ctx.separator_brush = CreateSolidBrush(dialogSeparatorColor()) orelse return null;

    const hwnd = CreateWindowExW(
        dialog_frame_ex_style,
        scroll_class_name,
        title_w.ptr,
        dialog_frame_style,
        layout.win_x,
        layout.win_y,
        layout.win_w,
        layout.win_h,
        owner,
        null,
        hinstance,
        null,
    ) orelse return null;
    defer _ = DestroyWindow(hwnd);
    applyDialogFrameLook(hwnd);
    ctx.hwnd = hwnd;
    // owner 를 다이얼로그가 닫힐 때까지 비활성으로 둔다 — 이것이 modal 이다 (#567).
    //
    // **`defer` 를 `if` 안에 두면 안 된다.** Zig 의 `defer` 는 함수가 아니라 그
    // 블록이 끝날 때 도는데, 예전 코드는 `if (owner != null) { EnableWindow(0);
    // defer { EnableWindow(1); } }` 라 disable 과 enable 이 연달아 실행됐다. 그래서
    // modal 이 한 번도 안 걸렸다.
    //
    // 되살리는 순서도 정해져 있다 — 이 defer 는 `DestroyWindow` 의 defer 보다 **뒤에**
    // 등록되므로 LIFO 로 **먼저** 돈다. owner 를 살린 뒤에 다이얼로그를 없애야 그 틈에
    // OS 가 남의 앱을 foreground 로 올리지 않는다.
    if (owner != null) _ = EnableWindow(owner, 0);
    defer if (owner != null) {
        _ = EnableWindow(owner, 1);
        _ = SetForegroundWindow(owner);
    };

    // 자식은 자리를 0 으로 만들고 `applyScrollLayout` 이 놓는다 — 좌표를 적는 자리가
    // 한 곳뿐이어야 생성 경로와 `WM_DPICHANGED` 가 어긋나지 않는다 (#540).
    ctx.controls.icon = createDialogIconControl(hwnd, hinstance, ctx.icon) orelse return null;
    ctx.controls.title = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        title_w.ptr,
        WS_CHILD | WS_VISIBLE | SS_NOPREFIX,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        hinstance,
        null,
    ) orelse return null;
    ctx.controls.separator = createDialogSeparatorControl(hwnd, hinstance) orelse return null;
    ctx.controls.body = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        dialogBodyEditStyle(layout.overflow, true),
        0,
        0,
        0,
        0,
        hwnd,
        null,
        hinstance,
        null,
    ) orelse return null;
    if (SetWindowTextW(ctx.controls.body, body_w.ptr) == 0) return null;
    _ = SendMessageW(ctx.controls.body, EM_SETSEL, 0, 0);

    // #884 — 보조 버튼을 먼저 만든다. Tab 순서가 만든 순서라서, 화면의 왼쪽 → 오른쪽과 같아진다.
    if (confirm) {
        // #655 — 안내 다이얼로그는 이 자리에 `Open Config` 를 세운다. 기본은 `Cancel`.
        const secondary = scrollSecondaryLabel(ctx.secondary_label);
        ctx.controls.cancel = CreateWindowExW(
            0,
            std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
            secondary,
            WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
            0,
            0,
            0,
            0,
            hwnd,
            @ptrFromInt(IDCANCEL),
            hinstance,
            null,
        ) orelse return null;
    }
    ctx.controls.ok = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral(messages.button_ok),
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0,
        0,
        0,
        0,
        hwnd,
        @ptrFromInt(IDOK),
        hinstance,
        null,
    ) orelse return null;
    setScrollFonts(ctx.controls, ctx.fonts);
    applyScrollLayout(hwnd, ctx.controls, layout);

    _ = ShowWindow(hwnd, SW_SHOW);
    _ = SetFocus(ctx.controls.body);
    scroll_done = false;
    scroll_result = false;
    var msg: MSG = undefined;
    while (!scroll_done and GetMessageW(&msg, null, 0, 0) > 0) {
        if ((msg.message == WM_KEYDOWN or msg.message == WM_SYSKEYDOWN) and
            (msg.wParam == VK_RETURN or msg.wParam == VK_ESCAPE))
        {
            // #884 — 포커스가 보조 버튼에 있으면 Enter 는 그 버튼을 누른다 (Windows 관례).
            // 그 밖에는 예전대로 Enter 가 기본 버튼이다.
            if (msg.wParam == VK_RETURN and ctx.controls.cancel != null and GetFocus() == ctx.controls.cancel) {
                _ = SendMessageW(hwnd, WM_COMMAND, IDCANCEL, @bitCast(@intFromPtr(ctx.controls.cancel.?)));
                continue;
            }
            scroll_result = msg.wParam == VK_RETURN;
            scroll_done = true;
            continue;
        }
        if (IsDialogMessageW(hwnd, &msg) == 0) {
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
    }
    return scroll_result;
}

/// About은 본문 선택·복사를 위해 항상 custom text window를 사용한다. 짧으면
/// 본문 자연 높이만 쓰고, 화면을 넘을 때만 OS scrollbar가 나타난다.
pub fn showAboutAlert(rt: Runtime, title: []const u8, message: []const u8) void {
    if (showScrollableText(rt.gpa, title, message, false) == null) showNative(.info, title, message);
}

/// 모든 정상 fatal은 branded custom layout을 사용한다. custom window 생성 자체가
/// 실패할 때만 native MessageBoxIndirectW로 메시지를 보존한다.
pub fn showFatal(rt: Runtime, title: []const u8, message: []const u8) void {
    if (showScrollableText(rt.gpa, title, message, false) == null) showNative(.err, title, message);
}

/// OK / Cancel 두 버튼 확인 다이얼로그. #250 — 표준 매핑(Enter=OK, Esc=Cancel)
/// 으로 통일. 기본 버튼 = 첫 번째(OK) 이므로 `MB_DEFBUTTON2`(Cancel 기본) 제거 →
/// Enter=OK. Esc 는 MB_OKCANCEL 에서 항상 Cancel. (#116 의 'Cancel 기본 — Enter
/// 종료 방지' 폐기 — 다이얼로그 출현 자체가 speed bump.)
/// 반환: OK → true, Cancel / 닫기 → false.
/// #655 — 안내 + 행동. `showConfirm` 과 같은 창인데 Cancel 자리의 글자만 다르다.
///
/// `MessageBoxW` fallback 은 **행동 버튼을 내지 못한다** — `MB_OKCANCEL` 의 글자는
/// OS 가 정하고 바꿀 방법이 없다. 그 경우 안내만 내고 false 를 준다: 안내를 잃는 것보다
/// 행동 하나를 잃는 쪽이 낫고, 그 경로는 커스텀 창을 못 띄운 예외 상황이다.
pub fn showNoticeWithAction(rt: Runtime, title: []const u8, message: []const u8, action_label: []const u8, on_action: *const fn () void) void {
    scroll_inline_action = on_action;
    defer scroll_inline_action = null;
    if (showScrollableTextLabeled(rt.gpa, title, message, true, action_label)) |_| return;
    log.appendLine("dialog", "custom window unavailable — notice shown without its action button", .{});
    _ = messageBox(title, message, MB_OK | MB_TOPMOST);
}

pub fn showConfirm(rt: Runtime, title: []const u8, message: []const u8) bool {
    if (showScrollableText(rt.gpa, title, message, true)) |result| return result;
    // MessageBoxIndirectW 자체 실패(0 반환) 시 result != IDOK → false (안전 default).
    const result = messageBox(
        title,
        message,
        MB_OKCANCEL | MB_TOPMOST,
    );
    return result == IDOK;
}

var prompt_done = false;
var prompt_ok = false;
var prompt_validator: ?dialog.HotkeyValidator = null;
var prompt_class_registered = false;
const prompt_class_name = std.unicode.utf8ToUtf16LeStringLiteral("TildaZPromptWindow");

/// 핫키 캡처 다이얼로그의 자식 컨트롤들. `capture` 는 잡은 조합을 큰 글씨로 보여
/// 주는 STATIC 이다 (편집이 아니라 표시라 `EDIT` 이 아니다).
const PromptControls = struct {
    icon: HWND = null,
    title: HWND = null,
    separator: HWND = null,
    message: HWND = null,
    capture: HWND = null,
    status: HWND = null,
    cancel: HWND = null,
    create: HWND = null,
};

const PromptFonts = struct {
    title: HFONT = null,
    /// 메시지 · 상태가 함께 쓴다.
    body: HFONT = null,
    /// 캡처한 조합 표시 — 크고 굵다.
    capture: HFONT = null,
    /// #884 — 버튼. 본문 크기 · 약간 굵게.
    button: HFONT = null,
};

fn createPromptFonts(dpi: UINT) PromptFonts {
    return .{
        .title = createDialogFont(dpi, ui_metrics.DIALOG_TITLE_FONT_PT, FW_NORMAL),
        .body = createDialogFont(dpi, ui_metrics.DIALOG_BODY_FONT_PT, FW_NORMAL),
        .capture = createDialogFont(dpi, ui_metrics.DIALOG_CAPTURE_FONT_PT, FW_SEMIBOLD),
        .button = createDialogFont(dpi, ui_metrics.DIALOG_BODY_FONT_PT, FW_BOLD),
    };
}

/// `scrollFontsComplete` 와 같은 이유 — 배율 변화 경로에서만 본다.
fn promptFontsComplete(fonts: PromptFonts) bool {
    return fonts.title != null and fonts.body != null and fonts.capture != null and fonts.button != null;
}

fn destroyPromptFonts(fonts: PromptFonts) void {
    if (fonts.title != null) _ = DeleteObject(fonts.title);
    if (fonts.body != null) _ = DeleteObject(fonts.body);
    if (fonts.capture != null) _ = DeleteObject(fonts.capture);
    if (fonts.button != null) _ = DeleteObject(fonts.button);
}

fn setPromptFonts(controls: PromptControls, fonts: PromptFonts) void {
    setControlFont(controls.title, fonts.title);
    setBodyEditFont(controls.message, fonts.body);
    setControlFont(controls.capture, fonts.capture);
    setControlFont(controls.status, fonts.body);
    setControlFont(controls.cancel, fonts.button);
    setControlFont(controls.create, fonts.button);
}

/// `ScrollContext` 와 같은 역할 · 같은 소유 규칙이다 (#540).
const PromptContext = struct {
    hwnd: HWND = null,
    hinstance: HINSTANCE,
    dpi: UINT,
    title_text: [:0]const WCHAR,
    message_text: [:0]const WCHAR,
    fonts: PromptFonts,
    icon: HICON = null,
    separator_brush: HBRUSH = null,
    controls: PromptControls = .{},
};

var prompt_ctx: ?PromptContext = null;

fn promptControls() PromptControls {
    return if (prompt_ctx) |ctx| ctx.controls else .{};
}

fn promptWndProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(.c) LRESULT {
    if (msg == WM_COMMAND) {
        if (hideBodyCaret(wparam, lparam)) return 0;
        const id = wparam & 0xffff;
        if (id == IDOK) {
            if (!promptAccept()) return 0;
            prompt_ok = true;
            prompt_done = true;
            return 0;
        }
        if (id == IDCANCEL) {
            prompt_ok = false;
            prompt_done = true;
            return 0;
        }
    } else if (msg == WM_CLOSE) {
        prompt_ok = false;
        prompt_done = true;
        return 0;
    } else if (msg == WM_NCHITTEST) {
        return dialogHitTest(hwnd, wparam, lparam);
    } else if (msg == WM_DRAWITEM) {
        const dis: *const DRAWITEMSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        if (dis.hwndItem != null and dis.hwndItem == promptControls().status) {
            drawPromptStatus(dis);
        } else {
            drawDialogButton(lparam);
        }
        return 1;
    } else if (msg == WM_DPICHANGED) {
        // `scrollWndProc` 와 같은 규칙 — 우리 창일 때만 다시 놓는다.
        if (prompt_ctx) |*ctx| {
            if (ctx.hwnd == hwnd and ctx.hwnd != null) {
                const suggested: *const RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                relayoutPromptForDpi(ctx, @intCast(wparam & 0xffff), suggested.*);
                return 0;
            }
        }
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    } else if (msg == WM_CTLCOLORSTATIC) {
        const child: HWND = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const dc: HDC = @ptrFromInt(wparam);
        const controls = promptControls();
        if (prompt_ctx) |ctx| {
            if (child == controls.separator and ctx.separator_brush != null) {
                return @bitCast(@intFromPtr(ctx.separator_brush.?));
            }
        }
        // #869 — 문제는 빨강, 안내는 본문 색 (그대로 둔다) 이다.
        if (child == controls.status and prompt_status_tone == .problem) _ = SetTextColor(dc, rgb(196, 43, 28));
        const brush = dialogControlBrush(dc, child, controls.message) orelse return 0;
        return @bitCast(@intFromPtr(brush));
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn promptText(buf: []u8) ?[]const u8 {
    const capture = promptControls().capture;
    if (capture == null) return null;
    var wide: [256]WCHAR = undefined;
    const copied = GetWindowTextW(capture, &wide, wide.len);
    if (copied <= 0) return null;
    const len = std.unicode.utf16LeToUtf8(buf, wide[0..@intCast(copied)]) catch return null;
    return buf[0..len];
}

fn updatePromptValidation() bool {
    const controls = promptControls();
    var text_buf: [256]u8 = undefined;
    const text = promptText(&text_buf) orelse {
        if (controls.create != null) _ = EnableWindow(controls.create, 0);
        clearPromptStatusText(controls.status);
        return false;
    };
    const result = if (prompt_validator) |validator| validator.validate(text) else dialog.HotkeyValidation.check_failed;
    return setPromptStatus(result);
}

/// #869 — 캡처 칸에 지금 보이는 것과 마지막으로 본 수식키 상태. config 이름 (`name`) 만 고를
/// 수 있다. 수식키를 눌렀는지 뗐는지는 `hotkey_status.onModifiers` 가 가른다.
var prompt_capture_kind: hotkey_status.FieldKind = .empty;
var prompt_modifiers: u32 = 0;

/// #869 — 떠 있는 캡처 창 상태 문구의 어조. `WM_CTLCOLORSTATIC` 이 색을 고를 때 읽는다.
var prompt_status_tone: hotkey_status.Tone = .problem;
/// #919 — 상태 칸에 그릴 글자 (UTF-8). `drawPromptStatus` 가 줄을 나누고 이름을 가르는 데 쓴다.
var prompt_status_buf: [hotkey_status.max_used_text]u8 = undefined;
var prompt_status_len: usize = 0;

/// #919 — 상태 칸을 그린다. 줄마다 가운데에 두고, 쓰임 줄 (`TildaZ 0: new_tab`) 은 이름만 굵은 글꼴
/// (`fonts.button` — 본문 크기 · 굵게) 로 그린다 (`hotkey_status.styledLine` — 세 OS 공통 규칙). 다른
/// 문구는 예전 `SS_CENTER` 와 같게 `DT_WORDBREAK` 로 접는다 — 창 크기를 잰 측정기 (`DcStatusMeasurer`)
/// 와 같은 접기다.
fn drawPromptStatus(dis: *const DRAWITEMSTRUCT) void {
    const ctx = prompt_ctx orelse return;
    const dc = dis.hDC;
    if (dc == null) return;
    _ = FillRect(dc, &dis.rcItem, dialogBackgroundBrush());
    _ = SetBkMode(dc, TRANSPARENT);
    _ = SetTextColor(dc, if (prompt_status_tone == .problem) rgb(196, 43, 28) else GetSysColor(COLOR_WINDOWTEXT));
    const previous = SelectObject(dc, ctx.fonts.body);
    defer {
        if (previous != null) _ = SelectObject(dc, previous);
    }
    const left = dis.rcItem.left;
    const width = dis.rcItem.right - dis.rcItem.left;
    var y = dis.rcItem.top;
    var lines = std.mem.splitScalar(u8, prompt_status_buf[0..prompt_status_len], '\n');
    while (lines.next()) |line| {
        const styled = hotkey_status.styledLine(line);
        if (styled.strong.len == 0) {
            var buf: [256]WCHAR = undefined;
            const w = DcStatusMeasurer.wide(&buf, line);
            var rect = RECT{ .left = left, .top = y, .right = left + width, .bottom = y };
            _ = DrawTextW(dc, w.ptr, @intCast(w.len), &rect, DT_CALCRECT | DT_WORDBREAK | DT_CENTER | DT_NOPREFIX);
            const h = rect.bottom - rect.top;
            rect = .{ .left = left, .top = y, .right = left + width, .bottom = y + h };
            _ = DrawTextW(dc, w.ptr, @intCast(w.len), &rect, DT_WORDBREAK | DT_CENTER | DT_NOPREFIX);
            y += h;
            continue;
        }
        const pieces = [_]struct { text: []const u8, bold: bool }{
            .{ .text = styled.plain, .bold = false },
            .{ .text = styled.strong, .bold = true },
            .{ .text = styled.tail, .bold = false },
        };
        var widths: [3]c_int = .{ 0, 0, 0 };
        var line_h: c_int = 0;
        for (pieces, 0..) |piece, i| {
            _ = SelectObject(dc, if (piece.bold) ctx.fonts.button else ctx.fonts.body);
            const size = singleLineSize(dc, piece.text);
            widths[i] = size.w;
            line_h = @max(line_h, size.h);
        }
        var x = left + @divTrunc(width - (widths[0] + widths[1] + widths[2]), 2);
        for (pieces, 0..) |piece, i| {
            if (piece.text.len == 0) continue;
            _ = SelectObject(dc, if (piece.bold) ctx.fonts.button else ctx.fonts.body);
            var buf: [256]WCHAR = undefined;
            const w = DcStatusMeasurer.wide(&buf, piece.text);
            var rect = RECT{ .left = x, .top = y, .right = x + widths[i], .bottom = y + line_h };
            _ = DrawTextW(dc, w.ptr, @intCast(w.len), &rect, DT_SINGLELINE | DT_NOPREFIX);
            x += widths[i];
        }
        _ = SelectObject(dc, ctx.fonts.body);
        y += line_h;
    }
}

/// 상태 칸을 비운다. 그리기 버퍼와 컨트롤의 글자를 함께 비우고 다시 그린다.
fn clearPromptStatusText(status: HWND) void {
    prompt_status_len = 0;
    if (status == null) return;
    _ = SetWindowTextW(status, std.unicode.utf8ToUtf16LeStringLiteral(""));
    _ = InvalidateRect(status, null, 1);
}

const TextSize = struct { w: c_int, h: c_int };

fn singleLineSize(dc: HDC, text: []const u8) TextSize {
    var buf: [256]WCHAR = undefined;
    const w = DcStatusMeasurer.wide(&buf, text);
    // 빈 조각도 줄 높이는 잰다 — 글자 하나 (`M`) 로.
    const probe = if (w.len > 0) w else std.unicode.utf8ToUtf16LeStringLiteral("M")[0..1];
    var rect = RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = DrawTextW(dc, probe.ptr, @intCast(probe.len), &rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
    return .{ .w = if (w.len > 0) rect.right else 0, .h = rect.bottom };
}

/// 캡처 창의 상태 칸과 primary 버튼을 한 결과로 맞춘다. 반환 = primary 를 누를 수 있는가.
fn setPromptStatus(result: dialog.HotkeyValidation) bool {
    const controls = promptControls();
    const available = hotkey_status.accepts(result);
    if (controls.create != null) _ = EnableWindow(controls.create, if (available) 1 else 0);
    // 글자를 바꾸기 전에 정한다 — 글자가 바뀌면 `WM_CTLCOLORSTATIC` 이 이 값을 읽는다.
    prompt_status_tone = hotkey_status.tone(result);
    var status_buf: [256]u8 = undefined;
    const status = dialog.hotkeyValidationMessage(&status_buf, result);
    prompt_status_len = @min(status.len, prompt_status_buf.len);
    @memcpy(prompt_status_buf[0..prompt_status_len], status[0..prompt_status_len]);
    // 글자도 컨트롤에 넣어 둔다 — 그리기는 위 버퍼로 하지만, 화면 읽기 프로그램 · 검사 도구가 읽는다.
    var wide_buf: [512]WCHAR = undefined;
    const len = std.unicode.utf8ToUtf16Le(&wide_buf, status) catch return available;
    wide_buf[len] = 0;
    if (controls.status != null) {
        _ = SetWindowTextW(controls.status, @ptrCast(wide_buf[0..len :0]));
        _ = InvalidateRect(controls.status, null, 1);
    }
    return available;
}

/// 캡처 창의 primary (버튼 · Enter). true = 창을 닫고 글자를 돌려준다 (새 인스턴스). 키 이름
/// 도구 (#869) 는 그 자리에서 복사하고 창을 연 채로 둔다 — false 다.
fn promptAccept() bool {
    // 잡힌 키가 없으면 아무 일도 하지 않는다 — 상태 칸의 안내 ("쓸 수 없는 키") 를 지우지 않는다.
    // 칸에 쓸 수 없는 키의 이름이 떠 있을 때도 같다 — 그 글자는 config 이름이 아니다.
    var probe_buf: [256]u8 = undefined;
    if (prompt_capture_kind != .name or promptText(&probe_buf) == null) return false;
    if (!updatePromptValidation()) return false;
    const validator = prompt_validator orelse return true;
    var text_buf: [256]u8 = undefined;
    const text = promptText(&text_buf) orelse return true;
    if (!validator.acceptInPlace(text)) return true;
    _ = setPromptStatus(.copied);
    return false;
}

/// #869 — 떠 있는 캡처 창의 쓰임새 (새 인스턴스 · 키 이름 도구). 받는 키 · 상태 문구 후보 ·
/// 버튼 글자가 이것을 따른다.
fn promptPurpose() hotkey_status.Purpose {
    return if (prompt_validator) |validator| validator.purpose else .new_instance;
}

fn isModifierVkey(vkey: usize) bool {
    return vkey == VK_SHIFT or vkey == VK_CONTROL or vkey == VK_MENU or vkey == VK_LWIN or vkey == VK_RWIN;
}

/// 지금 누르고 있는 수식키 (`config.CAPTURE_MOD_*`).
fn heldModifiers() u32 {
    var modifiers: u32 = 0;
    if (GetKeyState(VK_MENU) < 0) modifiers |= config.CAPTURE_MOD_ALT;
    if (GetKeyState(VK_CONTROL) < 0) modifiers |= config.CAPTURE_MOD_CTRL;
    if (GetKeyState(VK_SHIFT) < 0) modifiers |= config.CAPTURE_MOD_SHIFT;
    if (GetKeyState(VK_LWIN) < 0 or GetKeyState(VK_RWIN) < 0) modifiers |= config.CAPTURE_MOD_PRIMARY;
    return modifiers;
}

/// #869 — 수식키를 누르거나 뗐다. 키 이름 도구는 누른 순간 칸에 수식키를 보인다. 규칙은
/// `hotkey_status.onModifiers` 가 정한다. 새 인스턴스 창은 예전대로 반응하지 않는다.
fn promptModifiersChanged() void {
    if (promptPurpose() != .identify) return;
    const capture = promptControls().capture;
    const now = heldModifiers();
    const old = prompt_modifiers;
    prompt_modifiers = now;
    switch (hotkey_status.onModifiers(prompt_capture_kind, old, now)) {
        .keep => {},
        .show => {
            var buf: [32]u8 = undefined;
            const text = config.modifiersText(&buf, now);
            var wide: [64]WCHAR = undefined;
            const len = std.unicode.utf8ToUtf16Le(&wide, text) catch return;
            wide[len] = 0;
            prompt_capture_kind = .modifiers;
            _ = SetWindowTextW(capture, @ptrCast(wide[0..len :0]));
            _ = setPromptStatus(.modifiers_held);
        },
        .clear => {
            const controls = promptControls();
            prompt_capture_kind = .empty;
            _ = SetWindowTextW(capture, std.unicode.utf8ToUtf16LeStringLiteral(""));
            if (controls.create != null) _ = EnableWindow(controls.create, 0);
            clearPromptStatusText(controls.status);
        },
    }
}

/// `lparam` 은 키 메시지의 것이다 — bit 16~23 이 scan code, bit 24 가 `0xE0` prefix 다.
fn handlePromptKey(vkey: usize, lparam: LPARAM) bool {
    const capture = promptControls().capture;
    const modifiers = heldModifiers();
    // #869 — Enter · Esc · Backspace 는 창을 조작한다. 키 이름 도구는 수식키 없이 누를 때만 그렇고,
    // 수식키와 함께면 아래에서 이름으로 잡는다 (`hotkey_status.isControlKey`).
    if (hotkey_status.isControlKey(promptPurpose(), modifiers)) {
        if (vkey == VK_ESCAPE) {
            prompt_ok = false;
            prompt_done = true;
            return true;
        }
        if (vkey == VK_RETURN) {
            if (promptAccept()) {
                prompt_ok = true;
                prompt_done = true;
            }
            return true;
        }
        if (vkey == VK_BACK) {
            prompt_capture_kind = .empty;
            _ = SetWindowTextW(capture, std.unicode.utf8ToUtf16LeStringLiteral(""));
            _ = updatePromptValidation();
            return true;
        }
    }
    if (isModifierVkey(vkey)) {
        // #869 — 키 이름 도구는 누른 순간 칸에 수식키를 보인다.
        promptModifiersChanged();
        return true;
    }

    var text_buf: [64]u8 = undefined;
    // #869 — 라벨 이름이 없는 키는 그 자리 (scan code) 로 이름을 낸다.
    const bits: usize = @bitCast(lparam);
    const position = physical_key.fromScanCode(@intCast((bits >> 16) & 0xff), ((bits >> 24) & 1) != 0);
    const captured = switch (config.captureKey(&text_buf, @intCast(vkey), modifiers, position, promptPurpose())) {
        .name => |text| text,
        // 수식키는 위에서 걸렀다 — 여기로 오지 않는다.
        .ignore, .modifier => return true,
        .unsupported => {
            // 무슨 키였는지는 보여 준다 — 칸이 비면 눌린 것인지조차 알 수 없다. 이름은 Windows 가
            // 준다 (`GetKeyNameTextW` — 자판 배열의 키 이름). config 에 적는 이름이 아니라서
            // 고를 수 없게 표시해 둔다 (`promptAccept`).
            //
            // 유명한 키는 우리 표의 이름을 먼저 쓴다 (`Hangul` · `VolumeMute`). Windows 는 그런 키에
            // 이름을 안 주거나 자판 언어로 준다. 표에 없으면 Windows 의 이름, 그것도 없으면 키 코드다.
            var name_w: [64:0]WCHAR = undefined;
            // 자판의 언어 — HKL 의 아래 word 가 LANGID 이고 그 아래 10 비트가 주 언어다 (일본어 0x11).
            const japanese = (@intFromPtr(GetKeyboardLayout(0)) & 0x3ff) == 0x11;
            var name_buf: [192]u8 = undefined;
            const label: ?[]const u8 = config.windowsUnnamedKeyLabel(@intCast(vkey), japanese);
            const n = if (label == null) GetKeyNameTextW(@intCast(bits & 0xffffffff), &name_w, name_w.len) else 0;
            const os_name: ?[]const u8 = if (n > 0) blk: {
                const len = std.unicode.utf16LeToUtf8(&name_buf, name_w[0..@intCast(n)]) catch break :blk null;
                break :blk name_buf[0..len];
            } else null;
            const key_name = label orelse os_name orelse (std.mem.print(&name_buf, messages.key_tool_unnamed_key_format, .{vkey}) catch "");
            // 누르고 있는 수식키를 앞에 붙인다 (`ctrl+VolumeMute`) — 빼면 조합이 안 먹는 것으로 읽힌다.
            var shown_buf: [256]u8 = undefined;
            const shown = config.unusableKeyText(&shown_buf, modifiers, key_name);
            var wide: [256]WCHAR = undefined;
            const len = std.unicode.utf8ToUtf16Le(&wide, shown) catch 0;
            wide[len] = 0;
            _ = SetWindowTextW(capture, @ptrCast(wide[0..len :0]));
            prompt_capture_kind = .unusable;
            _ = setPromptStatus(.unsupported_key);
            return true;
        },
    };
    var wide_buf: [128]WCHAR = undefined;
    const len = std.unicode.utf8ToUtf16Le(&wide_buf, captured) catch return true;
    wide_buf[len] = 0;
    prompt_capture_kind = .name;
    _ = SetWindowTextW(capture, @ptrCast(wide_buf[0..len :0]));
    _ = updatePromptValidation();
    return true;
}

fn ensurePromptClass(hinstance: HINSTANCE) bool {
    if (prompt_class_registered) return true;
    const class_icon = LoadIconW(hinstance, tildaz_icon_resource);
    const wc = WNDCLASSEXW{ .cbSize = @sizeOf(WNDCLASSEXW), .style = 0, .lpfnWndProc = promptWndProc, .cbClsExtra = 0, .cbWndExtra = 0, .hInstance = hinstance, .hIcon = class_icon, .hCursor = LoadCursorW(null, IDC_ARROW), .hbrBackground = dialogBackgroundBrush(), .lpszMenuName = null, .lpszClassName = prompt_class_name, .hIconSm = class_icon };
    if (RegisterClassExW(&wc) == 0) return false;
    prompt_class_registered = true;
    return true;
}

const PromptLayout = struct {
    win_x: c_int,
    win_y: c_int,
    win_w: c_int,
    win_h: c_int,
    client_w: c_int,
    client_h: c_int,
    icon: ControlRect,
    title: ControlRect,
    separator: ControlRect,
    message: ControlRect,
    capture: ControlRect,
    status: ControlRect,
    cancel: ControlRect,
    create: ControlRect,
    message_overflow: bool,
};

/// #540 — 핫키 캡처 다이얼로그의 배치 전체. `scrollLayout` 과 같은 규약이다:
/// GDI 를 부르지 않고, wrap 높이만 `wrap` 으로 되묻는다.
///
/// #795 — 폭은 본문 다이얼로그와 같은 공통 규칙 (`dialog_fit.fit`) 이다. 예전에는 Windows 만
/// 늘 기본 폭이었다 (macOS · Linux 는 글을 따라갔다). 메시지는 instance 수로 정해지고 키를
/// 눌러도 바뀌지 않으므로 창이 키마다 흔들리지 않는다. 하한은 prompt 하한과 상태 문구 폭 중
/// 큰 쪽이다 (macOS 와 같다).
fn promptLayout(
    dpi: UINT,
    work: RECT,
    frame: FrameMetrics,
    metrics: TextMetrics,
    wrap: WrapMeasurer,
    /// #721 — 상태 문구 후보 중 가장 큰 높이 (`hotkey_status.fit`). 0 = 못 쟀다.
    status_text_h: c_int,
    /// #795 — 제목과 메시지 (EDIT inset 포함) 의 자연 폭 중 큰 쪽. 0 = 못 쟀다.
    natural_w: c_int,
    /// #721 · #795 — 상태 문구 칸의 폭 (`hotkey_status.fit` 의 width). 0 = 못 쟀다.
    status_w: c_int,
    /// #795 — 메시지 `EDIT` 의 세로 스크롤바 폭 (`scrollLayout` 과 같다).
    scrollbar_w: c_int,
) PromptLayout {
    const widths = dialogWidths(dpi, work, frame);
    const margin = widths.margin;
    const gap = scaled(16, dpi);

    // client 좌표로 각 컨트롤 위치를 위→아래로 누적.
    const capture_h = scaled(40, dpi); // 캡처된 키 표시 (큰 폰트)
    // #721 — 에러 상태 텍스트. 후보 중 가장 긴 것까지 들어가게 미리 잡는다 — 키를 누를
    // 때마다 창이 바뀌지 않게. 한 줄짜리는 예전 높이를 그대로 둔다.
    const status_h = @max(scaled(28, dpi), status_text_h);
    const buttons = dialogButtonSizes(metrics, dpi);
    const button_h = buttons.h;
    const icon_y = scaled(20, dpi);
    const header = dialogHeaderGeometry(icon_y, metrics.title_h, metrics.body_line_h, dpi);
    const msg_y = header.body_y;
    const bottom = scaled(20, dpi);
    const max_client_h = dialogMaxClientHeight(dpi, work, frame);
    const fixed_after_message = gap + capture_h + scaled(4, dpi) + status_h + gap + button_h + bottom;
    // #795 — 본문 다이얼로그 · 다른 OS 와 같은 높이 상한 (화면에 남은 높이와 화면 절반 중 작은 쪽).
    const max_message_h = @min(
        @max(1, max_client_h - msg_y - fixed_after_message),
        ui_metrics.dialogBodyMaxHeightPx(work.bottom - work.top),
    );

    const measurer = struct {
        natural: c_int,
        wrap: WrapMeasurer,
        dpi: UINT,

        pub fn naturalWidth(self: @This()) c_int {
            return self.natural;
        }

        pub fn wrappedHeight(self: @This(), w: c_int) c_int {
            const measured = self.wrap.height(w);
            return if (measured > 0) measured else scaled(48, self.dpi);
        }
    }{ .natural = natural_w, .wrap = wrap, .dpi = dpi };
    const fitted = dialog_fit.fit(c_int, measurer, .{
        .min_w = @max(scaled(@intCast(ui_metrics.DIALOG_PROMPT_MIN_WIDTH_PT), dpi), status_w),
        .preferred_w = widths.preferred_content_w,
        .max_w = widths.max_content_w,
        .body_max_h = max_message_h,
        .scrollbar_w = scrollbar_w,
    });
    const content_w = fitted.width;
    const message_overflow = fitted.scroll;
    const msg_h = fitted.visible_height;
    const capture_y = msg_y + msg_h + gap;
    const status_y = capture_y + capture_h + scaled(4, dpi);
    const button_y = status_y + status_h + gap;
    const client_h = button_y + button_h + bottom;
    const client_w = margin + content_w + margin;
    // #884 — 두 버튼을 가운데에 둔다 (`scrollLayout` 과 같다).
    const pair_w = buttons.secondary_w + dialog_button_gap_px(dpi) + buttons.accept_w;
    const cancel_x = @divTrunc(client_w - pair_w, 2);
    const create_x = cancel_x + buttons.secondary_w + dialog_button_gap_px(dpi);
    const win_w = client_w + frame.w;
    const win_h = client_h + frame.h;
    const icon_size = dialogIconSize(dpi);

    return .{
        .win_x = work.left + @divTrunc((work.right - work.left) - win_w, 2),
        .win_y = work.top + @divTrunc((work.bottom - work.top) - win_h, 2),
        .win_w = win_w,
        .win_h = win_h,
        .client_w = client_w,
        .client_h = client_h,
        // #805 — 아이콘은 제목 · 본문과 같은 왼쪽 선 (macOS NSAlert 와 같은 자리).
        .icon = .{ .x = margin, .y = icon_y, .w = icon_size, .h = icon_size },
        .title = .{ .x = margin, .y = header.title_y, .w = content_w, .h = header.title_h },
        .separator = .{ .x = margin, .y = header.separator_y, .w = content_w, .h = header.separator_h },
        .message = .{ .x = margin, .y = msg_y, .w = content_w, .h = msg_h },
        .capture = .{ .x = margin, .y = capture_y, .w = content_w, .h = capture_h },
        // #721 — 상태 칸은 본문 기본 폭을 넘지 않는다 (본문이 넘쳐 창이 더 넓어진 경우).
        // 높이를 그 폭에서 쟀으므로 줄바꿈도 같은 폭이어야 한다.
        .status = .{
            .x = margin + @divTrunc(content_w - @min(content_w, widths.preferred_content_w), 2),
            .y = status_y,
            .w = @min(content_w, widths.preferred_content_w),
            .h = status_h,
        },
        .cancel = .{ .x = cancel_x, .y = button_y, .w = buttons.secondary_w, .h = button_h },
        .create = .{ .x = create_x, .y = button_y, .w = buttons.accept_w, .h = button_h },
        .message_overflow = message_overflow,
    };
}

/// 캡처 창의 두 버튼 글자. 만드는 쪽과 폭을 재는 쪽이 같은 것을 본다.
fn promptSecondaryLabel() [*:0]const WCHAR {
    return switch (promptPurpose()) {
        .new_instance => std.unicode.utf8ToUtf16LeStringLiteral(messages.button_cancel),
        .identify => std.unicode.utf8ToUtf16LeStringLiteral(messages.button_close),
    };
}

fn promptAcceptLabel() [*:0]const WCHAR {
    return switch (promptPurpose()) {
        .new_instance => std.unicode.utf8ToUtf16LeStringLiteral(messages.button_create),
        .identify => std.unicode.utf8ToUtf16LeStringLiteral(messages.button_copy),
    };
}

fn measurePromptLayout(
    hinstance: HINSTANCE,
    dpi: UINT,
    work: RECT,
    title_w: [:0]const WCHAR,
    message_w: [:0]const WCHAR,
    fonts: PromptFonts,
) ?PromptLayout {
    const edit_inset = dialogEditHorizontalInset(hinstance, prompt_class_name, fonts.body, dpi, work) orelse return null;
    const frame = dialogFrameMetrics(dpi);
    const widths = dialogWidths(dpi, work, frame);

    var metrics = TextMetrics{ .title_h = scaled(24, dpi), .body_line_h = scaled(20, dpi) };
    var wrap_ctx = DcWrapMeasurer{ .dc = null, .text = message_w, .inset = edit_inset };
    var status_text_h: c_int = 0;
    var status_w: c_int = 0;
    var natural_w: c_int = 0;

    const dc = GetDC(null);
    var previous: ?*anyopaque = null;
    if (dc != null) {
        metrics.accept_w = dialogButtonWidth(dc, fonts.button, promptAcceptLabel(), dpi);
        metrics.secondary_w = dialogButtonWidth(dc, fonts.button, promptSecondaryLabel(), dpi);
        previous = if (fonts.title != null)
            SelectObject(dc, fonts.title)
        else if (fonts.body != null)
            SelectObject(dc, fonts.body)
        else
            null;
        var title_rect = RECT{ .left = 0, .top = 0, .right = widths.preferred_content_w, .bottom = 0 };
        _ = DrawTextW(dc, title_w.ptr, @intCast(title_w.len), &title_rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        if (title_rect.bottom > 0) metrics.title_h = @intCast(title_rect.bottom);
        const title_natural_w = @max(0, title_rect.right - title_rect.left);
        if (fonts.body != null) _ = SelectObject(dc, fonts.body);
        var body_line_rect = RECT{ .left = 0, .top = 0, .right = widths.preferred_content_w, .bottom = 0 };
        const body_line_sample = std.unicode.utf8ToUtf16LeStringLiteral("Ag");
        _ = DrawTextW(dc, body_line_sample, 2, &body_line_rect, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        if (body_line_rect.bottom > 0) metrics.body_line_h = @intCast(body_line_rect.bottom);
        wrap_ctx.dc = dc;
        // 상태 칸도 본문 글꼴이다 (`setPromptFonts`). 세 OS 공통 규칙으로 자리를 정한다.
        const status_fit = hotkey_status.fit(c_int, DcStatusMeasurer{ .dc = dc }, widths.preferred_content_w, promptPurpose());
        status_text_h = status_fit.height;
        status_w = status_fit.width;
        natural_w = @max(title_natural_w, longestExplicitLineWidth(dc, message_w) + edit_inset);
    }

    const layout = promptLayout(dpi, work, frame, metrics, wrap_ctx.measurer(), status_text_h, natural_w, status_w, editScrollbarWidth(dpi));

    if (dc != null) {
        if (previous != null) _ = SelectObject(dc, previous);
        _ = ReleaseDC(null, dc);
    }
    return layout;
}

fn applyPromptLayout(hwnd: HWND, controls: PromptControls, layout: PromptLayout) void {
    _ = SetWindowPos(
        hwnd,
        null,
        layout.win_x,
        layout.win_y,
        layout.win_w,
        layout.win_h,
        SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
    );
    moveControl(controls.icon, layout.icon, 0);
    moveControl(controls.title, layout.title, 0);
    moveControl(controls.separator, layout.separator, 0);
    const message_style_changed = setDialogBodyOverflow(controls.message, layout.message_overflow);
    moveControl(controls.message, layout.message, if (message_style_changed) SWP_FRAMECHANGED else 0);
    moveControl(controls.capture, layout.capture, 0);
    moveControl(controls.status, layout.status, 0);
    moveControl(controls.cancel, layout.cancel, 0);
    moveControl(controls.create, layout.create, 0);
}

/// `relayoutScrollForDpi` 와 같다. **캡처한 조합과 상태 문구는 그대로 남는다** —
/// 자식을 파괴하지 않고 옮기기 때문이다. 배율을 바꿨다고 입력하던 것이 날아가면 안 된다.
fn relayoutPromptForDpi(ctx: *PromptContext, new_dpi: UINT, suggested: RECT) void {
    _ = SetWindowPos(
        ctx.hwnd,
        null,
        suggested.left,
        suggested.top,
        suggested.right - suggested.left,
        suggested.bottom - suggested.top,
        SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
    );

    const fonts = createPromptFonts(new_dpi);
    if (!promptFontsComplete(fonts)) {
        destroyPromptFonts(fonts);
        return;
    }
    const icon = loadDialogIcon(ctx.hinstance, new_dpi) orelse {
        destroyPromptFonts(fonts);
        return;
    };

    const work = dialogWorkArea(ctx.hwnd);
    const layout = measurePromptLayout(
        ctx.hinstance,
        new_dpi,
        work,
        ctx.title_text,
        ctx.message_text,
        fonts,
    ) orelse {
        _ = DestroyIcon(icon);
        destroyPromptFonts(fonts);
        return;
    };

    const old_fonts = ctx.fonts;
    const old_icon = ctx.icon;
    ctx.fonts = fonts;
    ctx.icon = icon;
    ctx.dpi = new_dpi;
    setPromptFonts(ctx.controls, fonts);
    setDialogIconImage(ctx.controls.icon, icon);
    applyPromptLayout(ctx.hwnd, ctx.controls, layout);
    _ = InvalidateRect(ctx.hwnd, null, 1);
    destroyPromptFonts(old_fonts);
    if (old_icon != null) _ = DestroyIcon(old_icon);
}

pub fn promptHotkey(rt: Runtime, allocator: std.mem.Allocator, title: []const u8, message: []const u8, validator: dialog.HotkeyValidator) ?[]u8 {
    const hinstance = GetModuleHandleW(null);
    if (!ensurePromptClass(hinstance)) return null;
    // #821 — 본체 할당자 (`Runtime.gpa`). 예전에는 `page_allocator` 를 직접 썼다 —
    // 할당마다 OS 페이지를 받고, 개발 빌드의 누수 검사 밖이었다.
    const temp_allocator = rt.gpa;
    const title_w = std.unicode.utf8ToUtf16LeAllocZ(temp_allocator, title) catch return null;
    defer temp_allocator.free(title_w);
    const message_w = dialogEditTextAlloc(temp_allocator, message) catch return null;
    defer temp_allocator.free(message_w);

    const owner = dialogOwner();
    const window_dpi = if (owner != null) GetDpiForWindow(owner) else 0;
    const dpi = if (window_dpi != 0) window_dpi else GetDpiForSystem();

    // #540 — `showScrollableText` 와 같은 소유 규칙.
    prompt_ctx = .{
        .hinstance = hinstance,
        .dpi = dpi,
        .title_text = title_w,
        .message_text = message_w,
        .fonts = createPromptFonts(dpi),
    };
    defer {
        if (prompt_ctx) |leftover| {
            destroyPromptFonts(leftover.fonts);
            if (leftover.icon != null) _ = DestroyIcon(leftover.icon);
            if (leftover.separator_brush != null) _ = DeleteObject(leftover.separator_brush);
        }
        prompt_ctx = null;
        prompt_validator = null;
    }
    const ctx = &prompt_ctx.?;
    // #869 — 크기 계산과 버튼 글자가 쓰임새 (`promptPurpose`) 를 보므로 창을 만들기 전에 정한다.
    prompt_validator = validator;
    prompt_capture_kind = .empty;
    prompt_modifiers = 0;

    const work = dialogWorkArea(owner);
    const layout = measurePromptLayout(hinstance, dpi, work, title_w, message_w, ctx.fonts) orelse return null;

    ctx.icon = loadDialogIcon(hinstance, dpi) orelse return null;
    ctx.separator_brush = CreateSolidBrush(dialogSeparatorColor()) orelse return null;

    const hwnd = CreateWindowExW(
        dialog_frame_ex_style,
        prompt_class_name,
        title_w.ptr,
        dialog_frame_style,
        layout.win_x,
        layout.win_y,
        layout.win_w,
        layout.win_h,
        owner,
        null,
        hinstance,
        null,
    ) orelse return null;
    defer _ = DestroyWindow(hwnd);
    applyDialogFrameLook(hwnd);
    ctx.hwnd = hwnd;
    // #870 — 캡처 창에서 입력기를 뗀다. 이 창에는 글자를 넣는 칸이 없고, 읽어야 하는 것은
    // 눌린 키 자체다. 한국어 · 일본어 IME 가 켜진 채면 Windows 가 키 메시지의 가상 키를
    // `VK_PROCESSKEY` 로 바꿔 넘겨서 어느 키인지 알 수 없다. `ImmAssociateContext(hwnd, NULL)`
    // 은 그 창에서 IME 를 쓰지 못하게 한다 (MS 문서: *"If hIMC is NULL, the function removes
    // any association the window has with an input context. Thus IME cannot be used in the
    // window."*). 창이 닫히면 함께 사라지므로 되돌릴 것이 없다. 터미널 창의 입력기는 그대로다.
    _ = ImmAssociateContext(hwnd, null);
    // owner 를 다이얼로그가 닫힐 때까지 비활성으로 둔다 — 이것이 modal 이다 (#567).
    //
    // **`defer` 를 `if` 안에 두면 안 된다.** Zig 의 `defer` 는 함수가 아니라 그
    // 블록이 끝날 때 도는데, 예전 코드는 `if (owner != null) { EnableWindow(0);
    // defer { EnableWindow(1); } }` 라 disable 과 enable 이 연달아 실행됐다. 그래서
    // modal 이 한 번도 안 걸렸다.
    //
    // 되살리는 순서도 정해져 있다 — 이 defer 는 `DestroyWindow` 의 defer 보다 **뒤에**
    // 등록되므로 LIFO 로 **먼저** 돈다. owner 를 살린 뒤에 다이얼로그를 없애야 그 틈에
    // OS 가 남의 앱을 foreground 로 올리지 않는다.
    if (owner != null) _ = EnableWindow(owner, 0);
    defer if (owner != null) {
        _ = EnableWindow(owner, 1);
        _ = SetForegroundWindow(owner);
    };

    ctx.controls.icon = createDialogIconControl(hwnd, hinstance, ctx.icon) orelse return null;
    ctx.controls.title = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        title_w.ptr,
        WS_CHILD | WS_VISIBLE | SS_NOPREFIX,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        hinstance,
        null,
    ) orelse return null;
    ctx.controls.separator = createDialogSeparatorControl(hwnd, hinstance) orelse return null;
    ctx.controls.message = CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        message_w.ptr,
        dialogBodyEditStyle(layout.message_overflow, false),
        0,
        0,
        0,
        0,
        hwnd,
        null,
        hinstance,
        null,
    ) orelse return null;
    ctx.controls.capture = CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), std.unicode.utf8ToUtf16LeStringLiteral(""), WS_CHILD | WS_VISIBLE | SS_CENTER | SS_CENTERIMAGE, 0, 0, 0, 0, hwnd, @ptrFromInt(100), hinstance, null);
    // #721 — `SS_CENTERIMAGE` 를 두지 않는다. 그 스타일은 글자를 한 줄로만 그려서 긴 문구가
    // 잘렸다. 줄바꿈은 `SS_CENTER` 의 기본 동작이다.
    // #919 — 우리가 그린다 (`SS_OWNERDRAW` · `drawPromptStatus`). 접기 · 가운데 맞춤도 그쪽이 한다.
    prompt_status_len = 0; // 앞 창의 글자가 남지 않게.
    ctx.controls.status = CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), std.unicode.utf8ToUtf16LeStringLiteral(""), WS_CHILD | WS_VISIBLE | SS_OWNERDRAW, 0, 0, 0, 0, hwnd, null, hinstance, null);
    ctx.controls.cancel = CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"), promptSecondaryLabel(), WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW, 0, 0, 0, 0, hwnd, @ptrFromInt(IDCANCEL), hinstance, null);
    ctx.controls.create = CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"), promptAcceptLabel(), WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW, 0, 0, 0, 0, hwnd, @ptrFromInt(IDOK), hinstance, null);
    if (ctx.controls.create != null) _ = EnableWindow(ctx.controls.create, 0);
    setPromptFonts(ctx.controls, ctx.fonts);
    applyPromptLayout(hwnd, ctx.controls, layout);

    _ = ShowWindow(hwnd, SW_SHOW);
    _ = SetFocus(hwnd);
    prompt_done = false;
    prompt_ok = false;
    var msg: MSG = undefined;
    while (!prompt_done and GetMessageW(&msg, null, 0, 0) > 0) {
        if ((msg.message == WM_KEYDOWN or msg.message == WM_SYSKEYDOWN) and handlePromptKey(msg.wParam, msg.lParam)) continue;
        // #869 — 수식키를 뗀 것도 본다. 수식키만 보이던 칸을 뗀 만큼 줄인다.
        if ((msg.message == WM_KEYUP or msg.message == WM_SYSKEYUP) and isModifierVkey(msg.wParam)) promptModifiersChanged();
        if (IsDialogMessageW(hwnd, &msg) == 0) {
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
    }
    const capture = ctx.controls.capture;
    if (!prompt_ok or capture == null) return null;
    const len = GetWindowTextLengthW(capture);
    if (len < 0 or len > 255) return null;
    var wide: [256]WCHAR = undefined;
    const copied = GetWindowTextW(capture, &wide, wide.len);
    if (copied < 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, wide[0..@intCast(copied)]) catch null;
}

/// #540 회귀 테스트용 가짜 wrap 측정기. **폭이 좁을수록 높이가 커진다** — 실제
/// 텍스트 wrap 과 같은 방향이라, 폭을 넓혀 다시 재는 분기가 제대로 돈다.
const FakeWrap = struct {
    total_px: i64,

    fn measure(ctx: *anyopaque, content_w: c_int) c_int {
        const self: *FakeWrap = @ptrCast(@alignCast(ctx));
        if (content_w <= 0) return 0;
        return @intCast(@divTrunc(self.total_px, @as(i64, content_w)) + 1);
    }

    fn measurer(self: *FakeWrap) WrapMeasurer {
        return .{ .ctx = self, .height_fn = measure };
    }
};

const test_work = RECT{ .left = 0, .top = 0, .right = 1920, .bottom = 1040 };

fn testFrame(dpi: UINT) FrameMetrics {
    return .{ .w = scaled(16, dpi), .h = scaled(48, dpi) };
}

fn testMetrics(dpi: UINT) TextMetrics {
    return .{ .title_h = scaled(24, dpi), .body_line_h = scaled(20, dpi) };
}

test "#540 본문 다이얼로그 배치는 어느 배율에서도 화면 안에 들어오고 버튼이 client 안이다" {
    // 이 이슈의 증상이 정확히 "OK 버튼이 창 밖으로 나가 마우스로 못 닫는다" 였다.
    // 배치가 dpi 를 인자로 받는 순수 함수라 GDI 없이 그 조건을 직접 검사할 수 있다.
    for ([_]UINT{ 96, 120, 144, 192 }) |dpi| {
        const frame = testFrame(dpi);
        var wrap = FakeWrap{ .total_px = 400_000 };
        const layout = scrollLayout(
            dpi,
            test_work,
            frame,
            testMetrics(dpi),
            scaled(200, dpi),
            scaled(300, dpi),
            scaled(6, dpi),
            wrap.measurer(),
            true,
            scaled(17, dpi),
        );

        // 창이 work area 를 넘지 않는다.
        try std.testing.expect(layout.win_w <= test_work.right - test_work.left);
        try std.testing.expect(layout.win_h <= test_work.bottom - test_work.top);
        try std.testing.expect(layout.win_x >= test_work.left);
        try std.testing.expect(layout.win_y >= test_work.top);

        // 두 버튼이 client 안에 있고 서로 겹치지 않는다.
        try std.testing.expect(layout.ok.x >= 0);
        try std.testing.expect(layout.ok.x + layout.ok.w <= layout.client_w);
        try std.testing.expect(layout.ok.y + layout.ok.h <= layout.client_h);
        try std.testing.expect(layout.cancel.x >= 0);
        try std.testing.expect(layout.cancel.x + layout.cancel.w <= layout.ok.x);
        // #884 — 두 버튼은 가운데다. 왼쪽 · 오른쪽 남는 폭이 같다 (홀수면 1 px 차이).
        const left_gap = layout.cancel.x;
        const right_gap = layout.client_w - (layout.ok.x + layout.ok.w);
        try std.testing.expect(@abs(left_gap - right_gap) <= 1);

        // 세로 순서 — 아이콘 → 제목 → 구분선 → 본문 → 버튼.
        try std.testing.expect(layout.icon.y + layout.icon.h <= layout.title.y);
        try std.testing.expect(layout.title.y + layout.title.h <= layout.separator.y);
        try std.testing.expect(layout.separator.y + layout.separator.h <= layout.body.y);
        try std.testing.expect(layout.body.y + layout.body.h <= layout.ok.y);

        // 창 크기는 client 에 frame 두께를 더한 값이다 — `AdjustWindowRectExForDpi`
        // 를 배치 계산 밖으로 뺀 근거가 이 관계다.
        try std.testing.expectEqual(layout.client_w + frame.w, layout.win_w);
        try std.testing.expectEqual(layout.client_h + frame.h, layout.win_h);
    }
}

test "#540 배율을 올리면 배치가 그만큼 커진다 — 옛 배율에 고정되지 않는다" {
    // 증상의 뿌리는 "창틀만 새 배율, 내용은 만들어진 시점의 배율" 이었다. 같은 입력을
    // 96 / 192 로 넣어 자식 자리가 실제로 두 배 근처로 커지는지 본다.
    var wrap_low = FakeWrap{ .total_px = 400_000 };
    var wrap_high = FakeWrap{ .total_px = 400_000 };
    const low = scrollLayout(96, test_work, testFrame(96), testMetrics(96), 200, 300, 6, wrap_low.measurer(), false, 17);
    const high = scrollLayout(192, test_work, testFrame(192), testMetrics(192), 400, 600, 12, wrap_high.measurer(), false, 34);

    try std.testing.expect(high.icon.w == low.icon.w * 2);
    try std.testing.expect(high.ok.w == low.ok.w * 2);
    try std.testing.expect(high.ok.h == low.ok.h * 2);
    try std.testing.expect(high.title.y > low.title.y);
    try std.testing.expect(high.body.y > low.body.y);
    // 폭은 화면 상한에 걸릴 수 있으므로 "커진다" 까지만 본다.
    try std.testing.expect(high.client_w > low.client_w);
}

test "#540 본문이 넘치면 overflow 로 표시된다 — scrollbar style 을 갈 근거다" {
    const dpi: UINT = 96;
    var short_wrap = FakeWrap{ .total_px = 100_000 };
    const short_layout = scrollLayout(dpi, test_work, testFrame(dpi), testMetrics(dpi), 200, 300, 6, short_wrap.measurer(), false, scaled(17, dpi));
    try std.testing.expect(!short_layout.overflow);

    var long_wrap = FakeWrap{ .total_px = 4_000_000 };
    const long_layout = scrollLayout(dpi, test_work, testFrame(dpi), testMetrics(dpi), 200, 300, 6, long_wrap.measurer(), false, scaled(17, dpi));
    try std.testing.expect(long_layout.overflow);
    // 넘쳐도 창은 화면 안이다 — 본문만 잘리고 버튼은 남는다.
    try std.testing.expect(long_layout.win_h <= test_work.bottom - test_work.top);
    try std.testing.expect(long_layout.ok.y + long_layout.ok.h <= long_layout.client_h);
    // #795 — 스크롤이 생기면 본문 EDIT 이 스크롤바만큼 넓어져 접는 폭이 그대로다. 예전에는
    // 스크롤바가 글 자리를 먹어 가장 긴 줄이 접혔다 (Windows 실측 — 경로 줄이 두 줄로).
    try std.testing.expectEqual(short_layout.body.w + scaled(17, dpi), long_layout.body.w);
}

test "#540 핫키 캡처 다이얼로그도 같은 규칙을 지킨다" {
    for ([_]UINT{ 96, 144, 192 }) |dpi| {
        const frame = testFrame(dpi);
        var wrap = FakeWrap{ .total_px = 200_000 };
        const layout = promptLayout(dpi, test_work, frame, testMetrics(dpi), wrap.measurer(), 0, 0, 0, scaled(17, dpi));

        try std.testing.expect(layout.win_w <= test_work.right - test_work.left);
        try std.testing.expect(layout.win_h <= test_work.bottom - test_work.top);
        try std.testing.expect(layout.win_x >= test_work.left);
        try std.testing.expect(layout.win_y >= test_work.top);

        // 아이콘 → 제목 → 구분선 → 메시지 → 캡처 → 상태 → 버튼.
        try std.testing.expect(layout.icon.y + layout.icon.h <= layout.title.y);
        try std.testing.expect(layout.title.y + layout.title.h <= layout.separator.y);
        try std.testing.expect(layout.separator.y + layout.separator.h <= layout.message.y);
        try std.testing.expect(layout.message.y + layout.message.h <= layout.capture.y);
        try std.testing.expect(layout.capture.y + layout.capture.h <= layout.status.y);
        try std.testing.expect(layout.status.y + layout.status.h <= layout.create.y);

        // Create 는 오른쪽 끝, Cancel 은 그 왼쪽 — 둘 다 client 안이다.
        try std.testing.expectEqual(layout.create.y, layout.cancel.y);
        try std.testing.expect(layout.create.x + layout.create.w <= layout.client_w);
        try std.testing.expect(layout.cancel.x >= 0);
        try std.testing.expect(layout.cancel.x + layout.cancel.w <= layout.create.x);
        // #884 — 두 버튼은 가운데다.
        const left_gap = layout.cancel.x;
        const right_gap = layout.client_w - (layout.create.x + layout.create.w);
        try std.testing.expect(@abs(left_gap - right_gap) <= 1);
        try std.testing.expect(layout.create.y + layout.create.h <= layout.client_h);
    }
}

test "#721 상태 문구가 여러 줄이면 그만큼 자리를 잡고 버튼을 내린다" {
    for ([_]UINT{ 96, 144, 192 }) |dpi| {
        const frame = testFrame(dpi);
        // 메시지는 짧게 둔다 — 두 경우 모두 높이 상한 아래여야 "늘어난 만큼 내려간다" 를 잴 수 있다.
        // (#884 로 버튼이 12pt 커지며 200_000 은 192 dpi 의 큰 쪽이 상한을 넘었다.)
        var wrap = FakeWrap{ .total_px = 120_000 };
        // #795 — prompt 폭은 글을 따라간다. 이 테스트는 상태 칸만 보므로 메시지를 기본 폭 글로 둬서
        // 높이 상한에 걸리지 않게 한다 (못 잰 자연 폭 0 이면 하한 360 에서 접혀 메시지가 길어진다).
        const natural = dialogWidths(dpi, test_work, frame).preferred_content_w;
        const one = promptLayout(dpi, test_work, frame, testMetrics(dpi), wrap.measurer(), 0, natural, 0, scaled(17, dpi));
        const tall_h = scaled(28, dpi) + scaled(40, dpi);
        const tall = promptLayout(dpi, test_work, frame, testMetrics(dpi), wrap.measurer(), tall_h, natural, 0, scaled(17, dpi));

        // 한 줄 (또는 못 잰 경우) 은 예전 높이 그대로다.
        try std.testing.expectEqual(scaled(28, dpi), one.status.h);
        try std.testing.expectEqual(tall_h, tall.status.h);
        // 늘어난 만큼 버튼과 창이 내려간다 — 상태 칸이 버튼과 겹치지 않는다.
        try std.testing.expectEqual(one.create.y + scaled(40, dpi), tall.create.y);
        try std.testing.expectEqual(one.client_h + scaled(40, dpi), tall.client_h);
        try std.testing.expect(tall.status.y + tall.status.h <= tall.create.y);
        // 상태 칸은 본문 기본 폭을 넘지 않는다.
        const widths = dialogWidths(dpi, test_work, frame);
        try std.testing.expect(tall.status.w <= widths.preferred_content_w);
    }
}

test "#540 화면이 작으면 본문을 줄여서라도 버튼을 남긴다" {
    // 150 % 에서 띄운 뒤 100 % 로 내리는 실측 방향이 이 경우다 — work area 는 그대로인데
    // 창이 커야 할 이유가 사라진다. 반대로 작은 화면에서는 본문이 먼저 줄어야 한다.
    const dpi: UINT = 96;
    const small_work = RECT{ .left = 0, .top = 0, .right = 800, .bottom = 480 };
    var wrap = FakeWrap{ .total_px = 2_000_000 };
    const layout = scrollLayout(dpi, small_work, testFrame(dpi), testMetrics(dpi), 200, 300, 6, wrap.measurer(), true, scaled(17, dpi));

    try std.testing.expect(layout.win_w <= small_work.right - small_work.left);
    try std.testing.expect(layout.win_h <= small_work.bottom - small_work.top);
    try std.testing.expect(layout.body.h >= 1);
    try std.testing.expect(layout.overflow);
    try std.testing.expect(layout.ok.y + layout.ok.h <= layout.client_h);
    try std.testing.expect(layout.cancel.x >= 0);
}

test "#884 버튼 색 — 기본은 파랑, 보조는 회색, 못 누르면 옅은 회색" {
    const m = ui_metrics;
    const primary = dialogButtonLook(true, false, false);
    try std.testing.expectEqual(@as(u8, m.DIALOG_BUTTON_COLOR.b), primary.fill.b);
    try std.testing.expectEqual(@as(u8, 0xFF), primary.text.r);
    const secondary = dialogButtonLook(false, false, false);
    try std.testing.expectEqual(@as(u8, m.DIALOG_SECONDARY_BUTTON_COLOR.r), secondary.fill.r);
    // 못 누르는 버튼은 기본 버튼이어도 파랑이 아니고, 눌러도 어두워지지 않는다.
    const disabled = dialogButtonLook(true, true, true);
    try std.testing.expectEqual(@as(u8, m.DIALOG_DISABLED_BUTTON_COLOR.r), disabled.fill.r);
    // 누르는 동안은 어두워진다.
    try std.testing.expect(dialogButtonLook(true, false, true).fill.b < primary.fill.b);
}

test "#884 알약 — 가운데는 다 덮고, 네 귀퉁이는 비우고, 가장자리는 부분값이다" {
    const w: c_int = 150;
    const h: c_int = 66;
    try std.testing.expectEqual(@as(f32, 1.0), pillCoverage(75, 33, w, h, 0));
    try std.testing.expectEqual(@as(f32, 1.0), pillCoverage(75, 0, w, h, 0));
    for ([_][2]c_int{ .{ 0, 0 }, .{ w - 1, 0 }, .{ 0, h - 1 }, .{ w - 1, h - 1 } }) |p| {
        try std.testing.expectEqual(@as(f32, 0.0), pillCoverage(p[0], p[1], w, h, 0));
    }
    // 왼쪽 끝 가운데 줄의 첫 픽셀은 반원의 끝이라 반쯤 덮인다.
    const edge = pillCoverage(0, 33, w, h, 0);
    try std.testing.expect(edge > 0.0 and edge < 1.0);
    // 안으로 줄인 알약은 같은 자리를 덜 덮는다 (포커스 선이 이것으로 그려진다).
    try std.testing.expectEqual(@as(f32, 0.0), pillCoverage(1, 33, w, h, 4));
    // 폭이 높이보다 좁아도 죽지 않는다.
    _ = pillCoverage(3, 3, 10, 40, 0);
}

test "#884 버튼 폭 — 못 잰 값은 가장 좁은 폭으로 가고, 두 버튼은 긴 쪽에 맞춰 같다" {
    for ([_]UINT{ 96, 144 }) |dpi| {
        const min_w = scaled(@intCast(ui_metrics.DIALOG_BUTTON_MIN_WIDTH_PT), dpi);
        const none = dialogButtonSizes(testMetrics(dpi), dpi);
        try std.testing.expectEqual(min_w, none.accept_w);
        try std.testing.expectEqual(min_w, none.secondary_w);
        try std.testing.expectEqual(scaled(@intCast(ui_metrics.DIALOG_BUTTON_HEIGHT_PT), dpi), none.h);
        var metrics = testMetrics(dpi);
        metrics.secondary_w = min_w + 40;
        // 두 버튼은 긴 쪽에 맞춰 같은 폭이다.
        try std.testing.expectEqual(min_w + 40, dialogButtonSizes(metrics, dpi).secondary_w);
        try std.testing.expectEqual(min_w + 40, dialogButtonSizes(metrics, dpi).accept_w);
    }
}
