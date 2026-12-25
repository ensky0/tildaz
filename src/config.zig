// Cross-platform config_N.json schema + parser. Windows + macOS 같은 nested
// schema, default 만 OS-specific (font.family / font.size / shell / hotkey
// 등). `Defaults` struct + `defaultConfigToml(alloc, shell_resolved)` 가 schema
// single source — createDefault 가 그대로 파일에 저장 + parse 시 user config
// 와 비교 (`validateStructure`) 검증의 ground truth.
//
// 새 필드 추가 시 *Defaults + defaultConfigToml 한 곳만* update 하면 required /
// unknown / type 검증 자동 sync. value range 만 별도 hardcoded.

const std = @import("std");
const test_text = @import("test_text.zig");
const toml = @import("toml");
const Runtime = @import("runtime.zig").Runtime;
const builtin = @import("builtin");
const windows = std.os.windows;
const themes = @import("themes.zig");
const app_id = @import("app_id.zig");
const dialog = @import("dialog.zig");
const messages = @import("messages.zig");
const log = @import("log.zig");
const instance_context = @import("instance_context.zig");
// #431 — 기동 시 인스턴스 간 핫키 중복 검사. `instances.zig` 도 이 모듈을 import 하지만
// (`config.Hotkey`), 서로의 *값*에 의존하지 않아 순환 참조가 성립한다.
const instances = @import("instances.zig");
const paths = @import("paths.zig");
const system_open = @import("system_open.zig");
const font_constants = @import("font/constants.zig");
const font_spec = @import("font/spec.zig");
const terminal_size = @import("font/terminal_size.zig");
const physical_key = @import("physical_key.zig");
const hotkey_status = @import("hotkey_status.zig");
const command_menu = @import("command_menu.zig");
const input_policy = @import("input_policy.zig");
const pane_layout = @import("pane_layout.zig");
/// #496 — host 가 key event 의 물리 위치를 넘길 때 쓴다 (`lookupAction` 의 3 번째
/// 인자). config 표면의 타입이므로 여기서 다시 노출한다.
pub const PhysicalCode = physical_key.PhysicalCode;

const WCHAR = u16;

pub const MAX_FONT_FAMILIES = font_constants.MAX_CHAIN;

// Linux 는 이 둘이 아닌 `else` 분기 — 별 술어를 두지 않는다.
const is_windows = builtin.target.os.tag == .windows;
const is_macos = builtin.target.os.tag == .macos;

// --- DockPosition (cross-platform) ---

/// #533 — macOS 의 `Option` 을 Alt(Meta) 로 볼 것인가.
///
/// **macOS 에만 의미가 있다.** 그 platform 에서는 `Option` 이 OS 수준에서 문자를
/// 만들기 때문이다 (ABC 자판 `Option+a` → `å`, French `Option+e` → `ê`). 그래서 한
/// 키 조합이 두 뜻을 갖고, 둘 중 하나만 고를 수 있다 — 문자를 보내거나 `ESC a` 를
/// 보내거나. Linux · Windows 에는 그 갈림이 없다 (`Alt+a` 가 만드는 문자가 없어
/// 언제나 Meta 다).
///
/// **그런데도 세 platform 의 config 에 모두 둔다.** dotfiles 로 같은 파일을 여러 OS
/// 에서 쓰는 사람이 있고, 스키마 검증이 양방향이라 (모르는 키도 빠진 키도 fatal)
/// 한쪽에만 두면 파일이 호환되지 않는다. 이름에 `macos_` 를 박아 두어 다른 두
/// platform 에서 무엇인지 바로 보이게 했다 (Ghostty · kitty 도 같은 이름이다).
pub const MacOptionAsAlt = enum {
    /// Option 은 문자를 만든다 (macOS 표준). 기본값.
    none,
    /// 양쪽 Option 을 Alt 로.
    both,
    /// 왼쪽만 Alt — 오른쪽은 특수문자 입력용으로 남긴다.
    left,
    /// 오른쪽만 Alt.
    right,

    pub fn fromString(s: []const u8) ?MacOptionAsAlt {
        const map = [_]struct { name: []const u8, val: MacOptionAsAlt }{
            .{ .name = "none", .val = .none },
            .{ .name = "both", .val = .both },
            .{ .name = "left", .val = .left },
            .{ .name = "right", .val = .right },
        };
        for (map) |m| {
            if (std.mem.eql(u8, s, m.name)) return m.val;
        }
        return null;
    }
};

pub const DockPosition = enum {
    top,
    bottom,
    left,
    right,

    pub fn fromString(s: []const u8) ?DockPosition {
        const map = [_]struct { name: []const u8, val: DockPosition }{
            .{ .name = "top", .val = .top },
            .{ .name = "bottom", .val = .bottom },
            .{ .name = "left", .val = .left },
            .{ .name = "right", .val = .right },
        };
        for (map) |entry| {
            if (std.mem.eql(u8, s, entry.name)) return entry.val;
        }
        return null;
    }
};

/// #877 — 마지막 탭이 닫힐 때 (셸이 끝남 · 단축키 · `×`) 할 일.
///
/// drop-down 터미널은 hotkey 뒤에 늘 떠 있어야 해서 기본이 `hide` 다 (Yakuake 의 기본과 같다).
/// `quit` 액션과 `-e` 실행은 이 값과 무관하게 끝난다.
pub const OnLastTabClose = enum {
    /// TildaZ 를 끝낸다.
    quit,
    /// 새 셸을 띄우고 창을 숨긴다. 다음 hotkey 에 그 셸이 보인다.
    hide,

    pub fn fromString(s: []const u8) ?OnLastTabClose {
        return std.meta.stringToEnum(OnLastTabClose, s);
    }
};

// --- Hotkey (platform-specific ABI, same string parser interface) ---

/// Windows: `RegisterHotKey` 의 vkey + modifier flags. macOS: CGEventTap 이
/// 받는 `kVK_*` keycode + `kCGEventFlagMask*` modifier mask. 외부 인터페이스는
/// `Hotkey.fromString(s)` 로 동일.
pub const Hotkey = if (is_windows) WindowsHotkey else if (is_macos) MacHotkey else LinuxHotkey;

pub const CAPTURE_MOD_ALT: u32 = 0x1;
pub const CAPTURE_MOD_CTRL: u32 = 0x2;
pub const CAPTURE_MOD_SHIFT: u32 = 0x4;
pub const CAPTURE_MOD_PRIMARY: u32 = 0x8;

// --- 공통 hotkey 토크나이저 (#294 G1) ---
//
// 문법 · alias · 일반 입력 보호 규칙은 세 OS 가 동일해야 한다 (SPEC §7.1
// "모든 platform 동일 문법"). OS 별로 다른 것은 key / modifier 의 *코드 값*
// 뿐이므로, 각 `fromString` 은 이 파서의 결과를 OS 코드로 변환만 한다.

const HotkeyNamedKey = enum {
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    space,
    grave,
    tab,
    escape,
    @"return",
    page_up,
    page_down,
    /// #483 — 방향키. 분할 pane 의 기본 bindings (`ctrl+shift+left` 등) 가 쓴다. 어느
    /// layout 에나 있는 단일 물리 키라 라벨로 적어도 자리가 흔들리지 않는다 (#482).
    arrow_left,
    arrow_right,
    arrow_up,
    arrow_down,
    bracket_left,
    bracket_right,
    /// #682 — `/`. `open_shortcuts` 기본값 (`shift+cmd+/` / `ctrl+shift+/`) 이 쓴다.
    /// `[` 와 같은 대접이다 — Shift 를 적으면 기존 규칙대로 무시프트 값으로도 맞는다
    /// (`lookupAction` 의 `try_unshifted`). `[keys]` 에서만 받는다.
    slash,
    /// #693 — 글자 크기 단축키 (`increase_font_size` 등) 가 쓴다. `/` 와 같은 대접이다 —
    /// 글자 (`=` · `-`) 와 이름 (`equal` · `minus`) 둘 다 받고, `[keys]` 에서만 받고, Shift 를
    /// 적으면 무시프트 값으로도 맞는다. 그래서 US 의 `ctrl+shift+=` (라벨 `+`) 가 `=` 로 맞는다.
    equal,
    minus,
    /// `+` 는 구분자라 글자로 적을 수 없어 이름 (`plus`) 으로만 받는다 (kitty 와 같은 이름).
    /// 독일어처럼 `+` 키가 따로 있는 배열용이다 — US 에서는 `=` 자리의 Shift 값이다.
    plus,
    /// 글자를 내지 않지만 PTY 로 DEL 을 보낸다 — 방향키처럼 modifier 가 필요하다.
    backspace,
    /// #831 — `shift+insert` (붙여넣기) 의 키. 글자를 내지 않지만 PTY 로 `ESC[2~` 를 보내므로
    /// 맨 키는 받지 않고, Shift 하나만 있어도 받는다 (`parseHotkeyString`).
    insert,
    /// #873 — 나머지 기호 다섯. `` ` [ ] / = - `` 는 글자로 적을 수 있는데 이 다섯은 위치 표기
    /// (`[Semicolon]`) 로만 적을 수 있었다. 기존 기호와 같은 라벨 키다 — 자판마다 그 글자의 자리가
    /// 달라서 위치의 별칭으로 둘 수 없다. `[keys]` 전용으로 시작한다.
    semicolon,
    apostrophe,
    comma,
    period,
    backslash,
};

const HotkeyKeyToken = union(enum) {
    named: HotkeyNamedKey,
    /// 소문자 latin letter 또는 digit (ASCII).
    char: u8,
    /// #496 — **물리 위치** (`[KeyW]`). 라벨이 아니므로 layout 을 갈아도 같은 자리다.
    /// 비라틴 layout 에서 글자 단축키를 쓸 수 있는 유일한 방법이다.
    code: PhysicalCode,
};

const ParsedHotkey = struct {
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
    key: HotkeyKeyToken,
};

/// hotkey 문자열이 거부된 **이유**. 원인이 둘인데 메시지가 하나여서 사용자를 막다른
/// 길로 보내고 있었다 (#484): `ctrl+twosuperior` 는 이미 modifier 가 있는데도
/// "Other keys require Ctrl, Alt, Super, or Cmd" 라고 안내했다. 신고자는 modifier 를
/// 더해 보고도 같은 메시지를 받아 실제 원인 (모르는 key 이름) 을 알 수 없었다.
pub const HotkeyFailure = enum {
    /// key 자리의 이름을 못 알아봤다 — 또는 key 토큰이 아예 없다.
    unknown_key,
    /// key 는 유효하지만 modifier 없이 전역 등록할 수 없는 키다 (함수 키만 단독으로 허용 — #895).
    modifier_required,
    /// #496 — macOS 가 이 자리를 **다른 이름으로 보고**한다. `PrintScreen` ·
    /// `ScrollLock` · `Pause` 를 PC 자판에서 누르면 `F13` · `F14` · `F15` 로 온다
    /// (Apple 확장 자판이 그 자리에 F13~F15 를 둔다). 키가 없는 것이 아니므로
    /// 안내가 "쓸 수 없다" 가 아니라 "저 이름을 쓰라" 여야 한다.
    position_aliased_on_macos,
    /// #496 — macOS 에 이 자리가 정말로 없다. `F21`~`F24` (Apple 의 `kVK_*` 가 F20
    /// 에서 멈춘다) 와 JIS 입력 전환 키 (`Convert` · `NonConvert` · `KanaMode`).
    position_absent_on_macos,
};

/// `Hotkey.fromString` 이 왜 null 이었는지. **판정을 재현하지 않고** 같은
/// `parseHotkeyString` 을 쓴다 — 두 곳에 규칙을 두면 갈라진다 (#484 의 원인이
/// writer/matcher 가 갈라진 것이었다).
pub fn hotkeyFailure(s: []const u8) ?HotkeyFailure {
    return switch (parseHotkeyString(s, .global_hotkey)) {
        .ok => null,
        .unknown_key => .unknown_key,
        .modifier_required => .modifier_required,
        .position_aliased_on_macos => .position_aliased_on_macos,
        .position_absent_on_macos => .position_absent_on_macos,
    };
}

const HotkeyParse = union(enum) {
    ok: ParsedHotkey,
    unknown_key,
    modifier_required,
    position_aliased_on_macos,
    position_absent_on_macos,
};

/// 파싱 규칙이 쓰임새에 따라 다르다 (#493). `parseHotkeyString` 참고.
pub const HotkeyScope = enum {
    /// `hotkey` — OS 에 등록하는 전역 핫키. modifier 없는 일반 키를 허용하면 OS
    /// 전체의 타이핑을 가로챈다.
    global_hotkey,
    /// `[keys]` — 앱 내부 단축키. 터미널 focus 중에만 유효하므로 위험 범위가 좁다.
    app_binding,
};

fn parseHotkeyString(s: []const u8, scope: HotkeyScope) HotkeyParse {
    var ctrl = false;
    var shift = false;
    var alt = false;
    var super = false;
    var key: ?HotkeyKeyToken = null;
    var iter = std.mem.tokenizeScalar(u8, s, '+');
    while (iter.next()) |raw| {
        const tok = std.mem.trim(u8, raw, " \t");
        if (eqIc(tok, "ctrl") or eqIc(tok, "control")) {
            ctrl = true;
        } else if (eqIc(tok, "shift")) {
            shift = true;
        } else if (eqIc(tok, "alt") or eqIc(tok, "option") or eqIc(tok, "opt")) {
            alt = true;
        } else if (eqIc(tok, "win") or eqIc(tok, "super") or eqIc(tok, "cmd") or
            eqIc(tok, "meta") or eqIc(tok, "command") or eqIc(tok, "logo"))
        {
            // 모두 같은 키 — Linux Super = Windows Win = Mac Cmd = KDE Meta
            // = Qt Logo. 사용자 친숙한 표기 어떤 것이든 받음.
            super = true;
        } else {
            key = hotkeyKeyFromName(tok) orelse return .unknown_key;
        }
    }
    // key 토큰이 아예 없는 경우 (예: `"ctrl"` 하나만) 도 "모르는 key" 로 묶는다 —
    // 사용자가 받아야 하는 안내가 같다 (받는 key 목록).
    const resolved = key orelse return .unknown_key;
    // #682 — `/` 는 `[keys]` 전용이다. 전역 hotkey 는 데스크톱마다 등록 이름이 따로
    // 필요한데 (`linuxKeysymName` 등) 그 표를 확인하지 않았다. 조용히 미등록으로 두지
    // 않고 모르는 키로 거부한다 (#208).
    // #693 — 글자 크기 키 넷도 같은 이유로 `[keys]` 전용이다.
    if (scope == .global_hotkey and resolved == .named) switch (resolved.named) {
        .slash, .equal, .minus, .plus, .backspace, .insert => return .unknown_key,
        // #873 — 새 기호 다섯도 `[keys]` 전용이다 (데스크톱 등록 이름표를 확인하지 않았다).
        .semicolon, .apostrophe, .comma, .period, .backslash => return .unknown_key,
        else => {},
    };
    // #496 — 이 platform 에서 값이 없는 자리는 거부한다. 조용히 미동작으로 두면
    // 사용자가 config 를 몇 번이고 다시 읽게 된다 (#208 이 막으려던 것).
    if (is_macos and resolved == .code and !physical_key.availableOnThisPlatform(resolved.code)) {
        return if (physical_key.macAlias(resolved.code) != null)
            .position_aliased_on_macos
        else
            .position_absent_on_macos;
    }
    // Bare 문자/숫자/Space/Tab/grave나 Shift-only 조합을 전역 단축키로
    // 등록하면 일상 입력을 OS 전체에서 가로챈다. modifier 없이 안전하게
    // 허용하는 키는 함수 키 F1~F24 뿐이다 (macOS 는 F20 까지 — #895). `f13` 부터는 위치 표기의
    // 낱말 별칭이라 아래 `.code` 갈래로 온다 (#873). 캡처 (`capturedHotkeyText`) 도 이 판정을 그대로 쓴다.
    const is_function_key = switch (resolved) {
        .named => |n| switch (n) {
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => true,
            else => false,
        },
        .char => false,
        // #496 1-c — 위치 표기가 전역 hotkey 에 들어오면서 이 자리가 살아났다.
        // 기준은 라벨과 같다: **글자를 내지 않는 함수 키만** modifier 없이 받는다.
        //
        // `F13`~`F24` 까지 넣는 것은 라벨 집합보다 넓지만 의도한 것이다. 그 자리는
        // 라벨로 적을 방법이 아예 없고 (이름이 없다), 물리 자판에 달린 경우가 드물어
        // **QMK · ZMK 로 다른 키를 그 코드에 매핑해 쓰는** 것이 실제 쓰임이다
        // (`physical_key.zig` 헤더). 그런 사용자에게 modifier 를 요구하면 그 키를
        // 전역 핫키로 쓸 방법이 없어진다. 글자를 내지 않으므로 일상 입력을 훔치지도
        // 않는다 — 이 규칙이 막으려는 것이 그것이다.
        .code => |c| switch (c) {
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => true,
            .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20 => true,
            .f21, .f22, .f23, .f24 => true,
            else => false,
        },
    };
    if (scope == .global_hotkey) {
        if (!(ctrl or alt or super) and !is_function_key) return .modifier_required;
    } else {
        // #493 — `[keys]` (앱 내부 단축키) 는 규칙이 다르다. 전역 핫키의 제약은 *OS
        // 전체의 입력을 가로채는* 것을 막기 위한 것이고, 앱 내부 단축키는 터미널이
        // focus 를 가진 동안만 유효하다. 그래서 위험의 성질이 다르다.
        //
        // 여기서 막아야 하는 것은 **타이핑을 훔치는 것**이다. `shift+t` 를 허용하면
        // 터미널에 `T` 를 칠 수 없다. 반면 `shift+pageup` 은 PageUp 이 글자를 내는
        // 키가 아니라 무해하다 — 그리고 기본 bindings 가 그것을 쓴다.
        //
        // 그래서 판정 기준을 "modifier 유무" 가 아니라 **그 키가 글자를 내는가** 로
        // 둔다. 글자를 내지 않는 키 (F1~F12 · PageUp · PageDown) 는 modifier 없이도
        // 안전하고, 글자를 내는 키는 ctrl / alt / super 중 하나가 필요하다.
        const types_text = switch (resolved) {
            .char => true,
            .named => |n| switch (n) {
                .space, .tab, .@"return" => true,
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => false,
                .page_up, .page_down => false,
                .escape => false,
                // 글자를 내는 키 — modifier 없이 바인딩하면 터미널에 그 글자를 칠 수
                // 없게 된다.
                .grave, .bracket_left, .bracket_right, .slash => true,
                .semicolon, .apostrophe, .comma, .period, .backslash => true,
                // #693 — `=` · `-` · `+` 는 글자를 내고, Backspace 는 PTY 로 DEL 을 보낸다.
                // 넷 다 modifier 없이 바인딩하면 그 키를 터미널에 칠 수 없다.
                .equal, .minus, .plus, .backspace => true,
                // #483 — 방향키는 글자를 내지 않지만 터미널에 escape sequence 를 보낸다 —
                // modifier 없이 바인딩하면 셸 · vim 의 커서 이동을 뺏는다. 아래 위치 규칙의
                // `else => true` 와 같은 취급이다.
                .arrow_left, .arrow_right, .arrow_up, .arrow_down => true,
                // #831 — 아래 `shift_is_enough` 가 따로 본다.
                .insert => true,
            },
            // #496 — 위치도 같은 기준이다. 그 *자리* 가 글자를 내는지로 본다: 어떤
            // layout 에서든 `KeyW` 자리는 글자를 내고 `F5` 자리는 내지 않는다.
            //
            // 방향키 · `Home` · `End` · `Delete` 등은 글자를 내지 않지만 **터미널로
            // escape sequence 를 보낸다.** modifier 없이 바인딩하면 그 키를 TUI 앱에
            // 넘길 방법이 없어지므로 여기서는 "글자를 내는 것" 과 같이 취급한다 —
            // `else => true` 가 그 뜻이다. 예전부터 맨 `PageUp` / `PageDown` /
            // `Escape` 를 허용해 온 것은 유지한다 (그 셋은 라벨 쪽 규칙과 짝이다).
            .code => |c| switch (c) {
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => false,
                .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20 => false,
                .f21, .f22, .f23, .f24 => false,
                .print_screen, .scroll_lock, .pause, .context_menu => false,
                .num_lock, .caps_lock => false,
                .page_up, .page_down, .escape => false,
                else => true,
            },
        };
        // #831 — Insert 는 글자를 내지 않으므로 Shift 하나로도 타이핑을 훔치지 않는다. 그래서
        // 터미널의 오랜 붙여넣기 키 `shift+insert` (IBM CUA · xterm 관례) 를 받는다. 맨 Insert 는
        // 여전히 거부한다 — vim 의 Insert/Replace 전환을 뺏는다.
        const shift_is_enough = switch (resolved) {
            .named => |n| n == .insert,
            .code => |c| c == .insert,
            .char => false,
        };
        if (types_text and !(ctrl or alt or super or (shift and shift_is_enough))) return .modifier_required;
    }
    return .{ .ok = .{ .ctrl = ctrl, .shift = shift, .alt = alt, .super = super, .key = resolved } };
}

/// 키 이름 토큰 → 정규화된 key. 두 표기 모두 받음 (사용자 친화):
///   - 이름: `f1`, `grave` / `backquote`, `space`, `tab`, `escape` / `esc`,
///     `enter` / `return`, `bracketleft` · `bracketright` · `slash` · `equal` · `minus` ·
///     `plus` · `backspace` · `insert`
///   - literal: `` ` `` `[` `]` `/` `=` `-`, ASCII letter (a-z / A-Z), digit (0-9)
///
/// **기호 키는 글자와 이름을 둘 다 받는다** (#693). `+` 만 구분자라 이름으로만 적는다.
///
/// **받는 키는 세 platform 의 키 코드 표가 다 아는 것만이다** (#208). 이전엔 Linux가 ASCII
/// symbol (`~`, `!`, `=`, `-` 등) 모두 받았으나 backend key-name 매핑 부재로 `"F1"` silent
/// fallback이 발생했다. 표에 없는 키를 명시 reject해 잘못된 binding을 조용히 만드는 일을
/// 막는다. 키를 더하려면 세 표와 표시 이름을 함께 채운다 (AGENTS.md `# 새 단축키 기본값
/// 고르기` 의 라벨 키 절). `/` · `=` · `-` · `+` · `backspace` · `insert` 는 `[keys]` 전용이다 — 전역
/// hotkey 로는 데스크톱 등록 이름을 확인하지 않았다 (`parseHotkeyString`).
/// #873 — 위치 표기의 **낱말 별칭**. `home` 은 `[Home]` 과 같은 키로 읽는다.
///
/// 이 키들은 자리와 글자가 같다 — 어느 자판에서나 그 자리가 그 키다. 그래서 라벨 키로 따로
/// 등록하지 않고 위치 표기에 낱말만 붙인다. 세 OS 의 키 값은 `physical_key.zig` 표 하나가 이미
/// 갖고 있어서 여기에 다시 적지 않는다. 규칙도 위치 표기의 것을 그대로 따른다 — 전역 hotkey 에
/// 쓸 수 있고, macOS 에 없는 자리 (`f21`~`f24`) 는 같은 오류로 거부된다.
///
/// 처음에는 `pageup` · 방향키 · `insert` 만 낱말이 있고 `home` · `end` · `delete` 와 `f13` 부터는
/// 위치 표기 (`[Home]` · `[F13]`) 로만 적을 수 있었다 (2026-12-06 사용자 지적: *"pageup pagedown 은
/// 그냥 단어인데 [Home] [End] 같은 건 왜 위치 기반이야?"*). 이름은 kitty · Ghostty 와 같다.
///
/// lock 키 · `printscreen` · `pause` · `menu` 는 나중에 더했다 (2026-12-06 사용자 결정). 이름은 kitty 의
/// 것에서 밑줄을 뺀 것이다 (`CAPS_LOCK` → `capslock` — `page_up` → `pageup` 과 같은 규칙, #760).
/// 화면에 보일 글자는 따로 적지 않는다 — `writeDisplayKeyName` 이 이 이름에서 만든다 (#874).
const position_words = [_]struct { name: []const u8, code: PhysicalCode }{
    .{ .name = "home", .code = .home },
    .{ .name = "end", .code = .end },
    .{ .name = "delete", .code = .delete },
    .{ .name = "f13", .code = .f13 },
    .{ .name = "f14", .code = .f14 },
    .{ .name = "f15", .code = .f15 },
    .{ .name = "f16", .code = .f16 },
    .{ .name = "f17", .code = .f17 },
    .{ .name = "f18", .code = .f18 },
    .{ .name = "f19", .code = .f19 },
    .{ .name = "f20", .code = .f20 },
    .{ .name = "f21", .code = .f21 },
    .{ .name = "f22", .code = .f22 },
    .{ .name = "f23", .code = .f23 },
    .{ .name = "f24", .code = .f24 },
    .{ .name = "capslock", .code = .caps_lock },
    .{ .name = "numlock", .code = .num_lock },
    .{ .name = "scrolllock", .code = .scroll_lock },
    .{ .name = "printscreen", .code = .print_screen },
    .{ .name = "pause", .code = .pause },
    .{ .name = "menu", .code = .context_menu },
};

/// 읽기만 받는 다른 철자. kitty 식 밑줄 이름과 위치 표기의 이름이다. 쓰는 쪽은 `position_words` 의
/// 대표 이름 하나만 쓴다 (#873 A 안).
const position_word_aliases = [_]struct { name: []const u8, code: PhysicalCode }{
    .{ .name = "caps_lock", .code = .caps_lock },
    .{ .name = "num_lock", .code = .num_lock },
    .{ .name = "scroll_lock", .code = .scroll_lock },
    .{ .name = "print_screen", .code = .print_screen },
    .{ .name = "contextmenu", .code = .context_menu },
};

/// #874 — 화면에 보일 키 이름을 **config 이름에서** 만든다. 첫 글자만 대문자로 바꾼다
/// (`home` → `Home` · `f13` → `F13` · `backspace` → `Backspace`). 기호는 그대로다.
///
/// 표에 따로 적는 이름은 두 부류다.
/// - 낱말 둘이 붙은 이름 — 첫 글자만 올리면 `Capslock` · `Scrolllock` 이 되어 읽기 나쁘다.
/// - **짧게 적는 이름** (`Esc` · `PgUp` · `←` · `\` · `+`). 메뉴 폭 (`command_menu.WIDTH_PT`) 이 이
///   짧은 이름에 맞춰져 있다. 낱말로 풀었더니 (`Ctrl+Shift+Left/Right`) 기본 메뉴의 분할 단축키가
///   폭을 넘어 사라졌다 (2026-12-06 실기 · 사용자 결정으로 되돌렸다).
fn writeDisplayKeyName(w: *std.Io.Writer, name: []const u8) !void {
    const special = [_][2][]const u8{
        .{ "capslock", "CapsLock" },     .{ "numlock", "NumLock" },
        .{ "scrolllock", "ScrollLock" }, .{ "printscreen", "PrintScreen" },
        .{ "escape", "Esc" },            .{ "pageup", "PgUp" },
        .{ "pagedown", "PgDn" },
        .{ "left", "←" },
        .{ "right", "→" },
        .{ "up", "↑" },
        .{ "down", "↓" },
        .{ "backslash", "\\" },          .{ "plus", "+" },
    };
    for (special) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return w.writeAll(pair[1]);
    }
    if (name.len == 0) return;
    try w.writeByte(std.ascii.toUpper(name[0]));
    try w.writeAll(name[1..]);
}

/// 그 자리에 낱말 별칭이 있으면 그 항목. config 에 적을 때 · 화면에 보일 때 낱말을 쓴다.
fn positionWord(code: PhysicalCode) ?@TypeOf(position_words[0]) {
    for (position_words) |entry| {
        if (entry.code == code) return entry;
    }
    return null;
}

/// #895 — 키 문자열의 키가 Insert 인가 (`insert` · `[Insert]`). 수식키 토큰은 키 이름으로 풀리지 않아 건너뛴다.
fn keyTextNamesInsert(text: []const u8) bool {
    var iter = std.mem.tokenizeScalar(u8, text, '+');
    while (iter.next()) |raw| {
        const key = hotkeyKeyFromName(std.mem.trim(u8, raw, " \t")) orelse continue;
        switch (key) {
            .named => |n| if (n == .insert) return true,
            .code => |c| if (c == .insert) return true,
            .char => {},
        }
    }
    return false;
}

fn hotkeyKeyFromName(name: []const u8) ?HotkeyKeyToken {
    const map = [_]struct { name: []const u8, key: HotkeyNamedKey }{
        .{ .name = "f1", .key = .f1 },                    .{ .name = "f2", .key = .f2 },
        .{ .name = "f3", .key = .f3 },                    .{ .name = "f4", .key = .f4 },
        .{ .name = "f5", .key = .f5 },                    .{ .name = "f6", .key = .f6 },
        .{ .name = "f7", .key = .f7 },                    .{ .name = "f8", .key = .f8 },
        .{ .name = "f9", .key = .f9 },                    .{ .name = "f10", .key = .f10 },
        .{ .name = "f11", .key = .f11 },                  .{ .name = "f12", .key = .f12 },
        .{ .name = "space", .key = .space },              .{ .name = "grave", .key = .grave },
        .{ .name = "backquote", .key = .grave },          .{ .name = "tab", .key = .tab },
        .{ .name = "escape", .key = .escape },            .{ .name = "esc", .key = .escape },
        .{ .name = "enter", .key = .@"return" },          .{ .name = "return", .key = .@"return" },
        // #493 — `[keys]` 의 기본 bindings 가 쓴다 (`prev_tab` · `next_tab` 의
        // `ctrl+pageup` / `ctrl+pagedown`). 어느 layout 에나 있는 단일 물리 키라
        // layout 종속 문제가 없다 (#482).
        .{ .name = "pageup", .key = .page_up },           .{ .name = "pgup", .key = .page_up },
        .{ .name = "pagedown", .key = .page_down },       .{ .name = "pgdn", .key = .page_down },
        // #693 — XKB 이름. #760 전의 Linux 캡처가 이 이름으로 config 를 썼다 — 그 config 를
        // 읽으려고 계속 받는다. 지금 캡처는 `pageup` 으로 적는다 (`hotkeyConfigText`).
        .{ .name = "page_up", .key = .page_up },          .{ .name = "page_down", .key = .page_down },
        // #483 — 분할 pane 의 기본 bindings 가 쓴다. 이름은 kitty · Windows Terminal 과
        // 같다 (`left`). 위치 표기 `[ArrowLeft]` 도 그대로 된다.
        .{ .name = "left", .key = .arrow_left },          .{ .name = "right", .key = .arrow_right },
        .{ .name = "up", .key = .arrow_up },              .{ .name = "down", .key = .arrow_down },
        // #493 — 기본 bindings 의 `prev_tab` / `next_tab` 이 쓴다. 세 platform 의 키
        // 값이 이미 기존 매처에 있어 추측이 아니다 (아래 각 map 의 주석 참고).
        .{ .name = "bracketleft", .key = .bracket_left }, .{ .name = "bracketright", .key = .bracket_right },
        // #693 — **기호 키는 글자와 이름을 둘 다 받는다** (`` ` `` · `[` · `]` 이 이미 그랬다). 이름은
        // kitty 와 같다 (`kitty/options/definition.py`). `+` 만 구분자라 이름으로만 적는다.
        .{ .name = "slash", .key = .slash },              .{ .name = "equal", .key = .equal },
        // #873 — 나머지 기호. 이름은 kitty 와 같다 (xkb 이름).
        .{ .name = "semicolon", .key = .semicolon },      .{ .name = "apostrophe", .key = .apostrophe },
        .{ .name = "comma", .key = .comma },              .{ .name = "period", .key = .period },
        .{ .name = "backslash", .key = .backslash },      .{ .name = "minus", .key = .minus },
        .{ .name = "plus", .key = .plus },
        // #831 — `insert` 는 `shift+insert` 붙여넣기의 키다. 이름은 kitty · ghostty 와 같다.
                       .{ .name = "backspace", .key = .backspace },
        .{ .name = "insert", .key = .insert },
    };
    for (map) |entry| {
        if (eqIc(name, entry.name)) return .{ .named = entry.key };
    }
    // #873 — 위치 표기의 낱말 별칭 (`home` = `[Home]`).
    for (position_words) |entry| {
        if (eqIc(name, entry.name)) return .{ .code = entry.code };
    }
    for (position_word_aliases) |entry| {
        if (eqIc(name, entry.name)) return .{ .code = entry.code };
    }
    // #496 — 위치 표기 `[KeyW]`. VS Code 와 같은 대괄호이고 안의 이름은 W3C
    // `KeyboardEvent.code` 값이다 (`physical_key.zig`).
    //
    // `[` 와 `]` 는 **라벨로도** 받는 키라 (`prev_tab` 기본값이 `ctrl+shift+[`)
    // 표기가 겹쳐 보인다. 구분은 길이로 명확하다 — 1 자 `[` 는 라벨, `[...]` 는
    // 위치다. VS Code 도 같은 상황을 안고 배포한다 (기본값에 `ctrl+[` 가 있다).
    // 아래 `name.len == 1` 분기보다 **먼저** 봐야 한다.
    if (name.len >= 3 and name[0] == '[' and name[name.len - 1] == ']') {
        const inner = name[1 .. name.len - 1];
        return .{ .code = physical_key.fromName(inner) orelse return null };
    }
    if (name.len == 1) {
        const c = name[0];
        if (c >= 'A' and c <= 'Z') return .{ .char = c + 0x20 }; // 소문자로 정규화
        if (c >= 'a' and c <= 'z') return .{ .char = c };
        if (c >= '0' and c <= '9') return .{ .char = c };
        if (c == '`') return .{ .named = .grave };
        if (c == '[') return .{ .named = .bracket_left };
        if (c == ']') return .{ .named = .bracket_right };
        if (c == '/') return .{ .named = .slash };
        if (c == ';') return .{ .named = .semicolon };
        if (c == '\'') return .{ .named = .apostrophe };
        if (c == ',') return .{ .named = .comma };
        if (c == '.') return .{ .named = .period };
        if (c == '\\') return .{ .named = .backslash };
        if (c == '=') return .{ .named = .equal };
        if (c == '-') return .{ .named = .minus };
    }
    return null;
}

test "#693 — 전역 hotkey 가 받는 키는 Linux 등록 이름 · 확장 JS · 캡처 표에 모두 있다" {
    // 파서가 받는데 표 하나에 없으면 그 데스크톱에서 조용히 `F1` 이 되거나 (GNOME · Cinnamon ·
    // sway) 오류로 끝나거나 (Hyprland · COSMIC) 캡처한 값이 다시 읽히지 않는다 — 방향키가 그랬다.
    const keys = [_][]const u8{
        "f1",     "f12",      "a",    "z",     "0",  "9",    "space", "tab", "escape", "enter",
        "pageup", "pagedown", "left", "right", "up", "down", "grave", "[",   "]",
    };
    const gnome_js = @embedFile("gnome_extension_js");
    const cinnamon_js = @embedFile("cinnamon_extension_js");
    for (keys) |key| {
        var text_buf: [32]u8 = undefined;
        const text = try std.mem.print(&text_buf, "ctrl+{s}", .{key});
        // ① Linux 등록 이름 (sway · Hyprland · COSMIC · GNOME/Cinnamon 의 앱 쪽).
        const linux = LinuxHotkey.fromString(text) orelse return error.TestUnexpectedResult;
        const name = linuxKeysymName(linux.keysym) orelse {
            std.debug.print("linuxKeysymName 에 없음: {s}\n", .{key});
            return error.TestUnexpectedResult;
        };
        // ② GNOME · Cinnamon 확장은 config 문자열을 직접 GTK 이름으로 바꾼다 — 같은 이름을 내야 한다.
        //    한 글자 키와 F 키는 규칙으로 만들므로 이름 문자열이 없다.
        if (name.len > 1 and !(name[0] == 'F' and name.len <= 3)) {
            var quoted_buf: [32]u8 = undefined;
            const quoted = try std.mem.print(&quoted_buf, "key = \"{s}\"", .{name});
            for ([_][]const u8{ gnome_js, cinnamon_js }) |js| {
                if (std.mem.find(u8, js, quoted) == null) {
                    std.debug.print("확장 JS 에 없음: {s}\n", .{quoted});
                    return error.TestUnexpectedResult;
                }
            }
        }
        // ③ 이 OS 의 캡처 — 캡처한 글자가 다시 같은 hotkey 로 읽혀야 한다.
        const native = Hotkey.fromString(text) orelse return error.TestUnexpectedResult;
        const code: u32 = switch (builtin.target.os.tag) {
            .linux => native.keysym,
            .windows => native.vkey,
            .macos => native.keycode,
            else => return,
        };
        var cap_buf: [64]u8 = undefined;
        const captured = capturedHotkeyText(&cap_buf, code, CAPTURE_MOD_CTRL) orelse {
            std.debug.print("캡처 표에 없음: {s}\n", .{key});
            return error.TestUnexpectedResult;
        };
        const reread = Hotkey.fromString(captured) orelse {
            std.debug.print("캡처 값이 다시 안 읽힘: {s} → {s}\n", .{ key, captured });
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.meta.eql(native, reread));
    }
}

/// #760 — hotkey 를 config 에 적는 글자. 세 OS 가 **같은 표 하나**로 적는다.
///
/// - 전부 소문자다. 기호는 글자 그대로 (`` ` `` · `[` · `/`) 이고 `+` 만 `plus` 다 (구분자라서).
/// - 수식키 순서는 ctrl → shift → alt → super 다. 지금 기본 바인딩이 모두 이 순서다.
/// - macOS 는 수식키를 Mac 자판 이름으로 적는다 (`opt` · `cmd`). `cmd` 를 이미 쓰니 Option 도
///   같은 원칙이다 (2026-10-13 · 10-18 사용자 결정). 파서는 `alt` · `opt` · `super` · `cmd` 를
///   같은 키로 읽으므로 어느 OS 에서 적은 config 든 다른 OS 에서 읽힌다.
///
/// 읽기는 예전 별칭 (`Page_Up` · `pgup` · `Command` …) 도 계속 받는다 (`hotkeyKeyFromName`).
/// 화면 표시는 이 함수가 아니라 `bindingDisplay` 다 — 저장용과 표시용은 모양이 다르다.
pub fn hotkeyConfigText(buf: []u8, parsed: ParsedHotkey) ?[]const u8 {
    // #451 — `std.io.fixedBufferStream` 은 0.16 에서 삭제됐다 (릴리즈 노트 *Io: delete
    // GenericReader, AnyReader, FixedBufferStream*). 고정 버퍼 쓰기는 `Io.Writer.fixed`
    // 가 그 자리이고, 쓴 만큼은 `getWritten()` 대신 `buffered()` 로 얻는다.
    var fbs: std.Io.Writer = .fixed(buf);
    const w = &fbs;
    writeModifierPrefix(w, parsed.ctrl, parsed.shift, parsed.alt, parsed.super) catch return null;
    switch (parsed.key) {
        .char => |c| w.writeByte(c) catch return null,
        .named => |n| w.writeAll(configKeyName(n)) catch return null,
        // 위치 표기의 이름은 소문자로 적는다 (`[home]`) — 낱말 이름 · 수식키와 같은 모양이다
        // (2026-12-06 사용자 결정). 표의 이름 (`Home` · `KeyW`) 은 W3C 의 것이라 대문자가 섞여
        // 있는데, 파서는 대소문자를 가리지 않는다 (`physical_key.fromName`).
        // 낱말 별칭이 있는 자리 (`home` · `f13`) 는 낱말로 적는다 (#873). 나머지 위치 표기는 표의
        // 이름 그대로다 (`[NumpadMultiply]`) — 낱말 첫 글자가 대문자라 긴 이름도 읽힌다. 소문자로
        // 붙여 보였더니 (`[numpadmultiply]`) 낱말이 어디서 끊기는지 안 보였다 (2026-12-06 사용자
        // 결정). 외우는 이름이 아니라 도구에서 복사하는 이름이라 읽기 쉬운 쪽을 골랐다.
        .code => |code| if (positionWord(code)) |word| {
            w.writeAll(word.name) catch return null;
        } else {
            w.print("[{s}]", .{physical_key.name(code)}) catch return null;
        },
    }
    return fbs.buffered();
}

/// 수식키를 config 글자로 적는다 (`ctrl+shift+`). 순서와 이름은 `hotkeyConfigText` 의 것이다.
fn writeModifierPrefix(w: *std.Io.Writer, ctrl: bool, shift: bool, alt: bool, super: bool) !void {
    const Part = struct { on: bool, text: []const u8 };
    const parts = [_]Part{
        .{ .on = ctrl, .text = "ctrl+" },
        .{ .on = shift, .text = "shift+" },
        .{ .on = alt, .text = if (is_macos) "opt+" else "alt+" },
        .{ .on = super, .text = if (is_macos) "cmd+" else "super+" },
    };
    for (parts) |part| {
        if (part.on) try w.writeAll(part.text);
    }
}

/// #869 — 누르고 있는 수식키만 적는다 (`ctrl+alt`). 키 이름 도구가 수식키를 누른 순간 칸에
/// 보여 준다. 이름과 순서는 config 글자와 같아서, 키를 하나 더 누르면 그 뒤에 이어진다.
pub fn modifiersText(buf: []u8, modifiers: u32) []const u8 {
    var fbs: std.Io.Writer = .fixed(buf);
    writeModifierPrefix(
        &fbs,
        (modifiers & CAPTURE_MOD_CTRL) != 0,
        (modifiers & CAPTURE_MOD_SHIFT) != 0,
        (modifiers & CAPTURE_MOD_ALT) != 0,
        (modifiers & CAPTURE_MOD_PRIMARY) != 0,
    ) catch return "";
    const text = fbs.buffered();
    // 마지막 `+` 는 뗀다 — 뒤에 올 키가 아직 없다.
    return if (text.len > 0) text[0 .. text.len - 1] else text;
}

test "#869 modifiersText writes the held modifiers the way the config does" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("", modifiersText(&buf, 0));
    try std.testing.expectEqualStrings("ctrl", modifiersText(&buf, CAPTURE_MOD_CTRL));
    try std.testing.expectEqualStrings(if (is_macos) "ctrl+shift+opt+cmd" else "ctrl+shift+alt+super", modifiersText(&buf, CAPTURE_MOD_CTRL | CAPTURE_MOD_SHIFT | CAPTURE_MOD_ALT | CAPTURE_MOD_PRIMARY));
}

/// #869 — 쓸 수 없는 키를 칸에 보일 글자. 누르고 있는 수식키를 앞에 붙인다 (`ctrl+VolumeMute`).
/// 세 OS 의 캡처 창이 이것 하나를 부른다. 처음에는 키 이름만 보였는데, `Ctrl` 을 누른 채 음소거를
/// 누르면 칸의 `ctrl` 이 사라져서 조합이 안 먹는 것으로 읽혔다 (2026-12-06 Windows 실기 · 사용자
/// 지적). config 에 적는 이름이 아닌 것은 그대로다 — 부르는 쪽이 고를 수 없게 표시한다.
pub fn unusableKeyText(buf: []u8, modifiers: u32, key_name: []const u8) []const u8 {
    if (key_name.len == 0) return "";
    var mod_buf: [32]u8 = undefined;
    const mods = modifiersText(&mod_buf, modifiers);
    if (mods.len == 0) return std.mem.print(buf, "{s}", .{key_name}) catch "";
    return std.mem.print(buf, "{s}+{s}", .{ mods, key_name }) catch "";
}

test "#869 unusableKeyText keeps the held modifiers in front of the key name" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("VolumeMute", unusableKeyText(&buf, 0, "VolumeMute"));
    try std.testing.expectEqualStrings("ctrl+VolumeMute", unusableKeyText(&buf, CAPTURE_MOD_CTRL, "VolumeMute"));
    try std.testing.expectEqualStrings("ctrl+shift+key code 168", unusableKeyText(&buf, CAPTURE_MOD_CTRL | CAPTURE_MOD_SHIFT, "key code 168"));
    // 이름을 못 얻은 키는 수식키만 남기지 않는다 — 칸을 비운다.
    try std.testing.expectEqualStrings("", unusableKeyText(&buf, CAPTURE_MOD_CTRL, ""));
}

/// `hotkeyConfigText` 의 키 이름. 이름마다 파서가 받는 대표 이름이다 (`hotkeyKeyFromName`).
fn configKeyName(key: HotkeyNamedKey) []const u8 {
    return switch (key) {
        .f1 => "f1",
        .f2 => "f2",
        .f3 => "f3",
        .f4 => "f4",
        .f5 => "f5",
        .f6 => "f6",
        .f7 => "f7",
        .f8 => "f8",
        .f9 => "f9",
        .f10 => "f10",
        .f11 => "f11",
        .f12 => "f12",
        .space => "space",
        .grave => "`",
        .tab => "tab",
        .escape => "escape",
        .@"return" => "enter",
        .page_up => "pageup",
        .page_down => "pagedown",
        .arrow_left => "left",
        .arrow_right => "right",
        .arrow_up => "up",
        .arrow_down => "down",
        .bracket_left => "[",
        .bracket_right => "]",
        .slash => "/",
        .semicolon => ";",
        .apostrophe => "'",
        .comma => ",",
        .period => ".",
        // 글자로 적으면 TOML 문자열에 붙여 넣을 때 `"ctrl+\"` 가 되어 config 가 깨진다 — `plus` 처럼
        // 낱말로 적는다. 읽기는 글자도 받는다.
        .backslash => "backslash",
        .equal => "=",
        .minus => "-",
        .plus => "plus",
        .backspace => "backspace",
        .insert => "insert",
    };
}

/// 이 OS 의 키 코드 → 공통 토큰 (#760). 라벨 키만 되짚는다 — 위치 표기는 hotkey 의 `code`
/// 필드가 따로 들고 있다. 표를 따로 두지 않고 **파서 쪽 변환 (`Hotkey.fromParsed`) 을 거꾸로**
/// 훑는다. 표가 둘이면 갈라진다 — 예전 캡처 표 셋이 파서와 따로 놀아 OS 마다 글자가 갈렸다.
///
/// Windows 는 `=` 와 `plus` 가 같은 VK 라 앞의 것 (`=`) 이 나온다. 둘 다 `[keys]` 전용이라
/// 캡처 (`capturedHotkeyText`) 에는 영향이 없다.
fn tokenFromNativeKey(native_key: u32) ?HotkeyKeyToken {
    // Linux 는 Shift 와 함께 누른 글자가 대문자 keysym 으로 온다. 파서의 글자는 소문자다.
    const key = if (builtin.target.os.tag == .linux and native_key >= 'A' and native_key <= 'Z') native_key + 0x20 else native_key;
    for (std.enums.values(HotkeyNamedKey)) |named| {
        const token: HotkeyKeyToken = .{ .named = named };
        if (nativeKeyOf(token) == key) return token;
    }
    for ("abcdefghijklmnopqrstuvwxyz0123456789") |c| {
        const token: HotkeyKeyToken = .{ .char = c };
        if (nativeKeyOf(token) == key) return token;
    }
    return null;
}

fn nativeKeyOf(token: HotkeyKeyToken) u32 {
    const hotkey = Hotkey.fromParsed(.{ .ctrl = false, .shift = false, .alt = false, .super = false, .key = token });
    return switch (builtin.target.os.tag) {
        .linux => hotkey.keysym,
        .windows => hotkey.vkey,
        .macos => hotkey.keycode,
        else => 0,
    };
}

/// OS key event 를 config 에 적을 hotkey 글자로 바꾼다. key_code 의 뜻만 platform 별이다:
/// Linux keysym, Windows virtual-key, macOS hardware keyCode. modifier 비트는 위 CAPTURE_MOD_* 로
/// 정규화한다. 글자 모양은 세 OS 공통이다 (`hotkeyConfigText`, #760).
pub fn capturedHotkeyText(buf: []u8, key_code: u32, modifiers: u32) ?[]const u8 {
    const parsed: ParsedHotkey = .{
        .ctrl = (modifiers & CAPTURE_MOD_CTRL) != 0,
        .shift = (modifiers & CAPTURE_MOD_SHIFT) != 0,
        .alt = (modifiers & CAPTURE_MOD_ALT) != 0,
        .super = (modifiers & CAPTURE_MOD_PRIMARY) != 0,
        .key = tokenFromNativeKey(key_code) orelse return null,
    };
    const text = hotkeyConfigText(buf, parsed) orelse return null;
    // 전역 hotkey 로 받을 수 있는지는 파서 한 곳이 정한다 — 적을 글자를 다시 읽혀 본다.
    // 수식키 없는 글자 · Shift 만 · `[keys]` 전용 키 (`/` · `=` …) 가 여기서 걸러진다.
    // 다시 읽은 값이 같은지도 본다. 적은 글자가 다른 키로 읽히면 config 가 사용자가 누른 키를 잃는다.
    return switch (parseHotkeyString(text, .global_hotkey)) {
        .ok => |reread| if (std.meta.eql(reread, parsed)) text else null,
        else => null,
    };
}

/// #869 — 캡처 창이 키 하나를 읽은 결과. 세 OS 의 캡처 창이 이 셋으로만 갈린다.
pub const CapturedKey = union(enum) {
    /// config 에 적을 이름.
    name: []const u8,
    /// 모르는 척한다 — 이 창이 받지 않는 키다.
    ignore,
    /// 수식키만 눌렀다. 키 이름 도구만 낸다. 칸에 보이는 것은 수식키 **상태**가 바뀔 때 따로
    /// 정한다 (`hotkey_status.onModifiers`) — 뗄 때도 알아야 해서 키 누름만으로는 모자란다.
    modifier,
    /// 적을 이름이 없는 키다. 키 이름 도구만 낸다.
    unsupported,
};

/// #869 — config 에 적을 이름이 없는 키 가운데 **실제 키보드에서 눌리는 키**. 키 이름 도구가
/// "쓸 수 없는 키" 를 보여 줄 때 쓴다.
///
/// 이름 글자는 여기 한 곳에만 있다 (`unnamedKeyLabel`). OS 마다 갖는 것은 "자기 키 코드 → 이
/// 뜻" 뿐이다 (`windowsUnnamedKey` · `linuxUnnamedKey` · `macUnnamedKey`). 처음에는 Windows 만 이름 표를 갖고
/// Linux 는 xkb 이름을 그대로 보였는데 (`XF86AudioMute`), 같은 키가 OS 마다 다른 글자로 보였다
/// (2026-12-05 사용자 지시: *"리눅스도 윈도우랑 같은 이름으로 맞추자"*).
///
/// **표는 작게 둔다** (2026-12-06 사용자 결정 — 15 개). 처음에는 Microsoft 의 가상 키 표를 옮겨
/// 서른아홉 개였는데, 대부분 실제 키보드에 없는 키였고 (`Junja` · `Final` · 브라우저 전용 버튼)
/// 일부는 config 의 위치 표기 이름이 이미 있어 이 표로 오지도 않았다 (`[CapsLock]` ·
/// `[PrintScreen]`). 뺀 키는 OS 가 주는 이름으로 보인다. 줄이기 전의 전체 목록은 이슈 #869 에
/// 있다 — 복원할 때 그 표를 쓴다.
pub const UnnamedKey = enum {
    hangul,
    hanja,
    kana,
    kanji,
    volume_mute,
    volume_down,
    volume_up,
    next_track,
    previous_track,
    media_stop,
    play_pause,
    sleep,
    /// 화면 밝기 · 마이크 음소거. Windows 에는 이 키들의 가상 키 코드가 없다 — 키 입력이 아니라
    /// 화면 · 소리 쪽으로 가서 앱에 오지 않는다. 그래서 `windowsUnnamedKey` 에는 없고 Linux 만 낸다.
    brightness_up,
    brightness_down,
    microphone_mute,
};

/// **이름에 띄어쓰기를 두지 않고 낱말마다 첫 글자를 대문자로 붙인다** (2026-12-06 사용자
/// 결정). 위치 표기의 이름 (`[CapsLock]` · `[NumpadMultiply]`) 과 같은 모양이다. 한때 전부
/// 소문자로 했는데 (`microphonemute`) 낱말이 어디서 끊기는지 안 보였다. 읽기만 하는 이름이라
/// 읽기 쉬운 쪽을 골랐다 — config 에 적는 낱말 (`pageup` · `home`) 은 소문자 그대로다.
pub fn unnamedKeyLabel(key: UnnamedKey) []const u8 {
    return switch (key) {
        .hangul => "Hangul",
        .hanja => "Hanja",
        .kana => "Kana",
        .kanji => "Kanji",
        .volume_mute => "VolumeMute",
        .volume_down => "VolumeDown",
        .volume_up => "VolumeUp",
        .next_track => "NextTrack",
        .previous_track => "PreviousTrack",
        .media_stop => "MediaStop",
        .play_pause => "PlayPause",
        .sleep => "Sleep",
        .brightness_up => "BrightnessUp",
        .brightness_down => "BrightnessDown",
        .microphone_mute => "MicrophoneMute",
    };
}

/// Windows 가상 키 코드 → 뜻. 가상 키 코드는 Windows 가 정한 표라 기기가 달라도 같다
/// (https://learn.microsoft.com/en-us/windows/win32/inputdev/virtual-key-codes). 표에 없으면
/// null — 부르는 쪽이 OS 가 주는 이름이나 키 코드로 물러선다.
///
/// `0x15` · `0x19` 는 한국어와 일본어가 같은 값을 쓴다 (`VK_HANGUL` = `VK_KANA`,
/// `VK_HANJA` = `VK_KANJI`). `japanese` 는 지금 자판이 일본어인가다.
pub fn windowsUnnamedKey(vkey: u32, japanese: bool) ?UnnamedKey {
    return switch (vkey) {
        0x15 => if (japanese) .kana else .hangul,
        0x19 => if (japanese) .kanji else .hanja,
        0x5F => .sleep,
        0xAD => .volume_mute,
        0xAE => .volume_down,
        0xAF => .volume_up,
        0xB0 => .next_track,
        0xB1 => .previous_track,
        0xB2 => .media_stop,
        0xB3 => .play_pause,
        else => null,
    };
}

pub fn windowsUnnamedKeyLabel(vkey: u32, japanese: bool) ?[]const u8 {
    return if (windowsUnnamedKey(vkey, japanese)) |key| unnamedKeyLabel(key) else null;
}

/// Linux keysym → 뜻. 값은 `xkbcommon-keysyms.h` 의 것이다 (libxkbcommon 1.x 헤더로 확인 —
/// 2026-12-05). 표에 없으면 null — 부르는 쪽이 xkb 가 주는 이름 (`XF86Calculator`) 으로
/// 물러선다.
pub fn linuxUnnamedKey(keysym: u32) ?UnnamedKey {
    return switch (keysym) {
        0xff31 => .hangul, // Hangul
        0xff34 => .hanja, // Hangul_Hanja
        0xff27 => .kana, // Hiragana_Katakana
        0xff21 => .kanji, // Kanji
        0x1008ff12 => .volume_mute, // XF86AudioMute
        0x1008ff11 => .volume_down, // XF86AudioLowerVolume
        0x1008ff13 => .volume_up, // XF86AudioRaiseVolume
        0x1008ff17 => .next_track, // XF86AudioNext
        0x1008ff16 => .previous_track, // XF86AudioPrev
        0x1008ff15 => .media_stop, // XF86AudioStop
        0x1008ff14 => .play_pause, // XF86AudioPlay
        0x1008ff2f => .sleep, // XF86Sleep
        0x1008ff02 => .brightness_up, // XF86MonBrightnessUp
        0x1008ff03 => .brightness_down, // XF86MonBrightnessDown
        0x1008ffb2 => .microphone_mute, // XF86AudioMicMute
        else => null,
    };
}

pub fn linuxUnnamedKeyLabel(keysym: u32) ?[]const u8 {
    return if (linuxUnnamedKey(keysym)) |key| unnamedKeyLabel(key) else null;
}

/// macOS 키 코드 → 뜻. 값은 SDK 의 `HIToolbox/Events.h` 것이다 (`kVK_VolumeUp` `0x48` ·
/// `kVK_VolumeDown` `0x49` · `kVK_Mute` `0x4A` — 2026-12-06 확인). 표에 없으면 null — 부르는 쪽이
/// 키 코드 (`key code N`) 로 물러선다.
///
/// 셋뿐이다. macOS 에서 위치 이름이 없는 키 코드 가운데 실제 키는 음량 셋과 일본어 숫자 패드의
/// `,` 다 (#869 의 2026-12-06 질문과 답). 한/영 자리는 `[Lang1]` · `[Lang2]` 로 잡히고, 재생 ·
/// 밝기 키는 키 이벤트로 오지 않는다.
pub fn macUnnamedKey(keycode: u16) ?UnnamedKey {
    return switch (keycode) {
        0x48 => .volume_up, // kVK_VolumeUp
        0x49 => .volume_down, // kVK_VolumeDown
        0x4A => .volume_mute, // kVK_Mute
        else => null,
    };
}

pub fn macUnnamedKeyLabel(keycode: u16) ?[]const u8 {
    return if (macUnnamedKey(keycode)) |key| unnamedKeyLabel(key) else null;
}

test "#869 macOS 의 음량 키는 Linux · Windows 와 같은 이름으로 보인다" {
    // (macOS 키 코드, Windows 가상 키, Linux keysym)
    const rows = [_][3]u32{
        .{ 0x48, 0xAF, 0x1008ff13 }, // 소리 크게
        .{ 0x49, 0xAE, 0x1008ff11 }, // 소리 작게
        .{ 0x4A, 0xAD, 0x1008ff12 }, // 음소거
    };
    for (rows) |row| {
        const mac = macUnnamedKeyLabel(@intCast(row[0])).?;
        try std.testing.expectEqualStrings(windowsUnnamedKeyLabel(row[1], false).?, mac);
        try std.testing.expectEqualStrings(linuxUnnamedKeyLabel(row[2]).?, mac);
    }
    // 표에 없는 키 (일본어 숫자 패드의 `,` · 글자 키) 는 null — 키 코드로 보인다.
    try std.testing.expect(macUnnamedKeyLabel(0x5F) == null);
    try std.testing.expect(macUnnamedKeyLabel(0x00) == null);
}

test "windowsUnnamedKeyLabel — 표의 키는 이름, 나머지는 null (#869)" {
    try std.testing.expectEqualStrings("Hangul", windowsUnnamedKeyLabel(0x15, false).?);
    try std.testing.expectEqualStrings("Kana", windowsUnnamedKeyLabel(0x15, true).?);
    try std.testing.expectEqualStrings("Hanja", windowsUnnamedKeyLabel(0x19, false).?);
    try std.testing.expectEqualStrings("Kanji", windowsUnnamedKeyLabel(0x19, true).?);
    try std.testing.expectEqualStrings("VolumeMute", windowsUnnamedKeyLabel(0xAD, false).?);
    try std.testing.expectEqualStrings("PlayPause", windowsUnnamedKeyLabel(0xB3, false).?);
    // 표에서 뺀 키 (브라우저 새로 고침 · Caps Lock) 와 글자 키는 null — 부르는 쪽이 Windows 의
    // 이름이나 키 코드를 보인다.
    try std.testing.expect(windowsUnnamedKeyLabel(0xA8, false) == null);
    try std.testing.expect(windowsUnnamedKeyLabel(0x14, false) == null);
    try std.testing.expect(windowsUnnamedKeyLabel(0xFF, false) == null);
    try std.testing.expect(windowsUnnamedKeyLabel(0x41, false) == null);
}

test "#869 같은 키는 Linux 와 Windows 에서 같은 이름으로 보인다" {
    // (Windows 가상 키, Linux keysym) — 같은 뜻의 키다. Windows 에 번호가 있는 것은 전부 넣었다.
    const pairs = [_][2]u32{
        .{ 0x15, 0xff31 }, // 한/영
        .{ 0x19, 0xff34 }, // 한자
        .{ 0x5F, 0x1008ff2f }, // 절전
        .{ 0xAD, 0x1008ff12 }, // 음소거
        .{ 0xAE, 0x1008ff11 }, // 소리 작게
        .{ 0xAF, 0x1008ff13 }, // 소리 크게
        .{ 0xB0, 0x1008ff17 }, // 다음 곡
        .{ 0xB1, 0x1008ff16 }, // 이전 곡
        .{ 0xB2, 0x1008ff15 }, // 정지
        .{ 0xB3, 0x1008ff14 }, // 재생 · 일시 정지
    };
    for (pairs) |pair| {
        try std.testing.expectEqualStrings(windowsUnnamedKeyLabel(pair[0], false).?, linuxUnnamedKeyLabel(pair[1]).?);
    }
    // 일본어 자판의 두 키는 Windows 가 한국어와 같은 번호를 쓴다.
    try std.testing.expectEqualStrings(windowsUnnamedKeyLabel(0x15, true).?, linuxUnnamedKeyLabel(0xff27).?);
    try std.testing.expectEqualStrings(windowsUnnamedKeyLabel(0x19, true).?, linuxUnnamedKeyLabel(0xff21).?);
    // 밝기 · 마이크 음소거는 Linux 만 낸다.
    try std.testing.expectEqualStrings("BrightnessUp", linuxUnnamedKeyLabel(0x1008ff02).?);
    try std.testing.expectEqualStrings("BrightnessDown", linuxUnnamedKeyLabel(0x1008ff03).?);
    try std.testing.expectEqualStrings("MicrophoneMute", linuxUnnamedKeyLabel(0x1008ffb2).?);
    // 표에 없는 키 (계산기 · 브라우저 뒤로) 는 null — 부르는 쪽이 xkb 이름을 보인다.
    try std.testing.expect(linuxUnnamedKeyLabel(0x1008ff1d) == null);
    try std.testing.expect(linuxUnnamedKeyLabel(0x1008ff26) == null);
    try std.testing.expect(linuxUnnamedKeyLabel('a') == null);
    const keys = std.enums.values(UnnamedKey);
    for (keys, 0..) |a, i| {
        // 띄어쓰기가 없고 대문자로 시작한다.
        try std.testing.expect(std.mem.findScalar(u8, unnamedKeyLabel(a), ' ') == null);
        try std.testing.expect(std.ascii.isUpper(unnamedKeyLabel(a)[0]));
        // 이름이 서로 겹치지 않는다 — 두 키가 같은 글자로 보이면 구별할 수 없다.
        for (keys[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, unnamedKeyLabel(a), unnamedKeyLabel(b)));
    }
}

/// #869 — 캡처 창의 쓰임새에 맞게 키를 읽는다. 세 OS 의 캡처 창이 이것 하나를 부른다.
/// `position` 은 그 키의 자리 (`physical_key.fromEvdev` · `fromScanCode` · `fromMacKeyCode`) 다.
pub fn captureKey(buf: []u8, key_code: u32, modifiers: u32, position: ?physical_key.PhysicalCode, purpose: hotkey_status.Purpose) CapturedKey {
    return switch (purpose) {
        // 새 인스턴스는 전역 hotkey 로 쓸 수 있는 키만 받는다. 나머지는 예전대로 무반응이다.
        .new_instance => if (capturedHotkeyText(buf, key_code, modifiers)) |text| .{ .name = text } else .ignore,
        .identify => identifyKey(buf, key_code, modifiers, position),
    };
}

/// #869 — 키 이름 도구의 캡처. `capturedHotkeyText` 와 달리 전역 hotkey 로 못 쓰는 키도 이름을
/// 낸다. 그 이름을 어디에 쓸 수 있는지는 판정하지 않는다 — 도구는 이름만 알려 준다.
///
/// 이름은 **라벨이 먼저, 없으면 위치**다. 라벨 (`ctrl+shift+t`) 이 읽기 쉽고 기본 config 도 그
/// 모양이다. 라벨 표에 없는 키 (`Home` · `Delete` · 숫자 패드 · 비라틴 자판의 글자) 는 위치
/// 표기 (`[Home]`) 로 낸다 — `hotkey` 와 `[keys]` 가 둘 다 받는 표기다. 자리 표에도 없으면
/// (볼륨 · 밝기 같은 미디어 키) 적을 이름이 없다.
pub fn identifyKey(buf: []u8, key_code: u32, modifiers: u32, position: ?physical_key.PhysicalCode) CapturedKey {
    const token: HotkeyKeyToken = tokenFromNativeKey(key_code) orelse blk: {
        const code = position orelse return .unsupported;
        // 수식키 자리는 표에 있지만 바인딩할 수 없다 (`fromName` 이 거른다).
        if (physical_key.fromName(physical_key.name(code)) == null) {
            // 그 자리가 **지금 수식키로 눌렸을 때만** 조합의 일부다. 자판 설정이 그 자리를 다른
            // 키로 바꿔 쓰면 (한국어 자판의 오른쪽 Alt = 한/영, 오른쪽 Ctrl = 한자) 수식키가
            // 아니고, 적을 이름도 없다.
            return if (nativeKeyIsModifier(key_code)) .modifier else .unsupported;
        }
        if (!physical_key.availableOnThisPlatform(code)) return .unsupported;
        break :blk .{ .code = code };
    };
    const parsed: ParsedHotkey = .{
        .ctrl = (modifiers & CAPTURE_MOD_CTRL) != 0,
        .shift = (modifiers & CAPTURE_MOD_SHIFT) != 0,
        .alt = (modifiers & CAPTURE_MOD_ALT) != 0,
        .super = (modifiers & CAPTURE_MOD_PRIMARY) != 0,
        .key = token,
    };
    return if (hotkeyConfigText(buf, parsed)) |text| .{ .name = text } else .unsupported;
}

/// 이 OS 의 키 코드가 수식키 (Shift · Ctrl · Alt · Super) 인가. 자리가 아니라 **지금 그 키가
/// 내는 값**으로 본다 — 자판 설정이 수식키 자리를 다른 키로 바꿔 쓸 수 있다.
fn nativeKeyIsModifier(native_key: u32) bool {
    return switch (builtin.target.os.tag) {
        // keysym: Shift_L/R · Control_L/R · Meta_L/R · Alt_L/R · Super_L/R · Hyper_L/R, 그리고
        // AltGr (ISO_Level3_Shift). Caps_Lock · Shift_Lock (0xffe5 · 0xffe6) 은 뺀다.
        .linux => switch (native_key) {
            0xffe1...0xffe4, 0xffe7...0xffee, 0xfe03 => true,
            else => false,
        },
        // VK_SHIFT · VK_CONTROL · VK_MENU · VK_LWIN · VK_RWIN 과 좌우를 가른 값 (VK_LSHIFT … VK_RMENU).
        .windows => switch (native_key) {
            0x10, 0x11, 0x12, 0x5B, 0x5C, 0xA0...0xA5 => true,
            else => false,
        },
        // kVK_RightCommand · Command · Shift · Option · Control · RightShift · RightOption ·
        // RightControl · Function. (`kVK_CapsLock` 0x39 는 뺀다.)
        .macos => switch (native_key) {
            0x36, 0x37, 0x38, 0x3A...0x3F => true,
            else => false,
        },
        else => false,
    };
}

test "#869 the key tool names keys the hotkey capture refuses" {
    var buf: [64]u8 = undefined;
    const Case = struct { text: []const u8, hotkey: bool };
    const cases = [_]Case{
        .{ .text = "f1", .hotkey = true },
        .{ .text = "ctrl+shift+t", .hotkey = true },
        // `[keys]` 전용 키 — 전역 hotkey 캡처는 거부하지만 도구는 이름을 낸다.
        .{ .text = "ctrl+shift+=", .hotkey = false },
        .{ .text = "ctrl+/", .hotkey = false },
        .{ .text = "shift+pageup", .hotkey = false },
        // 수식키 없는 글자 · Shift 만 — 단축키로는 못 쓰지만 이름은 있다. 도구는 판정하지 않는다.
        .{ .text = "t", .hotkey = false },
        .{ .text = "shift+t", .hotkey = false },
    };
    for (cases) |case| {
        const parsed = switch (parseHotkeyString(case.text, .app_binding)) {
            .ok => |p| p,
            // 파서가 거부하는 글자는 값을 안 준다 — 손으로 만든다.
            else => ParsedHotkey{ .ctrl = false, .shift = std.mem.startsWith(u8, case.text, "shift+"), .alt = false, .super = false, .key = .{ .char = 't' } },
        };
        var mods: u32 = 0;
        if (parsed.ctrl) mods |= CAPTURE_MOD_CTRL;
        if (parsed.shift) mods |= CAPTURE_MOD_SHIFT;
        if (parsed.alt) mods |= CAPTURE_MOD_ALT;
        if (parsed.super) mods |= CAPTURE_MOD_PRIMARY;
        const got = captureKey(&buf, nativeKeyOf(parsed.key), mods, null, .identify);
        try std.testing.expectEqualStrings(case.text, got.name);
        // 전역 hotkey 캡처는 hotkey 로 쓸 수 있는 키만 낸다 — 두 캡처가 그 점에서만 다르다.
        const for_new_instance = captureKey(&buf, nativeKeyOf(parsed.key), mods, null, .new_instance);
        try std.testing.expectEqual(case.hotkey, for_new_instance == .name);
    }
}

test "#873 낱말 별칭은 위치 표기와 같은 키로 읽히고, 낱말로 다시 적힌다" {
    var buf: [64]u8 = undefined;
    for (position_words) |entry| {
        var word_buf: [32]u8 = undefined;
        var pos_buf: [32]u8 = undefined;
        const word = try std.mem.print(&word_buf, "ctrl+{s}", .{entry.name});
        const pos = try std.mem.print(&pos_buf, "ctrl+[{s}]", .{physical_key.name(entry.code)});
        const from_word = parseHotkeyString(word, .app_binding);
        const from_pos = parseHotkeyString(pos, .app_binding);
        // 규칙도 위치 표기의 것이다 — macOS 에 없는 자리 (`f21`~`f24`) 는 둘 다 같은 오류다.
        try std.testing.expectEqual(std.meta.activeTag(from_pos), std.meta.activeTag(from_word));
        if (from_word != .ok) continue;
        try std.testing.expect(std.meta.eql(from_pos.ok, from_word.ok));
        // 전역 hotkey 도 위치 표기와 같다.
        try std.testing.expectEqual(
            std.meta.activeTag(parseHotkeyString(pos, .global_hotkey)),
            std.meta.activeTag(parseHotkeyString(word, .global_hotkey)),
        );
        // config 에 적을 때 · 화면에 보일 때는 낱말이다.
        try std.testing.expectEqualStrings(word, hotkeyConfigText(&buf, from_word.ok).?);
        // 화면 글자는 config 글자와 대소문자만 다르다 (#874) — 낱말 별칭에는 짧게 적는 이름이 없다.
        var shown_buf: [48]u8 = undefined;
        const shown = bindingDisplay(&shown_buf, from_word.ok, is_macos);
        try std.testing.expect(std.ascii.eqlIgnoreCase(word, shown));
        try std.testing.expect(std.ascii.isUpper(shown[0]));
    }
    // 대문자로 적어도 읽힌다.
    try std.testing.expect(parseHotkeyString("ctrl+Home", .app_binding) == .ok);
    // 맨 키는 예전 규칙 그대로다 — 이동 키는 셸의 것이고 (`[Home]` 과 같다), F 키는 글자를 내지 않는다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("home", .app_binding));
    if (!is_macos or physical_key.availableOnThisPlatform(.f13)) {
        try std.testing.expect(parseHotkeyString("f13", .app_binding) == .ok);
    }
}

test "#873 나머지 기호 다섯은 글자와 낱말 둘 다 받고, 대표 이름으로 다시 적힌다" {
    var buf: [64]u8 = undefined;
    const Case = struct { letter: []const u8, word: []const u8, written: []const u8 };
    const cases = [_]Case{
        .{ .letter = "ctrl+;", .word = "ctrl+semicolon", .written = "ctrl+;" },
        .{ .letter = "ctrl+'", .word = "ctrl+apostrophe", .written = "ctrl+'" },
        .{ .letter = "ctrl+,", .word = "ctrl+comma", .written = "ctrl+," },
        .{ .letter = "ctrl+.", .word = "ctrl+period", .written = "ctrl+." },
        // `\` 만 낱말로 적는다 — 글자로 적으면 TOML 문자열이 깨진다.
        .{ .letter = "ctrl+\\", .word = "ctrl+backslash", .written = "ctrl+backslash" },
    };
    for (cases) |case| {
        const from_letter = parseHotkeyString(case.letter, .app_binding);
        const from_word = parseHotkeyString(case.word, .app_binding);
        try std.testing.expect(from_letter == .ok and from_word == .ok);
        try std.testing.expect(std.meta.eql(from_letter.ok, from_word.ok));
        try std.testing.expectEqualStrings(case.written, hotkeyConfigText(&buf, from_word.ok).?);
        // 글자를 내는 키라 수식키가 필요하다. 전역 hotkey 로는 아직 받지 않는다.
        try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString(case.letter["ctrl+".len..], .app_binding));
        try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString(case.word, .global_hotkey));
        // 키 이름 도구는 그 키를 누르면 대표 이름을 낸다.
        const got = captureKey(&buf, nativeKeyOf(from_word.ok.key), CAPTURE_MOD_CTRL, null, .identify);
        try std.testing.expectEqualStrings(case.written, got.name);
    }
}

test "#869 a key without a label falls back to its position, and a key with neither is unsupported" {
    var buf: [64]u8 = undefined;
    const no_label: u32 = 0xfffffff;
    // 라벨 표에 없는 키 — 자리가 있으면 그 자리로 낸다. 낱말 별칭이 있는 자리는 낱말이고
    // (`home` — #873), 없으면 위치 표기다 (`[Numpad1]`). 둘 다 `[keys]` 가 받는 이름이다.
    const home = captureKey(&buf, no_label, CAPTURE_MOD_CTRL, .home, .identify);
    try std.testing.expectEqualStrings("ctrl+home", home.name);
    try std.testing.expect(parseHotkeyString(home.name, .app_binding) == .ok);
    const numpad = captureKey(&buf, no_label, CAPTURE_MOD_CTRL, .numpad1, .identify);
    try std.testing.expectEqualStrings("ctrl+[Numpad1]", numpad.name);
    // 그 글자는 파서가 그대로 읽는다 — 대소문자를 가리지 않는다.
    try std.testing.expect(parseHotkeyString(numpad.name, .app_binding) == .ok);
    // 수식키만 누른 것은 조합의 일부다 — 키를 하나 더 누르라고 알린다.
    const shift_native: u32 = switch (builtin.target.os.tag) {
        .linux => 0xffe1, // Shift_L
        .windows => 0x10, // VK_SHIFT
        .macos => 0x38, // kVK_Shift
        else => return,
    };
    try std.testing.expect(captureKey(&buf, shift_native, 0, .shift_left, .identify) == .modifier);
    try std.testing.expect(captureKey(&buf, shift_native, 0, .shift_left, .new_instance) == .ignore);
    // 수식키 **자리**여도 지금 수식키가 아니면 조합의 일부가 아니다 — 한국어 자판의 오른쪽 Alt 는
    // 한/영 키다 (`korean:ralt_hangul`). 적을 이름이 없다.
    try std.testing.expect(captureKey(&buf, no_label, 0, .alt_right, .identify) == .unsupported);
    // 라벨도 자리도 없으면 적을 이름이 없다.
    try std.testing.expect(captureKey(&buf, no_label, 0, null, .identify) == .unsupported);
    // 새 인스턴스 창은 그런 키에 예전대로 반응하지 않는다.
    try std.testing.expect(captureKey(&buf, no_label, 0, .home, .new_instance) == .ignore);
}

/// Parsed platform-native hotkey 를 화면에 보일 글자로 되돌린다 (메뉴 · 시작 안내 · 오류 문구).
/// config 가 source of truth 이며 F1 을 별도로 hardcode 하지 않는다. 모양은 `[keys]` 의 메뉴
/// 글자와 같다 (`bindingDisplay` — 글자는 대문자, macOS 는 `Control` `Option` `Shift` `Cmd`).
pub fn hotkeyDisplay(buf: []u8, hotkey: Hotkey) []const u8 {
    const native_key: u32 = switch (builtin.target.os.tag) {
        .linux => hotkey.keysym,
        .windows => hotkey.vkey,
        .macos => hotkey.keycode,
        else => return "?",
    };
    const key: HotkeyKeyToken = if (hotkey.code) |code| .{ .code = code } else tokenFromNativeKey(native_key) orelse return "?";
    const parsed: ParsedHotkey = .{
        .ctrl = (hotkey.modifiers & Hotkey.MOD_CTRL) != 0,
        .shift = (hotkey.modifiers & Hotkey.MOD_SHIFT) != 0,
        .alt = (hotkey.modifiers & Hotkey.MOD_ALT) != 0,
        .super = (hotkey.modifiers & Hotkey.MOD_SUPER) != 0,
        .key = key,
    };
    const text = bindingDisplay(buf, parsed, is_macos);
    return if (text.len == 0) "?" else text;
}

test "configured hotkey display is derived from the parsed native value" {
    var buf: [64]u8 = undefined;
    const parsed = Hotkey.fromString("ctrl+shift+t").?;
    const expected = "Ctrl+Shift+T";
    try std.testing.expectEqualStrings(expected, hotkeyDisplay(&buf, parsed));
    // #760 — 화면 글자는 `[keys]` 메뉴와 같은 모양이다. 예전에는 캡처 글자를 그대로 써서
    // Linux 가 `Ctrl+Page_Up`, macOS 가 `Command+` 로 보였다.
    try std.testing.expectEqualStrings(
        "Ctrl+PgUp",
        hotkeyDisplay(&buf, Hotkey.fromString("ctrl+Page_Up").?),
    );
    try std.testing.expectEqualStrings(
        if (is_macos) "Shift+Cmd+`" else "Shift+Super+`",
        hotkeyDisplay(&buf, Hotkey.fromString("Command+Shift+grave").?),
    );
    try std.testing.expectEqualStrings("F1", hotkeyDisplay(&buf, Hotkey.fromString("f1").?));
    // 위치 표기는 적은 이름 그대로다. 예전에는 `?` 였다 (라벨 쪽 값이 sentinel 이라).
    try std.testing.expectEqualStrings(
        "Ctrl+[Backquote]",
        hotkeyDisplay(&buf, Hotkey.fromString("ctrl+[Backquote]").?),
    );
}

/// Linux global-hotkey backend 공통 xkb keysym 매핑. Win `WindowsHotkey` /
/// mac `MacHotkey` 와 같은 토큰 분리 패턴 (`+` 로 token, modifier + 키 이름).
/// DE별 backend가 이 `keysym + modifiers`를 KGlobalAccel의 Qt key 또는 GTK/XKB
/// accelerator 문자열로 변환한다.
const LinuxHotkey = struct {
    /// #483 6단계 — 같은 키가 **Shift 없이** 내는 값 (라벨 / keysym). 이벤트 쪽에만 채우고 binding 쪽은 0.
    /// Shift 를 적은 binding (`shift+cmd+0`, `shift+alt+0`, `shift+cmd+[`) 은 이 값으로도 맞는다 —
    /// US 에서 `⇧+0` 은 `)` 라 라벨 `0` 과 영영 만나지 못했다 (`lookupAction` 주석). 0 = 없음.
    unshifted: u32 = 0,
    /// keysym (xkb). `f1` = 0xffbe (xkbcommon `XKB_KEY_F1`).
    keysym: u32 = 0xffbe,
    /// modifier 비트마스크. Win 패턴 동등 — `MOD_*` 비트. `keysymToAccelerator`
    /// 가 이를 `<Control><Shift>...` 같은 prefix 로 변환.
    modifiers: u32 = 0,

    /// #496 — non-null 이면 이 binding 은 **물리 위치**로 매칭한다 (`[KeyW]`).
    /// 그때 라벨 쪽 값 (`keysym`) 은 의미가 없다. `lookupAction` 이 이 필드로
    /// 어느 기준을 볼지 고른다 — 두 기준을 한 값에 눌러 담을 수 없어서 (같은
    /// event 가 라벨 binding 과 위치 binding 에 동시에 걸려야 한다) 필드를 나눈다.
    code: ?PhysicalCode = null,

    pub const MOD_ALT: u32 = 0x1;
    pub const MOD_CTRL: u32 = 0x2;
    pub const MOD_SHIFT: u32 = 0x4;
    pub const MOD_SUPER: u32 = 0x8; // Win key / Super / `cmd` 토큰.

    pub fn fromString(s: []const u8) ?LinuxHotkey {
        const parsed = switch (parseHotkeyString(s, .global_hotkey)) {
            .ok => |p| p,
            else => return null,
        };
        return fromParsed(parsed);
    }

    /// #493 — `[keys]` 파싱이 같은 변환을 쓴다. `fromString` 안에 두면 scope 마다
    /// 복제해야 하고, 복제하면 갈라진다 (#484 의 교훈).
    pub fn fromParsed(parsed: ParsedHotkey) LinuxHotkey {
        var modifiers: u32 = 0;
        if (parsed.alt) modifiers |= MOD_ALT;
        if (parsed.ctrl) modifiers |= MOD_CTRL;
        if (parsed.shift) modifiers |= MOD_SHIFT;
        if (parsed.super) modifiers |= MOD_SUPER;
        return .{
            .keysym = keysymFromKey(parsed.key),
            .modifiers = modifiers,
            .code = if (parsed.key == .code) parsed.key.code else null,
        };
    }

    /// 정규화된 key → xkb keysym. `xkbcommon/xkbcommon-keysyms.h` 의
    /// `XKB_KEY_*`. Latin 문자 / 숫자 는 ASCII 값 그대로 keysym (xkb 정의).
    fn keysymFromKey(key: HotkeyKeyToken) u32 {
        return switch (key) {
            .char => |c| c,
            // 위치 binding 은 keysym 으로 매칭하지 않는다 — `code` 필드가 기준이다.
            // 0 은 어떤 실제 keysym 과도 겹치지 않는 sentinel 이다.
            .code => 0,
            .named => |n| switch (n) {
                .f1 => 0xffbe,
                .f2 => 0xffbf,
                .f3 => 0xffc0,
                .f4 => 0xffc1,
                .f5 => 0xffc2,
                .f6 => 0xffc3,
                .f7 => 0xffc4,
                .f8 => 0xffc5,
                .f9 => 0xffc6,
                .f10 => 0xffc7,
                .f11 => 0xffc8,
                .f12 => 0xffc9,
                .space => 0x0020,
                .grave => 0x0060,
                .tab => 0xff09,
                .escape => 0xff1b,
                .@"return" => 0xff0d,
                .page_up => 0xff55,
                .page_down => 0xff56,
                // #483 — `wayland_minimal.xkb_key_left` / `..up` / `..right` / `..down` 과 같은 값.
                .arrow_left => 0xff51,
                .arrow_up => 0xff52,
                .arrow_right => 0xff53,
                .arrow_down => 0xff54,
                // `wayland_minimal.xkb_key_bracketleft` / `..right` 와 같은 값.
                .bracket_left => 0x5b,
                .bracket_right => 0x5d,
                // #682 — `XKB_KEY_slash`. `⇧+/` 는 `question` 으로 오고 무시프트 `slash` 로 맞는다.
                .slash => 0x2f,
                // #873 — `XKB_KEY_semicolon` · `apostrophe` · `comma` · `period` · `backslash` (Latin-1 —
                // keysym 값이 글자의 코드와 같다).
                .semicolon => 0x3b,
                .apostrophe => 0x27,
                .comma => 0x2c,
                .period => 0x2e,
                .backslash => 0x5c,
                // #693 — `XKB_KEY_equal` · `minus` · `plus` · `BackSpace`. US 의 `⇧+=` 는 `plus` 로
                // 오고 무시프트 `equal` 로도 맞는다.
                .equal => 0x3d,
                .minus => 0x2d,
                .plus => 0x2b,
                .backspace => 0xff08,
                // #831 — `XKB_KEY_Insert` (`wayland_minimal.xkb_key_insert`).
                .insert => 0xff63,
            },
        };
    }
};

/// 검증된 Linux hotkey keysym을 desktop/compositor 설정에 쓰는 표준 이름으로
/// 되돌린다. fromString의 수용 범위와 반드시 1:1로 유지한다.
pub fn linuxKeysymName(keysym: u32) ?[]const u8 {
    return switch (keysym) {
        0xffbe => "F1",
        0xffbf => "F2",
        0xffc0 => "F3",
        0xffc1 => "F4",
        0xffc2 => "F5",
        0xffc3 => "F6",
        0xffc4 => "F7",
        0xffc5 => "F8",
        0xffc6 => "F9",
        0xffc7 => "F10",
        0xffc8 => "F11",
        0xffc9 => "F12",
        0xff55 => "Page_Up",
        0xff56 => "Page_Down",
        // #693 — 방향키. 파서가 전역 hotkey 로 받는데 이 표에 없어서 GNOME · Cinnamon · sway 는
        // 조용히 `F1` 로, Hyprland · COSMIC 은 오류로 끝났다. XKB 이름이다.
        0xff51 => "Left",
        0xff52 => "Up",
        0xff53 => "Right",
        0xff54 => "Down",
        0x5b => "bracketleft",
        0x5d => "bracketright",
        0xff09 => "Tab",
        0xff0d => "Return",
        0xff1b => "Escape",
        'a'...'z', '0'...'9' => &linux_single_char_lookup[keysym - 0x0020],
        ' ' => "space",
        '`' => "grave",
        else => null,
    };
}

const linux_single_char_lookup = blk: {
    var table: [0x7a - 0x20 + 1][1]u8 = undefined;
    for (0x20..0x7b) |value| table[value - 0x20][0] = @intCast(value);
    break :blk table;
};

test "#760 — 캡처는 세 OS 가 같은 글자로 적는다" {
    const C = struct { key: HotkeyKeyToken, mods: u32, pc: []const u8, mac: []const u8 };
    const ctrl = CAPTURE_MOD_CTRL;
    const all = CAPTURE_MOD_CTRL | CAPTURE_MOD_SHIFT | CAPTURE_MOD_ALT | CAPTURE_MOD_PRIMARY;
    const cases = [_]C{
        .{ .key = .{ .named = .f3 }, .mods = 0, .pc = "f3", .mac = "f3" },
        .{ .key = .{ .named = .f2 }, .mods = ctrl | CAPTURE_MOD_SHIFT, .pc = "ctrl+shift+f2", .mac = "ctrl+shift+f2" },
        .{ .key = .{ .char = 't' }, .mods = all, .pc = "ctrl+shift+alt+super+t", .mac = "ctrl+shift+opt+cmd+t" },
        .{ .key = .{ .char = '7' }, .mods = CAPTURE_MOD_ALT, .pc = "alt+7", .mac = "opt+7" },
        .{ .key = .{ .named = .page_up }, .mods = ctrl, .pc = "ctrl+pageup", .mac = "ctrl+pageup" },
        .{ .key = .{ .named = .page_down }, .mods = ctrl, .pc = "ctrl+pagedown", .mac = "ctrl+pagedown" },
        .{ .key = .{ .named = .arrow_left }, .mods = ctrl, .pc = "ctrl+left", .mac = "ctrl+left" },
        .{ .key = .{ .named = .bracket_left }, .mods = ctrl, .pc = "ctrl+[", .mac = "ctrl+[" },
        .{ .key = .{ .named = .bracket_right }, .mods = ctrl, .pc = "ctrl+]", .mac = "ctrl+]" },
        .{ .key = .{ .named = .grave }, .mods = CAPTURE_MOD_PRIMARY, .pc = "super+`", .mac = "cmd+`" },
        .{ .key = .{ .named = .space }, .mods = ctrl, .pc = "ctrl+space", .mac = "ctrl+space" },
        .{ .key = .{ .named = .tab }, .mods = ctrl, .pc = "ctrl+tab", .mac = "ctrl+tab" },
        .{ .key = .{ .named = .@"return" }, .mods = ctrl, .pc = "ctrl+enter", .mac = "ctrl+enter" },
        .{ .key = .{ .named = .escape }, .mods = ctrl, .pc = "ctrl+escape", .mac = "ctrl+escape" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        const text = capturedHotkeyText(&buf, nativeKeyOf(c.key), c.mods) orelse {
            std.debug.print("캡처 실패: {s}\n", .{c.pc});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(if (is_macos) c.mac else c.pc, text);
    }
    // Linux 는 Shift 와 함께 누른 글자가 대문자 keysym 으로 온다.
    if (builtin.target.os.tag == .linux) {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("ctrl+shift+t", capturedHotkeyText(&buf, 'T', ctrl | CAPTURE_MOD_SHIFT).?);
    }
}

test "#760 — 예전 별칭도 같은 키로 읽힌다" {
    const pairs = [_][2][]const u8{
        .{ "ctrl+shift+opt+cmd+t", "Control+Option+Shift+Command+T" },
        .{ "ctrl+shift+alt+super+t", "Ctrl+Alt+Shift+Cmd+T" },
        .{ "ctrl+shift+alt+super+t", "ctrl+shift+opt+cmd+t" },
        .{ "ctrl+pageup", "Ctrl+Page_Up" },
        .{ "ctrl+pageup", "ctrl+PgUp" },
        .{ "ctrl+pagedown", "Ctrl+Page_Down" },
        .{ "ctrl+left", "Ctrl+Left" },
        .{ "ctrl+[", "Ctrl+bracketleft" },
        .{ "ctrl+]", "Ctrl+BracketRight" },
        .{ "ctrl+`", "Ctrl+grave" },
        .{ "ctrl+`", "ctrl+backquote" },
        .{ "ctrl+enter", "Ctrl+Enter" },
        .{ "ctrl+enter", "Ctrl+Return" },
        .{ "ctrl+escape", "Ctrl+Esc" },
        .{ "ctrl+t", "Ctrl+T" },
        .{ "f1", "F1" },
    };
    for (pairs) |p| {
        const canonical = Hotkey.fromString(p[0]) orelse return error.TestUnexpectedResult;
        const legacy = Hotkey.fromString(p[1]) orelse {
            std.debug.print("별칭이 안 읽힘: {s}\n", .{p[1]});
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.meta.eql(canonical, legacy));
    }
}

test "modifier-free capture only accepts function keys" {
    var buf: [64]u8 = undefined;
    const rejected = [_]HotkeyKeyToken{
        .{ .char = 't' },          .{ .char = '3' },            .{ .named = .space },
        .{ .named = .tab },        .{ .named = .grave },        .{ .named = .page_up },
        .{ .named = .arrow_left }, .{ .named = .bracket_left },
    };
    for (rejected) |key| {
        try std.testing.expect(capturedHotkeyText(&buf, nativeKeyOf(key), 0) == null);
        try std.testing.expect(capturedHotkeyText(&buf, nativeKeyOf(key), CAPTURE_MOD_SHIFT) == null);
    }
    // `[keys]` 전용 키는 수식키가 있어도 캡처하지 않는다 — 전역 hotkey 로 등록할 이름이 없다.
    const app_only = [_]HotkeyKeyToken{ .{ .named = .slash }, .{ .named = .minus }, .{ .named = .backspace }, .{ .named = .insert } };
    for (app_only) |key| {
        try std.testing.expect(capturedHotkeyText(&buf, nativeKeyOf(key), CAPTURE_MOD_CTRL) == null);
    }
}

test "config parser rejects unsafe global hotkeys" {
    if (builtin.target.os.tag == .linux) {
        try std.testing.expect(Hotkey.fromString("f3") != null);
        try std.testing.expect(Hotkey.fromString("t") == null);
        try std.testing.expect(Hotkey.fromString("shift+t") == null);
        try std.testing.expect(Hotkey.fromString("ctrl+t") != null);
        try std.testing.expect(Hotkey.fromString("ctrl+shift+t") != null);
    }
}

test "#493 [keys] scope accepts what the defaults need, and still guards typing" {
    // 기본 bindings 가 실제로 파싱되는지 — 이게 깨지면 첫 실행부터 fatal 이다.
    // (`ctrl+shift+[` 가 수용 집합에 없어 여기서 잡혔던 적이 있다.)
    for (std.enums.values(KeyAction)) |action| {
        for (defaultBindings(action)) |text| {
            const parsed = parseHotkeyString(text, .app_binding);
            if (parsed != .ok) {
                std.debug.print("기본 binding 이 파싱 실패: {s} = \"{s}\" ({s})\n", .{ action.configName(), text, @tagName(parsed) });
                return error.TestUnexpectedResult;
            }
        }
    }

    // `[keys]` 는 글자를 내지 않는 키를 modifier 없이 허용한다 — 기본값이 쓴다.
    try std.testing.expect(parseHotkeyString("shift+pageup", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("pageup", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("f5", .app_binding) == .ok);

    // 글자를 내는 키는 여전히 modifier 가 필요하다 — 없으면 터미널에 그 글자를
    // 칠 수 없게 된다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("t", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+t", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+space", .app_binding));

    // 전역 핫키 규칙은 더 엄격하다 — Shift 는 trigger modifier 가 아니다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+pageup", .global_hotkey));
    try std.testing.expect(parseHotkeyString("f5", .global_hotkey) == .ok);
}

test "#493 lookup is exact — no shift-insensitive fallback" {
    // 이 테스트가 `lookupAction` 을 실제로 호출해 **세 platform 에서 컴파일 검증**
    // 되게 한다 (Zig 는 호출되지 않는 함수 본문을 분석하지 않는다).
    var buf: [MAX_KEY_BINDINGS]KeyBinding = undefined;
    var n: usize = 0;
    const add = struct {
        fn f(list: []KeyBinding, count: *usize, text: []const u8, action: KeyAction) !void {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => return error.TestUnexpectedResult,
            };
            list[count.*] = .{ .hotkey = Hotkey.fromParsed(parsed), .action = action };
            count.* += 1;
        }
    }.f;
    try add(&buf, &n, "alt+enter", .fullscreen);
    try add(&buf, &n, "shift+alt+enter", .fullscreen_workarea);
    try add(&buf, &n, "alt+1", .switch_tab1);
    const bindings = buf[0..n];

    const hk = struct {
        fn f(text: []const u8) !Hotkey {
            return switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| Hotkey.fromParsed(v),
                else => error.TestUnexpectedResult,
            };
        }
    }.f;

    try std.testing.expectEqual(KeyAction.fullscreen, lookupAction(bindings, try hk("alt+enter"), null).?);
    try std.testing.expectEqual(KeyAction.fullscreen_workarea, lookupAction(bindings, try hk("shift+alt+enter"), null).?);
    try std.testing.expectEqual(KeyAction.switch_tab1, lookupAction(bindings, try hk("alt+1"), null).?);

    // Shift 가 더 붙은 조합은 **일치하지 않는다.** 완화 조회를 뺀 결과이고 의도된
    // 동작이다 — `shift+alt+f4` 가 `alt+f4` 를 발동시키는 일이 없다.
    try std.testing.expect(lookupAction(bindings, try hk("ctrl+alt+enter"), null) == null);
    try std.testing.expect(lookupAction(bindings, try hk("shift+alt+enter"), null).? == .fullscreen_workarea);

    // **숫자만 예외다** (#482). AZERTY 에서 숫자열은 Shift 를 눌러야 숫자가 나오므로
    // `Alt+1` 이 항상 `Alt+Shift+1` 로 도착한다. 이 예외가 없으면 세 platform 모두
    // 그 layout 에서 인덱스 탭 전환이 죽는다 — 세 host 가 이미 Shift 를 안 본다
    // (`isDigitBinding` 주석 참고). 확대가 아니라 현행 유지다.
    try std.testing.expect(lookupAction(bindings, try hk("shift+alt+1"), null).? == .switch_tab1);
    // 예외는 숫자에서 멈춘다 — 다른 키는 여전히 엄격하다.
    try add(&buf, &n, "alt+f4", .quit);
    const with_quit = buf[0..n];
    try std.testing.expect(lookupAction(with_quit, try hk("shift+alt+f4"), null) == null);
    try std.testing.expect(lookupAction(with_quit, try hk("alt+f4"), null).? == .quit);
}

test "#496 위치 binding 은 라벨과 무관하게 자리로 매칭한다" {
    const parse = struct {
        fn f(text: []const u8) !Hotkey {
            return switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| Hotkey.fromParsed(v),
                else => error.TestUnexpectedResult,
            };
        }
    }.f;

    var buf: [MAX_KEY_BINDINGS]KeyBinding = undefined;
    var n: usize = 0;
    // 라벨 binding 하나, 위치 binding 하나 — 한 조회가 둘 다 상대한다.
    buf[n] = .{ .hotkey = try parse("ctrl+shift+t"), .action = .new_tab };
    n += 1;
    buf[n] = .{ .hotkey = try parse("ctrl+shift+[KeyW]"), .action = .close_tab };
    n += 1;
    const bindings = buf[0..n];

    // 위치 binding 은 라벨을 보지 않는다. 키릴 layout 에서 그 자리를 누르면 라벨은
    // `ц` 라서 라벨 표현이 무엇이든 상관없이 자리로 잡혀야 한다 — 여기서는 라벨
    // 표현을 일부러 엉뚱한 것 (`ctrl+shift+f9`) 으로 주고 자리만 맞춘다.
    try std.testing.expectEqual(
        KeyAction.close_tab,
        lookupAction(bindings, try parse("ctrl+shift+f9"), .key_w).?,
    );
    // modifier 가 다르면 자리가 맞아도 매칭하지 않는다.
    try std.testing.expect(lookupAction(bindings, try parse("ctrl+f9"), .key_w) == null);
    // 자리를 모르는 event (표에 없는 키) 는 위치 binding 을 발동시키지 않는다.
    try std.testing.expect(lookupAction(bindings, try parse("ctrl+shift+f9"), null) == null);
    // 라벨 binding 은 자리 정보가 있어도 라벨로 판정한다 — 위치를 엉뚱하게 줘도
    // 라벨이 맞으면 잡힌다.
    try std.testing.expectEqual(
        KeyAction.new_tab,
        lookupAction(bindings, try parse("ctrl+shift+t"), .key_z).?,
    );
}

test "#496 macOS 에 값이 없는 자리는 그 platform 에서만 거부한다" {
    // 거부는 **platform 조건**이다. Linux / Windows 에서 `[PrintScreen]` 은 정상
    // 이므로, 한 config 를 세 OS 에서 쓰는 사용자는 macOS 에서만 안내를 받는다.
    if (is_macos) {
        try std.testing.expectEqual(
            HotkeyParse.position_aliased_on_macos,
            parseHotkeyString("ctrl+[PrintScreen]", .app_binding),
        );
        try std.testing.expectEqual(
            HotkeyParse.position_absent_on_macos,
            parseHotkeyString("ctrl+[F21]", .app_binding),
        );
        // 안내가 가리키는 대체 자리는 실제로 받아야 한다 — 그러지 않으면 막다른
        // 길이 된다 (#484).
        try std.testing.expect(parseHotkeyString("ctrl+[F13]", .app_binding) == .ok);

        // #496 1-c — **전역 `hotkey` scope 에서도 같은 거부가 난다.** 위치 표기를 받기
        // 시작하면서 생긴 경로이고, config 로드부는 이것을 `unreachable` 로 두고 있었다.
        // `fast` 는 안전 검사가 없어 크래시 대신 `modifier_required` 안내로
        // 떨어졌고, `ctrl` 을 이미 준 사용자에게 "modifier 를 달라" 고 말했다 (macOS
        // 실기 확인). 여기서 고정해 두면 그 전제가 다시 깨질 때 테스트가 잡는다.
        try std.testing.expectEqual(
            HotkeyParse.position_aliased_on_macos,
            parseHotkeyString("ctrl+[PrintScreen]", .global_hotkey),
        );
        try std.testing.expectEqual(
            HotkeyParse.position_absent_on_macos,
            parseHotkeyString("ctrl+[F21]", .global_hotkey),
        );
        // config 로드부는 `parseHotkeyString` 이 아니라 `hotkeyFailure` 로 분기하므로
        // 그쪽도 같은 값을 내야 한다.
        try std.testing.expectEqual(
            HotkeyFailure.position_aliased_on_macos,
            hotkeyFailure("ctrl+[PrintScreen]").?,
        );
        try std.testing.expectEqual(
            HotkeyFailure.position_absent_on_macos,
            hotkeyFailure("ctrl+[F21]").?,
        );
    } else {
        try std.testing.expect(parseHotkeyString("ctrl+[PrintScreen]", .app_binding) == .ok);
        try std.testing.expect(parseHotkeyString("ctrl+[F21]", .app_binding) == .ok);
    }
    // 메뉴 키는 세 platform 모두 값이 있다 — 한 번 "macOS 에 없다" 고 적었던
    // 자리이므로 못을 박는다.
    try std.testing.expect(parseHotkeyString("ctrl+[ContextMenu]", .app_binding) == .ok);

    // 방향키 · 편집 패드는 글자를 내지 않지만 터미널로 escape sequence 를 보낸다.
    // modifier 없이 바인딩하면 TUI 앱에 그 키를 넘길 방법이 없어지므로 요구한다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[ArrowUp]", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[Home]", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[Numpad5]", .app_binding));
    try std.testing.expect(parseHotkeyString("ctrl+[ArrowUp]", .app_binding) == .ok);
    // 기능 키 자리는 modifier 없이도 안전하다 (글자도 sequence 도 아니다).
    try std.testing.expect(parseHotkeyString("[F13]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("[NumLock]", .app_binding) == .ok);
}

test "#496 항목 2 — macOS 라벨 binding 은 이벤트가 낸 글자로 매칭한다" {
    // macOS 가 라벨 매칭으로 바뀐 뒤의 계약을 고정한다. 이 테스트가 없으면 "AZERTY
    // 에서 어느 키가 잡히는가" 가 실기로만 확인되고, 되돌아가도 조용하다.
    if (!is_macos) return;

    const parse = struct {
        fn f(text: []const u8) !Hotkey {
            return switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| Hotkey.fromParsed(v),
                else => error.TestUnexpectedResult,
            };
        }
    }.f;

    // (1) 라벨 binding 은 `label` 을 갖고 위치 binding 은 갖지 않는다.
    const label_w = try parse("cmd+w");
    try std.testing.expectEqual(@as(u32, 'w'), label_w.label);
    try std.testing.expectEqual(@as(?PhysicalCode, null), label_w.code);

    const position_w = try parse("cmd+[KeyW]");
    try std.testing.expectEqual(@as(u32, 0), position_w.label);
    try std.testing.expect(position_w.code != null);

    // (2) layout 무관 키는 라벨을 쓰지 않고, layout 에 따라 글자가 바뀌는 기호는 쓴다.
    try std.testing.expectEqual(@as(u32, 0), (try parse("cmd+f1")).label);
    try std.testing.expectEqual(@as(u32, 0), (try parse("cmd+space")).label);
    try std.testing.expectEqual(@as(u32, 0x60), (try parse("cmd+grave")).label);
    try std.testing.expectEqual(@as(u32, 0x5B), (try parse("cmd+[")).label);

    var buf: [MAX_KEY_BINDINGS]KeyBinding = undefined;
    buf[0] = .{ .hotkey = label_w, .action = .close_tab };
    const bindings = buf[0..1];

    const cmd = Hotkey.MOD_SUPER;
    const kvk_w: u32 = 0x0D; // kVK_ANSI_W — AZERTY 에서 `z` 를 낸다
    const kvk_z: u32 = 0x06; // kVK_ANSI_Z — AZERTY 에서 `w` 를 낸다

    // (3) AZERTY — `W` 라 인쇄된 키 (US `Z` 자리) 가 잡혀야 한다. Safari 와 같은 키다.
    try std.testing.expectEqual(@as(?KeyAction, .close_tab), lookupAction(
        bindings,
        .{ .keycode = kvk_z, .modifiers = cmd, .label = 'w' },
        physical_key.fromMacKeyCode(kvk_z),
    ));
    // (4) 같은 자판에서 US `W` 자리는 라벨이 `z` 라 잡히면 **안 된다** (예전 동작).
    try std.testing.expectEqual(@as(?KeyAction, null), lookupAction(
        bindings,
        .{ .keycode = kvk_w, .modifiers = cmd, .label = 'z' },
        physical_key.fromMacKeyCode(kvk_w),
    ));

    // (5) 라틴을 한 자도 못 내는 layout (키릴 · 한글) 은 fallback 후보를 갖는다.
    const candidate = fallbackCandidate(label_w) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 'w'), candidate.keysym);
    try std.testing.expectEqual(physical_key.fromName("KeyW").?, candidate.code);

    // (6) 그 fallback 이 켜지면 US `w` 자리가 잡힌다 — 한글에서 지금까지의 동작 그대로다.
    var fallbacks = [_]?PhysicalCode{candidate.code};
    try std.testing.expectEqual(@as(?KeyAction, .close_tab), lookupActionWithFallback(
        bindings,
        &fallbacks,
        .{ .keycode = kvk_w, .modifiers = cmd, .label = 0 },
        physical_key.fromMacKeyCode(kvk_w),
    ));
}

test "#496 physical_key 의 macOS 열이 keycodeFromKey 와 같다" {
    // `physical_key.zig` 의 `mac` 열과 `MacHotkey.keycodeFromKey` 는 **같은 US 위치
    // 표** 다. 두 곳에 값을 두는 것은 어쩔 수 없다 (한쪽은 라벨 → 위치, 한쪽은 위치
    // 이름 → 위치) — 그래서 갈라지지 않는다는 것을 여기서 고정한다. 표가 갈라지면
    // `[KeyW]` 와 라벨 `w` 가 macOS 에서 다른 키가 되고, 그 증상은 조용하다.
    var name_buf: [16]u8 = undefined;

    for ('a'..'z' + 1) |c| {
        const letter: u8 = @intCast(c);
        const name = std.mem.print(&name_buf, "Key{c}", .{std.ascii.toUpper(letter)}) catch unreachable;
        const code = physical_key.fromName(name).?;
        try std.testing.expectEqual(
            MacHotkey.keycodeFromKey(.{ .char = letter }),
            @as(u32, physical_key.macKeyCode(code).?),
        );
    }
    for ('0'..'9' + 1) |c| {
        const digit: u8 = @intCast(c);
        const name = std.mem.print(&name_buf, "Digit{c}", .{digit}) catch unreachable;
        const code = physical_key.fromName(name).?;
        try std.testing.expectEqual(
            MacHotkey.keycodeFromKey(.{ .char = digit }),
            @as(u32, physical_key.macKeyCode(code).?),
        );
    }

    const pairs = [_]struct { named: HotkeyNamedKey, code: PhysicalCode }{
        .{ .named = .f1, .code = .f1 },                       .{ .named = .f2, .code = .f2 },
        .{ .named = .f3, .code = .f3 },                       .{ .named = .f4, .code = .f4 },
        .{ .named = .f5, .code = .f5 },                       .{ .named = .f6, .code = .f6 },
        .{ .named = .f7, .code = .f7 },                       .{ .named = .f8, .code = .f8 },
        .{ .named = .f9, .code = .f9 },                       .{ .named = .f10, .code = .f10 },
        .{ .named = .f11, .code = .f11 },                     .{ .named = .f12, .code = .f12 },
        .{ .named = .space, .code = .space },                 .{ .named = .tab, .code = .tab },
        .{ .named = .escape, .code = .escape },
        // 라벨 `enter` 와 W3C 이름 `Enter` 는 같은 키다.
                      .{ .named = .@"return", .code = .enter },
        .{ .named = .grave, .code = .backquote },             .{ .named = .page_up, .code = .page_up },
        .{ .named = .page_down, .code = .page_down },         .{ .named = .arrow_left, .code = .arrow_left },
        .{ .named = .arrow_right, .code = .arrow_right },     .{ .named = .arrow_up, .code = .arrow_up },
        .{ .named = .arrow_down, .code = .arrow_down },       .{ .named = .bracket_left, .code = .bracket_left },
        .{ .named = .bracket_right, .code = .bracket_right }, .{ .named = .slash, .code = .slash },
        .{ .named = .equal, .code = .equal },                 .{ .named = .minus, .code = .minus },
        // `+` 는 자기 자리가 없다 — US 에서 `=` 자리의 Shift 값이라 그 자리로 둔다 (`grave` 가
        // `backquote` 인 것과 같은 방식). macOS 매칭은 라벨 `+` 로 하므로 독일어 배열도 맞는다.
        .{ .named = .plus, .code = .equal },                  .{ .named = .backspace, .code = .backspace },
        .{ .named = .insert, .code = .insert },               .{ .named = .semicolon, .code = .semicolon },
        .{ .named = .apostrophe, .code = .quote },            .{ .named = .comma, .code = .comma },
        .{ .named = .period, .code = .period },               .{ .named = .backslash, .code = .backslash },
    };
    for (pairs) |pair| {
        try std.testing.expectEqual(
            MacHotkey.keycodeFromKey(.{ .named = pair.named }),
            @as(u32, physical_key.macKeyCode(pair.code).?),
        );
    }
    // `pairs` 가 named 라벨을 **빠짐없이** 덮어야 한다. 라벨을 하나 더하면 여기서
    // 걸리고, 그때 위 표에 대응 위치를 적어야 한다.
    try std.testing.expectEqual(@typeInfo(HotkeyNamedKey).@"enum".field_names.len, pairs.len);
    // 방향은 한쪽뿐이다 — **모든 라벨에는 위치가 있지만 그 반대는 아니다.** 위치
    // 집합이 더 넓다: 라벨이 거부하는 ASCII 기호 자리와 ISO 추가 키를 담는다
    // (`physical_key.zig` 의 정책 문단 참고). 그래서 등호가 아니라 부등호다.
    try std.testing.expect(
        @typeInfo(PhysicalCode).@"enum".field_names.len >= pairs.len + 26 + 10,
    );
}

test "#496 위치 표기 파싱" {
    // 대괄호 안은 W3C `KeyboardEvent.code` 이름이고 대소문자 무관이다.
    try std.testing.expect(parseHotkeyString("ctrl+shift+[KeyW]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+shift+[keyw]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+[BracketLeft]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("[F5]", .app_binding) == .ok);

    // 1 자 `[` 는 여전히 **라벨**이다 — 표기가 겹쳐 보이지만 길이로 갈린다.
    const label = switch (parseHotkeyString("ctrl+shift+[", .app_binding)) {
        .ok => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(label.key == .named);
    try std.testing.expectEqual(HotkeyNamedKey.bracket_left, label.key.named);

    const position = switch (parseHotkeyString("ctrl+shift+[BracketLeft]", .app_binding)) {
        .ok => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(position.key == .code);
    try std.testing.expectEqual(PhysicalCode.bracket_left, position.key.code);

    // 라벨이 거부하는 기호 자리도 **위치로는 받는다** — 자판에 있는 키를 다 쓸 수
    // 있게 한 결정이다 (`physical_key.zig` 의 정책 문단). 라벨이 받는 기호는 글자와 이름
    // 둘 다 받는다 (#693) — `/` 는 `slash`, `-` 는 `minus` 로도 적는다.
    try std.testing.expect(parseHotkeyString("ctrl+[Minus]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+[Slash]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+[IntlBackslash]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+minus", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+slash", .app_binding) == .ok);
    // `;` 은 #873 부터 라벨로 받는다. 라벨이 받지 않는 기호 (`:` — Shift 가 필요한 글자) 는
    // 이름으로도 거부한다 — 그 자리는 위치로 적는다.
    try std.testing.expect(parseHotkeyString("ctrl+semicolon", .app_binding) == .ok);
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+colon", .app_binding));
    // 표에 없는 이름은 여전히 거부한다.
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+[NotAKey]", .app_binding));
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+[]", .app_binding));

    // 글자를 내는 자리는 modifier 가 필요하고, 내지 않는 자리는 필요 없다 — 라벨과
    // 같은 기준이다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[KeyW]", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+[KeyW]", .app_binding));
    try std.testing.expect(parseHotkeyString("[PageUp]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("shift+[PageUp]", .app_binding) == .ok);

    // #496 1-c — 전역 `hotkey` 도 위치를 받는다.
    try std.testing.expect(parseHotkeyString("ctrl+[KeyW]", .global_hotkey) == .ok);
    try std.testing.expectEqual(@as(?HotkeyFailure, null), hotkeyFailure("ctrl+[KeyW]"));
    try std.testing.expect(Hotkey.fromString("ctrl+[KeyW]") != null);

    // modifier 없이 받는 것은 함수 키 자리뿐이다 — 라벨 규칙과 짝이다.
    try std.testing.expect(parseHotkeyString("[F1]", .global_hotkey) == .ok);
    try std.testing.expect(parseHotkeyString("[F13]", .global_hotkey) == .ok);
    try std.testing.expectEqual(
        HotkeyParse.modifier_required,
        parseHotkeyString("[KeyW]", .global_hotkey),
    );
    try std.testing.expectEqual(
        HotkeyParse.modifier_required,
        parseHotkeyString("shift+[Backquote]", .global_hotkey),
    );
}

test "#620 config 파일이 없는 실행도 창 안 단축키를 갖는다" {
    // 파일이 없거나 못 읽으면 `Config.load` 가 `defaultOwned` 로 떨어진다. 그 회차도 `parse` 와 **같은**
    // 기본 바인딩을 가져야 한다 — 예전에는 0 개라 첫 실행에서 새 탭 · 복사 · 분할이 전부 안 먹었다.
    const shell = try std.testing.allocator.dupe(u8, "/bin/bash");
    var c = Config.defaultOwned(std.testing.allocator, shell);
    defer c.deinit(std.testing.allocator);

    // 기본 config 를 `parse` 로 읽은 결과와 같아야 한다 — 두 길이 갈리면 여기서 걸린다. 표의 글자 수와
    // 견주지 않는 이유: Windows 는 같은 액션의 두 표기 (`=` · `plus`) 가 한 조합으로 합쳐진다 (#693).
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    defer clearConfigNotice(); // arena 보다 늦게 선언 — 안내를 먼저 비운다 (`#655 [keys] 충돌은 …` 와 같은 이유).
    const full = try defaultConfigToml(arena.allocator(), Defaults.shell, Defaults.hotkeyFor(0));
    const parsed_cfg = try Config.parse(arena.allocator(), full, "/home/user/.config/tildaz/config_0.toml");
    try std.testing.expectEqual(parsed_cfg.key_binding_count, c.key_binding_count);
    try std.testing.expect(c.key_binding_count > 0);

    // 대표 하나 — 새 탭이 실제로 들어 있고 액션이 맞는지 (개수만 보면 엉뚱한 값이 채워져도 통과한다).
    const new_tab_text = defaultBindings(.new_tab)[0];
    const parsed = switch (parseHotkeyString(new_tab_text, .app_binding)) {
        .ok => |v| v,
        else => return error.TestUnexpectedResult,
    };
    const want = Hotkey.fromParsed(parsed);
    var found = false;
    for (c.key_bindings[0..c.key_binding_count]) |b| {
        if (std.meta.eql(b.hotkey, want)) {
            try std.testing.expectEqual(KeyAction.new_tab, b.action);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "#493 default [keys] has no conflicting bindings" {
    // 액션 → 키 방향을 택한 대가로 충돌 감지가 우리 몫이다 (키 → 액션이면 TOML 이
    // 중복 키로 잡아 준다). 기본값끼리 충돌하면 첫 실행부터 fatal 이므로 고정한다.
    var seen: [MAX_KEY_BINDINGS]KeyBinding = undefined;
    var seen_n: usize = 0;
    // 기본값 표에 적힌 글자 수 — config 에 적히는 수라 platform 이 풀어 낸 값과 무관하다.
    var count: usize = 0;
    for (std.enums.values(KeyAction)) |action| {
        for (defaultBindings(action)) |text| {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => return error.TestUnexpectedResult,
            };
            const hk = Hotkey.fromParsed(parsed);
            count += 1;
            if (bindingWithHotkey(seen[0..seen_n], hk)) |prev| {
                // #693 — 같은 액션의 다른 표기 (Windows 의 `=` · `plus`) 는 충돌이 아니다.
                if (prev.action == action) continue;
                std.debug.print("기본 binding 충돌: \"{s}\" — {s} vs {s}\n", .{ text, prev.action.configName(), action.configName() });
                return error.TestUnexpectedResult;
            }
            try std.testing.expect(seen_n < MAX_KEY_BINDINGS);
            seen[seen_n] = .{ .hotkey = hk, .action = action };
            seen_n += 1;
        }
    }
    // #693 이전 42 개 — 두 platform 표가 같은 수였다. #693 의 글자 크기 셋이 macOS 에 6 개
    // (`cmd+=` · `shift+cmd+=` · `cmd+plus` · `cmd+-` · `cmd+0` · `shift+cmd+backspace`), Linux ·
    // Windows 에 4 개 (`ctrl+shift+=` · `ctrl+shift+plus` · `ctrl+shift+-` · `ctrl+shift+backspace`)
    // 를 더한다. macOS 만 둘이 더 많은 이유는 그 표의 주석에 있다. #760 이 탭 전환의 PgUp / PgDn
    // 둘을 뺐다. #831 이 Linux · Windows 에 `shift+insert` 하나를 더했다 (macOS 는 없음).
    try std.testing.expectEqual(@as(usize, if (is_macos) 46 else 45), count);
}

test "#493 generated config carries every action so none is silently missing" {
    const allocator = std.testing.allocator;
    const doc = try schemaReferenceToml(allocator);
    defer allocator.free(doc);

    // "모든 액션을 항상 파일에 적는다" 가 결정 3 이다. 하나라도 빠지면 사용자가
    // 읽어서 발견하거나 바꿀 수 없다.
    for (std.enums.values(KeyAction)) |action| {
        const name = action.configName();
        if (std.mem.find(u8, doc, name) == null) {
            std.debug.print("생성된 config 에 액션이 없음: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(std.mem.find(u8, doc, "[keys]") != null);
    // `[keys]` 는 테이블이라 최상위 스칼라보다 뒤에 와야 한다.
    try std.testing.expect(std.mem.find(u8, doc, "max_scroll_lines").? < std.mem.find(u8, doc, "[keys]").?);
}

test "hotkey rejection reports the cause, not one blanket message" {
    // #484 — 원인이 둘인데 메시지가 하나여서 `ctrl+twosuperior` 처럼 **이미 modifier 가
    // 있는** 값에도 "modifier 를 달라" 고 안내했다. 신고자는 modifier 를 더해 보고도
    // 같은 안내를 다시 받아 실제 원인을 알 수 없었다.

    // 모르는 key 이름 — modifier 유무와 무관하게 `unknown_key` 다.
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("twosuperior").?);
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("ctrl+twosuperior").?);
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("ctrl+minus").?);
    // `f13`~`f24` 는 #873 부터 받는다 (위치 표기의 낱말 별칭). 없는 키는 그 뒤부터다.
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("ctrl+shift+f25").?);
    // key 토큰이 아예 없는 경우도 같은 안내를 받아야 한다 (받는 key 목록).
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("ctrl").?);
    try std.testing.expectEqual(HotkeyFailure.unknown_key, hotkeyFailure("ctrl+shift").?);

    // key 는 유효하지만 modifier 없이 전역 등록할 수 없는 경우 — 기존 안내가 맞다.
    try std.testing.expectEqual(HotkeyFailure.modifier_required, hotkeyFailure("t").?);
    try std.testing.expectEqual(HotkeyFailure.modifier_required, hotkeyFailure("shift+t").?);
    try std.testing.expectEqual(HotkeyFailure.modifier_required, hotkeyFailure("space").?);
    try std.testing.expectEqual(HotkeyFailure.modifier_required, hotkeyFailure("grave").?);
    try std.testing.expectEqual(HotkeyFailure.modifier_required, hotkeyFailure("5").?);

    // 통과하는 값은 실패 이유가 없다 — `fromString` 과 판정이 갈리지 않는지 함께 본다.
    const accepted = [_][]const u8{ "f1", "f12", "ctrl+space", "shift+cmd+t", "super+grave", "alt+3", "f13", "ctrl+shift+f13", "ctrl+home" };
    for (accepted) |text| {
        try std.testing.expect(hotkeyFailure(text) == null);
        try std.testing.expect(Hotkey.fromString(text) != null);
    }

    // 거부되는 값은 반드시 이유가 있다 (둘의 판정이 어긋나면 메시지가 사라진다).
    const rejected = [_][]const u8{ "twosuperior", "ctrl+minus", "t", "shift+t", "ctrl", "" };
    for (rejected) |text| {
        try std.testing.expect(Hotkey.fromString(text) == null);
        try std.testing.expect(hotkeyFailure(text) != null);
    }
}

// 파서 3벌은 OS API 비의존 순수 로직이라 어느 테스트 호스트에서도 세 OS 분을
// 전부 검증할 수 있다 (#294 G1).

test "hotkey 문법·alias 는 세 OS 파서가 동일 수용 (#294 G1)" {
    const accepted = [_][]const u8{
        "F1",               "f12",          "ctrl+space",     "Ctrl+Shift+T",
        "alt+f12",          "super+a",      "win+z",          "cmd+grave",
        "option+space",     "opt+space",    "meta+f1",        "command+t",
        "logo+1",           "ctrl+`",       "ctrl+backquote", "CTRL+SHIFT+F12",
        "Ctrl + Shift + G", "shift+f5",     "ctrl+enter",     "alt+Return",
        "ctrl+esc",         "super+Escape", "ctrl+tab",       "alt+0",
    };
    for (accepted) |s| {
        try std.testing.expect(LinuxHotkey.fromString(s) != null);
        try std.testing.expect(WindowsHotkey.fromString(s) != null);
        try std.testing.expect(MacHotkey.fromString(s) != null);
    }
    const rejected = [_][]const u8{
        "",        "t",           "3",         "space",      "grave",  "`",
        "shift+t", "shift+space", "ctrl",      "ctrl+shift", "ctrl+~", "ctrl+=",
        "ctrl+-",  "ctrl+f25",    "ctrl+nope",
    };
    for (rejected) |s| {
        try std.testing.expect(LinuxHotkey.fromString(s) == null);
        try std.testing.expect(WindowsHotkey.fromString(s) == null);
        try std.testing.expect(MacHotkey.fromString(s) == null);
    }
}

test "hotkey 파싱 — OS 코드 값 매핑 (#294 G1)" {
    const lh = LinuxHotkey.fromString("Ctrl+Shift+F2").?;
    try std.testing.expectEqual(@as(u32, 0xffbf), lh.keysym);
    try std.testing.expectEqual(LinuxHotkey.MOD_CTRL | LinuxHotkey.MOD_SHIFT, lh.modifiers);

    const wh = WindowsHotkey.fromString("Ctrl+Shift+F2").?;
    try std.testing.expectEqual(@as(u32, 0x71), wh.vkey);
    try std.testing.expectEqual(@as(u32, 0x2 | 0x4), wh.modifiers);

    const mh = MacHotkey.fromString("Ctrl+Shift+F2").?;
    try std.testing.expectEqual(@as(u32, 0x78), mh.keycode);
    try std.testing.expectEqual(@as(u64, 0x00040000 | 0x00020000), mh.modifiers);

    // grave 세 표기 (`grave` / `backquote` / literal backtick) 는 같은 코드로 수렴
    const grave_variants = [_][]const u8{ "ctrl+grave", "ctrl+backquote", "ctrl+`" };
    for (grave_variants) |s| {
        try std.testing.expectEqual(@as(u32, 0x0060), LinuxHotkey.fromString(s).?.keysym);
        try std.testing.expectEqual(@as(u32, 0xC0), WindowsHotkey.fromString(s).?.vkey);
        try std.testing.expectEqual(@as(u32, 0x32), MacHotkey.fromString(s).?.keycode);
    }

    // letter 대소문자 정규화 — Linux 소문자 keysym / Windows 대문자 vkey / mac kVK
    for ([_][]const u8{ "ctrl+t", "ctrl+T" }) |s| {
        try std.testing.expectEqual(@as(u32, 't'), LinuxHotkey.fromString(s).?.keysym);
        try std.testing.expectEqual(@as(u32, 'T'), WindowsHotkey.fromString(s).?.vkey);
        try std.testing.expectEqual(@as(u32, 0x11), MacHotkey.fromString(s).?.keycode);
    }

    // Super alias 6종 → 같은 modifier 비트
    const super_aliases = [_][]const u8{ "win+a", "super+a", "cmd+a", "meta+a", "command+a", "logo+a" };
    for (super_aliases) |s| {
        try std.testing.expectEqual(LinuxHotkey.MOD_SUPER, LinuxHotkey.fromString(s).?.modifiers);
        try std.testing.expectEqual(@as(u32, 0x8), WindowsHotkey.fromString(s).?.modifiers);
        try std.testing.expectEqual(@as(u64, 0x00100000), MacHotkey.fromString(s).?.modifiers);
    }
}

const WindowsHotkey = struct {
    /// #483 6단계 — 같은 키가 **Shift 없이** 내는 값 (라벨 / keysym). Windows 는 VK 가 Shift 무관이라 늘 0 (세 타입이 같은 필드를 가져야 `lookupAction` 이 한 코드로 컴파일된다).
    /// Shift 를 적은 binding (`shift+cmd+0`, `shift+alt+0`, `shift+cmd+[`) 은 이 값으로도 맞는다 —
    /// US 에서 `⇧+0` 은 `)` 라 라벨 `0` 과 영영 만나지 못했다 (`lookupAction` 주석). 0 = 없음.
    unshifted: u32 = 0,
    vkey: u32 = 0x70, // VK_F1
    modifiers: u32 = 0,

    /// #496 — non-null 이면 이 binding 은 **물리 위치**로 매칭한다 (`[KeyW]`).
    /// 그때 라벨 쪽 값 (`vkey`) 은 의미가 없다. `lookupAction` 이 이 필드로
    /// 어느 기준을 볼지 고른다 — 두 기준을 한 값에 눌러 담을 수 없어서 (같은
    /// event 가 라벨 binding 과 위치 binding 에 동시에 걸려야 한다) 필드를 나눈다.
    code: ?PhysicalCode = null,

    pub fn fromString(s: []const u8) ?WindowsHotkey {
        const parsed = switch (parseHotkeyString(s, .global_hotkey)) {
            .ok => |p| p,
            else => return null,
        };
        return fromParsed(parsed);
    }

    /// `RegisterHotKey` 의 modifier 비트. #493 3-c 의 `lookupAction` 이 platform 과
    /// 무관하게 `Hotkey.MOD_SHIFT` 를 참조하므로 세 타입이 같은 이름을 갖는다.
    pub const MOD_ALT: u32 = 0x1;
    pub const MOD_CTRL: u32 = 0x2;
    pub const MOD_SHIFT: u32 = 0x4;
    pub const MOD_SUPER: u32 = 0x8;

    pub fn fromParsed(parsed: ParsedHotkey) WindowsHotkey {
        var modifiers: u32 = 0;
        if (parsed.alt) modifiers |= MOD_ALT;
        if (parsed.ctrl) modifiers |= MOD_CTRL;
        if (parsed.shift) modifiers |= MOD_SHIFT;
        if (parsed.super) modifiers |= MOD_SUPER;
        return .{
            .vkey = vkeyFromKey(parsed.key),
            .modifiers = modifiers,
            .code = if (parsed.key == .code) parsed.key.code else null,
        };
    }

    /// 정규화된 key → virtual-key code. letter / digit 은 대문자 ASCII 값
    /// 그대로 vkey (`VK_A`..`VK_Z` = 'A'..'Z', `VK_0`..`VK_9` = '0'..'9').
    fn vkeyFromKey(key: HotkeyKeyToken) u32 {
        return switch (key) {
            .char => |c| std.ascii.toUpper(c),
            // 위치 binding 은 scan code 로 매칭한다 — `code` 필드가 기준이고 vkey 는
            // 보지 않는다. 0 은 유효한 virtual-key 가 아니라 sentinel 로 안전하다.
            .code => 0,
            .named => |n| switch (n) {
                .f1 => 0x70,
                .f2 => 0x71,
                .f3 => 0x72,
                .f4 => 0x73,
                .f5 => 0x74,
                .f6 => 0x75,
                .f7 => 0x76,
                .f8 => 0x77,
                .f9 => 0x78,
                .f10 => 0x79,
                .f11 => 0x7A,
                .f12 => 0x7B,
                .space => 0x20,
                .grave => 0xC0, // VK_OEM_3
                .tab => 0x09,
                .escape => 0x1B,
                .@"return" => 0x0D,
                // #493 — `VK_PRIOR` / `VK_NEXT`. #482 의 `wndProc` 이 쓰는 값과 같다.
                .page_up => 0x21,
                .page_down => 0x22,
                // #483 — `VK_LEFT` / `VK_UP` / `VK_RIGHT` / `VK_DOWN`.
                .arrow_left => 0x25,
                .arrow_up => 0x26,
                .arrow_right => 0x27,
                .arrow_down => 0x28,
                // `VK_OEM_4` / `VK_OEM_6`. `window.zig` 의 prev/next tab 이 쓰는 값.
                .bracket_left => 0xDB,
                .bracket_right => 0xDD,
                // #682 — `VK_OEM_2`. `[` 의 `VK_OEM_4` 처럼 US 자리 값이다.
                .slash => 0xBF,
                // #873 — `VK_OEM_1` · `VK_OEM_7` · `VK_OEM_COMMA` · `VK_OEM_PERIOD` · `VK_OEM_5`. US 자리
                // 값이다 (https://learn.microsoft.com/en-us/windows/win32/inputdev/virtual-key-codes).
                .semicolon => 0xBA,
                .apostrophe => 0xDE,
                .comma => 0xBC,
                .period => 0xBE,
                .backslash => 0xDC,
                // #693 — `VK_OEM_PLUS` 는 US 의 `=+` 키이고 독일어의 `+` 키다 (VK 는 layout DLL 이
                // 배정한다). 그래서 `=` · `plus` 가 같은 값이다. `VK_OEM_MINUS` · `VK_BACK`.
                .equal, .plus => 0xBB,
                .minus => 0xBD,
                .backspace => 0x08,
                // #831 — `VK_INSERT`.
                .insert => 0x2D,
            },
        };
    }
};

const MacHotkey = struct {
    /// #483 6단계 — 같은 키가 **Shift 없이** 내는 값 (라벨 / keysym). 이벤트 쪽에만 채우고 binding 쪽은 0.
    /// Shift 를 적은 binding (`shift+cmd+0`, `shift+alt+0`, `shift+cmd+[`) 은 이 값으로도 맞는다 —
    /// US 에서 `⇧+0` 은 `)` 라 라벨 `0` 과 영영 만나지 못했다 (`lookupAction` 주석). 0 = 없음.
    unshifted: u32 = 0,
    /// `kVK_*` (Carbon Events.h). 우리는 macOS Tahoe + Carbon 못 써 직접 매핑.
    keycode: u32 = 0x7A, // kVK_F1
    /// CGEventFlags (`kCGEventFlagMask*`). u64 — bit 16..23 사용.
    modifiers: u64 = 0,

    /// #496 — non-null 이면 이 binding 은 **물리 위치**로 매칭한다 (`[KeyW]`).
    /// 그때 라벨 쪽 값 (`keycode`) 은 의미가 없다. `lookupAction` 이 이 필드로
    /// 어느 기준을 볼지 고른다 — 두 기준을 한 값에 눌러 담을 수 없어서 (같은
    /// event 가 라벨 binding 과 위치 binding 에 동시에 걸려야 한다) 필드를 나눈다.
    code: ?PhysicalCode = null,

    /// #496 항목 2 — **라벨** binding 이 기다리는 글자 (유니코드 코드포인트).
    /// `0` 은 "라벨로 매칭하지 않는다" 는 뜻이고, 그때는 `keycode` 로 매칭한다.
    ///
    /// 이 필드가 없던 시절 macOS 는 라벨 binding (`w`) 도 `keycode` (= US 위치)
    /// 로 저장했다. 그래서 AZERTY 에서 `Cmd+W` 가 `Z` 라 인쇄된 키였다 — 비교할
    /// 라벨 값 자체가 없었던 것이 원인이다.
    ///
    /// **layout 에 따라 글자가 바뀌는 키만** 채운다:
    ///   - 글자 · 숫자 (`w` · `1`)
    ///   - `` ` `` · `[` · `]` — AZERTY 에서 `<` · `^` · `$` 로 바뀐다 (실측)
    /// `F1` · `space` 처럼 어느 자판에나 같은 자리에 있는 키는 `0` 이다. 그런 키에
    /// 라벨 매칭을 쓰면 `NSEvent` 의 private codepoint (`0xF700`~) 에 기대게 되어
    /// 이득 없이 취약해진다.
    label: u32 = 0,

    pub fn fromString(s: []const u8) ?MacHotkey {
        const parsed = switch (parseHotkeyString(s, .global_hotkey)) {
            .ok => |p| p,
            else => return null,
        };
        return fromParsed(parsed);
    }

    /// `kCGEventFlagMask*`. #493 3-c 의 `lookupAction` 이 platform 과 무관하게
    /// `Hotkey.MOD_SHIFT` 를 참조하므로 세 타입이 같은 이름을 갖는다.
    pub const MOD_SHIFT: u64 = 0x00020000;
    pub const MOD_CTRL: u64 = 0x00040000;
    pub const MOD_ALT: u64 = 0x00080000;
    pub const MOD_SUPER: u64 = 0x00100000;

    pub fn fromParsed(parsed: ParsedHotkey) MacHotkey {
        var modifiers: u64 = 0;
        if (parsed.shift) modifiers |= MOD_SHIFT;
        if (parsed.ctrl) modifiers |= MOD_CTRL;
        if (parsed.alt) modifiers |= MOD_ALT;
        if (parsed.super) modifiers |= MOD_SUPER;
        return .{
            .keycode = keycodeFromKey(parsed.key),
            .modifiers = modifiers,
            .code = if (parsed.key == .code) parsed.key.code else null,
            .label = labelFromKey(parsed.key),
        };
    }

    /// 정규화된 key → **라벨** (유니코드 코드포인트). `0` = 라벨 매칭 안 함.
    /// 무엇을 채우고 무엇을 비우는지는 `label` 필드 주석에 있다.
    fn labelFromKey(key: HotkeyKeyToken) u32 {
        return switch (key) {
            // 위치 표기는 라벨과 무관하다 — `code` 필드가 매칭을 맡는다.
            .code => 0,
            // parseHotkeyString 의 char 는 소문자 letter / digit 만이라 그대로 쓴다.
            .char => |c| c,
            .named => |n| switch (n) {
                .grave => 0x60,
                .bracket_left => 0x5B,
                .bracket_right => 0x5D,
                // #682 — `⇧⌘/` 는 라벨 `?` · 무시프트 `/` 로 와서 후자로 맞는다.
                .slash => 0x2F,
                // #873 — 라벨 (글자의 코드) 로 맞춘다.
                .semicolon => 0x3B,
                .apostrophe => 0x27,
                .comma => 0x2C,
                .period => 0x2E,
                .backslash => 0x5C,
                // #693 — `⇧⌘=` 는 라벨 `+` · 무시프트 `=` 로 와서 `shift+cmd+=` 에 맞는다.
                .equal => 0x3D,
                .minus => 0x2D,
                .plus => 0x2B,
                .backspace => 0,
                .insert => 0,
                // 나머지는 layout 무관 — keycode 로 매칭한다.
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => 0,
                .space, .tab, .escape, .@"return", .page_up, .page_down => 0,
                .arrow_left, .arrow_right, .arrow_up, .arrow_down => 0,
            },
        };
    }

    /// 정규화된 key → `kVK_*` keycode.
    fn keycodeFromKey(key: HotkeyKeyToken) u32 {
        return switch (key) {
            // macOS 는 `keycode` 자체가 물리 위치라 위치 binding 도 같은 표현이 된다
            // — sentinel 이 필요 없다. 그래서 라벨 `w` 와 `[KeyW]` 가 이 platform 에서
            // 완전히 같은 값을 낸다 (#496 항목 2 의 뿌리이기도 하다: 라벨 쪽이 live
            // layout 을 보지 않고 US 위치를 준다).
            // 파싱이 `availableOnThisPlatform` 으로 이미 거부했으므로 macOS 에서
            // null 이 여기 도달할 수 없다. 조용히 0 을 쓰면 #208 이 막던 silent
            // failure 로 되돌아가므로 값을 꾸미지 않는다.
            .code => |c| physical_key.macKeyCode(c) orelse unreachable,
            .named => |n| switch (n) {
                .f1 => 0x7A,
                .f2 => 0x78,
                .f3 => 0x63,
                .f4 => 0x76,
                .f5 => 0x60,
                .f6 => 0x61,
                .f7 => 0x62,
                .f8 => 0x64,
                .f9 => 0x65,
                .f10 => 0x6D,
                .f11 => 0x67,
                .f12 => 0x6F,
                .space => 0x31,
                .grave => 0x32,
                .tab => 0x30,
                .escape => 0x35,
                .@"return" => 0x24,
                // #493 — `kVK_PageUp` / `kVK_PageDown`. #482 의 `host/macos.zig` 가
                // 쓰는 값과 같다 (116 / 121 십진).
                .page_up => 0x74,
                .page_down => 0x79,
                // #483 — `kVK_LeftArrow` 0x7B · `RightArrow` 0x7C · `DownArrow` 0x7D · `UpArrow`
                // 0x7E. `physical_key.macKeyCode` 와 같은 값 — 위 named↔code 테스트가 맞춘다.
                .arrow_left => 0x7B,
                .arrow_right => 0x7C,
                .arrow_down => 0x7D,
                .arrow_up => 0x7E,
                // `kVK_ANSI_LeftBracket` / `..RightBracket`. `host/macos.zig` 의
                // prev/next tab 이 쓰는 값.
                .bracket_left => 0x21,
                .bracket_right => 0x1E,
                // #682 — `kVK_ANSI_Slash`.
                .slash => 0x2C,
                // #873 — `kVK_ANSI_Semicolon` · `..Quote` · `..Comma` · `..Period` · `..Backslash`
                // (`physical_key.zig` 표와 같은 값).
                .semicolon => 0x29,
                .apostrophe => 0x27,
                .comma => 0x2B,
                .period => 0x2F,
                .backslash => 0x2A,
                // #693 — `kVK_ANSI_Equal` · `..Minus` · `kVK_Delete`. `plus` 는 라벨로 맞으므로 이
                // 값은 named↔code 테스트용이다.
                .equal, .plus => 0x18,
                .minus => 0x1B,
                .backspace => 0x33,
                // #831 — `kVK_Help`. PC 키보드의 Insert 가 이 자리로 온다 (`physical_key.zig` 표).
                .insert => 0x72,
            },
            // kVK_ANSI_* — parseHotkeyString 의 char 는 소문자 letter / digit 만.
            .char => |c| switch (c) {
                'a' => 0x00,
                'b' => 0x0B,
                'c' => 0x08,
                'd' => 0x02,
                'e' => 0x0E,
                'f' => 0x03,
                'g' => 0x05,
                'h' => 0x04,
                'i' => 0x22,
                'j' => 0x26,
                'k' => 0x28,
                'l' => 0x25,
                'm' => 0x2E,
                'n' => 0x2D,
                'o' => 0x1F,
                'p' => 0x23,
                'q' => 0x0C,
                'r' => 0x0F,
                's' => 0x01,
                't' => 0x11,
                'u' => 0x20,
                'v' => 0x09,
                'w' => 0x0D,
                'x' => 0x07,
                'y' => 0x10,
                'z' => 0x06,
                '1' => 0x12,
                '2' => 0x13,
                '3' => 0x14,
                '4' => 0x15,
                '5' => 0x17,
                '6' => 0x16,
                '7' => 0x1A,
                '8' => 0x1C,
                '9' => 0x19,
                '0' => 0x1D,
                else => unreachable,
            },
        };
    }
};

fn eqIc(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

// =============================================================================
// Defaults — config 의 *모든* default 값 단일 source of truth.
//
// Win 과 Mac 에서 schema (키 set / 중첩 구조 / value type) 는 동일하고 *값* 만
// 일부 OS-specific (font.family / font.size / cell_width / line_height /
// shell). 두 OS 의 default 를 같은 struct 의 if-else 분기 + 같은 필드 순서로
// 나란히 두어서 한눈에 비교 / 편집 가능.
//
// 이 한 곳만 고치면:
//   (a) `defaultConfigToml(alloc, shell_resolved)` — Defaults 값 그대로 TOML
//       템플릿 생성. 첫 실행 시 디스크의 `config_0.json`
//       에 저장됨 + parse() 의 `validateStructure` 가 schema 검증 ground
//       truth 로 사용. shell 만 host 가 첫 실행 시점에 resolveShell 로 결정해
//       인자로 전달 (Windows 는 항상 Defaults.shell, macOS 는 $SHELL 우선).
//   (b) `Config` struct 의 field initializer 가 참조하는 `default_*` const 도
//       모두 같은 Defaults 에서 derive — disk 와 memory 가 자동 sync.
//
// 이전엔 JSON literal + `DEFAULT_FONT_FAMILIES` + `default_font_size` /
// `default_shell` 등 6+ 곳에 default 값이 흩어져 한쪽만 고치면 disk vs memory
// default 가 어긋나는 잠재 버그.
// =============================================================================

/// 세 platform 의 첫-실행 default. 같은 shape struct 라 OS 별 sub-struct 셋을
/// 분리하면 공통 값 (dock_position, width_percent, opacity_percent, theme,
/// hotkey, max_scroll_lines, ...) 까지 다 중복됨. 단일 struct + OS 별로 *진짜*
/// 다른 항목만 `if/else` 인라인.
pub const Defaults = struct {
    pub const dock_position: []const u8 = "top";
    /// percent (0..100). 실수 — 사용자 세밀 조정용 (예: 33.3, 66.7).
    pub const width_percent: f32 = 50.0;
    pub const height_percent: f32 = 100.0;
    pub const offset_percent: f32 = 100.0;
    /// JSON 은 0..100 percent (실수). 메모리 alpha (0..255 u8) 변환은
    /// default_opacity_alpha 가 처리.
    pub const opacity_percent: f32 = 100.0;
    /// cell width *ratio* — 측정된 advance 에 곱해 글자 사이 padding 조절.
    /// 1.0 = 폰트 그대로, 1.1 = 10% 더 넓음. 세 platform 공통.
    pub const cell_width_ratio: f32 = 1.0;
    /// #533 — macOS 표준을 기본으로 둔다. Option 으로 특수문자를 쓰던 사용자가
    /// 업그레이드로 그것을 잃지 않게 한다. Linux · Windows 에서는 읽히지 않는다.
    pub const macos_option_as_alt: []const u8 = "none";
    /// #656 — 선택을 끝낼 때 CLIPBOARD 에도 넣을지. 끈다 — 긁기만 해도 사용자가
    /// `Ctrl+C` 로 담아 둔 내용이 날아갔다. kitty · Alacritty · Ghostty 도 CLIPBOARD 를
    /// 덮지 않는다. Linux 의 PRIMARY (#657) 는 이 값과 상관없이 늘 쓴다.
    pub const copy_on_select: bool = false;
    pub const theme: []const u8 = "Tilda";
    /// #683 — dev 판은 끈다. 한 번 띄운 dev 판이 다음 로그인부터 릴리즈와 함께 뜨지 않게.
    /// 이미 있는 config 는 적힌 값을 따른다.
    pub const auto_start: bool = !app_id.is_dev;
    /// #900 — **로그인 자동 실행으로 뜰 때만** 숨긴다. 사람이 실행하면 늘 보인다. 예전
    /// `hidden_start = false` (이 키의 옛 이름) 는 설치한 사람이 리부팅 뒤 자동 실행을 알아채라고 둔 값이었는데,
    /// 늘 쓰는 사람에게는 로그인마다 창이 떠서 귀찮았다. 숨김을 자동 실행에만 거는 이유는
    /// `quit` 기본과 함께 쓰기 때문이다 — `exit` 로 끈 뒤 아이콘을 다시 눌렀는데 창이 안
    /// 보이면 앱이 안 켜진 것으로 읽힌다.
    pub const auto_start_hidden: bool = true;
    /// #900 — `exit` 를 치면 앱이 끝나는 것이 일반 터미널의 습관이다. v0.10.11 (#877) 이
    /// `hide` 로 바꿨다가 되돌렸다. 숨기는 쪽은 Guake · Yakuake, 끝내는 쪽은 Tilda 의 기본이다.
    pub const on_last_tab_close: []const u8 = "quit";
    /// #929 — 다른 창을 클릭하면 그 창이 앞으로 오고 터미널은 뒤에 남는다 (#195 가 세 OS 에 정한
    /// 사양). Guake · Yakuake · Tilda · iTerm2 는 "늘 위" 가 기본이라, 그쪽을 원하면 켠다.
    pub const always_on_top: bool = false;
    /// 100,000 은 다른 터미널의 10~100 배였다 (#425 조사 — 2 위 alacritty · GNOME Terminal
    /// 이 10,000 이고 중앙값은 1,000~2,000, 우리가 자리를 물려받은 Tilda 는 5,000). 그 값이
    /// `cols=120` 에서 130.5 MiB 라 앱의 `parse` 시간이 1.82 배 · `yields` 가 0 → 86 만이
    /// 됐다 (실측). 활성 작업집합이 캐시를 넘어서 생기는 비용이고 (`instructions` 는 같은데
    /// `cache-misses` 4,341 배) 로직 최적화로는 줄지 않는다. 최상위권 (ghostty 10 MB ·
    /// Windows Terminal 9,001 · GNOME Terminal · alacritty 10,000) 에 맞춘다.
    pub const max_scroll_lines: u32 = 10_000;

    /// Primary font — 단일 string. 시스템에 반드시 설치돼 있어야 함 (없으면
    /// startup 시 fatal). Windows: Cascadia Code (Win10 22H2+ / Win11 기본).
    /// macOS: Menlo (OS X 10.6+ 기본). Linux: DejaVu Sans Mono (Debian /
    /// Ubuntu / Fedora / Arch 거의 기본).
    pub const font_family: []const u8 = if (is_windows)
        "Cascadia Code"
    else if (is_macos)
        "Menlo"
    else
        "DejaVu Sans Mono";

    /// Glyph fallback chain — primary 에 글리프 없을 때 순서대로 lookup. 모두
    /// 시스템에 설치돼 있어야 함 (없으면 fatal). 한글 → 이모지 → 심볼 패턴.
    pub const glyph_fallback: []const []const u8 = if (is_windows)
        &.{ "Malgun Gothic", "Segoe UI Emoji", "Segoe UI Symbol" }
    else if (is_macos)
        &.{ "Apple SD Gothic Neo", "Apple Color Emoji", "Apple Symbols" }
    else
        &.{ "Noto Sans CJK KR", "Noto Color Emoji" };

    /// Logical font size. host 가 OS scale 을 곱한 후 raster.
    /// Linux · macOS · Windows 공통 기본값.
    /// Linux 12 / 14 는 KDE 170% fractional scale 에서 "너무 작다" 보고.
    pub const font_size_point: u8 = 15;

    /// line height ratio — 측정된 ascent+descent+leading 에 곱해 줄 높이
    /// 조절. Linux · macOS · Windows 공통 기본값.
    pub const line_height_ratio: f32 = 1.1;

    /// #527 — macOS 의 Apple font smoothing (획을 굵히는 회색 테두리). 끈다 — iTerm2
    /// (Retina 의 thin strokes) · ghostty (`font-thicken = false`) · kitty
    /// (`macos_thicken_font = 0`) 와 같은 굵기다. 켜면 Terminal.app · Alacritty 의 기본 굵기다
    /// (#157 이 이쪽이었다). 두 판을 나란히 놓고 보고 고른 값이다 (2026-10-10 사용자 결정).
    /// Linux · Windows 에서는 읽히지 않는다 (그쪽에 대응하는 스위치가 없다 — #527 본문).
    pub const macos_font_smoothing: bool = false;

    /// host 의 `resolveShell` 이 `$SHELL` env 가 비어있을 때 쓰는 fallback.
    /// 첫 실행 시 host 는 `$SHELL` (있으면) 또는 이 값을 disk JSON 에 명시.
    /// Windows 는 POSIX `$SHELL` 컨벤션 없어 무조건 cmd.exe.
    pub const shell: []const u8 = if (is_windows) "cmd.exe" else "/bin/bash";

    /// **instance N 의 기본 전역 핫키는 `F(N+1)`** ([#510](https://github.com/ensky0/tildaz/issues/510)).
    /// index 0 → `F1`, 1 → `F2`, … 9 → `F10`.
    ///
    /// 예전에는 index 와 무관한 상수 하나 (`"F1"`) 였다. config 경로 (`config_N.toml`)
    /// 와 로그 경로 (`tildaz_N.log`) 는 이미 index 파생인데 **인스턴스마다 고유해야 하는
    /// 자원 중 핫키만 상수**였다. 그래서 `tildaz --instance 1` 을 config 없이 띄우면
    /// config_0 과 **같은 `F1`** 이 적힌 파일이 생겼고, Windows 실기에서 `RegisterHotKey`
    /// 가 실패해 **앱이 아예 안 떴다** (#510).
    ///
    /// **예외 분기가 없다.** 상한이 `instances.max_config_index` (= 9) 라 index 10 은
    /// 존재할 수 없고, 표가 그 상한을 덮으므로 "핫키 없는 instance" 라는 상태 자체가
    /// 생기지 않는다. 규칙이 이 한 줄로 끝난다.
    ///
    /// **표를 `F12` 까지 채우지 않는 이유는 Windows 다.** modifier 없는 `F12` 는 전역
    /// 핫키로 등록되지 않아서 (`ERROR_HOTKEY_ALREADY_REGISTERED` — 커널 디버거가 쥐고
    /// 있다) 그 칸을 쓰면 그 index 가 기본 config 로 뜨지 못한다. 근거와 실측은
    /// `instances.max_config_index` 주석에 있다.
    ///
    /// 새로 **만드는** 파일에만 적용된다 — 이미 있는 config 는 읽은 값 그대로다.
    ///
    /// **개발 빌드는 표를 거꾸로 읽는다** (#654) — index 0 → `F10`, 1 → `F9`. 릴리즈와
    /// 개발 빌드를 나란히 띄워도 기본 키가 부딪히지 않게 하는 것이 목적이다. 같은 조합을
    /// 둘이 등록하면 **먼저 등록된 쪽만 발화하고 재등록으로 되찾지 못하므로**
    /// ([#616](https://github.com/ensky0/tildaz/issues/616) 실측), 이기고 지는 문제로 두지
    /// 않고 아예 안 만나게 한다.
    ///
    /// 두 규칙이 같은 집합 (`F1`..`F10`) 을 쓰므로 `dev i` 와 `릴리즈 (9-i)` 는 여전히
    /// 같은 키다. 가장 흔한 조합 (양쪽 다 index 0 → `F10` vs `F1`) 이 갈리는 것이 요점이고,
    /// 부딪히려면 반대쪽 끝 번호를 동시에 써야 한다.
    pub fn hotkeyFor(index: u32) []const u8 {
        std.debug.assert(index < index_hotkeys.len);
        if (app_id.is_dev) return index_hotkeys[index_hotkeys.len - 1 - index];
        return index_hotkeys[index];
    }

    /// 상한과 길이가 어긋나면 컴파일이 멈춘다 — 위 주석의 "표가 상한을 덮는다" 를
    /// 주석이 아니라 컴파일러가 지키게 한다.
    ///
    /// **`F11` · `F12` 를 여기 더하지 않는다.** 표를 늘리면 `max_config_index` 도 함께
    /// 올려야 이 검사를 통과하는데, 그러면 bare `F12` 를 쓰는 index 가 다시 생겨
    /// Windows 에서 그 인스턴스가 뜨지 못한다 (위 `hotkeyFor` 주석).
    const index_hotkeys = blk: {
        const names = [_][]const u8{
            "F1", "F2", "F3", "F4", "F5",
            "F6", "F7", "F8", "F9", "F10",
        };
        if (names.len != instances.max_config_index + 1) {
            @compileError("Defaults.hotkeyFor 의 표가 instances.max_config_index 와 어긋난다");
        }
        break :blk names;
    };
};

/// `Defaults` + host 가 첫-실행 시 결정한 `shell_resolved` 로부터 JSON 템플릿
/// 생성. 첫 실행 시 디스크의 `config_0.json`에 저장 +
/// schema 검증 (`validateStructure`) ground truth. Caller 는 반환 slice 를 free.
///
/// `shell_resolved` 는 host 의 `resolveShell` 이 OS 환경에서 결정한 값:
///   - Windows: 항상 `Defaults.shell` (= `cmd.exe`).
///   - macOS: `$SHELL` env 가 있으면 그 값, 없으면 `Defaults.shell` (= `/bin/bash`).
/// 이렇게 disk 에 명시값으로 적어두면 이후 실행은 disk 그대로 사용 — host 의
/// runtime fallback 분기 없음 (config 가 단일 source of truth).
/// 기본 config 문서 (TOML). 두 곳에서 쓴다:
///   (a) 첫 실행 시 `config_N.toml` 생성
///   (b) `parse` 의 schema 검증 — 이 문서를 파싱해 key set / 구조 / 타입의 기준으로 삼는다
///
/// 그래서 **새 필드를 추가할 때 `Defaults` 와 이 함수 두 곳만** 고치면 required key
/// 검증까지 따라온다.
///
/// #510 — `hotkey` 는 **인자로 받는다.** 예전에는 인자 없는 wrapper 가 `Defaults.hotkey`
/// 상수를 넣었고, 파일을 만드는 경로가 그 wrapper 를 부르는 바람에 **어느 index 로 띄우든
/// 같은 `F1`** 이 적혔다. 이제 기본값이 index 파생 (`Defaults.hotkeyFor`) 이라 그 wrapper
/// 는 "index 를 모르는 채 파일을 만드는" 구멍이 된다. 그래서 없앴다 — 문서를 만드는 쪽이
/// 어느 키를 적는지 항상 말해야 한다. schema 기준 문서만 index 를 안 따지므로
/// `schemaReferenceToml` 이 따로 있다.
///
/// 키 순서와 빈 줄 묶음은 의도된 것이다 (#493 결정 10) — **부르는 법 → 안에서 도는 것
/// → 언제 뜨는가 → 어떻게 보이는가 → 한계**. TOML 은 파싱이 순서와 무관하므로 순전히
/// 읽는 사람을 위한 배치다.
///
/// TOML 제약: **최상위 스칼라는 테이블 헤더보다 먼저** 와야 한다. `[window]` 뒤에
/// `theme` 을 두면 `window.theme` 으로 해석된다.
pub fn defaultConfigToml(
    allocator: std.mem.Allocator,
    shell_resolved: []const u8,
    hotkey: []const u8,
) ![]const u8 {
    var fb_buf: [1024]u8 = undefined;
    var fb_fbs: std.Io.Writer = .fixed(&fb_buf);
    const fw = &fb_fbs;
    try fw.writeAll("[");
    for (Defaults.glyph_fallback, 0..) |f, i| {
        if (i > 0) try fw.writeAll(", ");
        try fw.print("\"{s}\"", .{f});
    }
    try fw.writeAll("]");
    const glyph_fallback_toml = fb_fbs.buffered();

    const head = try allocator.print(
        \\# TildaZ config. CONFIG.md explains every setting.
        \\# To find a key's name, open "Key Identifier Tool" from the ... menu
        \\# or run `tildaz --key`.
        \\
        \\# Global hotkey. Works even when TildaZ is not focused.
        \\# A function key (F1, F2, ...) works alone.
        \\# Other keys need ctrl, alt or super (cmd on macOS): "ctrl+space".
        \\hotkey            = "{s}"
        \\
        \\# macOS, Linux: an absolute path, no arguments.
        \\# Windows: the first space ends the executable path, so arguments work.
        \\# Quote a path that has spaces: "\"C:\\Program Files\\Git\\bin\\bash.exe\""
        \\shell             = "{s}"
        \\
        \\# auto_start_hidden: start hidden when TildaZ starts at login.
        \\# Starting it yourself always shows the window.
        \\auto_start        = {}
        \\auto_start_hidden = {}
        \\
        \\# When the last tab closes. "hide": open a new shell and hide the window.
        \\# "quit": quit TildaZ.
        \\on_last_tab_close = "{s}"
        \\
        \\# true: stay on top. false: a window you click comes in front; the hotkey
        \\# brings TildaZ back. Ignored (always on top) on Hyprland, sway, COSMIC tiling.
        \\always_on_top     = {}
        \\
        \\theme             = "{s}"
        \\max_scroll_lines  = {d}
        \\
        \\[window]
        \\dock_position   = "{s}"   # top | bottom | left | right
        \\width_percent   = {d:.1}
        \\height_percent  = {d:.1}
        \\offset_percent  = {d:.1}
        \\opacity_percent = {d:.1}
        \\
        \\[font]
        \\family            = "{s}"
        \\glyph_fallback    = {s}
        \\size_point        = {d}
        \\cell_width_ratio  = {d:.1}
        \\line_height_ratio = {d:.1}
        \\# macOS only. true draws strokes a little heavier, like Terminal.app.
        \\macos_smoothing   = {}
        \\
        \\[input]
        \\# macOS only. Which Option key acts as Alt: none | both | left | right.
        \\# "none" keeps Option for typing characters such as å.
        \\macos_option_as_alt = "{s}"
        \\
        \\# true: every mouse selection replaces the clipboard.
        \\# false: copy with Ctrl+Shift+C (Cmd+C on macOS) or a right-click.
        \\copy_on_select = {}
        \\
    , .{
        hotkey,
        shell_resolved,
        Defaults.auto_start,
        Defaults.auto_start_hidden,
        Defaults.on_last_tab_close,
        Defaults.always_on_top,
        Defaults.theme,
        Defaults.max_scroll_lines,
        Defaults.dock_position,
        Defaults.width_percent,
        Defaults.height_percent,
        Defaults.offset_percent,
        Defaults.opacity_percent,
        Defaults.font_family,
        glyph_fallback_toml,
        Defaults.font_size_point,
        Defaults.cell_width_ratio,
        Defaults.line_height_ratio,
        Defaults.macos_font_smoothing,
        Defaults.macos_option_as_alt,
        Defaults.copy_on_select,
    });
    defer allocator.free(head);

    // `[keys]` 는 액션 수가 많아 별 helper 로 조립한다. **최상위 스칼라 뒤, 테이블
    // 뒤**에 온다 — TOML 은 테이블 헤더 다음의 키를 그 테이블 소속으로 읽으므로
    // 순서를 바꿀 수 없다.
    // 액션 하나가 한 줄 ~60 byte (지금 46 개) + 안내 주석 두 줄. 고정 버퍼로 충분하고
    // (이 코드베이스의 `Io.Writer.fixed` 패턴)
    // 넘치면 `writeAll` 이 오류를 낸다 — 조용히 잘리지 않는다.
    var keys_buf: [8192]u8 = undefined;
    var keys_fbs: std.Io.Writer = .fixed(&keys_buf);
    try appendKeysSection(&keys_fbs);
    const keys = keys_fbs.buffered();

    const out = try allocator.alloc(u8, head.len + keys.len);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..], keys);
    return out;
}

/// schema 검증 (`validateStructure`) 의 기준 문서. **파일로 쓰는 용도가 아니다** —
/// key set / 중첩 구조 / value type 만 보므로 `shell` 과 `hotkey` 의 *값* 은 무의미하다.
///
/// #510 — 그래서 index 를 안 받는다. 파일을 만드는 경로는 `defaultConfigToml` 을 직접
/// 부르고 그 index 의 핫키를 명시해야 한다.
pub fn schemaReferenceToml(allocator: std.mem.Allocator) ![]const u8 {
    return defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
}

// `Defaults` 의 string / float 값을 Config struct 가 보관하는 native type 으로
// 변환 (DockPosition enum / Hotkey struct / Theme pointer / alpha u8).
const default_dock_position: DockPosition = DockPosition.fromString(Defaults.dock_position) orelse unreachable;
const default_on_last_tab_close: OnLastTabClose = OnLastTabClose.fromString(Defaults.on_last_tab_close) orelse unreachable;
const default_macos_option_as_alt: MacOptionAsAlt = MacOptionAsAlt.fromString(Defaults.macos_option_as_alt) orelse unreachable;
/// JSON 은 percent (0..100, f32), 메모리는 alpha (0..255 u8). `100.0` percent → `255` alpha.
const default_opacity_alpha: u8 = @round(Defaults.opacity_percent * 255.0 / 100.0);
const default_theme: ?*const themes.Theme = themes.findTheme(Defaults.theme);
/// #510 — `Config{}` 의 field initializer 는 comptime 이라 index 를 모른다. 그래서 이
/// 값은 **index 0 의 키**이고, 파일이 없거나 못 읽어 기본값으로 떨어지는 경로는
/// `defaultOwned` 가 자기 index 의 키로 덮어쓴다.
const default_hotkey: Hotkey = Hotkey.fromString(Defaults.hotkeyFor(0)) orelse unreachable;
const default_font_size_point: u8 = Defaults.font_size_point;
const default_cell_width_ratio: f32 = Defaults.cell_width_ratio;
const default_line_height_ratio: f32 = Defaults.line_height_ratio;
const default_shell: []const u8 = Defaults.shell;

/// #719 — config 를 **`parse` 밖에서** 읽는 곳 (launcher 의 자동 시작 판정 · 단축키 동기화 · 새
/// 인스턴스의 핫키 확인) 이 쓰는 규칙. 빠진 줄 · 형이 틀린 값은 config 가 없을 때와 같은 값이다
/// (#718 과 같은 원칙). 예전에는 그 자리들이 `error.InvalidConfig` 를 냈고, launcher 는 그것을
/// `try` 로 받아 **실행 자체가 실패**했다.
pub fn autoStartOrDefault(table: *const toml.Table) bool {
    const v = table.get("auto_start") orelse return Defaults.auto_start;
    return if (v == .boolean) v.boolean else Defaults.auto_start;
}

/// #719 — 위와 같은 규칙의 `hotkey`. 읽을 수 없는 값도 그 번호의 기본 키다 — 앱 본체 (`parse`)
/// 가 그렇게 돌므로, 밖에서 읽는 쪽도 같은 키를 봐야 등록 · 중복 판정이 앱과 어긋나지 않는다.
/// 돌려주는 글자는 `table` 이나 정적 상수를 가리킨다 — 호출부가 `table` 을 풀기 전에 복사한다.
pub fn hotkeyTextOrDefault(table: *const toml.Table, index: u32) []const u8 {
    if (table.get("hotkey")) |v| {
        if (v == .string and Hotkey.fromString(v.string) != null) return v.string;
    }
    return Defaults.hotkeyFor(index);
}
/// #758 — config 파일 하나를 끝까지 읽는다. worker (`Config.load`) 와 launcher (`instances.readConfigContent`)
/// 가 같이 쓴다 — 읽는 규칙이 갈리면 같은 파일을 한쪽은 읽고 한쪽은 기본값으로 본다.
///
/// **크기 상한은 두지 않는다.** Alacritty (`fs::read_to_string`) 와 Ghostty (`Config.loadFile`) 도 두지
/// 않는다. 예전의 64 KiB 는 JSON 시절 `readToEndAlloc` 이 최대 크기를 꼭 받아야 해서 넣은 숫자였고
/// (`7c91beb`) 근거가 없었다.
///
/// 대신 **일반 파일이 아니면 읽지 않는다** (`error.NotAFile`) — Ghostty 와 같다. `config_N.toml` 이
/// `/dev/zero` 같은 장치를 가리키면 끝없이 읽게 된다. 연 파일의 종류를 보므로 링크는 따라간다.
pub fn readConfigFile(rt: Runtime, allocator: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const stat = try file.stat(rt.io);
    if (stat.kind != .file) return error.NotAFile;
    var file_reader = file.reader(rt.io, &.{});
    return file_reader.interface.allocRemaining(allocator, .unlimited);
}

/// #758 — 폰트 하나가 이 시스템에 있는가. host 마다 판정 방법이 다르고 (`resolveFonts` 주석), 판정하지
/// 못하면 `unknown` 이다 — 그때는 막지 않는다 (미설치로 오판하면 정상 폰트로도 안 뜬다).
pub const FontAvailability = enum { installed, missing, unknown };

/// #758 — 적은 주 폰트가 없을 때 떨어지는 폰트. **그 OS 에 늘 있는** 고정폭 폰트다. Linux 의
/// `monospace` 는 특정 폰트가 아니라 "이 시스템의 기본 고정폭 폰트" 를 뜻하는 fontconfig 의 별칭이라,
/// 고정폭 폰트가 하나라도 있으면 늘 무언가로 풀린다. 셋 다 Alacritty 의 기본값과 같다
/// (`extra/man/alacritty.5.scd` 의 `font.normal`).
pub const system_monospace_font: []const u8 = if (is_windows)
    "Consolas"
else if (is_macos)
    "Menlo"
else
    "monospace";

/// Internal chain = primary (Defaults.font_family) + glyph_fallback. parse 후
/// `Config.font_families` 도 같은 의미 — chain[0] 은 primary, chain[1..] 은
/// glyph fallback. host / renderer 가 보는 인터페이스는 합친 chain 한 개.
const DEFAULT_FONT_CHAIN_COUNT: u8 = @intCast(1 + Defaults.glyph_fallback.len);

fn defaultFontFamiliesArray() [MAX_FONT_FAMILIES][]const u8 {
    var arr: [MAX_FONT_FAMILIES][]const u8 = undefined;
    arr[0] = Defaults.font_family;
    for (Defaults.glyph_fallback, 0..) |fb, i| arr[i + 1] = fb;
    var i: usize = 1 + Defaults.glyph_fallback.len;
    while (i < MAX_FONT_FAMILIES) : (i += 1) arr[i] = "";
    return arr;
}

/// #493 — `[keys]` 에서 바인딩할 수 있는 액션. **`input_policy.Shortcut` 과 1:1 이
/// 아니다** — 그쪽은 런타임 dispatch 용이고 이쪽은 config 표면이다. 차이가 셋 있다:
///
///   - `switch_tab1`~`9` 는 config 에서 9 개지만 런타임은 `Shortcut.switch_tab`
///     하나 + 인덱스다. 사람이 읽는 파일에서 "몇 번 탭" 이 이름에 있어야 한다.
///   - `paste` 는 `Shortcut` 이 아니라 `Input.paste` 다 (preedit commit 정책이 달라
///     분리돼 있다). config 표면에서는 다른 단축키와 나란히 있어야 자연스럽다.
///   - `fullscreen_workarea` 는 별 `Shortcut` 이 없다 — 런타임은 `fullscreen` +
///     Shift 여부로 갈린다. config 에서는 두 동작이 별 항목이어야 각각 바인딩할 수
///     있다.
///
/// **스크롤백 (`Shift+PgUp` / `Shift+PgDn`) 은 일부러 없다.** 그것은 단축키가 아니라
/// **스크롤**이다 — `app_event.Event` 에서도 `shortcut` 이 아니라 `scroll` 범주이고,
/// 마우스 휠과 같은 자리다. 세 platform 모두 매처 밖에서 처리한다 (Linux
/// `wayland_minimal` · Windows `wndProc` · macOS `tildazKeyDown`). 마우스 스크롤을
/// 재바인딩하지 않는 것과 같은 이유로 설정 대상이 아니다.
///
/// 그래서 이 enum 이 config 의 단일 출처이고, 런타임 매핑은 3-c 단계에서 붙인다.
///
/// 이름을 바꾸면 기존 사용자 config 의 그 키가 "모르는 키" 가 된다 — 결정 8 의
/// 삭제 대상이 되므로 이름 변경은 비가산적 변경이다.
/// #493 — 액션별 기본 키.
///
/// **한 표로 세 platform 을 덮을 수 없다.** 처음엔 `cmd` 토큰이 차이를 흡수한다고
/// 적었는데 (Linux Super = Windows Win = macOS Command) 그것으로는 부족하다 —
/// macOS 는 modifier 만 다른 것이 아니라 **Shift 의 유무가 다르다.** Apple HIG 를
/// 따르는 관습이 `Cmd+T` 인데 PC 쪽은 `Ctrl+Shift+T` 다. `KEYBINDINGS.md` 의 표가
/// 그 차이를 이미 기록하고 있고, 3-c 배선에서 그 표를 그대로 재현해야 한다.
/// `cmd` 로만 치환하면 macOS 사용자의 모든 단축키가 `Control+Shift+*` 로 바뀐다.
///
/// `KeyAction` 에 variant 를 추가하면 **두 표를 다** 채워야 한다. 빠지면
/// `defaultKeysToml` 이 컴파일 시점에 잡는다 (exhaustive switch).
pub fn defaultBindings(action: KeyAction) []const []const u8 {
    return if (is_macos) macDefaultBindings(action) else pcDefaultBindings(action);
}

/// macOS 기본 bindings — `KEYBINDINGS.md` 의 macOS 열과 1:1. Apple HIG 순서
/// (`Shift+Cmd`) 를 따른다.
fn macDefaultBindings(action: KeyAction) []const []const u8 {
    return switch (action) {
        .new_tab => &.{"cmd+t"},
        .close_tab => &.{"cmd+w"},
        .prev_tab => &.{"shift+cmd+["},
        .next_tab => &.{"shift+cmd+]"},
        .switch_tab1 => &.{"cmd+1"},
        .switch_tab2 => &.{"cmd+2"},
        .switch_tab3 => &.{"cmd+3"},
        .switch_tab4 => &.{"cmd+4"},
        .switch_tab5 => &.{"cmd+5"},
        .switch_tab6 => &.{"cmd+6"},
        .switch_tab7 => &.{"cmd+7"},
        .switch_tab8 => &.{"cmd+8"},
        .switch_tab9 => &.{"cmd+9"},
        .copy => &.{"cmd+c"},
        .paste => &.{"cmd+v"},
        // #831 — Mac 키보드에는 Insert 키가 없다 (ghostty 도 macOS 에는 두지 않는다).
        .paste_selection => &.{},
        .fullscreen => &.{"cmd+enter"},
        .fullscreen_workarea => &.{"shift+cmd+enter"},
        .quit => &.{"cmd+q"},
        .reset_terminal => &.{"shift+cmd+r"},
        .show_about => &.{"shift+cmd+i"},
        .open_config => &.{"shift+cmd+p"},
        .open_log => &.{"shift+cmd+l"},
        // #682 — `⇧⌘/` (= `⌘?`) 는 macOS 의 Help 자리이고 GNOME HIG · Ptyxis 가 단축키 목록에 쓴다.
        // `K` 는 iTerm2 · Windows Terminal · WezTerm · Konsole 이 지우기에 써서 뺐다.
        .open_shortcuts => &.{"shift+cmd+/"},
        .dump_perf => &.{"shift+cmd+f12"},
        // #483 — 분할 (2026-08-27 결정): 방향키가 곧 새 pane 이 생기는 방향. `ctrl+cmd+방향키` 는 macOS 의
        // `⌃↑` / `⌃↓` (Mission Control) 와 부딪혀 사용자가 뺐고, Apple Terminal · iTerm2 의 `⌘D` 는 뜻이 없는
        // 글자라 안 쓴다. `opt+cmd+방향키` 는 시스템 기본에 없다.
        .split_left => &.{"opt+cmd+left"},
        .split_right => &.{"opt+cmd+right"},
        .split_up => &.{"opt+cmd+up"},
        .split_down => &.{"opt+cmd+down"},
        .focus_pane_left => &.{"cmd+left"},
        .focus_pane_right => &.{"cmd+right"},
        .focus_pane_up => &.{"cmd+up"},
        .focus_pane_down => &.{"cmd+down"},
        .resize_pane_left => &.{"shift+cmd+left"},
        .resize_pane_right => &.{"shift+cmd+right"},
        .resize_pane_up => &.{"shift+cmd+up"},
        .resize_pane_down => &.{"shift+cmd+down"},
        .equalize_panes => &.{"shift+cmd+0"},
        // 최대화의 Z 는 WezTerm (`Ctrl+Shift+Z`) 선례 — 세 platform 이 같은 글자.
        .zoom_pane => &.{"shift+cmd+z"},
        // #544 — pane 닫기. `⌘X` 는 시스템 잘라내기라 쓰지 않고, macOS 에서 우리가 자체로 고른
        // 글자는 예외 없이 `⇧⌘<글자>` 다 (`I` `L` `P` `R` `Z`). `⌘D` 는 iTerm2 · Terminal.app 이
        // *분할* 에 쓰는 글자라 반대 동작이 연상돼 쓰지 않는다.
        .close_pane => &.{"shift+cmd+x"},
        .find => &.{"cmd+f"},
        // #693 — 글자 크기. `⌘=` · `⌘-` · `⌘0` 은 macOS 전체의 확대 · 축소 · 실제 크기 자리다.
        // US 에서 `⌘+` 는 실제로 `⇧⌘=` 라 `shift+cmd+=` 를 따로 둔다 (kitty 도 같다). `plus` 는
        // 독일어처럼 `+` 키가 따로 있는 배열용이다.
        .increase_font_size => &.{ "cmd+=", "shift+cmd+=", "cmd+plus" },
        .decrease_font_size => &.{"cmd+-"},
        // `shift+cmd+backspace` 는 Linux · Windows 의 `ctrl+shift+backspace` 와 짝이다. `⌘0` 만 두면
        // 숫자에 Shift 가 필요한 AZERTY 에서 `⇧⌘à` 가 되어 `equalize_panes` (`shift+cmd+0`) 가
        // 먼저 가져간다. `⌘⌫` 는 macOS 의 "줄 앞까지 지우기" 라 쓰지 않는다 (ghostty 도 그 동작에 쓴다).
        .reset_font_size => &.{ "cmd+0", "shift+cmd+backspace" },
    };
}

/// Linux · Windows 기본 bindings — `KEYBINDINGS.md` 의 `Linux · Windows` 열과 1:1.
fn pcDefaultBindings(action: KeyAction) []const []const u8 {
    return switch (action) {
        .new_tab => &.{"ctrl+shift+t"},
        .close_tab => &.{"ctrl+shift+w"},
        // #760 — #482 에서 AZERTY 용으로 더했던 `ctrl+pageup` / `ctrl+pagedown` 은 뺐다
        // (2026-10-18 사용자 결정). 노트북에는 PgUp 키가 없어 (Fn+↑) 신고자도 쓰지 못했다.
        // AZERTY 는 `Alt+1`~`9` 와 위치 표기 (`ctrl+shift+[BracketLeft]`) 로 탭을 고른다.
        .prev_tab => &.{"ctrl+shift+["},
        .next_tab => &.{"ctrl+shift+]"},
        .switch_tab1 => &.{"alt+1"},
        .switch_tab2 => &.{"alt+2"},
        .switch_tab3 => &.{"alt+3"},
        .switch_tab4 => &.{"alt+4"},
        .switch_tab5 => &.{"alt+5"},
        .switch_tab6 => &.{"alt+6"},
        .switch_tab7 => &.{"alt+7"},
        .switch_tab8 => &.{"alt+8"},
        .switch_tab9 => &.{"alt+9"},
        .copy => &.{"ctrl+shift+c"},
        .paste => &.{"ctrl+shift+v"},
        // #831 — Linux 는 선택 영역 (xterm · kitty · foot · VTE), Windows 는 클립보드 (Windows
        // Terminal) 를 붙여넣는다. 둘 다 그 OS 터미널들의 Shift+Insert 와 같다.
        .paste_selection => &.{"shift+insert"},
        .fullscreen => &.{"alt+enter"},
        .fullscreen_workarea => &.{"shift+alt+enter"},
        .quit => &.{"alt+f4"},
        .reset_terminal => &.{"ctrl+shift+r"},
        .show_about => &.{"ctrl+shift+i"},
        .open_config => &.{"ctrl+shift+p"},
        .open_log => &.{"ctrl+shift+l"},
        .open_shortcuts => &.{"ctrl+shift+/"},
        .dump_perf => &.{"ctrl+shift+f12"},
        // #483 — 분할 (확정 설계 §②): 수식키가 동사, 방향키가 방향. `ctrl+alt+방향키` 와
        // `ctrl+shift+alt+방향키` 는 GNOME 이 workspace 전환 · 이동에 쓰고 있어 앱에 닿지
        // 않으므로 피했다.
        .split_left => &.{"ctrl+shift+left"},
        .split_right => &.{"ctrl+shift+right"},
        .split_up => &.{"ctrl+shift+up"},
        .split_down => &.{"ctrl+shift+down"},
        .focus_pane_left => &.{"alt+left"},
        .focus_pane_right => &.{"alt+right"},
        .focus_pane_up => &.{"alt+up"},
        .focus_pane_down => &.{"alt+down"},
        .resize_pane_left => &.{"shift+alt+left"},
        .resize_pane_right => &.{"shift+alt+right"},
        .resize_pane_up => &.{"shift+alt+up"},
        .resize_pane_down => &.{"shift+alt+down"},
        .equalize_panes => &.{"shift+alt+0"},
        .zoom_pane => &.{"ctrl+shift+z"},
        // #544 — pane 닫기. `Ctrl+<글자>` 는 터미널의 제어문자라 앱 chrome 은 `Ctrl+Shift+<글자>`
        // 한 대역이고, macOS 의 `Shift+Cmd+X` 와 같은 글자다.
        .close_pane => &.{"ctrl+shift+x"},
        .find => &.{"ctrl+shift+f"},
        // #693 — 글자 크기. kitty 기본값과 같은 묶음이다 (`kitty_mod` = `ctrl+shift`). 되돌리기가
        // `0` 이 아닌 이유: Windows 의 IME 직접 전환 단축키가 `Ctrl+Shift+0` 을 가져가 앱에 닿지
        // 않는다 (#693 Windows 실기).
        .increase_font_size => &.{ "ctrl+shift+=", "ctrl+shift+plus" },
        .decrease_font_size => &.{"ctrl+shift+-"},
        .reset_font_size => &.{"ctrl+shift+backspace"},
    };
}

/// `[keys]` 섹션 본문. 그룹 주석과 순서는 의도된 것이다 (#493 결정 10) — 파일을
/// 읽는 사람이 묶음을 알아볼 수 있어야 한다.
fn appendKeysSection(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\
        \\# Keyboard shortcuts. An action can have several keys; [] means none.
        \\# Examples: CONFIG.md and KEYBINDINGS.md.
        \\
        \\[keys]
        \\
        \\# Tabs
        \\
    );
    const groups = [_]struct { title: ?[]const u8, actions: []const KeyAction }{
        .{ .title = null, .actions = &.{ .new_tab, .close_tab, .prev_tab, .next_tab, .switch_tab1, .switch_tab2, .switch_tab3, .switch_tab4, .switch_tab5, .switch_tab6, .switch_tab7, .switch_tab8, .switch_tab9 } },
        .{ .title = "Panes", .actions = &.{ .split_left, .split_right, .split_up, .split_down, .focus_pane_left, .focus_pane_right, .focus_pane_up, .focus_pane_down, .resize_pane_left, .resize_pane_right, .resize_pane_up, .resize_pane_down, .equalize_panes, .zoom_pane, .close_pane } },
        .{ .title = "Search", .actions = &.{.find} },
        .{ .title = "Clipboard", .actions = &.{ .copy, .paste, .paste_selection } },
        .{ .title = "Window", .actions = &.{ .fullscreen, .fullscreen_workarea, .quit } },
        .{ .title = "Font size", .actions = &.{ .increase_font_size, .decrease_font_size, .reset_font_size } },
        .{ .title = "Tools", .actions = &.{ .reset_terminal, .show_about, .open_config, .open_log, .open_shortcuts, .dump_perf } },
    };
    for (groups) |g| {
        if (g.title) |t| {
            try w.writeAll("\n# ");
            try w.writeAll(t);
            try w.writeAll("\n");
        }
        for (g.actions) |a| {
            const name = a.configName();
            try w.writeAll(name);
            // 값 열을 맞춘다 — 가장 긴 이름 (`fullscreen_workarea`, 19) 기준.
            var pad: usize = 19 + 1;
            while (pad > name.len) : (pad -= 1) try w.writeAll(" ");
            try w.writeAll("= [");
            for (defaultBindings(a), 0..) |k, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("\"{s}\"", .{k});
            }
            try w.writeAll("]\n");
        }
    }
}

pub const KeyAction = enum {
    new_tab,
    close_tab,
    prev_tab,
    next_tab,
    switch_tab1,
    switch_tab2,
    switch_tab3,
    switch_tab4,
    switch_tab5,
    switch_tab6,
    switch_tab7,
    switch_tab8,
    switch_tab9,
    copy,
    paste,
    /// #831 — 선택 영역 붙여넣기. Linux 는 PRIMARY (마우스로 마지막에 긁은 글자 — 가운데
    /// 클릭과 같다, #657) 를, 선택 영역이 없는 Windows · macOS 는 클립보드를 붙여넣는다
    /// (ghostty `paste_from_selection` · WezTerm `PasteFrom` 과 같은 방식). 기본 키
    /// `shift+insert` 는 IBM CUA 에서 와 xterm 이후 거의 모든 터미널이 붙여넣기로 쓰는 키다.
    paste_selection,
    fullscreen,
    fullscreen_workarea,
    quit,
    reset_terminal,
    show_about,
    open_config,
    open_log,
    /// #682 — 단축키 문서 (`KEYBINDINGS.md`) 를 기본 브라우저로 연다. 명령 메뉴의
    /// `Keyboard Shortcuts` 와 같은 동작이다.
    open_shortcuts,
    dump_perf,
    // #483 — 화면 분할. 방향이 액션 이름에 들어 있고 `inputForAction` 이 `direction`
    // payload 로 바꾼다 — `switch_tab3` 의 인덱스와 같은 방식이다.
    /// 2026-08-27 결정 — 활성 pane 을 반씩 가르고 포커스는 새 pane 으로 간다
    /// (tmux · iTerm2 · Windows Terminal · Ghostty · vim 모두 그렇다).
    ///
    /// 2026-08-29 결정 ① — `split_left` · `split_up` 을 더해 네 방향을 다 연다. 처음에는 "왼쪽 · 위로
    /// 가르는 액션은 어느 터미널에도 기본에 없다" 를 이유로 뺐고 그 사실은 지금도 맞지만 (ghostty 는
    /// `SplitDirection` 에 `left` · `up` 이 있어도 기본 바인딩은 `right` · `down` 뿐이다), 셋을 근거로
    /// 뒤집었다. (1) `[keys]` 는 양방향 strict 라 **액션을 더하는 것 자체가 기존 config 의 부팅을
    /// 막는다** — v0.9.3 이 이미 그 대가를 치르므로 지금 넣으면 추가 비용이 0 이고, 나중에 넣으면 같은
    /// 기능 영역으로 두 번째 강제 초기화가 된다. (2) 바로 아래 `defaultBindings` 가 "수식키가 동사,
    /// 방향키가 방향" 인데 focus · resize 는 화살표 넷, split 만 둘이라 `Ctrl+Shift+←` 가 조용히 아무
    /// 일도 하지 않았다. (3) `Ctrl+Shift+→` · `↓` 를 이미 PTY 에서 가져갔으므로 `←` · `↑` 은 새로운
    /// 종류의 손해가 아니다.
    ///
    /// 왼쪽 · 위는 오른쪽 · 아래와 *모양*이 같고 **새 pane (포커스가 가는 쪽) 이 분할 노드의 first 냐
    /// second 냐**만 다르다 — `pane_layout.Direction.towardSecond()` 가 그 한 줄이다.
    ///
    /// 2026-08-29 결정 ② — 이름을 방향으로 바꾼다 (`split_vertical` → `split_right`,
    /// `split_horizontal` → `split_down`). `vertical` / `horizontal` 은 **tmux 와 iTerm2 가 정반대 뜻으로**
    /// 쓰는 낱말이라 (앞의 결정 주석이 그것을 적어 두고 있었다) 어느 쪽을 따르든 절반은 헷갈린다.
    /// 방향 이름은 그 모호함이 없고, `focus_pane_*` · `resize_pane_*` 와 낱말이 같아진다. 순서도 그
    /// 셋과 같은 `left · right · up · down` 으로 맞춘다. 릴리즈된 버전에 옛 이름이 없어 (v0.9.3 은 아직
    /// 태그 전) 이 개명은 사용자 config 에 영향이 없다.
    split_left,
    split_right,
    split_up,
    split_down,
    focus_pane_left,
    focus_pane_right,
    focus_pane_up,
    focus_pane_down,
    resize_pane_left,
    resize_pane_right,
    resize_pane_up,
    resize_pane_down,
    equalize_panes,
    zoom_pane,
    /// #544 — 활성 pane 하나만 닫는다. `close_tab` 이 탭 (그 안의 pane 전부) 을 닫으므로
    /// pane 단위 닫기는 이 액션이 맡는다. 글자 `X` 는 tmux `prefix + x` (kill pane) 선례와
    /// 앱의 `×` 글리프에서 왔다 — 형식 규칙은 `AGENTS.md` 의
    /// `# 새 단축키 기본값 고르기 — 형식 규칙` 절에 있다.
    close_pane,
    /// #646 — 버퍼 안 검색. 글자 `F` 는 Find 의 선례가 워낙 넓어 (브라우저 · 편집기 · 터미널
    /// 전부) 형식 규칙의 "선례에서 고르고 뜻 없는 글자는 안 쓴다" 를 그대로 만족한다.
    /// 다음 · 이전 매치는 **바인딩을 따로 두지 않는다** — 검색바가 열린 동안 `Enter` ·
    /// `Shift+Enter` 가 그 일을 하므로 (바가 닫혀 있으면 그 키는 평소대로 PTY 로 간다) 액션을
    /// 늘리면 `[keys]` strict 스키마의 부팅 차단 비용만 커진다.
    find,
    /// #693 — 터미널 글자 크기를 창 전체 (모든 탭 · pane) 에서 1pt 키우고 · 줄이고 · 설정값으로
    /// 되돌린다. 탭바 · 다이얼로그 글자는 그대로다. 재시작하면 설정값으로 돌아간다.
    increase_font_size,
    decrease_font_size,
    reset_font_size,

    /// config 파일에 쓰는 이름. enum tag 그대로다 — 파일과 코드가 갈라지지 않게
    /// 별 문자열 표를 두지 않는다 (#484 의 writer/matcher 교훈).
    pub fn configName(self: KeyAction) []const u8 {
        return @tagName(self);
    }
};

/// #493 3-c — 키 이벤트에서 만든 `Hotkey` 로 액션을 찾는다. **정확히 일치만** 본다.
///
/// Shift 를 무시하는 완화 조회를 두었다가 뺐다. AZERTY 처럼 숫자열에 Shift 가 필요한
/// layout 에서 `Alt+1` 이 `Alt+Shift+(&1 키)` 로 도착하는 문제를 매칭 쪽에서 풀려고
/// 했는데, 그러면
///
///   - `Shift+Alt+F4` 도 `alt+f4` (quit) 로 잡히는 등 **의도하지 않은 조합이 발동**하고,
///   - QWERTY 에서 `Shift+[` 는 keysym 이 `{` 라서 정규화 표가 따로 필요해지고,
///   - 무엇보다 "이 키가 왜 저 동작을 하는가" 를 사용자가 설명할 수 없게 된다.
///
/// layout 때문에 특정 조합을 누를 수 없다면 **그 layout 에서 다른 키로 바꾸는 것**이
/// 답이다 — `[keys]` 를 설정 가능하게 만든 이유가 그것이다.
///
/// ## 두 기준
///
/// #496 — binding 은 라벨로도 (`ctrl+shift+w`) 위치로도 (`ctrl+shift+[KeyW]`) 적을 수
/// 있고, 한 event 가 두 종류의 binding 모두와 겨뤄야 한다. 그래서 호출자는 같은
/// key event 를 **두 표현으로** 넘긴다:
///
///   - `hotkey` — 라벨 표현. platform 이 주는 keysym / vkey / keycode 로 만든다.
///     `hotkey.code` 는 **반드시 null** 이어야 한다 (event 는 binding 이 아니다).
///   - `code` — 물리 위치. Linux evdev keycode · Windows scan code · macOS keyCode 를
///     `physical_key.fromEvdev` / `..fromScanCode` / `..fromMacKeyCode` 로 옮긴 값.
///     표에 없는 키면 null 이고, 그때 위치 binding 은 아무것도 매칭하지 않는다.
///
/// binding 쪽 `code` 가 non-null 이면 위치로, null 이면 라벨로 판정한다. 한 binding 이
/// 두 기준을 동시에 갖지 않으므로 "왜 이 키가 이 동작을 했는가" 가 항상 한 가지로
/// 설명된다.
/// #493 3-c — Linux: 도착한 keysym 을 **binding 쪽 표현**으로 옮긴다.
///
/// Linux 는 세 platform 중 유일하게 **라벨 (keysym) 로 매칭한다.** 그래서 Shift 가
/// keysym 자체를 바꾸는 것이 문제가 된다: binding `ctrl+shift+c` 는 keysym `c`
/// (0x63) 로 저장되는데 실제로 도착하는 것은 `C` (0x43) 다. 예전 하드코딩 매처가
/// 두 값을 나란히 적어 (`xkb_key_c_lower, xkb_key_c_upper`) 해결하던 자리이고,
/// 그것을 규칙 하나로 옮긴 것이 이 함수다.
///
/// **Shift 비트는 건드리지 않는다.** 키 값만 무시프트 표현으로 되돌리므로
/// `ctrl+shift+c` 와 `ctrl+c` 가 여전히 다른 조합이다 — Shift 를 선택적으로 만드는
/// 완화가 아니다 (그것은 #493 에서 명시적으로 거부했다).
///
/// 수용 집합 안에서 Shift 가 값을 바꾸는 키만 다룬다. 숫자는 **일부러 빼 놓았다**:
/// QWERTY 에서 `Shift+1` 은 `exclam` 인데 그것을 `1` 로 되돌리면 `Alt+Shift+1` 이
/// 탭 전환이 되어 동작이 넓어진다. AZERTY 의 숫자 문제는 값이 아니라 Shift 비트
/// 쪽이라 `isDigitBinding` 예외가 담당한다.
pub fn normalizeLinuxKeysym(sym: u32) u32 {
    // 대문자 latin → 소문자. binding 은 항상 소문자로 저장된다
    // (`hotkeyKeyFromName` 이 정규화한다).
    if (sym >= 'A' and sym <= 'Z') return sym + 0x20;
    return switch (sym) {
        0x7b => 0x5b, // braceleft  -> bracketleft
        0x7d => 0x5d, // braceright -> bracketright
        0x7e => 0x60, // asciitilde -> grave
        else => sym,
    };
}

test "#493 3-c — Linux keysym 정규화는 값만 되돌리고 Shift 를 건드리지 않는다" {
    // 대문자 → 소문자. `ctrl+shift+c` binding 이 도착한 `C` 와 만나는 자리다.
    try std.testing.expectEqual(@as(u32, 0x63), normalizeLinuxKeysym(0x43)); // C -> c
    try std.testing.expectEqual(@as(u32, 0x77), normalizeLinuxKeysym(0x57)); // W -> w
    // Shift 가 값을 바꾸는 기호 — 예전 매처가 두 값을 나란히 적던 자리.
    try std.testing.expectEqual(@as(u32, 0x5b), normalizeLinuxKeysym(0x7b)); // { -> [
    try std.testing.expectEqual(@as(u32, 0x5d), normalizeLinuxKeysym(0x7d)); // } -> ]
    try std.testing.expectEqual(@as(u32, 0x60), normalizeLinuxKeysym(0x7e)); // ~ -> `
    // 이미 무시프트인 값은 그대로.
    try std.testing.expectEqual(@as(u32, 0x63), normalizeLinuxKeysym(0x63));
    try std.testing.expectEqual(@as(u32, 0xffbe), normalizeLinuxKeysym(0xffbe)); // F1
    // 숫자는 건드리지 않는다 — `exclam` 이 `1` 이 되면 동작이 넓어진다.
    try std.testing.expectEqual(@as(u32, 0x21), normalizeLinuxKeysym(0x21)); // ! 그대로
    try std.testing.expectEqual(@as(u32, 0x31), normalizeLinuxKeysym(0x31)); // 1 그대로
}

/// #493 3-c — `[keys]` 문법의 키 문자열 하나를 `Hotkey` 로. host 의 테스트와 설정
/// UI 가 쓴다. 실패 원인이 필요하면 `parseHotkeyString` 을 직접 쓴다 — 여기서는
/// "되면 값, 안 되면 null" 만 준다.
pub fn appBindingHotkey(text: []const u8) ?Hotkey {
    return switch (parseHotkeyString(text, .app_binding)) {
        .ok => |p| Hotkey.fromParsed(p),
        else => null,
    };
}

/// #493 3-c — config 액션을 런타임 입력으로 옮긴다. **세 host 가 이 한 표를 쓴다** —
/// host 마다 매핑을 두면 갈라진다 (#296 이 정확히 그래서 만들어졌다).
///
/// `KeyAction` 과 `input_policy.Shortcut` 이 1:1 이 아니라서 이 표가 필요하다:
///
///   - `switch_tab1`~`9` 는 config 에서 9 개, 런타임은 `switch_tab` 하나 + 인덱스다.
///     **인덱스의 출처가 액션 이름이 된다** — 예전엔 host 마다 native 키 코드에서
///     뽑았다 (macOS `keycodeToTabIndex`, Linux `sym - xkb_key_1`, Windows
///     `wParam - 0x31`). 액션을 다 펼쳐 적기로 한 결정의 값을 여기서 돌려받는다.
///   - `paste` 는 `Shortcut` 이 아니라 `Input.paste` 다 (preedit commit 정책이
///     다르다). `paste_selection` 도 같은 `Input.paste` 이고 `paste_source` 만 다르다.
/// #831 — 붙여넣을 곳. `selection` 은 Linux 의 PRIMARY 이고, 선택 영역이 없는 Windows ·
/// macOS 에서는 클립보드로 읽는다.
pub const PasteSource = enum { clipboard, selection };

pub const ActionInput = struct {
    input: input_policy.Input,
    /// #831 — `Input.paste` 일 때 어디서 붙여넣을지. 조합 확정 정책은 둘이 같다.
    paste_source: PasteSource = .clipboard,
    /// `switch_tab` 일 때 0-based 탭 인덱스. 그 외에는 null.
    tab_index: ?usize = null,
    /// #483 — `split` · `focus_pane` · `resize_pane` 일 때 방향. 그 외에는 null.
    direction: ?pane_layout.Direction = null,
    /// #693 — `font_size` 일 때 무엇을 할지. 그 외에는 null.
    font_size: ?terminal_size.Change = null,
};

pub fn inputForAction(action: KeyAction) ActionInput {
    return switch (action) {
        .new_tab => .{ .input = .{ .shortcut = .new_tab } },
        .close_tab => .{ .input = .{ .shortcut = .close_tab } },
        .prev_tab => .{ .input = .{ .shortcut = .prev_tab } },
        .next_tab => .{ .input = .{ .shortcut = .next_tab } },
        .switch_tab1 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 0 },
        .switch_tab2 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 1 },
        .switch_tab3 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 2 },
        .switch_tab4 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 3 },
        .switch_tab5 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 4 },
        .switch_tab6 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 5 },
        .switch_tab7 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 6 },
        .switch_tab8 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 7 },
        .switch_tab9 => .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 8 },
        .copy => .{ .input = .{ .shortcut = .copy } },
        .paste => .{ .input = .paste },
        .paste_selection => .{ .input = .paste, .paste_source = .selection },
        .fullscreen => .{ .input = .{ .shortcut = .fullscreen } },
        .fullscreen_workarea => .{ .input = .{ .shortcut = .fullscreen_workarea } },
        .quit => .{ .input = .{ .shortcut = .quit } },
        .reset_terminal => .{ .input = .{ .shortcut = .reset_terminal } },
        .show_about => .{ .input = .{ .shortcut = .show_about } },
        .open_config => .{ .input = .{ .shortcut = .open_config } },
        .open_log => .{ .input = .{ .shortcut = .open_log } },
        .open_shortcuts => .{ .input = .{ .shortcut = .open_shortcuts } },
        .dump_perf => .{ .input = .{ .shortcut = .dump_perf } },
        .split_left => .{ .input = .{ .shortcut = .split }, .direction = .left },
        .split_right => .{ .input = .{ .shortcut = .split }, .direction = .right },
        .split_up => .{ .input = .{ .shortcut = .split }, .direction = .up },
        .split_down => .{ .input = .{ .shortcut = .split }, .direction = .down },
        .focus_pane_left => .{ .input = .{ .shortcut = .focus_pane }, .direction = .left },
        .focus_pane_right => .{ .input = .{ .shortcut = .focus_pane }, .direction = .right },
        .focus_pane_up => .{ .input = .{ .shortcut = .focus_pane }, .direction = .up },
        .focus_pane_down => .{ .input = .{ .shortcut = .focus_pane }, .direction = .down },
        .resize_pane_left => .{ .input = .{ .shortcut = .resize_pane }, .direction = .left },
        .resize_pane_right => .{ .input = .{ .shortcut = .resize_pane }, .direction = .right },
        .resize_pane_up => .{ .input = .{ .shortcut = .resize_pane }, .direction = .up },
        .resize_pane_down => .{ .input = .{ .shortcut = .resize_pane }, .direction = .down },
        .equalize_panes => .{ .input = .{ .shortcut = .equalize_panes } },
        .zoom_pane => .{ .input = .{ .shortcut = .zoom_pane } },
        .close_pane => .{ .input = .{ .shortcut = .close_pane } },
        .find => .{ .input = .{ .shortcut = .find } },
        .increase_font_size => .{ .input = .{ .shortcut = .font_size }, .font_size = .increase },
        .decrease_font_size => .{ .input = .{ .shortcut = .font_size }, .font_size = .decrease },
        .reset_font_size => .{ .input = .{ .shortcut = .font_size }, .font_size = .reset },
    };
}

/// #496 1-a — 이 binding 이 **라틴 fallback 후보인가.**
///
/// 비라틴 layout (키릴 · 그리스 · 아랍 ...) 에서는 그 자판의 어느 키도 라틴 글자를
/// 내지 않으므로 `ctrl+shift+w` 가 영원히 발동하지 않는다. 그럴 때 **US 자판에서 그
/// 글자가 있던 자리**로 대신 매칭해 준다 — GTK · i3 · sway · VS Code 가 하는 것과 같다.
///
/// 후보 조건은 **layout 에 따라 달라지는 라벨**이라는 것이다:
///
///   - 위치로 적은 binding 은 후보가 아니다 (이미 layout 무관하다).
///   - `F1` · `PageUp` 처럼 layout 과 무관한 named 키는 후보가 아니다 — 어느 자판에나
///     그 키가 있으므로 라벨 매칭이 실패할 이유가 없다.
///   - 글자 · 숫자 · `` ` `` · `[` · `]` 만 후보다.
///
/// **실제로 fallback 을 만들지는 호출자가 정한다** — 현재 keymap 이 그 글자를 낼 수
/// 있으면 만들지 않는다. 그것이 중요하다: AZERTY 는 `w` 를 낼 수 있으므로 fallback 이
/// 생기지 않고, 따라서 `Z` 라 인쇄된 키 (US `w` 자리) 가 `close_tab` 을 발동시키지
/// **않는다.** 무조건 두 번째 pass 를 돌리면 그 layout 에서 한 동작에 키가 둘 생긴다.
pub const FallbackCandidate = struct {
    /// 이 binding 이 기다리는 라벨. 호출자가 "지금 layout 이 이 글자를 낼 수 있나"
    /// 를 물어볼 값이다. Linux 에서는 keysym, **macOS 에서는 `MacHotkey.label`**
    /// 이고 라틴 글자 범위에서는 둘이 같은 값 (ASCII) 이라 이름을 나누지 않았다.
    keysym: u32,
    /// 그 글자가 US 자판에서 있던 자리.
    code: PhysicalCode,
};

pub fn fallbackCandidate(hotkey: Hotkey) ?FallbackCandidate {
    // Windows 는 fallback 이 필요 없다 — 비라틴 layout DLL 이 물리 위치에 라틴 VK 를
    // 배정하므로 (`KBDRU` 의 scancode 0x11 → `VK_W`) OS 가 이미 해 준다.
    //
    // **macOS 는 #496 항목 2 부터 필요하다.** 그전에는 `kVK_ANSI_*` (위치) 로
    // 매칭해서 키릴에서도 그냥 동작했지만, 라벨 매칭으로 바꾸면 키릴 · 한글처럼
    // **라틴 글자를 한 자도 못 내는 layout** 에서 글자 단축키가 전부 죽는다
    // (실측: `ru` · 2-Set Korean 모두 라틴 0 개). Linux 와 같은 fallback 이 그것을 막는다.
    if (is_windows) return null;
    if (hotkey.code != null) return null;
    const label = if (is_macos) hotkey.label else hotkey.keysym;
    // macOS 의 `label == 0` 은 "라벨로 매칭하지 않는 키" (`F1` 등) 다 — layout 과
    // 무관하므로 fallback 도 필요 없다.
    if (label == 0) return null;
    const code = usPositionForKeysym(label) orelse return null;
    return .{ .keysym = label, .code = code };
}

/// keysym → US 자판에서 그 글자가 있던 자리. `LinuxHotkey.keysymFromKey` 의 역방향
/// 이고 **char 계열만** 다룬다 (named 키는 layout 무관이라 fallback 이 필요 없다).
fn usPositionForKeysym(keysym: u32) ?PhysicalCode {
    var name_buf: [8]u8 = undefined;
    if (keysym >= 'a' and keysym <= 'z') {
        const name = std.mem.print(&name_buf, "Key{c}", .{std.ascii.toUpper(@intCast(keysym))}) catch return null;
        return physical_key.fromName(name);
    }
    if (keysym >= '0' and keysym <= '9') {
        const name = std.mem.print(&name_buf, "Digit{c}", .{@as(u8, @intCast(keysym))}) catch return null;
        return physical_key.fromName(name);
    }
    return switch (keysym) {
        0x60 => .backquote,
        0x5b => .bracket_left,
        0x5d => .bracket_right,
        0x2f => .slash,
        0x3b => .semicolon,
        0x27 => .quote,
        0x2c => .comma,
        0x2e => .period,
        0x5c => .backslash,
        // #693 — `plus` 는 넣지 않는다. US 에서 Shift 가 필요한 값이라 자리만으로는 같은 키가 아니다.
        0x3d => .equal,
        0x2d => .minus,
        else => null,
    };
}

/// #496 1-a — 라벨 조회가 실패했을 때 **대체 위치**로 한 번 더 본다.
///
/// `fallbacks` 는 `bindings` 와 **같은 인덱스**다. non-null 인 항목만 2 차 pass 의
/// 대상이고, 그것은 호출자가 "이 라벨은 현재 keymap 으로 낼 수 없다" 고 판정한
/// binding 뿐이다 (`fallbackCandidate` 주석 참고).
///
/// 순서가 중요하다 — **라벨이 먼저다.** 라벨로 잡히는 event 가 fallback 때문에 다른
/// 액션이 되면 사용자가 설명할 수 없다.
pub fn lookupActionWithFallback(
    bindings: []const KeyBinding,
    fallbacks: []const ?PhysicalCode,
    hotkey: Hotkey,
    code: ?PhysicalCode,
) ?KeyAction {
    if (lookupAction(bindings, hotkey, code)) |action| return action;
    const got = code orelse return null;
    for (bindings, 0..) |b, i| {
        if (i >= fallbacks.len) break;
        const want = fallbacks[i] orelse continue;
        if (want != got) continue;
        // modifier 규칙은 1 차 pass 와 같다 — 숫자 예외까지 포함해서다 (#482).
        const shift_bit: @TypeOf(hotkey.modifiers) = Hotkey.MOD_SHIFT;
        const mods_match = b.hotkey.modifiers == hotkey.modifiers or
            (isDigitBinding(b.hotkey) and b.hotkey.modifiers == (hotkey.modifiers & ~shift_bit));
        if (mods_match) return b.action;
    }
    return null;
}

/// #693 — 이 platform 에서 **같은 조합**으로 풀린 binding 이 이미 있으면 그것. config 를 읽는
/// `placeBinding` 과 기본값을 채우는 `fillDefaultKeyBindings` 가 함께 쓴다 — 두 길의 결과가 갈리지 않게.
///
/// 같은 글자가 platform 마다 다르게 풀리므로 이 판정은 config 글자가 아니라 풀린 값으로 한다.
/// Windows 는 `=` 와 `plus` 가 둘 다 `VK_OEM_PLUS` 라 `ctrl+shift+=` · `ctrl+shift+plus` 가 같은
/// 조합이고, Linux 는 keysym 이, macOS 는 라벨이 둘을 가른다. config 에 적는 글자는 세 platform 이 같다.
fn bindingWithHotkey(bindings: []const KeyBinding, hotkey: Hotkey) ?KeyBinding {
    for (bindings) |b| {
        if (std.meta.eql(b.hotkey, hotkey)) return b;
    }
    return null;
}

/// #483 6단계 — **Shift 를 적은 라벨 binding 은 무시프트 값으로도 맞는다.** `shift+alt+0` 은 "Shift 를 누른 채
/// `0` 키" 라는 뜻인데, 라벨은 Shift 가 반영된 글자라 US 에서는 `)` (Linux keysym `parenright` · macOS
/// `charactersByApplyingModifiers:`) 가 도착해 `0` 과 영영 만나지 못했다 — `⇧⌘0` 균등 · `⇧⌘[` 이전 탭이 macOS 에서,
/// `shift+alt+0` 이 Linux 실제 키보드에서 죽어 있던 원인 (2026-08-27 실기). AZERTY 는 `⇧+à` 가 `0` 을 내므로 라벨이
/// 바로 맞고, 이 규칙은 그때 아무 일도 하지 않는다. 두 조건으로 좁혀 #493 이 거부한 "동작 넓어짐" 은 없다:
/// binding 에 Shift 가 **적혀 있고**, 수식키가 **정확히** 같을 때만 (숫자 예외 없이). 그래서 US 의 `Alt+Shift+1`
/// (`!`, 무시프트 `1`) 은 `alt+1` 에 걸리지 않는다. Windows 는 VK 가 Shift 무관이라 `unshifted` 가 늘 0 이다.
pub fn lookupAction(bindings: []const KeyBinding, hotkey: Hotkey, code: ?PhysicalCode) ?KeyAction {
    std.debug.assert(hotkey.code == null);
    for (bindings) |b| {
        const exact_mods = b.hotkey.modifiers == hotkey.modifiers;
        const mods_match = exact_mods or
            (isDigitBinding(b.hotkey) and
                b.hotkey.modifiers == (hotkey.modifiers & ~@as(@TypeOf(hotkey.modifiers), Hotkey.MOD_SHIFT)));
        if (!mods_match) continue;
        const try_unshifted = exact_mods and hotkey.unshifted != 0 and (b.hotkey.modifiers & Hotkey.MOD_SHIFT) != 0;
        if (b.hotkey.code) |want| {
            // 위치 binding — 자리가 일치해야 한다. 라벨 쪽 값 (keysym / vkey /
            // keycode) 은 보지 않는다.
            const got = code orelse continue;
            if (got == want) return b.action;
            continue;
        }
        if (is_macos) {
            // #496 항목 2 — macOS 는 binding 마다 비교 대상이 갈린다.
            //
            //   `label != 0`  라벨 binding (`w` · `` ` ``). **이벤트가 실제로 낸
            //                 글자**와 비교한다. 그래서 AZERTY 에서는 `W` 라 인쇄된
            //                 키가, US 에서는 같은 자리가 걸린다.
            //   `label == 0`  layout 무관 키 (`F1` · `space` …). keycode 로 본다.
            //
            // 이벤트가 라벨을 못 낸 경우 (modifier 키 · function 키) `hotkey.label`
            // 이 0 이라 라벨 binding 에 걸리지 않는다 — 그게 맞다.
            //
            // 다른 두 platform 처럼 `modifiersAside` 하나로 비교할 수 없다. 그쪽은
            // 라벨 값 하나 (keysym / vkey) 로 모든 키를 표현하지만 macOS 의 `keycode`
            // 는 위치라서, 라벨과 위치를 같은 칸에 넣을 수 없다.
            if (b.hotkey.label != 0) {
                if (hotkey.label != 0 and hotkey.label == b.hotkey.label) return b.action;
                if (try_unshifted and hotkey.unshifted == b.hotkey.label) return b.action;
            } else if (hotkey.keycode == b.hotkey.keycode) {
                return b.action;
            }
            continue;
        }
        if (b.hotkey.code == null and hotkey.code == null) {
            if (modifiersAside(b.hotkey) == modifiersAside(hotkey)) return b.action;
            if (try_unshifted and modifiersAside(b.hotkey) == hotkey.unshifted) return b.action;
        }
    }
    return null;
}

test "#483 6단계 — Shift 를 적은 binding 은 무시프트 값으로도 맞는다 (⇧⌘0 · ⇧⌘[ · shift+alt+0), Shift 없는 binding 은 넓어지지 않는다" {
    var buf: [8]KeyBinding = undefined;
    var n: usize = 0;
    const add = struct {
        fn f(b: []KeyBinding, count: *usize, text: []const u8, action: KeyAction) !void {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => return error.TestUnexpectedResult,
            };
            b[count.*] = .{ .hotkey = Hotkey.fromParsed(parsed), .action = action };
            count.* += 1;
        }
    }.f;
    if (is_macos) {
        try add(&buf, &n, "shift+cmd+0", .equalize_panes);
        try add(&buf, &n, "shift+cmd+[", .prev_tab);
        try add(&buf, &n, "cmd+1", .switch_tab1);
        const bindings = buf[0..n];
        const sc: u64 = Hotkey.MOD_SHIFT | Hotkey.MOD_SUPER;
        // US: ⇧⌘0 은 라벨 `)` 로 도착 — 무시프트 `0` 으로 맞는다.
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .keycode = 29, .label = ')', .unshifted = '0', .modifiers = sc }, null).?);
        // US: ⇧⌘[ 은 `{` — 무시프트 `[`.
        try std.testing.expectEqual(KeyAction.prev_tab, lookupAction(bindings, .{ .keycode = 33, .label = '{', .unshifted = '[', .modifiers = sc }, null).?);
        // AZERTY: ⇧+à 가 `0` 을 내므로 라벨이 바로 맞는다 (unshifted 는 비-ASCII 라 0).
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .keycode = 29, .label = '0', .unshifted = 0, .modifiers = sc }, null).?);
        // 넓어지지 않는다: US 의 ⇧⌘1 (`!`, 무시프트 `1`) 은 Shift 없는 `cmd+1` 에 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .keycode = 18, .label = '!', .unshifted = '1', .modifiers = sc }, null) == null);
        // Shift 없이 누른 ⌘0 은 `shift+cmd+0` 에 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .keycode = 29, .label = '0', .unshifted = '0', .modifiers = Hotkey.MOD_SUPER }, null) == null);
    } else if (is_windows) {
        try add(&buf, &n, "shift+alt+0", .equalize_panes);
        const bindings = buf[0..n];
        // VK 는 Shift 무관 — 예전부터 맞았고 unshifted 는 0.
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .vkey = '0', .modifiers = Hotkey.MOD_SHIFT | Hotkey.MOD_ALT }, null).?);
    } else {
        try add(&buf, &n, "shift+alt+0", .equalize_panes);
        try add(&buf, &n, "alt+1", .switch_tab1);
        const bindings = buf[0..n];
        const sa: u32 = Hotkey.MOD_SHIFT | Hotkey.MOD_ALT;
        // US: Shift+Alt+0 은 keysym `parenright` (0x29) — 무시프트 `0`.
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .keysym = 0x29, .unshifted = '0', .modifiers = sa }, null).?);
        // 넓어지지 않는다: Alt+Shift+1 (`exclam`, 무시프트 `1`) 은 `alt+1` 에 걸리지 않는다 (#493 결정 유지).
        try std.testing.expect(lookupAction(bindings, .{ .keysym = 0x21, .unshifted = '1', .modifiers = sa }, null) == null);
    }
}

test "#682 — `/` 는 `[` 와 같은 규칙이다 · `Ctrl+Shift+/` 는 맞고 `Ctrl+/` 는 걸리지 않는다" {
    var buf: [4]KeyBinding = undefined;
    var n: usize = 0;
    const add = struct {
        fn f(b: []KeyBinding, count: *usize, text: []const u8, action: KeyAction) !void {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => return error.TestUnexpectedResult,
            };
            b[count.*] = .{ .hotkey = Hotkey.fromParsed(parsed), .action = action };
            count.* += 1;
        }
    }.f;
    // 전역 hotkey 로는 받지 않는다 — 데스크톱 등록 이름을 확인하지 않았다.
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+/", .global_hotkey));
    // 글자를 내는 키라 modifier 가 필요하다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("/", .app_binding));

    if (is_macos) {
        try add(&buf, &n, "shift+cmd+/", .open_shortcuts);
        const bindings = buf[0..n];
        // US: ⇧⌘/ 는 라벨 `?` · 무시프트 `/` 로 온다.
        try std.testing.expectEqual(KeyAction.open_shortcuts, lookupAction(bindings, .{ .keycode = 0x2C, .label = '?', .unshifted = '/', .modifiers = Hotkey.MOD_SHIFT | Hotkey.MOD_SUPER }, null).?);
        // ⌘/ 는 수식키가 달라 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .keycode = 0x2C, .label = '/', .unshifted = '/', .modifiers = Hotkey.MOD_SUPER }, null) == null);
    } else if (is_windows) {
        try add(&buf, &n, "ctrl+shift+/", .open_shortcuts);
        const bindings = buf[0..n];
        const vk_oem_2: u32 = 0xBF;
        try std.testing.expectEqual(KeyAction.open_shortcuts, lookupAction(bindings, .{ .vkey = vk_oem_2, .modifiers = Hotkey.MOD_CTRL | Hotkey.MOD_SHIFT }, null).?);
        // Ctrl+/ (readline undo) — 같은 VK 지만 수식키가 달라 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .vkey = vk_oem_2, .modifiers = Hotkey.MOD_CTRL }, null) == null);
    } else {
        try add(&buf, &n, "ctrl+shift+/", .open_shortcuts);
        const bindings = buf[0..n];
        // US: Ctrl+Shift+/ 는 keysym `question` · 무시프트 `slash`.
        try std.testing.expectEqual(KeyAction.open_shortcuts, lookupAction(bindings, .{ .keysym = 0x3f, .unshifted = 0x2f, .modifiers = Hotkey.MOD_CTRL | Hotkey.MOD_SHIFT }, null).?);
        // Ctrl+/ 는 수식키가 달라 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .keysym = 0x2f, .modifiers = Hotkey.MOD_CTRL }, null) == null);
    }
}

test "#693 — 기호 키는 글자와 이름 둘 다 받고 (`+` 는 이름만) 글자 크기 기본값이 세 OS 에서 맞는다" {
    // 적는 법 — 글자와 이름이 같은 키다. `+` 는 구분자라 이름 `plus` 로만.
    const same = [_][2][]const u8{
        .{ "ctrl+=", "ctrl+equal" },       .{ "ctrl+-", "ctrl+minus" }, .{ "ctrl+/", "ctrl+slash" },
        .{ "ctrl+[", "ctrl+bracketleft" }, .{ "ctrl+`", "ctrl+grave" },
    };
    for (same) |pair| {
        const a = switch (parseHotkeyString(pair[0], .app_binding)) {
            .ok => |v| v,
            else => return error.TestUnexpectedResult,
        };
        const b = switch (parseHotkeyString(pair[1], .app_binding)) {
            .ok => |v| v,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(std.meta.eql(a, b));
    }
    try std.testing.expect(parseHotkeyString("ctrl+plus", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+backspace", .app_binding) == .ok);
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+shift++", .app_binding));
    // 글자를 내거나 PTY 로 바이트를 보내는 키라 modifier 가 필요하다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("=", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("backspace", .app_binding));
    // 전역 hotkey 로는 받지 않는다 — 데스크톱 등록 이름을 확인하지 않았다 (`/` 와 같다).
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+=", .global_hotkey));
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+plus", .global_hotkey));

    // 기본 바인딩 전체를 올린다 — 다른 액션이 같은 이벤트를 먼저 잡지 않는지도 함께 본다.
    var buf: [MAX_KEY_BINDINGS]KeyBinding = undefined;
    var n: usize = 0;
    for (std.enums.values(KeyAction)) |action| {
        for (defaultBindings(action)) |text| {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => return error.TestUnexpectedResult,
            };
            buf[n] = .{ .hotkey = Hotkey.fromParsed(parsed), .action = action };
            n += 1;
        }
    }
    const bindings = buf[0..n];
    const up = KeyAction.increase_font_size;
    const down = KeyAction.decrease_font_size;
    const reset = KeyAction.reset_font_size;

    if (is_macos) {
        const cmd = Hotkey.MOD_SUPER;
        const shift_cmd = Hotkey.MOD_SHIFT | Hotkey.MOD_SUPER;
        // US: ⌘= · ⌘+ (= ⇧⌘=, 라벨 `+` · 무시프트 `=`) · ⌘- · ⌘0.
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .keycode = 0x18, .label = '=', .unshifted = '=', .modifiers = cmd }, null).?);
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .keycode = 0x18, .label = '+', .unshifted = '=', .modifiers = shift_cmd }, null).?);
        try std.testing.expectEqual(down, lookupAction(bindings, .{ .keycode = 0x1B, .label = '-', .unshifted = '-', .modifiers = cmd }, null).?);
        try std.testing.expectEqual(reset, lookupAction(bindings, .{ .keycode = 0x1D, .label = '0', .unshifted = '0', .modifiers = cmd }, null).?);
        // 독일어: `+` 키가 따로 있다 (US `]` 자리) — `cmd+plus` 가 라벨로 맞는다.
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .keycode = 0x1E, .label = '+', .unshifted = '+', .modifiers = cmd }, null).?);
        // ⇧⌘0 은 균등이 그대로 갖는다.
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .keycode = 0x1D, .label = ')', .unshifted = '0', .modifiers = shift_cmd }, null).?);
        // AZERTY: ⌘0 은 ⇧⌘à 라 균등이 가져간다 — 그래서 ⇧⌘⌫ 가 되돌리기를 맡는다 (keycode 로 맞는다).
        try std.testing.expectEqual(KeyAction.equalize_panes, lookupAction(bindings, .{ .keycode = 0x1D, .label = '0', .unshifted = 0, .modifiers = shift_cmd }, null).?);
        try std.testing.expectEqual(reset, lookupAction(bindings, .{ .keycode = 0x33, .modifiers = shift_cmd }, null).?);
        // ⌘⌫ (줄 앞까지 지우기) 는 비워 둔다.
        try std.testing.expect(lookupAction(bindings, .{ .keycode = 0x33, .modifiers = cmd }, null) == null);
    } else if (is_windows) {
        const cs = Hotkey.MOD_CTRL | Hotkey.MOD_SHIFT;
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .vkey = 0xBB, .modifiers = cs }, null).?); // VK_OEM_PLUS
        try std.testing.expectEqual(down, lookupAction(bindings, .{ .vkey = 0xBD, .modifiers = cs }, null).?); // VK_OEM_MINUS
        try std.testing.expectEqual(reset, lookupAction(bindings, .{ .vkey = 0x08, .modifiers = cs }, null).?); // VK_BACK
        // Ctrl+Shift+0 은 묶지 않는다 — IME 직접 전환이 가져가는 자리다 (#693 Windows 실기).
        try std.testing.expect(lookupAction(bindings, .{ .vkey = 0x30, .modifiers = cs }, null) == null);
        // Ctrl+- (^_, readline undo) 는 수식키가 달라 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .vkey = 0xBD, .modifiers = Hotkey.MOD_CTRL }, null) == null);
    } else {
        const cs = Hotkey.MOD_CTRL | Hotkey.MOD_SHIFT;
        // US: Ctrl+Shift+= 는 keysym `plus` · 무시프트 `equal`, Ctrl+Shift+- 는 `underscore` · `minus`.
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .keysym = 0x2b, .unshifted = 0x3d, .modifiers = cs }, null).?);
        try std.testing.expectEqual(down, lookupAction(bindings, .{ .keysym = 0x5f, .unshifted = 0x2d, .modifiers = cs }, null).?);
        try std.testing.expectEqual(reset, lookupAction(bindings, .{ .keysym = 0xff08, .unshifted = 0xff08, .modifiers = cs }, null).?);
        // 독일어: `+` 키의 Shift 값은 `asterisk` · 무시프트 `plus` — `ctrl+shift+plus` 가 맞는다.
        try std.testing.expectEqual(up, lookupAction(bindings, .{ .keysym = 0x2a, .unshifted = 0x2b, .modifiers = cs }, null).?);
        // Ctrl+- (^_) 는 수식키가 달라 걸리지 않는다.
        try std.testing.expect(lookupAction(bindings, .{ .keysym = 0x2d, .modifiers = Hotkey.MOD_CTRL }, null) == null);
    }
}

/// modifier 를 뺀 라벨 쪽 키 값. `std.meta.eql` 로 통째로 비교하면 Shift 예외를
/// 표현할 수 없어 (아래) 키 값만 따로 꺼낸다.
fn modifiersAside(h: Hotkey) u32 {
    if (is_windows) return h.vkey;
    // macOS 는 위의 `lookupAction` 이 먼저 갈라져서 여기 오지 않는다 (#496 항목 2).
    // 값을 남겨 두는 것은 `Hotkey` 가 comptime 으로 갈리는 타입이라 세 분기가 다
    // 컴파일되어야 하기 때문이다.
    if (is_macos) return h.keycode;
    return h.keysym;
}

/// #482 — **숫자 binding 은 Shift 를 무시한다.** 일반 규칙이 아니라 숫자에만 두는
/// 좁은 예외이고, 이유가 layout 에 있다: AZERTY (fr) 등에서 숫자열은 **Shift 를
/// 눌러야 숫자가 나온다** (무시프트는 `&é"'(-è_çà`). 그래서 `Alt+1` 이 그 layout
/// 에서 항상 `Alt+Shift+1` 로 도착하고, 엄격히 비교하면 인덱스 탭 전환이 그
/// layout 에서 아예 동작하지 않는다.
///
/// **이것은 동작 확대가 아니다** — 3-c 이전의 세 host 가 이미 그렇게 동작했다.
/// Windows 는 `wParam >= 0x31 and wParam <= 0x39` 로 Shift 를 아예 보지 않았고
/// (`window.zig`), macOS 는 `keycodeToTabIndex(kc) != null` 로 역시 보지 않았으며
/// (`host/macos.zig`), Linux 도 #482 에서 `!shift` 요구를 걷어냈다. 그 셋을 한 규칙
/// (`lookupAction`) 으로 모을 때 이 예외를 빼면 세 platform 모두 AZERTY 에서
/// 퇴행한다. 세 곳의 하드코딩은 3-c 에서 사라졌고 근거만 여기 남는다.
///
/// QWERTY 에는 영향이 없다: 그쪽에서 `Alt+Shift+1` 은 keysym 이 `exclam` 이라
/// 라벨 비교 자체가 실패한다. Windows / macOS 는 위치 기반이어서 오늘도 잡히므로
/// 역시 변화가 없다.
fn isDigitBinding(h: Hotkey) bool {
    if (h.code) |c| {
        return switch (c) {
            .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9 => true,
            else => false,
        };
    }
    // 라벨 쪽은 platform 값에서 되짚는다 — 세 표 모두 숫자를 ASCII 그대로 (Linux
    // keysym · Windows vkey) 쓰거나 `kVK_ANSI_0`~`9` 로 쓴다.
    const v = modifiersAside(h);
    if (is_macos) return physical_key.fromMacKeyCode(v) != null and switch (physical_key.fromMacKeyCode(v).?) {
        .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9 => true,
        else => false,
    };
    return v >= '0' and v <= '9';
}

/// 한 액션에 키를 여러 개 줄 수 있다 (결정 3). 런타임 조회 방향은 **키 → 액션**
/// 이므로 (키 이벤트를 받아 "무슨 액션인가" 를 묻는다) 평면 배열로 보관한다.
pub const KeyBinding = struct {
    hotkey: Hotkey,
    action: KeyAction,
    /// #682 — 사용자가 적은 형태 그대로 (수식키 + 키 토큰). 명령 메뉴 글자를 만드는 데
    /// 쓴다 — platform 값 (`keysym` · `vkey` · `keycode`) 에서 되짚으면 `/` · `[` · 방향키처럼
    /// 이름표에 없는 키가 빠진다. 테스트가 직접 만든 binding 은 null 이다.
    parsed: ?ParsedHotkey = null,
};

/// #682 — binding 하나의 메뉴 표기. 규칙:
/// - 수식키 순서 — macOS 는 Apple HIG 순 (`Control` `Option` `Shift` `Cmd`),
///   Linux · Windows 는 `Ctrl` `Shift` `Alt` `Super` (KEYBINDINGS.md 표기와 같다).
/// - 글자는 대문자, `enter` 는 `Enter`, 방향키는 기호 (`←`) — 두 방향을 한 줄에 담아야
///   해서 폭이 빠듯하고, 키캡 모양 그대로라 빨리 읽힌다.
/// - 키만 적는다. 마우스 경로 (`Drag /`) 는 붙이지 않는다 (2026-09-16 사용자 결정).
pub fn bindingDisplay(buf: []u8, parsed: ParsedHotkey, macos: bool) []const u8 {
    var fbs: std.Io.Writer = .fixed(buf);
    const w = &fbs;
    // #874 — 이름과 순서가 config 글자와 같다 (`writeModifierPrefix`). 첫 글자만 대문자다.
    const Part = struct { on: bool, text: []const u8 };
    const parts = [_]Part{
        .{ .on = parsed.ctrl, .text = "Ctrl+" },
        .{ .on = parsed.shift, .text = "Shift+" },
        .{ .on = parsed.alt, .text = if (macos) "Opt+" else "Alt+" },
        .{ .on = parsed.super, .text = if (macos) "Cmd+" else "Super+" },
    };
    for (parts) |part| {
        if (part.on) w.writeAll(part.text) catch return "";
    }
    switch (parsed.key) {
        .char => |c| w.writeByte(std.ascii.toUpper(c)) catch return "",
        .named => |n| writeDisplayKeyName(w, configKeyName(n)) catch return "",
        // 위치 표기는 사용자가 적은 이름 그대로 (`[KeyW]`) — 무엇을 눌러야 하는지가
        // layout 에 달려 있어 글자 하나로 줄이면 틀린 안내가 될 수 있다.
        // 낱말 별칭이 있는 자리는 낱말로 보인다 (`Home` · `F13` — #873).
        .code => |code| if (positionWord(code)) |word| {
            writeDisplayKeyName(w, word.name) catch return "";
        } else {
            w.print("[{s}]", .{physical_key.name(code)}) catch return "";
        },
    }
    return w.buffered();
}

/// #682 — 명령 메뉴의 단축키 글자를 **실제 바인딩에서** 채운다. 액션에 binding 이 여럿이면
/// 첫 것 (config 에 먼저 적은 것 — SPEC §7.3 의 "먼저 나온 것이 이긴다" 와 같은 순서).
/// 없으면 빈칸이다 — 없는 단축키를 안내하지 않는다.
pub fn commandMenuHints(bindings: []const KeyBinding, toggle_hotkey: []const u8) command_menu.Hints {
    var hints: command_menu.Hints = .{};
    var buf: [command_menu.Hints.MAX_LEN]u8 = undefined;
    for (std.enums.values(command_menu.Command)) |command| {
        const text: []const u8 = switch (command) {
            .toggle_visibility => toggle_hotkey,
            .new_tab => firstBindingDisplay(&buf, bindings, .new_tab),
            // 메뉴 문구가 "Split Left / Right" 라 두 액션을 한 칸에 담는다.
            .split_right => pairBindingDisplay(&buf, bindings, .split_left, .split_right),
            .split_down => pairBindingDisplay(&buf, bindings, .split_up, .split_down),
            .close_active_tab => firstBindingDisplay(&buf, bindings, .close_tab),
            .copy => firstBindingDisplay(&buf, bindings, .copy),
            .paste => firstBindingDisplay(&buf, bindings, .paste),
            .find => firstBindingDisplay(&buf, bindings, .find),
            .fullscreen => firstBindingDisplay(&buf, bindings, .fullscreen),
            .open_config => firstBindingDisplay(&buf, bindings, .open_config),
            .open_log => firstBindingDisplay(&buf, bindings, .open_log),
            .keyboard_shortcuts => firstBindingDisplay(&buf, bindings, .open_shortcuts),
            // #869 — 메뉴 전용 항목이다. `[keys]` 액션이 없어 안내할 단축키도 없다.
            .key_tool => "",
            // #926 — 메뉴 전용 항목이다.
            .update => "",
            .about => firstBindingDisplay(&buf, bindings, .show_about),
            .quit => firstBindingDisplay(&buf, bindings, .quit),
        };
        hints.setCommand(command, text);
    }
    hints.setFullscreenWorkarea(firstBindingDisplay(&buf, bindings, .fullscreen_workarea));
    return hints;
}

test "#831 — insert 는 Shift 하나로 바인딩되고 맨 키와 전역 hotkey 는 거부된다" {
    try std.testing.expect(parseHotkeyString("shift+insert", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("shift+[Insert]", .app_binding) == .ok);
    try std.testing.expect(parseHotkeyString("ctrl+insert", .app_binding) == .ok);
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("insert", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("[Insert]", .app_binding));
    // Shift 완화는 Insert 만이다 — 다른 키의 규칙은 그대로다.
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+left", .app_binding));
    try std.testing.expectEqual(HotkeyParse.modifier_required, parseHotkeyString("shift+t", .app_binding));
    try std.testing.expectEqual(HotkeyParse.unknown_key, parseHotkeyString("ctrl+insert", .global_hotkey));

    const want: []const []const u8 = if (is_macos) &.{} else &.{"shift+insert"};
    const got = defaultBindings(.paste_selection);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    const mapped = inputForAction(.paste_selection);
    try std.testing.expect(mapped.input == .paste);
    try std.testing.expectEqual(PasteSource.selection, mapped.paste_source);
    try std.testing.expectEqual(PasteSource.clipboard, inputForAction(.paste).paste_source);
}

test "#683 — dev 판은 새 config 의 auto_start 기본값이 false 다" {
    try std.testing.expectEqual(!app_id.is_dev, Defaults.auto_start);
    const text = try defaultConfigToml(std.testing.allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer std.testing.allocator.free(text);
    const want = if (app_id.is_dev) "auto_start        = false" else "auto_start        = true";
    try std.testing.expect(std.mem.find(u8, text, want) != null);
}

test "#682 — 메뉴 글자는 실제 바인딩에서 나온다 · 기본값은 예전 고정 글자와 같다" {
    var c: Config = undefined;
    Config.fillDefaultKeyBindings(&c);
    const defaults = c.key_bindings[0..c.key_binding_count];
    const hints = commandMenuHints(defaults, "F1");
    const E = struct { command: command_menu.Command, mac: []const u8, pc: []const u8 };
    // 왼쪽 값은 #682 이전 `messages.shortcut_*` 상수다 — 겉보기가 바뀌지 않았음을 고정한다.
    const expected = [_]E{
        .{ .command = .toggle_visibility, .mac = "F1", .pc = "F1" },
        .{ .command = .new_tab, .mac = "Cmd+T", .pc = "Ctrl+Shift+T" },
        .{ .command = .split_right, .mac = "Opt+Cmd+←/→", .pc = "Ctrl+Shift+←/→" },
        .{ .command = .split_down, .mac = "Opt+Cmd+↑/↓", .pc = "Ctrl+Shift+↑/↓" },
        .{ .command = .close_active_tab, .mac = "Cmd+W", .pc = "Ctrl+Shift+W" },
        .{ .command = .copy, .mac = "Cmd+C", .pc = "Ctrl+Shift+C" },
        .{ .command = .paste, .mac = "Cmd+V", .pc = "Ctrl+Shift+V" },
        .{ .command = .find, .mac = "Cmd+F", .pc = "Ctrl+Shift+F" },
        .{ .command = .fullscreen, .mac = "Cmd+Enter", .pc = "Alt+Enter" },
        .{ .command = .open_config, .mac = "Shift+Cmd+P", .pc = "Ctrl+Shift+P" },
        .{ .command = .open_log, .mac = "Shift+Cmd+L", .pc = "Ctrl+Shift+L" },
        // 새로 채운 두 칸.
        .{ .command = .keyboard_shortcuts, .mac = "Shift+Cmd+/", .pc = "Ctrl+Shift+/" },
        // #869 — 메뉴 전용 항목이라 단축키 글자가 없다.
        .{ .command = .key_tool, .mac = "", .pc = "" },
        .{ .command = .update, .mac = "", .pc = "" },
        .{ .command = .about, .mac = "Shift+Cmd+I", .pc = "Ctrl+Shift+I" },
        // #900 — 메뉴 끝의 Quit.
        .{ .command = .quit, .mac = "Cmd+Q", .pc = "Alt+F4" },
    };
    try std.testing.expectEqual(@typeInfo(command_menu.Command).@"enum".field_names.len, expected.len);
    for (expected) |e| {
        try std.testing.expectEqualStrings(if (is_macos) e.mac else e.pc, hints.get(e.command, false));
    }
    try std.testing.expectEqualStrings(if (is_macos) "Shift+Cmd+Enter" else "Shift+Alt+Enter", hints.get(.fullscreen, true));

    // 사용자가 바꾸면 메뉴도 따라간다. 먼저 적은 binding 이 표시된다.
    var buf: [4]KeyBinding = undefined;
    const texts = [_][]const u8{ "ctrl+alt+a", "ctrl+alt+b" };
    for (texts, 0..) |t, i| {
        const parsed = parseHotkeyString(t, .app_binding).ok;
        buf[i] = .{ .hotkey = Hotkey.fromParsed(parsed), .action = .show_about, .parsed = parsed };
    }
    const custom = commandMenuHints(buf[0..2], "F1");
    try std.testing.expectEqualStrings(if (is_macos) "Ctrl+Opt+A" else "Ctrl+Alt+A", custom.get(.about, false));
    // binding 이 없는 항목은 비운다 — 없는 단축키를 안내하지 않는다.
    try std.testing.expectEqualStrings("", custom.get(.new_tab, false));
}

test "#873 · #874 — lock · 시스템 키는 낱말로 적히고, 화면 글자는 config 글자에서 나온다" {
    const E = struct { word: []const u8, shown: []const u8, others: []const []const u8 };
    const cases = [_]E{
        .{ .word = "capslock", .shown = "CapsLock", .others = &.{ "caps_lock", "[CapsLock]", "CapsLock" } },
        .{ .word = "numlock", .shown = "NumLock", .others = &.{ "num_lock", "[NumLock]" } },
        .{ .word = "scrolllock", .shown = "ScrollLock", .others = &.{ "scroll_lock", "[ScrollLock]" } },
        .{ .word = "printscreen", .shown = "PrintScreen", .others = &.{ "print_screen", "[PrintScreen]" } },
        .{ .word = "pause", .shown = "Pause", .others = &.{"[Pause]"} },
        .{ .word = "menu", .shown = "Menu", .others = &.{ "contextmenu", "[ContextMenu]" } },
    };
    var buf: [48]u8 = undefined;
    for (cases) |c| {
        var text_buf: [48]u8 = undefined;
        const text = try std.mem.print(&text_buf, "ctrl+{s}", .{c.word});
        const parsed = parseHotkeyString(text, .app_binding);
        // macOS 에는 PrintScreen · ScrollLock · Pause 자리가 없다 — 위치 표기와 같은 오류다.
        if (parsed != .ok) {
            try std.testing.expect(is_macos);
            continue;
        }
        try std.testing.expectEqualStrings(text, hotkeyConfigText(&buf, parsed.ok).?);
        var want_buf: [48]u8 = undefined;
        const want = try std.mem.print(&want_buf, "Ctrl+{s}", .{c.shown});
        try std.testing.expectEqualStrings(want, bindingDisplay(&buf, parsed.ok, is_macos));
        // 다른 철자는 같은 키로 읽히고, 다시 적으면 대표 이름이 된다.
        for (c.others) |other| {
            var other_buf: [48]u8 = undefined;
            const other_text = try std.mem.print(&other_buf, "ctrl+{s}", .{other});
            const again = parseHotkeyString(other_text, .app_binding);
            try std.testing.expect(again == .ok);
            try std.testing.expect(std.meta.eql(parsed.ok, again.ok));
        }
        // 글자를 내지 않는 키라 수식키 없이도 받는다 (위치 표기와 같은 규칙).
        try std.testing.expect(parseHotkeyString(c.word, .app_binding) == .ok);
    }

    // 화면 글자 = config 글자의 첫 글자 대문자. 아홉 키만 짧게 적는다 — 메뉴 폭에 맞춘 이름이다.
    const pairs = [_][2][]const u8{
        .{ "ctrl+escape", "Ctrl+Esc" },    .{ "ctrl+pageup", "Ctrl+PgUp" },
        .{ "ctrl+pagedown", "Ctrl+PgDn" },
        .{ "ctrl+left", "Ctrl+←" },
        .{ "ctrl+right", "Ctrl+→" },
        .{ "ctrl+up", "Ctrl+↑" },
        .{ "ctrl+down", "Ctrl+↓" },
        .{ "ctrl+backslash", "Ctrl+\\" },  .{ "ctrl+plus", "Ctrl++" },
        .{ "ctrl+;", "Ctrl+;" },           .{ "ctrl+backspace", "Ctrl+Backspace" },
        .{ "ctrl+home", "Ctrl+Home" },     .{ "ctrl+enter", "Ctrl+Enter" },
    };
    for (pairs) |p| {
        const parsed = parseHotkeyString(p[0], .app_binding).ok;
        try std.testing.expectEqualStrings(p[1], bindingDisplay(&buf, parsed, false));
    }
    const all = parseHotkeyString("ctrl+shift+alt+super+t", .app_binding).ok;
    try std.testing.expectEqualStrings("Ctrl+Shift+Alt+Super+T", bindingDisplay(&buf, all, false));
    try std.testing.expectEqualStrings("Ctrl+Shift+Opt+Cmd+T", bindingDisplay(&buf, all, true));
}

test "#682 — 위치 표기는 적은 이름 그대로 · 수식키가 다른 짝은 둘 다 적는다" {
    const p = parseHotkeyString("ctrl+shift+[KeyW]", .app_binding).ok;
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+[KeyW]", bindingDisplay(&buf, p, false));
    var bindings: [2]KeyBinding = undefined;
    const a = parseHotkeyString("alt+left", .app_binding).ok;
    const b = parseHotkeyString("ctrl+right", .app_binding).ok;
    bindings[0] = .{ .hotkey = Hotkey.fromParsed(a), .action = .split_left, .parsed = a };
    bindings[1] = .{ .hotkey = Hotkey.fromParsed(b), .action = .split_right, .parsed = b };
    const hints = commandMenuHints(&bindings, "");
    try std.testing.expectEqualStrings(if (is_macos) "Opt+← / Ctrl+→" else "Alt+← / Ctrl+→", hints.get(.split_right, false));
}

fn firstBindingDisplay(buf: []u8, bindings: []const KeyBinding, action: KeyAction) []const u8 {
    for (bindings) |b| {
        if (b.action != action) continue;
        const parsed = b.parsed orelse continue;
        return bindingDisplay(buf, parsed, is_macos);
    }
    return "";
}

/// 두 액션을 한 칸에 — 수식키가 같으면 `Opt+Cmd+←/→`, 다르면 `A / B`. 한쪽만 있으면 그쪽.
fn pairBindingDisplay(buf: []u8, bindings: []const KeyBinding, a: KeyAction, b: KeyAction) []const u8 {
    var a_buf: [command_menu.Hints.MAX_LEN]u8 = undefined;
    var b_buf: [command_menu.Hints.MAX_LEN]u8 = undefined;
    const a_text = firstBindingDisplay(&a_buf, bindings, a);
    const b_text = firstBindingDisplay(&b_buf, bindings, b);
    if (a_text.len == 0) return copyInto(buf, b_text);
    if (b_text.len == 0) return copyInto(buf, a_text);
    const a_split = if (std.mem.findScalarLast(u8, a_text, '+')) |i| i + 1 else 0;
    const b_split = if (std.mem.findScalarLast(u8, b_text, '+')) |i| i + 1 else 0;
    if (std.mem.eql(u8, a_text[0..a_split], b_text[0..b_split])) {
        return std.mem.print(buf, "{s}/{s}", .{ a_text, b_text[b_split..] }) catch "";
    }
    return std.mem.print(buf, "{s} / {s}", .{ a_text, b_text }) catch "";
}

fn copyInto(buf: []u8, text: []const u8) []const u8 {
    if (text.len > buf.len) return "";
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

/// 액션 25 개 × 대개 1~2 개. 넉넉히 잡아 할당을 없앤다 (`font_families` 와 같은 방식).
pub const MAX_KEY_BINDINGS = 64;

/// #919 — 한 인스턴스의 바인딩 사본. `Config` 전체를 들고 다니지 않으려고 둔다.
pub const KeyBindingList = struct {
    items: [MAX_KEY_BINDINGS]KeyBinding = undefined,
    len: usize = 0,

    pub fn fromConfig(config: *const Config) KeyBindingList {
        var list: KeyBindingList = .{};
        const count: usize = config.key_binding_count;
        @memcpy(list.items[0..count], config.key_bindings[0..count]);
        list.len = count;
        return list;
    }

    pub fn slice(self: *const KeyBindingList) []const KeyBinding {
        return self.items[0..self.len];
    }
};

/// #919 — Key Identifier Tool 이 보여 준 이름 (`ctrl+shift+t`) 이 이 바인딩들에서 무엇에 쓰이는가.
/// config 를 읽을 때의 중복 판정 (`bindingWithHotkey`) 과 같게 **풀린 조합**으로 견준다 — 같은
/// 키를 다르게 적어도 (`=` · `plus`) 같은 조합이면 맞는다.
pub fn actionForKeyName(bindings: []const KeyBinding, name: []const u8) ?KeyAction {
    const parsed = switch (parseHotkeyString(name, .app_binding)) {
        .ok => |v| v,
        else => return null,
    };
    const b = bindingWithHotkey(bindings, Hotkey.fromParsed(parsed)) orelse return null;
    return b.action;
}

pub const Config = struct {
    /// #501 — config 를 읽지 못하거나 만들지 못한 사실. **fatal 이 아니다** — 시작을
    /// 거부하면 사용자가 스스로 잠긴다 (config 를 고칠 터미널이 tildaz 뿐일 수 있다).
    ///
    /// 여기 조립된 문장을 그대로 담는다 (경로 포함, #495 형식). 구조체로 들고 가서
    /// 나중에 포맷하지 않는 이유는 **경로**다 — `load` 가 연 path 는 그 함수를 벗어나면
    /// 해제되고, 다시 조회하면 instance 번호와 실제 파일이 갈릴 수 있다 (#316 의 교훈).
    ///
    /// host 가 **창이 뜬 뒤** 한 번 보여준다. 로드 시점에 바로 띄우지 않는 이유는
    /// Linux 에서 그때는 Wayland backend 가 없어 다이얼로그가 stderr / log 로만
    /// 가기 때문이다 — 데스크톱 아이콘으로 띄운 사용자에게는 보이지 않는다.
    load_notice: ?[]const u8 = null,
    /// #758 — 파일은 있는데 **이 instance 가 문법 오류로 그 내용을 무시하고 기본값으로 시작했다**.
    /// 값은 그 파일 내용의 SHA-256 이다. 못 읽은 파일 (일반 파일이 아님 · 읽기 오류) 은 남기지 않는다 —
    /// 확장도 일반 파일만 읽고, 읽기 오류면 확장도 못 읽어 둘 다 기본값이다. GNOME · Cinnamon 확장도 같은 config 를 직접 읽어
    /// hotkey 를 잡고 창을 놓는데 (`gsettings_hotkey.recordIgnoredConfig` 주석), 확장의 줄 단위
    /// 파서는 깨진 파일에서도 읽히는 줄을 읽는다. 그래서 Linux host 가 이 값을 남기고, 확장은
    /// 해시가 지금 파일과 같으면 그 번호를 통째로 기본값으로 읽는다 — 깨졌는지 판정은 앱 한 곳에서만 한다.
    ignored_content_sha256: ?[32]u8 = null,
    /// #533 — macOS 의 Option 을 Alt 로 볼지. 다른 두 platform 에서는 값이 읽히지만
    /// 쓰이지 않는다 (`MacOptionAsAlt` 의 주석 참고).
    macos_option_as_alt: MacOptionAsAlt = default_macos_option_as_alt,
    /// #656 — 선택을 끝낼 때 CLIPBOARD 에도 넣을지 (`Defaults.copy_on_select`). 오른쪽 클릭의
    /// "선택이 있으면 복사" 도 이 값이 꺼져 있을 때만이다 (`tab_actions.rightClick`).
    copy_on_select: bool = Defaults.copy_on_select,
    dock_position: DockPosition = default_dock_position,
    /// 화면 가로 점유율 percent (1..100, f32). 실수 허용 — 세밀 조정용.
    width_percent: f32 = Defaults.width_percent,
    height_percent: f32 = Defaults.height_percent,
    offset_percent: f32 = Defaults.offset_percent,
    /// memory 0..255 alpha. JSON `window.opacity_percent` (0..100, f32) → parse
    /// 시 alpha 로 매핑. memory 표현은 host 의 native API (NSWindow.alphaValue,
    /// SetLayeredWindowAttributes) 가 byte alpha 사용해 그 형식 그대로 보관.
    opacity_alpha: u8 = default_opacity_alpha,
    theme: ?*const themes.Theme = default_theme,
    hotkey: Hotkey = default_hotkey,
    /// Shell path. 첫 실행 시 host 의 `resolveShell` 이 결정한 값으로 disk 에
    /// 명시되며, 이후 실행은 disk 의 명시값을 그대로 읽음 (runtime fallback
    /// 분기 없음). 빈 문자열은 허용하지 않음 — `shell_validate` 가 잡음.
    shell: []const u8 = default_shell,
    auto_start: bool = Defaults.auto_start,
    /// #900 — 자동 실행으로 뜰 때만 숨긴다 (`Defaults.auto_start_hidden`). 숨길지는 host 가
    /// `RunOptions.startHidden` 으로 정한다 — 이 값만으로는 정하지 않는다.
    auto_start_hidden: bool = Defaults.auto_start_hidden,
    /// #877 — 마지막 탭이 닫힐 때 끝낼지 숨길지 (`OnLastTabClose`).
    on_last_tab_close: OnLastTabClose = default_on_last_tab_close,
    /// #929 — 다른 창에 순서를 양보하지 않고 늘 위에 있는다 (`Defaults.always_on_top`). 타일링
    /// 데스크톱 (Hyprland · sway · 타일링을 켠 COSMIC) 은 이 값과 상관없이 늘 위다.
    always_on_top: bool = Defaults.always_on_top,
    max_scroll_lines: u32 = Defaults.max_scroll_lines,
    /// Logical font size (8..72). host 가 OS scale 을 곱해 raster.
    font_size_point: u8 = default_font_size_point,
    /// cell width ratio — 측정된 advance 에 곱해 글자 사이 padding 조절. 1.0
    /// = 폰트 그대로, 1.1 = 10% 넓음. range 0.5..2.0.
    cell_width_ratio: f32 = default_cell_width_ratio,
    /// line height ratio — 측정된 ascent+descent+leading 에 곱해 줄 높이 조절.
    line_height_ratio: f32 = default_line_height_ratio,
    /// #527 — `[font] macos_smoothing`. macOS 만 쓴다 (`Defaults.macos_font_smoothing`).
    macos_font_smoothing: bool = Defaults.macos_font_smoothing,
    /// chain = primary + glyph_fallback (parse 후 합쳐짐). chain[0] 은 primary,
    /// chain[1..] 은 glyph fallback 순서. host / renderer 가 한 개의 array 로 받음.
    font_families: [MAX_FONT_FAMILIES][]const u8 = defaultFontFamiliesArray(),
    font_family_count: u8 = DEFAULT_FONT_CHAIN_COUNT,
    /// #758 — `resolveFonts` 가 OS 의 고정폭 폰트 (`system_monospace_font`) 마저 못 찾았다. host 는
    /// 안내를 그릴 수 있는 시점에 이것을 보고 종료한다 — 그 밖의 폰트 문제는 시작을 막지 않는다.
    font_unusable: bool = false,
    /// #493 — `[keys]` 파싱 결과. 키 → 액션 방향으로 평면 보관한다.
    key_bindings: [MAX_KEY_BINDINGS]KeyBinding = undefined,
    key_binding_count: u8 = 0,

    pub fn terminalFontSpec(self: *const Config) font_spec.Spec {
        return .{
            .size_logical = @floatFromInt(self.font_size_point),
            .cell_width_ratio = self.cell_width_ratio,
            .line_height_ratio = self.line_height_ratio,
        };
    }

    /// `shell_resolved` 는 host 의 `resolveShell` 결과 (process lifetime 보유).
    /// 첫 실행이거나 disk 를 못 읽을 때 memory default `Config.shell` 도 이
    /// 값으로 sync. disk 명시값이 있으면 그 값 그대로 (parse 가 alloc.dupe).
    /// #218 — `shell_resolved` 소유권 인수. 첫 실행 / disk 못 읽음(fail) 경로는
    /// 그대로 보관(+ font_families 도 owned dupe 로 정규화), disk 정상 경로는 parse
    /// 가 JSON 값을 dupe 하므로 안 쓰는 `shell_resolved` 를 free. 결과 Config 는
    /// 모든 경로에서 shell / font_families 가 owned → `deinit` 이 일관 free.
    /// 따라서 `shell_resolved` 는 호출처가 항상 *owned* 로 넘겨야 한다.
    pub fn load(rt: Runtime, allocator: std.mem.Allocator, shell_resolved: []const u8) Config {
        // #655 — 안내를 담을 allocator 를 여기서 심는다. `parse` 보다 앞이어야 한다 —
        // 파일이 없거나 못 읽는 경로도 `resolveHotkeyConflict` 로 안내를 만든다.
        clearConfigNotice();
        setNoticeAllocator(allocator);
        const path = paths.configPath(rt, allocator) catch {
            return defaultOwned(allocator, shell_resolved);
        };
        defer allocator.free(path);

        var loaded = blk: {
            const file = std.Io.Dir.openFileAbsolute(rt.io, path, .{}) catch |err| {
                // #758 — **정말 없을 때만** 기본 config 를 쓴다. 예전에는 여는 실패를 모두 "없음" 으로
                // 보고 `createDefault` 로 갔다. 그래서 쓰기만 되는 파일 (권한 `200`) 은 사용자 파일 위에
                // 기본 템플릿이 써졌다 (Linux 실기 — 14 바이트가 7,445 바이트로). 그 밖의 여는 실패
                // (읽기 권한 없음 등) 는 아래 "못 읽음" 과 같다 — 기본값 + 안내, 파일은 그대로다.
                // 끊어진 링크는 `FileNotFound` 라 가리키던 자리에 새로 쓴다 — 빈자리를 채우는 것이다.
                if (err != error.FileNotFound) {
                    var fallback = defaultOwned(allocator, shell_resolved);
                    fallback.load_notice = readFailedNoticeAlloc(allocator, path, err);
                    break :blk fallback;
                }
                // #382 — 측정 인스턴스는 **사용자 설정을 만들지 않는다.** config 는 worker 와
                // 공유하지만 (같은 폰트 · 테마로 재야 다른 터미널과의 비교가 성립한다) 그것은
                // *읽기* 까지다. 파일이 없는 기계에서 하네스를 먼저 돌리면 측정 프로세스가
                // 사용자 config 를 만드는 주체가 되는데, 그것은 launcher 의 일이다
                // (`instances.createDefaultConfig` — auto_start · 단축키 동기화까지 함께 한다).
                // 측정은 기본값을 메모리에서만 쓰고 지나간다. **그래서 안내도 없다** —
                // 만들지 않은 것이 정상 동작이다 (#501).
                var fallback = defaultOwned(allocator, shell_resolved);
                if (!instance_context.isStress()) {
                    fallback.load_notice = createDefault(rt, allocator, path, shell_resolved);
                }
                break :blk fallback;
            };
            defer file.close(rt.io);

            const content = readConfigFile(rt, allocator, file) catch |err| {
                // #501 — 파일이 **있는데 못 읽은 것**이다. 예전에는 파일이 없는 경우와
                // 결과가 같았고 (조용히 기본값) 사용자는 자기 설정이 무시된 이유를 알
                // 방법이 없었다. 확장에게 남길 표시는 없다 — 확장도 일반 파일만 읽고, 읽기
                // 오류면 확장도 못 읽어 둘 다 기본값이다.
                var fallback = defaultOwned(allocator, shell_resolved);
                fallback.load_notice = readFailedNoticeAlloc(allocator, path, err);
                break :blk fallback;
            };
            defer allocator.free(content);

            // disk 정상 — parse 가 TOML 의 shell 을 dupe 하므로 인자는 미사용.
            //
            // #577 — free 를 parse **뒤로** 옮겼다. parse 가 이제 오류로 돌아올 수
            // 있고, 그 경로는 `defaultOwned(allocator, shell_resolved)` 로 떨어지므로
            // 먼저 free 하면 해제된 메모리를 넘기게 된다.
            const parsed_config = parseWithShell(allocator, content, path, shell_resolved) catch {
                // #758 — 문법이 깨진 파일은 **기본값으로 시작하고 알린다.** 위의 "못 읽음" (#501) 과
                // 같은 갈래다 — 둘 다 이 파일에서 아무것도 적용하지 못했다. 예전에는 안내 후
                // 종료했는데, 다른 터미널은 모두 기본값으로 시작한다 (Alacritty · WezTerm · Windows
                // Terminal — #758 본문의 관례 표). 앱은 기존 config 를 다시 쓰지 않으므로 파일은
                // 그대로이고, 안내가 그렇게 말한다.
                //
                // `parse` 가 실패하는 곳은 맨 앞의 구문 오류 하나뿐이고 그때는 아직 아무것도 복사하지
                // 않았다. 그래서 버릴 부분 config 가 없다 (예전 주석의 "늘 `exit(1)` 이라 정리하지
                // 않는다" 는 그 앞의 늦은 단계 오류가 있던 시절의 근거였다).
                var fallback = defaultOwned(allocator, shell_resolved);
                fallback.load_notice = configErrorMessageAlloc(allocator, parse_error_buf[0..parse_error_len], path) catch null;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
                fallback.ignored_content_sha256 = digest;
                break :blk fallback;
            };
            allocator.free(shell_resolved);
            break :blk parsed_config;
        };

        // #431 — 핫키 중복 검사는 **여기 한 곳**이다. `parse` 안에 두면 위의 두 fallback
        // (파일 없음 · 못 읽음) 이 구멍으로 남는다.
        //
        // #510 — 그 두 경로가 예전에 특히 위험했던 이유는 기본값이 index 무관 상수 `F1`
        // 이라 `tildaz --instance 9` 가 config_0 과 **같은 키**로 떴기 때문이다. 이제
        // 기본값이 `F(N+1)` 이라 *기본값끼리는* 겹치지 않는다. 그래도 검사는 그대로 둔다 —
        // 사용자가 config 를 직접 겹치게 고치는 경우가 남고, 애초에 이 검사가 막는 것이
        // 그쪽이다.
        //
        // #577 — 이 검사도 오류를 **담아 두고** 돌아온다. 파싱이 성공한 config 를 그대로
        // 들고 나가는 것이 중요하다 — host 는 이 config 로 창을 세운 뒤 담긴 문구를
        // 안내하고 종료한다. 기본값으로 갈아치우면 안내를 그릴 창의 폰트 · 크기가
        // 사용자 설정과 달라진다.
        resolveHotkeyConflict(rt, allocator, &loaded, path) catch {};
        return loaded;
    }

    /// **뒤에 있는 것이 양보한다** ([#431](https://github.com/ensky0/tildaz/issues/431)) —
    /// 자기보다 낮은 index 가 같은 전역 핫키를 쓰면 이 인스턴스가 양보한다. 겹친 두
    /// 인스턴스는 양쪽 다 중복을 감지하므로, 규칙이 없으면 둘 다 안 뜬다.
    ///
    /// 세 platform 이 여기서 함께 덮인다. 전에는 Windows 만 `RegisterHotKey` 실패로 뒤늦게
    /// 걸렸고 (원인이 자기 다른 인스턴스인지 알 수 없는 안내였다), macOS 는 `CGEventTap` 이
    /// 배타 등록이 아니라 **두 인스턴스가 같은 키에 함께 반응**했다.
    ///
    /// #655 — 양보가 곧 종료였는데, 이제 **먼저 갈아탄다**. 이 충돌은 파일 값이 틀린
    /// 것이 아니라 *바깥과 부딪히는 것* 이라 스키마 대조로는 잡히지 않고, 그래서
    /// 원칙 5 의 유일한 예외 자리다 (SPEC §7.3). 순서는
    ///
    ///   config 의 키가 겹침 → 인스턴스 번호에서 파생한 기본 키 (`F{N+1}`) 로 갈아탄다
    ///   → **그 값으로 다시 검사한다** → 그래도 겹치면 안내하고 종료한다.
    ///
    /// 다시 검사하는 것이 핵심이다. 파생 기본값도 낮은 index 가 *직접 적어서* 쓰고
    /// 있을 수 있어 (`config_0` 에 `hotkey = "F3"`), 검사 없이 갈아타면 두 인스턴스가
    /// 같은 키에 함께 반응하는 #431 의 원래 증상으로 되돌아간다.
    fn resolveHotkeyConflict(rt: Runtime, allocator: std.mem.Allocator, config: *Config, config_path: []const u8) LoadError!void {
        // 측정 인스턴스는 전역 핫키를 등록하지 않는다 (#382). worker index 가 없으면
        // (단위 테스트 등) 비교할 자기 자신이 없다.
        if (instance_context.isStress()) return;
        const self_index = instance_context.workerIndex() orelse return;
        const owner = instances.lowerIndexHotkeyConflict(rt, allocator, self_index, config.hotkey) orelse return;

        // 파생 기본값으로 갈아타 본다. 이미 그 값이었다면 갈아탈 곳이 없다.
        if (Hotkey.fromString(Defaults.hotkeyFor(self_index))) |derived| {
            if (!std.meta.eql(derived, config.hotkey) and
                instances.lowerIndexHotkeyConflict(rt, allocator, self_index, derived) == null)
            {
                var key_buf: [64]u8 = undefined;
                appendNotice(
                    &repaired_list,
                    messages.config_notice_hotkey_taken_format,
                    .{ owner, hotkeyDisplay(&key_buf, derived) },
                );
                config.hotkey = derived;
                return;
            }
        }

        // 갈아탈 자리가 없다. 여기서만 종료한다 — 전역 핫키 없이 뜨면 창을 부를
        // 방법이 없어서, 떠 있어도 쓸 수 없는 인스턴스가 된다.
        //
        // 사용자가 적은 원문 대신 canonical 표기를 쓴다 — fallback 경로에는 원문 자체가 없다.
        var key_buf: [64]u8 = undefined;
        var msg_buf: [384]u8 = undefined;
        const msg = std.mem.print(
            &msg_buf,
            messages.config_hotkey_duplicate_format,
            .{ hotkeyDisplay(&key_buf, config.hotkey), owner },
        ) catch messages.config_hotkey_duplicate_fallback_msg;
        return recordConfigFatalMsg(rt, config_path, msg);
    }

    /// #718 — config 경로의 인스턴스 번호. `config_N.toml` 이 아니면 (단위 테스트 등) 지금
    /// 프로세스의 번호, 그것도 없으면 0 이다.
    fn configIndexForPath(config_path: []const u8) u32 {
        if (instances.parseConfigFileName(std.Io.Dir.path.basename(config_path))) |index| return index;
        return instance_context.workerIndex() orelse 0;
    }

    /// #218 — fail 경로 공통: shell 은 인수한 `shell_resolved`(owned) 보관, static
    /// default `font_families` 를 owned dupe 로 정규화 → deinit 이 일관 free.
    ///
    /// #510 — **핫키도 여기서 자기 index 로 맞춘다.** `Config{}` 의 field initializer 는
    /// comptime 이라 index 0 의 키 (`default_hotkey`) 로 고정돼 있는데, 이 함수를 타는
    /// 세 경로 (파일 없음 · 못 읽음 · 경로 조회 실패) 는 모두 *어느 index 인지 아는*
    /// 상태다. 안 맞추면 방금 디스크에 적은 `F2` 와 메모리의 `F1` 이 갈린다 — 그 실행
    /// 동안만 다른 키로 도는, 재시작해야 사라지는 종류의 어긋남이다.
    ///
    /// worker index 가 없는 경우 (단위 테스트) 는 index 0 으로 둔다.
    fn defaultOwned(allocator: std.mem.Allocator, shell_resolved: []const u8) Config {
        var c: Config = .{};
        c.shell = shell_resolved;
        const index = instance_context.workerIndex() orelse 0;
        if (Hotkey.fromString(Defaults.hotkeyFor(index))) |hk| c.hotkey = hk;
        for (c.font_families[0..c.font_family_count]) |*f| {
            f.* = allocator.dupe(u8, f.*) catch f.*;
        }
        fillDefaultKeyBindings(&c);
        return c;
    }

    /// [#620](https://github.com/ensky0/tildaz/issues/620) — 기본값 경로에도 **창 안 단축키**를 채운다.
    ///
    /// config 를 만드는 길이 둘인데 예전에는 한쪽만 채웠다. `parse` 는 액션마다 `[keys]` 에 있으면 그
    /// 값을, 없으면 `defaultBindings(action)` 을 넣는다. `defaultOwned` 는 그 자리를 통째로 건너뛰어
    /// `key_binding_count` 가 0 이었고, **config 파일이 없는 첫 실행은 새 탭 · 복사 · 붙여넣기 · 분할이
    /// 하나도 안 먹었다** (전역 hotkey 는 따로 채워서 멀쩡했으므로 "창 안에서만 안 먹는" 증상이었다).
    /// 조건은 `-e` 가 아니라 *파일이 있었는지*라 보통 사용자의 첫 실행도 걸렸고, 한 번 내렸다 다시
    /// 띄우면 그때부터 정상이라 재현이 헷갈렸다 (#483 · #506 · #555 가 각각 여기 걸렸다).
    ///
    /// 파싱 실패를 조용히 건너뛰는 이유: 여기 오는 문자열은 우리 상수뿐이고
    /// `test "#493 default [keys] has no conflicting bindings"` 가 40 개 전부 파싱되고 충돌하지 않음을
    /// 고정한다. 사용자 입력이 아니므로 알릴 대상도 없다.
    fn fillDefaultKeyBindings(config: *Config) void {
        var count: usize = 0;
        for (std.enums.values(KeyAction)) |action| {
            for (defaultBindings(action)) |text| {
                if (count >= MAX_KEY_BINDINGS) break;
                const parsed = switch (parseHotkeyString(text, .app_binding)) {
                    .ok => |v| v,
                    else => continue,
                };
                const hotkey = Hotkey.fromParsed(parsed);
                // #693 — `parse` 의 `placeBinding` 과 같은 규칙. 기본값끼리는 다른 액션이 겹치지 않으므로
                // (위 테스트) 여기 걸리는 것은 같은 액션의 다른 표기뿐이다.
                if (bindingWithHotkey(config.key_bindings[0..count], hotkey) != null) continue;
                config.key_bindings[count] = .{ .hotkey = hotkey, .action = action, .parsed = parsed };
                count += 1;
            }
        }
        config.key_binding_count = @intCast(count);
    }

    /// #919 — 다른 인스턴스 config 의 `[keys]` 만 읽는다 (Key Identifier Tool 이 "이 키는 어디에 쓰이나"
    /// 를 보여 주려고 부른다). 앱이 쓰는 것과 같은 규칙 (`parseKeys`) 으로 읽어 실제로 먹는 키와 같다.
    ///
    /// 읽다 생긴 안내는 **남기지 않는다** — 그 안내는 그 인스턴스가 뜰 때 이미 보였고, 지금 도는
    /// 인스턴스의 안내 목록 · 로그를 남의 파일 내용으로 채우면 안 된다. 문법이 깨진 파일은 기본
    /// 바인딩이다 (`instances.configHotkeyText` 와 같은 규칙 — #758).
    pub fn keyBindingsFromContent(allocator: std.mem.Allocator, content: []const u8) KeyBindingList {
        notice_muted = true;
        defer notice_muted = false;
        var config = Config{};
        parse_keys: {
            var parser: toml.Parser(toml.Table) = .init(allocator);
            defer parser.deinit();
            var parsed = parser.parseString(content) catch {
                fillDefaultKeyBindings(&config);
                break :parse_keys;
            };
            defer parsed.deinit();
            parseKeys(.{ .table = &parsed.value }, &config);
        }
        return .fromConfig(&config);
    }

    /// #919 — 파일이 없는 인스턴스의 바인딩. 앱도 그때 기본값으로 돈다 (#620).
    pub fn defaultKeyBindingList() KeyBindingList {
        var config = Config{};
        fillDefaultKeyBindings(&config);
        return .fromConfig(&config);
    }

    fn parse(allocator: std.mem.Allocator, content: []const u8, config_path: []const u8) LoadError!Config {
        return parseWithShell(allocator, content, config_path, null);
    }

    /// `missing_shell` — 파일에 `shell` 줄이 없을 때 쓸 셸. `load` 는 host 가 고른 셸 (`$SHELL`) 을
    /// 넘긴다 — config 가 아예 없을 때 새 파일에 적는 그 값이다 (#718). null 이면 `Defaults.shell`.
    /// 이 함수는 그 값을 복사해 쓰고 소유하지 않는다.
    fn parseWithShell(
        allocator: std.mem.Allocator,
        content: []const u8,
        config_path: []const u8,
        missing_shell: ?[]const u8,
    ) LoadError!Config {
        var config = Config{};
        // #718 — `hotkey` 줄이 없거나 틀리면 **이 config 번호**의 기본 키다 (config 가 없을 때
        // `defaultOwned` 가 고르는 키와 같다). 필드 기본값은 0 번의 키라, 그대로 두면 `config_1`
        // 이 0 번과 같은 키가 되어 중복 검사 (#431) 에 걸렸다. 번호는 경로에서 읽는다 — 다른
        // 인스턴스의 config 를 읽을 때도 그 config 의 번호여야 해서다.
        if (Hotkey.fromString(Defaults.hotkeyFor(configIndexForPath(config_path)))) |hk| config.hotkey = hk;
        // #655 — 이 한 번의 읽기가 만든 안내만 담는다. 한 프로세스에서 두 번 읽으면
        // (launcher 가 instance 별로 훑는 경로) 같은 줄이 두 벌 쌓여 다이얼로그가
        // 같은 말을 반복한다. `load` 를 거치지 않고 부르는 test 를 위해 여기서도 심는다.
        clearConfigNotice();
        setNoticeAllocator(allocator);
        // #493 — TOML. `toml.Table` 로 받아 **값 트리**를 직접 훑는다. 구조체 매핑을
        // 쓰지 않는 이유는 아래 필드별 오류 메시지다 — 매핑에 맡기면 "어느 필드가 왜
        // 틀렸는지" 가 파서의 일반 오류로 퇴화한다.
        var parser: toml.Parser(toml.Table) = .init(allocator);
        defer parser.deinit();
        var parsed = parser.parseString(content) catch |err| return recordTomlParseError(config_path, &parser, err);
        defer parsed.deinit();

        // TOML 문서의 최상위는 **항상 테이블**이라 JSON 의 "top-level must be object"
        // 검사가 필요 없다. 그 자리를 파서가 문법으로 보장한다.
        const root: toml.Value = .{ .table = &parsed.value };

        // #655 — Schema 대조. 예전에는 어긋나면 **거부** 했고 (키 하나가 없어도 못 떴다),
        // 이제는 **고치고 안내에 담는다** (SPEC 원칙 5 · §7.3). 아래 `parse` 본문이 그대로
        // 돌 수 있게 트리를 먼저 손봐 두는 것이 이 호출의 뜻이다 — 타입이 다른 값은 지워져
        // `root.table.get` 이 `null` 을 주고, 그러면 `Config` 의 기본값이 남는다.
        //
        // shell 인자는 대조에 *값* 이 무관하다 — `Defaults.shell` 한 번 사용.
        const default_doc = schemaReferenceToml(allocator) catch unreachable;
        defer allocator.free(default_doc);
        var default_parser: toml.Parser(toml.Table) = .init(allocator);
        defer default_parser.deinit();
        var default_parsed = default_parser.parseString(default_doc) catch unreachable;
        defer default_parsed.deinit();
        const default_root: toml.Value = .{ .table = &default_parsed.value };
        repairStructure(root, default_root, "(top-level)", default_doc, content);

        // #533 — input section. macOS 만 값을 쓰지만 세 platform 이 같은 파일을
        // 읽을 수 있어야 해서 어디서든 파싱한다 (`MacOptionAsAlt` 주석 참고).
        if (root.table.get("input")) |iv| {
            if (iv.table.get("macos_option_as_alt")) |v| {
                if (MacOptionAsAlt.fromString(v.string)) |mode| {
                    config.macos_option_as_alt = mode;
                } else {
                    noticeBadValue("input.macos_option_as_alt", Defaults.macos_option_as_alt);
                }
            }
            // #656 — 형이 틀리면 `repairStructure` 가 이미 지우고 안내했다. 여기 남은 것은 bool 이다.
            if (iv.table.get("copy_on_select")) |v| config.copy_on_select = v.boolean;
        }

        // window section
        if (root.table.get("window")) |wv| {
            if (wv.table.get("dock_position")) |v| {
                if (DockPosition.fromString(v.string)) |dp| {
                    config.dock_position = dp;
                } else {
                    noticeBadValue("window.dock_position", Defaults.dock_position);
                }
            }
            if (wv.table.get("width_percent")) |v|
                config.width_percent = floatInRange(v, "window.width_percent", 1.0, 100.0, Defaults.width_percent);
            if (wv.table.get("height_percent")) |v|
                config.height_percent = floatInRange(v, "window.height_percent", 1.0, 100.0, Defaults.height_percent);
            if (wv.table.get("offset_percent")) |v|
                config.offset_percent = floatInRange(v, "window.offset_percent", 0.0, 100.0, Defaults.offset_percent);
            if (wv.table.get("opacity_percent")) |v| {
                const f = floatInRange(v, "window.opacity_percent", 0.0, 100.0, Defaults.opacity_percent);
                config.opacity_alpha = @intFromFloat(@round(f * 255.0 / 100.0));
            }
        }

        // theme
        if (root.table.get("theme")) |v| {
            if (v.string.len > 0) {
                if (themes.findTheme(v.string)) |t| {
                    config.theme = t;
                } else {
                    // 고를 수 있는 이름은 **로그에만** 넣는다. 다이얼로그는 여러 항목을
                    // 한 줄씩 세우는 자리라, 여기서 18 개 테마 이름을 펼치면 나머지
                    // 안내가 밀려난다.
                    log.appendLine("config", messages.config_unknown_theme_header_format, .{v.string});
                    for (themes.themes) |t| log.appendLine("config", "  {s}", .{t.name});
                    noticeBadValue("theme", Defaults.theme);
                }
            }
        }

        // hotkey
        if (root.table.get("hotkey")) |v| {
            if (Hotkey.fromString(v.string)) |h| {
                config.hotkey = h;
            } else {
                // #484 — 거부 이유별로 다른 안내를 남긴다. 한 문장으로 묶으면 modifier 를
                // 이미 준 사용자에게 "modifier 를 달라" 고 말하게 된다. 다이얼로그에는
                // 한 줄만 서므로 **이유는 로그에 남긴다.**
                //
                // #496 1-c — 여기 `.position_aliased_on_macos` 는 한때 `unreachable` 이었다.
                // 전역 hotkey 가 위치 표기를 아예 안 받던 시절의 전제였는데 1-c 가 그것을
                // 받게 하면서 깨졌고, `fast` 는 안전 검사가 없어 엉뚱한 안내로 떨어졌다.
                var buf: [768]u8 = undefined;
                const why = switch (hotkeyFailure(v.string).?) {
                    .unknown_key => std.mem.print(&buf, messages.config_hotkey_unknown_key_format, .{v.string}) catch
                        messages.config_hotkey_unknown_key_fallback_msg,
                    .modifier_required => std.mem.print(&buf, messages.config_hotkey_invalid_format, .{v.string}) catch
                        messages.config_hotkey_invalid_fallback_msg,
                    .position_aliased_on_macos => std.mem.print(&buf, messages.config_hotkey_position_aliased_format, .{v.string}) catch
                        messages.config_hotkey_position_aliased_fallback_msg,
                    .position_absent_on_macos => std.mem.print(&buf, messages.config_hotkey_position_absent_format, .{v.string}) catch
                        messages.config_hotkey_position_absent_fallback_msg,
                };
                log.appendLine("config", "{s}", .{why});
                // #895 — 다이얼로그에도 이유를 한 마디 담는다. 위의 긴 문구는 로그의 보조 설명이다.
                const reason = switch (hotkeyFailure(v.string).?) {
                    .unknown_key => messages.config_notice_hotkey_reason_unknown,
                    .modifier_required => messages.config_notice_hotkey_reason_needs_modifier,
                    .position_aliased_on_macos => messages.config_notice_hotkey_reason_position_aliased,
                    .position_absent_on_macos => messages.config_notice_hotkey_reason_position_absent,
                };
                var key_buf: [64]u8 = undefined;
                appendNotice(
                    &repaired_list,
                    messages.config_notice_hotkey_rejected_format,
                    .{ v.string, reason, hotkeyDisplay(&key_buf, config.hotkey) },
                );
            }
        }

        // shell
        if (root.table.get("shell")) |v| {
            if (v.string.len > 0) {
                config.shell = allocator.dupe(u8, v.string) catch v.string;
            } else {
                config.shell = "";
            }
        } else {
            // #655 이후 빠진 키는 기본값이다 — config 가 없을 때와 같은 셸 (`missing_shell`).
            // 필드 기본값은 comptime 상수라 `deinit` 이 해제하면 죽는다 — 종료할 때 segfault
            // 였다 (#718 — #656 의 Linux 회차에서 `[input]` 한 줄짜리 config 로 드러났다). 복사본으로 둔다.
            const fallback = missing_shell orelse default_shell;
            config.shell = allocator.dupe(u8, fallback) catch default_shell;
        }

        // auto_start / auto_start_hidden
        config.auto_start = autoStartOrDefault(root.table);
        if (root.table.get("auto_start_hidden")) |v| config.auto_start_hidden = v.boolean;
        if (root.table.get("always_on_top")) |v| config.always_on_top = v.boolean;
        if (root.table.get("on_last_tab_close")) |v| {
            if (OnLastTabClose.fromString(v.string)) |policy| {
                config.on_last_tab_close = policy;
            } else {
                noticeBadValue("on_last_tab_close", Defaults.on_last_tab_close);
            }
        }

        // max_scroll_lines
        if (root.table.get("max_scroll_lines")) |v|
            config.max_scroll_lines = @intCast(intInRange(v, "max_scroll_lines", 100, 10_000_000, Defaults.max_scroll_lines));

        // font section. `[font]` 이 통째로 없을 수 있다 — 예전에는 `.?` 로 꺼내
        // **그 자리에서 패닉** 이었고, 스키마가 거부해 주는 덕에 닿지 않던 코드였다.
        // 이제 거부하지 않으므로 없는 섹션이 여기까지 온다.
        var chain_count: usize = 0;
        var fallback_value: ?toml.Value = null;
        if (root.table.get("font")) |fv| {
            if (fv.table.get("size_point")) |v|
                config.font_size_point = @intCast(intInRange(v, "font.size_point", terminal_size.MIN_SIZE_POINT, terminal_size.MAX_SIZE_POINT, Defaults.font_size_point));
            if (fv.table.get("cell_width_ratio")) |v|
                config.cell_width_ratio = floatInRange(v, "font.cell_width_ratio", 0.5, 2.0, Defaults.cell_width_ratio);
            if (fv.table.get("line_height_ratio")) |v|
                config.line_height_ratio = floatInRange(v, "font.line_height_ratio", 0.5, 2.0, Defaults.line_height_ratio);
            // #527 — 타입은 `repairStructure` 가 이미 걸렀다 (틀리면 지워져 기본값이 남는다).
            if (fv.table.get("macos_smoothing")) |v| config.macos_font_smoothing = v.boolean;

            // font.family — primary, 단일 string. 타입은 `repairStructure` 가 이미
            // 걸렀으므로 남은 것은 빈 문자열뿐이다. 비었으면 기본 폰트로 간다 —
            // 빈 문자열은 폰트 이름이 아니라 "값을 읽을 수 없음" 이다 (#282 C2).
            if (fv.table.get("family")) |v| {
                if (v.string.len > 0) {
                    config.font_families[0] = allocator.dupe(u8, v.string) catch v.string;
                    chain_count = 1;
                } else {
                    noticeBadValue("font.family", Defaults.font_family);
                }
            }
            fallback_value = fv.table.get("glyph_fallback");
        }

        // #718 — **빠진 쪽만 기본값이다** (config 가 없을 때와 같다). 예전에는 `family` 가
        // 없으면 첫 대체 폰트가 주 폰트 자리에 들어갔고, `glyph_fallback` 줄이 없으면 대체
        // 폰트가 하나도 없어 한글 · 이모지가 빠졌다. 기본값도 복사본이다 — 상수 그대로 두면
        // `deinit` 이 해제하다 죽는다 (`shell` 과 같은 이유).
        if (chain_count == 0) {
            config.font_families[0] = allocator.dupe(u8, Defaults.font_family) catch Defaults.font_family;
            chain_count = 1;
        }

        // font.glyph_fallback — string 의 배열. 빈 배열은 허용 (시스템 fallback 만
        // 쓰겠다는 뜻이다). 배열 **안쪽** 타입은 `repairStructure` 가 보지 않으므로
        // 여기서 본다 — 나쁜 항목만 버리고 나머지는 그대로 쓴다 (SPEC §7.3).
        if (fallback_value) |v| {
            for (v.array.items) |item| {
                if (item != .string) {
                    noticeDropped("font.glyph_fallback", messages.config_notice_key_reason_not_text);
                    continue;
                }
                if (item.string.len == 0) continue;
                if (chain_count >= MAX_FONT_FAMILIES) {
                    // 조용히 자르지 않는다 — 사용자가 적은 폰트가 왜 안 먹는지
                    // 알 수 없게 된다.
                    noticeDropped("font.glyph_fallback", item.string);
                    continue;
                }
                config.font_families[chain_count] = allocator.dupe(u8, item.string) catch item.string;
                chain_count += 1;
            }
        } else {
            for (Defaults.glyph_fallback) |f| {
                if (chain_count >= MAX_FONT_FAMILIES) break;
                config.font_families[chain_count] = allocator.dupe(u8, f) catch f;
                chain_count += 1;
            }
        }

        var i = chain_count;
        while (i < MAX_FONT_FAMILIES) : (i += 1) config.font_families[i] = "";
        config.font_family_count = @intCast(chain_count);

        parseKeys(root, &config);

        return config;
    }

    /// #493 — `[keys]` 파싱. 액션 → 키 리스트를 읽어 **키 → 액션** 평면 배열로
    /// 뒤집는다 (런타임 조회 방향이 그쪽이다).
    ///
    /// 액션 → 키 방향을 택한 대가로 **충돌 감지가 우리 몫**이다. 키 → 액션이었다면
    /// 같은 키가 두 번 나오는 순간 TOML 파서가 중복 키로 잡지만, 이 방향에서는
    /// `new_tab` 과 `open_config` 에 둘 다 `ctrl+shift+t` 를 적어도 문법상 정상이다.
    ///
    /// `[keys]` 자체가 없거나 특정 액션이 빠져 있으면 **기본값으로 채운다** (결정 2).
    /// 정상 상태에서는 생성기가 모든 액션을 적으므로 이 경로는 버전 업그레이드 뒤의
    /// 안전망이다.
    ///
    /// #758 — **충돌은 순서에 기대지 않고 가른다.** 파일 순서는 쓸 수 없다 — TOML 사양이 표 안의
    /// 순서를 보장하지 않고 (*"Key/value pairs within tables are not guaranteed to be in any specific
    /// order"*), 파서 (`zig-toml`) 도 표를 해시맵으로 받아 줄 위치를 남기지 않는다. 예전에는 액션 순서
    /// (`KeyAction`) 로 먼저 넣은 쪽이 이겨서, 사용자가 한 액션을 다른 액션의 기본 키로 바꾸면 그
    /// 액션이 순서상 뒤일 때 **바꾼 쪽이 조용히 졌다.** 이제 규칙은 "기본값과 같은 키는 사용자가 고른
    /// 것이 아니다" 하나다.
    ///
    ///   바꾼 키 vs 기본 키 → 바꾼 키가 이긴다 (`placeBinding` 순서 — 바꾼 키를 먼저 넣는다)
    ///   바꾼 키 vs 바꾼 키 → 둘 다 쓰지 않는다 (`markContested`)
    ///   기본 키 vs 기본 키 → 생기지 않는다 (`test "#493 default [keys] has no conflicting bindings"`)
    ///
    /// 그래서 결과가 액션 순서에도 파일 순서에도 달라지지 않는다. 안내 줄의 **순서**만 액션 순서를 따른다.
    fn parseKeys(root: toml.Value, config: *Config) void {
        const keys_table: ?*toml.Table = if (root.table.get("keys")) |kv|
            (if (kv == .table) kv.table else null)
        else
            null;

        var cands: [MAX_KEY_CANDIDATES]KeyCandidate = undefined;
        var n: usize = 0;
        // 파일에 키를 하나 이상 적은 액션. 그 키가 하나도 안 남으면 기본 키로 채운다 (아래).
        // 빈 목록 (`[]`) 은 "이 액션에 키를 두지 않겠다" 는 뜻이라 여기 넣지 않는다.
        var listed = std.EnumSet(KeyAction).empty;
        for (std.enums.values(KeyAction)) |action| {
            const name = action.configName();

            // 이 액션의 키 목록. 파일에 있으면 그것을, 없으면 기본값을 쓴다.
            var from_file: ?*toml.ValueList = null;
            if (keys_table) |kt| {
                if (kt.get(name)) |v| {
                    if (v == .array) {
                        from_file = v.array;
                    } else {
                        // 리스트가 아니면 이 액션만 기본 바인딩으로 돌린다. 예전에는
                        // 여기서 죽어서, 액션 하나를 `"ctrl+t"` 로 적은 (대괄호를 빠뜨린)
                        // 사용자가 터미널 전체를 잃었다.
                        var buf: [128]u8 = undefined;
                        const path = std.mem.print(&buf, "keys.{s}", .{name}) catch "keys";
                        noticeBadValue(path, messages.config_notice_used_default);
                    }
                }
            }

            if (from_file) |list| {
                if (list.items.len > 0) listed.insert(action);
                for (list.items) |item| {
                    if (item != .string) {
                        noticeKeyDropped(name, "", messages.config_notice_key_reason_not_text);
                        continue;
                    }
                    n = addCandidate(&cands, n, action, item.string);
                }
            } else {
                for (defaultBindings(action)) |text| n = addCandidate(&cands, n, action, text);
            }
        }

        markContested(cands[0..n]);
        var count: usize = 0;
        // 바꾼 키를 먼저 넣는다 — 그래야 같은 키의 기본 키가 진다.
        for (cands[0..n]) |c| {
            if (c.changed and !c.contested) count = placeBinding(config, count, c);
        }
        for (cands[0..n]) |c| {
            if (!c.changed) count = placeBinding(config, count, c);
        }
        // 적어 둔 키가 **하나도** 살아남지 못한 액션은 기본 바인딩으로 채운다. 이미 시도한 키는
        // 건너뛴다 — 기본 키를 바꾼 키에 뺏긴 액션이 같은 키로 한 번 더 지면 안내가 겹친다.
        for (std.enums.values(KeyAction)) |action| {
            if (!listed.contains(action)) continue;
            if (actionHasBinding(config.key_bindings[0..count], action)) continue;
            for (defaultBindings(action)) |text| {
                const c = keyCandidate(action, text) orelse continue;
                if (candidateTried(cands[0..n], action, c.hotkey)) continue;
                count = placeBinding(config, count, c);
            }
        }
        config.key_binding_count = @intCast(count);
    }

    /// #758 — 충돌을 가르기 전의 키 하나. `changed` 는 **그 액션의 기본 키가 아닌가** (사용자가 바꾼
    /// 키) 다. 표기가 달라도 (`Ctrl+Shift+T` · `ctrl+shift+t`) 같은 키면 같은 것으로 본다 — 풀린
    /// `Hotkey` 로 견준다 (`bindingWithHotkey` 와 같은 이유).
    const KeyCandidate = struct {
        action: KeyAction,
        text: []const u8,
        hotkey: Hotkey,
        parsed: ParsedHotkey,
        changed: bool,
        /// 바꾼 키끼리 부딪혀 어느 쪽도 쓰지 않는다 (`markContested`).
        contested: bool = false,
    };

    /// 액션 수 × 대개 1~2 개라 바인딩 상한의 두 배면 넉넉하다. 넘치면 그 키만 버리고 안내한다.
    const MAX_KEY_CANDIDATES = MAX_KEY_BINDINGS * 2;

    /// 키 문자열 하나를 후보로 만든다. 읽을 수 없는 조합은 **그 항목만 버리고 안내에 담는다** —
    /// 부팅은 막지 않는다.
    fn keyCandidate(action: KeyAction, text: []const u8) ?KeyCandidate {
        const name = action.configName();
        const parsed = switch (parseHotkeyString(text, .app_binding)) {
            .ok => |v| v,
            .unknown_key => {
                noticeKeyDropped(name, text, messages.config_notice_key_reason_unknown);
                return null;
            },
            .modifier_required => {
                // #895 — Insert 만 Shift 하나로 되므로 이유가 다르다 (`parseHotkeyString` 의 `shift_is_enough`).
                const reason = if (keyTextNamesInsert(text))
                    messages.config_notice_key_reason_needs_modifier_insert
                else
                    messages.config_notice_key_reason_needs_modifier;
                noticeKeyDropped(name, text, reason);
                return null;
            },
            // #496 — macOS 에서만 나온다. 겹침 / 부재를 갈라 다른 이유를 준다.
            .position_aliased_on_macos => {
                noticeKeyDropped(name, text, messages.config_notice_key_reason_position_aliased);
                return null;
            },
            .position_absent_on_macos => {
                noticeKeyDropped(name, text, messages.config_notice_key_reason_position_absent);
                return null;
            },
        };
        const hotkey = Hotkey.fromParsed(parsed);
        return .{
            .action = action,
            .text = text,
            .hotkey = hotkey,
            .parsed = parsed,
            .changed = !isDefaultHotkey(action, hotkey),
        };
    }

    fn addCandidate(cands: *[MAX_KEY_CANDIDATES]KeyCandidate, n: usize, action: KeyAction, text: []const u8) usize {
        const c = keyCandidate(action, text) orelse return n;
        // #693 — 같은 액션에 같은 키를 두 번 적었다. 사용자가 원한 동작은 하나로 충분하다.
        if (candidateTried(cands[0..n], action, c.hotkey)) return n;
        if (n >= cands.len) {
            noticeKeyDropped(action.configName(), text, messages.config_notice_key_reason_too_many);
            return n;
        }
        cands[n] = c;
        return n + 1;
    }

    /// 그 액션의 기본 키 중 하나인가.
    fn isDefaultHotkey(action: KeyAction, hotkey: Hotkey) bool {
        for (defaultBindings(action)) |text| {
            const parsed = switch (parseHotkeyString(text, .app_binding)) {
                .ok => |v| v,
                else => continue,
            };
            if (std.meta.eql(Hotkey.fromParsed(parsed), hotkey)) return true;
        }
        return false;
    }

    fn candidateTried(cands: []const KeyCandidate, action: KeyAction, hotkey: Hotkey) bool {
        for (cands) |c| {
            if (c.action == action and std.meta.eql(c.hotkey, hotkey)) return true;
        }
        return false;
    }

    fn actionHasBinding(bindings: []const KeyBinding, action: KeyAction) bool {
        for (bindings) |b| {
            if (b.action == action) return true;
        }
        return false;
    }

    /// 바꾼 키끼리 같은 키를 쓰면 **어느 쪽도 쓰지 않는다.** 어느 쪽이 사용자의 뜻인지 앱이 추측할
    /// 근거가 없다 — 순서는 위 `parseKeys` 주석대로 쓸 수 없다. 진 액션마다 한 줄씩 안내한다.
    fn markContested(cands: []KeyCandidate) void {
        for (cands, 0..) |*c, i| {
            if (!c.changed) continue;
            for (cands, 0..) |other, j| {
                if (i == j or !other.changed or other.action == c.action) continue;
                if (!std.meta.eql(other.hotkey, c.hotkey)) continue;
                c.contested = true;
                appendNotice(
                    &repaired_list,
                    messages.config_notice_key_contested_format,
                    .{ c.action.configName(), c.text, other.action.configName() },
                );
                break;
            }
        }
    }

    /// 후보 하나를 배열에 넣는다. 이미 다른 액션이 그 키를 가졌으면 버리고 안내한다 — `parseKeys`
    /// 가 바꾼 키를 먼저 넣으므로 여기서 지는 것은 기본 키다.
    fn placeBinding(config: *Config, count: usize, c: KeyCandidate) usize {
        if (bindingWithHotkey(config.key_bindings[0..count], c.hotkey)) |existing| {
            if (existing.action == c.action) return count;
            appendNotice(
                &repaired_list,
                messages.config_notice_key_conflict_format,
                .{ c.action.configName(), c.text, existing.action.configName() },
            );
            return count;
        }
        if (count >= MAX_KEY_BINDINGS) {
            noticeKeyDropped(c.action.configName(), c.text, messages.config_notice_key_reason_too_many);
            return count;
        }
        config.key_bindings[count] = .{ .hotkey = c.hotkey, .action = c.action, .parsed = c.parsed };
        return count + 1;
    }

    /// #501 — 실패를 **삼키지 않는다.** 예전에는 세 실패가 모두 `catch return` /
    /// `catch {}` 였고, 그래서 첫 실행에서 config 를 못 만든 사용자는 아무 안내도 없이
    /// 기본값으로 도는 인스턴스를 얻었다. 다음 실행에도 파일이 없으니 같은 일이
    /// 반복되고, 증상은 "설정을 고쳐도 저장되지 않는다" 로 보인다.
    ///
    /// 반환값 = 사용자에게 보여줄 문장 (owned) 또는 null (성공). 여기서 다이얼로그를
    /// 띄우지 않는 이유는 `Config.load_notice` 주석 참고 — Linux 에서 이 시점의
    /// 다이얼로그는 보이지 않는다.
    fn createDefault(
        rt: Runtime,
        allocator: std.mem.Allocator,
        path: []const u8,
        shell_resolved: []const u8,
    ) ?[]const u8 {
        const file = std.Io.Dir.createFileAbsolute(rt.io, path, .{}) catch |err| {
            // 파일 생성 실패의 대개는 디렉터리가 없거나 쓸 수 없는 것이다
            // (`paths.configPath` 가 `createDirPath` 를 이미 시도한 뒤다).
            return loadNoticeAlloc(allocator, messages.config_dir_create_failed_format, path, err);
        };
        defer file.close(rt.io);
        // #510 — 이 경로가 정확히 그 사고 지점이다. `tildaz --instance 1` 처럼 config
        // 없는 index 로 직접 띄우면 여기서 파일이 생기는데, 예전에는 index 와 무관한
        // `F1` 이 적혀 config_0 과 겹쳤다. `path` 는 이미 그 index 로 만들어졌으니
        // (`paths.configPath`) 핫키도 같은 index 에서 파생한다.
        const doc = defaultConfigToml(allocator, shell_resolved, Defaults.hotkeyFor(instance_context.requireWorkerIndex())) catch |err| {
            return loadNoticeAlloc(allocator, messages.config_default_write_failed_format, path, err);
        };
        defer allocator.free(doc);
        file.writeStreamingAll(rt.io, doc) catch |err| {
            return loadNoticeAlloc(allocator, messages.config_default_write_failed_format, path, err);
        };
        return null;
    }

    /// #218 — `load` 가 owned 로 정규화한 `shell` / `font_families` 해제. 모든
    /// load 경로(첫 실행 fail 포함)가 owned 라 일관 free (빈 문자열은 len 0 → skip).
    /// host loop 종료 후 호출 (Linux `run` / Windows `main`). macOS 는 terminate
    /// 가 exit 직행이라 미호출 — at-exit OS 회수 (leak detect 미작동).
    /// #758 — 폰트 목록을 이 시스템에 맞춘다. 세 host 가 렌더러를 만들기 **전에**, 시작 안내
    /// (`showConfigNotice`) 보다 **먼저** 부른다. host 는 "이 폰트가 있나" (`installed`) 만 답한다 —
    /// Windows `isFontAvailable` · macOS 설치 목록 · Linux fontconfig. 규칙은 세 OS 가 같다.
    ///
    ///   주 폰트가 없음 → 그 OS 에 늘 있는 고정폭 폰트 (`system_monospace_font`)
    ///   대체 폰트가 없음 → 그 항목만 뺀다 (그 글자는 OS 의 대체 폰트 찾기가 그린다)
    ///   판정하지 못함 (`unknown`) → 그대로 둔다
    ///
    /// 예전에는 세 host 가 각자 목록 전체를 돌며 **하나라도 없으면 종료**했다. 기본 config 에 적힌
    /// 대체 폰트 (Linux `Noto Color Emoji` 등) 가 없는 기기는 처음 설치한 상태로도 안 떴다.
    ///
    /// **안내는 사용자가 적은 이름일 때만** 한다. 기본값 그대로인 폰트가 없으면 로그만 남긴다 — 고른
    /// 적 없는 폰트로 매 시작마다 안내를 띄우지 않는다. `[keys]` 충돌의 "바꾼 쪽이 이긴다" 와 같은
    /// 원칙이다 (기본값과 같은 값은 사용자가 고른 것이 아니다).
    ///
    /// OS 의 고정폭 폰트마저 없으면 목록을 **건드리지 않고** `font_unusable` 을 세운다.
    pub fn resolveFonts(
        self: *Config,
        allocator: std.mem.Allocator,
        ctx: anytype,
        comptime installed: fn (@TypeOf(ctx), []const u8) FontAvailability,
    ) void {
        if (self.font_family_count == 0) return;
        const primary = self.font_families[0];
        if (installed(ctx, primary) == .missing) {
            if (installed(ctx, system_monospace_font) == .missing) {
                log.appendLine("font", "\"{s}\" and the system font \"{s}\" are both unavailable", .{ primary, system_monospace_font });
                self.font_unusable = true;
                return;
            }
            const copy = allocator.dupe(u8, system_monospace_font) catch {
                self.font_unusable = true;
                return;
            };
            if (std.mem.eql(u8, primary, Defaults.font_family)) {
                log.appendLine("font", "default font \"{s}\" is not installed -- using \"{s}\"", .{ primary, system_monospace_font });
            } else {
                appendNotice(&repaired_list, messages.config_notice_font_replaced_format, .{ primary, system_monospace_font });
            }
            if (primary.len > 0) allocator.free(primary);
            self.font_families[0] = copy;
        }

        var kept: usize = 1;
        for (self.font_families[1..self.font_family_count]) |name| {
            if (installed(ctx, name) != .missing) {
                self.font_families[kept] = name;
                kept += 1;
                continue;
            }
            if (isDefaultGlyphFallback(name)) {
                log.appendLine("font", "default glyph fallback \"{s}\" is not installed -- dropped", .{name});
            } else {
                appendNotice(&repaired_list, messages.config_notice_font_dropped_format, .{name});
            }
            if (name.len > 0) allocator.free(name);
        }
        for (self.font_families[kept..]) |*f| f.* = "";
        self.font_family_count = @intCast(kept);
    }

    fn isDefaultGlyphFallback(name: []const u8) bool {
        for (Defaults.glyph_fallback) |f| {
            if (std.mem.eql(u8, f, name)) return true;
        }
        return false;
    }

    pub fn deinit(self: *const Config, allocator: std.mem.Allocator) void {
        // #501 — `showLoadNotice` 는 필드만 비우고 해제하지 않는다 (host 마다 호출
        // 시점이 달라 이중 해제 위험). 여기서 한 번 해제한다.
        if (self.load_notice) |n| allocator.free(n);
        if (self.shell.len > 0) allocator.free(self.shell);
        for (self.font_families[0..self.font_family_count]) |f| {
            if (f.len > 0) allocator.free(f);
        }
    }

    /// Windows 만 사용하는 helper — UTF-8 `font_families[index]` 를 Win32 가
    /// 받는 UTF-16 null-terminated string 으로 변환. chain entry 별 별도 static
    /// buffer 라 process 전체 lifetime 동안 안정적인 포인터 (호출처가 보관해도
    /// 안전). DWriteFontContext / 검증 loop 가 이 포인터를 들고 있어도 OK.
    ///
    /// 이전 버전은 6 개 hardcoded 폰트 이름만 if-eql 로 인식하고 그 외엔 모두
    /// `"Consolas"` literal 반환 — 사용자가 `"JetBrains Mono"` 같은 일반 코딩
    /// 폰트를 적어도 시스템에 설치되어 있는지와 무관하게 결과는 Consolas. 같은
    /// 패턴이 `windowsShellUtf16` 에도 있었고 commit `836fe97` 에서 fix. font 도 같이.
    pub fn windowsFontFamilyUtf16(self: *const Config, index: u8) [*:0]const WCHAR {
        if (!is_windows) @compileError("windowsFontFamilyUtf16 is Windows-only");
        const S = struct {
            var bufs: [MAX_FONT_FAMILIES][512]u16 = undefined;
        };
        if (index >= self.font_family_count or index >= MAX_FONT_FAMILIES) {
            return std.unicode.utf8ToUtf16LeStringLiteral("Consolas");
        }
        const family = self.font_families[index];
        const buf = &S.bufs[index];
        const reserve_for_null = 1;
        const max_in = buf.len - reserve_for_null;
        const written = std.unicode.utf8ToUtf16Le(buf[0..max_in], family) catch {
            return std.unicode.utf8ToUtf16LeStringLiteral("Consolas");
        };
        buf[written] = 0;
        return buf[0..written :0].ptr;
    }

    /// Windows 만 — `config.shell` (UTF-8) 을 `CreateProcessW` 가 받는 UTF-16
    /// null-terminated string 으로 변환. 함수-local static buffer 에 한 번 변환
    /// 후 그 포인터 반환 — process 전체 lifetime. 단일 startup 콜만 가정 (host
    /// 가 SessionCore.init 에 한 번 넘김), 이후 SessionCore 가 그 포인터 보관.
    ///
    /// 이전 버전은 `_ = self;` + literal "cmd.exe" 만 반환해서 사용자가 config
    /// 의 `"shell"` 값을 바꿔도 적용 안 되는 사고 (시연 중 발견 — `"wsl.exe -d
    /// Debian --cd ~"` 무시되고 cmd 만 떴음).
    pub fn windowsShellUtf16(self: *const Config) [*:0]const WCHAR {
        if (!is_windows) @compileError("windowsShellUtf16 is Windows-only");
        const S = struct {
            var buf: [1024]u16 = undefined;
        };
        const reserve_for_null = 1;
        const max_in = S.buf.len - reserve_for_null;
        const written = std.unicode.utf8ToUtf16Le(S.buf[0..max_in], self.shell) catch {
            // 비정상 UTF-8 (JSON parser 가 이미 막지만 방어). cmd.exe 로 fallback —
            // 적어도 윈도우는 떠 있게.
            return std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe");
        };
        S.buf[written] = 0;
        return S.buf[0..written :0].ptr;
    }
};

// --- Helpers ---

fn parseFloat(v: toml.Value) ?f32 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => null,
    };
}

/// #495 — 모든 config 오류 메시지의 **단일 조립 지점.** 경로가 첫 줄로 붙는다.
/// 예전엔 파싱 오류가 이 함수를 지나지 않고 자기 본문에 `Path:` 를 직접 넣어,
/// 오류 종류에 따라 경로 위치가 달랐다 (파싱은 셋째 줄, 의미 오류는 맨 끝).
fn configErrorMessageAlloc(allocator: std.mem.Allocator, message: []const u8, config_path: []const u8) ![]u8 {
    return allocator.print(messages.config_error_with_path_format, .{ config_path, message });
}

/// #501 — 로드 실패 안내 한 줄을 조립한다. 실패해도 null 을 주고 넘어간다 — 안내를
/// 만들다 실패해서 시작을 막으면 이 이슈가 고치려는 것과 같은 종류의 실패가 된다.
/// 형식은 #495 와 같다 (경로가 첫 줄).
fn loadNoticeAlloc(
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    config_path: []const u8,
    err: anyerror,
) ?[]const u8 {
    var buf: [512]u8 = undefined;
    const body = std.mem.print(&buf, fmt, .{@errorName(err)}) catch return null;
    return configErrorMessageAlloc(allocator, body, config_path) catch null;
}

/// #501 · #758 — 파일이 **있는데 못 읽었을 때**의 안내. 일반 파일이 아닌 것은 따로 말한다 — 오류 이름
/// (`NotAFile`) 만으로는 사용자가 무엇을 고칠지 알 수 없다. 64 KiB 상한이 있던 동안의 `StreamTooLong` 이
/// 같은 문제였다 (#758 Linux 실기).
fn readFailedNoticeAlloc(allocator: std.mem.Allocator, config_path: []const u8, err: anyerror) ?[]const u8 {
    if (err == error.NotAFile) {
        return configErrorMessageAlloc(allocator, messages.config_not_a_file_msg, config_path) catch null;
    }
    return loadNoticeAlloc(allocator, messages.config_read_failed_format, config_path, err);
}

test "#758 일반 파일이 아닌 config 는 오류 이름이 아니라 무엇이 문제인지 말한다" {
    const a = std.testing.allocator;
    const odd = readFailedNoticeAlloc(a, "/c/config_1.toml", error.NotAFile) orelse return error.TestUnexpectedResult;
    defer a.free(odd);
    try std.testing.expect(std.mem.startsWith(u8, odd, "Config: /c/config_1.toml"));
    try std.testing.expect(std.mem.find(u8, odd, "not a regular file") != null);
    try std.testing.expect(std.mem.find(u8, odd, "NotAFile") == null);
    try std.testing.expect(std.mem.find(u8, odd, "The file was not changed.") != null);

    // 다른 읽기 실패는 지금처럼 오류 이름을 적는다. 파일은 그대로라는 말은 둘 다 한다.
    const other = readFailedNoticeAlloc(a, "/c/config_1.toml", error.InputOutput) orelse return error.TestUnexpectedResult;
    defer a.free(other);
    try std.testing.expect(std.mem.find(u8, other, "Error: InputOutput") != null);
    try std.testing.expect(std.mem.find(u8, other, "The file was not changed.") != null);
}

/// #501 — host 가 **창이 뜬 뒤** 한 번 부른다. 안내가 없으면 아무 일도 하지 않는다.
///
/// 로드 시점에 바로 띄우지 않는 이유는 Linux 다 — 그때는 Wayland backend 가 없어
/// `dialog.showError` 가 stderr / log 로만 가고, 데스크톱 아이콘이나 autostart 로
/// 띄운 사용자에게는 보이지 않는다. Windows (`MessageBoxW`) 와 macOS
/// (`osascript display dialog`) 는 그 시점에도 보이지만, 그쪽만 즉시로 두면 세
/// platform 의 시점이 갈리고 안내가 두 번 뜰 수 있다. 한 곳으로 모은다 (#296 이
/// 입력 정책을 모은 것과 같은 이유).
///
/// **fatal 이 아니다** — 보여주고 계속 돈다. `showError` 는 반환한다.
/// #801 — 시작 안내 (`showLoadNotice` · `showConfigNotice`) 가 뜰 차례인지. 다이얼로그가 떠
/// 있으면 터미널이 그 뒤에 보여야 해서, `auto_start_hidden` 으로 숨긴 채 시작하더라도 안내가 있으면
/// host 가 터미널을 먼저 띄운다.
pub fn hasStartupNotice(config: *const Config) bool {
    return config.load_notice != null or pendingConfigNotice() != null;
}

pub fn showLoadNotice(rt: Runtime, config: *Config) void {
    const notice = config.load_notice orelse return;
    // 한 번만 보여준다. 소유권은 `deinit` 이 계속 들고 있다 — 여기서 free 하면
    // host 마다 호출 시점이 달라 이중 해제 위험이 생긴다.
    config.load_notice = null;
    showLoadNoticeText(rt, notice);
}

/// 안내 본문을 조립한다 — 세 platform 이 **같은 글자**를 본다.
///
/// 두 묶음을 나눠 세우는 것이 이 함수의 요점이다. "넣거나 고치세요" 와 "지우세요" 는
/// 사용자가 파일에서 할 일이 반대라, 한 줄로 섞으면 어느 쪽인지 다시 읽어야 한다.
/// 비어 있는 묶음의 머리글은 세우지 않는다.
pub fn configNoticeMessage(buf: []u8, path: ?[]const u8, n: ConfigNotice) []const u8 {
    // **꼬리 두 조각을 미리 떼어 둔다.** Linux overlay 는 상한 (4096) 을 넘으면 앞을
    // 남기고 **뒤를 자른다** (`dialog/linux.zig` 의 `copyMessage`). 목록을 먼저 다 쓰고
    // 뒤에 붙이면, 목록이 긴 바로 그 경우에 — 파일을 버리는 쪽이 빠른 그 경우에 —
    // 탈출구가 잘려 나간다. 그래서 자리를 먼저 잡고 목록을 그 앞까지만 쓴다.
    //
    // #758 — 목록은 줄마다 '\n' 으로 끝난다 (`appendNotice`). 그래서 잘림 문구는 목록 **바로
    // 다음 줄**에 서고, 꼬리는 빈 줄 **하나** 뒤에 온다 — 두 묶음 사이 간격과 같다. 예전에는
    // 둘 다 앞에 '\n' 을 하나 더 붙여 목록 끝에 빈 줄이 두 줄 생겼다 (Linux 실기에서 보였다).
    const tail = "\n" ++ messages.config_notice_reset_hint;
    const cut_note = messages.config_notice_truncated_msg ++ "\n";
    // 앞의 1 은 넘쳐서 줄 중간에서 끊긴 본문을 닫는 '\n' 의 자리다.
    const reserve = 1 + cut_note.len + tail.len;
    if (buf.len <= reserve) return "";

    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - reserve]);
    // 경로가 첫 줄이다 (#495 — 남은 fatal 과 같은 봉투). 본문 끝이 "파일을 지우면 새로
    // 만들어 준다" 고 말하는데 어느 파일인지 안 적혀 있었다 — 이름이 인스턴스마다 다르고
    // (`config_8.toml`) 자리도 OS 마다 달라서 경로 없이는 지울 수가 없다.
    var overflow = false;
    if (path) |pth| {
        w.print(messages.config_error_path_prefix_format, .{pth}) catch {
            overflow = true;
        };
    }
    if (n.repaired.len > 0) {
        w.writeAll(messages.config_notice_repaired_header) catch {
            overflow = true;
        };
        w.writeAll("\n") catch {};
        w.writeAll(n.repaired) catch {
            overflow = true;
        };
    }
    if (n.removable.len > 0) {
        if (n.repaired.len > 0) w.writeAll("\n") catch {};
        w.writeAll(messages.config_notice_removable_header) catch {
            overflow = true;
        };
        w.writeAll("\n") catch {};
        w.writeAll(n.removable) catch {
            overflow = true;
        };
    }
    const body_len = w.buffered().len;

    // 잘렸으면 그 사실을 **본문 안에** 적는다. 여기서 빠지면 사용자는 목록이 전부인 줄
    // 알고 고친 뒤, 다음 실행에서 처음 보는 항목을 또 만난다. 수집기가 넘친 경우
    // (`n.truncated`) 와 이 버퍼가 모자란 경우 둘 다 같은 줄을 세운다.
    var end = body_len;
    // 버퍼가 모자라 줄 중간에서 끊겼으면 그 줄을 닫는다. 아니면 잘림 문구가 끊긴 줄 뒤에
    // 붙는다.
    if (end > 0 and buf[end - 1] != '\n') {
        buf[end] = '\n';
        end += 1;
    }
    if (n.truncated or overflow) {
        @memcpy(buf[end..][0..cut_note.len], cut_note);
        end += cut_note.len;
    }
    // 목록 뒤에 **빠져나갈 길**. 예약해 둔 자리라 언제나 들어간다.
    @memcpy(buf[end..][0..tail.len], tail);
    end += tail.len;
    return buf[0..end];
}

/// 조립에 필요한 여유 — 머리글 · 경로 봉투 · 꼬리 두 조각. 목록 길이에 이것을 더해
/// 버퍼를 잡으므로 **상한이 아니다.**
const config_notice_overhead: usize = 1024;

/// 안내 본문 앞에 **경로를 첫 줄로** 붙인다 (#495 — 남은 fatal 과 같은 봉투).
///
/// 본문 끝이 *"파일을 지우면 새로 만들어 준다"* 고 말하는데 어느 파일인지는 안 적혀
/// 있었다. 파일 이름이 인스턴스마다 다르고 (`config_8.toml`) 자리도 OS 마다 달라서,
/// 경로 없이는 지울 수가 없다. `Open Config` 버튼이 여는 파일이기도 하다.
///
/// 자리가 모자라면 **본문을 살린다** — 목록을 통째로 잃는 것이 경로를 잃는 것보다 나쁘다.
fn configNoticeWithPath(buf: []u8, path: []const u8, body: []const u8) []const u8 {
    return std.mem.print(buf, messages.config_error_with_path_format, .{ path, body }) catch body;
}

test "#655 안내는 경로를 첫 줄에 붙인다 — 어느 파일을 지울지 알려 준다" {
    var buf: [1024]u8 = undefined;
    const out = configNoticeWithPath(&buf, "/home/user/.config/tildaz/config_8.toml", "BODY");
    try std.testing.expectEqualStrings(
        "Config: /home/user/.config/tildaz/config_8.toml\n\nBODY",
        out,
    );
    // 남은 fatal 과 **같은 봉투**다 — 두 다이얼로그가 다른 형식을 쓰면 안 된다.
    try std.testing.expect(std.mem.startsWith(u8, out, "Config: "));
}

test "#655 자리가 모자라면 경로 대신 본문을 살린다" {
    var tiny: [8]u8 = undefined;
    // 목록을 통째로 잃는 것이 경로를 잃는 것보다 나쁘다.
    try std.testing.expectEqualStrings(
        "BODY",
        configNoticeWithPath(&tiny, "/very/long/path/config_0.toml", "BODY"),
    );
}

/// #655 — 고친 것이 있으면 **한 번** 알린다. 담긴 것이 없으면 아무 일도 하지 않으므로
/// host 는 조건 없이 부르면 된다.
///
/// `showLoadNotice` 와 같은 시점 · 같은 자리에서 부른다 (창을 세운 뒤). Linux 는 그
/// 전에는 다이얼로그 backend 가 없어 안내가 보이지 않는다 (#501).
///
/// `quiet` 는 `-e` 로 명령을 실행하는 인스턴스다. 스크립트가 다이얼로그 앞에서 멈추면
/// 안 되므로 로그로만 남긴다 — 로그에는 어차피 `appendNotice` 가 줄마다 이미 적었다.
/// `before_open` — 파일을 열기 **직전에** host 가 할 일. 우리 창이 항상-위라 그대로
/// 열면 편집기가 뒤에 뜬다 (macOS `NSPopUpMenuWindowLevel` · Windows `WS_EX_TOPMOST`).
/// host 마다 비키는 방법이 달라 (창 레벨 / `SetWindowPos`) 여기서 부르지 않고 넘겨받는다.
pub fn showConfigNotice(
    rt: Runtime,
    allocator: std.mem.Allocator,
    quiet: bool,
    before_open: ?*const fn () void,
) void {
    const n = pendingConfigNotice() orelse return;
    log.appendLine("config", "notice shown: {d} item(s){s}", .{ n.count, if (n.truncated) " (truncated)" else "" });
    // `-e` 는 다이얼로그를 띄우지 않는다 — 조립도 하지 않는다. 줄마다 이미 로그에 있다.
    if (quiet) {
        clearConfigNotice();
        return;
    }

    const path = paths.configPath(rt, allocator) catch |err| blk: {
        // 경로를 못 얻어도 **목록은 보여 준다** — 안내를 통째로 잃는 것이 더 나쁘다.
        log.appendLine("config", "config path unavailable for the notice: {s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (path) |pth| allocator.free(pth);

    // **상한이 없다.** 목록 길이에 조립 여유만 더해 잡는다 — 세 다이얼로그 backend 가
    // 임의 길이를 받아 스크롤하므로 (macOS `NSTextView`, Windows `dialogEditTextAlloc`,
    // Linux `message_owned`) 여기서 자를 이유가 없다.
    const want = n.repaired.len + n.removable.len +
        (if (path) |pth| pth.len else 0) + config_notice_overhead;
    const buf = allocator.alloc(u8, want) catch {
        // 여기서 못 얻으면 안내를 통째로 잃는다 — 로그에는 줄마다 이미 남아 있다.
        log.appendLine("config", "notice buffer allocation failed — log only", .{});
        clearConfigNotice();
        return;
    };
    defer allocator.free(buf);
    const shown = configNoticeMessage(buf, path, n);
    // 조립한 **뒤에** 비운다. `n` 의 slice 가 그 버퍼를 가리키고 있다.
    clearConfigNotice();

    // 두 번째 버튼이 고칠 파일을 연다. 이 안내의 목적이 **사용자가 직접 고치게**
    // 만드는 것이라, 목록만 보여주고 파일은 알아서 찾으라고 하면 절반만 한 것이다.
    // 다이얼로그가 `Open Config` 를 **그 자리에서** 실행한다 (창은 남는다). Zig 의 fn
    // 포인터는 closure 가 아니라 인자를 못 실으므로 모듈 전역에 걸어 둔다 — 다이얼로그가
    // modal 이라 한 번에 하나만 산다.
    notice_open_rt = rt;
    notice_open_allocator = allocator;
    notice_open_before = before_open;
    defer notice_open_before = null;
    dialog.showNoticeWithAction(rt, messages.config_notice_title, shown, messages.button_open_config, openConfigFromNotice);
}

var notice_open_rt: Runtime = undefined;
var notice_open_allocator: std.mem.Allocator = undefined;
var notice_open_before: ?*const fn () void = null;

/// 안내의 `Open Config` 가 눌렸을 때. **다이얼로그는 그대로 있다** — 사용자는 목록을
/// 보면서 파일을 고친다.
fn openConfigFromNotice() void {
    log.appendLine("config", "notice action: opening the config file", .{});
    if (notice_open_before) |f| f();
    const path = paths.configPath(notice_open_rt, notice_open_allocator) catch |err| {
        log.appendLine("config", "open config from notice failed: {s}", .{@errorName(err)});
        return;
    };
    defer notice_open_allocator.free(path);
    system_open.openInDefaultApp(notice_open_rt, notice_open_allocator, path);
}

/// Linux host 는 `*const Config` 를 들고 있어 위 함수의 "필드를 비운다" 를 할 수
/// 없다. 대신 자기 one-shot flag 로 한 번만 부른다 — 문안과 로그는 여기 한 곳이라
/// 세 platform 이 같은 안내를 낸다.
pub fn showLoadNoticeText(rt: Runtime, notice: []const u8) void {
    log.appendLine("config", "load failed — running with defaults", .{});
    dialog.showError(rt, messages.config_not_loaded_title, notice);
}

/// #577 — 담긴 config fatal 문구를 보여주고 **종료한다.** 담긴 것이 없으면 아무 일도
/// 하지 않으므로 host 는 조건 없이 부르면 된다.
///
/// **Windows · macOS 전용이다.** 두 platform 은 OS 가 modal 을 주므로
/// (`MessageBoxW` / `NSAlert`) `dialog.showFatal` 이 사용자가 창을 닫을 때까지
/// 돌아오지 않고, 그래서 `Config.load` 직후 — 창을 세우기 전 — 에 그대로 부를 수 있다.
///
/// **Linux 는 이 함수를 쓰지 않는다.** 그쪽 `dialog.showFatal` 은 overlay 요청만 걸고
/// 바로 돌아오는 fire-and-forget 이라 뒤이은 `exit(1)` 이 paint 전에 프로세스를 죽인다
/// (#282 F9). Linux host 는 `pendingFatalNotice` 를 직접 읽어 blocking overlay
/// (`runFatalDialog`) 로 띄운 뒤 종료한다 — `showLoadNotice` 와 `showLoadNoticeText`
/// 가 갈리는 것과 **같은 이유, 같은 모양**이다 (#501).
pub fn showFatalNoticeIfAny(rt: Runtime) void {
    const notice = pendingFatalNotice() orelse return;

    // #655 — **빠져나갈 길을 함께 적는다.** 여기는 고칠 안내 (`showConfigNotice`) 와 달리
    // 한 버튼이고, 누르면 앱이 사라진다 (`showFatal` 이 `noreturn` 이다). `Open Config`
    // 버튼을 달지 않는 이유가 그것이다 — 편집기를 띄운 직후 프로세스가 죽으면 무엇이
    // 열렸는지 사용자가 알기 어렵고, 두 다이얼로그를 잇달아 띄우게 된다.
    //
    // 그래서 *행동* 대신 *길* 을 준다. 여기까지 오는 것은 TOML 구문이 깨진 경우라
    // 어느 줄을 고치라고 짚어 줄 수조차 없고, 파일을 버리는 것이 사실상 유일한 길이다.
    // fatal 문구는 `fatal_notice_capacity` 로 상한이 있다 (그쪽은 담을 때 이미 잘린다).
    // 꼬리를 붙일 자리만 더 잡으면 여기서 다시 잘릴 일이 없다.
    var buf: [fatal_notice_capacity + messages.config_notice_reset_hint.len + 8]u8 = undefined;
    const body = std.mem.print(&buf, "{s}\n\n{s}", .{ notice, messages.config_notice_reset_hint }) catch notice;

    // 문구는 담을 때 이미 stderr + 로그에 남았다 (`publishFatalNotice`).
    dialog.showFatal(rt, messages.config_error_title, body);
}

/// #577 — config 오류로 시작을 거부할 때 그 사실을 나르는 error. 문구 자체는
/// `pendingFatalNotice` 가 들고 있다 — Zig error 는 payload 를 못 실어서다.
pub const LoadError = error{InvalidConfig};

/// 담아 두는 문구의 상한. Linux overlay 가 받는 상한
/// (`dialog/linux.zig` 의 `message_capacity`) 과 **같은 값**이다 — 여기서 더 담아도
/// 그쪽에서 잘리므로 두 상한이 갈리면 로그와 화면의 문구가 달라진다 (#310 과 같은 이유).
const fatal_notice_capacity: usize = 4096;

/// process lifetime 고정 buffer. allocator 를 쓰지 않는 이유가 두 가지다 —
/// (1) 이 문구를 읽는 host 는 `load` 가 끝나고 **한참 뒤**라 스택 buffer 로는
/// 살아남지 못하고, (2) 오류를 만드는 자리 중 `validateStructure` 는 allocator 를
/// 안 들고 있어 넘기려면 재귀 전체에 인자를 하나 더 끼워야 한다.
var fatal_notice_buf: [fatal_notice_capacity]u8 = undefined;
var fatal_notice_len: usize = 0;

// ── #655 — 고쳐서 계속 뜨는 항목 (SPEC 원칙 5 · §7.3) ────────────────────────
//
// **fatal 과 다른 통로다.** fatal 은 보여 주고 *종료* 하고, 이쪽은 보여 주고 *계속* 뜬다.
// 통로를 합치면 host 가 "이걸 보고 죽어야 하나 살아야 하나" 를 문구로 판단하게 된다.
//
// 두 묶음으로 나눠 담는다 — 사용자가 할 일이 다르기 때문이다. `repaired` 는 *넣거나 고칠*
// 것이고 `removable` 은 *지울* 것이다. 차례는 `repaired` 가 스키마 순서 (읽는 순서대로
// 쌓으면 저절로 그렇게 된다), `removable` 은 파일에 나온 순서다.
//
// 정적 버퍼인 이유는 fatal 쪽과 같다 — 파싱이 끝나고 한참 뒤에 host 가 그리므로 할당한
// 메모리로는 수명을 맞추기 어렵다. 상한을 넘기면 **조용히 자르지 않고** 마지막 줄로 알린다
// (v0.9.3 처럼 `[keys]` 가 15 개 늘어도 이 크기면 넉넉하다).
/// #655 — 안내를 모으는 자리. **상한이 없다.**
///
/// 예전에는 두 묶음이 각각 16 KiB 고정이었고 넘치면 `truncated` 로 표시했다. 그 설계가
/// 틀린 이유: 목록이 길수록 사용자에게 필요한 정보가 많은데 **바로 그때 잘렸다.** 세
/// 다이얼로그 backend 는 이미 임의 길이를 받아 스크롤한다 (macOS `NSTextView` + 스크롤뷰,
/// Windows `dialogEditTextAlloc` 의 EDIT, Linux `message_owned`) — 상한은 우리 쪽에만
/// 있었다. 이제 늘려 담고, 넘치는 일은 할당이 실패할 때뿐이다.
var notice_allocator: ?std.mem.Allocator = null;
var repaired_list: std.ArrayList(u8) = .empty;
var removable_list: std.ArrayList(u8) = .empty;
var notice_count: usize = 0;
/// #919 — 남의 config 를 읽는 동안 안내 · 로그를 남기지 않는다 (`Config.keyBindingsFromContent`).
var notice_muted: bool = false;
var notice_truncated: bool = false;

/// `Config.load` · `Config.parse` 가 시작할 때 심는다. 안내는 그 뒤 `showConfigNotice`
/// 까지 살아 있어야 하는데, 두 함수가 받는 allocator (host 의 gpa) 가 그보다 오래 산다.
fn setNoticeAllocator(allocator: std.mem.Allocator) void {
    notice_allocator = allocator;
}

/// #655 — config 를 고쳐서 띄웠다는 안내. 고칠 것이 없으면 `null`.
pub const ConfigNotice = struct {
    /// 기본값을 썼거나 값을 고친 항목 — 한 줄에 하나, 스키마 순서.
    repaired: []const u8,
    /// 지워야 할 키 · 섹션 — 한 줄에 하나.
    removable: []const u8,
    /// 담긴 줄 수. 0 이면 이 구조가 만들어지지 않는다.
    count: usize,
    /// **할당이 실패해** 일부를 못 담았는가. 상한 때문에 잘리는 일은 없다.
    /// 로그에는 어느 경우든 전부 남는다.
    truncated: bool,
};

pub fn pendingConfigNotice() ?ConfigNotice {
    if (notice_count == 0) return null;
    return .{
        .repaired = repaired_list.items,
        .removable = removable_list.items,
        .count = notice_count,
        .truncated = notice_truncated,
    };
}

/// host 가 한 번 보여 준 뒤 부른다. 프로세스당 한 번만 뜨게 하는 것이 목적이다 (SPEC §7.3)
/// — 창을 여닫을 때마다 뜨면 드롭다운이 마비된다.
pub fn clearConfigNotice() void {
    if (notice_allocator) |a| {
        repaired_list.deinit(a);
        removable_list.deinit(a);
    }
    repaired_list = .empty;
    removable_list = .empty;
    notice_count = 0;
    notice_truncated = false;
    // **allocator 도 함께 버린다.** 남겨 두면 이미 죽은 arena 를 가리킨 채 다음 호출이
    // 그리로 할당한다 (test 에서 실제로 크래시로 드러났다). 유효 구간을
    // `setNoticeAllocator` ~ `clearConfigNotice` 로 못박는다.
    notice_allocator = null;
}

/// #781 — 안내 항목의 로그 형식. 다이얼로그는 키 다음 줄에 설명을 들여 쓰지만
/// (`messages.config_notice_item_sep`), 로그는 그 자리를 ` -- ` 로 바꿔 한 줄로 남긴다.
fn noticeLogFormat(comptime fmt: []const u8) []const u8 {
    const sep = messages.config_notice_item_sep;
    const i = std.mem.find(u8, fmt, sep) orelse return fmt;
    return fmt[0..i] ++ messages.config_notice_item_sep_log ++ fmt[i + sep.len ..];
}

/// 한 줄을 묶음에 더한다. **로그에는 언제나 남긴다** — 담지 못해도 원인이 사라지지 않게.
fn appendNotice(list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) void {
    if (notice_muted) return;
    var line_buf: [512]u8 = undefined;
    // 조립 실패는 **조용히 넘기지 않는다.** 줄은 잃어도 "다 못 담았다" 는 사실은
    // 남아야 사용자가 로그를 본다.
    const line = std.mem.print(&line_buf, fmt, args) catch {
        notice_count += 1;
        notice_truncated = true;
        return;
    };
    log.appendLine("config", comptime noticeLogFormat(fmt), args);
    notice_count += 1;

    const a = notice_allocator orelse {
        notice_truncated = true;
        return;
    };
    list.appendSlice(a, line) catch {
        notice_truncated = true;
        return;
    };
    list.append(a, '\n') catch {
        notice_truncated = true;
    };
}

/// 키가 없어 기본값을 썼다.
fn noticeMissing(path: []const u8) void {
    appendNotice(&repaired_list, messages.config_notice_missing_format, .{path});
}

/// 모르는 키 · 섹션이라 무시했다.
fn noticeUnknown(path: []const u8) void {
    appendNotice(&removable_list, messages.config_notice_unknown_format, .{path});
}

/// 값을 읽을 수 없어 기본값을 썼다.
fn noticeBadValue(path: []const u8, used: []const u8) void {
    appendNotice(&repaired_list, messages.config_notice_bad_value_format, .{ path, used });
}

/// 범위 밖이라 경계로 들였다. **기본값으로 되돌리지 않는다** — "아주 크게" 라고 적은
/// 사용자의 의도에 경계값이 기본값보다 가깝다 (SPEC §7.3).
fn noticeClamped(path: []const u8, limit: anytype) void {
    var buf: [64]u8 = undefined;
    const text = std.mem.print(&buf, "{d}", .{limit}) catch messages.config_notice_the_limit;
    appendNotice(&repaired_list, messages.config_notice_clamped_format, .{ path, text });
}

/// 여럿 중 하나를 버렸다 (`[keys]` 의 한 항목, 상한을 넘은 fallback 폰트).
fn noticeDropped(path: []const u8, what: []const u8) void {
    appendNotice(&repaired_list, messages.config_notice_dropped_format, .{ path, what });
}

/// `[keys]` 의 키 하나를 버렸다. 어느 액션의 어떤 조합을 왜 버렸는지까지 적는다 —
/// 액션만 알려 주면 여러 키를 적은 사용자가 어느 줄을 고쳐야 할지 모른다.
fn noticeKeyDropped(action: []const u8, text: []const u8, why: []const u8) void {
    appendNotice(
        &repaired_list,
        messages.config_notice_key_dropped_format,
        .{ action, text, why },
    );
}

/// 실수 필드 하나. 못 읽으면 기본값, 범위 밖이면 clamp.
///
/// `repairStructure` 가 타입이 어긋난 값을 이미 지웠으므로 여기 오는 값은 숫자다.
/// 그래도 `parseFloat` 실패를 열어 두는 것은, TOML 이 `1e999` 같은 표기를 숫자로
/// 읽어 놓고 f64 로는 못 담는 경우가 남기 때문이다.
fn floatInRange(v: toml.Value, path: []const u8, lo: f32, hi: f32, fallback: f32) f32 {
    const f = parseFloat(v) orelse {
        noticeBadValue(path, messages.config_notice_used_default);
        return fallback;
    };
    if (!std.math.isFinite(f)) {
        noticeBadValue(path, messages.config_notice_used_default);
        return fallback;
    }
    if (f < lo) {
        noticeClamped(path, lo);
        return lo;
    }
    if (f > hi) {
        noticeClamped(path, hi);
        return hi;
    }
    return f;
}

/// 정수 필드 하나 — 범위 밖이면 clamp.
fn intInRange(v: toml.Value, path: []const u8, lo: i64, hi: i64, fallback: i64) i64 {
    if (v != .integer) {
        noticeBadValue(path, messages.config_notice_used_default);
        return fallback;
    }
    if (v.integer < lo) {
        noticeClamped(path, lo);
        return lo;
    }
    if (v.integer > hi) {
        noticeClamped(path, hi);
        return hi;
    }
    return v.integer;
}

/// #577 — host 가 다이얼로그를 그릴 수 있게 된 뒤 읽는다. 담긴 것이 없으면 `null`.
///
/// **첫 오류만 담는다.** 사용자가 고칠 지점이 첫 오류이고, 그 뒤 오류는 첫 것을 고친
/// 다음 실행에서 다시 걸린다. 예전 동작 (첫 오류에서 즉시 종료) 과 사용자가 보는
/// 문구가 같아지는 것도 이 선택 덕이다.
pub fn pendingFatalNotice() ?[]const u8 {
    if (fatal_notice_len == 0) return null;
    return fatal_notice_buf[0..fatal_notice_len];
}

/// #577 — 문구를 **담아 두기만 한다.** 예전에는 이 자리가 곧바로
/// `dialog.showFatal` + `exit(1)` 이었는데, config 파싱은 Linux 에서 dialog backend
/// 등록 **전에** 돌아서 (`dialog/linux.zig` 의 `showFatal` 주석) 메뉴 · autostart 로
/// 띄운 사용자에게 그 안내가 **한 번도 보이지 않았다** — 창도 다이얼로그도 없이
/// 조용히 죽었다.
///
/// #501 이 로드 실패 안내에 쓴 방식과 같다 — 담아 두고 host 가 그릴 수 있게 된 뒤에
/// 보여준다. 다른 점은 이것이 **fatal** 이라는 것뿐이다: host 는 blocking overlay 로
/// 띄운 뒤 종료한다 (#282 C2 의 shell · 폰트 검증과 같은 자리, 같은 이유).
///
/// **stderr + 로그는 여기서 즉시 남긴다.** overlay 를 못 그리는 환경 (headless,
/// Wayland 연결 실패) 에서도 원인이 남아야 하고, 터미널에서 띄운 사용자는 예전과
/// 똑같이 그 자리에서 문구를 본다. shell 검증 (`wayland_minimal.zig`) 이 쓰는
/// `log.userFacing` + blocking overlay 조합과 같은 모양이다.
fn recordConfigFatalMsg(rt: Runtime, config_path: []const u8, message: []const u8) LoadError {
    // 문구 조립에 rt 가 필요 없다 — 표시는 host 가 나중에 한다.
    _ = rt;
    if (fatal_notice_len != 0) return error.InvalidConfig;

    const written = std.mem.print(
        &fatal_notice_buf,
        messages.config_error_with_path_format,
        .{ config_path, message },
    ) catch blk: {
        // 경로가 너무 길어 상한을 넘긴 경우. 조립을 포기하더라도 **무음으로는
        // 돌아가지 않는다** — 이 이슈가 고치려는 것이 바로 그 무음이다.
        const fallback = messages.config_error_with_path_fallback_msg;
        const n = @min(fallback.len, fatal_notice_buf.len);
        @memcpy(fatal_notice_buf[0..n], fallback[0..n]);
        break :blk fatal_notice_buf[0..n];
    };
    return publishFatalNotice(written.len);
}

/// TOML 구문 오류를 사용자 문구의 **본문**으로 만든다. TOML 파서는 오류의 **위치**를 주므로
/// (JSON 은 오류 이름만 줬다 · #493) 어디를 고쳐야 하는지 함께 보여 준다.
///
/// #495 — 경로는 본문에 넣지 않는다. `configErrorMessageAlloc` 이 첫 줄로 붙인다.
///
/// #758 — 이 문구는 **fatal 이 아니다.** 문법이 깨진 파일은 기본값으로 시작하고 이것으로 알린다
/// (`Config.load`). 예전에는 fatal 로 담아 host 가 안내 후 종료했다.
pub fn tomlParseErrorText(buf: []u8, parser: *const toml.Parser(toml.Table), err: anyerror) []const u8 {
    return if (parser.error_info) |info| switch (info) {
        .parse => |pos| std.mem.print(
            buf,
            messages.config_parse_failed_at_format,
            .{ pos.line, pos.pos, @errorName(err) },
        ) catch messages.config_parse_failed_fallback_msg,
        // #820 — `unknown_fields` 는 구조체 매핑에서 `disallow_unknown_fields` 를 켰을 때만 온다.
        // 우리는 `Table` 로 받고 그 옵션도 안 켜서 오지 않지만, 같은 갈래로 둔다.
        .struct_mapping, .unknown_fields => std.mem.print(
            buf,
            messages.config_parse_failed_format,
            .{@errorName(err)},
        ) catch messages.config_parse_failed_fallback_msg,
    } else std.mem.print(
        buf,
        messages.config_parse_failed_format,
        .{@errorName(err)},
    ) catch messages.config_parse_failed_fallback_msg;
}

/// 로그 한 줄용 — 위치와 오류 이름만 (`line 3, column 5: UnexpectedToken`).
fn tomlParseErrorBrief(buf: []u8, parser: *const toml.Parser(toml.Table), err: anyerror) []const u8 {
    if (parser.error_info) |info| switch (info) {
        .parse => |pos| return std.mem.print(buf, "line {d}, column {d}: {s}", .{ pos.line, pos.pos, @errorName(err) }) catch @errorName(err),
        .struct_mapping, .unknown_fields => {},
    };
    return @errorName(err);
}

/// #758 — launcher 가 다른 instance 의 config 를 읽다 문법 오류를 만나면 **그 번호의 기본값으로
/// 읽는다** (worker 의 `Config.load` 와 같은 규칙). 예전에는 오류를 그대로 올려, instance 하나의
/// config 가 깨지면 launcher 가 실패해 **다른 instance 까지 못 떴다.** 사용자에게 보이는 안내는 그
/// instance 의 worker 가 띄우므로 여기서는 로그만 남긴다 — 둘 다 띄우면 같은 말이 두 번 뜬다.
///
/// #583 B7 — 문구 조립은 worker 와 같은 함수 (`tomlParseErrorBrief`) 를 쓴다.
///
/// #758 — **같은 파일 · 같은 오류는 한 프로세스에서 한 번만 적는다** (`parse_fallback_seen`).
pub fn logTomlParseFallback(config_path: []const u8, parser: *const toml.Parser(toml.Table), err: anyerror) void {
    var buf: [256]u8 = undefined;
    const brief = tomlParseErrorBrief(&buf, parser, err);
    if (!parse_fallback_seen.firstTime(.parse, config_path, brief)) return;
    log.appendLine("config", messages.config_parse_failed_log_format, .{ config_path, brief });
}

/// #758 — launcher 의 `instances.readConfigContent` 가 열었지만 못 읽은 파일 (일반 파일이 아님 등) 을 그 번호의
/// 기본값으로 읽을 때. 같은 파일 · 같은 오류는 한 번만 적는다 — 위 `logTomlParseFallback` 과 같은 이유다.
pub fn logConfigReadFallback(config_path: []const u8, err: anyerror) void {
    if (!parse_fallback_seen.firstTime(.read, config_path, @errorName(err))) return;
    log.appendLine("config", messages.config_read_failed_log_format, .{ config_path, @errorName(err) });
}

/// #758 — 한 프로세스가 같은 깨진 파일을 여러 자리에서 다시 읽는다. launcher 는 자동 시작을 볼 때와
/// Hyprland · COSMIC 단축키를 맞출 때, GNOME · Cinnamon worker 는 확장의 hotkey 기록과 견줄 때 (1 초
/// 동안 20 ms 마다) 다. 다시 읽는 것은 맞다 — 자리마다 그때의 파일이 필요하다. 로그가 알릴 것은
/// *"이 파일이 깨져 기본값으로 읽는다"* 하나라, 같은 것을 다시 만나면 적지 않는다 (Linux 실기에서
/// Hyprland · COSMIC launcher 가 같은 줄을 두 번 남겼다).
///
/// 지문은 경로와 오류 (위치 · 이름) 다. 사용자가 파일을 고치다 다른 곳이 틀리면 지문이 달라져 다시
/// 적는다. 자리가 다 차면 그냥 적는다 — 덜 적는 쪽보다 낫다.
const ParseFallbackSeen = struct {
    keys: [16]u64 = undefined,
    len: usize = 0,

    /// 문법 오류와 못 읽음은 따로 센다 — 같은 경로가 때에 따라 둘 다 될 수 있다.
    const Kind = enum(u8) { parse, read };

    fn firstTime(self: *ParseFallbackSeen, kind: Kind, config_path: []const u8, detail: []const u8) bool {
        var h = std.hash.Wyhash.init(0x75_8F_A1_1B);
        h.update(&[_]u8{@backingInt(kind)});
        h.update(config_path);
        h.update(&[_]u8{0});
        h.update(detail);
        const key = h.final();
        for (self.keys[0..self.len]) |k| {
            if (k == key) return false;
        }
        if (self.len < self.keys.len) {
            self.keys[self.len] = key;
            self.len += 1;
        }
        return true;
    }
};

var parse_fallback_seen: ParseFallbackSeen = .{};

test "#758 같은 파일 · 같은 오류의 기본값 로그는 한 번만 적는다" {
    var seen: ParseFallbackSeen = .{};
    try std.testing.expect(seen.firstTime(.parse, "/c/config_1.toml", "line 2, column 8: UnexpectedToken"));
    try std.testing.expect(!seen.firstTime(.parse, "/c/config_1.toml", "line 2, column 8: UnexpectedToken"));
    // 다른 파일 — 따로 적는다.
    try std.testing.expect(seen.firstTime(.parse, "/c/config_2.toml", "line 2, column 8: UnexpectedToken"));
    // 같은 파일을 고치다 다른 곳이 틀렸다 — 다시 적는다.
    try std.testing.expect(seen.firstTime(.parse, "/c/config_1.toml", "line 5, column 1: UnexpectedToken"));
    // 같은 파일이 이번엔 못 읽혔다 — 문법 오류와 따로 센다.
    try std.testing.expect(seen.firstTime(.read, "/c/config_1.toml", "line 5, column 1: UnexpectedToken"));
    try std.testing.expect(!seen.firstTime(.read, "/c/config_1.toml", "line 5, column 1: UnexpectedToken"));
}

test "#758 기본값 로그 지문 자리가 다 차면 그냥 적는다" {
    var seen: ParseFallbackSeen = .{};
    var path_buf: [32]u8 = undefined;
    for (0..seen.keys.len) |i| {
        const path = try std.mem.print(&path_buf, "/c/config_{d}.toml", .{i});
        try std.testing.expect(seen.firstTime(.parse, path, "E"));
    }
    // 자리를 넘긴 파일은 기억하지 못해 매번 적는다 — 적지 않는 것보다 낫다.
    try std.testing.expect(seen.firstTime(.parse, "/c/overflow.toml", "E"));
    try std.testing.expect(seen.firstTime(.parse, "/c/overflow.toml", "E"));
    // 기억한 것은 여전히 한 번이다.
    try std.testing.expect(!seen.firstTime(.parse, "/c/config_0.toml", "E"));
}

/// #758 — `parse` 가 만난 구문 오류의 본문. `Config.load` 가 읽어 기본값 안내 (`load_notice`) 를
/// 만든다. `parse` 는 경로를 알지만 안내를 소유할 config 가 없어서, 담아 두고 실패만 돌려준다.
var parse_error_buf: [512]u8 = undefined;
var parse_error_len: usize = 0;

fn recordTomlParseError(config_path: []const u8, parser: *const toml.Parser(toml.Table), err: anyerror) LoadError {
    var tmp: [512]u8 = undefined;
    const text = tomlParseErrorText(&tmp, parser, err);
    const n = @min(text.len, parse_error_buf.len);
    @memcpy(parse_error_buf[0..n], text[0..n]);
    parse_error_len = n;
    logTomlParseFallback(config_path, parser, err);
    return error.InvalidConfig;
}

fn recordConfigFatal(rt: Runtime, config_path: []const u8, comptime fmt: []const u8, args: anytype) LoadError {
    var buf: [1024]u8 = undefined;
    const msg = std.mem.print(&buf, fmt, args) catch messages.config_error_fallback_msg;
    return recordConfigFatalMsg(rt, config_path, msg);
}

/// 길이를 확정하고 stderr + 로그에 남긴다. **다이얼로그보다 먼저 남긴다** —
/// `dialog.showFatal` 이 그렇게 하는 이유와 같다 (#510): overlay 를 못 그리는
/// 환경에서도 원인이 남아야 한다.
fn publishFatalNotice(len: usize) LoadError {
    fatal_notice_len = len;
    if (fatal_notice_quiet) {
        // test — 로그만. `log.appendLine` 은 로그 파일이 없으면 no-op 이라 조용하다.
        log.appendLine("fatal", "{s}", .{fatal_notice_buf[0..len]});
    } else {
        log.userFacing("fatal", fatal_notice_buf[0..len]);
    }
    return error.InvalidConfig;
}

/// test 에서만 true. `log.userFacing` 은 stderr 로도 쓰는데, config 오류 본문은
/// 여러 줄이라 `zig build test` 의 진행 표시와 뒤엉켜 **통과한 실행이 실패처럼**
/// 보인다 (실측 — 413 passed · exit 0 인데 출력 끝이 `failed command` 였다).
///
/// stderr 경로 자체는 실기로 검증한다 — 터미널에서 띄우면 예전과 같은 자리에 같은
/// 문구가 나온다. 여기서 끄는 것은 그 반향뿐이고, 담기는 문구와 로그는 그대로다.
var fatal_notice_quiet: bool = false;

/// 테스트 전용 — 담긴 문구를 비운다. `fatal_notice_*` 가 process 전역이라
/// 테스트끼리 상태가 새는 것을 막는다. stderr 반향도 함께 끈다
/// (`fatal_notice_quiet` 주석).
fn resetFatalNoticeForTest() void {
    fatal_notice_len = 0;
    fatal_notice_quiet = true;
}

/// user config 의 구조가 default config 와 일치하는지 재귀 검증:
/// - object: key set 일치 (missing / unknown 양방향) + 각 value 재귀
/// - 그 외 type: tag 일치 (integer ≠ float, string ≠ bool 등)
///
/// value range / 의미 검증은 caller (각 필드 별로 hardcoded — default 만으로는
/// "1..100" 같은 range 표현 불가).
/// #493 — `std.json.Value` 트리 비교에서 `toml.Value` 트리 비교로 옮겼다. 구조는
/// 그대로다: 사용자 문서와 `defaultConfigToml` 을 파싱한 기준 문서를 같은 자리에서
/// 비교해 key set · 중첩 · 타입을 검사한다.
/// #655 — 사용자 트리를 **스키마에 맞게 고친다.** 예전 이름은 `validateStructure` 였고 하는
/// 일은 *거부* 였다 — 키가 없거나, 모르거나, 타입이 다르면 그 자리에서 종료했다.
///
/// 이제 셋 다 고치고 안내에 담는다 (SPEC 원칙 5 · §7.3):
///
///   - **없는 키** — 아무것도 안 한다. `parse` 가 `root.table.get(...)` 으로 읽으므로 없으면
///     `Config` 구조체의 기본값이 그대로 남는다. 안내만 담는다.
///   - **모르는 키 · 섹션** — 트리에서 **지운다.** `parse` 는 아는 이름만 꺼내 보므로 지우지
///     않아도 무해하지만, 지워 두면 이 함수가 "고친 트리" 를 넘긴다는 계약이 단순해진다.
///     섹션이면 그 하나만 담는다 — 안의 키를 다 나열하면 안내가 쓸데없이 길어진다.
///   - **타입이 다른 값** — 트리에서 **지운다.** 이것이 지워야 하는 진짜 이유다: 안 지우면
///     `parse` 가 `v.boolean` · `v.string` 으로 읽다가 **터진다** (`auto_start = "yes"`).
///     지우면 없는 키와 같은 길을 타서 기본값이 남는다.
///
/// 숫자끼리는 (`integer` ↔ `float`) 타입이 달라도 지우지 않는다 — `parseFloat` 가 둘 다 받고,
/// `size_point = 14.0` 같은 표기를 오류로 만들 이유가 없다.
///
/// **해시맵을 돌면서 지우지 않는다.** 지울 키를 먼저 모아 두고 순회가 끝난 뒤 지운다 —
/// `StringHashMap` 은 순회 중 수정이 안전하지 않다.
/// `doc` 는 기본 템플릿 글자 (빠진 키의 차례), `user_doc` 은 사용자 파일 글자 (모르는 키의
/// 차례 — #796) 다.
fn repairStructure(user: toml.Value, def: toml.Value, ctx: []const u8, doc: []const u8, user_doc: []const u8) void {
    const user_tag = std.meta.activeTag(user);
    const def_tag = std.meta.activeTag(def);
    if (user_tag != .table or def_tag != .table) return;

    // ① 스키마에 있는데 파일에 없는 키 — 안내만.
    //
    // **차례가 기본 문서의 차례다.** `toml.Table` 은 `StringHashMap` 이라 순회가 해시
    // 순서고, 그대로 쓰면 `fullscreen · switch_tab7 · split_down · switch_tab5 …` 처럼
    // 무작위로 나온다. 사용자는 이 목록을 **파일과 한 줄씩 대조**하는데 (v0.9.2 → v0.9.3
    // 업그레이드가 45 줄짜리였다) 순서가 섞이면 대조 자체가 안 된다. SPEC §7.3 이
    // "스키마 순서대로" 라고 적은 것이 이 뜻이다.
    var order_buf: [MAX_SCHEMA_KEYS][]const u8 = undefined;
    const ordered = schemaKeyOrder(doc, ctx, &order_buf);
    for (ordered) |key| {
        if (def.table.get(key) == null) continue;
        if (user.table.get(key) != null) continue;
        var path_buf: [256]u8 = undefined;
        noticeMissing(joinPath(&path_buf, ctx, key));
    }
    // 문서에서 못 찾은 키가 남아 있으면 (스키마와 문서가 갈린 경우) 빠뜨리지 않는다 —
    // 차례는 잃어도 **안내를 잃지는 않는다**.
    var def_iter = def.table.iterator();
    while (def_iter.next()) |entry| {
        const key = entry.key_ptr.*;
        if (user.table.get(key) != null) continue;
        if (containsKey(ordered, key)) continue;
        var path_buf: [256]u8 = undefined;
        noticeMissing(joinPath(&path_buf, ctx, key));
    }

    // ② 파일에 있는데 스키마에 없는 키 — 지우고 "지우세요" 로.
    //
    // #796 — **차례가 사용자 파일의 차례다.** ① 과 같은 이유다 — 해시 순서로 세우면 사용자가
    // 목록을 파일과 대조할 수 없다. 파일 글자에서 못 찾은 키 (따옴표 · 점 키) 는 아래 순회가
    // 끝에 붙인다. 차례는 잃어도 안내를 잃지는 않는다.
    var file_buf: [MAX_FILE_KEYS][]const u8 = undefined;
    const file_order = fileKeyOrder(user_doc, ctx, &file_buf);
    for (file_order) |key| {
        if (def.table.get(key) != null) continue;
        if (user.table.get(key) == null) continue;
        var path_buf: [256]u8 = undefined;
        noticeUnknown(joinPath(&path_buf, ctx, key));
    }
    while (true) {
        var drop_buf: [64][]const u8 = undefined;
        var drop_n: usize = 0;
        var user_iter = user.table.iterator();
        while (user_iter.next()) |entry| {
            const key = entry.key_ptr.*;
            if (def.table.get(key) != null) continue;
            // #493 — `_` prefix 를 주석 대용으로 허용하던 예외는 없앤 채로 둔다. TOML 에는 `#`
            // 주석이 있으므로 우회가 필요 없고, `_shell` 같은 오타가 조용히 무시되면 안 된다.
            if (!containsKey(file_order, key)) {
                var path_buf: [256]u8 = undefined;
                noticeUnknown(joinPath(&path_buf, ctx, key));
            }
            drop_buf[drop_n] = key;
            drop_n += 1;
            if (drop_n == drop_buf.len) break;
        }
        // 순회 중 지우면 iterator 가 깨진다 — 다 훑은 뒤에 지운다. 지우지 못한 채
        // 다음 pass 로 넘어가면 같은 키를 또 안내하게 되므로, 남김없이 지운다.
        for (drop_buf[0..drop_n]) |key| _ = user.table.remove(key);
        if (drop_n < drop_buf.len) break;
    }

    // ③ 양쪽에 있는 키 — 타입을 보고, 테이블이면 한 단계 더 들어간다.
    //
    // 타입이 어긋난 값은 **반드시** 트리에서 빠져야 한다. 남겨 두면 `parse` 가
    // `v.boolean` · `v.string` 으로 읽다가 터진다 — 부팅을 막지 않겠다는 것이
    // 이 이슈이므로 여기서 새는 것이 곧 이슈의 재발이다. 그래서 한 자리도 놓치지
    // 않도록, 버퍼가 가득 차면 (= 아직 남았을 수 있다) 다시 훑는다. 지울 것이
    // 없는 pass 에서 끝나므로 유한하다.
    while (true) {
        var bad_buf: [64][]const u8 = undefined;
        var bad_n: usize = 0;
        var rec_iter = def.table.iterator();
        while (rec_iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const u_val = user.table.get(key) orelse continue;
            var path_buf: [256]u8 = undefined;
            const path = joinPath(&path_buf, ctx, key);

            const ut = std.meta.activeTag(u_val);
            const dt = std.meta.activeTag(entry.value_ptr.*);
            if (ut != dt) {
                // TOML 은 `8` 을 integer, `8.0` 을 float 으로 읽는다. 숫자 자리에 숫자를
                // 적은 것을 타입 오류로 보면 안 된다 — 값 폴백이 둘 다 받는다.
                const both_numeric = (ut == .integer or ut == .float) and (dt == .integer or dt == .float);
                if (!both_numeric) {
                    noticeBadValue(path, messages.config_notice_used_default);
                    bad_buf[bad_n] = key;
                    bad_n += 1;
                    if (bad_n == bad_buf.len) break;
                    continue;
                }
            }
            if (ut == .table) repairStructure(u_val, entry.value_ptr.*, path, doc, user_doc);
        }
        // 순회 중 지우면 iterator 가 깨진다 — 다 훑은 뒤에 지운다.
        for (bad_buf[0..bad_n]) |key| _ = user.table.remove(key);
        if (bad_n < bad_buf.len) break;
    }
}

/// 한 섹션이 가질 수 있는 키 수의 상한. `[keys]` 가 38 개로 가장 크다.
const MAX_SCHEMA_KEYS = 128;

fn containsKey(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// 기본 문서에서 `section` 에 속한 키를 **적힌 차례대로** 뽑는다. 최상위는
/// `"(top-level)"` — 첫 `[header]` 앞의 키들이다.
///
/// 값 트리가 아니라 **문서 본문**을 보는 이유: 파서가 주는 것은 해시맵이라 차례가
/// 없다. 생성기가 적은 차례가 곧 사용자 파일의 차례이므로, 안내를 그 차례로 세우면
/// 위에서 아래로 훑으며 고칠 수 있다.
fn schemaKeyOrder(doc: []const u8, section: []const u8, out: [][]const u8) []const []const u8 {
    const want_top = std.mem.eql(u8, section, "(top-level)");
    var n: usize = 0;
    var in_section = want_top;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const close = std.mem.findScalar(u8, line, ']') orelse continue;
            const name = line[1..close];
            in_section = !want_top and std.mem.eql(u8, name, section);
            continue;
        }
        if (!in_section) continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) continue;
        if (n == out.len) break;
        out[n] = key;
        n += 1;
    }
    return out[0..n];
}

/// #796 — 사용자 파일에서 한 섹션이 가질 수 있는 키 수의 상한. 넘으면 나머지는 해시 순서로
/// 끝에 붙는다 (안내는 잃지 않는다).
const MAX_FILE_KEYS = 256;

/// #796 — 사용자 파일에서 `section` 의 키를 **적힌 차례대로** 뽑는다. `schemaKeyOrder` 와 같은
/// 방식이고, 하위 섹션 머리 (`[section.x]`, 최상위면 `[x]`) 의 첫 이름도 그 자리 차례로 넣는다 —
/// 모르는 섹션도 안내에 한 줄로 서기 때문이다. 같은 이름은 한 번만 넣는다.
fn fileKeyOrder(doc: []const u8, section: []const u8, out: [][]const u8) []const []const u8 {
    const want_top = std.mem.eql(u8, section, "(top-level)");
    var n: usize = 0;
    var in_section = want_top;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const key: []const u8 = if (line[0] == '[') blk: {
            const close = std.mem.findScalar(u8, line, ']') orelse continue;
            const name = std.mem.trim(u8, line[1..close], " \t");
            in_section = !want_top and std.mem.eql(u8, name, section);
            // 하위 섹션의 첫 이름 — 최상위면 머리 이름 전체의 첫 조각, 아니면 `section.` 뒤의 첫 조각.
            const rest = if (want_top)
                name
            else if (name.len > section.len + 1 and std.mem.startsWith(u8, name, section) and name[section.len] == '.')
                name[section.len + 1 ..]
            else
                continue;
            const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
            break :blk std.mem.trim(u8, rest[0..dot], " \t");
        } else blk: {
            if (!in_section) continue;
            const eq = std.mem.findScalar(u8, line, '=') orelse continue;
            break :blk std.mem.trim(u8, line[0..eq], " \t");
        };
        if (key.len == 0 or containsKey(out[0..n], key)) continue;
        if (n == out.len) break;
        out[n] = key;
        n += 1;
    }
    return out[0..n];
}

/// `ctx.key` 를 만든다. 최상위면 `key` 그대로다.
fn joinPath(buf: []u8, ctx: []const u8, key: []const u8) []const u8 {
    if (std.mem.eql(u8, ctx, "(top-level)")) return key;
    return std.mem.print(buf, "{s}.{s}", .{ ctx, key }) catch key;
}

// --- Tests ---

test "#501 config 를 만들지 못하면 안내를 만들고 시작을 막지 않는다" {
    const allocator = std.testing.allocator;
    const rt: Runtime = .{ .io = std.testing.io, .environ = .empty, .gpa = std.testing.allocator };

    // 존재하지 않는 디렉터리 아래 — `createFileAbsolute` 가 실패한다. 실제 config
    // 경로를 건드리지 않으므로 이 test 는 사용자 파일에 영향이 없다.
    const path = "/tildaz-test-nonexistent-dir-9f3a/config_0.toml";
    const notice = Config.createDefault(rt, allocator, path, "/bin/bash");

    // **안내가 만들어져야 한다.** 예전에는 `catch return` 으로 삼켜서 사용자가 아무
    // 것도 못 받았고, 다음 실행에도 같은 일이 반복됐다.
    try std.testing.expect(notice != null);
    defer allocator.free(notice.?);

    // #495 형식 — 경로가 첫 줄이다.
    try std.testing.expect(std.mem.startsWith(u8, notice.?, "Config: " ++ path));
    // **결과 상태를 말해야 한다.** 오류만 알려 주고 "그래서 지금 어떤 상태인가" 를
    // 빼면 사용자는 자기 설정이 적용됐는지 모른 채 쓰게 된다 — 이 이슈의 원래 증상과
    // 사실상 같아진다.
    try std.testing.expect(std.mem.find(u8, notice.?, "default settings") != null);
}

test "#758 읽을 수 없는 config 는 덮어쓰지 않고, 끊어진 링크는 가리키던 자리에 기본 config 를 쓴다" {
    // 권한 · 링크를 쓰는 test 라 POSIX 만 돈다.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    // config 폴더를 이 임시 폴더로 돌린다 (`paths.configDir` 가 `XDG_CONFIG_HOME/<앱>` 을 쓴다).
    const env = try allocator.printSentinel("XDG_CONFIG_HOME={s}", .{root}, 0);
    defer allocator.free(env);
    const block = [_:null]?[*:0]const u8{env.ptr};
    const rt: Runtime = .{ .io = io, .environ = .{ .block = .{ .slice = &block } }, .gpa = std.testing.allocator };
    try tmp.dir.createDirPath(io, app_id.name);
    var cfg_dir = try tmp.dir.openDir(io, app_id.name, .{});
    defer cfg_dir.close(io);
    const previous_index = instance_context.workerIndex();
    defer if (previous_index) |i| instance_context.setWorkerIndex(i);

    // ① 쓰기만 되는 파일 (권한 200). 예전에는 "없음" 으로 보고 기본 템플릿을 그 위에 썼다.
    const user_text = "hotkey = \"F5\"\n";
    try cfg_dir.writeFile(io, .{ .sub_path = "config_5.toml", .data = user_text });
    {
        const f = try cfg_dir.openFile(io, "config_5.toml", .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o200));
    }
    // root 처럼 권한과 무관하게 읽히는 환경이면 이 갈래를 만들 수 없다.
    if (cfg_dir.openFile(io, "config_5.toml", .{})) |f| {
        f.close(io);
        return error.SkipZigTest;
    } else |_| {}
    instance_context.setWorkerIndex(5);
    {
        const cfg = Config.load(rt, allocator, try allocator.dupe(u8, "/bin/bash"));
        defer cfg.deinit(allocator);
        defer clearConfigNotice();
        const notice = cfg.load_notice orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, notice, "AccessDenied") != null);
        try std.testing.expect(std.mem.find(u8, notice, "The file was not changed.") != null);
    }
    {
        const f = try cfg_dir.openFile(io, "config_5.toml", .{ .mode = .write_only });
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o600));
    }
    const kept = try cfg_dir.readFileAlloc(io, "config_5.toml", allocator, .limited(1024));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings(user_text, kept);

    // ② 끊어진 링크 — 정말 없는 것이라 가리키던 자리에 기본 config 를 쓴다 (빈자리를 채움).
    const target = try std.Io.Dir.path.join(allocator, &.{ root, "missing.toml" });
    defer allocator.free(target);
    try cfg_dir.symLink(io, target, "config_6.toml", .{});
    instance_context.setWorkerIndex(6);
    {
        const cfg = Config.load(rt, allocator, try allocator.dupe(u8, "/bin/bash"));
        defer cfg.deinit(allocator);
        defer clearConfigNotice();
        try std.testing.expect(cfg.load_notice == null);
    }
    const written = try tmp.dir.readFileAlloc(io, "missing.toml", allocator, .limited(64 * 1024));
    defer allocator.free(written);
    try std.testing.expect(std.mem.startsWith(u8, written, "# TildaZ config"));
}

test "#501 안내는 Config 소유이고 deinit 이 정확히 한 번 해제한다" {
    const allocator = std.testing.allocator;

    // `Config{}` 를 그대로 deinit 할 수 없다 — 기본값이 comptime 리터럴이라 `deinit`
    // 이 static 메모리를 free 한다. `load` 경로는 `defaultOwned` 로 owned 로 만든
    // 뒤에만 deinit 대상이 된다 (그 함수 주석의 "모든 load 경로가 owned").
    const shell = try allocator.dupe(u8, "/bin/bash");
    var config = Config.defaultOwned(allocator, shell);
    config.load_notice = try allocator.dupe(u8, "Config: /x");

    // `showLoadNotice` 는 필드만 비우고 **해제하지 않는다** — host 마다 호출 시점이
    // 달라 거기서 해제하면 이중 해제 위험이 생긴다. 해제는 `deinit` 한 곳이다.
    // testing allocator 가 leak 과 double-free 를 잡으므로 이 test 가 그 계약을
    // 고정한다.
    allocator.free(config.load_notice.?);
    config.load_notice = null;
    config.deinit(allocator);
}

test "#758 문법이 깨진 config 는 시작을 막지 않고 기본값 안내를 만든다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    defer clearConfigNotice();
    const a = arena.allocator();
    const path = "/home/user/.config/tildaz/config_4.toml";
    // 섹션 머리의 `]` 를 빠뜨렸다 — 값 트리를 만들 수 없는 문법 오류다.
    const broken = "shell = \"/bin/sh\"\n[window\nwidth_percent = 50\n";
    try std.testing.expectError(error.InvalidConfig, Config.parse(a, broken, path));
    // **fatal 로 담지 않는다** — 예전에는 여기 담겨 host 가 안내 후 종료했다.
    try std.testing.expect(pendingFatalNotice() == null);

    // `Config.load` 가 이 본문으로 기본값 안내를 만든다 (파일을 못 읽은 #501 과 같은 갈래).
    const notice = try configErrorMessageAlloc(a, parse_error_buf[0..parse_error_len], path);
    try std.testing.expect(std.mem.startsWith(u8, notice, "Config: " ++ path ++ "\n\n"));
    // 어디를 고칠지 (위치) 와 지금 상태 (기본값 · 파일은 그대로) 를 함께 말한다.
    try std.testing.expect(std.mem.find(u8, notice, "Line ") != null);
    try std.testing.expect(std.mem.find(u8, notice, "started with default settings") != null);
    try std.testing.expect(std.mem.find(u8, notice, "The file was not changed") != null);
}

/// #758 `resolveFonts` 시험용 — 이름표로 "설치돼 있나" 를 답한다. 목록에 없으면 설치돼 있다.
const FakeFonts = struct {
    missing: []const []const u8 = &.{},
    unknown: []const []const u8 = &.{},

    fn has(list: []const []const u8, name: []const u8) bool {
        for (list) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    fn availability(self: *const FakeFonts, name: []const u8) FontAvailability {
        if (has(self.missing, name)) return .missing;
        if (has(self.unknown, name)) return .unknown;
        return .installed;
    }
};

/// 폰트 목록만 채운 config. 이름은 `std.testing.allocator` 로 복사해 `deinit` 과 `resolveFonts` 가
/// 해제하는 것까지 누수 검사에 걸리게 한다.
fn fontConfigForTest(names: []const []const u8) !Config {
    var c: Config = .{};
    c.shell = "";
    for (c.font_families[0..]) |*f| f.* = "";
    for (names, 0..) |n, i| c.font_families[i] = try std.testing.allocator.dupe(u8, n);
    c.font_family_count = @intCast(names.len);
    return c;
}

fn expectFontChain(config: *const Config, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, @as(usize, config.font_family_count));
    for (expected, config.font_families[0..expected.len]) |e, f| try std.testing.expectEqualStrings(e, f);
    for (config.font_families[expected.len..]) |f| try std.testing.expectEqual(@as(usize, 0), f.len);
}

test "#758 적은 주 폰트가 없으면 OS 의 고정폭 폰트로 띄우고 알린다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    var config = try fontConfigForTest(&.{ "User Mono", "User Emoji" });
    defer config.deinit(std.testing.allocator);

    const fonts: FakeFonts = .{ .missing = &.{"User Mono"} };
    config.resolveFonts(std.testing.allocator, &fonts, FakeFonts.availability);

    try std.testing.expect(!config.font_unusable);
    try expectFontChain(&config, &.{ system_monospace_font, "User Emoji" });
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), n.count);
    try std.testing.expect(std.mem.find(u8, n.repaired, "font.family" ++ messages.config_notice_item_sep ++ "\"User Mono\" is not installed, using " ++ system_monospace_font) != null);
}

test "#758 기본값 그대로인 주 폰트가 없으면 알리지 않고 OS 폰트로 띄운다" {
    // macOS 는 기본 폰트가 곧 OS 폰트 (Menlo) 라 이 경우가 생기지 않는다 — 기본 폰트가 없으면
    // OS 폰트도 없는 것이고, 그건 아래 "OS 폰트마저 없으면" 시험의 몫이다.
    if (std.mem.eql(u8, Defaults.font_family, system_monospace_font)) return error.SkipZigTest;
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    var config = try fontConfigForTest(&.{Defaults.font_family});
    defer config.deinit(std.testing.allocator);

    const fonts: FakeFonts = .{ .missing = &.{Defaults.font_family} };
    config.resolveFonts(std.testing.allocator, &fonts, FakeFonts.availability);

    try std.testing.expect(!config.font_unusable);
    try expectFontChain(&config, &.{system_monospace_font});
    // 사용자가 고른 이름이 아니다 — 매 시작마다 안내를 띄우지 않는다.
    try std.testing.expect(pendingConfigNotice() == null);
}

test "#758 없는 대체 폰트는 빼고, 적은 이름만 알린다 — 남은 순서는 그대로다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    const default_fallback = Defaults.glyph_fallback[0];
    var config = try fontConfigForTest(&.{ "User Mono", "Kept A", "User Emoji", default_fallback, "Kept B" });
    defer config.deinit(std.testing.allocator);

    const fonts: FakeFonts = .{ .missing = &.{ "User Emoji", default_fallback } };
    config.resolveFonts(std.testing.allocator, &fonts, FakeFonts.availability);

    try std.testing.expect(!config.font_unusable);
    try expectFontChain(&config, &.{ "User Mono", "Kept A", "Kept B" });
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    // 기본 대체 폰트는 로그에만 남는다.
    try std.testing.expectEqual(@as(usize, 1), n.count);
    try std.testing.expect(std.mem.find(u8, n.repaired, "font.glyph_fallback" ++ messages.config_notice_item_sep ++ "\"User Emoji\" is not installed, dropped") != null);
}

test "#758 OS 폰트마저 없으면 목록을 그대로 두고 쓸 수 없다고 표시한다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    var config = try fontConfigForTest(&.{ "User Mono", "User Emoji" });
    defer config.deinit(std.testing.allocator);

    const fonts: FakeFonts = .{ .missing = &.{ "User Mono", system_monospace_font } };
    config.resolveFonts(std.testing.allocator, &fonts, FakeFonts.availability);

    // host 가 이것을 보고 종료한다. 목록은 안내 문구가 적은 이름을 그대로 보여 주게 남긴다.
    try std.testing.expect(config.font_unusable);
    try expectFontChain(&config, &.{ "User Mono", "User Emoji" });
    try std.testing.expect(pendingConfigNotice() == null);
}

test "#758 설치 여부를 판정하지 못한 폰트는 그대로 둔다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    var config = try fontConfigForTest(&.{ "User Mono", "User Emoji" });
    defer config.deinit(std.testing.allocator);

    // 판정 실패를 "없음" 으로 읽으면 정상 폰트를 OS 폰트로 바꿔 버린다.
    const fonts: FakeFonts = .{ .unknown = &.{ "User Mono", "User Emoji" } };
    config.resolveFonts(std.testing.allocator, &fonts, FakeFonts.availability);

    try std.testing.expect(!config.font_unusable);
    try expectFontChain(&config, &.{ "User Mono", "User Emoji" });
    try std.testing.expect(pendingConfigNotice() == null);
}

test "#316 · #495 config 오류는 경로를 첫 줄에 정확히 한 번 담는다" {
    // #655 로 값 오류가 전부 폴백이 되고 #758 이 TOML 구문 오류를 기본값 안내로 돌린 뒤, 이 봉투를
    // 쓰는 것은 기본값 안내 (`load_notice`) 와 **남은 fatal 하나** (전역 hotkey 중복) 다. 본보기도
    // 그 fatal 로 든다 — 없어진 문구를 본보기로 쓰면 test 가 죽은 상수를 붙잡아 둔다.
    const message = try configErrorMessageAlloc(
        std.testing.allocator,
        messages.config_hotkey_duplicate_fallback_msg,
        "/home/user/.config/tildaz/config_7.toml",
    );
    defer std.testing.allocator.free(message);

    // #495 — 경로가 **첫 줄**이다. 사용자가 오류 내용을 읽기 전에 눈에 들어와야 한다.
    try std.testing.expectEqualStrings(
        "Config: /home/user/.config/tildaz/config_7.toml\n\n" ++
            messages.config_hotkey_duplicate_fallback_msg,
        message,
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, message, "/home/user/.config/tildaz/config_7.toml"));
}

test "#316 · #495 어떤 오류 종류든 경로가 같은 자리에 온다" {
    const bodies = [_][]const u8{
        // 파싱 오류도 이제 같은 형식을 지난다 — 예전엔 자기 본문에 `Path:` 를 넣었다.
        "Failed to parse config file.\n\nLine 12, column 3\nError: UnexpectedToken",
        "Failed to parse config file.\n\nError: UnexpectedToken",
        "Configuration: failed to parse \"hotkey\" value \"plain-t\".",
        "Configuration: \"window.width_percent\" must be a number.",
        // #655 — 본보기는 **지금 존재하는** 문구여야 한다. 예전에는 여기 세 줄이
        // `missing required key` · `unknown key` · `type mismatch` 였는데, 그 갈래가
        // 전부 폴백이 되면서 문구 자체가 없어졌다. 봉투는 남은 fatal 이 그대로 쓴다.
        "Configuration: unknown theme \"Missing\"\n\nAvailable themes:\nTilda",
        "Failed to parse config file.",
    };
    const config_paths = [_][]const u8{
        "/home/user/.config/tildaz/config_0.toml",
        "/Users/user/.config/tildaz/config_3.toml",
        "C:\\Users\\user\\AppData\\Roaming\\tildaz\\config_12.toml",
    };

    for (bodies) |body| {
        for (config_paths) |config_path| {
            const message = try configErrorMessageAlloc(std.testing.allocator, body, config_path);
            defer std.testing.allocator.free(message);
            // 경로가 앞, 본문이 뒤 — 순서가 뒤집혔다 (#495).
            try std.testing.expect(std.mem.startsWith(u8, message, "Config: "));
            try std.testing.expect(std.mem.endsWith(u8, message, body));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, message, config_path));
        }
    }

    // 긴 경로도 잘리지 않는다 — 조립이 `allocPrint` 라 상한이 없다. 경로가 앞으로
    // 옮겨졌으므로 이제 `startsWith` 로 본다 (#495).
    var long_path: [5000]u8 = undefined;
    @memset(&long_path, 'x');
    const long_message = try configErrorMessageAlloc(std.testing.allocator, messages.config_error_fallback_msg, &long_path);
    defer std.testing.allocator.free(long_message);
    try std.testing.expect(std.mem.startsWith(u8, long_message, "Config: " ++ test_text.repeat("x", 5000)));
    try std.testing.expect(std.mem.endsWith(u8, long_message, messages.config_error_fallback_msg));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, long_message, &long_path));
}

/// 기본 template 의 한 줄을 바꿔 파싱한다 — 값 폴백 test 의 공통 뼈대.
///
/// 부분 할당이 남을 수 있어 (`load` 의 catch 주석) arena 로 감싼다.
///
/// #820 — arena 는 **힙에 둔다.** `parse` 가 `arena.allocator()` (= arena 의 주소) 를 전역
/// `notice_allocator` 에 심는다. 지역 변수로 두고 값으로 복사해 돌려주면 그 주소는 끝난
/// 스택 자리를 가리키고, `deinit` 의 `clearConfigNotice` 가 그 자리를 arena 로 읽는다.
/// Zig 0.17 Windows 에서 그 자리가 덮여 `ArenaAllocator.free` 의 `.?` 가 panic 했다.
const ValueCase = struct {
    arena: *std.heap.ArenaAllocator,
    config: Config,

    fn deinit(self: *ValueCase) void {
        // **안내를 먼저 비운다.** `parse` 가 이 arena 를 안내용 allocator 로 심었으므로
        // arena 를 먼저 내리면 죽은 allocator 로 해제하게 된다.
        clearConfigNotice();
        self.arena.deinit();
        std.testing.allocator.destroy(self.arena);
        resetFatalNoticeForTest();
    }

    fn notice() ConfigNotice {
        return pendingConfigNotice() orelse @panic("안내가 비어 있다 — 폴백이 조용히 지나갔다");
    }
};

fn parseWithReplaced(needle: []const u8, with: []const u8) !ValueCase {
    clearConfigNotice();
    resetFatalNoticeForTest();
    const arena = try std.testing.allocator.create(std.heap.ArenaAllocator);
    errdefer std.testing.allocator.destroy(arena);
    arena.* = .init(std.testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const full = try defaultConfigToml(a, Defaults.shell, Defaults.hotkeyFor(0));
    const broken = try replaceFirst(a, full, needle, with);
    // **어떤 값이 와도 돌아온다.** 여기서 에러가 나면 원칙 5 가 깨진 것이다.
    const config = try Config.parse(a, broken, "/home/user/.config/tildaz/config_0.toml");
    return .{ .arena = arena, .config = config };
}

/// 기본 template 에서 한 section 을 통째로 지운다 — "예전 버전이 쓴 config" 를
/// 만드는 가장 정확한 방법이다. 문구를 손으로 적으면 schema 가 넓어질 때 test 가
/// 조용히 현실과 갈린다.
fn tomlWithoutSection(allocator: std.mem.Allocator, doc: []const u8, header: []const u8, next_header: []const u8) ![]u8 {
    const from = std.mem.find(u8, doc, header) orelse return error.TestUnexpectedResult;
    const to = std.mem.find(u8, doc, next_header) orelse return error.TestUnexpectedResult;
    return std.mem.concat(allocator, u8, &.{ doc[0..from], doc[to..] });
}

test "#655 [input] 이 없는 v0.9.2 config 도 뜬다 — 기본값 + 안내" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();

    // #577 이 재현 조건으로 쓰던 그 파일이다. 그때는 **죽었고** (문구만 담았다) 지금은 뜬다 —
    // SPEC 원칙 5 가 바꾼 것이 정확히 이 줄이다.
    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    const old = try tomlWithoutSection(allocator, full, "\n[input]\n", "\n[keys]\n");
    defer allocator.free(old);

    var config = try Config.parse(allocator, old, "/home/user/.config/tildaz/config_0.toml");
    defer config.deinit(allocator);

    // 부팅을 막지 않는다. fatal 은 담기지 않아야 한다.
    try std.testing.expect(pendingFatalNotice() == null);
    // 그 자리는 기본값이다.
    try std.testing.expectEqual(default_macos_option_as_alt, config.macos_option_as_alt);

    // 안내에는 빠진 키가 나와야 한다 — 사용자가 무엇을 넣어야 하는지 알아야 고친다.
    const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, notice.repaired, "input") != null);
    try std.testing.expectEqual(@as(usize, 0), notice.removable.len);
}

test "#655 pane 액션이 빠진 config 도 뜬다 — 빠진 액션마다 한 줄" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();

    // v0.9.3 이 더한 pane 액션 15 개가 없는 config.
    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    const old = try tomlWithoutSection(allocator, full, "\n# Panes\n", "\n# Clipboard\n");
    defer allocator.free(old);

    var config = try Config.parse(allocator, old, "/home/user/.config/tildaz/config_0.toml");
    defer config.deinit(allocator);

    try std.testing.expect(pendingFatalNotice() == null);
    const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;

    // **한 번에 다 알려 준다.** 예전에는 첫 오류 하나만 담아서, 15 개를 고치려면 고치고
    // 재시작하기를 15 번 해야 했다 (`#577 첫 오류만 담는다` 테스트가 그 동작을 고정했다).
    try std.testing.expect(notice.count >= 15);
    try std.testing.expect(std.mem.find(u8, notice.repaired, "keys.split_left") != null);
    try std.testing.expect(std.mem.find(u8, notice.repaired, "keys.zoom_pane") != null);

    // 빠진 액션은 기본 바인딩으로 돈다.
    try std.testing.expect(config.key_binding_count > 0);
}

test "#655 모르는 키는 지우라고 안내하고, 부팅은 막지 않는다" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();

    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    const with_junk = try allocator.print("{s}\nbogus_key = 1\n", .{full});
    defer allocator.free(with_junk);

    var config = try Config.parse(allocator, with_junk, "/home/user/.config/tildaz/config_0.toml");
    defer config.deinit(allocator);

    try std.testing.expect(pendingFatalNotice() == null);
    const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    // "지울 것" 묶음에 들어가야 한다 — "넣을 것" 과 사용자가 할 일이 다르다.
    try std.testing.expect(std.mem.find(u8, notice.removable, "bogus_key") != null);
    try std.testing.expectEqual(@as(usize, 0), notice.repaired.len);
}

test "#796 모르는 키 · 섹션은 파일에 적힌 차례대로 안내한다" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();

    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    // 최상위 키는 첫 섹션 머리보다 앞이어야 한다 (TOML). 이름은 일부러 사전 순 · 해시 순과 다르게 섞는다.
    const first_header = std.mem.find(u8, full, "\n[") orelse return error.TestUnexpectedResult;
    var names: [24][]const u8 = undefined;
    var name_bufs: [24][16]u8 = undefined;
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(allocator);
    for (&names, &name_bufs, 0..) |*name, *buf, i| {
        // 23, 0, 17, 6, 11, … — 7 씩 건너뛴 차례 (24 와 서로소라 모두 한 번씩 나온다).
        name.* = try std.mem.print(buf, "zz_{d:0>2}", .{(i * 7 + 23) % 24});
        try top.print(allocator, "{s} = 1\n", .{name.*});
    }
    const text = try std.mem.concat(allocator, u8, &.{
        full[0..first_header],
        "\n",
        top.items,
        full[first_header..],
        "\n[bogus_b]\nx = 1\n[bogus_a]\ny = 1\n",
    });
    defer allocator.free(text);

    var config = try Config.parse(allocator, text, "/home/user/.config/tildaz/config_0.toml");
    defer config.deinit(allocator);

    const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    // 최상위 키 24 개 → 섹션 둘 (`bogus_b` 가 먼저) 의 차례로 선다.
    var pos: usize = 0;
    for (names) |name| {
        var line_buf: [32]u8 = undefined;
        const line = try std.mem.print(&line_buf, "  {s}\n", .{name});
        const at = std.mem.findPos(u8, notice.removable, pos, line) orelse return error.TestUnexpectedResult;
        pos = at + line.len;
    }
    const b = std.mem.findPos(u8, notice.removable, pos, "  bogus_b\n") orelse return error.TestUnexpectedResult;
    _ = std.mem.findPos(u8, notice.removable, b, "  bogus_a\n") orelse return error.TestUnexpectedResult;
}

test "#719 parse 밖에서 읽어도 빠진 줄 · 틀린 값은 config 가 없을 때와 같은 값이다" {
    const allocator = std.testing.allocator;
    const Case = struct { text: []const u8, auto_start: bool, hotkey: []const u8 };
    const cases = [_]Case{
        // 빠진 줄 — 기본값.
        .{ .text = "", .auto_start = Defaults.auto_start, .hotkey = Defaults.hotkeyFor(4) },
        // 형이 틀림 — 기본값 (`parse` 의 `repairStructure` 와 같다).
        .{ .text = "auto_start = \"yes\"\nhotkey = 7\n", .auto_start = Defaults.auto_start, .hotkey = Defaults.hotkeyFor(4) },
        // 읽을 수 없는 키 — 그 번호의 기본 키 (`parse` 와 같다).
        .{ .text = "hotkey = \"nosuchkey\"\n", .auto_start = Defaults.auto_start, .hotkey = Defaults.hotkeyFor(4) },
        // 제대로 적은 값은 그대로.
        .{ .text = "auto_start = true\nhotkey = \"F7\"\n", .auto_start = true, .hotkey = "F7" },
        .{ .text = "auto_start = false\n", .auto_start = false, .hotkey = Defaults.hotkeyFor(4) },
    };
    for (cases) |c| {
        var parser: toml.Parser(toml.Table) = .init(allocator);
        defer parser.deinit();
        var parsed = try parser.parseString(c.text);
        defer parsed.deinit();
        try std.testing.expectEqual(c.auto_start, autoStartOrDefault(&parsed.value));
        try std.testing.expectEqualStrings(c.hotkey, hotkeyTextOrDefault(&parsed.value, 4));
    }
}

test "#718 shell · [font] 가 빠진 config 도 deinit 이 상수를 해제하지 않는다" {
    // 빠진 키를 기본값으로 채울 때 comptime 상수를 그대로 두면 `deinit` 이 그것을 해제한다.
    // testing allocator 는 자기가 주지 않은 메모리의 해제를 잡는다 — 그 자리를 지킨다.
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();
    var config = try Config.parse(allocator, "[input]\ncopy_on_select = true\n", "/home/user/.config/tildaz/config_1.toml");
    defer config.deinit(allocator);
    try std.testing.expectEqualStrings(Defaults.shell, config.shell);
    try std.testing.expectEqualStrings(Defaults.font_family, config.font_families[0]);
    try std.testing.expect(config.copy_on_select);
}

test "#718 빠진 줄은 config 가 없을 때와 같은 값이다 — hotkey · shell · 폰트 체인" {
    const allocator = std.testing.allocator;

    // hotkey — 경로의 번호로 고른다. 줄이 없을 때와 값이 틀렸을 때 모두.
    const cases = [_]struct { path: []const u8, toml_text: []const u8, index: u32 }{
        .{ .path = "/home/user/.config/tildaz/config_3.toml", .toml_text = "[input]\n", .index = 3 },
        .{ .path = "/home/user/.config/tildaz/config_2.toml", .toml_text = "hotkey = \"nosuchkey\"\n", .index = 2 },
    };
    for (cases) |c| {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        var config = try Config.parse(allocator, c.toml_text, c.path);
        defer config.deinit(allocator);
        try std.testing.expectEqual(Hotkey.fromString(Defaults.hotkeyFor(c.index)).?, config.hotkey);
    }

    // shell — `load` 가 넘긴 셸 (`$SHELL`) 이다. 넘긴 값은 복사해 쓴다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        var config = try Config.parseWithShell(allocator, "[input]\n", "/home/user/.config/tildaz/config_0.toml", "/opt/homebrew/bin/zsh");
        defer config.deinit(allocator);
        try std.testing.expectEqualStrings("/opt/homebrew/bin/zsh", config.shell);
    }

    // 폰트 — 빠진 쪽만 기본값이다.
    const font_cases = [_]struct { toml_text: []const u8, primary: []const u8, fallback_count: usize }{
        // family 만 — 기본 대체 목록이 붙는다 (예전에는 대체가 하나도 없었다).
        .{ .toml_text = "[font]\nfamily = \"Iosevka\"\n", .primary = "Iosevka", .fallback_count = Defaults.glyph_fallback.len },
        // glyph_fallback 만 — 주 폰트는 기본값이다 (예전에는 첫 대체 폰트가 주 폰트였다).
        .{ .toml_text = "[font]\nglyph_fallback = [\"A\", \"B\"]\n", .primary = Defaults.font_family, .fallback_count = 2 },
        // 빈 목록은 "대체 없이" 라는 뜻이라 그대로 둔다.
        .{ .toml_text = "[font]\nfamily = \"Iosevka\"\nglyph_fallback = []\n", .primary = "Iosevka", .fallback_count = 0 },
    };
    for (font_cases) |c| {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        var config = try Config.parse(allocator, c.toml_text, "/home/user/.config/tildaz/config_0.toml");
        defer config.deinit(allocator);
        try std.testing.expectEqualStrings(c.primary, config.font_families[0]);
        try std.testing.expectEqual(c.fallback_count + 1, @as(usize, config.font_family_count));
    }
}

test "#527 macos_smoothing — 기본은 끔, 적으면 따르고, 없거나 틀리면 기본값 + 안내" {
    const allocator = std.testing.allocator;
    const path = "/home/user/.config/tildaz/config_0.toml";
    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    const default_line = "macos_smoothing   = false";
    try std.testing.expect(std.mem.find(u8, full, default_line) != null);

    // ① 새 config 는 끔이고 안내가 없다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        var config = try Config.parse(allocator, full, path);
        defer config.deinit(allocator);
        try std.testing.expect(!config.macos_font_smoothing);
        try std.testing.expect(pendingConfigNotice() == null);
    }
    // ② `true` 를 적으면 따른다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const on = try replaceFirst(allocator, full, default_line, "macos_smoothing = true");
        defer allocator.free(on);
        var config = try Config.parse(allocator, on, path);
        defer config.deinit(allocator);
        try std.testing.expect(config.macos_font_smoothing);
    }
    // ③ 줄이 없는 옛 config — 기본값이고, 빠진 키로 안내한다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const old = try replaceFirst(allocator, full, default_line, "");
        defer allocator.free(old);
        var config = try Config.parse(allocator, old, path);
        defer config.deinit(allocator);
        try std.testing.expect(!config.macos_font_smoothing);
        const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, notice.repaired, "font.macos_smoothing") != null);
    }
    // ④ 형이 틀리면 지워져 기본값이 남는다 — `v.boolean` 이 터지지 않는다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const broken = try replaceFirst(allocator, full, default_line, "macos_smoothing = \"no\"");
        defer allocator.free(broken);
        var config = try Config.parse(allocator, broken, path);
        defer config.deinit(allocator);
        try std.testing.expect(pendingFatalNotice() == null);
        try std.testing.expect(!config.macos_font_smoothing);
        const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, notice.repaired, "macos_smoothing") != null);
    }
}

test "#656 copy_on_select — 기본은 꺼짐, 적으면 따르고, 없거나 틀리면 기본값 + 안내" {
    const allocator = std.testing.allocator;
    const path = "/home/user/.config/tildaz/config_0.toml";
    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    const default_line = "copy_on_select = false";
    try std.testing.expect(std.mem.find(u8, full, default_line) != null);

    // ① 새 config 는 꺼짐이고 안내가 없다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        var config = try Config.parse(allocator, full, path);
        defer config.deinit(allocator);
        try std.testing.expect(!config.copy_on_select);
        try std.testing.expect(pendingConfigNotice() == null);
    }
    // ② `true` 를 적으면 따른다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const on = try replaceFirst(allocator, full, default_line, "copy_on_select = true");
        defer allocator.free(on);
        var config = try Config.parse(allocator, on, path);
        defer config.deinit(allocator);
        try std.testing.expect(config.copy_on_select);
    }
    // ③ 줄이 없는 옛 config — 기본값이고, 빠진 키로 안내한다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const old = try replaceFirst(allocator, full, default_line, "");
        defer allocator.free(old);
        var config = try Config.parse(allocator, old, path);
        defer config.deinit(allocator);
        try std.testing.expect(!config.copy_on_select);
        const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, notice.repaired, "input.copy_on_select") != null);
    }
    // ④ 형이 틀리면 지워져 기본값이 남는다 — `v.boolean` 이 터지지 않는다.
    {
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        clearConfigNotice();
        defer clearConfigNotice();
        const broken = try replaceFirst(allocator, full, default_line, "copy_on_select = \"yes\"");
        defer allocator.free(broken);
        var config = try Config.parse(allocator, broken, path);
        defer config.deinit(allocator);
        try std.testing.expect(pendingFatalNotice() == null);
        try std.testing.expect(!config.copy_on_select);
        const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, notice.repaired, "copy_on_select") != null);
    }
}

test "#655 타입이 틀린 값은 지워져 기본값이 남는다 — parse 가 터지지 않는다" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();
    clearConfigNotice();
    defer clearConfigNotice();

    // `auto_start` 는 bool 인데 문자열을 적었다. 트리에서 지우지 않으면 `parse` 가
    // `v.boolean` 으로 읽다가 **터진다** — 이 테스트가 그 자리를 지킨다.
    const full = try defaultConfigToml(allocator, Defaults.shell, Defaults.hotkeyFor(0));
    defer allocator.free(full);
    // #683 — 기본값이 빌드 종류마다 달라서 (dev `false`) 양식에 실제로 들어간 줄을 찾는다.
    const default_line = if (Defaults.auto_start) "auto_start        = true" else "auto_start        = false";
    const broken = try replaceFirst(allocator, full, default_line, "auto_start        = \"yes\"");
    defer allocator.free(broken);

    var config = try Config.parse(allocator, broken, "/home/user/.config/tildaz/config_0.toml");
    defer config.deinit(allocator);

    try std.testing.expect(pendingFatalNotice() == null);
    try std.testing.expectEqual(Defaults.auto_start, config.auto_start);
    const notice = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, notice.repaired, "auto_start") != null);
}

/// 테스트용 — 첫 번째 `needle` 을 `with` 로 바꾼다.
///
/// 못 찾으면 **에러**다. 조용히 원본을 돌려주면 기본 config 의 서식이 바뀐 날
/// 테스트가 아무것도 검사하지 않으면서 통과한다.
fn replaceFirst(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    const at = std.mem.find(u8, haystack, needle) orelse return error.NeedleNotFound;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, haystack[0..at]);
    try out.appendSlice(allocator, with);
    try out.appendSlice(allocator, haystack[at + needle.len ..]);
    return out.toOwnedSlice(allocator);
}

test "#577 정상 config 는 문구를 담지 않는다" {
    const allocator = std.testing.allocator;
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const full = try defaultConfigToml(arena.allocator(), Defaults.shell, Defaults.hotkeyFor(0));

    _ = try Config.parse(arena.allocator(), full, "/home/user/.config/tildaz/config_0.toml");

    // 담긴 것이 없어야 한다 — 있으면 host 가 정상 부팅을 오류로 끊는다.
    try std.testing.expectEqual(@as(?[]const u8, null), pendingFatalNotice());

    // #655 — **안내도 없어야 한다.** 이것이 이 이슈에서 가장 위험한 회귀 자리다:
    // `repairStructure` 가 대조하는 기준 (`schemaReferenceToml`) 과 생성기가 적는 문서
    // (`defaultConfigToml`) 가 갈리면, 아무 잘못 없는 사용자가 **뜰 때마다** 다이얼로그를
    // 본다. 지금은 앞이 뒤를 그대로 부르지만 그 사실을 test 가 붙잡고 있어야 한다.
    if (pendingConfigNotice()) |n| {
        std.debug.print("\n정상 config 가 안내를 만들었다 ({d} 줄):\n{s}{s}\n", .{ n.count, n.repaired, n.removable });
        return error.CleanConfigProducedNotice;
    }
}

test "DockPosition.fromString" {
    try std.testing.expectEqual(DockPosition.top, DockPosition.fromString("top").?);
    try std.testing.expectEqual(DockPosition.bottom, DockPosition.fromString("bottom").?);
    try std.testing.expectEqual(@as(?DockPosition, null), DockPosition.fromString("nope"));
}

test "terminal font defaults use the cross-platform logical size contract" {
    const config = Config{};
    const spec = config.terminalFontSpec();

    try std.testing.expectEqual(@as(u8, 15), Defaults.font_size_point);
    try std.testing.expectEqual(@as(f32, @floatFromInt(Defaults.font_size_point)), spec.size_logical);
    try std.testing.expectEqual(@as(f32, 1.0), spec.cell_width_ratio);
    try std.testing.expectEqual(@as(f32, 1.1), spec.line_height_ratio);
}

test "default config TOML uses the common terminal font defaults" {
    const allocator = std.testing.allocator;
    const doc = try schemaReferenceToml(allocator);
    defer allocator.free(doc);

    var parser: toml.Parser(toml.Table) = .init(allocator);
    defer parser.deinit();
    var parsed = try parser.parseString(doc);
    defer parsed.deinit();

    const font = parsed.value.get("font").?.table;
    try std.testing.expectEqual(@as(i64, 15), font.get("size_point").?.integer);
    try std.testing.expectEqual(@as(f64, 1.1), font.get("line_height_ratio").?.float);

    // #493 — 확정한 키 순서 (결정 10) 를 문서 자체로 고정한다. 순서가 흐트러지면
    // "부르는 법 → 안에서 도는 것 → 언제 뜨는가 → 어떻게 보이는가 → 한계" 의 의도가
    // 사라진다. TOML 은 파싱이 순서와 무관하므로 파싱 결과로는 잡히지 않는다.
    const order = [_][]const u8{
        "hotkey",   "shell",  "auto_start", "auto_start_hidden", "theme", "max_scroll_lines",
        "[window]", "[font]",
    };
    var at: usize = 0;
    for (order) |needle| {
        const found = std.mem.findPos(u8, doc, at, needle) orelse return error.TestUnexpectedResult;
        at = found + needle.len;
    }
    // 최상위 스칼라가 테이블 헤더보다 뒤에 오면 TOML 이 그 테이블 소속으로 해석한다.
    const first_header = std.mem.find(u8, doc, "[window]").?;
    try std.testing.expect(std.mem.find(u8, doc, "max_scroll_lines").? < first_header);
}

test "explicit line height ratio is preserved when parsing" {
    const allocator = std.testing.allocator;
    const json_text = @constCast(try schemaReferenceToml(allocator));
    defer allocator.free(json_text);

    const expected = "line_height_ratio = 1.1";
    const offset = std.mem.find(u8, json_text, expected) orelse return error.TestUnexpectedResult;
    const value_offset = offset + expected.len - 3;
    @memcpy(json_text[value_offset .. value_offset + 3], "0.9");

    // #451 — 정상 문서라 `parse` 가 fatal 경로 (config 경로 조회) 로 가지 않는다.
    // 그래서 `Environ.empty` 로 두어 테스트가 기계의 환경에 안 묶이게 한다.
    const config = try Config.parse(allocator, json_text, "/tmp/config_0.toml");
    defer config.deinit(allocator);
    try std.testing.expectEqual(@as(f32, 0.9), config.line_height_ratio);
}

test "#558 기본 config 가 Windows 의 공백 경로 인용법을 알려 준다" {
    // 오류 다이얼로그의 예시 목록에는 넣지 않기로 했다 (escape 가 겹친 문자열이라
    // 깔끔한 한 줄짜리 예시 넷 옆에 두면 흔한 경우의 가독성을 해친다). 그래서 이
    // 주석과 CONFIG.md 가 유일한 안내다 — 조용히 사라지면 안내가 통째로 없어진다.
    const alloc = std.testing.allocator;
    const doc = try defaultConfigToml(alloc, "/bin/bash", Defaults.hotkeyFor(0));
    defer alloc.free(doc);

    const quoted_example =
        \\"\"C:\\Program Files\\Git\\bin\\bash.exe\""
    ;
    try std.testing.expect(std.mem.find(u8, doc, quoted_example) != null);
    try std.testing.expect(std.mem.find(u8, doc, "the first space ends the executable path") != null);
}

// ---------------------------------------------------------------------------
// #655 — 값 폴백. 예전에는 아래 30 여 자리가 전부 `error.InvalidConfig` 였고
// **단 한 자리도 test 가 없었다** (`expectParseInvalid` 를 쓰는 test 가 0 건이었다).
// 폴백으로 바꾸면서 자리마다 갈래를 하나씩 고정한다.
// ---------------------------------------------------------------------------

test "#655 범위 밖 숫자는 기본값이 아니라 경계로 clamp 한다" {
    // 사용자가 `1000` 이라고 적은 것은 "아주 넓게" 라는 뜻이다. 기본값 100 으로
    // 되돌리면 그 의도에서 더 멀어진다 (SPEC §7.3).
    var c = try parseWithReplaced("width_percent   = 50.0", "width_percent   = 1000.0");
    defer c.deinit();
    try std.testing.expectEqual(@as(f32, 100.0), c.config.width_percent);
    try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, "window.width_percent") != null);
    try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, "100") != null);
}

test "#929 always_on_top defaults to false and reads true" {
    try std.testing.expect(!Defaults.always_on_top);
    var c = try parseWithReplaced("always_on_top     = false", "always_on_top     = true");
    defer c.deinit();
    try std.testing.expect(c.config.always_on_top);
}

test "#877 on_last_tab_close 는 quit · hide 를 읽고 모르는 값은 기본값으로 돌린다" {
    // #900 — 기본값은 `quit` 이다 (#877 이 `hide` 로 바꿨다가 되돌렸다).
    try std.testing.expectEqual(OnLastTabClose.quit, default_on_last_tab_close);
    {
        var c = try parseWithReplaced("on_last_tab_close = \"quit\"", "on_last_tab_close = \"hide\"");
        defer c.deinit();
        try std.testing.expectEqual(OnLastTabClose.hide, c.config.on_last_tab_close);
    }
    {
        var c = try parseWithReplaced("on_last_tab_close = \"quit\"", "on_last_tab_close = \"new_tab\"");
        defer c.deinit();
        try std.testing.expectEqual(OnLastTabClose.quit, c.config.on_last_tab_close);
        try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, "on_last_tab_close") != null);
    }
}

test "#900 옛 키 hidden_start 는 읽지 않고, 안내가 새 이름과 옛 이름을 함께 알린다" {
    try std.testing.expect(Defaults.auto_start_hidden);
    // 업그레이드한 사용자의 파일 — 템플릿이 모든 키를 적어서 옛 이름이 `false` 로 남아 있다.
    var c = try parseWithReplaced(
        if (Defaults.auto_start_hidden) "auto_start_hidden = true" else "auto_start_hidden = false",
        "hidden_start     = false",
    );
    defer c.deinit();
    // 옛 줄이 이기지 않는다 — 새 기본값 (숨김) 이 간다.
    try std.testing.expectEqual(Defaults.auto_start_hidden, c.config.auto_start_hidden);
    const n = ValueCase.notice();
    try std.testing.expect(std.mem.find(u8, n.repaired, "auto_start_hidden") != null);
    try std.testing.expect(std.mem.find(u8, n.removable, "hidden_start") != null);
}

test "#655 아래쪽 범위 밖도 경계로 들어온다" {
    var c = try parseWithReplaced("max_scroll_lines  = 10000", "max_scroll_lines  = 1");
    defer c.deinit();
    try std.testing.expectEqual(@as(u32, 100), c.config.max_scroll_lines);
}

test "#655 정수 필드의 범위 밖 — font.size_point" {
    var c = try parseWithReplaced("size_point        = 15", "size_point        = 9999");
    defer c.deinit();
    try std.testing.expectEqual(@as(u8, 72), c.config.font_size_point);
}

test "#655 모르는 이름의 enum 값은 기본값으로 돌고, 부팅은 막지 않는다" {
    var c = try parseWithReplaced("dock_position   = \"top\"", "dock_position   = \"sideways\"");
    defer c.deinit();
    try std.testing.expectEqual(default_dock_position, c.config.dock_position);
    try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, "window.dock_position") != null);
}

test "#655 모르는 테마 이름 — 기본 테마로 돌고 목록은 로그로 간다" {
    var c = try parseWithReplaced("theme             = \"Tilda\"", "theme             = \"Nonesuch\"");
    defer c.deinit();
    try std.testing.expectEqual(default_theme, c.config.theme);
    const n = ValueCase.notice();
    try std.testing.expect(std.mem.find(u8, n.repaired, "theme") != null);
    // 18 개 테마 이름이 다이얼로그로 쏟아지면 나머지 안내가 밀린다 — 항목 하나만 선다.
    // 항목은 키 줄과 설명 줄 두 줄이다 (#781) — 구분자로 센다.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, n.repaired, messages.config_notice_item_sep));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, n.repaired, "\n"));
}

test "#655 읽을 수 없는 hotkey 는 기본 hotkey 로 돌고 부팅은 된다" {
    // 기준 문서의 hotkey 는 `Defaults.hotkeyFor(0)` 파생이다 — 개발 빌드는 표를 거꾸로
    // 읽어 `F10` 이므로 (#654) 리터럴 `"F1"` 로 찾으면 그 빌드에서만 못 찾는다.
    var needle_buf: [32]u8 = undefined;
    const needle = try std.mem.print(&needle_buf, "hotkey            = \"{s}\"", .{Defaults.hotkeyFor(0)});
    var c = try parseWithReplaced(needle, "hotkey            = \"nosuchkey\"");
    defer c.deinit();
    try std.testing.expect(pendingFatalNotice() == null);
    try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, "hotkey") != null);
}

test "#895 쓸 수 없는 hotkey 는 안내에 이유와 쓰는 키를 적는다" {
    var needle_buf: [32]u8 = undefined;
    const needle = try std.mem.print(&needle_buf, "hotkey            = \"{s}\"", .{Defaults.hotkeyFor(0)});
    var key_buf: [64]u8 = undefined;
    const used = hotkeyDisplay(&key_buf, Hotkey.fromString(Defaults.hotkeyFor(0)).?);
    const cases = [_]struct { value: []const u8, reason: []const u8 }{
        .{ .value = "shift+t", .reason = messages.config_notice_hotkey_reason_needs_modifier },
        .{ .value = "t", .reason = messages.config_notice_hotkey_reason_needs_modifier },
        .{ .value = "capslock", .reason = messages.config_notice_hotkey_reason_needs_modifier },
        .{ .value = "nosuchkey", .reason = messages.config_notice_hotkey_reason_unknown },
        .{ .value = "ctrl+/", .reason = messages.config_notice_hotkey_reason_unknown },
    };
    for (cases) |case| {
        var with_buf: [64]u8 = undefined;
        const with = try std.mem.print(&with_buf, "hotkey            = \"{s}\"", .{case.value});
        var c = try parseWithReplaced(needle, with);
        defer c.deinit();
        var want_buf: [128]u8 = undefined;
        const want = try std.mem.print(&want_buf, messages.config_notice_hotkey_rejected_format, .{ case.value, case.reason, used });
        try std.testing.expect(std.mem.find(u8, ValueCase.notice().repaired, want) != null);
    }
}

test "#895 [keys] 의 수식키 이유는 Shift 를 따로 말한다 — Insert 만 Shift 하나로 된다" {
    const cases = [_]struct { key: []const u8, reason: []const u8 }{
        .{ .key = "shift+t", .reason = messages.config_notice_key_reason_needs_modifier },
        .{ .key = "t", .reason = messages.config_notice_key_reason_needs_modifier },
        .{ .key = "shift+left", .reason = messages.config_notice_key_reason_needs_modifier },
        .{ .key = "insert", .reason = messages.config_notice_key_reason_needs_modifier_insert },
        .{ .key = "[Insert]", .reason = messages.config_notice_key_reason_needs_modifier_insert },
    };
    for (cases) |case| {
        clearConfigNotice();
        resetFatalNoticeForTest();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        defer clearConfigNotice();
        const a = arena.allocator();
        const full = try defaultConfigToml(a, Defaults.shell, Defaults.hotkeyFor(0));
        const at = (std.mem.find(u8, full, "\ncopy ") orelse return error.TestUnexpectedResult) + 1;
        const line_end = std.mem.findScalarPos(u8, full, at, '\n') orelse return error.TestUnexpectedResult;
        const close = std.mem.findScalarLast(u8, full[at..line_end], ']') orelse return error.TestUnexpectedResult;
        const extra = try std.mem.concat(a, u8, &.{ ", \"", case.key, "\"" });
        const broken = try std.mem.concat(a, u8, &.{ full[0 .. at + close], extra, full[at + close ..] });
        _ = try Config.parse(a, broken, "/home/user/.config/tildaz/config_0.toml");
        const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        var want_buf: [128]u8 = undefined;
        const want = try std.mem.print(&want_buf, messages.config_notice_key_dropped_format, .{ "copy", case.key, case.reason });
        try std.testing.expect(std.mem.find(u8, n.repaired, want) != null);
    }
    resetFatalNoticeForTest();
}

test "#655 [keys] 의 읽을 수 없는 조합 하나는 버리고, 같은 액션의 나머지 키는 남는다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // **arena 보다 늦게 선언한다.** defer 는 역순이라 이래야 안내를 먼저 비운다 —
    // `parse` 가 이 arena 를 안내용 allocator 로 심으므로, arena 가 먼저 죽으면
    // 죽은 allocator 로 해제하게 된다.
    defer clearConfigNotice();
    const a = arena.allocator();
    const full = try defaultConfigToml(a, Defaults.shell, Defaults.hotkeyFor(0));
    // `copy` 의 목록에 쓰레기 하나를 끼워 넣는다. 줄 머리의 `copy ` 로 찾는다 — 그냥 `copy` 면
    // 그보다 앞의 `[input] copy_on_select` (#656) 를 잡는다.
    const at = (std.mem.find(u8, full, "\ncopy ") orelse return error.TestUnexpectedResult) + 1;
    const line_end = std.mem.findScalarPos(u8, full, at, '\n') orelse return error.TestUnexpectedResult;
    const close = std.mem.findScalarLast(u8, full[at..line_end], ']') orelse return error.TestUnexpectedResult;
    const broken = try std.mem.concat(a, u8, &.{
        full[0 .. at + close],
        ", \"ctrl+shift+nosuchkey\"",
        full[at + close ..],
    });

    const config = try Config.parse(a, broken, "/home/user/.config/tildaz/config_0.toml");

    try std.testing.expect(pendingFatalNotice() == null);
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, n.repaired, "nosuchkey") != null);
    // 버린 것은 **그 항목 하나**다 — 기본 config 의 바인딩 수가 그대로여야 한다.
    var clean_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer clean_arena.deinit();
    clearConfigNotice();
    const clean = try Config.parse(clean_arena.allocator(), full, "/home/user/.config/tildaz/config_0.toml");
    try std.testing.expectEqual(clean.key_binding_count, config.key_binding_count);
}

/// #758 — 테스트용: 그 조합을 가진 액션과 몇 번 실렸는지.
fn keyOwnerForTest(config: *const Config, text: []const u8) struct { action: ?KeyAction, seen: usize } {
    const parsed = switch (parseHotkeyString(text, .app_binding)) {
        .ok => |v| v,
        else => return .{ .action = null, .seen = 0 },
    };
    const combo = Hotkey.fromParsed(parsed);
    var found: ?KeyAction = null;
    var seen: usize = 0;
    for (config.key_bindings[0..config.key_binding_count]) |b| {
        if (std.meta.eql(b.hotkey, combo)) {
            found = b.action;
            seen += 1;
        }
    }
    return .{ .action = found, .seen = seen };
}

test "#758 [keys] 두 액션에 같은 키를 직접 적으면 둘 다 쓰지 않는다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // **arena 보다 늦게 선언한다.** defer 는 역순이라 이래야 안내를 먼저 비운다 —
    // `parse` 가 이 arena 를 안내용 allocator 로 심으므로, arena 가 먼저 죽으면
    // 죽은 allocator 로 해제하게 된다.
    defer clearConfigNotice();
    const a = arena.allocator();
    // 두 액션 모두 기본 키가 아닌 같은 조합을 적었다. 예전에는 액션 순서로 `new_tab` 이 가졌다.
    const doc =
        \\shell = "/bin/sh"
        \\[keys]
        \\new_tab = ["ctrl+shift+9"]
        \\close_tab = ["ctrl+shift+9"]
        \\
    ;
    const config = try Config.parse(a, doc, "/home/user/.config/tildaz/config_0.toml");

    try std.testing.expect(pendingFatalNotice() == null);
    // 어느 쪽도 그 조합을 갖지 않는다.
    try std.testing.expectEqual(@as(usize, 0), keyOwnerForTest(&config, "ctrl+shift+9").seen);
    // 키를 모두 잃은 두 액션은 기본 키로 돌아간다.
    for ([_]KeyAction{ .new_tab, .close_tab }) |action| {
        for (defaultBindings(action)) |text| {
            try std.testing.expectEqual(@as(?KeyAction, action), keyOwnerForTest(&config, text).action);
        }
    }
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, n.repaired, "keys.new_tab" ++ messages.config_notice_item_sep ++ "\"ctrl+shift+9\" is also set for close_tab") != null);
    try std.testing.expect(std.mem.find(u8, n.repaired, "keys.close_tab" ++ messages.config_notice_item_sep ++ "\"ctrl+shift+9\" is also set for new_tab") != null);
}

test "#758 [keys] 바꾼 키가 기본 키를 이긴다 — 액션 순서와 무관하다" {
    // `new_tab` 은 `KeyAction` 에서 `open_config` 보다 앞이다. 예전 규칙 (먼저 넣은 쪽이 이김) 이면
    // 첫 경우에 사용자가 바꾼 `open_config` 가 졌다. 두 방향 모두 바꾼 쪽이 이겨야 순서와 무관하다.
    const Case = struct { changed: KeyAction, victim: KeyAction };
    const cases = [_]Case{
        .{ .changed = .open_config, .victim = .new_tab },
        .{ .changed = .new_tab, .victim = .open_config },
    };
    for (cases) |c| {
        clearConfigNotice();
        resetFatalNoticeForTest();
        defer resetFatalNoticeForTest();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        defer clearConfigNotice();
        const a = arena.allocator();

        // 생성기가 쓰는 모양처럼 **진 쪽도 파일에 기본 키 그대로** 적혀 있다.
        const victim_key = defaultBindings(c.victim)[0];
        const doc = try a.print(
            \\shell = "/bin/sh"
            \\[keys]
            \\{s} = ["{s}"]
            \\{s} = ["{s}"]
            \\
        , .{ c.changed.configName(), victim_key, c.victim.configName(), victim_key });
        const config = try Config.parse(a, doc, "/home/user/.config/tildaz/config_0.toml");

        const owner = keyOwnerForTest(&config, victim_key);
        try std.testing.expectEqual(@as(usize, 1), owner.seen);
        try std.testing.expectEqual(@as(?KeyAction, c.changed), owner.action);
        // 진 쪽은 그 키를 잃고, 안내는 **한 줄**이다 — 기본 키로 다시 채우며 같은 키로 한 번 더 지지 않는다.
        const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
        const line = try a.print("keys.{s}" ++ messages.config_notice_item_sep ++ "\"{s}\" is already used by {s}", .{ c.victim.configName(), victim_key, c.changed.configName() });
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, n.repaired, line));
    }
}

test "#693 같은 액션 안의 중복은 조용히 하나로 합친다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    defer clearConfigNotice(); // arena 보다 늦게 선언 — 위 테스트와 같은 이유.
    const a = arena.allocator();
    // config 글자는 세 platform 이 같다. Windows 에서만 두 표기가 같은 조합 (`VK_OEM_PLUS`) 으로 풀린다.
    const doc =
        \\shell = "/bin/sh"
        \\[keys]
        \\increase_font_size = ["ctrl+shift+=", "ctrl+shift+plus"]
        \\
    ;
    const config = try Config.parse(a, doc, "/home/user/.config/tildaz/config_0.toml");

    try std.testing.expect(pendingFatalNotice() == null);
    // "이미 쓰였다" 안내가 없어야 한다. 다른 액션은 이 문서에 없어 "넣었다" 안내가 함께 생길 수 있다.
    if (pendingConfigNotice()) |n| {
        try std.testing.expect(std.mem.find(u8, n.repaired, "increase_font_size") == null);
    }

    var n_up: usize = 0;
    for (config.key_bindings[0..config.key_binding_count]) |b| {
        if (b.action == .increase_font_size) n_up += 1;
    }
    try std.testing.expectEqual(@as(usize, if (is_windows) 1 else 2), n_up);

    // 합쳐진 뒤에도 그 조합은 그 액션으로 풀린다. 기호 키는 창 안 단축키 (`app_binding`) 에서만 받으므로
    // 전역 hotkey 용 `Hotkey.fromString` 이 아니라 이 경로로 만든다.
    const combo = Hotkey.fromParsed(switch (parseHotkeyString("ctrl+shift+=", .app_binding)) {
        .ok => |v| v,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqual(KeyAction.increase_font_size, (bindingWithHotkey(config.key_bindings[0..config.key_binding_count], combo) orelse return error.TestUnexpectedResult).action);
}

test "#655 [font] 섹션이 통째로 없어도 뜬다 — 기본 폰트 chain 이 남는다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // **arena 보다 늦게 선언한다.** defer 는 역순이라 이래야 안내를 먼저 비운다 —
    // `parse` 가 이 arena 를 안내용 allocator 로 심으므로, arena 가 먼저 죽으면
    // 죽은 allocator 로 해제하게 된다.
    defer clearConfigNotice();
    const a = arena.allocator();
    const full = try defaultConfigToml(a, Defaults.shell, Defaults.hotkeyFor(0));
    const no_font = try tomlWithoutSection(a, full, "\n[font]\n", "\n[input]\n");

    // 예전 코드는 `root.table.get("font").?` 로 여기서 **패닉** 했다. 스키마가
    // 거부해 주던 덕에 닿지 않던 자리인데, 거부를 걷어 내면 바로 열린다.
    const config = try Config.parse(a, no_font, "/home/user/.config/tildaz/config_0.toml");

    try std.testing.expect(pendingFatalNotice() == null);
    try std.testing.expectEqual(DEFAULT_FONT_CHAIN_COUNT, config.font_family_count);
    try std.testing.expectEqualStrings(Defaults.font_family, config.font_families[0]);
}

test "#655 빈 font.family 는 기본 chain 으로 되돌아간다 — 빈 이름을 host 로 넘기지 않는다" {
    clearConfigNotice();
    resetFatalNoticeForTest();
    defer resetFatalNoticeForTest();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // **arena 보다 늦게 선언한다.** defer 는 역순이라 이래야 안내를 먼저 비운다 —
    // `parse` 가 이 arena 를 안내용 allocator 로 심으므로, arena 가 먼저 죽으면
    // 죽은 allocator 로 해제하게 된다.
    defer clearConfigNotice();
    // 기본 폰트 이름이 platform 마다 달라 치환 대신 최소 문서를 쓴다.
    const doc =
        \\shell = "/bin/sh"
        \\[font]
        \\family = ""
        \\
    ;
    const config = try Config.parse(arena.allocator(), doc, "/home/user/.config/tildaz/config_0.toml");

    try std.testing.expect(pendingFatalNotice() == null);
    // 빈 이름은 값을 읽을 수 없는 것이라 기본 폰트로 간다 (#282 C2).
    try std.testing.expect(config.font_families[0].len > 0);
    try std.testing.expectEqual(DEFAULT_FONT_CHAIN_COUNT, config.font_family_count);
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, n.repaired, "font.family") != null);
}

test "#781 안내 항목은 다이얼로그에서 설명을 다음 줄에 들여 쓰고, 로그에는 한 줄로 남는다" {
    try std.testing.expectEqualStrings(
        "  {s}:\n    missing, using the default",
        messages.config_notice_missing_format,
    );
    try std.testing.expectEqualStrings(
        "  {s} -- missing, using the default",
        comptime noticeLogFormat(messages.config_notice_missing_format),
    );
    try std.testing.expectEqualStrings(
        "  keys.{s} -- \"{s}\" is also set for {s}, so neither uses it",
        comptime noticeLogFormat(messages.config_notice_key_contested_format),
    );
    // 설명이 없는 항목은 그대로다.
    try std.testing.expectEqualStrings("  {s}", comptime noticeLogFormat(messages.config_notice_unknown_format));
}

test "#655 안내 본문은 '넣을 것' 과 '지울 것' 을 나눠 세운다" {
    var buf: [1024]u8 = undefined;
    const body = configNoticeMessage(&buf, null, .{
        .repaired = "  input -- missing, using the default\n",
        .removable = "  bogus_key\n",
        .count = 2,
        .truncated = false,
    });
    // 사용자가 파일에서 할 일이 반대다 — 섞어 세우면 줄마다 어느 쪽인지 다시 읽어야 한다.
    // 마지막 줄은 **빠져나갈 길**이다 — 고칠 것이 너무 많으면 파일을 버리는 쪽이 빠르다.
    try std.testing.expectEqualStrings(
        messages.config_notice_repaired_header ++ "\n" ++
            "  input -- missing, using the default\n" ++
            "\n" ++ messages.config_notice_removable_header ++ "\n" ++
            "  bogus_key\n" ++
            "\n" ++ messages.config_notice_reset_hint,
        body,
    );
}

test "#758 안내의 목록 끝에는 빈 줄이 하나다 — 두 묶음 사이 간격과 같다" {
    var buf: [1024]u8 = undefined;
    const body = configNoticeMessage(&buf, null, .{
        .repaired = "  input -- missing, using the default\n",
        .removable = "",
        .count = 1,
        .truncated = false,
    });
    try std.testing.expect(std.mem.endsWith(u8, body, "the default\n\n" ++ messages.config_notice_reset_hint));
    try std.testing.expect(std.mem.find(u8, body, "\n\n\n") == null);
}

test "#758 버퍼가 모자라 줄 중간에서 끊기면 그 줄을 닫고 잘림 문구를 다음 줄에 세운다" {
    // 목록 자리가 10 바이트뿐이라 머리글 중간에서 끊긴다.
    const reserve = 1 + messages.config_notice_truncated_msg.len + 1 + 1 + messages.config_notice_reset_hint.len;
    var buf: [reserve + 10]u8 = undefined;
    const body = configNoticeMessage(&buf, null, .{
        .repaired = "  input -- missing, using the default\n",
        .removable = "",
        .count = 1,
        .truncated = false,
    });
    try std.testing.expectEqualStrings(
        messages.config_notice_repaired_header[0..10] ++ "\n" ++
            messages.config_notice_truncated_msg ++ "\n" ++
            "\n" ++ messages.config_notice_reset_hint,
        body,
    );
}

test "#655 빈 묶음의 머리글은 세우지 않는다" {
    var buf: [1024]u8 = undefined;
    const body = configNoticeMessage(&buf, null, .{
        .repaired = "",
        .removable = "  bogus_key\n",
        .count = 1,
        .truncated = false,
    });
    // "지울 것" 만 있는데 "넣을 것" 머리글이 서면, 사용자는 없는 목록을 찾는다.
    try std.testing.expect(std.mem.find(u8, body, messages.config_notice_repaired_header) == null);
    try std.testing.expect(std.mem.startsWith(u8, body, messages.config_notice_removable_header));
}

test "#655 잘렸으면 본문이 그 사실을 말한다" {
    var buf: [1024]u8 = undefined;
    const body = configNoticeMessage(&buf, null, .{
        .repaired = "  a\n",
        .removable = "",
        .count = 999,
        .truncated = true,
    });
    // 여기서 빠지면 사용자는 목록이 전부인 줄 알고 고친 뒤, 다음 실행에서 처음 보는
    // 항목을 또 만난다. 잘림 문구는 **목록의 끝**에 서고, 빠져나갈 길이 그 뒤에 온다 —
    // 잘린 목록일수록 파일을 버리는 쪽이 빠르므로 순서가 이래야 한다.
    try std.testing.expect(std.mem.find(u8, body, messages.config_notice_truncated_msg) != null);
    try std.testing.expect(std.mem.endsWith(u8, body, messages.config_notice_reset_hint));
    const cut = std.mem.find(u8, body, messages.config_notice_truncated_msg).?;
    const hint = std.mem.find(u8, body, messages.config_notice_reset_hint).?;
    try std.testing.expect(cut < hint);
    // #758 — 잘림 문구는 목록 **바로 다음 줄**이다 (빈 줄로 떨어지면 목록과 따로 읽힌다).
    try std.testing.expect(std.mem.endsWith(
        u8,
        body,
        "  a\n" ++ messages.config_notice_truncated_msg ++ "\n\n" ++ messages.config_notice_reset_hint,
    ));
}

test "#655 안내는 한 번만 뜬다 — 두 번째 호출은 담긴 것이 없다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();
    noticeMissing("input");
    try std.testing.expect(pendingConfigNotice() != null);
    // `showConfigNotice` 가 조립 뒤 비우는 것과 같은 동작. 창을 여닫을 때마다 뜨면
    // 드롭다운이 마비된다 (SPEC §7.3).
    clearConfigNotice();
    try std.testing.expect(pendingConfigNotice() == null);
}

test "#655 목록이 아무리 길어도 잘리지 않는다 — 상한 대신 스크롤이다" {
    clearConfigNotice();
    setNoticeAllocator(std.testing.allocator);
    defer clearConfigNotice();

    // 예전에는 두 묶음이 각각 16 KiB 고정이라 여기서 잘렸다. 목록이 길수록 사용자에게
    // 필요한 정보가 많은데 **바로 그때** 잘리는 설계였다. 세 다이얼로그 backend 는 이미
    // 임의 길이를 받아 스크롤한다 — 상한은 우리 쪽에만 있었다.
    var long_path: [400]u8 = undefined;
    @memset(&long_path, 'k');
    var i: usize = 0;
    while (i < 200) : (i += 1) noticeMissing(&long_path);

    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(!n.truncated);
    try std.testing.expectEqual(@as(usize, 200), n.count);
    // 200 항목이 **전부** 담겼다 — 16 KiB 를 훌쩍 넘는다. 항목마다 구분자가 하나다 (#781).
    try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, n.repaired, messages.config_notice_item_sep));
    try std.testing.expect(n.repaired.len > 16 * 1024);
}

test "#655 allocator 가 없으면 줄은 잃어도 잘렸다는 사실은 남는다" {
    clearConfigNotice(); // allocator 까지 버린다
    defer clearConfigNotice();
    // 이 경로는 `Config.load` · `parse` 를 거치지 않은 호출뿐이다. 조용히 넘기지 않는다.
    noticeMissing("input");
    const n = pendingConfigNotice() orelse return error.TestUnexpectedResult;
    try std.testing.expect(n.truncated);
    try std.testing.expectEqual(@as(usize, 1), n.count);
}
