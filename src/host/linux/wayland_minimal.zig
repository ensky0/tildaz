//! Minimal Wayland wire client for the first Linux window milestone.
//!
//! This intentionally avoids linking `libwayland-client` so macOS-hosted Linux
//! cross builds keep working while the Linux backend is still young. It only
//! implements the tiny subset needed to create an `xdg-shell` toplevel with one
//! shared-memory color buffer.

const std = @import("std");
const Runtime = @import("../../runtime.zig").Runtime;
const Timer = @import("../../runtime.zig").Timer;
// #483 2단계 ① — 활성 탭의 `RenderState` 타입을 이름으로 쓰기 위해서다 (`activeRenderState`).
const ghostty = @import("ghostty-vt");
const linux = std.os.linux;
const posix = std.posix;
const session_core = @import("../../session_core.zig");
const terminal_backend = @import("../../terminal.zig");
const terminal_interaction = @import("../../terminal_interaction.zig");
const mouse_report = @import("../../mouse_report.zig");
const tab_interaction = @import("../../tab_interaction.zig");
const tab_actions = @import("../../tab_actions.zig");
const app_actions = @import("../../app_actions.zig");
const tab_layout = @import("../../tab_layout.zig");
const ui_metrics = @import("../../ui_metrics.zig");
const scrollbar = @import("../../scrollbar.zig");
const app_event = @import("../../app_event.zig");
const input_policy = @import("../../input_policy.zig");
const themes = @import("../../themes.zig");
const perf = @import("../../perf.zig");
const log = @import("../../log.zig");
const messages = @import("../../messages.zig");
const command_menu = @import("../../command_menu.zig");
const app_version = @import("../../version.zig");
const search_bar = @import("../../search_bar.zig");
const search_input = @import("../../search_input.zig");
const config_mod = @import("../../config.zig");
const physical_key = @import("../../physical_key.zig");
const key_encode = @import("../../key_encode.zig");
const software_terminal = @import("software_terminal.zig");
const terminal_size = @import("../../font/terminal_size.zig");
const font_spec = @import("../../font/spec.zig");
const pane_draw = @import("../../renderer/pane_draw.zig");
const pane_layout = @import("../../pane_layout.zig");
const run_options = @import("../../run_options.zig");
const dialog_layout = @import("dialog_layout.zig");
const xkb = @import("xkb.zig");
const gbm = @import("gbm.zig");
const egl = @import("egl.zig");
const gl_rects = @import("../../renderer/linux/gl_rects.zig");
const gl_atlas = @import("../../renderer/linux/gl_atlas.zig");
const gl_text = @import("../../renderer/linux/gl_text.zig");
const dbus = @import("dbus.zig");
const kglobalaccel = @import("kglobalaccel.zig");
const focus_policy = @import("focus_policy.zig");
const plasma_placement = @import("plasma_placement.zig");
const cosmic_workspace = @import("cosmic_workspace.zig");
const single_instance = @import("single_instance.zig");
const unix_socket = @import("unix_socket.zig");
/// #451 — `posix.close` 가 없어졌다 (릴리즈 노트 *posix and os.windows removals*).
/// `unix_socket.zig` 이 이미 `posix.system.close` 를 감싸 두었으므로 그대로 쓴다 —
/// 소켓 fd 뿐 아니라 memfd · pipe · DRM fd 도 닫는 방법은 같다.
const closeFd = unix_socket.closeFd;
const checkErr = unix_socket.checkErr;
const sway_ipc = @import("sway_ipc.zig");
const hyprland_ipc = @import("hyprland_ipc.zig");
const signal_exit = @import("../../signal_exit.zig");
const frame_wake = @import("../../frame_wake.zig");
const frame_gate = @import("../../frame_gate.zig");
const gsettings_hotkey = @import("gsettings_hotkey.zig");
const shortcut_sync_linux = @import("../../shortcut_sync/linux.zig");
const about = @import("../../about.zig");
const paths = @import("../../paths.zig");
const shell_validate = @import("../../shell_validate.zig");
const system_open = @import("../../system_open.zig");
const link = @import("../../link.zig");
const dialog_mod = @import("../../dialog.zig");
const hotkey_status = @import("../../hotkey_status.zig");
const key_tool = @import("../../key_tool.zig");
const dialog_linux = @import("../../dialog/linux.zig");
const autostart_notice = @import("../../desktop_setup/autostart_notice.zig");
const instance_context = @import("../../instance_context.zig");
const instances = @import("../../instances.zig");
const instance_identity = @import("instance_identity.zig");

const display_id: u32 = 1;
const registry_id: u32 = 2;
const first_client_alloc_id: u32 = registry_id + 1;

const shm_format_argb8888: u32 = 0;
const shm_format_xrgb8888: u32 = 1;
const default_width: i32 = 640;
const default_height: i32 = 420;
const min_width: i32 = 160;
const min_height: i32 = 120;
/// `config.theme` 가 disk 값 매핑 실패 등으로 null 일 때 fallback. themes
/// 모듈의 첫 entry (= "Tilda" 기본 테마). L13-α 이전엔 항상 이 값을 사용했다.
const fallback_theme = &themes.themes[0];
/// 예전 main loop 의 고정 poll 주기. #770 부터 main loop 는 할 일이 없으면 무한히 자고
/// (`nextPollTimeoutMs`), 이 값은 사건이 깨울 수 없는 두 경우 (GPU 그리기 실패 직후 ·
/// D-Bus watch 를 못 건 경우) 와 dialog inner pump 의 재시도 간격으로만 쓴다.
const frame_poll_ms: i32 = 16;
/// #245 — drag-select auto-scroll tick 간격(ms). 한 tick 당 `sel_autoscroll_step`
/// 줄. 40ms × 3줄 ≈ 75줄/s — 편안한 속도. frame_poll_ms(16) 보다 커 매 frame 마다는
/// 아니고 timestamp 게이트로 throttle.
const sel_autoscroll_interval_ms: i64 = 40;
const sel_autoscroll_step: isize = 3;
const max_buffers_per_size: usize = 2;
/// #277 — compositor 가 공표하는 ARGB8888 modifier 후보 상한. 실측은 AMD 8 종 /
/// NVIDIA 13 종이었다. 넘치면 앞쪽만 본다 (뒤쪽이 더 나을 이유가 없다).
const max_dmabuf_mods: usize = 64;
/// #367 — feedback tranche 수 상한. 실측은 세 기기 모두 3 개.
const max_dmabuf_tranches: usize = 16;
const wl_seat_capability_pointer: u32 = 1;
const wl_seat_capability_keyboard: u32 = 2;
const wl_keyboard_keymap_format_xkb_v1: u32 = 1;
const wl_keyboard_key_state_released: u32 = 0;
const wl_keyboard_key_state_pressed: u32 = 1;
const wl_keyboard_key_state_repeated: u32 = 2;
const wayland_xkb_keycode_offset: u32 = 8;

// Linux input-event-codes BTN_LEFT.
const wl_pointer_button_left: u32 = 0x110;
const wl_pointer_button_state_released: u32 = 0;
const wl_pointer_button_state_pressed: u32 = 1;
const wl_pointer_axis_vertical: u32 = 0;

// wl_seat opcodes (request side, used by `get_pointer` / `get_keyboard`).
const wl_seat_request_get_pointer: u16 = 0;
const wl_seat_request_get_keyboard: u16 = 1;
// #347 — capability 를 잃은 객체를 놓는 destructor. 둘 다 `since="3"` 이라 bound seat 버전이
// 3 미만이면 보낼 수 없다 (그때는 id 만 버린다 — 객체는 남지만 다시 붙을 때 새로 만든다).
const wl_pointer_request_release: u16 = 1;
const wl_keyboard_request_release: u16 = 0;

// zwp_text_input_manager_v3 / zwp_text_input_v3 wire opcodes (v1 of unstable
// protocol — https://wayland.app/protocols/text-input-unstable-v3). Wire-level
// 직접 송수신이라 spec 의 zero-based 선언 순서가 그대로 opcode. v3 spec 은
// enable / disable / set_* state 가 double-buffered — 반드시 마지막에 commit()
// 으로 flush 해야 server 가 적용한다.
const text_input_manager_request_get_text_input: u16 = 1;
const text_input_request_destroy: u16 = 0;
const text_input_request_enable: u16 = 1;
const text_input_request_disable: u16 = 2;
const text_input_request_set_content_type: u16 = 5;
const text_input_request_set_cursor_rectangle: u16 = 6;
const text_input_request_commit: u16 = 7;
// content_hint / content_purpose enum 값 — text-input-unstable-v3 spec
// (wayland.app/protocols/text-input-unstable-v3). terminal purpose 가
// 우리 의도 ("일반 텍스트 입력 + 단축키 raw forward").
const text_input_content_hint_none: u32 = 0x0;
const text_input_content_purpose_terminal: u32 = 13;
const text_input_event_enter: u16 = 0;
const text_input_event_leave: u16 = 1;
const text_input_event_preedit_string: u16 = 2;
const text_input_event_commit_string: u16 = 3;
const text_input_event_delete_surrounding_text: u16 = 4;
const text_input_event_done: u16 = 5;
// wl_keyboard event opcodes — keymap=0 / enter=1 / leave=2 / key=3 / modifiers=4
// / repeat_info=5. 이전엔 enter/leave 무시했는데 L10-α 부터는 keyboard focus 가
// 토글되는 시점에 text input 의 enable / disable + commit 도 함께 트리거한다.
const wl_keyboard_event_keymap: u16 = 0;
const wl_keyboard_event_enter: u16 = 1;
const wl_keyboard_event_leave: u16 = 2;
const wl_keyboard_event_key: u16 = 3;
const wl_keyboard_event_modifiers: u16 = 4;
const wl_keyboard_event_repeat_info: u16 = 5;

// zwlr_layer_shell_v1 / zwlr_layer_surface_v1 wire opcodes (unstable v1 — 출처
// https://wayland.app/protocols/wlr-layer-shell-unstable-v1). L8-α 의 핵심
// protocol — Tilda-style drop-down 처럼 compositor 의 output edge 에 anchor
// 한 surface 를 만든다. xdg-shell toplevel 과는 별도 경로 — 둘 다 만들 필요는
// 없고, layer-shell 이 advertise 됐을 때만 layer-shell 경로 사용 (없으면
// xdg-shell fallback, Capability Strategy 표대로).
const zwlr_layer_shell_v1_request_get_layer_surface: u16 = 0;
const zwlr_layer_shell_v1_request_destroy: u16 = 1;
const zwlr_layer_surface_v1_request_set_size: u16 = 0;
const zwlr_layer_surface_v1_request_set_anchor: u16 = 1;
const zwlr_layer_surface_v1_request_set_exclusive_zone: u16 = 2;
const zwlr_layer_surface_v1_request_set_margin: u16 = 3;
const zwlr_layer_surface_v1_request_set_keyboard_interactivity: u16 = 4;
// opcode 5 = get_popup (set_layer 아님 — #205 진단 cycle 발견, 우리 코드 미사용)
const zwlr_layer_surface_v1_request_ack_configure: u16 = 6;
/// `set_layer` 는 since version 2. layer_shell version 1 환경에서 송신 시
/// protocol error → BrokenPipe. KWin Plasma 6 은 v4 이상 (안전).
const zwlr_layer_surface_v1_request_set_layer: u16 = 8;
const zwlr_layer_surface_v1_request_destroy: u16 = 7;
const zwlr_layer_surface_v1_event_configure: u16 = 0;
const zwlr_layer_surface_v1_event_closed: u16 = 1;
// layer enum: 0=background, 1=bottom, 2=top, 3=overlay. drop-down 은 normal
// window 위 / lock screen 아래 → top (2). overlay 면 panel / 알림 위까지 덮음.
const zwlr_layer_shell_layer_top: u32 = 2;
/// #655 — 바깥 앱 (편집기 · 브라우저) 을 띄울 때 잠시 내려가는 자리. layer-shell 에는
/// "보통 창과 같은 높이" 가 없고 normal xdg_toplevel 은 `bottom` 과 `top` **사이**에
/// 있으므로, 그 위로 보내려면 `bottom` 까지 내려가야 한다.
const zwlr_layer_shell_layer_bottom: u32 = 1;
// #203 Phase C — 대화상자는 main surface (`top`) 위로 떠야 modal 가시화 보장.
// `overlay` 면 panel / 알림 위까지 덮어 native NSAlert / MessageBoxW 동등.
const zwlr_layer_shell_layer_overlay: u32 = 3;
// anchor bitmask. top+left+right (= 13) 이면 width 는 compositor 가 결정 (full
// 가로), height 만 set_size 값 사용 (spec: "anchored to opposing edges → 그
// axis 의 size 는 anchor 가 결정, set_size 무시").
const zwlr_layer_surface_anchor_top: u32 = 1;
const zwlr_layer_surface_anchor_bottom: u32 = 2;
const zwlr_layer_surface_anchor_left: u32 = 4;
const zwlr_layer_surface_anchor_right: u32 = 8;
// keyboard_interactivity. v1 spec 은 0/1 (none / exclusive — exclusive 면 모든
// keyboard event 가 우리 surface 로). drop-down 본분 — yakuake / guake 등 모든
// Linux drop-down terminal 의 표준. mac NSPopUpMenuWindowLevel / Win
// WS_EX_TOPMOST 의 *level toggle* z-order 양보 (#195) 는 layer-shell categorical
// (top / bottom / overlay / background) 이라 그대로는 없다. KWin · cosmic-comp 은 포커스에 따라
// top · bottom 을 오가는 것으로 대신한다 (#929, `layerFollowsFocus`).
const zwlr_layer_surface_keyboard_interactivity_none: u32 = 0;
const zwlr_layer_surface_keyboard_interactivity_exclusive: u32 = 1;
const zwlr_layer_surface_keyboard_interactivity_on_demand: u32 = 2;
// 첫 set_size 의 fallback 높이. compositor 가 0 으로 답하면 (= "you decide")
// 이 값 사용. 보통은 screen 폭 + 우리 요청 height 를 그대로 돌려보냄.
const layer_surface_default_height: u32 = 400;
// wp_cursor_shape_v1 (#193) — compositor 가 themed cursor 직접 처리. wl_pointer
// 의 set_cursor + XCursor 테마 로딩 직접 구현 대안. KDE Plasma 6 / GNOME 등이
// advertise. 출처 https://wayland.app/protocols/cursor-shape-v1.
const wp_cursor_shape_manager_v1_request_destroy: u16 = 0;
const wp_cursor_shape_manager_v1_request_get_pointer: u16 = 1;
const wp_cursor_shape_device_v1_request_destroy: u16 = 0;
const wp_cursor_shape_device_v1_request_set_shape: u16 = 1;
// shape enum (https://wayland.app/protocols/cursor-shape-v1):
// 1=default(arrow), 4=pointer(hand), 7=cell(crosshair-like), 8=crosshair,
// 9=text(I-beam), 10=vertical_text 등. 시연 결과 7 (`cell`) 로 잘못 보내
// 스프레드시트 셀 선택 + 모양이 나오던 회귀 — 9 (`text`) 가 정답.
const wp_cursor_shape_v1_default: u32 = 1;
const wp_cursor_shape_v1_text: u32 = 9;
/// #647 — CSS `pointer` (링크 · 상호작용 요소). enum 이 `default=1 · context_menu=2 ·
/// help=3` 순이라 4 다 ([cursor-shape-v1](https://wayland.app/protocols/cursor-shape-v1)) —
/// 아래 `text=9` · `col_resize=30` · `row_resize=31` 과 같은 표에서 읽었다.
const wp_cursor_shape_v1_pointer: u32 = 4;
/// #483 4c — 분할선 위 리사이즈 커서. wp-cursor-shape-v1 enum 의 `col_resize` 30 · `row_resize` 31
/// (GTK paned 손잡이와 같은 뜻 — 열 · 행 크기 조절).
const wp_cursor_shape_v1_col_resize: u32 = 30;
const wp_cursor_shape_v1_row_resize: u32 = 31;

// wp_viewporter (stable v1) — fractional scaling 환경의 logical / physical 분리.
// https://wayland.app/protocols/viewporter
const wp_viewporter_request_destroy: u16 = 0;
const wp_viewporter_request_get_viewport: u16 = 1;
const wp_viewport_request_destroy: u16 = 0;
const wp_viewport_request_set_destination: u16 = 2;

// xdg-activation-v1 — focus return. activate 활성 surface 가 token 발급 → 다른
// surface 에 양도. https://wayland.app/protocols/xdg-activation-v1
const xdg_activation_v1_request_destroy: u16 = 0;
const xdg_activation_v1_request_get_activation_token: u16 = 1;
const xdg_activation_v1_request_activate: u16 = 2;
const xdg_activation_token_v1_request_set_serial: u16 = 0;
const xdg_activation_token_v1_request_set_app_id: u16 = 1;
const xdg_activation_token_v1_request_set_surface: u16 = 2;
const xdg_activation_token_v1_request_commit: u16 = 3;
const xdg_activation_token_v1_request_destroy: u16 = 4;
const xdg_activation_token_v1_event_done: u16 = 0;

// keyboard-shortcuts-inhibit-unstable-v1. Prompt가 focus를 가진 동안
// compositor global binding보다 captured key를 먼저 받는다.
const keyboard_shortcuts_inhibit_manager_request_inhibit_shortcuts: u16 = 1;
const keyboard_shortcuts_inhibitor_request_destroy: u16 = 0;
const keyboard_shortcuts_inhibitor_event_active: u16 = 0;
const keyboard_shortcuts_inhibitor_event_inactive: u16 = 1;

// wp_fractional_scale_v1 (staging) — compositor 가 권장하는 fractional scale 통보.
// https://wayland.app/protocols/fractional-scale-v1
// preferred_scale 의 unit = scale / 120. 즉 240 = 2.0x, 204 = 1.7x, 120 = 1.0x.
const wp_fractional_scale_manager_v1_request_destroy: u16 = 0;
const wp_fractional_scale_manager_v1_request_get_fractional_scale: u16 = 1;
const wp_fractional_scale_v1_request_destroy: u16 = 0;
const wp_fractional_scale_v1_event_preferred_scale: u16 = 0;
const fractional_scale_denominator: u32 = 120;

/// #583 B12 — `-size` 의 요청 격자를 담은 configure 를 이만큼까지 기다린다. 실측은 두 번이면
/// 오지만 (초기 안전 commit → 요청 layout), compositor 가 크기를 깎는 환경에서 PTY 없이 서 있지
/// 않도록 상한을 둔다.
const max_grid_wait_configures: u8 = 8;

/// #631 — work-area latch 가 낡았다고 보고 다시 받는 시도의 상한. 다시 받은 뒤에도 계속 어긋나는
/// compositor 에서 무한 재생성이 되지 않게 둔다 (맞는 configure 가 한 번 오면 되돌아온다).
const work_area_recheck_max: u8 = 3;

// L8-β — wl_output 의 mode / done event. geometry / scale 은 아직 안 씀.
const wl_output_event_geometry: u16 = 0;
const wl_output_event_mode: u16 = 1;
const wl_output_event_done: u16 = 2;
const wl_output_event_scale: u16 = 3;

// #295 — main surface 가 어느 output 에 올라갔는지 알려주는 유일한 신호.
// enter payload = 해당 wl_output 의 (우리가 bind 한) object id.
const wl_surface_event_enter: u16 = 0;
const wl_surface_event_leave: u16 = 1;

/// #295 — advertise 된 모든 wl_output 의 per-output 상태. 첫 output 만 저장하던
/// L8-β scope 를 확장 — mixed-monitor 에서 surface 가 놓인 output 과 layout/scale
/// 계산 기준 output 이 달라지는 구조 문제의 해소 단위. 고정 배열 (일반 데스크탑
/// 은 output 몇 개 수준, 초과분은 무시 + 로그).
const max_tracked_outputs = 8;
const OutputSlot = struct {
    global_name: u32 = 0, // registry global name (0 = 빈 slot)
    version: u32 = 0, // advertise 된 interface version
    object_id: u32 = 0, // bind 된 proxy id (0 = 미bind)
    width: i32 = 0, // 물리 px — mode(CURRENT) event
    height: i32 = 0,
    refresh_millihz: i32 = 0, // mode(CURRENT) event, 60000 = 60 Hz
    scale: i32 = 1, // wl_output.scale (정수 배율)
    // #295 — main surface 가 현재 이 output 에 걸쳐있는지 (`wl_surface.enter`
    // 로 set, `leave` 로 clear). 한 surface 가 동시에 여러 output 에 걸칠 수
    // 있어(spec) 집합으로 추적 — basis 선택 안정화에 사용.
    entered: bool = false,
    // #932 — `zxdg_output_v1` 이 알려 준 전역 논리 좌표의 자리 · 크기와 이름 (`eDP-1` 등). KWin 의
    // 일반 창 세션에서만 받는다 (`attachXdgOutput`). 0 이면 아직 모른다.
    xdg_output_id: u32 = 0,
    logical_x: i32 = 0,
    logical_y: i32 = 0,
    logical_w: i32 = 0,
    logical_h: i32 = 0,
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,

    fn name(self: *const OutputSlot) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};
// zxdg_output_manager_v1 · zxdg_output_v1 — xdg-output-unstable-v1.xml 의 선언 순서.
const zxdg_output_manager_v1_request_get_xdg_output: u16 = 1;
const zxdg_output_v1_request_destroy: u16 = 0;
const zxdg_output_v1_event_logical_position: u16 = 0;
const zxdg_output_v1_event_logical_size: u16 = 1;
const zxdg_output_v1_event_name: u16 = 3;
// xdg_toplevel.configure_bounds (since 4) — 창이 넘지 않기를 권하는 크기. KWin 은 배치 영역
// (패널이 예약한 자리를 뺀 화면) 의 크기를 첫 configure 앞에 보낸다.
const xdg_toplevel_event_configure_bounds: u16 = 2;
const wl_output_mode_flag_current: u32 = 0x1;
// L8-β — wl_output 없는 환경 fallback. 정상 Wayland session 에선 늘 advertise
// 되므로 거의 안 닿음 — 닿으면 startup 로그에 fallback 명시.
const screen_fallback_width: i32 = 1920;
const screen_fallback_height: i32 = 1080;
// #351 — `stretch_threshold_pct` (99.9) 는 제거했다. logical 로 계산하면
// `width_percent`/`height_percent` 100 에서 margin 이 정확히 0 이 되므로 "거의 100"
// 을 따로 판정할 이유가 없다. 이 상수는 그 강제 0 과 overscan gating 에만 쓰였다.

/// #657 — selection 프로토콜 하나의 요청 · 이벤트 번호. CLIPBOARD (`wl_data_device`) 와
/// PRIMARY (`zwp_primary_selection_device_v1`) 는 객체 모양이 같고 번호만 달라서, 상태는
/// `SelectionChannel` 하나로 다루고 번호만 이 표로 가른다. 번호는 XML 의 선언 순서다
/// (`wayland.xml` · `primary-selection-unstable-v1.xml`).
const SelectionProtocol = struct {
    // manager 요청
    create_source: u16,
    get_device: u16,
    // source 요청 · 이벤트
    source_offer: u16,
    source_destroy: u16,
    ev_source_send: u16,
    ev_source_cancelled: u16,
    // device 요청 · 이벤트
    set_selection: u16,
    ev_data_offer: u16,
    ev_selection: u16,
    // offer 요청 · 이벤트
    offer_receive: u16,
    offer_destroy: u16,
    ev_offer_mime: u16,
};

/// `wl_data_device_manager` · `wl_data_device` · `wl_data_source` · `wl_data_offer`.
/// wl_data_offer 요청은 0=accept (안 씀), 1=receive, 2=destroy 다. 처음 a9dab9e (L6.3 우클릭
/// paste) 에선 한 칸씩 어긋난 값 (0, 1) 으로 적혀 receive 가 accept 자리로 보내져 서버가 args
/// 검사 실패 → protocol error 였다 (L6.4 의 Ctrl+Shift+V 시연에서 첫 발현).
const clipboard_protocol: SelectionProtocol = .{
    .create_source = 0,
    .get_device = 1,
    .source_offer = 0,
    .source_destroy = 1,
    .ev_source_send = 1, // 0=target 은 dnd 용
    .ev_source_cancelled = 2,
    .set_selection = 1, // 0=start_drag
    .ev_data_offer = 0,
    .ev_selection = 5, // 1..4 = enter / leave / motion / drop (dnd)
    .offer_receive = 1,
    .offer_destroy = 2,
    .ev_offer_mime = 0,
};

/// #657 — `zwp_primary_selection_*_v1`. dnd 가 없어 번호가 앞으로 당겨진다 — offer 의
/// `receive` 가 **0 번**이다 (`wl_data_offer` 는 1 번). 위 표를 그대로 베끼면 틀린다.
const primary_protocol: SelectionProtocol = .{
    .create_source = 0,
    .get_device = 1,
    .source_offer = 0,
    .source_destroy = 1,
    .ev_source_send = 0,
    .ev_source_cancelled = 1,
    .set_selection = 0,
    .ev_data_offer = 0,
    .ev_selection = 1,
    .offer_receive = 0,
    .offer_destroy = 1,
    .ev_offer_mime = 0,
};

/// #657 — selection 채널 하나 (CLIPBOARD 또는 PRIMARY) 의 상태. `manager_id` 가 0 이면 그
/// compositor 가 프로토콜을 내주지 않은 것이고, 이 채널의 쓰기 · 읽기는 조용히 아무 일도 안 한다.
const SelectionChannel = struct {
    proto: SelectionProtocol,
    manager_id: u32 = 0,
    device_id: u32 = 0,
    /// 우리가 owner 일 때의 source 와 그 글자. `text` 는 Client 가 소유한다.
    source_id: u32 = 0,
    text: ?[]const u8 = null,
    // 우리가 paste 받기 위해 추적하는 offer 객체. data_offer event 가 새 객체를 알리면
    // pending 자리, selection event 가 그 객체를 인정하면 `paste_*` 로 승격. mime 광고는
    // offer event 가 도착할 때마다 누적.
    pending_offer_id: u32 = 0,
    pending_offer_has_utf8: bool = false,
    paste_offer_id: u32 = 0,
    paste_offer_has_utf8: bool = false,
};

// xdg_toplevel request opcodes (xdg-shell stable). 선언 순서 = opcode:
// destroy=0 set_parent=1 set_title=2 set_app_id=3 show_window_menu=4 move=5
// resize=6 set_max_size=7 set_min_size=8 set_maximized=9 unset_maximized=10
// set_fullscreen=11 unset_fullscreen=12 set_minimized=13. #87 fullscreen 의
// xdg fallback(GNOME/Cinnamon) 경로에서만 사용 — set_title/set_app_id 는
// 현재 리터럴(2/3)로 송신 중이라 여기 안 옮긴다.
const xdg_toplevel_request_set_maximized: u16 = 9;
const xdg_toplevel_request_unset_maximized: u16 = 10;
const xdg_toplevel_request_set_fullscreen: u16 = 11;
const xdg_toplevel_request_unset_fullscreen: u16 = 12;
const xdg_toplevel_request_set_minimized: u16 = 13;

// #932 — `org_kde_plasma_shell` (plasma-wayland-protocols 의 `plasma-shell.xml`). KWin 만 내준다.
// 본 창을 일반 창으로 놓을 때 자리 · 작업 표시줄 숨김 · 포커스를 맡긴다 (`Client.createXdgToplevel`).
// 선언 순서 = opcode: destroy=0 set_output=1 set_position=2 set_role=3 set_panel_behavior=4
// set_skip_taskbar=5 panel_auto_hide_hide=6 panel_auto_hide_show=7 set_panel_takes_focus=8
// set_skip_switcher=9.
const org_kde_plasma_shell_request_get_surface: u16 = 0;
const org_kde_plasma_surface_request_destroy: u16 = 0;
const org_kde_plasma_surface_request_set_position: u16 = 2;
const org_kde_plasma_surface_request_set_skip_taskbar: u16 = 5;
const org_kde_plasma_surface_request_set_panel_takes_focus: u16 = 8;
const org_kde_plasma_surface_request_set_skip_switcher: u16 = 9;
/// 쓰는 요청 가운데 가장 늦게 들어온 것이 `set_skip_switcher` (v5) 다. 그보다 낮은 KWin 에서는
/// 일반 창으로 놓지 않는다.
const org_kde_plasma_shell_min_version: u32 = 5;

// 우리가 광고할 / 받아들일 mime. 셋 모두 paste 인입 시 동일하게 처리.
const clipboard_mime_utf8: []const u8 = "text/plain;charset=utf-8";
const clipboard_mime_utf8_string: []const u8 = "UTF8_STRING";
const clipboard_mime_text_plain: []const u8 = "text/plain";

// Linux input-event-codes BTN_RIGHT (좌 = 0x110 위에서 정의).
const wl_pointer_button_right: u32 = 0x111;
// #502 — BTN_MIDDLE. chrome 에 역할이 없어 mouse reporting 전용.
const wl_pointer_button_middle: u32 = 0x112;
// 더블클릭 인식 시간 — macOS / Windows / GTK / Qt 의 표준 ~500ms 와 동일.
const double_click_threshold_ms: u32 = 500;

const xkb_key_backspace: u32 = 0xff08;
const xkb_key_tab: u32 = 0xff09;
const xkb_key_return: u32 = 0xff0d;
const xkb_key_escape: u32 = 0xff1b;
const xkb_key_home: u32 = 0xff50;
const xkb_key_left: u32 = 0xff51;
const xkb_key_up: u32 = 0xff52;
const xkb_key_right: u32 = 0xff53;
const xkb_key_down: u32 = 0xff54;
const xkb_key_page_up: u32 = 0xff55;
const xkb_key_page_down: u32 = 0xff56;
const xkb_key_end: u32 = 0xff57;
const xkb_key_insert: u32 = 0xff63;
const xkb_key_delete: u32 = 0xffff;
const xkb_key_iso_left_tab: u32 = 0xfe20;
// 알파벳 키는 ASCII codepoint — xkb 가 Shift 활성 시 대문자 keysym 을 돌려준다.
// 그래서 Shift 를 쓰는 단축키만 `_upper` 가 필요하다. Ctrl+A / Ctrl+E 는 Shift
// 없이 판정하므로 `_lower` 만 둔다 — #341 로 rename 의 Ctrl+A/E 매핑(양쪽 다
// 받았음)이 사라져 그 둘의 `_upper` 는 쓰이지 않게 됐다.
const xkb_key_a_lower: u32 = 0x61;
const xkb_key_c_lower: u32 = 0x63;
const xkb_key_c_upper: u32 = 0x43;
const xkb_key_e_lower: u32 = 0x65;
const xkb_key_i_lower: u32 = 0x69;
const xkb_key_i_upper: u32 = 0x49;
const xkb_key_l_lower: u32 = 0x6c;
const xkb_key_l_upper: u32 = 0x4c;
const xkb_key_p_lower: u32 = 0x70;
const xkb_key_p_upper: u32 = 0x50;
const xkb_key_v_lower: u32 = 0x76;
const xkb_key_v_upper: u32 = 0x56;
// #214 — Ctrl+Shift+R : 활성 탭 화면 reset (Win `Ctrl+Shift+R` / mac `Shift+Cmd+R` 동등).
const xkb_key_r_lower: u32 = 0x72;
const xkb_key_r_upper: u32 = 0x52;
// XKB F1..F12 keysyms — `xkbcommon/xkbcommon-keysyms.h`. F4 = Alt+F4 quit,
// F-key keysym (연속: F1=0xffbe … F12=0xffc9). Alt+F4 / Ctrl+Shift+F12 외에도
// #282 A7 로 F1~F12 를 TUI(htop/mc 등)용 xterm escape sequence 로 PTY 전달.
// (F1 은 보통 전역 hotkey 라 도달 안 하지만 매핑은 둔다 — macOS 동등.)
const xkb_key_f1: u32 = 0xffbe;
const xkb_key_f2: u32 = 0xffbf;
const xkb_key_f3: u32 = 0xffc0;
const xkb_key_f4: u32 = 0xffc1;
const xkb_key_f5: u32 = 0xffc2;
const xkb_key_f6: u32 = 0xffc3;
const xkb_key_f7: u32 = 0xffc4;
const xkb_key_f8: u32 = 0xffc5;
const xkb_key_f9: u32 = 0xffc6;
const xkb_key_f10: u32 = 0xffc7;
const xkb_key_f11: u32 = 0xffc8;
const xkb_key_f12: u32 = 0xffc9;
// L12-β — tab 단축키. Linux / Windows 의 일반 terminal 관습 (gnome-terminal /
// kitty) 동등 — `Ctrl+Shift+T` 새 탭 / `Ctrl+Shift+W` 활성 탭 닫기 / `Ctrl+
// Shift+]` 다음 탭 / `Ctrl+Shift+[` 이전 탭. Ctrl 단독 단축키는 shell 의 정상
// 통과 (Ctrl+T = transpose, Ctrl+W = kill word 등) 를 보존.
const xkb_key_t_lower: u32 = 0x74;
const xkb_key_t_upper: u32 = 0x54;
const xkb_key_w_lower: u32 = 0x77;
const xkb_key_w_upper: u32 = 0x57;
// `[` 과 Shift 의 `{` 가 keymap 별로 다른 keysym — 둘 다 매치. `]` / `}` 도
// 동일.
// #482 — QWERTY 에서 Alt+Shift+1 이 내는 keysym. Shift 가 keysym 자체를 바꾸므로
// 숫자 완화가 그 layout 에서 새 조합을 잡지 않음을 테스트로 고정하는 데 쓴다.
const xkb_key_exclam: u32 = 0x21;
const xkb_key_bracketleft: u32 = 0x5b;
const xkb_key_braceleft: u32 = 0x7b;
// SPEC §2.2 — Alt+1..9 탭 인덱스 점프. xkb keysym = ASCII '1'..'9'.
const xkb_key_1: u32 = 0x31;
const xkb_key_9: u32 = 0x39;
const xkb_key_bracketright: u32 = 0x5d;
const xkb_key_braceright: u32 = 0x7d;

// 자식 셸 process 에 넘기는 extra env — AGENTS.md "터미널 환경변수" 정책
// 동등. SHELL / COLORFGBG 값이 사용자 config.shell / config.theme 에 따라
// 달라지므로 module-level const 가 아니라 `Client.extra_env_storage` 에 보관
// (Client.init 에서 채움). entry 수가 변하면 `Client.extra_env_storage` 의
// array size 도 같이 갱신.
const linux_extra_env_entry_count: usize = 5;

const Global = struct {
    name: u32 = 0,
    version: u32 = 0,
};

const Capabilities = struct {
    compositor: Global = .{},
    shm: Global = .{},
    xdg_wm_base: Global = .{},
    seat: Global = .{},
    layer_shell: Global = .{},
    text_input_v3: Global = .{},
    data_device_manager: Global = .{},
    /// #657 — `zwp_primary_selection_device_manager_v1` (가운데 클릭 붙여넣기).
    primary_selection_manager: Global = .{},
    // (#295: wl_output 은 여기 아닌 Client.outputs slot 이 *전부* 추적 —
    // handleRegistryGlobal 참고. 첫 번째만 쓰던 L8-β scope 제한 해소.)
    // fractional scaling — KDE Plasma 6 의 125% / 150% / 170% 등.
    viewporter: Global = .{},
    fractional_scale_manager: Global = .{},
    // #193 — `wp_cursor_shape_manager_v1` advertise 면 themed cursor 사용
    // (compositor 가 XCursor 테마 자동 매칭). 미advertise 시 default arrow 만.
    cursor_shape_manager: Global = .{},
    // #203 Phase C — `xdg_activation_v1` (focus return). 활성 surface 가
    // token 발급 → 다른 surface 에 양도. KWin / Mutter / wlroots 모두 지원.
    xdg_activation: Global = .{},
    keyboard_shortcuts_inhibit: Global = .{},
    // #277 — GPU (dma-buf) 렌더 경로. 미advertise 면 software `wl_shm` 으로 돈다.
    linux_dmabuf: Global = .{},
    /// #929 — 워크스페이스의 타일링 상태 (`cosmic_workspace.zig`). 둘 다 있어야 쓴다 — cosmic-comp 뿐이다.
    ext_workspace_manager: Global = .{},
    cosmic_workspace_manager: Global = .{},
    /// #932 — 본 창을 일반 창으로 놓을 때 쓰는 KDE 프로토콜. KWin 뿐이다.
    plasma_shell: Global = .{},
    // #932 — 모니터의 논리 자리 · 크기 · 이름 (`fitPlacedAreaToBounds`).
    xdg_output_manager: Global = .{},

    /// `skip_layer_shell` 은 sway 와, 셸 확장이 창을 맡는 데스크톱 (GNOME · Cinnamon) 에서 참이다
    /// (`Client.skipsLayerShell`). 먼저 sway ([#454](https://github.com/ensky0/tildaz/issues/454)) 다.
    /// sway 는 layer-shell 의 `on_demand` 에서 **map 시 keyboard focus 를 주지 않아**
    /// 토글 직후 타이핑이 안 된다 (spec 이 compositor 재량으로 남긴 자리라 sway 는
    /// 버그가 아니다 — 다만 KWin · Hyprland · COSMIC 셋은 자동으로 준다). 그래서 sway
    /// 에서는 layer-shell 을 **아예 못 본 것으로 두고**, GNOME · Cinnamon 이 이미 쓰는
    /// xdg_toplevel fallback 경로로 보낸 뒤 배치 · 토글을 i3 IPC 로 한다.
    ///
    /// Cinnamon ([#880](https://github.com/ensky0/tildaz/issues/880)) — muffin 이 6.8 부터 layer-shell 을
    /// 내준다 (linuxmint/muffin#803). 그 길로 뜨면 확장이 창 (`MetaWindow`) 을 못 찾아 전역 hotkey 가
    /// 아무 일도 하지 않는다 (6.8.4 실기). 6.6 이하에는 layer-shell 이 없어 확장이 어차피 필요하므로,
    /// 모든 버전을 일반 창 + 확장 한 길로 둔다. GNOME (mutter) 은 layer-shell 을 내주지 않아 바뀌는 것이 없다.
    fn record(self: *Capabilities, name: u32, interface: []const u8, advertised_version: u32, skip_layer_shell: bool) void {
        if (skip_layer_shell and std.mem.eql(u8, interface, "zwlr_layer_shell_v1")) return;
        if (std.mem.eql(u8, interface, "wl_compositor")) {
            self.compositor = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wl_shm")) {
            self.shm = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "xdg_wm_base")) {
            self.xdg_wm_base = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wl_seat")) {
            self.seat = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zwlr_layer_shell_v1")) {
            self.layer_shell = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zwp_text_input_manager_v3")) {
            self.text_input_v3 = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wl_data_device_manager")) {
            self.data_device_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zwp_primary_selection_device_manager_v1")) {
            self.primary_selection_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wp_viewporter")) {
            self.viewporter = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wp_fractional_scale_manager_v1")) {
            self.fractional_scale_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "wp_cursor_shape_manager_v1")) {
            self.cursor_shape_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "xdg_activation_v1")) {
            self.xdg_activation = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zwp_keyboard_shortcuts_inhibit_manager_v1")) {
            self.keyboard_shortcuts_inhibit = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zwp_linux_dmabuf_v1")) {
            self.linux_dmabuf = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "ext_workspace_manager_v1")) {
            self.ext_workspace_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zcosmic_workspace_manager_v2")) {
            self.cosmic_workspace_manager = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "org_kde_plasma_shell")) {
            self.plasma_shell = .{ .name = name, .version = advertised_version };
        } else if (std.mem.eql(u8, interface, "zxdg_output_manager_v1")) {
            self.xdg_output_manager = .{ .name = name, .version = advertised_version };
        }
    }
};

/// L8-β — layer-shell 한 surface 의 anchor / size / margin 합본. 우리 config
/// (dock_position / width_percent / height_percent / offset_percent) 와 wire
/// protocol args 사이의 변환 결과. `Client.computeLayerLayout` 가 채움,
/// `createLayerSurface` 가 그대로 송신.
/// #87 — Alt+Enter fullscreen 토글 (Win `FullscreenMode` 동등). layer-shell 계열
/// (KWin/wlroots/COSMIC) 전용. drop-down 을 output 전체로 키운다:
///   - cover  (Alt+Enter):       4-edge anchor + size 0 + exclusive_zone(-1) → 패널 위 덮음 (Win `.monitor`).
///   - avoid  (Shift+Alt+Enter):  4-edge anchor + size 0 + exclusive_zone(0)  → 패널 비킨 work-area (Win `.workarea`).
/// F1 hide/show 가 이 상태를 보존 (sendLayerSurfaceLayout 이 매 재배치/재생성에서 반영).
const FullscreenMode = enum { none, cover, avoid };

/// #351 — 모든 값이 **logical (surface-local) 픽셀** 이다. layer-shell 의
/// `set_size` / `set_margin` 이 그 단위이므로 (spec: *"in surface-local
/// coordinates"*) 변환 없이 그대로 송신한다. 이전에는 physical 로 계산해 송신 시
/// `physicalToLogical` 로 버림 변환했고, 그 오차를 `overscan(-1)` 으로 보정했다.
const LayerLayout = struct {
    anchor: u32,
    width: u32,
    height: u32,
    margin_top: i32,
    margin_right: i32,
    margin_bottom: i32,
    margin_left: i32,
};

/// L8-β — 화면 한 축 (가로 또는 세로) 의 percent 점유율을 픽셀로. clamp 후
/// 음수 방지 위해 max(0). `width_percent` / `height_percent` 모두 동일 식.
fn pctToPx(screen_dim: f32, pct: f32) u32 {
    const clamped = std.math.clamp(pct, 0.0, 100.0);
    const v = screen_dim * clamped / 100.0;
    if (v < 0.0) return 0;
    return @round(v);
}

/// #619 — **논리 크기를 물리 픽셀 격자에 맞춘다.** fractional scale 에서 논리 × scale/120 이 정수가
/// 아니면 surface 의 device 사각형이 소수 픽셀에 걸린다 (실측: 논리 높이 1037 × 150/120 = 1296.25 px).
/// 그러면 우리가 보내는 buffer (반올림한 1296 px) 와 compositor 가 놓을 자리 (1296.25 px) 가 어긋나
/// compositor 가 표면 전체를 리샘플한다 — 창 위에서 아래로 조금씩 밀리는 흐릿함이다.
///
/// 격자 간격은 `120 / gcd(scale, 120)` 논리 픽셀이다. 1.25x (150/120) 는 4, 1.5x (180/120) 는 2,
/// 2.0x (240/120) 는 1 — 정수 배율에 격자가 없는 이유가 이것이고, #619 가 Hyprland 1.25x 에서만
/// 보였던 이유도 이것이다 (KDE 1.7x = 204/120 → gcd 12 → 간격 10).
///
/// 2026-09-04 실측 (Hyprland 0.56.2 · DP-3 3840x2160 · 배율 1.25 · 띠 화면 전이 행):
///
/// | height_percent | 논리 높이 | × 1.25    | 전이 행 밝기            |
/// | -------------- | --------- | --------- | ----------------------- |
/// | 50 %           | 864       | 1080 ✓    | `207 167 125 83 41` 반복 |
/// | 60 %           | 1037      | 1296.25 ✗ | 14 행이 전부 다른 값     |
/// | 40 %           | 691       | 863.75 ✗  | 반복이 깨진 5 종         |
///
/// 정수인 회차만 주기가 살아 있다 — 그 주기는 앱이 그리는 셀 경계 (셀 높이가 소수라 위상이 도는 것) 라
/// 남아도 되는 값이고, 주기를 깨는 쪽이 이 함수가 없앤 표면 전체 리샘플이다.
///
/// `round_up` — 요청 격자 (`-size COLSxROWS`) 처럼 **줄이면 마지막 행이 잘리는** 값은 올린다. 퍼센트
/// 점유는 내린다 (화면을 넘지 않게).
///
/// 전면 점유 (100 %) 축에는 **부르지 않는다** — 호출부 주석 참고. 그 축은 화면에 붙는 것이 계약이라
/// 값을 고를 여지가 없다.
fn snapLogicalToDeviceGrid(logical: u32, scale_num: u32, round_up: bool) u32 {
    if (logical == 0 or scale_num == 0) return logical;
    const step = fractional_scale_denominator / std.math.gcd(scale_num, fractional_scale_denominator);
    if (step <= 1) return logical;
    const rem = logical % step;
    if (rem == 0) return logical;
    return if (round_up) logical + (step - rem) else logical - rem;
}

/// #619 — 점유 크기를 격자에 맞춘다. `snapLogicalToDeviceGrid` 에 **전면 점유 예외**를 씌운 것이다.
///
/// `want >= screen` 이면 그대로 둔다. 그 축은 "화면에 딱 붙는다" 가 계약이고 우리가 고를 수 있는
/// 값도 compositor 가 알려준 논리 화면 하나뿐이다. 논리 화면이 격자 위가 아닌 compositor 가 있어서
/// (KWin 6.7.4 · 1.7x: 논리 2259x1271 → 2259 × 1.7 = 3840.3) 예외 없이 맞추면 창이 edge 에서
/// 떨어진다 — 2026-09-04 KDE 실기에서 width 100 % 인데 오른쪽 끝 20 px 에 벽지가 보였다
/// (평균 밝기 16.2 → 예외를 넣은 뒤 0.0 = 창이 덮음).
fn snapWantToDeviceGrid(want: u32, screen: u32, scale_num: u32, round_up: bool) u32 {
    if (screen == 0 or want >= screen) return want;
    return @min(snapLogicalToDeviceGrid(want, scale_num, round_up), screen);
}

test "#619 전면 점유 축은 격자에 맞추지 않는다 (화면에 붙는 것이 계약)" {
    const s170: u32 = 204; // KWin 6.7.4 의 1.7x — 논리 화면이 격자 위가 아니다
    const s125: u32 = 150;
    // KDE 실측: 논리 화면 2259 · work-area 높이 1225. 100 % 면 그대로 둔다.
    try std.testing.expectEqual(@as(u32, 2259), snapWantToDeviceGrid(2259, 2259, s170, false));
    try std.testing.expectEqual(@as(u32, 1225), snapWantToDeviceGrid(1225, 1225, s170, false));
    // 그 화면의 60 % 는 맞춘다 — 735 → 730 (= 1241 px 정확). #539 가 반올림으로 다룬 그 값이다.
    try std.testing.expectEqual(@as(u32, 730), snapWantToDeviceGrid(735, 1225, s170, false));
    // Hyprland 1.25x 의 그 회차 — 논리 1728 화면의 60 % 1037 → 1036.
    try std.testing.expectEqual(@as(u32, 1036), snapWantToDeviceGrid(1037, 1728, s125, false));
    // 맞춤 결과가 화면을 넘지 않는다 (올림 방향이어도).
    try std.testing.expectEqual(@as(u32, 1728), snapWantToDeviceGrid(1727, 1728, s125, true));
    // 화면 크기를 아직 모르는 구간 (0) 은 그대로 — 계산 전 구간에서도 안전해야 한다.
    try std.testing.expectEqual(@as(u32, 1037), snapWantToDeviceGrid(1037, 0, s125, false));
}

/// L8-β — cross-axis margin 계산. `remaining = screen_dim - surface_dim` 의
/// `offset_percent` 비율만큼 한 쪽 (`anchor` 잡힌 edge) 에 띄움. 음수 방지.
fn pxOffset(remaining: i32, off_pct: f32) i32 {
    if (remaining <= 0) return 0;
    const rem_f: f32 = @floatFromInt(remaining);
    return @round(rem_f * off_pct / 100.0);
}

/// surface 에 attach 하는 buffer 하나. #277 이전엔 `wl_shm` 전용이었고 지금은
/// GPU (dma-buf) 경로도 같은 타입으로 담는다 — 두 경로의 shape 이 같아서
/// (id / 크기 / stride / released) 타입을 쪼개지 않고 항목별로 분기한다
/// (AGENTS.md `# 크로스 플랫폼 코드 스타일 — single definition 우선`).
///
/// 구분은 `bo` 의 유무다. `bo != null` 이면 GPU 경로 (GL 이 `gl_target` 에 그린다),
/// null 이면 software 경로 (memfd + 상주 mmap).
const SurfaceBuffer = struct {
    id: u32,
    /// software 경로의 memfd. GPU 경로에선 -1 (dma-buf fd 는 송신 즉시 닫는다 —
    /// compositor 가 자기 참조를 갖고, 우리는 `bo` 로 buffer 를 유지한다).
    fd: posix.fd_t,
    /// software 경로의 상주 mapping. GPU 경로에선 null.
    memory: ?[]align(std.heap.page_size_min) u8 = null,
    width: i32,
    height: i32,
    stride: i32,
    released: bool = false,
    /// #277 — GPU 경로일 때만 non-null. 이 buffer 를 만든 api 를 같이 들고 있어야
    /// `deinit` 이 인자 없이 자기 자원을 정리한다 (호출처가 20 곳이라 인자를
    /// 늘리지 않는 편이 안전하다).
    ///
    /// 포인터가 아니라 **값**으로 담는다. GPU 경로를 도중에 끄면
    /// (`Client.disableGpu`) `Client.gpu` 가 null 이 되는데, 아직 살아 있는
    /// buffer 가 그 안을 가리키고 있으면 dangling 이 된다. api 는 함수 포인터
    /// 묶음이라 복사가 싸고, 이렇게 두면 그 부류의 버그가 아예 성립하지 않는다.
    gbm_api: ?gbm.Api = null,
    bo: ?gbm.Bo = null,
    /// #277 S2 — GL 로 그리는 buffer 의 렌더 타깃 (EGLImage + texture + FBO).
    /// null 이면 CPU 가 그리는 buffer 다.
    gl_target: ?egl.Target = null,
    /// target 을 파괴하려면 EGL display 와 GL 함수가 필요하다. `gbm_api` 와 같은
    /// 이유로 **값**으로 담는다 — `deinit` 이 인자 없이 자기 자원을 정리해야 하고
    /// (호출처가 20 곳), context 가 먼저 사라져도 dangling 이 되지 않는다.
    gl_ctx: ?egl.Context = null,

    fn deinit(self: *SurfaceBuffer) void {
        if (self.gl_target) |target| {
            if (self.gl_ctx) |ctx| ctx.destroyTarget(target);
            self.gl_target = null;
        }
        if (self.gbm_api) |api| {
            if (self.bo) |bo| api.destroyBo(bo);
            self.bo = null;
            return;
        }
        if (self.memory) |m| posix.munmap(m);
        if (self.fd >= 0) closeFd(self.fd);
    }
};

/// #277 — GPU (dma-buf) 경로 자원. `Client.gpu` 가 null 이면 software `wl_shm`
/// 으로 그린다.
///
/// 초기화에 실패하거나 도중에 한 번이라도 실패하면 null 로 되돌리고 다시
/// 시도하지 않는다 (`Client.disableGpu`). 매 frame 실패를 반복하는 것보다
/// 조용히 software 로 도는 편이 낫다 — 두 경로의 렌더 결과는 같으므로 사용자
/// 눈에 보이는 차이가 없고, 어느 경로인지는 로그에 남는다.
/// `zwp_linux_buffer_params_v1` 의 결과. `created` 는 **server 가 할당한**
/// wl_buffer id 다 (event 의 new_id 라 우리 id 공간이 아니다).
const DmabufResult = union(enum) {
    created: u32,
    failed,
};

const Gpu = struct {
    api: gbm.Api,
    device: *anyopaque,
    drm_fd: posix.fd_t,

    fn deinit(self: *Gpu) void {
        self.api.destroyDevice(self.device);
        closeFd(self.drm_fd);
        self.api.deinit();
    }
};

/// #203 Phase C — 별 layer-shell `overlay` surface 의 dialog 상태. content
/// (kind / severity / title / message) + wayland 객체 (별 surface + layer_surface
/// + viewport + buffer) 가 한 데. mac NSAlert / Win MessageBoxW 의 native dialog
/// 동등 — main 위 modal.
///
/// kind = .none → dialog 없음 (모든 입력 정상 라우팅).
/// kind = .info → Info / Error dialog. Enter / Esc / 클릭 → dismiss.
/// step 4 에서 confirm (동기 wait) 추가.
pub const DialogOverlay = struct {
    /// `.confirm` — OK + Cancel 두 버튼. Enter = OK (= true), Esc = Cancel (= false).
    /// dismiss 시 호출자가 `pending_confirm_result` 로 결과 받음 (step 4, #203).
    pub const Kind = enum { none, info, about, confirm, prompt };

    // --- content ---
    kind: Kind = .none,
    severity: dialog_mod.Severity = .info,
    title_buf: [128]u8 = undefined,
    title_len: usize = 0,
    msg_buf: [dialog_linux.message_capacity]u8 = undefined,
    msg_len: usize = 0,
    message_owned: ?[]u8 = null,
    input_buf: [128]u8 = undefined,
    input_len: usize = 0,
    /// #869 — 칸에 지금 보이는 것. config 이름 (`name`) 만 고를 수 있다.
    input_kind: hotkey_status.FieldKind = .empty,
    /// #869 — 마지막으로 본 수식키 상태 (`CAPTURE_MOD_*`). 눌렀는지 뗐는지를 가른다.
    prompt_modifiers: u32 = 0,
    status_buf: [256]u8 = undefined,
    status_len: usize = 0,
    prompt_available: bool = false,
    /// #655 — Cancel 자리에 세울 글자. 비어 있으면 표준 `Cancel`. 호출자의 stack 을
    /// 가리키지 않도록 복사해 둔다 (`title_buf` 와 같은 이유).
    secondary_buf: [64]u8 = undefined,
    secondary_len: usize = 0,
    wrap_width: i32 = 1,
    /// #721 — 상태 문구를 접는 폭. 배치가 정한다 (`dialog_layout.Layout.status_wrap_width`).
    status_wrap_width: i32 = 0,
    message_rows: usize = 1,
    visible_message_rows: usize = 1,
    message_scroll_row: usize = 0,
    message_scroll_max: usize = 0,
    scrollbar_drag_grab: ?f64 = null,
    /// Pointer motion batch 안의 여러 drag 위치를 마지막 row 하나로 합친다.
    /// `takeRepaintRequest`가 batch 뒤 한 번만 소비한다.
    repaint_requested: bool = false,
    scroll_axis_remainder_fixed: i64 = 0,
    show_icon: bool = true,
    layout_fits: bool = true,

    // --- wayland 객체 ---
    surface_id: u32 = 0,
    layer_surface_id: u32 = 0,
    /// #231 — layer-shell 미advertise (GNOME mutter / Cinnamon muffin) 시 dialog
    /// 를 일반 xdg_toplevel 로 띄운다. layer_surface_id 와 상호배타 — 둘 중 하나만
    /// 0 아님. 그리기/버퍼/입력/dismiss 경로는 surface_id 기준이라 공유.
    xdg_surface_id: u32 = 0,
    xdg_toplevel_id: u32 = 0,
    /// xdg 경로 — xdg_toplevel.configure 가 알려준 크기(logical). 같은 commit
    /// 의 xdg_surface.configure 에서 ack 후 이 값으로 paint. 0 이면 요청 크기 유지.
    pending_w_logical: u32 = 0,
    pending_h_logical: u32 = 0,
    viewport_id: u32 = 0,
    /// #210 — dialog 자체 fractional_scale 객체. main 의 fractional_scale 와
    /// 독립 — dialog 가 main createShellObjects *이전* 띄울 때 (예: boot 중
    /// startup hotkey dialog) main 의 preferred_scale event 아직 안 받음 →
    /// dialog 가 1x 로 표시 + click 좌표 변환 mismatch 의 cause. dialog 자체
    /// 객체 + roundtrip 으로 dialog 가 자기 surface 의 preferred_scale event
    /// 받음 보장. 같은 output 가정상 main 의 preferred_scale 값과 동일.
    fractional_scale_id: u32 = 0,
    active_buffer: ?SurfaceBuffer = null,
    retired_buffers: std.ArrayList(SurfaceBuffer) = .empty,
    /// configure event 가 알려준 buffer 크기 (physical px).
    buffer_w: i32 = 0,
    buffer_h: i32 = 0,
    configured: bool = false,

    pub fn title(self: *const DialogOverlay) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn message(self: *const DialogOverlay) []const u8 {
        if (self.message_owned) |owned| return owned;
        return self.msg_buf[0..self.msg_len];
    }
    pub fn active(self: *const DialogOverlay) bool {
        return self.kind != .none;
    }
    pub fn input(self: *const DialogOverlay) []const u8 {
        return self.input_buf[0..self.input_len];
    }
    pub fn status(self: *const DialogOverlay) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn hasPromptInput(self: *const DialogOverlay) bool {
        // #869 — 쓸 수 없는 키의 이름과 수식키만의 표시는 보여 주기만 한다. 고를 수 있는
        // 입력이 아니다.
        if (self.input_kind != .name) return false;
        return std.mem.trim(u8, self.input(), " \t\r\n").len > 0;
    }

    fn setDragScrollRow(self: *DialogOverlay, row: usize) bool {
        if (row == self.message_scroll_row) return false;
        self.message_scroll_row = row;
        self.repaint_requested = true;
        return true;
    }

    fn takeRepaintRequest(self: *DialogOverlay) bool {
        const requested = self.repaint_requested;
        self.repaint_requested = false;
        return requested;
    }
};

test "#314 dialog drag repaint requests coalesce to the latest row" {
    var dialog: DialogOverlay = .{};
    try std.testing.expect(dialog.setDragScrollRow(3));
    try std.testing.expect(dialog.setDragScrollRow(11));
    try std.testing.expect(!dialog.setDragScrollRow(11));
    try std.testing.expectEqual(@as(usize, 11), dialog.message_scroll_row);
    try std.testing.expect(dialog.takeRepaintRequest());
    try std.testing.expect(!dialog.takeRepaintRequest());
}

/// #296 — native xkb sym + modifier 를 공통 정책의 `input_policy.Input` 으로
/// 분류. null = 정책 대상 아님(일반 문자 / 터미널 control char / preedit-Ctrl
/// commit / scroll 등) → processKeyEvent 의 기존 PTY 경로로. 상태(preedit)에
/// 따른 "그래서 무엇을 할지" 결정은 여기가 아니라 `input_policy.resolve` 가 한다.
/// #493 3-c — native 입력을 `[keys]` config 와 맞춰 공통 `Input` 으로 분류한다.
///
/// 예전엔 이 함수가 하드코딩된 keysym switch 였다 (`Ctrl+Shift+*` 묶음, `Alt` 묶음,
/// 숫자 범위 ...). 이제 스스로 판정하는 것은 하나뿐이고 나머지는 config 가 정한다.
///
/// **Ctrl+C (interrupt) 는 재바인딩 대상이 아니다.** `[keys]` 로 가릴 수 있게 하면
/// 사용자가 실수 한 번으로 터미널의 SIGINT 를 잃는다 — scrollback 을 고정으로 둔
/// 것과 같은 이유다. 그래서 config 조회보다 **먼저** 본다.
///
/// Linux 는 세 platform 중 유일하게 라벨 (keysym) 로 매칭하므로 Shift 가 바꿔 놓은
/// 키 값을 `normalizeLinuxKeysym` 으로 되돌려 넘긴다 (`C`→`c`, `{`→`[`). 예전 매처가
/// 두 값을 나란히 적던 (`xkb_key_c_lower, xkb_key_c_upper`) 자리다.
///
/// `code` 는 같은 event 의 **물리 위치**다 (#496). 위치로 적은 binding
/// (`ctrl+shift+[KeyW]`) 이 그것으로 매칭된다 — 비라틴 layout 에서 글자 단축키를
/// 쓸 수 있는 유일한 길이다.
fn classifyInput(
    bindings: []const config_mod.KeyBinding,
    /// #496 1-a — 라벨이 현재 layout 으로 닿지 않는 binding 의 대체 위치. 빈 slice 면
    /// fallback 없이 라벨 · 위치만 본다.
    fallbacks: []const ?config_mod.PhysicalCode,
    sym: u32,
    /// #483 6단계 — 같은 키의 level-0 keysym (Shift 없이 내는 값). Shift 를 적은 binding 이 이것으로도 맞는다
    /// (US 의 `Shift+Alt+0` 은 `parenright` 로 도착). 모르면 0.
    unshifted: u32,
    code: ?config_mod.PhysicalCode,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
) ?config_mod.ActionInput {
    // Ctrl+C — SIGINT (line abort). preedit 자모 discard 는 best-effort: fcitx5 는
    // Ctrl+C 에서 자모를 먼저 확정해 `가^C` (취소된 줄이라 무해, §5.1).
    if (ctrl and !shift and !alt and !super and
        (sym == xkb_key_c_lower or sym == xkb_key_c_upper))
    {
        return .{ .input = .interrupt };
    }

    var modifiers: u32 = 0;
    if (ctrl) modifiers |= config_mod.Hotkey.MOD_CTRL;
    if (shift) modifiers |= config_mod.Hotkey.MOD_SHIFT;
    if (alt) modifiers |= config_mod.Hotkey.MOD_ALT;
    if (super) modifiers |= config_mod.Hotkey.MOD_SUPER;
    const hotkey: config_mod.Hotkey = .{
        .keysym = config_mod.normalizeLinuxKeysym(sym),
        .unshifted = if (shift) unshifted else 0,
        .modifiers = modifiers,
    };
    const action = config_mod.lookupActionWithFallback(bindings, fallbacks, hotkey, code) orelse return null;
    return config_mod.inputForAction(action);
}

/// 기본 `[keys]` 를 파싱해 테스트용 binding 배열을 만든다. **기본값을 그대로 쓰는
/// 것이 요점이다** — 하드코딩 매처를 config 로 옮긴 뒤에도 기본 사용자가 보는 동작이
/// 같아야 하고, 그 동등성을 여기서 검사한다.
fn testDefaultBindings(buf: []config_mod.KeyBinding) []const config_mod.KeyBinding {
    var n: usize = 0;
    for (std.enums.values(config_mod.KeyAction)) |action| {
        for (config_mod.defaultBindings(action)) |text| {
            buf[n] = .{ .hotkey = config_mod.appBindingHotkey(text).?, .action = action };
            n += 1;
        }
    }
    return buf[0..n];
}

test "#483 6단계 — classifyInput: Shift 를 적은 binding 은 level-0 keysym 으로도 맞는다 (US Shift+Alt+0 = parenright)" {
    const T = std.testing;
    var buf: [config_mod.MAX_KEY_BINDINGS]config_mod.KeyBinding = undefined;
    const b = testDefaultBindings(&buf);
    const A = config_mod.ActionInput;
    // parenright (0x29) + level-0 `0` + Shift+Alt → equalize_panes.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .equalize_panes } }), classifyInput(b, &.{}, 0x29, '0', null, false, true, true, false));
    // level-0 를 모르면 (0) 예전처럼 안 맞는다.
    try T.expectEqual(@as(?A, null), classifyInput(b, &.{}, 0x29, 0, null, false, true, true, false));
    // 넓어지지 않는다: exclam + level-0 `1` + Shift+Alt 는 `alt+1` (Shift 없는 binding) 에 걸리지 않는다.
    try T.expectEqual(@as(?A, null), classifyInput(b, &.{}, 0x21, '1', null, false, true, true, false));
}

test "#296 · #493 3-c classifyInput — native xkb → config binding → 공통 Input" {
    const T = std.testing;
    var buf: [config_mod.MAX_KEY_BINDINGS]config_mod.KeyBinding = undefined;
    const b = testDefaultBindings(&buf);
    const A = config_mod.ActionInput;

    // 위치 인자를 매번 쓰지 않도록 감싼다. 위치 (`code`) 는 이 test 에서 null 이다 —
    // 기본 binding 이 전부 라벨이기 때문이다 (위치 매칭은 config.zig 쪽 test).
    const C = struct {
        fn f(bindings: []const config_mod.KeyBinding, sym: u32, ctrl: bool, shift: bool, alt: bool) ?A {
            return classifyInput(bindings, &.{}, sym, 0, null, ctrl, shift, alt, false);
        }
    }.f;

    // Ctrl+Shift+* → shortcut / paste. **대문자 keysym 으로도 잡혀야 한다** — Shift 가
    // 눌려 있으므로 실제로 도착하는 것은 대문자다.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .copy } }), C(b, xkb_key_c_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .copy } }), C(b, xkb_key_c_upper, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .paste }), C(b, xkb_key_v_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .paste }), C(b, xkb_key_v_upper, true, true, false));
    // #831 — Shift+Insert 는 선택 영역 붙여넣기. 맨 Insert 는 바인딩이 아니라 PTY 로 간다.
    try T.expectEqual(@as(?A, .{ .input = .paste, .paste_source = .selection }), C(b, xkb_key_insert, false, true, false));
    try T.expectEqual(@as(?A, null), C(b, xkb_key_insert, false, false, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .new_tab } }), C(b, xkb_key_t_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .close_tab } }), C(b, xkb_key_w_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .show_about } }), C(b, xkb_key_i_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .open_config } }), C(b, xkb_key_p_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .open_log } }), C(b, xkb_key_l_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .reset_terminal } }), C(b, xkb_key_r_lower, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .dump_perf } }), C(b, xkb_key_f12, true, true, false));

    // bracket — Shift 로 `{` / `}` 가 되어 도착한다. 예전엔 매처가 네 값을 나란히
    // 적었고, 지금은 `normalizeLinuxKeysym` 이 되돌린다.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .prev_tab } }), C(b, xkb_key_bracketleft, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .next_tab } }), C(b, xkb_key_bracketright, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .prev_tab } }), C(b, xkb_key_braceleft, true, true, false));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .next_tab } }), C(b, xkb_key_braceright, true, true, false));

    // Alt 계열. **fullscreen 과 fullscreen_workarea 가 이제 다른 변종이다** (#493 3-c)
    // — 예전엔 `fullscreen` 하나를 내고 host 가 "Shift 면 workarea" 로 갈랐다. 이제
    // config 의 두 액션이 각각 잡히므로 그 암묵 규칙이 사라진다.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .fullscreen } }), C(b, xkb_key_return, false, false, true));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .fullscreen_workarea } }), C(b, xkb_key_return, false, true, true));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .quit } }), C(b, xkb_key_f4, false, false, true));

    // 인덱스 탭 전환 — **인덱스가 액션 이름에서 온다** (`switch_tab1` → 0). 예전엔
    // host 가 `sym - xkb_key_1` 로 뽑았다.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 0 }), C(b, xkb_key_1, false, false, true));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 8 }), C(b, xkb_key_9, false, false, true));
    // #482 — AZERTY (fr) 는 숫자열에 Shift 가 필요해 keysym `1`~`9` 가 **항상 Shift 와
    // 함께** 도착한다. `lookupAction` 의 숫자 예외가 그것을 받는다.
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 0 }), C(b, xkb_key_1, false, true, true));
    try T.expectEqual(@as(?A, .{ .input = .{ .shortcut = .switch_tab }, .tab_index = 8 }), C(b, xkb_key_9, false, true, true));
    // QWERTY 에서 Alt+Shift+1 은 `exclam` 으로 도착하므로 위 예외가 새로 잡는 조합이
    // 없다 — 이 keysym 은 어느 binding 과도 맞지 않는다.
    try T.expectEqual(@as(?A, null), C(b, xkb_key_exclam, false, true, true));
    // Ctrl 동반은 숫자 binding 과 맞지 않는다 (`alt+1` 에 Ctrl 이 없다).
    try T.expectEqual(@as(?A, null), C(b, xkb_key_1, true, false, true));

    // #760 — Ctrl+PgUp / PgDn 은 기본값에서 뺐다 (#482 에서 더했던 것). 이제 PTY 로 간다.
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_up, true, false, false));
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_down, true, false, false));
    // Shift+PgUp / PgDn 은 scrollback 이라 `[keys]` 에 없고, Ctrl+Shift 조합도 탭
    // 전환으로 잡지 않는다 — 기존 동작을 건드리지 않았음을 고정한다.
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_down, false, true, false));
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_up, true, true, false));
    // 맨 PgUp / PgDn 은 PTY 로 간다.
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_up, false, false, false));
    try T.expectEqual(@as(?A, null), C(b, xkb_key_page_down, false, false, false));

    // Ctrl+C (Shift 없음) → interrupt. **config 조회보다 먼저 본다** — 재바인딩으로
    // 가릴 수 없다.
    try T.expectEqual(@as(?A, .{ .input = .interrupt }), C(b, xkb_key_c_lower, true, false, false));
    try T.expectEqual(@as(?A, .{ .input = .interrupt }), C(b, xkb_key_c_upper, true, false, false));

    // 미분류 (null → 기존 PTY 경로):
    try T.expectEqual(@as(?A, null), C(b, xkb_key_t_lower, false, false, false)); // 일반 문자
    try T.expectEqual(@as(?A, null), C(b, xkb_key_return, false, false, false)); // Enter
    try T.expectEqual(@as(?A, null), C(b, xkb_key_up, false, false, false)); // nav 키
    try T.expectEqual(@as(?A, null), C(b, xkb_key_a_lower, true, false, false)); // Ctrl+A = 터미널 \x01
    try T.expectEqual(@as(?A, null), C(b, xkb_key_e_lower, true, false, false)); // Ctrl+E = 터미널 \x05
    try T.expectEqual(@as(?A, null), C(b, xkb_key_t_lower, true, false, false)); // Ctrl+T = shell transpose
}

test "#496 위치로 적은 binding 이 라벨과 무관하게 잡힌다 (Linux)" {
    const T = std.testing;
    // 키릴 layout 실측값이다 — `ru` keymap 에서 US `w` 자리 (evdev 17) 가 내는 keysym 이
    // `0x6c3` (`Cyrillic_tse`) 다. Unicode 형 (`0x01000426`) 이 아니다: xkb 의 `ru` 는
    // Cyrillic 블록 keysym 을 쓴다 (`xkb.zig` 의 실측 표 참고). 어떤 라벨 binding 과도
    // 맞지 않고, 위치로 적은 binding 만 이것을 잡는다.
    const cyrillic_tse: u32 = 0x6c3;
    var buf: [4]config_mod.KeyBinding = undefined;
    buf[0] = .{
        .hotkey = config_mod.appBindingHotkey("ctrl+shift+w").?,
        .action = .close_tab,
    };
    buf[1] = .{
        .hotkey = config_mod.appBindingHotkey("ctrl+shift+[KeyT]").?,
        .action = .new_tab,
    };
    const b = buf[0..2];

    // 라벨 binding 은 키릴 keysym 을 못 잡는다 — 이것이 #496 의 버그 자체다.
    try T.expectEqual(@as(?config_mod.ActionInput, null), classifyInput(b, &.{}, cyrillic_tse, 0, .key_w, true, true, false, false));
    // 위치 binding 은 잡는다. 라벨이 무엇이든 자리가 맞으면 된다.
    try T.expectEqual(
        @as(?config_mod.ActionInput, .{ .input = .{ .shortcut = .new_tab } }),
        classifyInput(b, &.{}, cyrillic_tse, 0, .key_t, true, true, false, false),
    );
    // 자리를 모르는 event (표에 없는 키) 는 위치 binding 을 발동시키지 않는다.
    try T.expectEqual(@as(?config_mod.ActionInput, null), classifyInput(b, &.{}, cyrillic_tse, 0, null, true, true, false, false));
}

test "#496 1-a 라틴 fallback — 라벨이 닿지 않을 때만 자리로 잡는다" {
    const T = std.testing;
    var buf: [4]config_mod.KeyBinding = undefined;
    buf[0] = .{ .hotkey = config_mod.appBindingHotkey("ctrl+shift+w").?, .action = .close_tab };
    buf[1] = .{ .hotkey = config_mod.appBindingHotkey("ctrl+shift+t").?, .action = .new_tab };
    const b = buf[0..2];

    // 키릴 layout 실측값 — `ru` 의 US `w` 자리가 내는 keysym (`Cyrillic_tse`).
    const cyrillic_tse: u32 = 0x6c3;

    // fallback 이 **없으면** 오늘의 버그 그대로다.
    try T.expectEqual(
        @as(?config_mod.ActionInput, null),
        classifyInput(b, &.{}, cyrillic_tse, 0, .key_w, true, true, false, false),
    );

    // `close_tab` 의 라벨 `w` 가 이 layout 으로 닿지 않는다고 판정된 상태.
    // `new_tab` 은 후보가 아니다 (닿는다고 가정) — 그래서 null 로 둔다.
    const fallbacks = [_]?config_mod.PhysicalCode{ .key_w, null };
    try T.expectEqual(
        @as(?config_mod.ActionInput, .{ .input = .{ .shortcut = .close_tab } }),
        classifyInput(b, &fallbacks, cyrillic_tse, 0, .key_w, true, true, false, false),
    );

    // **fallback 이 있는 binding 만 대상이다.** `KeyT` 자리를 눌러도 `new_tab` 의
    // fallback 이 null 이므로 잡히지 않는다 — 이것이 AZERTY 에서 한 동작에 키가 둘
    // 생기지 않게 하는 장치다.
    try T.expectEqual(
        @as(?config_mod.ActionInput, null),
        classifyInput(b, &fallbacks, cyrillic_tse, 0, .key_t, true, true, false, false),
    );

    // modifier 는 여전히 엄격하다.
    try T.expectEqual(
        @as(?config_mod.ActionInput, null),
        classifyInput(b, &fallbacks, cyrillic_tse, 0, .key_w, true, false, false, false),
    );

    // **라벨이 먼저다.** 라벨로 잡히는 event 는 fallback 이 있어도 라벨 결과를 낸다.
    try T.expectEqual(
        @as(?config_mod.ActionInput, .{ .input = .{ .shortcut = .new_tab } }),
        classifyInput(b, &fallbacks, xkb_key_t_lower, 0, .key_w, true, true, false, false),
    );
}

fn createMemfd(name: [*:0]const u8) !posix.fd_t {
    const rc = linux.memfd_create(name, linux.MFD.CLOEXEC);
    return switch (posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES => error.AccessDenied,
        .INVAL => error.InvalidMemfdFlags,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => error.MemfdCreateFailed,
    };
}

/// hotkey 를 **compositor keybind → `tildaz --toggle`** (#198 single-instance
/// socket) 로 거는 환경인지. 이 환경이면 auto_start_hidden 를 존중한다(첫 toggle 이
/// surface 생성).
///   - sway: `$SWAYSOCK` (sway_ipc 가 런타임 `bindsym` 등록)
///   - Hyprland: `$HYPRLAND_INSTANCE_SIGNATURE` (launcher 의 `shortcut_sync` 가
///     `hyprctl keyword bind`/`unbind` (Lua 설정은 `hyprctl eval` 의 `hl.bind`/`hl.unbind`
///     — #695) 로 런타임 증분 등록 — #267. install.sh 는
///     legacy 정적 bind 제거만)
///   - COSMIC: `$XDG_CURRENT_DESKTOP` 에 "cosmic" (#230) — launcher 의
///     `shortcut_sync.syncCosmic` 이 RON custom shortcut(`Spawn("tildaz --toggle N")`)
///     파일을 동기화.
/// #451 — `posix.getenv` ➡️ `Environ.getPosix`. POSIX 에서는 블록을 그대로 훑어 **할당이
/// 없으므로**, 이 판정 함수들이 아무것도 해제하지 않는 성질이 그대로 유지된다.
fn compositorHotkeyEnv(rt: Runtime) bool {
    if (rt.environ.getPosix("SWAYSOCK") != null) return true;
    if (rt.environ.getPosix("HYPRLAND_INSTANCE_SIGNATURE") != null) return true;
    if (cosmicCompositor(rt)) return true;
    return false;
}

/// `$XDG_CURRENT_DESKTOP` 에 `needle` (소문자) 가 들어있나. XDG 값은 ':' 다중
/// 토큰일 수 있어 정확매칭 대신 substring + 대소문자 무관.
fn currentDesktopContains(rt: Runtime, needle: []const u8) bool {
    if (rt.environ.getPosix("XDG_CURRENT_DESKTOP")) |xcd| {
        var buf: [128]u8 = undefined;
        if (xcd.len <= buf.len) {
            const lower = std.ascii.lowerString(buf[0..xcd.len], xcd);
            if (std.mem.find(u8, lower, needle) != null) return true;
        }
    }
    return false;
}

/// COSMIC (smithay `cosmic-comp`) 세션인지 — hotkey 를 RON custom shortcut
/// (`Spawn("tildaz --toggle N")`) 으로 거는 환경 식별용 (`compositorHotkeyEnv`).
fn cosmicCompositor(rt: Runtime) bool {
    return currentDesktopContains(rt, "cosmic");
}

/// KWin (KDE Plasma) 세션인지. drop-down 재표시는 **기본이 destroy/recreate**
/// (단순·범용·정확 — 모든 compositor 의 첫 show 경로) 인데, KWin 만 surface 전체
/// 재생성이 ~165ms 로 느려(KWin Bug 503121) 그 한 곳에서만 #205 의 unmap→remap
/// (`attach(null)` 로 숨기고 속성 재전송으로 다시 map, wl_surface/layer_surface 유지)
/// 워크어라운드를 쓴다. wlroots 는 remap 도 되지만 recreate 도 빠르고, smithay
/// (cosmic-comp #230) 는 remap 미지원이라 recreate 가 정답 — 그래서 *예외는 KWin 한
/// 곳* 으로 모은다 (워크어라운드를 그 버그가 있는 compositor 에만).
fn kwinCompositor(rt: Runtime) bool {
    return currentDesktopContains(rt, "kde");
}

const Client = struct {
    /// #451 — 진입점이 만든 `Io` · 환경변수. `App` · `Window` 와 같은 자리다.
    rt: Runtime,
    /// #454 — sway 세션인가. layer-shell 을 건너뛰고 xdg_toplevel + i3 IPC 로 가는
    /// 분기 하나에만 쓴다. 부팅에서 한 번 계산해 둔다 (registry 이벤트마다 환경변수를
    /// 다시 읽지 않으려고).
    is_sway: bool,
    allocator: std.mem.Allocator,
    /// #451 — 예전 `std.net.Stream`. 0.16 의 `Io.net` 으로는 Wayland 를 태울 수 없어서
    /// (`unix_socket.zig` 의 이유 절) raw fd 로 내렸다. `recvmsg` · `poll` 은 원래부터
    /// 이 fd 를 직접 쓰고 있었으므로 (`:4214` · `:4256`) 소켓을 다루는 층이 하나로 모인다.
    wayland_fd: posix.fd_t,
    // #198 — native hotkey IPC. `tildaz --toggle` 보낸 두 번째 인스턴스의
    // 신호를 받는 Unix domain socket listener. -1 = listener 생성 실패 (이미
    // 다른 인스턴스가 사용 중 — 정상). createListener 가 실패해도 시작은 계속.
    toggle_listener_fd: posix.fd_t = -1,
    /// #700 — 데스크톱이 설정을 다시 읽었다는 소식을 듣는 소켓. 다시 읽으면 IPC 로 건 단축키가
    /// 사라지므로 다시 건다. sway 는 workspace 이벤트 구독 (`sway_ipc.subscribeReload`),
    /// Hyprland 는 이벤트 소켓 (`hyprland_ipc.subscribeReload`). `-1` 이면 듣지 않는다 —
    /// `poll` 이 그 항목을 건너뛴다.
    sway_reload_fd: posix.fd_t = -1,
    hyprland_reload_fd: posix.fd_t = -1,
    /// `hyprland_reload_fd` 에서 앞서 읽은 끝부분 — 이벤트 줄이 두 번의 읽기에 갈라져도 찾는다.
    hyprland_event_tail: hyprland_ipc.Tail = .start,
    /// #439 — PTY read thread 가 "출력이 ring 에 들어갔다" 고 알리는 `eventfd`.
    ///
    /// 이것이 없던 동안 유휴에서는 `poll` 의 `frame_poll_ms` (16 ms) timeout 이 유일한
    /// 깨우기였고, 그래서 그 timeout 이 그대로 응답 지연이 됐다 (실측 평균 8.71 ms ·
    /// 최악 16.39 ms). 이제 도착 즉시 `poll` 이 깨어난다.
    ///
    /// `-1` 이면 (생성 실패) `poll` 이 그 항목을 자동으로 건너뛰어 (POSIX 표준)
    /// **예전 동작 그대로** 돌아간다 — `toggle_listener_fd` 와 같은 처리다.
    output_eventfd: posix.fd_t = -1,
    /// #439 — 출력 통보 coalescing. `eventfd` 는 카운터라 여러 번 써도 깨우기는 한 번이지만
    /// **`write` 자체가 syscall** 이라, 폭포에서 초당 10 만 번 (실측: 회차당 `readloop calls`
    /// 103 만) 부르면 read thread 가 그만큼 커널을 드나든다. macOS 에서 같은 폭주가 프레임
    /// 파이프라인을 무너뜨린 것이 실측으로 확인돼 (`macOutputWake` 주석) 세 host 를 같은
    /// 모양으로 맞춘다. 미처리분이 있으면 더 쓰지 않는다.
    output_wake_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    caps: Capabilities = .{},
    input: [8192]u8 = undefined,
    input_len: usize = 0,
    received_fds: std.ArrayList(posix.fd_t) = .empty,
    wait_callback_id: u32 = 0,
    wait_callback_done: bool = false,
    configured: bool = false,
    running: bool = true,
    saw_xrgb8888: bool = false,
    saw_argb8888: bool = false,
    next_id: u32 = first_client_alloc_id,
    pending_width: i32 = 0,
    pending_height: i32 = 0,
    /// #506 — `-size` 로 창을 맞출 때 **마지막으로 보낸 layout 이 쓴 탭바 높이**.
    /// 탭 수가 1↔2 로 바뀌면 이 값이 달라지고, 그때만 layout 을 다시 보낸다
    /// (`resendLayoutForGridIfTabBarChanged`). 조건 없이 보내면 그 함수가 configure
    /// 핸들러 안에서 불리므로 재송신 → configure → 재송신 의 무한 루프가 된다.
    /// 초기값 0 = 탭바 없음 — boot 첫 layout 이 쓰는 값과 같아서 불필요한 재송신이
    /// 없다 (session 은 탭 하나로 태어난다).
    grid_layout_tab_bar_h: i32 = 0,
    window_width: i32 = default_width,
    window_height: i32 = default_height,
    mapped: bool = false,
    renderer: software_terminal.Renderer,
    /// #693 — 터미널 글자 크기. renderer 는 이 값의 `spec()` 으로 폰트를 만든다.
    font_size: terminal_size.TerminalFontSize,
    session: ?session_core.SessionCore = null,
    shell_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 그리기 게이트. 규칙은 세 host 공통이다 (`frame_gate.zig`, #887). 첫 그리기는 configure 가 연다.
    gate: frame_gate.Gate = .{ .open = false },
    // Frame callback throttling (issue #196 — KDE Plasma 6 fractional scaling
    // 환경에서 타이핑마다 짧은 flicker). compositor 의 next-frame timing 에
    // commit 을 정렬해서 60Hz 보다 빠른 commit (fast typing 시) 을 차단. foot
    // / alacritty / wezterm 등 표준 Wayland client 패턴. `attachAndCommit` 가
    // commit 직전 `wl_surface.frame(id)` request 보내고 `awaiting_frame=true`
    // 표시. 다음 `redraw` 호출은 `awaiting_frame` 면 skip (게이트는
    // 열린 채 남아 다음 iter 에 재시도). `wl_callback.done` 도착 시 false.
    frame_callback_id: u32 = 0,
    awaiting_frame: bool = false,
    active_buffer: ?SurfaceBuffer = null,
    retired_buffers: std.ArrayList(SurfaceBuffer) = .empty,
    /// #932 — KWin 의 일반 창을 숨길 때 버리지 않고 맡아 둔 buffer. 일반 창은 숨길 때 표면을
    /// 없애고 보일 때 새로 만드는데, 그때마다 buffer 를 새로 할당하면 보이는 데 4 ms 가 더 든다
    /// (2026-12-26 실제 KDE 세션 — 새로 할당 5 ms · 재사용 1 ms). 다음에 보일 때 compositor 가
    /// 놓아 준 (release) 것만 다시 쓰고 나머지는 그때 버린다 (`restoreStashedBuffers`).
    stashed_buffers: std.ArrayList(SurfaceBuffer) = .empty,
    compositor_id: u32 = 0,
    shm_id: u32 = 0,
    // #277 — `zwp_linux_dmabuf_v1`. 0 이면 compositor 가 노출하지 않은 것.
    linux_dmabuf_id: u32 = 0,
    // #277 — compositor 가 공표한 ARGB8888 modifier 후보. GLES 렌더러가 쓸 수 있는
    // modifier 를 고르는 데 쓴다 (LINEAR 를 공표하지 않는 환경 — NVIDIA 실측 — 대응).
    dmabuf_mods: [max_dmabuf_mods]u64 = undefined,
    dmabuf_mod_count: usize = 0,
    /// #367 — tranche 경계 (배타적 끝 index). 협상이 **tranche 단위로** 시도하려면
    /// 평탄화만으로는 부족하다 — tranche *사이*는 선호 순서지만 *안*은 동등해서,
    /// 안쪽 순위는 드라이버에게 맡겨야 하기 때문이다.
    dmabuf_tranche_ends: [max_dmabuf_tranches]usize = undefined,
    dmabuf_tranche_end_count: usize = 0,
    /// 채택한 modifier 의 plane 수 (압축이면 2 이상).
    gl_plane_count: usize = 1,
    /// #369 — 프레임 GPU 시간 측정 (`TILDAZ_GPU_TIMING=1`). timer query 가 동기점을
    /// 만들 수 있어 평소에는 끈다.
    gpu_timer: ?egl.GpuTimer = null,
    gpu_timer_frames: u64 = 0,
    // #277 S2-6 — dmabuf feedback (v4+). compositor 가 지원 목록을 **선호 내림차순
    // tranche** 로 준다 — v3 의 평면 `modifier` 목록에는 순서 정의가 아예 없어서
    // "처음 통과하는 것" 이 벤더마다 다른 품질의 선택이 됐다 (Intel 실기에서 LINEAR).
    dmabuf_feedback_id: u32 = 0,
    /// 후보 목록이 **이미 선호 순**인가 (feedback 경로). v3 평면 목록은 순서가
    /// 없으므로 false — 그때만 우리가 tiled 우선 규칙을 적용한다.
    dmabuf_mods_ordered: bool = false,
    /// `format_table` 로 받은 mmap. 항목은 16 byte {u32 format, 4 pad, u64 modifier}.
    dmabuf_format_table: ?[]align(std.heap.page_size_min) const u8 = null,
    dmabuf_main_device: u64 = 0,
    /// 현재 수신 중인 tranche 의 상태. `tranche_done` 에서 확정한다.
    dmabuf_tranche_device: u64 = 0,
    dmabuf_tranche_scanout: bool = false,
    dmabuf_tranche_mods: [max_dmabuf_mods]u64 = undefined,
    dmabuf_tranche_count: usize = 0,
    dmabuf_tranche_index: u32 = 0,
    // #277 — 위 후보 중 "할당 → EGLImage import → FBO complete" 까지 통과한 첫
    // modifier. null 이면 이 환경에서는 GLES 렌더러를 쓸 수 없고 software 로 그린다.
    gl_modifier: ?u64 = null,
    // #277 — GPU 경로 자원. null 이면 처음부터 software `wl_shm` 으로 그린다.
    // 한 번 만들면 `Client.deinit` 까지 유지한다 — 아직 살아 있는 buffer 의 bo 를
    // 파괴하려면 device 가 필요하므로, 중간에 없애면 파괴 순서가 위험해진다.
    gpu: ?Gpu = null,
    // #277 — 새 buffer 를 GPU 로 할당해 GL 로 그릴지. GPU 경로에서 한 번이라도
    // 실패하면 false 로 내리고 (`disableGpu`) 다시 시도하지 않는다. 이미 할당된 GPU
    // buffer 는 평소 경로로 자연스럽게 회수된다.
    //
    // #764 — GPU buffer 에 CPU 로 그리는 중간 경로를 없앴다. 그래서 GPU 를 쓰면 늘
    // GL 로 그리고, 따로 있던 `gl_render_enabled` 를 이 값 하나로 합쳤다.
    gpu_enabled: bool = false,
    // #277 — dmabuf buffer 생성 왕복 중인 params 객체와 그 결과. 생성은 동기
    // (`sendDmabufCreate` 가 결과까지 기다림) 라 한 번에 하나만 뜬다.
    pending_dmabuf_params: u32 = 0,
    pending_dmabuf_result: ?DmabufResult = null,
    // #277 S2 — GL 렌더용 EGL context. `gl_modifier` 가 정해지고 셰이더 준비까지
    // 끝난 경우에만 유지한다. 없으면 software `wl_shm` 으로 그린다.
    gl_context: ?egl.Context = null,
    // #277 S2-3 — 단색 사각형 정점 배치. GL context 와 함께 만들고 매 frame 재사용한다.
    gl_batch: ?gl_rects.Batch = null,
    // #277 S2-4 — 글리프 atlas 와 텍스트 정점 배치. 역시 context 수명과 같이 간다.
    gl_atlas_store: ?gl_atlas.Atlas = null,
    gl_text_batch: ?gl_text.Batch = null,
    wm_base_id: u32 = 0,
    surface_id: u32 = 0,
    xdg_surface_id: u32 = 0,
    toplevel_id: u32 = 0,
    // L8-α — wlr-layer-shell surface. compositor 가 `zwlr_layer_shell_v1` 을
    // advertise 한 경우에만 활성. 둘 다 0 이면 xdg-shell fallback 경로 사용.
    // layer-shell 활성 시 xdg_surface_id / toplevel_id 는 0 으로 유지 — 두
    // 경로를 동시에 만들면 안 된다 (한 surface 의 role 충돌).
    layer_shell_id: u32 = 0,
    layer_surface_id: u32 = 0,
    /// #932 — KWin 에서 본 창을 **일반 창** (`xdg_toplevel`) 으로 놓는 경로 (`createXdgToplevel` 주석).
    /// `plasma_surface_id != 0` 이면 지금의 본 창이 그 경로로 만들어졌다 — 그때 `layer_surface_id` 는 0 이다.
    plasma_shell_id: u32 = 0,
    plasma_surface_id: u32 = 0,
    /// 그 창을 놓을 때 쓴 영역 (패널을 뺀 화면 · 전역 논리 좌표). 뜨기 전에 배율이 바뀌면 이 값으로
    /// 자리와 크기를 다시 계산한다 (`applyScaleChange`).
    placed_area: plasma_placement.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// plasmashell 이 답한 영역 그대로와 그 모니터의 이름. `placed_area` 는 여기서 시작해 KWin 의
    /// 배치 영역에 맞춘 값이다 (`fitPlacedAreaToBounds`).
    placed_panel_area: plasma_placement.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    placed_output_name_buf: [128]u8 = @splat(0),
    placed_output_name_len: usize = 0,
    /// `xdg_toplevel.configure_bounds` 로 받은 크기. 뒤따르는 `xdg_surface.configure` 에서 쓴다.
    placed_bounds_w: i32 = 0,
    placed_bounds_h: i32 = 0,
    placed_bounds_pending: bool = false,
    xdg_output_manager_id: u32 = 0,
    /// 그 창의 지금 논리 크기. 우리가 정하고, compositor 가 configure 로 크기를 주면 그 값을 따른다.
    placed_logical_w: i32 = 0,
    placed_logical_h: i32 = 0,
    /// 그 창이 방금 떴고 아직 포커스를 요청하지 않았다 (`requestPlacedFocus`).
    placed_focus_pending: bool = false,
    /// #203 Phase C — 별 layer-shell `overlay` dialog surface + content state.
    /// main surface (`top`) 와 *동일 connection* 의 별 wl_surface 쌍 — native
    /// NSAlert / MessageBoxW 와 동등하게 main terminal 위 modal 로 그려진다.
    /// `kind == .none` 이면 inactive (대화상자 없음).
    dialog: DialogOverlay = .{},
    /// #203 Phase C — dismissDialog 를 main loop 로 deferred. dismiss 가 inner
    /// `roundtrip()` 호출하는데, dispatchBuffered 의 reentrant 안에서 호출하면
    /// `copyForwards` 가 outer dispatchBuffered 의 input_len/offset state 를
    /// corrupt → 다음 iteration 에서 underflow → BadMessage → fatal (사용자 시연
    /// 발견 + `BadMessage offset=132 input_len=0` 진단 dump 로 확정).
    /// 호출자 (handlePointerButton / handleDialogKey / layer-surface closed) 는
    /// `requestDismissDialog` 로 flag 만 set, main loop 가 매 iteration drain.
    pending_dialog_dismiss: bool = false,
    /// #203 Phase C step 4 — confirm dialog 의 결과. dismiss 시 set, host 의
    /// `dialogShowConfirmCb` inner pump 가 `null != null` 으로 break.
    ///   - `true` = OK 클릭 / Enter
    ///   - `false` = Cancel 클릭 / Esc / 외부 dismiss (closed event 등)
    pending_confirm_result: ?bool = null,
    pending_prompt_result: ?bool = null,
    prompt_validator: ?dialog_mod.HotkeyValidator = null,
    prompt_shortcuts_inhibitor_id: u32 = 0,
    pending_new_instance_request: bool = false,
    /// #203 Phase C step 4 — Alt+F4 의 deferred quit. Alt+F4 핸들러는 flag 만
    /// set, main loop 의 `drainQuitRequest` 가 multi-tab confirm + `running=false`.
    /// `dialog.showConfirm` 의 inner pump 가 `dispatchBuffered` 의 reentrant
    /// context 안에서 호출되면 안 됨 (deferred dismiss 와 동일 reentrancy 위험).
    pending_quit_request: bool = false,
    /// #760 — `auto_start_hidden` 의 첫 show 를 미뤄 둔 표시. 토글은 이벤트 처리 (`pollAndDispatch`)
    /// 안에서 오는데 첫 창 띄우기 (`showInitialWindow`) 는 configure 를 기다리며 다시 이벤트를
    /// 처리한다. 그 안에서 부르면 재진입이라, 메인 루프가 바깥에서 부른다 (`drainInitialShow`).
    pending_initial_show: bool = false,
    /// 첫 창을 띄우는 중. 그 사이 들어온 토글은 무시한다 — 띄우는 도중에 숨기기가 끼면 창 상태가 어긋난다.
    initial_show_running: bool = false,
    /// #87 — Alt+Enter / Shift+Alt+Enter fullscreen 상태. hide 가 건드리지 않아
    /// F1 hide→show 시 그대로 복원된다 (Win `Window.fullscreen_mode` 동등).
    /// layer-shell 계열에서만 동작 — xdg fallback(GNOME/Cinnamon)은 별도(#87).
    fullscreen_mode: FullscreenMode = .none,
    /// #213 — Ctrl+Shift+I 의 deferred About. key 핸들러는 flag 만 set, main
    /// loop 의 `drainAboutRequest` 가 실제로 About 다이얼로그를 연다. About 의
    /// `createDialogSurface` 가 `roundtrip` (inner dispatchBuffered) 을 돌리는데,
    /// 이게 outer `dispatchBuffered` 의 reentrant context 안에서 호출되면 공유
    /// `self.input` / `input_len` 이 outer 의 stale `offset` 과 어긋나 post-loop
    /// 의 `input_len - offset` 뺄셈이 underflow → integer overflow panic (#213).
    /// quit / dismiss 와 동일하게 deferred 로 reentrancy 제거.
    pending_about_request: bool = false,
    /// #501 — config 를 읽지 못했거나 만들지 못한 안내. **loop 안에서** 보여준다 —
    /// config 로드 시점에는 Wayland backend 가 없어 다이얼로그가 stderr / log 로만
    /// 가고, 데스크톱 아이콘이나 autostart 로 띄운 사용자에게는 보이지 않는다
    /// (`dialog/linux.zig` 참고). 문자열은 `Config` 소유이고 그쪽이 우리보다 오래
    /// 산다. non-null 이면 아직 안 보여준 것이다.
    pending_config_notice: ?[]const u8 = null,
    /// #655 — config 를 고쳐서 띄웠다는 안내가 밀려 있는가. 문구 자체는 `config.zig` 가
    /// 들고 있어 (`pendingConfigNotice`) 여기는 한 번만 부르게 하는 빗장이다.
    pending_config_repair: bool = false,
    /// #701 — launcher 가 남긴 sway · Hyprland 자동 실행 안내를 이미 찾아봤는가. 파일을
    /// iteration 마다 읽지 않으려는 빗장이다.
    desktop_notice_checked: bool = false,
    /// #655 — 안내 오버레이의 Cancel 자리 버튼이 할 일. `null` 이면 그 자리는 평소대로
    /// 창을 닫는 취소다. **누르면 실행만 하고 창은 남는다.**
    notice_inline_action: ?*const fn () void = null,
    /// #496 1-a — 라벨 binding 이 현재 keymap 으로 **닿지 않을 때** 쓸 대체 위치.
    /// `config.key_bindings` 와 같은 인덱스다. keymap 이 바뀔 때마다 다시 계산한다
    /// (`wl_keyboard.keymap` 은 layout 을 바꿔도 다시 온다) — layout 종속 판정이라
    /// 로드 시점에 한 번 굳히면 사용자가 layout 을 바꾼 뒤 틀린다.
    binding_fallbacks: [config_mod.MAX_KEY_BINDINGS]?config_mod.PhysicalCode =
        @splat(null),
    /// #496 1-b — sway 전역 핫키 등록을 **keymap 이 온 뒤로** 미룬다. 등록을 위치
    /// (`bindcode`) 로 하려면 "이 문자를 내는 키가 어디인가" 를 알아야 하는데,
    /// `client.run()` 앞에서는 `wl_keyboard.keymap` 이 아직 오지 않았다.
    ///
    /// 미루는 창은 밀리초 단위다 — keymap 은 seat 의 keyboard capability 가 생길 때
    /// 오고 focus 와 무관하다. 그 사이 핫키가 없지만, 그 시점엔 창도 막 뜨는 중이다.
    pending_sway_toggle_register: bool = false,
    /// #282 C1 — info/error dialog 도 About 과 같은 deferred. `showInfo` 는
    /// 탭 한도(Ctrl+Shift+T)·shell 소실 알림에서 `handleNewTab`(= processKeyEvent
    /// reentrant) 를 통해 동기 호출되는데, `openInfoDialog` → `createDialogSurface`
    /// 의 roundtrip 이 outer dispatchBuffered 를 corrupt 한다 (About 과 동일 원인).
    /// callback 은 아래 buffer 에 복사 + flag set 만, main loop 의 `drainInfoRequest`
    /// 가 reentrancy 밖에서 연다.
    pending_info_request: bool = false,
    pending_info_severity: dialog_mod.Severity = .info,
    pending_info_title_buf: [128]u8 = undefined,
    pending_info_title_len: usize = 0,
    pending_info_msg_buf: [dialog_linux.message_capacity]u8 = undefined,
    pending_info_msg_len: usize = 0,
    pending_info_is_about: bool = false,
    pending_info_msg_owned: ?[]u8 = null,
    // L8-β / #295 — wl_output binding + 화면 해상도. layer-shell anchor / size /
    // margin 계산에 사용. mode event (flag CURRENT) 에서 width / height 받음.
    // 0 이면 못 받은 상태 — `screen_fallback_*` 로 대체.
    //
    // #295 — screen_width/height 는 "현재 기준 output" 의 해상도. 기준 output 은
    //   1. main surface 의 `wl_surface.enter` 가 가리킨 output (최우선), 없으면
    //   2. 첫 bind output (`output_id`).
    // advertise 된 모든 wl_output 을 `outputs` slot 에 bind/추적 — mixed-monitor
    // 에서 compositor 가 layer surface 를 focused output 에 놓았을 때 그 output
    // 의 mode/scale 로 layout 을 재계산한다 (sway headless 실측: 기준 불일치 시
    // 이종 해상도 폭 50%→62.5%, 이종 배율 50%→25% + 1x buffer upscale blur).
    output_id: u32 = 0,
    screen_width: i32 = 0,
    screen_height: i32 = 0,
    // #351 — layout 계산에 쓰는 **logical** work-area. compositor 가 알려준 값이고
    // 우리가 physical 에서 추정하지 않는다. 0 = 아직 못 받음.
    //
    // 출처는 `createShellObjects` 의 초기 안전 commit (#336) 이다 — 4-edge anchor
    // + `set_size(0,0)` + `set_margin(0,0,0,0)` + `exclusive_zone(0)` 상태의
    // configure 가 정확히 work-area (다른 panel 의 exclusive zone 을 뺀 영역) 다.
    // layer-shell spec: *"If you pass 0 for either value, the compositor will
    // assign it and inform you of the assignment in the configure event."*
    //
    // 왜 추정하지 않는가 — physical → logical 유도 규칙이 compositor 마다 다르다
    // (실측: 3840/1.7=2258.8 을 KWin 은 2259 로 올리고, 1280/1.7=752.9 를 sway 는
    // 752 로 내린다).
    // `physicalToLogical` 로 계산하면 KWin 에서 2258 이 나와 실제(2259)와 1 어긋나고,
    // 그 오차를 보정하려던 것이 overscan 이었다 (#220 → #233 → #351 로 세 번 반복).
    screen_logical_w: i32 = 0,
    screen_logical_h: i32 = 0,
    // #351 — 초기 안전 commit 을 보내고 그 configure 를 아직 못 받았는가. 두 가지를
    // 담당한다:
    //   ① 그 상태의 configure 만 work-area 로 latch (아래 configure 핸들러).
    //      **one-shot** — Hyprland 는 한 상태에서 configure 를 여러 번 보낸다 (실측 14회).
    //   ② 그 사이 실제 layout 송신을 **보류**. 두 state 가 동시에 outstanding 이면
    //      도착한 configure 가 어느 state 의 것인지 특정할 수 없다 (configure 를 commit
    //      마다 1:1 로 보내는 것은 spec 보장이 아니다 — coalesce 하는 compositor 에서는
    //      실제 layout 의 크기를 work-area 로 오인 latch 하게 된다). 보류한 송신은
    //      latch 직후 configure 핸들러가 이어서 보낸다 (continuation) — 유실이 아니다.
    initial_safe_pending: bool = false,
    outputs: [max_tracked_outputs]OutputSlot = @splat(.{}),
    // #295 — 현재 basis 로 쓰는 output 의 object id. 0 = 아직 미확정 (startup /
    // 재생성 직후) → 첫 bind output 이 기준. `wl_surface.enter`/`leave` 로 갱신되는
    // OutputSlot.entered 집합에서 batch 종료 후 안정적으로 선택 (drainSurfaceOutputs):
    // 현재 basis 가 여전히 집합에 있으면 유지한다. 이 "유지" 규칙이 핵심 —
    // sway/wlroots 는 인접 output 경계에 flush 인 layer surface 에 *양쪽* output
    // 의 enter 를 보내는데(KWin 은 실제 픽셀 덮는 output 만), enter 마다 basis 를
    // 뒤집으면 재생성 surface 가 또 양쪽 enter → 무한 recreate 진동이 된다
    // (기본 config offset=100 우측 패널 + 오른쪽 인접 모니터에서 실측 재현).
    current_output_object_id: u32 = 0,
    // #570 — 같은 mode event 재송신은 중복 기록하지 않되, 같은 주사율인 다른
    // output으로 옮겨도 현재 screen이 바뀌었음을 한 줄 남긴다.
    logged_display_timing_output_id: u32 = 0,
    logged_display_timing_millihz: i32 = 0,
    // #295 — 이번 dispatch batch 에 surface 의 enter/leave 가 있었음. batch 종료
    // 후 drainSurfaceOutputs 가 entered 집합을 보고 basis 를 한 번만 재선택한다
    // (intra-batch 의 중간 enter 값으로 recreate 예약하던 진동 제거). batch-local.
    surface_outputs_dirty: bool = false,
    // #295 — bindGlobals 완료 표시. 이후 도착하는 wl_output global (hotplug 연결)
    // 은 handleRegistryGlobal 이 즉시 bind, 이전 (startup registry dump) 은
    // bindGlobals 가 일괄 bind.
    globals_bound: bool = false,
    // #241 — 모니터 hotplug 대응 플래그.
    //  - output_topology_pending: 이번 dispatch batch 에 output topology 변화가
    //    있었음 — wl_output 의 global 추가(모니터 연결/재구성) 또는 우리 bind 한
    //    output 의 global_remove(분리). KWin 은 분리·재연결 모두에서 topology
    //    이벤트와 layer-surface closed 를 같은 batch 로 보낸다(시연 확인). 그래서
    //    closed 즉시 판정 대신, batch 전체 처리 후 main loop drain 에서 "quit 요청
    //    + 이 flag" 면 사용자 Alt+F4 가 아니라 output re-home 으로 보고 recreate.
    //    batch-local — drain 끝에서 clear 해 다음의 *진짜* Alt+F4 가 오인되지 않게.
    //    (batch 내 이벤트 순서 무관 — closed 가 topology 이벤트보다 먼저 와도 OK.)
    //  - pending_output_recreate: (#929 — COSMIC 에서 hotkey 로 앞으로 올 때도 쓴다) visible 상태 output topology 변화로 closed 된
    //    경우의 deferred 재생성 요청. closed/drain 은 swapMainSurfaceSeamless(내부
    //    configure pump=reentrant) 를 직접 못 부르므로 main loop 에서 처리.
    //  (#295 note: 이전의 output_rebind_pending 은 "첫 output 재bind 전용" 이라
    //   제거 — 이제 모든 신규 wl_output global 이 즉시 bind 되므로 replug 는
    //   일반 add 경로로 처리된다.)
    output_topology_pending: bool = false,
    pending_output_recreate: bool = false,
    //  - output_recreate_deferred: #859 — pending_output_recreate 가 "출력이 하나도 없어"
    //    미뤄진 상태. 로그를 미룰 때 · 다시 만들 때 한 번씩만 남기려고 둔다.
    output_recreate_deferred: bool = false,
    // fractional scaling — KDE Plasma 6 의 125% / 150% / 170% 등. compositor 가
    // advertise 안 한 환경 (GNOME mutter / wlroots 등) 에선 0 이라 미사용 — `preferred_scale`
    // default `fractional_scale_denominator` (= 120 = 1.0x) 로 no-op 동작.
    viewporter_id: u32 = 0,
    fractional_scale_manager_id: u32 = 0,
    // #193 — wp_cursor_shape protocol object ids + cached last shape (set_shape
    // 가 last_serial 필요해 enter event 까지 0 으로 둠, 변경 시만 송신).
    cursor_shape_manager_id: u32 = 0,
    cursor_shape_device_id: u32 = 0,
    last_cursor_shape: u32 = 0,
    // #203 Phase C — xdg_activation_v1 global. focus return 용. dismiss 직전
    // 활성 surface (dialog) 가 token 발급 → main 에 activate. 미advertise
    // 환경은 fallback (focus return 안 됨, 사용자가 main 클릭 필요).
    xdg_activation_id: u32 = 0,
    keyboard_shortcuts_inhibit_manager_id: u32 = 0,
    // 진행 중 token 발급 단계 추적 — get_activation_token 요청 후 done event
    // 받을 때까지 임시. 받으면 token 문자열을 별 buffer 에 저장 + activate
    // 호출. 동기 roundtrip 으로 wait.
    pending_activation_token_id: u32 = 0,
    pending_activation_token_done: bool = false,
    pending_activation_token: std.ArrayList(u8) = .empty,
    /// #932 — 바깥 앱 (편집기 · 브라우저) 을 열려고 활성화 토큰을 기다리는 중이면 그 토큰 객체.
    /// 일반 창은 스스로 뒤로 갈 수 없어서 (`yieldTopmostUntilNextShow` 가 할 일이 없다), 연 앱이
    /// 토큰으로 앞에 오게 한다. done 이벤트가 오면 `pending_open_path` 를 연다.
    pending_open_token_id: u32 = 0,
    pending_open_path: std.ArrayList(u8) = .empty,
    // #193 — `set_shape(serial, shape)` 의 serial 은 *pointer enter event*
    // serial 이어야 함 (spec). `last_serial` 은 keyboard / button / pointer
    // 모든 종류의 최신 serial 이라 typing / click 직후엔 pointer-enter 가
    // 아닌 serial → compositor reject + cursor 변경 안 됨. pointer enter
    // 만 별도 보관.
    last_pointer_enter_serial: u32 = 0,
    /// #203 Phase C — focus surface 추적. dialog 가 *실제* keyboard focus 인지
    /// 확인 + xdg-activation token 발급 가드 + pointer focus 기반 modal click
    /// filter. wl_keyboard.enter / wl_pointer.enter payload 의 surface
    /// object id, leave 시 매칭되는 id 면 0 으로 reset. 같은 client 의 다른
    /// surface (dialog vs main) 구분 가능.
    last_keyboard_focus_surface_id: u32 = 0,
    last_pointer_enter_surface_id: u32 = 0,
    /// per-surface — `createShellObjects` 가 create, `destroyShellObjects` 가 destroy.
    viewport_id: u32 = 0,
    fractional_scale_id: u32 = 0,
    /// preferred_scale event 가 받는 numerator. denominator = 120.
    /// physical_px = logical_px × preferred_scale / 120.
    preferred_scale: u32 = fractional_scale_denominator,
    /// #336 — preferred_scale event 를 한 번이라도 받았는지. layer-shell 의 첫
    /// 실제 layout commit 을 scale 확정까지 보류하는 boot 대기(settleInitialLayout)
    /// 의 종료 조건. 값이 안 바뀌는 100%(120→120) 케이스도 event 수신 자체로 확정
    /// 처리하려고 applyScaleChange 의 값 비교와 별개로 event handler 가 set 한다.
    preferred_scale_received: bool = false,
    /// #631 — 마지막으로 보낸 layout 이 **함의하는 크기** (논리). 4-edge anchor + `size=0` 이면
    /// compositor 가 주는 크기는 정의상 `work-area − (양쪽 여백)` 이다. 그것과 다른 configure 가
    /// 오면 우리 latch 가 낡은 것이다 — 배율뿐 아니라 **패널의 exclusive zone 이 바뀔 때**도
    /// work-area 가 달라지는데, 그 변화에는 우리에게 오는 직접 신호가 없다 (다른 client 의 zone 은
    /// 프로토콜상 보이지 않는다). 0 이면 검사하지 않는다 (fullscreen · 초기 안전 commit).
    expected_logical_w: i32 = 0,
    expected_logical_h: i32 = 0,
    /// 그 감지로 다시 받는 시도의 남은 횟수 (`work_area_recheck_max`).
    work_area_recheck_left: u8 = work_area_recheck_max,
    /// #631 — `screen_logical_*` 를 latch 한 시점의 배율. 배율이 바뀌면 그 논리 크기는 옛 값이라
    /// 버려야 하는데 (compositor 의 논리 화면 = 물리 ÷ 배율), boot 처럼 *방금 그 배율로* 받은
    /// latch 까지 버리면 첫 layout 이 fallback 추정을 쓴다. 그래서 "값이 있는가" 가 아니라
    /// **어느 배율에서 받은 latch 인가**로 판단한다.
    screen_logical_scale: u32 = 0,
    /// #619 — **마지막 layer-surface configure 의 논리 크기.** buffer 크기 계산이
    /// configure 핸들러 한 곳에만 있으면, 배율만 바뀌고 우리가 요청한 layout 이
    /// 그대로일 때 compositor 가 configure 를 다시 보내지 않아 buffer 가 옛 배율의
    /// 물리 크기로 남는다 (그리고 compositor 가 그걸 새 배율 크기로 늘려 그린다).
    /// `applyScaleChange` 가 이 값으로 다시 계산한다.
    /// #583 B12 — `-size` 회차에서 요청 격자를 담은 configure 를 기다린 횟수. 무한정 기다리면
    /// PTY 가 영영 안 뜨므로 상한 (`max_grid_wait_configures`) 을 둔다.
    grid_wait_configures: u8 = 0,
    last_configure_w_logical: i32 = 0,
    last_configure_h_logical: i32 = 0,
    /// #336 — 첫 frame(map) 이전에 layer-surface 가 closed 된 신호. boot 표시
    /// 경로가 이걸 보고 quit 이 아니라 destroy + 재생성(상한)으로 처리한다. map
    /// 이후의 pending_quit_request(Alt+F4 / output re-home, #241)와 구분된다.
    init_layer_closed: bool = false,
    // #244 — KDE Plasma direct KGlobalAccel용 D-Bus session bus client
    // (libdbus-1 dlopen). 연결 실패는 fatal 아님 — hotkey 없이 terminal 자체는
    // 정상이며 auto_start_hidden는 즉시 표시로 fallback한다.
    dbus_session: ?dbus.SessionBus = null,
    /// #770 — `dbus_session` 의 watch 목록. main loop 가 D-Bus 사건 (KDE hotkey 등) 에 깨어나게
    /// `poll` 에 넣는다. libdbus 가 이 주소를 들고 있으므로 Client 안에 둔다.
    dbus_watches: dbus.WatchSet = .{},
    /// #770 — watch 를 걸었는가. 못 걸었으면 예전처럼 `frame_poll_ms` 마다 D-Bus 를 긁는다.
    dbus_watches_installed: bool = false,
    // #244 — KDE Plasma KGlobalAccel direct client.
    // heap stable address는 D-Bus filter user_data가 참조하며, dbus_session보다
    // 먼저 deinit해야 한다.
    kglobalaccel_client: ?*kglobalaccel.Client = null,
    /// #382 — 측정용 실행 옵션. 셸 · 창 크기 · 표시 정책 · 핫키 등록이 이 값을 본다.
    run_opts: run_options.RunOptions = .{},
    // KGlobalAccel filter 안에서는 Wayland roundtrip을 시작하지 않는다. Pressed
    // callback은 이 flag만 세우고 main loop가 D-Bus dispatch 반환 뒤 toggle한다.
    kglobalaccel_toggle_pending: bool = false,
    /// #496 1-c · #760 — keymap 으로 풀어 KDE 에 등록한 keysym 과 수식키 (`kdeNeedsKeymap` 인
    /// hotkey 일 때만 쓴다). layout 이 바뀌었는지 비교하는 기준이라 keysym 0 은 "아직 등록 안 함" 이다.
    kde_keymap_keysym: u32 = 0,
    kde_keymap_modifiers: u32 = 0,
    /// #496 1-c — COSMIC RON 에 지금 쓰여 있는 keysym. KDE 쪽과 같은 역할이다.
    cosmic_position_keysym: u32 = 0,
    /// #510 — **기동 시** 전역 hotkey 를 못 잡았다는 기록.
    ///
    /// 발견한 자리에서 곧장 안내할 수 없어 여기 담아 둔다. Linux 의 다이얼로그는
    /// layer-shell overlay 라 Wayland globals + keyboard 가 준비된 뒤에만 그릴 수 있는데
    /// (#282 F9), KDE 라벨 등록은 그보다 앞이라 거기서 `showFatal` 을 부르면 paint 전에
    /// 죽어 **사용자는 아무것도 못 본다.** shell · font 검증이 같은 제약을 같은 방식으로
    /// 풀었고 (`keyboard ready` 뒤의 공통 지점), `fatalIfHotkeyClaimFailed` 가 그 옆에서
    /// 이 값을 소비한다.
    ///
    /// **런타임 재등록 실패는 여기 넣지 않는다.** layout 전환 같은 기동 이후 사건에서
    /// 앱을 죽이면 열려 있던 셸 세션이 함께 날아간다 — #510 이 다루는 것은 "앱이 안 뜬다"
    /// 는 기동 시점이다.
    hotkey_claim_failure: ?HotkeyClaimFailure = null,
    /// #676 — GNOME · Cinnamon에서 설정상 활성인 extension의 실제 상태 파일이 없거나
    /// 사용자가 extension을 꺼 둔 경우. 일반 창 fallback 대신 첫 PTY 전에 안내한다.
    shell_extension_required: ?gsettings_hotkey.ShellExtensionOwner = null,
    /// #830 — 확장은 켜 두었지만 셸이 다시 로그인해야 읽는 경우. 위 안내 대신 이 안내를 띄운다.
    shell_extension_relogin: ?gsettings_hotkey.Relogin = null,
    shell_extension_status: gsettings_hotkey.Status = .not_applicable,
    // surface visibility toggle state. macOS `g_visible` 동등. false
    // = 평소 (layer-shell mapped), true = hidden (wl_surface.attach(NULL) +
    // commit 송신 끝난 상태). 다음 toggle → flip + re-attach.
    surface_hidden: bool = false,
    /// #929 · #655 — layer-shell 창을 아래층 (bottom) 으로 내려 두었다. KWin · cosmic-comp 에서는 다시 앞으로
    /// 가져올 때까지 (`raiseMainLayer`) 남고, 다른 compositor 에서는 다음 relayout 이 되돌린다.
    layer_yielded: bool = false,
    /// #929 — COSMIC 워크스페이스의 타일링 상태표. cosmic-comp 에서만 채워진다.
    workspaces: cosmic_workspace.Tracker = .{},
    /// 지난번에 본 우리 화면의 타일링 상태 (`null` = 모름). 물러나 있는 동안 타일링이 켜지는 순간을 잡는다.
    cosmic_tiling_seen: ?bool = null,
    /// #929 — 물러난 채 표면을 새로 만드는 중 (`swapMainSurfaceSeamless`). `mapped` 로는 못 가른다 —
    /// KWin 에서는 숨겼다 다시 띄운 뒤에도 false 로 남을 수 있다 (`showMainBeforeNewInstancePrompt`).
    swapping_yielded: bool = false,
    /// #877 — 앱이 스스로 창을 최소화했다 (`minimizeForExtension`). GNOME · Cinnamon 에서는 확장이
    /// 창을 최소화 · 복원으로 토글하고, xdg-shell 에는 최소화를 푸는 요청이 없어서 앱은 창이 다시
    /// 보이는 순간을 직접 알 수 없다. 두 확장 모두 복원하며 창을 활성화하므로
    /// (`Main.activateWindow`), 키보드 포커스를 다시 받으면 보이는 것으로 본다.
    /// 확장이 hotkey 로 숨긴 것은 여기 담기지 않는다 — 그때 앱은 창이 보인다고 안다.
    self_minimized: bool = false,
    seat_id: u32 = 0,
    /// #347 — bind 한 `wl_seat` 버전. `wl_keyboard.release` · `wl_pointer.release` 는 v3 부터라
    /// capability 를 잃은 객체를 놓을 수 있는지 이 값으로 가른다.
    seat_version: u32 = 0,
    keyboard_id: u32 = 0,
    pointer_id: u32 = 0,
    seat_capabilities: u32 = 0,
    keyboard: xkb.Keyboard = .{},
    /// #494 — Compose 표를 올리는 시도는 한 번이다 (첫 keymap 뒤). 실패해도 다시 하지 않는다 —
    /// locale 과 Compose 파일은 프로세스 수명 동안 바뀌지 않는다.
    compose_setup_done: bool = false,
    /// #530 — 조합 중인 dead key 의 화면 표시 (`^` · `^´` …). renderer 의 `compose_preview` 가
    /// 이 버퍼를 가리킨다. IME 의 `preedit_text` 와 **다른 저장소**다 — 그쪽은 `commitPendingInput`
    /// 이 PTY 로 보내고 `input_policy` 가 판정에 쓰지만, 이것은 화면 표시만이다.
    compose_preview_buf: [32]u8 = undefined,
    compose_preview_len: usize = 0,
    pointer_x_px: i32 = -1,
    pointer_y_px: i32 = -1,
    pointer_inside: bool = false,
    /// CLIPBOARD (`Ctrl+Shift+C` · `Ctrl+Shift+V` · 오른쪽 클릭) 와 PRIMARY (마우스 선택 ·
    /// 가운데 클릭, #657). 같은 코드가 두 채널을 다룬다 (`SelectionChannel`).
    clipboard: SelectionChannel = .{ .proto = clipboard_protocol },
    primary: SelectionChannel = .{ .proto = primary_protocol },
    last_serial: u32 = 0,
    // 더블클릭 검출 — wayland `wl_pointer.button` event 에 click count 정보 없음.
    // 같은 cell 의 좌클릭 press 가 `double_click_threshold_ms` 이내 두 번이면 더블클릭.
    last_left_click_time_ms: u32 = 0,
    last_left_click_cell: ?terminal_interaction.Cell = null,
    // L10-α IME wiring. zwp_text_input_v3 manager / object id. keyboard focus
    // 가 들어오면 enable + commit, 나가면 disable + commit. commit_string event
    // 가 도착하면 그 텍스트를 PTY 로 송신 — fcitx5 가 음절 완성 시점에 보내준다.
    // preedit_string 도 받지만 overlay 는 L10-β 의 scope.
    text_input_manager_id: u32 = 0,
    text_input_id: u32 = 0,
    text_input_enabled: bool = false,
    text_input_done_serial: u32 = 0,
    // L10-β. text-input-v3 는 enter/leave/preedit/commit/delete 가 batch 로
    // 오고 `done(serial)` 에서 한 번에 적용해야 한다 (spec). batch 안 누적용
    // pending buffer 두 개 + `done` 직후 renderer 가 가리킬 preedit storage.
    pending_preedit: std.ArrayList(u8) = .empty,
    pending_commit: std.ArrayList(u8) = .empty,
    preedit_text: std.ArrayList(u8) = .empty,
    // L10-γ — 마지막으로 server 에 알린 cursor rect (pixel, surface-relative).
    // #535 — `redraw` 가 paint 를 마친 뒤 비교해 변경 시만 set_cursor_rectangle +
    // commit 보내 spam 회피 (그리기 경로마다가 아니라 프레임마다 한 번).
    last_cursor_rect_x: i32 = -1,
    last_cursor_rect_y: i32 = -1,
    last_cursor_rect_w: i32 = 0,
    last_cursor_rect_h: i32 = 0,
    // L13-α — 사용자 설정. `runBaselineWindow` 가 host 의 g_config 포인터를
    // 전달. SessionCore.init 시 shell / theme / max_scroll_lines 가 여기서.
    config: *const config_mod.Config,
    /// #682 — 명령 메뉴 · About Tip 의 단축키 글자. 재료 (`[keys]` · hotkey) 가 config 를
    /// 읽을 때만 정해지므로 `init` 에서 한 번 만든다 — 프레임마다 다시 만들 이유가 없다.
    menu_hints: command_menu.Hints,
    /// #205 — boot / show phase elapsed log 용 monotonic timer. boot path
    /// 는 `runBaselineWindow` 진입에 start, show path 는 매 `handleActivatedToggle`
    /// show 분기 시작에 reset. 사용자 *체감* 1-2 sec startup latency 가 어느
    /// phase 에 모이는지 확정 위한 진단 인프라 — fix 는 측정 결과 본 후.
    /// #451 — `time.Timer` ➡️ `runtime.Timer` (`Io.Timestamp` 기반). 시계 조회가 더 이상
    /// 실패하지 않으므로 예전의 `catch null` 분기가 사라진다. `?` 는 그대로다 — "아직
    /// 시작 안 함" 을 뜻하는 것이지 실패가 아니었다.
    boot_timer: ?Timer = null,
    show_timer: ?Timer = null,
    /// 자식 셸 extra env. Client.init 에서 config.shell + theme luminance 로
    /// 채워진다. SessionCore.init 에 slice 로 전달 — Client lifetime 안에서
    /// storage valid.
    extra_env_storage: [linux_extra_env_entry_count]terminal_backend.ExtraEnv = undefined,
    /// L12-β — `tab_actions.Host.override_ptr` 가 가리키는 storage. arrow `<`
    /// `>` 로 사용자가 활성 탭 추적을 일시 정지한 경우 true — L12-γ scope,
    /// L12-β 에서는 항상 false. `tab_actions.Host` 자체는 매 호출 시 stack
    /// 에 build (`buildTabActionsHost`) — Client field 로 보관하면 init
    /// 시점 (return-by-value) 의 callback ptr / override_ptr 주소가 stale.
    tab_scroll_override: bool = false,
    /// #268 2b — 탭바 컨트롤 버튼 (`<` `>` `×` `+`) 의 hover 대상. pointer
    /// motion 마다 갱신, 변경 시에만 재렌더. 렌더러가 hover 배경 박스를 그림.
    tab_hover: tab_layout.Area = .none,
    /// #329 command/shortcut menu 표시 상태.
    command_menu_open: bool = false,
    command_menu_hover: ?command_menu.Command = null,
    /// #646 — pointer 가 올라간 검색바 컨트롤.
    search_hover: ?search_bar.Control = null,
    /// #646 — 이번 누름이 검색바에서 시작했는가. 시작했으면 이어지는 이동 · 뗌을 터미널이
    /// 보면 안 된다 (바 밖에서 뗐다 해도 셀 좌표로 해석돼 선택이 생긴다).
    search_press: bool = false,
    /// #646 — 마지막 프레임의 검색바 배치. 히트 테스트가 **그린 것과 같은 사각형**을 봐야
    /// 하므로 다시 재지 않고 그릴 때 쓴 값을 그대로 둔다.
    search_geom: search_bar.Geometry = .{},
    /// #329 — 메뉴 keyboard focus (Up/Down/Home/End/Tab 이동, Enter/Space 실행).
    command_menu_focus: ?command_menu.Command = null,
    /// #329 — 작은 viewport 에서 entry 단위 scroll 의 첫 표시 entry 인덱스.
    command_menu_first: usize = 0,
    /// wheel fixed(1/256) 값 누적 — notch(2560) 단위 menu scroll (dialog 동일 패턴).
    command_menu_axis_remainder: i64 = 0,
    /// #502 — mouse reporting / alternate scroll 의 휠 notch 누적 (`WHEEL_DELTA`
    /// 눈금). 정밀 휠 · 터치패드는 한 이벤트가 한 notch 에 못 미쳐서 누적 없이는
    /// 아무것도 안 나간다. 나머지는 보존한다.
    report_wheel_accum: i32 = 0,
    /// #502 — 눌려 있는 버튼. Wayland `wl_pointer.motion` 은 버튼 상태를 싣지
    /// 않아서 (Windows `WM_MOUSEMOVE` 의 `MK_*` 와 다르다) 직접 추적해야 드래그를
    /// 보고할 수 있다.
    pointer_left_down: bool = false,
    pointer_middle_down: bool = false,
    pointer_right_down: bool = false,
    /// L12-β — read thread → main thread pending close queue. shell process
    /// 가 exit (PTY EOF) 시 read thread 가 `linuxTabExit` 호출 → 직접 close
    /// 면 다른 탭의 read thread join 시 deadlock 가능 + multi-tab 시 잘못된
    /// 종료 (모든 탭 cascade). macOS host (`g_pending_close_buf`) 와 동등
    /// 패턴 — read thread 는 buf 에 ptr append, main loop 가 drain.
    pending_close_buf: std.ArrayList(usize) = .empty,
    /// #451 — `Thread.Mutex` ➡️ `Io.Mutex` (릴리즈 노트 *Sync Primitives*). 잠그는 쪽 하나가
    /// PTY read thread 라 취소 개념이 없어 `lockUncancelable` 을 쓴다.
    pending_close_mutex: std.Io.Mutex = .init,
    /// L12-γ — tab bar 의 가로 scroll 위치 (pixel, tab area 좌측 기준). 탭
    /// 폭 합이 viewport 폭 넘을 때만 의미. user override = false 면 매 paint
    /// 시 `ensureActiveVisible` 로 자동 보정 (활성 탭이 viewport 안 들어옴).
    /// user 가 `<` `>` 클릭하면 override true 되어 자동 보정 정지.
    tab_scroll_x: f32 = 0,
    /// L12-γ-5 — Wayland client-side key repeat state. compositor 가 알려준
    /// rate / delay (`wl_keyboard.repeat_info`) 따라 main loop 의 timer 가
    /// repeat event simulate. macOS / Windows 는 OS 자동, Linux Wayland 는
    /// client 책임 (spec). keycode=0 이면 disarm. delay 가 첫 repeat 까지,
    /// 그 후 `1000/rate` ms 마다 repeat.
    key_repeat_keycode: u32 = 0,
    key_repeat_next_ms: i64 = 0,
    key_repeat_rate_hz: i32 = 0,
    key_repeat_delay_ms: i32 = 0,
    /// #245 — drag-select auto-scroll. 선택 드래그 중 포인터가 grid 위/아래 경계
    /// 밖이면 방향 저장(-1=위/older, +1=아래/newer, 0=비활성). main loop tick
    /// (`maybeAutoScrollSelection`)이 이 동안 주기적으로 viewport 스크롤 + 마지막
    /// 포인터(`pointer_*_px`)로 selection.update 재호출 → 멈춰 있어도 연속 스크롤 +
    /// scrollback 까지 선택 연장. 선택 종료(button release)에서 0 으로.
    sel_autoscroll_dir: i8 = 0,
    sel_autoscroll_next_ms: i64 = 0,
    /// L12-γ-3 — tab drag-and-drop reorder state. cross-platform
    /// `tab_interaction.DragState` — mac / win 공유. `handleTabBarClick`
    /// 의 본체 single-click 에서 `begin`, `handlePointerMotion` 에서 `move`
    /// + 탭 area 가장자리 auto-scroll, button release 에서 `finish` →
    /// `session.reorderTabs` (mac 패턴 그대로, host hook 추가 안 함).
    tab_drag: tab_interaction.DragState = .{},
    /// #647 — 지금 가리키는 링크. **창 하나에 하나** (포인터가 하나라서 pane 이 여럿이어도
    /// 한 곳이다). Windows `App.link_hover` · macOS `g_link_hover` 와 같은 것이다.
    link_hover: link.Hover = .{},
    /// #483 4c — 분할선 드래그. 누른 분할선의 노드 · 축과 지금 포인터의 분할 축 좌표. **놓을 때만**
    /// 트리에 적용한다 (확정 설계 축 2 — 드래그 중 PTY resize 폭풍 방지, Konsole 방식). 드래그 중엔
    /// `frameInputs` 가 스냅된 자리의 amber 고스트를 그린다.
    sep_drag: ?SepDrag = null,

    fn init(rt: Runtime, allocator: std.mem.Allocator, cfg: *const config_mod.Config, opts: run_options.RunOptions) !Client {
        const path = try waylandSocketPath(rt, allocator);
        defer allocator.free(path);
        // 첫 init 시점엔 wp_fractional_scale_v1 의 preferred_scale event 가
        // 아직 안 왔으니 default 120/120 (= 1.0x). event 받은 후 rebuildFonts.
        const font_size = terminal_size.TerminalFontSize.init(cfg.terminalFontSpec());
        var renderer = try software_terminal.Renderer.init(
            allocator,
            cfg,
            font_size.spec(),
            fractional_scale_denominator,
            fractional_scale_denominator,
        );
        renderer.opacity_alpha = cfg.opacity_alpha;
        errdefer renderer.deinit(allocator);
        const wayland_fd = connectWaylandSocket(path) catch |err| {
            // `connectWaylandSocket` 의 `FileNotFound` / `AccessDenied` /
            // `ConnectionRefused` 만 위로 올리면 사용자가 본 메시지가 "TildaZ failed to start. Error: FileNotFound"
            // 한 줄 — Wayland 세션인지 X11 세션인지조차 알 수 없다. 시도한 socket
            // path + WAYLAND_DISPLAY / XDG_SESSION_TYPE / XDG_RUNTIME_DIR raw 값을
            // log + stderr 양쪽에 같이 노출하고, caller 가 분기 가능한 의미 이름
            // (`WaylandSocketUnavailable`) 으로 변환.
            reportWaylandSocketFailure(rt, allocator, path, err);
            return error.WaylandSocketUnavailable;
        };
        const theme = cfg.theme orelse fallback_theme;
        return .{
            .rt = rt,
            // #454 — SWAYSOCK 존재가 아니라 peer PID 비교다: stale 환경변수가 KDE 에서
            // sway 경로를 오발동시킨 회귀의 fix (`sway_ipc.isSwayCompositor` 주석).
            .is_sway = sway_ipc.isSwayCompositor(rt, wayland_fd),
            .allocator = allocator,
            .wayland_fd = wayland_fd,
            // #439 — 유휴 깨우기용 `eventfd`. 실패해도 진행한다 (필드 주석 참고).
            // `NONBLOCK` 이라 비었을 때의 read 가 막히지 않고, `CLOEXEC` 라 자식 셸에
            // 새지 않는다.
            .output_eventfd = blk: {
                const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
                break :blk switch (posix.errno(rc)) {
                    .SUCCESS => @intCast(rc),
                    else => -1,
                };
            },
            .renderer = renderer,
            .font_size = font_size,
            .config = cfg,
            .menu_hints = blk: {
                var hotkey_buf: [64]u8 = undefined;
                break :blk config_mod.commandMenuHints(
                    cfg.key_bindings[0..cfg.key_binding_count],
                    config_mod.hotkeyDisplay(&hotkey_buf, cfg.hotkey),
                );
            },
            // #501 — 로드 실패 안내를 loop 로 넘긴다. `Config` 가 문자열을 소유하고
            // 우리보다 오래 산다.
            .pending_config_notice = cfg.load_notice,
            .pending_config_repair = config_mod.pendingConfigNotice() != null,
            .run_opts = opts,
            .extra_env_storage = .{
                .{ .name = "TERM", .value = "xterm-256color" },
                // Linux 는 `C.UTF-8` — POSIX 표준 portable UTF-8 locale, 모든
                // 주요 distro 에 보장. macOS / Windows 의 `en_US.UTF-8` 은 그
                // OS 의 기본 locale 이라 setlocale OK, 단 Linux 는 distro 에
                // 따라 `en_US.UTF-8` 미설치 가능 (사용자 환경 = ko_KR.utf8 +
                // C.utf8 만). setlocale 실패하면 bash readline 이 single-byte
                // 모드로 떨어져 한글 paste / IME commit 깨짐 — 사용자 보고로
                // 확정.
                .{ .name = "LANG", .value = "C.UTF-8" },
                .{ .name = "LC_CTYPE", .value = "C.UTF-8" },
                .{ .name = "COLORFGBG", .value = themes.colorFgBg(theme) },
                .{ .name = "SHELL", .value = cfg.shell },
            },
        };
    }

    fn deinit(self: *Client) void {
        // #198 — toggle listener cleanup. socket file 도 unlink — 다음 인스턴스가
        // 깨끗하게 bind 가능.
        if (self.toggle_listener_fd >= 0) {
            closeFd(self.toggle_listener_fd);
            single_instance.cleanup(self.rt);
            self.toggle_listener_fd = -1;
        }
        if (self.sway_reload_fd >= 0) closeFd(self.sway_reload_fd);
        self.sway_reload_fd = -1;
        if (self.hyprland_reload_fd >= 0) closeFd(self.hyprland_reload_fd);
        self.hyprland_reload_fd = -1;
        if (self.kglobalaccel_client) |client| {
            client.deinit();
            self.allocator.destroy(client);
            self.kglobalaccel_client = null;
        }
        if (self.dbus_session) |*session| {
            session.deinit();
            self.dbus_session = null;
            self.dbus_watches = .{};
            self.dbus_watches_installed = false;
        }
        self.clearSelectionOwnership(&self.clipboard);
        self.clearSelectionOwnership(&self.primary);
        self.keyboard.deinit();
        self.pending_preedit.deinit(self.allocator);
        self.pending_commit.deinit(self.allocator);
        self.preedit_text.deinit(self.allocator);
        self.pending_activation_token.deinit(self.allocator);
        self.pending_open_path.deinit(self.allocator);
        if (g_open_client == self) {
            g_open_client = null;
            system_open.linux_deferred_open = null;
        }
        for (self.received_fds.items) |fd| closeFd(fd);
        self.received_fds.deinit(self.allocator);
        if (self.active_buffer) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            self.active_buffer = null;
        }
        for (self.retired_buffers.items) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        self.retired_buffers.deinit(self.allocator);
        for (self.stashed_buffers.items) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        self.stashed_buffers.deinit(self.allocator);
        // #203 Phase C — dialog surface 가 떠 있는 상태로 종료 시 cleanup.
        // wayland connection 이 곧 close 라 send 실패는 무시 — buffer mmap /
        // fd 만 안전하게 해제.
        if (self.dialog.active_buffer) |*buffer| {
            buffer.deinit();
            self.dialog.active_buffer = null;
        }
        for (self.dialog.retired_buffers.items) |*buffer| buffer.deinit();
        self.dialog.retired_buffers.deinit(self.allocator);
        // #277 S2 — GL context 도 buffer 정리 뒤에 없앤다 (target 파괴가 context 를
        // 필요로 한다).
        if (self.gl_context) |*ctx| {
            // batch (셰이더 / 버퍼) 를 context 파괴 **전에** 정리한다 — GL 객체라
            // context 가 살아 있어야 지울 수 있다.
            if (self.gl_batch) |*batch| {
                batch.deinit(&ctx.api, self.allocator);
                self.gl_batch = null;
            }
            if (self.gl_text_batch) |*batch| {
                batch.deinit(&ctx.api, self.allocator);
                self.gl_text_batch = null;
            }
            if (self.gl_atlas_store) |*atlas| {
                atlas.deinit(&ctx.api, self.allocator);
                self.gl_atlas_store = null;
            }
            if (self.gpu_timer) |*t| {
                t.deinit(&ctx.api);
                self.gpu_timer = null;
            }
            ctx.deinit();
            self.gl_context = null;
        }
        // #277 — GPU 자원은 **모든 buffer 를 정리한 뒤에** 없앤다. bo 파괴에
        // device 가 필요하므로 순서가 뒤바뀌면 안 된다.
        if (self.gpu) |*gpu| {
            gpu.deinit();
            self.gpu = null;
            self.gpu_enabled = false;
        }
        if (self.dialog.message_owned) |message| self.allocator.free(message);
        self.dialog.message_owned = null;
        if (self.pending_info_msg_owned) |message| self.allocator.free(message);
        self.pending_info_msg_owned = null;
        if (self.session) |*session| {
            session.deinit();
            self.session = null;
        }
        // #439 — 유휴 깨우기 eventfd 도 **session.deinit 뒤에** 닫는다. 이 fd 에 쓰는 것이
        // PTY read thread 라, 먼저 닫으면 살아 있는 thread 가 닫힌 번호에 write 한다 —
        // 그 사이 다른 fd 가 같은 번호를 받으면 엉뚱한 곳에 쓰게 된다. `session.deinit` 이
        // 모든 PTY thread 를 join 한 뒤라야 안전하다 (바로 아래 `pending_close_buf` 와 같은
        // 이유이고, 위쪽 `toggle_listener_fd` 는 read thread 와 무관해 먼저 닫아도 된다).
        if (self.output_eventfd >= 0) {
            // #770 — SIGTERM 핸들러도 이 fd 에 쓴다. 닫기 전에 떼어 낸다.
            signal_exit.setWakeFd(-1);
            closeFd(self.output_eventfd);
            self.output_eventfd = -1;
        }
        // #212 — `pending_close_buf` 는 *session.deinit 뒤에* 해제. session.deinit
        // 이 각 Tab 의 backend.deinit (master_fd close) → PTY read/wait thread 가
        // EOF 로 `onPtyExit` → `linuxTabExit` 를 호출해 이 buffer 에 append 하기
        // 때문. 먼저 해제하면 종료 (quit confirm OK 등) 시 freed ArrayList 에
        // append → capacity 산정에서 integer overflow (use-after-free). session.
        // deinit 이 모든 PTY thread 를 join 한 뒤엔 더 이상 append 없으므로 안전.
        self.pending_close_buf.deinit(self.allocator);
        self.renderer.deinit(self.allocator);
        closeFd(self.wayland_fd);
    }

    /// #577 — registry → globals 까지. `run` 과 `showFatalStandalone` 이 **같은 코드**를
    /// 쓴다. 사이에 끼어드는 것이 없는 구간이라 그대로 뺄 수 있었고, 그래서 `run` 의
    /// 나머지 순서 (GPU → KGlobalAccel → keyboard) 는 손대지 않았다 — 그 순서에는
    /// #277 · #496 1-c 의 근거가 붙어 있다.
    fn connectAndBindGlobals(self: *Client) !void {
        try self.getRegistry();
        try self.roundtrip();
        self.logBootElapsed("registry+roundtrip");

        if (self.caps.compositor.name == 0) return error.WaylandCompositorMissing;
        if (self.caps.shm.name == 0) return error.WaylandShmMissing;
        if (self.caps.xdg_wm_base.name == 0) return error.WaylandXdgWmBaseMissing;

        try self.bindGlobals();
        try self.roundtrip();
    }

    /// #577 — dialog overlay 를 그릴 수 있는 최소 상태까지만 세운다
    /// (`showFatalStandalone` 전용). GPU 와 전역 hotkey 등록은 건너뛴다 — dialog surface
    /// 는 항상 `wl_shm` 이고, 곧 종료할 프로세스가 KDE 단축키 레지스트리를 건드릴 이유가
    /// 없다.
    ///
    /// `argb8888` 과 keyboard 는 `run` 과 겹치는 세 줄이다. 그쪽 순서를 바꾸지 않으려고
    /// (사이에 GPU · KGlobalAccel 이 있다) 여기 다시 적었다 — **bring-up 순서를 고칠
    /// 때는 `run` 과 이 함수를 함께 본다.**
    fn bringUpForDialog(self: *Client) !void {
        try self.connectAndBindGlobals();
        self.logCapabilities();
        // L13-γ — dialog surface 도 alpha 채널이 필요하다 (`run` 의 같은 검사).
        if (!self.saw_argb8888) return error.WaylandShmArgb8888Missing;
        // dialog 를 Enter · Esc 로 닫을 수 있어야 한다.
        try self.createKeyboardIfAvailable();
        if (self.keyboard_id != 0) try self.roundtrip();
        self.logBootElapsed("dialog-only bring-up");
    }

    fn run(self: *Client) !void {
        // #932 — 바깥 앱 열기를 이 Client 가 맡을 수 있게 훅을 건다 (`requestExternalOpen`).
        g_open_client = self;
        system_open.linux_deferred_open = &deferredOpenHook;
        // #205 — boot phase elapsed timer start. 사용자 *체감* 1-2 sec startup
        // latency 진단용. monotonic, ns_per_ms 단위로 log.
        self.boot_timer = .start(self.rt);

        // Linux 세션 식별 — 어느 로그가 어느 DE인지 구분 + tildaz 의 sway/Hyprland
        // 감지 진단용. server=display protocol(XDG_SESSION_TYPE), de=DE 이름
        // (XDG_CURRENT_DESKTOP). swaysock/hyprland 신호는 tildaz 가 실제 감지에 쓰는
        // env($SWAYSOCK / $HYPRLAND_INSTANCE_SIGNATURE) — *있을 때만* 덧붙인다(평소
        // 깔끔, 어긋날 때만 튄다: 예 de=KDE 인데 swaysock=set = stale SWAYSOCK 버그).
        log.appendLine("startup", "session: server={s} de={s}{s}{s}", .{
            self.rt.environ.getPosix("XDG_SESSION_TYPE") orelse "(unset)",
            self.rt.environ.getPosix("XDG_CURRENT_DESKTOP") orelse "(unset)",
            if (self.rt.environ.getPosix("SWAYSOCK") != null) " swaysock=set" else "",
            if (self.rt.environ.getPosix("HYPRLAND_INSTANCE_SIGNATURE") != null) " hyprland=set" else "",
        });

        // #203 Phase C — dialog backend host callback 등록. self pointer 가
        // final 위치 (Client.init 가 by value 반환이라 init 안에서는 등록 못 함).
        // run 진입 시점 = stable address. defer 해제로 deinit 안 dangling 회피.
        dialog_linux.registerCallbacks(.{
            .ctx = self,
            .show_info = Client.dialogShowInfoCb,
            .show_about = Client.dialogShowAboutCb,
            .show_confirm = Client.dialogShowConfirmCb,
            .show_notice_action = Client.dialogShowNoticeActionCb,
            .prompt_hotkey = Client.dialogPromptHotkeyCb,
            .is_open = Client.dialogIsOpenCb,
            .bring_to_front = Client.dialogBringToFrontCb,
        });
        defer dialog_linux.unregisterCallbacks();

        try self.connectAndBindGlobals();
        // #277 — roundtrip 이후여야 dmabuf 의 modifier event 가 다 도착해 있다.
        self.initGpuIfAvailable();
        self.logCapabilities();
        self.logBootElapsed("bind globals");
        // #382 — 측정 인스턴스는 KDE 전역 단축키를 등록하지 않는다. 등록 정체가 worker
        // index 파생이라 (`kglobalaccel.component` = `tildaz.instance0`, `action` =
        // `toggle-0`) 사용자 worker 와 **같은 이름**으로 claim 하고, 종료할 때
        // `Client.deinit` 의 `setInactive` 와 `cleanupLegacyIdentity` 가 그 등록을 실제로
        // 건드린다 — 측정 한 번에 사용자의 F1 이 죽을 수 있다.
        //
        // 정체를 바꾸는 것으로는 부족하다 (창 타이틀 · app_id 와 다른 점이다). 이름을
        // 달리해도 KDE 단축키 레지스트리에 측정용 항목이 남으므로 **등록 자체를 건너뛴다** —
        // 같은 파일의 sway `bindsym` · Shell extension 등록과 같은 형태다.
        // #496 1-c — **라벨 binding 만 여기서 등록한다.** 위치 표기는 그 자리가 내는
        // keysym 을 알아야 하는데 (KDE 는 자리를 못 받는다) keymap 이 아직 없다. 아래
        // `keyboard ready` roundtrip 뒤로 미루는데, 그 자리는 `hidden_at_start` 판단보다
        // **앞이라** 동작이 달라지지 않는다 — 미룬 등록이 늦어 `has_kde_hotkey` 가 false
        // 로 읽히면 숨은 채 시작해야 할 창이 뜬다.
        // #760 — Shift 와 기호 · 숫자를 함께 적은 hotkey 도 미룬다. KDE 는 Shift 를 글자에 접어
        // 보므로 그 키를 Shift 로 누른 글자를 알아야 등록할 수 있다 (`kdeKeymapRegistration`).
        if (!self.run_opts.isStressRun() and !self.kdeNeedsKeymap())
            self.tryConnectKGlobalAccel(self.config.hotkey.keysym, self.config.hotkey.modifiers, null);
        self.logBootElapsed("KGlobalAccel");
        // L13-γ — ARGB8888 광고 필수 (opacity_percent 적용을 위한 alpha
        // channel). 거의 모든 compositor 가 광고하므로 fallback 없이 fatal.
        if (!self.saw_argb8888) return error.WaylandShmArgb8888Missing;
        try self.createKeyboardIfAvailable();
        if (self.keyboard_id != 0) try self.roundtrip();
        self.logBootElapsed("keyboard ready");

        // #577 — **config 오류를 여기서 안내하고 멈춘다.** `Config.load` 는 문구를
        // 담아 두고 기본값으로 돌아온다 (`config.zig` 의 `recordConfigFatalMsg` 주석) —
        // 파싱 시점의 Linux 에는 dialog backend 가 없어서 그 자리에서 띄우면 안내가
        // stderr 로만 가고, 메뉴 · autostart 로 띄운 사용자는 **창도 다이얼로그도 없이**
        // 죽는 것만 본다. 그것이 이 이슈다.
        //
        // 자리가 여기인 이유는 아래 shell · 폰트 검증과 같다 (#282 C2) — Wayland
        // globals + keyboard 가 준비돼 overlay 를 그릴 수 있고, 첫 탭 PTY 는 아직
        // 안 띄웠다. 다만 그 둘보다 **앞이다**:
        //
        //   - config 를 못 읽은 실행은 기본값으로 도는 중이라, shell · 폰트 검증이
        //     보는 값이 사용자가 적은 값이 아니다. 그 상태의 안내를 먼저 내면 사용자는
        //     자기가 고치지도 않은 shell 을 의심한다.
        //   - 위치 표기 hotkey 의 KDE 등록 (`registerKdeKeymapHotkey`) 과 hotkey
        //     claim 판정 (`fatalIfHotkeyClaimFailed`) 보다 앞이다. 그 판정이 보는
        //     hotkey 도 기본값이라 "F1 을 못 잡았다" 가 사용자 설정과 무관해진다.
        //
        // **라벨 표기 hotkey 의 KGlobalAccel 등록은 이미 위에서 지나갔다** — 그쪽은
        // keymap 이 필요 없어 `createKeyboardIfAvailable` 앞에 있고, overlay 는 keyboard
        // 준비 뒤에만 그릴 수 있어 여기보다 앞으로 옮길 수 없다. 그래서 이 경로는 KDE
        // 단축키 등록을 남긴 채 종료한다 — `exit(1)` 이 `deinit` 의 `setInactive` 를
        // 건너뛰기 때문이다. 아래 shell · 폰트 검증도 같은 성질이라 새로 생긴 것은 아니다.
        //
        // 문구는 담을 때 이미 stderr + 로그에 남았다 (`publishFatalNotice`). 여기서
        // 다시 남기지 않는다 — 로그에 같은 문장이 두 번 찍히면 어느 것이 실제 표시
        // 시점인지 알 수 없다.
        if (config_mod.pendingFatalNotice()) |notice| {
            self.runFatalDialog(messages.config_error_title, notice);
            std.process.exit(1);
        }

        // #496 1-c — 위치 표기 hotkey 의 KDE 등록. keymap 이 방금 도착했다.
        if (!self.run_opts.isStressRun()) {
            self.registerKdeKeymapHotkey();
            self.writeCosmicPositionHotkey();
        }

        // #510 — **전역 hotkey 를 잡았는지 여기서 판정하고, 못 잡았으면 멈춘다.**
        //
        // 자리가 여기인 이유는 아래 shell · font 검증과 같다 — Wayland globals + keyboard
        // 가 준비돼 overlay 를 그릴 수 있고, 첫 탭 PTY 는 아직 안 띄웠다. 발견 시점
        // (KDE 는 위 1743 줄) 에 바로 안내하면 paint 전에 죽는다 (#282 F9).
        //
        // sway 등록을 여기서 **당겨서** 돌린다. 원래는 main loop 의 `drainSwayToggleRegister`
        // 가 맡는데 (`bindcode` 에 keymap 이 필요해 미뤘다 — #496 1-b), keymap 은 바로 위
        // `keyboard ready` 에서 이미 왔다. 당기면 sway 도 다른 데스크톱과 같은 시점에
        // 판정되고, **창이 뜨기 전에** 멈출 수 있다. main loop 의 drain 은 그대로 두어
        // keymap 이 늦는 환경 (seat 에 keyboard 가 아직 없음) 을 계속 받는다 — flag 로
        // 한 번만 도는 구조라 여기서 돌면 그쪽은 no-op 이다.
        if (!self.run_opts.isStressRun()) {
            self.drainSwayToggleRegister();
            self.checkCompositorHotkeyOwner();
            self.fatalIfHotkeyClaimFailed();
        }

        // #282 C2 — startup shell 검증. Windows / macOS host 는 Config.load 직후
        // `shell_validate.validateOrFatal` 로 잘못된 `config.shell` 을 안내 후 종료하지만
        // Linux 는 이 검증이 없어, 잘못된 shell 이 안내 없이 첫 탭 execve 127 → 마지막
        // 탭 종료로 이어져 무설명으로 꺼졌다. dialog overlay 는 Wayland 연결 + globals
        // + keyboard 준비 이후에만 그릴 수 있으므로(연결 전 fire-and-forget showFatal 은
        // paint 전에 죽는다, #282 F9), 준비가 끝난 여기서 검증하고 — auto_start_hidden 여부와
        // 무관하게, 첫 탭 PTY 를 띄우기 전에 — blocking overlay 로 안내한 뒤 종료한다.
        // 연결 자체가 실패한 환경은 이 지점에 도달하지 못하고 상위에서 stderr fallback.
        {
            if (shell_validate.validationMessage(self.rt, self.allocator, self.config.shell)) |message| {
                // 메시지를 stderr + log 에도 남긴다 — overlay 를 못 띄우는 환경(headless
                // 등)에서도 원인이 남게. 그 뒤 blocking overlay 로 화면 안내.
                log.userFacing("fatal", message.text);
                self.runFatalDialog(messages.config_error_title, message.text);
                message.deinit(self.allocator);
                std.process.exit(1);
            }
        }

        // #758 — 없는 폰트는 `linux_wayland.zig` 가 렌더러를 만들기 전에 이미 바꾸거나 뺐다
        // (`Config.resolveFonts`). 폰트를 하나도 못 쓰는 경우도 거기서 안내 (로그 · 표준 오류) 후
        // 끝낸다 — 그릴 글꼴이 없어 이 자리의 overlay 로는 보여 줄 수 없다.

        // L11-β — auto_start_hidden: 등록 완료된 hotkey 경로가 있는 경우에만
        // surface 생성 skip + `surface_hidden=true` set. 첫 hotkey 신호가
        // `handleActivatedToggle` → `createShellObjects`
        // → configure handler 의 `ensureSessionGrid` 자동 호출로 정상 show.
        // macOS · Windows 의 같은 자리 (`RunOptions.startHidden` 판정) 와 동등.
        //
        // hotkey backend 미가용 환경에서 auto_start_hidden=true 면
        // 사용자가 영영 볼 수 없는 trap — warning log + 즉시 show 로 fallback.
        // hotkey 전달 경로가 있을 때만 auto_start_hidden 존중 (없으면 사용자가 영영 못
        // 띄우는 trap → show-on-start fallback). 경로: KGlobalAccel(KDE Plasma)
        // 또는 sway/Hyprland/COSMIC 의 compositor keybind→`tildaz --toggle`
        // (sway_ipc 자동등록 / Hyprland·COSMIC 은 launcher 의 shortcut_sync 가
        // hyprctl bind / RON shortcut 으로 single_instance socket toggle 연결 —
        // compositorHotkeyEnv 주석 참조).
        // 첫 toggle 은 handleActivatedToggle 가 surface_id==0 분기로 createShellObjects.
        const has_compositor_hotkey = compositorHotkeyEnv(self.rt);
        const has_kde_hotkey = if (self.kglobalaccel_client) |client| client.registered() else false;
        // #382 — 측정 모드는 `auto_start_hidden` 를 무시하고 창을 표시한 채 시작한다. 숨겨져
        // 있으면 렌더가 일어나지 않아 측정이 무의미하기 때문이고, Windows
        // (`host/windows.zig` 의 `show window` 분기) · macOS (`host/macos.zig` 의
        // `showWindow`) 와 같은 정책이다. 여기 빠져 있으면 `compositorHotkeyEnv()` 가
        // 참인 환경 (sway `$SWAYSOCK` · Hyprland · COSMIC) 에서 측정 창이 숨은 채 떴고,
        // 측정 모드는 toggle listener 를 만들지 않으므로 (`runBaselineWindow` 의
        // `listener_fd = -1`) 띄울 경로조차 없다.
        // #801 — 시작 안내 (`drainConfigNotice`) 가 뜰 차례면 숨기지 않는다. 다이얼로그 뒤에는
        // 터미널이 보여야 한다. 안내를 닫은 뒤에도 그대로 둔다 (사용자 결정 — 다시 숨길 일이 아니다).
        // #900 — 숨김은 로그인 자동 실행 + `auto_start_hidden` 에만 걸린다 (`RunOptions.startHidden`
        // — 측정도 여기서 빠진다). 사람이 띄운 실행은 늘 보인다.
        const notice_pending = self.pending_config_notice != null or self.pending_config_repair;
        const start_hidden = self.run_opts.startHidden(self.config.auto_start_hidden);
        const hidden_at_start = start_hidden and
            !notice_pending and
            (has_kde_hotkey or has_compositor_hotkey);
        if (start_hidden and !hidden_at_start) {
            if (notice_pending) {
                log.logStartVisibility(.shown_for_notice);
            } else {
                log.appendLine("startup", "auto_start_hidden ignored — no hotkey path (KGlobalAccel/COSMIC/Hyprland/sway), showing on start", .{});
            }
        }
        if (hidden_at_start) {
            self.surface_hidden = true;
            log.logStartVisibility(.hidden);
            self.logBootElapsed("ready (auto_start_hidden, awaiting first hotkey)");
        } else {
            try self.showInitialWindow(.boot);
        }

        // #304 — listener만 먼저 열린 시점이 아니라 Wayland globals, 입력,
        // renderer/첫 tab 또는 hidden-start 경로까지 준비된 뒤 endpoint 상태를
        // 공개한다. listener 실패는 terminal 실행을 막지 않고 unavailable로 남긴다.
        //
        // #382 — 측정 인스턴스는 기록하지 않는다. Windows 실기에서 확인된 문제인데
        // (`host/windows.zig` 의 같은 지점 주석) `instances.recordEndpointState` 가
        // 공유 helper 라 세 host 에 똑같이 있었다. Linux 는 더 나쁘다 — 측정 모드는
        // toggle listener 를 만들지 않으므로 (`runBaselineWindow` 의 `listener_fd = -1`)
        // 여기서 worker 의 `ready` 를 **`unavailable` 로** 덮었다.
        if (!self.run_opts.isStressRun()) try instances.recordEndpointState(
            self.rt,
            self.allocator,
            instance_context.requireWorkerIndex(),
            if (self.toggle_listener_fd >= 0) .ready else .unavailable,
        );

        // #436 — 밀린 PTY 출력이 있으면 이 값이 0 이 되어 다음 회전을 기다리지 않는다.
        // 사양 A (§13) 의 Linux 쪽 구현이다. 이 루프는 회전마다 드레인을 **한 번** 하므로,
        // 회전을 무엇이 깨우느냐가 곧 duty 를 정한다. `pollAndDispatch` 가 기다리는 fd 는
        // Wayland 와 toggle IPC 뿐이고 **PTY 도착은 이 poll 을 깨우지 않으므로** (read
        // thread 가 ring 에 넣을 뿐), 폭포 중 실질적인 깨우기는 `wl_surface.frame`
        // callback 이었다 — 회전이 프레임에 묶여 프레임당 1.45 회로 고정됐고, 그래서
        // **duty 가 주사율에 반비례**했다 (같은 기기 실측: `cjk` 120 Hz 90.9 % ↔ 60 Hz 43.0 %,
        // 처리량도 0.44~0.50 배). 그건 §13 이 사양으로 금지한 종속이다.
        //
        // Windows 는 `messageLoop` 이 `if (f(userdata)) continue;` 로, macOS 는
        // `idleDrainObserver` 가 `CFRunLoopWakeUp` 으로 **같은 재진입**을 한다 (duty 91~96 %).
        // 여기서는 poll timeout 0 이 그 `continue` 에 해당한다.
        //
        // 밀린 것이 없으면 다음 timeout 은 `nextPollTimeoutMs` 가 정한다 (#770) — 할 일이
        // 없으면 무한히 자고, 시간에 걸린 일은 그 마감까지만 잔다. 첫 바퀴만 예전 값으로 돈다.
        var poll_timeout: i32 = frame_poll_ms;
        while (self.running) {
            self.pollAndDispatch(poll_timeout) catch |err| switch (err) {
                // #613 — compositor 가 먼저 끝났다 (로그아웃 · compositor 종료 · `swaymsg exit`).
                // 실행 중 연결이 끊긴 것은 *시작 실패* 가 아니라 따라 끝날 일이다. 예전엔 이 오류가
                // `host.run` 밖으로 나가 `showFatalRunError` 의 `TildaZ failed to start … WaylandConnectionClosed`
                // 가 stderr · 로그에 남아, 로그를 읽는 사용자가 기동 실패로 오해했다. SIGTERM (#458) 과 같은
                // 정상 종료 경로로 간다 — `deinit` 이 돌아 PTY 자식 정리 (#129). 그 뒤의 Wayland 요청은
                // 닫힌 소켓에 써서 EPIPE 로 실패하는데 `deinit` 은 송신 실패를 무시하고, `sendmsg` 에
                // `MSG_NOSIGNAL` 을 주어 SIGPIPE 로 죽지 않는다.
                error.WaylandConnectionClosed => {
                    log.appendLine("exit", "compositor closed the connection — shutting down", .{});
                    self.running = false;
                    break;
                },
                else => return err,
            };
            // #203 Phase C — dialog dismiss 가 pending 이면 *여기서* 실제 처리.
            // pointer button / dialog key / layer-surface closed handler 들은
            // dispatchBuffered 의 reentrant context 안이라 inner roundtrip 시
            // outer buffer state corrupt (사용자 시연 발견 — `BadMessage offset
            // input_len=0` 진단). deferred 로 reentrancy 해소.
            self.drainPendingDialogDismiss();
            self.drainDialogRepaint();
            // #241 — batch 전체 처리 후 판정: visible 상태에서 들어온 quit 요청
            // (layer-surface closed)이 이번 batch 의 output topology 변화(모니터
            // 연결/분리)와 함께 온 것이면 사용자 Alt+F4 가 아니라 output re-home →
            // quit 대신 재생성. batch 내 이벤트 순서 무관. layer-shell 전용(xdg 의
            // close 는 advisory — 이 경로로 안 옴).
            if (self.pending_quit_request and self.output_topology_pending and self.layer_surface_id != 0) {
                self.pending_quit_request = false;
                self.pending_output_recreate = true;
                log.appendLine("input", "quit request coincided with output topology change — recreate instead of quit (#241)", .{});
            }
            // #203 Phase C step 4 — Alt+F4 deferred quit. confirm 의 inner pump
            // 도 outer dispatchBuffered 밖에서 호출.
            self.drainQuitRequest();
            // #295 — batch 종료 후 surface 의 enter/leave 집합으로 basis 재선택.
            // drainOutputRecreate 보다 먼저 — mapped basis 전환은 여기서
            // pending_output_recreate 를 set 하고 아래 drain 이 같은 iteration 에 처리.
            self.drainSurfaceOutputs() catch |err| {
                log.appendLineVerbose("wayland", "drainSurfaceOutputs failed: {s}", .{@errorName(err)});
            };
            // #241 — visible 상태 output topology 변화로 closed 된 경우의 재생성도
            // outer dispatchBuffered 밖에서(swapMainSurfaceSeamless 가 configure pump).
            self.drainOutputRecreate();
            // #241 — output_topology_pending 은 batch-local. 위 판정/소비 후 매
            // iteration 끝에서 clear 해 다음의 *진짜* Alt+F4 가 오인되지 않게 한다.
            self.output_topology_pending = false;
            // #213 — Ctrl+Shift+I deferred About. createDialogSurface 의 inner
            // roundtrip 을 outer dispatchBuffered 밖에서 돌려 buffer corrupt 회피.
            self.drainAboutRequest();
            self.drainInfoRequest();
            self.drainConfigNotice();
            self.drainSwayToggleRegister();
            self.drainNewInstanceRequest();
            // L12-β — exit 한 탭들을 main thread 에서 close. read thread 의
            // `linuxTabExit` 가 pending_close_buf 에 ptr 쌓아둠. drain 이
            // 마지막 탭 닫음을 만나면 shell_exited 트리거.
            self.drainExitedTabs();
            // KGlobalAccel Pressed / NameOwnerChanged D-Bus signal dispatch.
            self.dispatchDbusMessages();
            // #760 — KDE 의 배열 전환은 위의 D-Bus dispatch 가 받아 둔다. **그 뒤에** 처리해야 받은
            // 그 바퀴에 다시 등록한다. 예전엔 dispatch 앞에 있어서, 받아 둔 전환이 다음에 루프를 깨우는
            // 일 (대개 다음 배열 전환) 까지 밀렸다 — 독일어로 바꾸면 아무 일 없다가 US 로 되돌릴 때
            // 독일어 글자로 등록됐다 (2026-10-18 KDE 실측). #770 이 루프를 일이 있을 때만 깨우게 한
            // 뒤로 드러났고 (추정), 위치 표기 hotkey 의 재등록 (#496 1-c) 도 같은 길이다.
            self.drainKdeLayoutChange();
            // #760 — auto_start_hidden 의 첫 show. 위의 토글 경로 (소켓 · D-Bus) 가 세운 표시를 이벤트 처리
            // 밖에서 처리한다.
            self.drainInitialShow();
            // L12-γ-5 — Wayland client-side key repeat timer 검사.
            try self.maybeRepeatKey();
            // #245 — drag-select auto-scroll tick (포인터가 grid 경계 밖에 머물면 연속).
            self.maybeAutoScrollSelection();
            if (self.shell_exited.load(.acquire)) {
                self.running = false;
                break;
            }
            // #458 — SIGTERM 을 받았으면 평소의 종료 경로로 빠진다. 그래야 `deinit` 이
            // 돌아 PTY 자식 정리 (#129) 가 실행된다. 시그널만으로는 `poll` 이 끝나지 않는다
            // (`posix.poll` 이 `EINTR` 에서 다시 기다린다) — 핸들러가 출력 eventfd 에 써서
            // 깨운다 (#770, `signal_exit.setWakeFd`).
            if (signal_exit.requested()) {
                log.appendLine("exit", "SIGTERM received — shutting down cleanly", .{});
                self.running = false;
                break;
            }
            // #887 — 출력 · blink 를 게이트에 넣는다 (`frame_gate.zig`, 세 host 공통).
            // #376 — blink 는 위상이 뒤집힌 그 tick 에만, 직전 프레임에 blink 셀이 실제로
            // 보였을 때만 연다. dialog inner pump 는 터미널이 가려진 상태라 넣지 않는다 —
            // 닫히면 이 루프가 다시 잡는다.
            _ = self.gate.tick(.{
                .had_output = if (self.session) |*session| session.drainOutputForRender() else false,
                .now_ms = self.rt.nowMs(),
                .saw_blink_cell = self.renderer.saw_blink_cell,
            });
            try self.maybeRedraw();
            // #193 — command menu 열림/닫힘 등 state 변화 후 mouse 안 움직여도 즉시
            // cursor 갱신. cached `last_cursor_shape` 비교라 no-op 자주.
            self.updateCursorShape() catch {};
            poll_timeout = self.nextPollTimeoutMs();
        }
    }

    /// #770 — 다음 `poll` 을 얼마나 기다릴지. 할 일이 없으면 **무한히** (`-1`) 잔다. 사건은 fd 가
    /// 깨운다 — Wayland · toggle 소켓 · 출력 eventfd (PTY 출력 · 탭 종료 · SIGTERM) · sway /
    /// Hyprland reload · D-Bus watch. 시간에 걸린 일 (제목 · 검색 debounce, blink, 자동 스크롤,
    /// 키 반복) 은 `frame_wake.idleWakeInNs` 가 마감을 준다.
    fn nextPollTimeoutMs(self: *Client) i32 {
        // 세션은 첫 표시 때 만들어진다 (`ensureSessionGrid`). `auto_start_hidden` 로 숨긴 채 시작하면 첫
        // hotkey 까지 세션이 없다 — 그동안 시간에 걸린 일이 없으니 무한히 잔다. 기다리는 것 (hotkey ·
        // keymap 도착 · D-Bus) 은 모두 fd 사건이다. 예전에는 이 구간도 16 ms 마다 깨어났다.
        const session: ?*session_core.SessionCore = if (self.session) |*s| s else null;
        // #436 — 예산에 걸려 끊겼으면 ring 이 안 비어 있다 (`pending_output`). 그러면 다음 poll 을
        // 기다리지 않고 즉시 회전해 계속 드레인한다. **스핀이 아니다** — 참이면 ring 에 실제로
        // 남아 있어 다음 드레인이 반드시 진행한다.
        const deadline = frame_wake.pollTimeoutMs(frame_wake.idleWakeInNs(.{
            .pending_output = if (session) |s| s.hasPendingOutput() else false,
            .session_wake_ns = if (session) |s| s.nextWakeInNs() else null,
            .now_ms = self.rt.nowMs(),
            .saw_blink_cell = self.renderer.saw_blink_cell,
            .autoscroll_next_ms = if (self.sel_autoscroll_dir != 0) self.sel_autoscroll_next_ms else null,
            .key_repeat_next_ms = if (self.key_repeat_keycode != 0 and self.key_repeat_rate_hz > 0) self.key_repeat_next_ms else null,
        }));

        // 사건이 깨울 수 없는 두 경우는 예전처럼 `frame_poll_ms` 마다 다시 본다.
        // - 지금 그릴 수 있는데 못 그렸다 — GPU 그리기가 실패해 software 로 내려간 직후다
        //   (`redraw` 의 `disableGpu`). 숨김 · configure 전 · frame callback 대기 · 버퍼 상한은
        //   Wayland 사건이 깨우지만, 이 경우는 깨울 사건이 없다.
        // - D-Bus 를 watch 로 잇지 못했다 — KDE hotkey 가 오는 길이 매 바퀴 긁는 것뿐이다.
        const must_poll = (self.gate.open and !self.surface_hidden and self.configured and !self.awaiting_frame) or
            (self.dbus_session != null and !self.dbus_watches_installed);
        if (must_poll and (deadline < 0 or deadline > frame_poll_ms)) return frame_poll_ms;
        return deadline;
    }

    fn getRegistry(self: *Client) !void {
        try self.sendNewId(display_id, 1, registry_id);
    }

    fn bindGlobals(self: *Client) !void {
        self.compositor_id = self.allocId();
        try self.bind(self.caps.compositor.name, "wl_compositor", @min(self.caps.compositor.version, 4), self.compositor_id);
        self.shm_id = self.allocId();
        try self.bind(self.caps.shm.name, "wl_shm", 1, self.shm_id);
        self.wm_base_id = self.allocId();
        // #932 — KWin 의 일반 창 세션만 4 판으로 bind 한다. `configure_bounds` (since 4) 로 배치
        // 영역의 크기를 받으려는 것이다. 2~4 판이 더하는 것 중 우리에게 오는 이벤트는 그것 하나다
        // (나머지는 popup 과 configure 의 states 값이고, 우리는 popup 을 안 쓰고 states 를 안 읽는다).
        // 다른 데스크톱은 1 판 그대로다.
        const placed_capable = self.caps.plasma_shell.version >= org_kde_plasma_shell_min_version and kwinCompositor(self.rt);
        const wm_base_version: u32 = if (placed_capable) @min(self.caps.xdg_wm_base.version, 4) else 1;
        try self.bind(self.caps.xdg_wm_base.name, "xdg_wm_base", wm_base_version, self.wm_base_id);
        // #277 — GPU (dma-buf) 경로. **v4 가 있으면 v4 로 bind 하고 feedback 을 쓴다.**
        // v4 부터 `format` / `modifier` event 는 deprecated 이고 compositor 가 보내지
        // *않으므로* (프로토콜 명시), v4 로 bind 하면 feedback 이 유일한 정보원이다.
        // 그 대신 tranche 가 **선호 내림차순**으로 오고 scanout 힌트가 붙는다 —
        // v3 의 평면 목록에는 순서 정의가 없어서 우리가 임의로 골라야 했다.
        if (self.caps.linux_dmabuf.name != 0) {
            const bind_version = @min(self.caps.linux_dmabuf.version, 4);
            self.linux_dmabuf_id = self.allocId();
            try self.bind(
                self.caps.linux_dmabuf.name,
                "zwp_linux_dmabuf_v1",
                bind_version,
                self.linux_dmabuf_id,
            );
            if (bind_version >= 4) {
                // zwp_linux_dmabuf_v1.get_default_feedback (opcode 2, since v4).
                self.dmabuf_feedback_id = self.allocId();
                try self.sendNewId(self.linux_dmabuf_id, 2, self.dmabuf_feedback_id);
            }
        }
        if (self.caps.seat.name != 0) {
            self.seat_id = self.allocId();
            // #562 — v10 이 필요하다. `wl_keyboard.key_state.repeated` (값 2) 가 v10 부터라,
            // 그 아래로 bind 하면 compositor 가 반복을 알려 줄 수 없어 **Linux 의 반복 보고는
            // 전부 우리 자체 타이머**가 만든다. 그런데 fcitx5 처럼 자동반복을 낱개
            // press/release 쌍으로 재생하는 IME 가 떠 있으면 그 release 가 매번 타이머를
            // disarm 해서 (`handleKeyboardKey` 의 disarm) 타이머가 영영 못 뛴다. 한국어
            // 사용자는 fcitx5 를 상시 띄우므로 실사용에서 만나는 조합이다.
            //
            // **이중 반복은 규격이 배제한다.** `wl_keyboard.key` 서술이 *"compositors may
            // send key events with the repeated key state **when a repeat_info event with a
            // rate argument of 0 has been received**"* 로, `rate = 0` 을 전제 조건으로
            // 못박는다. 그래서 두 경우뿐이고 우리는 둘 다 이미 갖고 있다 —
            // `rate = 0` 이면 `maybeRepeatKey` 의 `if (self.key_repeat_rate_hz <= 0) return`
            // 이 물러나고, `rate > 0` 이면 compositor 가 `repeated` 를 보낼 수 없어 타이머가
            // 지금처럼 반복한다.
            //
            // **올려도 새로 오는 이벤트는 pointer 둘뿐이다** — v8 `axis_value120` ·
            // v9 `axis_relative_direction`. 둘 다 `handlePointerEvent` 의 `else => {}` 가
            // 무시한다. v10 은 새 이벤트가 아니라 기존 `key` 이벤트의 새 `state` 값이다.
            //
            // v10 을 내주지 않는 compositor 는 `@min` 이 예전 동작을 그대로 유지한다.
            const seat_version = @min(self.caps.seat.version, 10);
            self.seat_version = seat_version;
            try self.bind(self.caps.seat.name, "wl_seat", seat_version, self.seat_id);
            // 데스크톱마다 내주는 버전이 갈리므로 판정 근거를 남긴다. `bound=10` 이면
            // compositor 가 반복을 맡을 수 있고 (그때 `repeat rate=0` 이 뒤따른다),
            // 그보다 낮으면 우리 타이머가 반복을 만든다.
            log.appendLineVerbose("wayland", "wl_seat bound version={} (advertised {}) (#562)", .{ seat_version, self.caps.seat.version });
        }
        if (self.caps.data_device_manager.name != 0) {
            self.clipboard.manager_id = self.allocId();
            try self.bind(
                self.caps.data_device_manager.name,
                "wl_data_device_manager",
                @min(self.caps.data_device_manager.version, 3),
                self.clipboard.manager_id,
            );
        }
        // #657 — 내주지 않는 compositor 면 `primary.manager_id` 가 0 으로 남아 PRIMARY 쓰기 ·
        // 읽기가 조용히 건너뛰어진다 (CLIPBOARD 와 같은 graceful degrade).
        if (self.caps.primary_selection_manager.name != 0) {
            self.primary.manager_id = self.allocId();
            try self.bind(
                self.caps.primary_selection_manager.name,
                "zwp_primary_selection_device_manager_v1",
                1,
                self.primary.manager_id,
            );
        }
        // L8-α — `zwlr_layer_shell_v1` bind. advertise 안 됐으면 (GNOME 등)
        // skip — `createShellObjects` 가 xdg-shell fallback 경로로 분기.
        if (self.caps.layer_shell.name != 0) {
            self.layer_shell_id = self.allocId();
            // #205 — version 2 이상이 필요 (set_layer since v2, #205 kitty
            // workaround 의 핵심). spec 의 latest = 4. 최대 4 까지 bind.
            // version 1 만 advertise 하는 compositor 면 set_layer 미사용 path
            // 로 fallback 필요 — 아래 send 사이트의 version check.
            try self.bind(
                self.caps.layer_shell.name,
                "zwlr_layer_shell_v1",
                @min(self.caps.layer_shell.version, 4),
                self.layer_shell_id,
            );
        }
        // #932 — KWin 의 plasma-shell. 본 창을 일반 창으로 놓을 때만 쓴다 (`prefersPlacedToplevel`).
        if (self.caps.plasma_shell.version >= org_kde_plasma_shell_min_version and kwinCompositor(self.rt)) {
            self.plasma_shell_id = self.allocId();
            try self.bind(
                self.caps.plasma_shell.name,
                "org_kde_plasma_shell",
                @min(self.caps.plasma_shell.version, 8),
                self.plasma_shell_id,
            );
        }
        // L8-β / #295 — wl_output bind. mode event 에서 screen_width /
        // screen_height 받아 layer-shell anchor / size / margin 계산에 사용.
        // #295: advertise 된 *모든* wl_output 을 bind (registry dump 중
        // handleRegistryGlobal 이 `outputs` slot 에 기록). 첫 bind output 이
        // enter 이전의 기본 기준. v≤2 로 bind — release destructor 가 v3 부터라
        // 제거된 output 의 proxy id 는 그냥 버린다 (#241 주석 참고).
        for (&self.outputs) |*slot| {
            if (slot.global_name == 0 or slot.object_id != 0) continue;
            slot.object_id = self.allocId();
            try self.bind(slot.global_name, "wl_output", @min(slot.version, 2), slot.object_id);
            if (self.output_id == 0) self.output_id = slot.object_id;
        }
        self.globals_bound = true;
        // #932 — 모니터의 논리 자리 · 크기 · 이름. plasma-shell 을 쓰는 세션에서만 받는다.
        if (self.plasma_shell_id != 0 and self.caps.xdg_output_manager.name != 0) {
            self.xdg_output_manager_id = self.allocId();
            try self.bind(
                self.caps.xdg_output_manager.name,
                "zxdg_output_manager_v1",
                @min(self.caps.xdg_output_manager.version, 3),
                self.xdg_output_manager_id,
            );
            for (&self.outputs) |*slot| try self.attachXdgOutput(slot);
        }
        // #929 — COSMIC 워크스페이스의 타일링 상태. `wl_output` 을 bind 한 뒤에 둔다 — 그룹의
        // `output_enter` 가 우리 output 객체 id 로 온다. 측정 창 (`-e`) 은 물러나지 않으니 받지 않는다.
        if (self.caps.ext_workspace_manager.name != 0 and
            self.caps.cosmic_workspace_manager.version >= cosmic_workspace.cosmic_manager_min_version and
            !self.run_opts.isStressRun())
        {
            self.workspaces.manager_id = self.allocId();
            try self.bind(self.caps.ext_workspace_manager.name, "ext_workspace_manager_v1", 1, self.workspaces.manager_id);
            self.workspaces.cosmic_manager_id = self.allocId();
            try self.bind(
                self.caps.cosmic_workspace_manager.name,
                "zcosmic_workspace_manager_v2",
                cosmic_workspace.cosmic_manager_min_version,
                self.workspaces.cosmic_manager_id,
            );
        }
        // fractional scaling — wp_viewporter + wp_fractional_scale_manager_v1.
        // 둘 다 advertise 된 환경 (KDE Plasma 6) 에서만 fractional scale 정확.
        // 한 쪽만 있어도 effective 0 (둘 다 묶여야 의미) — 그래도 bind 시도.
        if (self.caps.viewporter.name != 0) {
            self.viewporter_id = self.allocId();
            try self.bind(
                self.caps.viewporter.name,
                "wp_viewporter",
                @min(self.caps.viewporter.version, 1),
                self.viewporter_id,
            );
        }
        if (self.caps.fractional_scale_manager.name != 0) {
            self.fractional_scale_manager_id = self.allocId();
            try self.bind(
                self.caps.fractional_scale_manager.name,
                "wp_fractional_scale_manager_v1",
                @min(self.caps.fractional_scale_manager.version, 1),
                self.fractional_scale_manager_id,
            );
        }
        // #193 — wp_cursor_shape_manager_v1 bind. advertise 안 됐으면 (older
        // compositor) cursor 변경 비활성 (compositor default arrow 유지).
        if (self.caps.cursor_shape_manager.name != 0) {
            self.cursor_shape_manager_id = self.allocId();
            try self.bind(
                self.caps.cursor_shape_manager.name,
                "wp_cursor_shape_manager_v1",
                @min(self.caps.cursor_shape_manager.version, 1),
                self.cursor_shape_manager_id,
            );
        }
        // #203 Phase C — xdg_activation_v1. focus return 용. compositor 가
        // advertise 한 경우만. KWin / Mutter / wlroots 모두 지원.
        if (self.caps.xdg_activation.name != 0) {
            self.xdg_activation_id = self.allocId();
            try self.bind(
                self.caps.xdg_activation.name,
                "xdg_activation_v1",
                @min(self.caps.xdg_activation.version, 1),
                self.xdg_activation_id,
            );
        }
        if (self.caps.keyboard_shortcuts_inhibit.name != 0) {
            self.keyboard_shortcuts_inhibit_manager_id = self.allocId();
            try self.bind(
                self.caps.keyboard_shortcuts_inhibit.name,
                "zwp_keyboard_shortcuts_inhibit_manager_v1",
                @min(self.caps.keyboard_shortcuts_inhibit.version, 1),
                self.keyboard_shortcuts_inhibit_manager_id,
            );
        }
        // L10-α — `zwp_text_input_manager_v3` bind + 그 자리에서 바로
        // `get_text_input(seat)` 호출해 text_input object 생성. enable / disable
        // 은 keyboard focus enter / leave 이벤트에서 트리거.
        if (self.caps.text_input_v3.name != 0 and self.seat_id != 0) {
            self.text_input_manager_id = self.allocId();
            try self.bind(
                self.caps.text_input_v3.name,
                "zwp_text_input_manager_v3",
                @min(self.caps.text_input_v3.version, 1),
                self.text_input_manager_id,
            );
            self.text_input_id = self.allocId();
            try self.sendArgs(
                self.text_input_manager_id,
                text_input_manager_request_get_text_input,
                &.{ self.text_input_id, self.seat_id },
            );
        }
        // #197 — 개별 protocol object id 는 wire-level detail 이라 verbose.
        // production 용 capabilities 요약은 boot 시 logCapabilities() 가 담당.
        log.appendLineVerbose("wayland", "bound globals compositor_id={} shm_id={} wm_base_id={} seat_id={} data_device_manager_id={} primary_selection_manager_id={} text_input_manager_id={} text_input_id={} layer_shell_id={} output_id={}", .{
            self.compositor_id,
            self.shm_id,
            self.wm_base_id,
            self.seat_id,
            self.clipboard.manager_id,
            self.primary.manager_id,
            self.text_input_manager_id,
            self.text_input_id,
            self.layer_shell_id,
            self.output_id,
        });
        // [#506](https://github.com/ensky0/tildaz/issues/506) — `-size` 는 layer-shell 로
        // 창 크기를 정한다 (`computeLayerLayout` → `sendLayerSurfaceLayout`). 그 protocol
        // 을 내주지 않는 데스크톱 (GNOME · Cinnamon 의 xdg-shell 경로) 에서는 창 크기를
        // compositor 가 정하고 우리는 요청 격자만 고정하므로, **창과 격자가 어긋난 채로
        // 돌아가고 그 사실이 겉으로 드러나지 않는다** — 측정값이 조용히 틀린다.
        //
        // 여기서 거부하는 이유는 시점이다. surface 도 renderer 의 첫 탭도 PTY 도 아직
        // 없어서 되돌릴 것이 없고, `layer_shell_id` 는 이 함수가 끝나면 확정이다.
        if (self.run_opts.grid != null and self.layer_shell_id == 0) {
            log.userFacing("startup", messages.size_needs_layer_shell_msg);
            std.process.exit(2);
        }
    }

    fn createKeyboardIfAvailable(self: *Client) !void {
        if (self.seat_id == 0 or self.keyboard_id != 0) return;
        if ((self.seat_capabilities & wl_seat_capability_keyboard) == 0) {
            log.appendLine("wayland", "wl_seat has no keyboard capability", .{});
            return;
        }

        self.keyboard_id = self.allocId();
        try self.sendNewId(self.seat_id, wl_seat_request_get_keyboard, self.keyboard_id);
        // #347 — 성공도 남긴다. 예전엔 무음이라 "언제 살아났는지" 를 사후에 알 수 없었다.
        log.appendLine("wayland", "wl_keyboard id={d} created (seat capabilities {d})", .{ self.keyboard_id, self.seat_capabilities });
    }

    fn createPointerIfAvailable(self: *Client) !void {
        if (self.seat_id == 0 or self.pointer_id != 0) return;
        if ((self.seat_capabilities & wl_seat_capability_pointer) == 0) {
            log.appendLine("wayland", "wl_seat has no pointer capability", .{});
            return;
        }

        self.pointer_id = self.allocId();
        try self.sendNewId(self.seat_id, wl_seat_request_get_pointer, self.pointer_id);
        log.appendLine("wayland", "wl_pointer id={d} created (seat capabilities {d})", .{ self.pointer_id, self.seat_capabilities });

        // #193 — cursor_shape_device 가 wl_pointer 와 1:1 매칭. manager advertise
        // 된 경우만. set_shape 는 last_serial (enter event) 필요해 이 시점엔 송신
        // X — handlePointerEnter / handlePointerMotion 가 시점에 따라 호출.
        if (self.cursor_shape_manager_id != 0 and self.cursor_shape_device_id == 0) {
            self.cursor_shape_device_id = self.allocId();
            try self.sendArgs(
                self.cursor_shape_manager_id,
                wp_cursor_shape_manager_v1_request_get_pointer,
                &.{ self.cursor_shape_device_id, self.pointer_id },
            );
        }
    }

    /// #193 — pointer 위치 기반 cursor 결정 + set_shape 송신 (변경 시만).
    /// SPEC.md §3.1 — cell 영역 → text (I-beam), 그 외 → default arrow.
    fn updateCursorShape(self: *Client) !void {
        if (self.cursor_shape_device_id == 0) return; // protocol 미advertise
        if (self.last_pointer_enter_serial == 0) return; // enter event 아직
        const shape = cursorShapeForSurface(
            self.last_pointer_enter_surface_id,
            self.surface_id,
            self.pointerRegion(),
        );
        if (shape == self.last_cursor_shape) return; // 캐시 hit — spam 회피
        // spec: serial = pointer enter event serial (latest 권장). keyboard /
        // button serial 보내면 compositor reject + cursor 안 바뀜 (시연 회귀).
        try self.sendArgs(
            self.cursor_shape_device_id,
            wp_cursor_shape_device_v1_request_set_shape,
            &.{ self.last_pointer_enter_serial, shape },
        );
        self.last_cursor_shape = shape;
    }

    /// #329 정책 변경 (2026-07-22) — MAX_TABS 도달 시 `+` 는 자리 유지 +
    /// 비활성 (색 / hover 없음 / click noop). 단축키 경로 dialog 는 그대로.
    fn tabPlusEnabled(self: *const Client) bool {
        const session = if (self.session) |*s| s else return true;
        return session.count() < session_core.MAX_TABS;
    }

    /// #268 2b — 탭바 컨트롤 버튼 hover 갱신. 버튼 (`<` `>` `×` `+`) 위에서만
    /// hover, 탭 본체 / 탭바 밖은 .none. 변경 시에만 재렌더.
    fn updateTabHover(self: *Client) void {
        if (self.command_menu_open) {
            const hover = self.commandMenuHit(self.pointer_x_px, self.pointer_y_px);
            if (hover != self.command_menu_hover or self.tab_hover != .none) {
                self.command_menu_hover = hover;
                // #329 — pointer 가 항목 위로 오면 keyboard focus 도 동기화 (표준
                // 메뉴 동작). 안 하면 마우스로 건너뛴 뒤 ↑↓ 가 옛 위치에서 출발.
                if (hover) |h| self.command_menu_focus = h;
                self.tab_hover = .none;
                self.gate.request();
            }
            return;
        }
        self.command_menu_hover = null;
        const new_hover: tab_layout.Area = blk: {
            const session = if (self.session) |*s2| s2 else break :blk .none;
            const x = self.pointer_x_px;
            const y = self.pointer_y_px;
            if (session.count() == 1) break :blk self.singleControlHit(x, y);
            const tab_bar_h = self.effectiveTabBarHeightPx();
            if (x < 0 or y < 0 or y >= tab_bar_h) break :blk .none;
            const layout_inputs = tab_layout.Inputs{
                .viewport_w = @floatFromInt(self.window_width),
                .tab_count = @intCast(session.count()),
                .tab_w = @floatFromInt(self.renderer.tabWidthPx()),
                .arrow_w = @floatFromInt(self.renderer.tabArrowWPx()),
                .plus_w = @floatFromInt(self.renderer.tabPlusWPx()),
                .plus_enabled = self.tabPlusEnabled(),
                .close_w = @floatFromInt(self.renderer.tabCloseWPx()),
                .more_w = @floatFromInt(self.renderer.tabMoreWPx()),
                .scroll_x = self.tab_scroll_x,
            };
            const layout = tab_layout.compute(layout_inputs);
            break :blk switch (tab_layout.hitArea(
                @floatFromInt(x),
                @floatFromInt(y),
                @floatFromInt(tab_bar_h),
                layout,
            )) {
                // #329 — 비활성 `+` 는 hover 강조도 없음.
                .plus => if (layout.plus_enabled) tab_layout.Area.plus else .none,
                .left_arrow, .right_arrow, .close, .more => |a| a,
                .tab_area, .none => .none,
            };
        };
        if (new_hover != self.tab_hover) {
            self.tab_hover = new_hover;
            self.gate.request();
        }
    }

    fn singleControlHit(self: *const Client, x: i32, y: i32) tab_layout.Area {
        const session = if (self.session) |*s| s else return .none;
        if (session.count() != 1 or x < 0 or y < 0) return .none;
        const layout = tab_layout.compute(.{
            .viewport_w = @floatFromInt(self.window_width),
            .tab_count = 1,
            .tab_w = @floatFromInt(self.renderer.tabWidthPx()),
            .arrow_w = @floatFromInt(self.renderer.tabArrowWPx()),
            .plus_w = @floatFromInt(self.renderer.tabPlusWPx()),
            .plus_enabled = self.tabPlusEnabled(),
            .close_w = @floatFromInt(self.renderer.tabCloseWPx()),
            .more_w = @floatFromInt(self.renderer.tabMoreWPx()),
            .scroll_x = 0,
        });
        return switch (tab_layout.hitArea(
            @floatFromInt(x),
            @floatFromInt(y),
            @floatFromInt(self.renderer.chromeHeightPx()),
            layout,
        )) {
            .plus, .close, .more => |a| a,
            else => .none,
        };
    }

    /// 현재 pointer 위치 (physical px) 가 cell 영역인지. 좌표가 음수 (pointer
    /// 영역 밖) 면 false.
    fn pointerInCellArea(self: *const Client) bool {
        const x = self.pointer_x_px;
        const y = self.pointer_y_px;
        if (x < 0 or y < 0) return false;
        if (self.singleControlHit(x, y) != .none) return false;
        if (self.command_menu_open) {
            const scale = self.renderer.scale;
            const menu = self.commandMenuView().rect;
            const px = @as(f32, @floatFromInt(x)) / scale;
            const py = @as(f32, @floatFromInt(y)) / scale;
            if (px >= menu.x and px < menu.x + menu.w and py >= menu.y and py < menu.y + menu.h) return false;
        }
        // #483 4b — 포인터 아래 pane 의 셀 영역 (padding · scrollbar 자리 안쪽) 인가. 분할선 · 탭바 ·
        // 영역 밖은 pane 이 없어 false. pane 하나면 이전의 창 기준 판정과 같다.
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        const lay = self.activeLayout(&buf);
        const id = pane_layout.paneAt(lay, x, y) orelse return false;
        const pr = pane_layout.find(lay, id) orelse return false;
        const m = self.paneMetrics();
        if (x < pr.grid_x or y < pr.grid_y) return false; // 좌측 / 상단 padding
        if (y >= pr.rect.y + pr.rect.h - m.pad) return false; // 하단 padding
        if (x >= pr.rect.x + pr.rect.w - m.pad - m.scrollbar_w) return false; // 우측 padding · 스크롤바
        return true;
    }

    /// seat 와 manager 가 모두 있으면 채널마다 device 객체를 만든다. copy / paste 의 선결
    /// 조건이다. 없으면 그 채널의 copy / paste 는 불가하지만 terminal 자체는 정상 — graceful
    /// degrade. #657 — PRIMARY 채널도 같은 자리에서 만든다.
    fn createSelectionDevicesIfAvailable(self: *Client) !void {
        if (self.seat_id == 0) return;
        for ([_]*SelectionChannel{ &self.clipboard, &self.primary }) |ch| {
            if (ch.device_id != 0 or ch.manager_id == 0) continue;
            ch.device_id = self.allocId();
            try self.sendArgs(ch.manager_id, ch.proto.get_device, &.{ ch.device_id, self.seat_id });
        }
    }

    fn createShellObjects(self: *Client) !void {
        self.restoreStashedBuffers();
        self.surface_id = self.allocId();
        try self.sendNewId(self.compositor_id, 0, self.surface_id);
        // `set_opaque_region` 으로 surface 가 alpha 블렌딩 없이 직접 composite
        // 되도록. opacity_alpha==255 (= 100%) 일 때만. compositor 는 ARGB8888
        // buffer 라도 모든 픽셀이 opaque 임을 알면 background 합성 단계를
        // 생략 → fractional scale 환경 (KDE 170%) 에서 타이핑마다 flicker
        // (배경 비침) 추적, sub-pixel 스케일링 + alpha blending 의 race 가
        // 후보. region 의 좌표는 surface-local — 큰 rectangle 로 보내면 KWin
        // 이 surface 영역으로 clip. region object 는 set 직후 destroy 가능
        // (surface state 로 copy 된다 — spec).
        if (self.renderer.opacity_alpha == 255) {
            const region_id = self.allocId();
            // wl_compositor.create_region (opcode 1).
            try self.sendNewId(self.compositor_id, 1, region_id);
            // wl_region.add (opcode 1) — (x, y, w, h). 65535 = 모든 실용적 화면 cover.
            try self.sendArgs(region_id, 1, &.{ 0, 0, 65535, 65535 });
            // wl_surface.set_opaque_region (opcode 4).
            try self.sendArgs(self.surface_id, 4, &.{region_id});
            // wl_region.destroy (opcode 0) — pending state 는 surface 가 보유.
            try self.sendNoArgs(region_id, 0);
        }
        // fractional scaling — surface 생성 직후 viewport + fractional_scale 객체
        // 생성. compositor 가 두 protocol 다 advertise 한 경우만. preferred_scale
        // event 는 이후 비동기 — `createLayerSurface` 의 첫 commit 전후로 도착.
        if (self.viewporter_id != 0) {
            self.viewport_id = self.allocId();
            try self.sendArgs(
                self.viewporter_id,
                wp_viewporter_request_get_viewport,
                &.{ self.viewport_id, self.surface_id },
            );
        }
        if (self.fractional_scale_manager_id != 0) {
            self.fractional_scale_id = self.allocId();
            try self.sendArgs(
                self.fractional_scale_manager_id,
                wp_fractional_scale_manager_v1_request_get_fractional_scale,
                &.{ self.fractional_scale_id, self.surface_id },
            );
            // preferred_scale event 를 *첫 sendLayerSurfaceLayout 이전에* 받기 위한
            // roundtrip. 안 그러면 default scale=120 으로 logical 계산해 KWin 에 잘못된
            // 첫 layout 송신 (예: 1.7x 환경에서 margin_left=1920 logical = screen 절반
            // 보다 큼). KWin 이 그걸 받아 logical_w=339 같은 비정상 첫 configure 응답
            // → preferred_scale event 받은 후 우리가 재송신해 정정되지만, 그 사이 인접
            // xdg-shell window 의 Quick Tile work area 가 잘못된 첫 configure 기준으로
            // 잡혀 ~10-20 physical pixel 갭 발생 가능 (3차 시연 cycle 발견).
            // fractional_scale advertise 안 한 환경 (mutter / wlroots) 에선 이 branch
            // skip — `preferred_scale` 가 default 120 그대로 유효 (no-op 변환).
            try self.roundtrip();
        }
        // #932 — KWin 에서는 될 때마다 일반 창으로 놓는다. 안 되면 예전처럼 layer-shell 이다.
        if (self.placedToplevelArea()) |area| {
            try self.createXdgToplevel(area);
        } else if (self.layer_shell_id != 0) {
            try self.createLayerSurface();
        } else {
            try self.createXdgToplevel(null);
        }
    }

    /// #932 — 이 세션에서 본 창을 일반 창으로 놓으려 하는가 (영역 조회를 뺀 조건).
    ///
    /// layer-shell 창은 층이 따로라, 물러나면 클릭한 창 하나가 아니라 **모든 일반 창의 뒤**로 간다
    /// (`layerFollowsFocus` 주석). 일반 창은 KWin 이 다른 창들과 한 줄로 세운다. 그래서 물러나는
    /// 조건 (#929) 이 맞는 세션에서만 이 경로를 쓴다 — 늘 위에 있어야 하는 경우는 layer-shell 의 일이다.
    ///
    ///   - `always_on_top` · 측정 창 (`-e` · `-size`) — 늘 위에 있다.
    ///   - 마우스를 따라 포커스가 움직이는 설정 — 포커스가 창 순서를 뜻하지 않는다 (`focus_policy`).
    ///   - D-Bus 연결이 없다 — 창을 놓을 영역을 물을 수 없다 (`plasma_placement`).
    fn prefersPlacedToplevel(self: *const Client) bool {
        return self.plasma_shell_id != 0 and
            self.dbus_session != null and
            !self.config.always_on_top and
            !self.run_opts.isStressRun() and
            self.run_opts.grid == null and
            focus_policy.yieldsOnFocusLoss(self.rt, self.allocator, .kde);
    }

    /// #932 — 이번에 만들 본 창을 일반 창으로 놓을 수 있으면 그 기준 영역 (패널을 뺀 화면) 을 준다.
    /// `null` 이면 layer-shell 로 만든다. **표면을 만들 때마다 다시 본다** — 영역은 그때의 모니터 ·
    /// 패널을 따르고, plasmashell 이 답하지 않는 순간 (시작 직후 등) 은 그 한 번만 layer-shell 이다.
    fn placedToplevelArea(self: *Client) ?plasma_placement.Rect {
        if (!self.prefersPlacedToplevel()) return null;
        const found = plasma_placement.queryWorkArea(&self.dbus_session.?, &self.placed_output_name_buf) orelse {
            log.appendLine("placement", "work area unavailable — falling back to layer-shell for this window (#932)", .{});
            return null;
        };
        self.placed_output_name_len = found.output.len;
        const area = found.rect;
        const rect = self.placedRectIn(area);
        if (rect.w <= 0 or rect.h <= 0) return null;
        return area;
    }

    /// #932 — `area` 안에서 본 창이 놓일 사각형 (전역 논리 좌표). 여백은 layer-shell 경로와 같은
    /// 계산이다 (`layoutIn`) — 두 경로가 같은 자리에 뜬다. 전체화면은 영역 전부다: avoid 는 그대로
    /// 쓰고, cover 는 KWin 이 configure 로 화면 크기를 줄 때까지의 값이다.
    fn placedRectIn(self: *const Client, area: plasma_placement.Rect) plasma_placement.Rect {
        if (self.fullscreen_mode != .none) return area;
        const l = self.layoutIn(area.w, area.h);
        return plasma_placement.rectInside(area, l.margin_top, l.margin_right, l.margin_bottom, l.margin_left);
    }

    /// #932 — bind 한 모니터에 `zxdg_output_v1` 을 붙인다. 자리 · 크기 · 이름이 이벤트로 온다.
    fn attachXdgOutput(self: *Client, slot: *OutputSlot) !void {
        if (self.xdg_output_manager_id == 0 or slot.object_id == 0 or slot.xdg_output_id != 0) return;
        slot.xdg_output_id = self.allocId();
        try self.sendArgs(
            self.xdg_output_manager_id,
            zxdg_output_manager_v1_request_get_xdg_output,
            &.{ slot.xdg_output_id, slot.object_id },
        );
    }

    fn handleXdgOutputEvent(slot: *OutputSlot, opcode: u16, payload: []const u8) void {
        switch (opcode) {
            zxdg_output_v1_event_logical_position => if (payload.len >= 8) {
                slot.logical_x = readI32(payload[0..4]);
                slot.logical_y = readI32(payload[4..8]);
            },
            zxdg_output_v1_event_logical_size => if (payload.len >= 8) {
                slot.logical_w = readI32(payload[0..4]);
                slot.logical_h = readI32(payload[4..8]);
            },
            zxdg_output_v1_event_name => {
                var p = Parser{ .buf = payload };
                const text = p.readString() catch return;
                if (text.len > slot.name_buf.len) return;
                @memcpy(slot.name_buf[0..text.len], text);
                slot.name_len = @intCast(text.len);
            },
            else => {},
        }
    }

    /// #932 — 이름이 `output_name` 인 모니터의 전역 논리 사각형. 이름을 못 받은 세션
    /// (`zxdg_output_v1` 1 판) 은 모니터가 하나일 때만 그 모니터로 본다.
    fn outputLogicalRect(self: *const Client, output_name: []const u8) ?plasma_placement.Rect {
        var only: ?*const OutputSlot = null;
        var known: usize = 0;
        for (&self.outputs) |*slot| {
            if (slot.xdg_output_id == 0 or slot.logical_w <= 0 or slot.logical_h <= 0) continue;
            known += 1;
            only = slot;
            if (slot.name_len != 0 and std.mem.eql(u8, slot.name(), output_name))
                return .{ .x = slot.logical_x, .y = slot.logical_y, .w = slot.logical_w, .h = slot.logical_h };
        }
        const slot = only orelse return null;
        if (known != 1 or slot.name_len != 0) return null;
        return .{ .x = slot.logical_x, .y = slot.logical_y, .w = slot.logical_w, .h = slot.logical_h };
    }

    /// #932 — KWin 이 알려 준 배치 영역의 크기 (`configure_bounds`) 로 `placed_area` 를 맞추고 자리를
    /// 다시 보낸다. 첫 buffer 를 commit 하기 전이라 창은 맞춘 자리에 처음 뜬다. 이유와 규칙은
    /// `plasma_placement.fitToPlacementBounds` 에 있다.
    ///
    /// cover 전체화면은 건너뛴다 — 자리와 크기를 KWin 이 정한다.
    fn fitPlacedAreaToBounds(self: *Client) !void {
        if (self.plasma_surface_id == 0 or self.fullscreen_mode == .cover) return;
        const output = self.outputLogicalRect(self.placed_output_name_buf[0..self.placed_output_name_len]) orelse {
            log.appendLineVerbose("placement", "output rect unknown — keeping the plasmashell area (#932)", .{});
            return;
        };
        const fitted = plasma_placement.fitToPlacementBounds(output, self.placed_panel_area, self.placed_bounds_w, self.placed_bounds_h);
        if (std.meta.eql(fitted, self.placed_area)) return;
        log.appendLineVerbose("placement", "area fitted to KWin bounds {d}x{d} on output {d},{d} {d}x{d}: {d},{d} {d}x{d} -> {d},{d} {d}x{d} (#932)", .{
            self.placed_bounds_w,     self.placed_bounds_h,
            output.x,                 output.y,
            output.w,                 output.h,
            self.placed_panel_area.x, self.placed_panel_area.y,
            self.placed_panel_area.w, self.placed_panel_area.h,
            fitted.x,                 fitted.y,
            fitted.w,                 fitted.h,
        });
        self.placed_area = fitted;
        try self.sendPlacedGeometry();
    }

    /// #932 — 일반 창의 자리를 보내고 (다음 commit 에 적용된다) 크기를 맞춘다.
    fn sendPlacedGeometry(self: *Client) !void {
        const rect = self.placedRectIn(self.placed_area);
        // cover 전체화면의 자리는 KWin 이 정한다 (화면 전부). 우리 자리를 함께 보내면 전체화면 창이
        // 그 자리로 옮겨질 수 있다 — 두 요청이 적용되는 순서를 프로토콜이 정하지 않는다.
        if (self.fullscreen_mode != .cover) try self.sendArgs(
            self.plasma_surface_id,
            org_kde_plasma_surface_request_set_position,
            &.{ @bitCast(rect.x), @bitCast(rect.y) },
        );
        self.setPlacedLogicalSize(rect.w, rect.h);
        log.appendLineVerbose("wayland", "placed toplevel geometry {d},{d} {d}x{d} (logical) in area {d},{d} {d}x{d} scale={d}/120 buffer={d}x{d} (#932)", .{
            rect.x,
            rect.y,
            rect.w,
            rect.h,
            self.placed_area.x,
            self.placed_area.y,
            self.placed_area.w,
            self.placed_area.h,
            self.preferred_scale,
            self.window_width,
            self.window_height,
        });
    }

    /// #932 — 일반 창의 논리 크기를 정하고 buffer 크기를 지금 배율로 맞춘다.
    fn setPlacedLogicalSize(self: *Client, logical_w: i32, logical_h: i32) void {
        self.placed_logical_w = logical_w;
        self.placed_logical_h = logical_h;
        self.pending_width = self.logicalToPhysicalSize(logical_w);
        self.pending_height = self.logicalToPhysicalSize(logical_h);
        self.applyPendingSize();
    }

    /// xdg-shell toplevel 경로 — 일반 창이다. 두 경우에 쓴다.
    ///
    ///   - compositor 가 `zwlr_layer_shell_v1` 을 안 내주거나 우리가 안 쓴다 (GNOME · Cinnamon · sway).
    ///     자리 · 크기는 셸 확장이나 compositor 가 정한다. `placed_area` 가 `null` 이다.
    ///   - #932 — KWin 에서 본 창을 다른 창들과 같은 줄에 세운다. 자리와 크기를 우리가 정한다:
    ///     자리는 `org_kde_plasma_surface.set_position` (전역 논리 좌표) 이고, 크기는 KWin 이 첫
    ///     configure 를 0x0 ("앱이 정해라") 으로 보내므로 우리 값이 그대로 쓰인다. 작업 표시줄과
    ///     Alt+Tab 에는 나오지 않게 한다 — 드롭다운 터미널은 hotkey 로 부른다.
    ///
    /// **plasma-shell 은 Plasma 자신의 부품을 위한 프로토콜이다** (정의 파일: *"Regular clients must
    /// not use this protocol"*). 그래도 쓰는 것은, 일반 창의 자리를 앱이 요청하는 표준
    /// (`xx-zones`) 을 KWin 이 아직 구현하지 않았기 때문이다. Yakuake 가 같은 방법을 쓴다. 이유와
    /// 표준이 들어온 뒤의 계획은 SPEC §3 의 z-order 노트에 있다.
    fn createXdgToplevel(self: *Client, placed_area: ?plasma_placement.Rect) !void {
        self.xdg_surface_id = self.allocId();
        try self.sendArgs(self.wm_base_id, 2, &.{ self.xdg_surface_id, self.surface_id });
        self.toplevel_id = self.allocId();
        try self.sendNewId(self.xdg_surface_id, 1, self.toplevel_id);
        // #382 — 타이틀 · app_id 는 이 프로세스의 **역할**에서 나온다
        // (`instance_context.Role`). worker index 로만 만들면 측정 창이 `TildaZ-0` ·
        // `tildaz.instance0` 을 쓰게 되고, 우리 GNOME · Cinnamon extension 이 그 둘로
        // 사용자 드롭다운 창을 찾으므로 측정 창을 오인해 config 퍼센트로 리사이즈하거나
        // (`-size` 가 깨진다) `auto_start_hidden` 면 minimize 한다 (렌더가 없어진다).
        var title_buf: [32]u8 = undefined;
        const title = try @import("../../instances.zig").windowTitleForCurrentRole(&title_buf);
        var app_id_buf: [32]u8 = undefined;
        const app_id = try instance_identity.appIdForCurrentRole(&app_id_buf);
        try self.sendString(self.toplevel_id, 2, title);
        try self.sendString(self.toplevel_id, 3, app_id);
        if (placed_area) |area| {
            // toplevel 을 만든 뒤에 붙인다 — KWin 은 그 순간의 창에 이 객체를 잇는다.
            self.placed_area = area;
            self.placed_panel_area = area;
            self.placed_bounds_pending = false;
            // 일반 창에는 물러날 층이 없다. layer-shell 창이던 때의 표시를 남기지 않는다 (#929).
            self.layer_yielded = false;
            self.plasma_surface_id = self.allocId();
            try self.sendArgs(
                self.plasma_shell_id,
                org_kde_plasma_shell_request_get_surface,
                &.{ self.plasma_surface_id, self.surface_id },
            );
            try self.sendArgs(self.plasma_surface_id, org_kde_plasma_surface_request_set_skip_taskbar, &.{1});
            try self.sendArgs(self.plasma_surface_id, org_kde_plasma_surface_request_set_skip_switcher, &.{1});
            try self.sendPlacedGeometry();
            // cover 전체화면은 KWin 에 맡긴다 — 패널까지 덮는 것은 전체화면 창뿐이다. 크기는 첫
            // configure 로 온다.
            if (self.fullscreen_mode == .cover)
                try self.sendArgs(self.toplevel_id, xdg_toplevel_request_set_fullscreen, &.{0});
        }
        try self.sendNoArgs(self.surface_id, 6);
        log.appendLineVerbose("wayland", "shell objects (xdg) surface_id={} xdg_surface_id={} toplevel_id={} plasma_surface_id={}", .{
            self.surface_id,
            self.xdg_surface_id,
            self.toplevel_id,
            self.plasma_surface_id,
        });
    }

    /// 본 창의 첫 buffer 를 commit 했다. #932 — KWin 의 일반 창이면 포커스 요청을 예약한다
    /// (`requestPlacedFocus`). 물러나 있던 layer-shell 창을 대신해 뜨는 중이면 예약하지 않는다 —
    /// 사용자는 다른 창에서 일하고 있다 (#929).
    fn noteMainMapped(self: *Client) void {
        if (self.mapped) return;
        self.mapped = true;
        self.placed_focus_pending = self.plasma_surface_id != 0 and !self.swapping_yielded;
    }

    /// #932 — 방금 뜬 일반 창에 포커스를 요청한다. 첫 그림의 frame callback 에서 부른다.
    ///
    /// 새 창은 뜨면서 포커스를 받는 것이 기본이지만, 포커스 뺏기 방지 설정이 보통 (Medium) 이상이면
    /// KWin 이 새 창을 활성 창의 **아래**에 놓는다 (`Workspace::addWaylandWindow` 의
    /// `restackWindowUnderActive`). hotkey 로 부른 창이 다른 창 뒤에 뜨면 안 되므로
    /// `set_panel_takes_focus` 를 켠다 — KWin 은 그 값이 **바뀌는 순간** 창을 올리고 활성화하고
    /// (`XdgToplevelWindow::installPlasmaShellSurface`), 이 길은 포커스 뺏기 방지를 거치지 않는다.
    ///
    /// **commit 직후가 아니라 frame callback 에서 보낸다.** KWin 은 GPU 가 buffer 를 다 그릴 때까지
    /// commit 의 적용을 미루고 (`Transaction::commit` 의 `watchDmaBuf`), 그 전에 온 요청은 "아직 안 뜬
    /// 창" 이라 버린다 (`Workspace::requestFocus` 의 `wantsInput`). commit 직후에 보냈더니 포커스 뺏기
    /// 방지 2 단계에서 12 번 중 10 번이 그렇게 버려졌다 (2026-12-25 가상 KWin 6.8.4). frame callback 은
    /// 그 commit 이 적용돼 화면에 나간 뒤에 온다 — 창이 다른 창에 다 가려져 있어도 온다.
    ///
    /// 그 사이에 우리 다이얼로그가 떴으면 보내지 않는다 — 포커스는 다이얼로그의 것이다 (#801).
    fn requestPlacedFocus(self: *Client) void {
        if (!self.placed_focus_pending) return;
        self.placed_focus_pending = false;
        if (self.plasma_surface_id == 0 or self.dialog.active()) return;
        self.sendArgs(self.plasma_surface_id, org_kde_plasma_surface_request_set_panel_takes_focus, &.{1}) catch |err| {
            log.appendLine("wayland", "placed toplevel focus request failed: {s}", .{@errorName(err)});
        };
    }

    /// L8-α — wlr-layer-shell drop-down surface 경로. compositor 가
    /// `zwlr_layer_shell_v1` advertise 한 경우. config 의 dock_position /
    /// width_percent / height_percent / offset_percent 를 anchor / size /
    /// margin 으로 변환해 송신. L8-γ slide animation 은 SPEC 아님,
    /// global hotkey toggle 은 별도.
    fn createLayerSurface(self: *Client) !void {
        self.layer_surface_id = self.allocId();
        // get_layer_surface(new_id, surface, output=NULL, layer=TOP, namespace)
        // output=0 → compositor 가 현재 monitor 선택 (보통 pointer / focus).
        var msg = Msg.init(self.layer_shell_id, zwlr_layer_shell_v1_request_get_layer_surface);
        try msg.putU32(self.layer_surface_id);
        try msg.putU32(self.surface_id);
        try msg.putU32(0);
        try msg.putU32(if (self.layer_yielded and self.layerFollowsFocus()) zwlr_layer_shell_layer_bottom else zwlr_layer_shell_layer_top);
        // namespace 도 신원을 탄다 (#654) — 근거는 `instance_identity.layer_namespace`.
        try msg.putString(instance_identity.layer_namespace);
        try msg.send(self.wayland_fd);

        // #336 — 첫 commit 은 preferred_scale 확정 전이라 scale=1.0 로 물리 margin 을
        // logical 로 오해할 수 있다(낮은 height_percent + fractional 이면 유효 높이
        // 음수 → compositor 가 surface 를 closed). 그래서 여기선 scale 무관 항상 유효한
        // 초기 안전 layout(4-edge span)만 commit 해 output 배정을 트리거하고, 실제 config
        // layout 은 settleInitialLayout 이 preferred_scale 을 받은(또는 타임아웃) 뒤 보낸다.
        try self.sendLayerSurfaceLayout(true);
    }

    /// layer-surface 의 set_anchor / set_size / set_exclusive_zone / set_margin
    /// / set_keyboard_interactivity + commit 묶음. createLayerSurface 의 초기
    /// 송신 + preferred_scale event 받은 후 재송신 둘 다 사용.
    ///
    /// fractional scaling 시점 문제 — createShellObjects 의 첫 commit 시점에
    /// preferred_scale event 가 아직 도착 안 했을 수 있다 (compositor 가 우리
    /// commit 다음에 send). 이때 physicalToLogical 가 default scale=1.0 으로
    /// no-op → physical 단위 그대로 송신 → KWin 이 logical 단위로 해석해 surface
    /// 가 over-scaled 됨. preferred_scale event handler 가 이 함수 재호출 하면
    /// 새 scale 로 정확히 변환된 layout 송신 + 두 번째 configure event 가 정확.
    /// 새로 뜨는 앱 (config · log 를 여는 편집기, 브라우저) 이 **우리 위로 오게** 잠시
    /// 비켜 준다. 다음 relayout 이 `set_layer(top)` 을 다시 보내 되돌린다 —
    /// `sendLayerSurfaceLayout` 에 그 줄이 이미 있다 (#205 의 재송신). KWin · cosmic-comp 은 포커스 ·
    /// hotkey 가 되돌린다 (#929 — `layerFollowsFocus`).
    ///
    /// #655 — Windows 는 `Window.yieldTopmostUntilNextShow` 로 예전부터, macOS 는 이번에
    /// 넣었고 **Linux 만 없었다.** 실측 (2026-09-17 · #655 Linux 회차): 안내의 `Open Config`
    /// 가 띄운 `kate` 를 터미널 layer surface (800x1000) 가 오른쪽 절반 덮었다.
    ///
    /// 두 경우에 아무것도 하지 않는다 — `set_layer` 가 since v2 라 v1 환경에서 보내면
    /// unknown opcode 로 protocol error 가 나고, xdg_toplevel fallback (GNOME 등) 은
    /// 애초에 항상-위가 아니라 비켜 줄 것이 없다.
    /// #932 — 바깥 앱을 여는 일을 맡는다. KDE 의 일반 창 세션에서만 `true` 다. 포커스를 가진
    /// 우리 표면 (본 창이나 다이얼로그) 과 마지막 입력 serial 로 토큰을 요청하고, done 이벤트
    /// (`handleEvent`) 에서 `XDG_ACTIVATION_TOKEN` 과 함께 연다.
    ///
    /// roundtrip 으로 기다리지 않는다 — 부르는 자리가 이벤트 처리 안 (키 · 클릭) 이라, 거기서 다시
    /// 읽고 dispatch 하면 처리 중인 입력 버퍼를 건드린다.
    ///
    /// KWin 은 포커스 뺏기 방지가 1 단계 (기본) 이상이면 토큰 없는 활성화 요청을 거절한다. 토큰이
    /// 있으면 이미 떠 있던 편집기도 앞으로 온다 (#932 실측 — 가상 KWin · `xdg-open` → kate).
    fn requestExternalOpen(self: *Client, path: []const u8) bool {
        if (!self.prefersPlacedToplevel()) return false;
        if (self.xdg_activation_id == 0 or self.seat_id == 0) return false;
        if (self.pending_open_token_id != 0) return false;
        const focus = self.last_keyboard_focus_surface_id;
        if (focus == 0) return false;
        self.pending_open_path.clearRetainingCapacity();
        self.pending_open_path.appendSlice(self.allocator, path) catch return false;

        const token_id = self.allocId();
        self.sendNewId(self.xdg_activation_id, xdg_activation_v1_request_get_activation_token, token_id) catch return false;
        self.sendArgs(token_id, xdg_activation_token_v1_request_set_serial, &.{ self.last_serial, self.seat_id }) catch return false;
        self.sendArgs(token_id, xdg_activation_token_v1_request_set_surface, &.{focus}) catch return false;
        self.sendNoArgs(token_id, xdg_activation_token_v1_request_commit) catch return false;
        self.pending_open_token_id = token_id;
        log.appendLineVerbose("open", "activation token requested for external open (surface={} serial={})", .{ focus, self.last_serial });
        return true;
    }

    fn yieldTopmostUntilNextShow(self: *Client) void {
        if (self.layer_surface_id == 0) return;
        if (self.caps.layer_shell.version < 2) return;
        self.sendArgs(
            self.layer_surface_id,
            zwlr_layer_surface_v1_request_set_layer,
            &.{zwlr_layer_shell_layer_bottom},
        ) catch return;
        // wl_surface.commit (opcode 6) — layer 는 double-buffered 라 commit 해야 먹는다.
        self.sendNoArgs(self.surface_id, 6) catch return;
        self.layer_yielded = true;
        log.appendLineVerbose("wayland", "yielded topmost — layer set to bottom (#655 #929)", .{});
    }

    /// #929 — 포커스를 따라 층을 오가는 창인가. KWin · cosmic-comp 의 layer-shell 창만 그렇다.
    ///
    /// layer-shell 의 층은 일반 창들과 섞이지 않아서, 아래층으로 내려가면 고른 창 하나가 아니라
    /// **모든 일반 창의 뒤**로 간다. 측정 창 (`-e`) 은 뺀다 — 다른 창에 가려지면 KWin 이 프레임을
    /// 안 줘서 값이 틀린다.
    ///
    /// `always_on_top` 이면 뺀다. 타일링도 뺀다 — Hyprland 는 여기서, 타일링을 켠 COSMIC 워크스페이스는
    /// `cosmicTilingBlocks` 에서 (sway 는 layer-shell 을 안 쓴다). 타일 창은 화면을 다 채워서
    /// 아래층으로 내려간 터미널이 통째로 가려진다 (SPEC §3 의 z-order 노트).
    fn layerFollowsFocus(self: *const Client) bool {
        return self.layer_surface_id != 0 and
            self.caps.layer_shell.version >= 4 and // `on_demand` 가 v4 부터다
            !self.run_opts.isStressRun() and
            !self.config.always_on_top and
            self.focusDesktop() != null;
    }

    fn focusDesktop(self: *const Client) ?focus_policy.Desktop {
        if (kwinCompositor(self.rt)) return .kde;
        if (cosmicCompositor(self.rt)) return .cosmic;
        return null;
    }

    fn yieldsOnFocusLoss(self: *const Client) bool {
        const desktop = self.focusDesktop() orelse return false;
        if (desktop == .cosmic and self.cosmicTilingBlocks()) return false;
        return focus_policy.yieldsOnFocusLoss(self.rt, self.allocator, desktop);
    }

    /// #929 — 우리 화면의 활성 워크스페이스가 타일링이라 물러나면 안 되는가. **모르면 물러나지 않는다**
    /// (프로토콜이 없는 cosmic-comp · 화면을 못 맞춘 순간). 타일 창 뒤에 통째로 가려지는 것보다
    /// 늘 위에 있는 #929 이전 동작이 안전하다.
    fn cosmicTilingBlocks(self: *const Client) bool {
        return self.workspaces.tiling(self.basisOutputObjectId()) orelse true;
    }

    /// #929 — 워크스페이스 프로토콜의 이벤트 (`cosmic_workspace.zig`). 표가 요청한 것을 보내고,
    /// 물러나 있는 동안 타일링이 켜졌으면 위층으로 되돌린다 — 안 그러면 타일 창 뒤에 갇힌다.
    /// 타일링이 꺼진 것은 그대로 둔다. 다음에 포커스를 잃을 때 물러난다.
    fn handleWorkspaceEvent(self: *Client, id: u32, opcode: u16, payload: []const u8) !void {
        const effect = self.workspaces.handleEvent(id, opcode, payload);
        if (effect.new_workspace != 0) {
            const cosmic_id = self.allocId();
            try self.sendArgs(
                self.workspaces.cosmic_manager_id,
                cosmic_workspace.cosmic_manager_request_get_cosmic_workspace,
                &.{ cosmic_id, effect.new_workspace },
            );
            self.workspaces.attachCosmic(effect.new_workspace, cosmic_id);
        }
        for (effect.destroy) |d| {
            if (d.id != 0) try self.sendNoArgs(d.id, d.opcode);
        }
        if (!effect.changed) return;
        const tiling = self.workspaces.tiling(self.basisOutputObjectId());
        if (tiling == self.cosmic_tiling_seen) return;
        // 꺼짐 → 켜짐 · 꺼짐 → 모름 만 "물러나면 안 되게 됐다" 이다 (`cosmicTilingBlocks`).
        const began = self.cosmic_tiling_seen == false;
        self.cosmic_tiling_seen = tiling;
        // 어느 쪽으로 판정했는지는 이 줄로만 보인다 — 켜짐과 모름은 둘 다 물러나지 않아 겉으로 같다.
        log.appendLineVerbose("wayland", "cosmic workspace tiling on our output: {s} (#929)", .{
            if (tiling) |on| (if (on) "on" else "off") else "unknown",
        });
        if (began and self.layer_yielded and !self.surface_hidden and self.layer_surface_id != 0 and self.layerFollowsFocus())
            try self.raiseMainLayer(false);
    }

    /// #929 — main 이 키보드 포커스를 잃었다. 다른 창이 앞에 오도록 물러난다. 우리 다이얼로그가
    /// 가져간 것이거나 숨는 중이면 그대로 둔다.
    fn yieldLayerOnFocusLoss(self: *Client) void {
        if (self.layer_yielded or self.surface_hidden or self.dialog.active()) return;
        if (!self.layerFollowsFocus()) return;
        if (!self.yieldsOnFocusLoss()) return;
        self.yieldTopmostUntilNextShow();
    }

    /// #929 — 물러난 창을 위층으로 되돌리고, `focus` 면 키보드 포커스도 받는다.
    ///
    /// KWin 은 top 층의 창이 "키보드를 받겠다" 고 **바꾸는 순간** 활성화한다
    /// (`LayerShellV1Window::handleAcceptsFocusChanged`). 이 길은 포커스 뺏기 방지를 거치지 않는다.
    /// 그래서 none 을 한 번 보냈다가 on_demand 로 되돌린다. 층만 올리면 위로 오기만 하고 포커스는
    /// 안 온다 (KWin 6.8.4 실측).
    ///
    /// cosmic-comp 은 이미 떠 있는 표면에 포커스를 주는 길이 없다 — 클릭하거나, 표면이 위층에 새로
    /// 뜰 때 (`Shell::map_layer`) 뿐이다. 그래서 숨겼다 보일 때처럼 표면을 새로 만든다. `exclusive` 를
    /// 잠깐 거는 방법은 쓰지 않는다 — 다른 모니터에 포커스가 있으면 어느 창도 키보드를 못 받는다
    /// (`update_focus_target` 이 포커스가 있는 모니터에서만 그 표면을 찾는다).
    fn raiseMainLayer(self: *Client, focus: bool) !void {
        self.layer_yielded = false;
        if (focus and cosmicCompositor(self.rt)) {
            self.pending_output_recreate = true; // `drainOutputRecreate` 가 같은 바퀴에 바꾼다
            return;
        }
        try self.sendArgs(self.layer_surface_id, zwlr_layer_surface_v1_request_set_layer, &.{zwlr_layer_shell_layer_top});
        if (focus) {
            try self.sendArgs(self.layer_surface_id, zwlr_layer_surface_v1_request_set_keyboard_interactivity, &.{zwlr_layer_surface_keyboard_interactivity_none});
            try self.sendNoArgs(self.surface_id, 6);
            try self.sendArgs(self.layer_surface_id, zwlr_layer_surface_v1_request_set_keyboard_interactivity, &.{zwlr_layer_surface_keyboard_interactivity_on_demand});
        }
        try self.sendNoArgs(self.surface_id, 6);
    }

    fn sendLayerSurfaceLayout(self: *Client, initial_safe: bool) !void {
        if (self.layer_surface_id == 0) return;
        // #929 — KWin · cosmic-comp 에서는 물러난 동안의 relayout (배율 · 탭바 · 모니터) 이 창을 도로 올리지 않는다.
        if (self.layer_yielded and !self.layerFollowsFocus()) self.layer_yielded = false;
        // #351 — 초기 안전 commit 의 configure 를 기다리는 중이면 실제 layout 송신을
        // 보류한다. outstanding state 를 항상 하나로 유지해 도착한 configure 가 어느
        // state 의 것인지 모호해지지 않게 하는 것 (필드 주석 참고). 보류한 송신은
        // configure 핸들러가 latch 직후 이어서 보낸다.
        //
        // `!configured` 를 함께 보는 이유 — 보류가 필요한 구간은 map 전(첫 configure
        // 전)뿐이다. 그 이후 경로 (remapShellObjects / toggleFullscreen /
        // applyBasisOutput / applyScaleChange) 는 pending 이 어떤 값이든 막히지 않는다.
        if (!initial_safe and self.initial_safe_pending and !self.configured) {
            log.appendLineVerbose("wayland", "layout send deferred — awaiting initial-safe configure (#351)", .{});
            return;
        }
        self.initial_safe_pending = initial_safe;
        const layout = self.computeLayerLayout();
        // #87 — fullscreen 이면 config layout 대신 output 전체로 override:
        // 4-edge anchor + size 0 (compositor 가 anchored span 채움) + margin 0.
        // exclusive_zone 은 아래에서 cover=-1 (패널 덮음) / avoid=0 (work-area).
        //
        // #336 — initial_safe: preferred_scale 확정 전 boot 첫 commit. scale 무관
        // 항상 유효한 4-edge span + size 0 + margin 0 으로 output 배정만 트리거해
        // compositor 가 preferred_scale 을 보내게 한다 (buffer attach 전이라 화면
        // 안 보임). fullscreen 과 같은 span 배치라 같은 분기를 재사용 — exclusive_zone
        // 은 아래에서 fs 로 별도 판정(.none → 0)하므로 초기 commit 은 work-area 존중.
        const fs = self.fullscreen_mode;
        const fullscreen = fs != .none or initial_safe;
        const all_anchor: u32 = zwlr_layer_surface_anchor_top | zwlr_layer_surface_anchor_bottom | zwlr_layer_surface_anchor_left | zwlr_layer_surface_anchor_right;
        // #205 — set_layer 재송신 (kitty workaround pattern, `layer_set_properties`
        // 의 `during_creation=false` 분기). get_layer_surface 시 layer argument
        // 로 지정했지만, KWin Bug 503121 의 remap path 에서 *layer state 도
        // 재송신* 해야 visibility tracking 정확. 이게 빠지면 KWin 이 frame_done
        // 발신해도 surface 시각상 안 그려짐 (사용자 시연 발견).
        // `set_layer` 는 since version 2 — v1 환경 (advertise version 검사) 에선
        // 송신 시 unknown opcode → BrokenPipe protocol error 가 됨 (시연 확정).
        // v2+ 만 송신.
        if (self.caps.layer_shell.version >= 2) {
            try self.sendArgs(
                self.layer_surface_id,
                zwlr_layer_surface_v1_request_set_layer,
                &.{if (self.layer_yielded) zwlr_layer_shell_layer_bottom else zwlr_layer_shell_layer_top},
            );
        }
        try self.sendArgs(
            self.layer_surface_id,
            zwlr_layer_surface_v1_request_set_anchor,
            &.{if (fullscreen) all_anchor else layout.anchor},
        );
        // layer-shell spec: set_size / set_margin 은 *surface-local logical pixel*
        // 단위이고, #351 이후 `LayerLayout` 이 이미 logical 이라 변환이 없다.
        // (현재 `computeLayerLayout` 은 항상 4-edge anchor + size 0 을 쓰므로 두 값은
        // 0 이다 — spec: 0 이면 compositor 가 정하고 configure 로 알려준다.)
        const logical_w: u32 = if (fullscreen) 0 else layout.width;
        const logical_h: u32 = if (fullscreen) 0 else layout.height;
        // #631 — 이 layout 이 함의하는 크기를 기록해 둔다. configure 가 이것과 어긋나면 latch 가
        // 낡은 것이다 (필드 주석 참고). 4-edge anchor + `size=0` 이고 latch 를 실제로 들고 있을
        // 때만 뜻이 있다 — fullscreen · 초기 안전 commit · latch 를 버린 구간은 검사하지 않는다.
        if (!fullscreen and logical_w == 0 and logical_h == 0 and self.screen_logical_w > 0 and self.screen_logical_h > 0) {
            self.expected_logical_w = self.screen_logical_w - (layout.margin_left + layout.margin_right);
            self.expected_logical_h = self.screen_logical_h - (layout.margin_top + layout.margin_bottom);
        } else {
            self.expected_logical_w = 0;
            self.expected_logical_h = 0;
        }
        try self.sendArgs(
            self.layer_surface_id,
            zwlr_layer_surface_v1_request_set_size,
            &.{ logical_w, logical_h },
        );
        // set_exclusive_zone — 평소 0 (다른 panel exclusive zone 회피). #87 cover
        // fullscreen 만 -1 로 패널 위까지 덮음 (avoid / non-fullscreen 은 0).
        //
        // #351 — 초기 안전 commit 은 cover fullscreen 중에도 0 이다. 이 commit 의
        // configure 를 logical work-area 로 latch 하는데, -1 이면 패널을 포함한 화면
        // 전체가 와서 work-area 가 아니게 된다 (fullscreen 을 빠져나온 뒤 layout 이
        // 패널을 침범 — #233 회귀). buffer attach 전이라 화면에 안 보이고, 뒤이어
        // continuation 이 실제 layout(-1) 을 보낸다. boot 는 이미 이 값(fs=.none → 0)
        // 으로 #336 검증을 통과한 경로라, recreate 도 같은 값으로 통일된다.
        const ez_i32: i32 = if (fs == .cover and !initial_safe) -1 else 0;
        const ez_u32: u32 = @bitCast(ez_i32);
        try self.sendArgs(
            self.layer_surface_id,
            zwlr_layer_surface_v1_request_set_exclusive_zone,
            &.{ez_u32},
        );
        // set_margin — 논리 픽셀 단위. cross-axis 위치 결정.
        // #220/#233 — overscan = "각 변의 목표를 올림(ceil)". 화면 먼 끝(우/하)은
        // 분수 logical 위치(예 3840÷1.7=2258.82)라, KWin 의 화면 논리 너비
        // = floor(물리/배율) 에 둔 부분 크기 표면의 그 가장자리가 물리 끝보다 1픽셀
        // 미만 짧아져 마지막 한 줄이 안 덮인다(#220). 그 변만 여백 1 논리 픽셀 음수로
        // 보내(= 올림) 화면 밖으로 넘기면 compositor 가 경계에서 잘라내 마지막 줄을
        // 덮는다.
        //
        // #233 — 단, 올림은 "분수일 때만" 이다. 정수 logical 목표인 변엔 올릴 게 없다:
        //   (a) 원점 변(top/left): logical 0 = 물리 0 → 항상 정확(#220 실측: offset 0
        //       좌측 갭 0). overscan 불필요·유해.
        //   (b) stretch 축의 먼 변: KWin 이 full-span 을 물리 경계로 snap (또는 다른
        //       panel 의 exclusive zone 을 피해 정수 경계에 배치) → 정확. overscan 시
        //       그 정수 경계(예: 하단 시스템 패널 top)를 1 논리 픽셀(≈ scale 물리 px)
        //       침범한다(#233 회귀: dock=top 풀높이 + 하단 패널에서 패널 top 가림).
        // 그래서 overscan 은 **부분축(non-stretch)의 화면 먼 끝 flush 변(right/bottom,
        // 여백 0)** 에만 건다. 원점·stretch축·패널에 닿는 변은 여백 0 그대로 두면 KWin
        // 이 정수 경계에 정확히 놓는다(= 정수 올림 no-op).
        if (fullscreen) {
            // #87 — output 전체라 여백 0, overscan 불필요 (4-edge anchor + size 0).
            var margin_msg = Msg.init(self.layer_surface_id, zwlr_layer_surface_v1_request_set_margin);
            try margin_msg.putI32(0);
            try margin_msg.putI32(0);
            try margin_msg.putI32(0);
            try margin_msg.putI32(0);
            try margin_msg.send(self.wayland_fd);
        } else {
            // #351 — margin 은 `computeLayerLayout` 이 이미 **logical** 로 계산했다.
            // 변환도 overscan 보정도 없다.
            //
            // 이전에는 physical 로 계산해 여기서 `physicalToLogical` (버림) 했고,
            // 그 버림 오차 때문에 먼 끝이 1px 안 맞아 `overscan(-1)` 로 보정했다.
            // 오차의 정체는 "compositor 의 logical work-area 를 우리가 추정한 것"
            // 이고, 그 추정을 없앤 지금은 보정할 것이 없다.
            //
            // 실측 근거 — KWin · sway · Hyprland · cosmic-comp 네 compositor 에서
            // overscan 없이 먼 끝이 물리적으로 flush 이고, KWin scale 1.0 에서는
            // overscan 이 오히려 창 마지막 물리 열을 화면 밖으로 밀어냈다 (#351).
            var margin_msg = Msg.init(self.layer_surface_id, zwlr_layer_surface_v1_request_set_margin);
            try margin_msg.putI32(layout.margin_top);
            try margin_msg.putI32(layout.margin_right);
            try margin_msg.putI32(layout.margin_bottom);
            try margin_msg.putI32(layout.margin_left);
            try margin_msg.send(self.wayland_fd);
        }
        // set_keyboard_interactivity(on_demand) — show 시 키보드 포커스를 받되 *독점
        // 안 함*. exclusive 는 떠 있는 동안 다른 창에 포커스를 못 줘서(특히 Hyprland 은
        // 엄격히 키보드를 독점 → 다른 창 클릭 불가), on_demand 로 클릭-어웨이 허용 →
        // mac/win 의 focus-loss z-order 양보(#195) 정신과 맞다. (dialog 는 modal 이라
        // exclusive 유지 — createDialogSurface 참고.) 단 on_demand 는 show 시 자동
        // 포커스가 compositor 구현마다 달라(KDE/sway/Hyprland) 실기 확인 필요.
        //
        // on_demand(값 2) enum 은 layer-shell **version 4 부터**. v4 미만 서버에 보내면
        // 표준상 invalid — wlroots 는 관대히 `!!interactive`(=exclusive) 로 강등하지만
        // (크래시 X) 그 관대함에 기대지 않고, set_layer(`version >= 2`) 와 같은 패턴으로
        // 버전 가드를 둔다: v4+ 면 on_demand, 미만이면 exclusive(전 버전 유효, 무회귀).
        // 현행 compositor 는 모두 v4+ advertise (KWin v5 / Hyprland·sway v4) 라 실제론
        // 항상 on_demand — 가드는 오래된 wlroots(<0.15, v3) 등 tail case 안전망.
        //
        // #929 — 물러난 채 표면을 새로 만들 때 (배율 · 모니터 변경) 는 뜰 때까지 받지 않는다. 받겠다고
        // 하면 KWin 이 뜨는 순간 활성화해서 앞으로 튀어나온다. 뜬 뒤 `swapMainSurfaceSeamless` 가 다시
        // 보내 되돌린다 — 아래층의 창은 그 변경으로 활성화되지 않는다.
        const ki: u32 = if (self.swapping_yielded)
            zwlr_layer_surface_keyboard_interactivity_none
        else if (self.caps.layer_shell.version >= 4)
            zwlr_layer_surface_keyboard_interactivity_on_demand
        else
            zwlr_layer_surface_keyboard_interactivity_exclusive;
        try self.sendArgs(
            self.layer_surface_id,
            zwlr_layer_surface_v1_request_set_keyboard_interactivity,
            &.{ki},
        );
        // wl_surface.commit (opcode 6) — pending double-buffered state 적용.
        try self.sendNoArgs(self.surface_id, 6);

        // #351 — `work_area` 는 layout 계산의 기준값이다. `latched=true` 면 초기 안전
        // commit 의 configure 로 받은 compositor 의 logical work-area, false 면 아직
        // 못 받아 physical 에서 추정한 fallback (변환 오차 ±1 가능).
        log.appendLineVerbose("wayland", "shell objects (layer-shell) surface_id={} layer_surface_id={} dock={s} screen={}x{} work_area={}x{} latched={} scale={d}/120 anchor=0x{x} size={}x{} (logical {}x{}) margin=({},{},{},{}) keyboard_interactivity={s} (layer_shell v{})", .{
            self.surface_id,
            self.layer_surface_id,
            @tagName(self.config.dock_position),
            self.screen_width,
            self.screen_height,
            self.screenLogicalWidth(),
            self.screenLogicalHeight(),
            self.screen_logical_w > 0 and self.screen_logical_h > 0,
            self.preferred_scale,
            layout.anchor,
            layout.width,
            layout.height,
            logical_w,
            logical_h,
            layout.margin_top,
            layout.margin_right,
            layout.margin_bottom,
            layout.margin_left,
            switch (ki) {
                zwlr_layer_surface_keyboard_interactivity_none => "none",
                zwlr_layer_surface_keyboard_interactivity_on_demand => "on_demand",
                else => "exclusive",
            },
            self.caps.layer_shell.version,
        });
    }

    /// #87 — Alt+Enter (cover) / Shift+Alt+Enter (avoid) fullscreen 토글.
    /// Win `toggleFullscreenMode` 동등 — 같은 모드 키 = dock 복귀(none), none →
    /// 그 모드, 다른 모드 = no-op.
    ///   • layer-shell(KWin/Hyprland/COSMIC): sendLayerSurfaceLayout 가
    ///     anchor/size/exclusive_zone 를 재전송 → configure → resize + redraw.
    ///   • xdg-shell fallback(GNOME/Cinnamon): 위치/크기를 Shell 확장이 잡으므로
    ///     layer 식 재배치 불가. xdg_toplevel 표준 상태 요청을 compositor 에 위임
    ///     (cover=set_fullscreen, avoid=set_maximized) — applyXdgFullscreen 참조.
    ///   • sway(#454, xdg_toplevel + IPC): cover 는 xdg set_fullscreen, avoid 는
    ///     IPC workspace 채우기 — applySwayFullscreen 참조.
    fn toggleFullscreen(self: *Client, mode: FullscreenMode) void {
        const prev = self.fullscreen_mode;
        const next: FullscreenMode = if (prev == mode)
            .none
        else if (prev == .none)
            mode
        else
            return; // 다른 모드 → no-op (Win 동등)
        self.fullscreen_mode = next;

        if (self.plasma_surface_id != 0) {
            // #932 — KWin 의 일반 창은 새 모드로 다시 만든다 (`createXdgToplevel` 이 모드를 읽는다).
            // 떠 있는 창을 그 자리에서 바꾸지 않는 이유: 전체화면인 채 만들어진 창은 KWin 이 되돌아갈
            // 자리를 모르고 (`XdgToplevelWindow::setFullScreen`), 같은 자리를 다시 보내도 옮기지
            // 않는다 (`PlasmaShellSurfaceInterfacePrivate::apply` 가 바뀐 값만 적용한다). 여기는
            // 이벤트 처리 안이라 예약만 한다 — main loop 가 같은 바퀴에 바꾼다.
            self.pending_output_recreate = true;
        } else if (self.layer_surface_id != 0) {
            self.sendLayerSurfaceLayout(false) catch |err| {
                log.appendLine("wayland", "fullscreen relayout failed: {s}", .{@errorName(err)});
                return;
            };
        } else if (self.toplevel_id != 0) {
            const apply = if (self.is_sway)
                // #454 — sway 는 floating 창의 set_maximized 를 무시하므로 avoid 를
                // IPC 로 구현한다 (applySwayFullscreen). cover 는 xdg 표준이 먹는다.
                self.applySwayFullscreen(prev, next)
            else
                self.applyXdgFullscreen(prev, next);
            apply catch |err| {
                log.appendLine("wayland", "fullscreen xdg request failed: {s}", .{@errorName(err)});
                return;
            };
        } else return;

        self.requestRedraw();
        log.appendLine("input", "fullscreen → {s}", .{@tagName(self.fullscreen_mode)});
    }

    /// #87 xdg-shell 경로 — fullscreen_mode 전이를 xdg_toplevel 상태 요청으로 변환.
    /// toggle 로직상 prev↔next 는 항상 한쪽이 none(cover↔avoid 직접 전환 없음)이라
    /// 두 switch 중 하나만 동작 — 나머지는 안전망. set_fullscreen 의 output 인자는
    /// null(0) = compositor 선택. 새 크기는 뒤따르는 xdg_toplevel.configure 가
    /// 전달 → 기존 configure 처리로 resize. mutter/muffin 은 maximize/fullscreen
    /// 상태를 minimize↔복원 간 보존하므로 확장의 F1 hide/show 후에도 유지된다.
    fn applyXdgFullscreen(self: *Client, prev: FullscreenMode, next: FullscreenMode) !void {
        switch (prev) {
            .cover => try self.sendNoArgs(self.toplevel_id, xdg_toplevel_request_unset_fullscreen),
            .avoid => try self.sendNoArgs(self.toplevel_id, xdg_toplevel_request_unset_maximized),
            .none => {},
        }
        switch (next) {
            .cover => try self.sendArgs(self.toplevel_id, xdg_toplevel_request_set_fullscreen, &.{0}),
            .avoid => try self.sendNoArgs(self.toplevel_id, xdg_toplevel_request_set_maximized),
            .none => {},
        }
        // wl_surface.commit (opcode 6) — 상태 요청 반영.
        try self.sendNoArgs(self.surface_id, 6);
    }

    /// #454 sway 경로 — cover 는 xdg `set_fullscreen` 을 그대로 쓰고 (sway 가 floating
    /// 창에도 정상 적용, 실기 확인), avoid 만 IPC 배치로 바꾼다: sway 는 floating 창의
    /// `set_maximized` 를 무시해서 (실기 sway 1.12 — 요청 후 rect 무변화) xdg 경로의
    /// avoid 가 no-op 이 된다. `sway_ipc.applyAvoidLayoutIfSway` 주석 참조.
    fn applySwayFullscreen(self: *Client, prev: FullscreenMode, next: FullscreenMode) !void {
        switch (prev) {
            .cover => {
                try self.sendNoArgs(self.toplevel_id, xdg_toplevel_request_unset_fullscreen);
                try self.sendNoArgs(self.surface_id, 6);
            },
            .avoid => sway_ipc.restoreDockLayoutIfSway(self.rt, self.allocator, self.config),
            .none => {},
        }
        switch (next) {
            .cover => {
                try self.sendArgs(self.toplevel_id, xdg_toplevel_request_set_fullscreen, &.{0});
                try self.sendNoArgs(self.surface_id, 6);
            },
            .avoid => _ = sway_ipc.applyAvoidLayoutIfSway(self.rt, self.allocator),
            .none => {},
        }
    }

    /// #351 — layout 계산의 기준이 되는 **logical work-area**. 우선순위:
    ///   ① `screen_logical_*` — 초기 안전 commit 의 configure 로 compositor 가 알려준
    ///      값 (패널의 exclusive zone 을 뺀 영역). 정확하다.
    ///   ② physical → logical 추정 — ①을 아직 못 받은 구간 (첫 configure 전, 또는
    ///      output dims 변경 후 재생성 전) 의 fallback. 유도 규칙이 compositor 마다
    ///      달라 ±1 오차가 가능하다 (실측: 3840/1.7 을 KWin 은 2259 로 올리고 sway 는
    ///      1280/1.7 을 752 로 내린다). ①이 도착하면 교정된다.
    ///   ③ output mode 도 아직 모르는 boot 극초기 — 고정 fallback 상수.
    fn screenLogicalWidth(self: *const Client) i32 {
        if (self.screen_logical_w > 0) return self.screen_logical_w;
        if (self.screen_width > 0) return self.physicalToLogical(self.screen_width);
        return screen_fallback_width;
    }

    fn screenLogicalHeight(self: *const Client) i32 {
        if (self.screen_logical_h > 0) return self.screen_logical_h;
        if (self.screen_height > 0) return self.physicalToLogical(self.screen_height);
        return screen_fallback_height;
    }

    /// L8-β — config 의 dock_position / width_percent / height_percent /
    /// offset_percent 를 layer-shell 의 anchor mask / set_size args / margin
    /// args 로 변환. mac `screenFrameForDock` 와 동등 시각 결과 — 4-edge anchor
    /// + size 0 + 양쪽 margin 으로 표현하고, 점유율은 margin 차이로 낸다.
    fn computeLayerLayout(self: *const Client) LayerLayout {
        return self.layoutIn(self.screenLogicalWidth(), self.screenLogicalHeight());
    }

    /// 크기가 `sw_i` x `sh_i` (논리) 인 영역 안의 배치. layer-shell 경로는 compositor 가 알려 준
    /// work-area 를 넣고 (`computeLayerLayout`), KWin 의 일반 창 경로 (#932) 는 plasmashell 에 물은
    /// 영역을 넣는다 (`placedRectIn`). 두 경로가 같은 계산을 쓰는 것이 이 함수의 일이다.
    fn layoutIn(self: *const Client, sw_i: i32, sh_i: i32) LayerLayout {
        const cfg = self.config;
        // #351 — **logical 단위로 계산한다** (layer-shell 의 native 단위).
        const sw_f: f32 = @floatFromInt(sw_i);
        const sh_f: f32 = @floatFromInt(sh_i);
        const off_pct = std.math.clamp(cfg.offset_percent, 0.0, 100.0);
        var want_w: u32 = pctToPx(sw_f, cfg.width_percent);
        var want_h: u32 = pctToPx(sh_f, cfg.height_percent);

        // #382 — `-size COLSxROWS` 는 퍼센트를 무시하고 **셀 개수**로 창을 만든다. 셀 크기는
        // 폰트에서 나오므로 renderer 가 준비된 뒤에만 유효하다 — 그 전 호출은 퍼센트로 두고,
        // 준비 후 layout 을 다시 계산할 때 이 분기가 걸린다.
        //
        // 여기 계산은 **logical 단위**다 (layer-shell 의 native 단위). 셀 크기는 physical
        // px 이라 scale 로 나눈다.
        if (self.run_opts.grid) |want| {
            // `gridSize` 가 쓰는 것과 같은 값들이다 — 그 함수의 역방향이라 같은 출처를
            // 써야 창 크기와 격자가 어긋나지 않는다.
            const cw = self.renderer.cellWidth();
            const ch = self.renderer.cellHeight();
            if (cw > 0 and ch > 0) {
                const vp = ui_metrics.viewportForGrid(
                    want.cols,
                    want.rows,
                    self.renderer.paddingPx(),
                    self.renderer.scrollbarWPx(),
                    // #506 — 탭이 늘어 탭바가 생기면 창이 그만큼 커져야 요청 격자가
                    // 유지된다. 예전에는 여기가 `0` 고정 (탭 1 개 가정) 이라, 탭을
                    // 만든 순간 탭바가 세로 공간을 먹는데 격자는 요청값 그대로여서
                    // 맨 아래 행이 창 밖으로 밀렸다. 탭 수 변화에 맞춰 이 layout 을
                    // 다시 보내는 것은 `resendLayoutForGridIfTabBarChanged` 다.
                    self.effectiveTabBarHeightPx(),
                    cw,
                    ch,
                );
                // 위 값들은 physical px 이고 layer-shell 은 logical 단위다.
                const scale_f: f32 = if (self.renderer.scale > 0.0) self.renderer.scale else 1.0;
                // `sw_f` · `sh_f` 는 화면 크기를 `@floatFromInt` 한 값이라 이미 정수다.
                // 그래서 `@min` 을 `@ceil` 안으로 넣어도 결과가 같고, 0.16 에서는
                // `@ceil` 하나가 곧 정수 변환이다.
                want_w = @ceil(@min(sw_f, @as(f32, @floatFromInt(vp.w)) / scale_f));
                want_h = @ceil(@min(sh_f, @as(f32, @floatFromInt(vp.h)) / scale_f));
            }
        }
        // #619 — 두 경로 (퍼센트 · 요청 격자) 가 끝난 뒤 **한 곳에서** 물리 픽셀 격자에 맞춘다.
        //
        // **전면 점유 축 (100 %) 은 건드리지 않는다.** "화면에 딱 붙는다" 가 더 강한 계약이고,
        // 그 축은 애초에 우리가 고를 수 있는 값이 하나뿐이다 — compositor 가 알려준 논리 화면
        // 그대로여야 붙는다. 논리 화면이 격자 위가 아닌 compositor 도 있어서 (KWin 6.7.4 · 1.7x:
        // 논리 2259x1271 → 2259 × 1.7 = 3840.3) 맞춤을 그 축에도 걸면 창이 화면 edge 에서
        // 떨어진다 — 2026-09-04 KDE 실기에서 width 100 % 인데 오른쪽에 15 px 이 남았다.
        // 그때의 소수 device 사각형은 compositor 가 정하는 것이라 우리가 없앨 수 없다 (#539 가
        // buffer 반올림으로 최선을 맞춘 자리다).
        const snap_up = self.run_opts.grid != null;
        want_w = snapWantToDeviceGrid(want_w, @intCast(@max(sw_i, 0)), self.preferred_scale, snap_up);
        want_h = snapWantToDeviceGrid(want_h, @intCast(@max(sh_i, 0)), self.preferred_scale, snap_up);
        const want_w_i: i32 = @intCast(@min(want_w, @as(u32, std.math.maxInt(i32))));
        const want_h_i: i32 = @intCast(@min(want_h, @as(u32, std.math.maxInt(i32))));
        // 점유율 100% 는 특수 분기가 필요 없다 (#351) — logical 로 계산하면
        // `want == screen` 이라 margin 이 **정확히 0** 이 된다. 이전에는 physical
        // 계산 + 버림 변환의 잔차를 없애려고 `stretch_w`/`stretch_h` 로 강제 0 을
        // 넣었고, 그 플래그가 overscan 판정에도 쓰였다. 둘 다 사라졌다.

        const a_top = zwlr_layer_surface_anchor_top;
        const a_bottom = zwlr_layer_surface_anchor_bottom;
        const a_left = zwlr_layer_surface_anchor_left;
        const a_right = zwlr_layer_surface_anchor_right;

        // dock_position 별 anchor / size / margin. 두 축 각각 stretch (full 점유)
        // / single edge anchor (percent 점유) 의 4 조합. 두 축 stretch 면 모든
        // edge anchor + size=(0, 0), 한 축 stretch 면 그 축의 opposing 두 edge +
        // 다른 축의 single edge + size=(0 / w_or_h, 0 / w_or_h). 두 축 모두
        // single edge 면 corner anchor + 명시 size + margin 으로 cross-axis 이동.
        //
        // height_percent=100 일 때 size.height=0 + 양 edge anchor (top+bottom) →
        // mac `usable_height = visibleFrame.maxY - visibleFrame.minY` 와 동등 —
        // compositor 가 다른 panel 의 exclusive zone honor 한 영역 안에서 stretch
        // (KDE Plasma 의 floating dock 등도 자동 회피). size 를 명시하면 compositor
        // 가 그대로 깔아서 dock 영역까지 침범 — Plasma 시연으로 확인된 패턴.
        // 가로/세로 양 edge 의 margin 을 *둘 다* 지정해 4-edge anchor + size=0
        // 패턴으로 보낸다. 한 축이 100% 인 케이스도 동일 — 양쪽 margin 모두 지정
        // (한 쪽은 0). 이유: size 를 명시하면 compositor 가 그 크기를 놓고 반대편
        // edge 위치를 우리 계산에 맡기지만, size=0 + 양쪽 margin 이면 surface 크기를
        // compositor 가 `screen_logical − margin_start − margin_end` 로 **자기 좌표계
        // 안에서** 계산한다. #351 이후 우리 margin 도 그 screen_logical 을 그대로 쓴
        // logical 값이라 이 식이 정수로 정확히 닫히고, 먼 edge 가 구조적으로 flush 다
        // (예전에는 physical 계산 + 버림 변환의 잔차 때문에 여기서 1px 이 어긋났고
        // overscan 으로 보정했다). 폭 차이를 *size* 가 아니라 *margin 차이* 로
        // 표현하는 게 핵심.
        const margin_h_extra = sw_i - want_w_i; // 남는 공간 (가로)
        const margin_v_extra = sh_i - want_h_i; // 남는 공간 (세로)
        // cross-axis (docked 축이 아닌 축) — 남는 공간을 offset_percent 로 분배.
        // #619 — **여백은 격자에 맞추지 않는다.** 한때 맞췄는데 (표면의 device *위치* 도 격자 위여야
        // 리샘플이 없다는 생각이었다) 두 가지가 실측으로 뒤집혔다 (2026-09-04 · KDE 6.7.4 · 1.7x ·
        // `width_percent = 50` · `offset_percent = 100`):
        //
        //   ① **창이 화면 edge 에서 떨어졌다.** 남는 공간 1129 논리 px 가 격자 (10) 로 내려가 1120 이
        //      되고 반대쪽에 9 논리 px (≈15 물리 px) 이 남았다 — `offset_percent = 100` 은 "오른쪽에
        //      붙인다" 는 뜻이라 그 여백은 곧 어긋남이다 (사용자가 화면에서 바로 알아봤다).
        //   ② **얻는 것이 없었다.** 붙인 회차의 띠 화면도 전이 행 0 개다 — buffer 크기가 목적지와
        //      맞으면 (그것이 `snapWantToDeviceGrid` 의 일) 원점의 소수부는 리샘플을 만들지 않는다.
        //
        // 애초에 맞출 수도 없다 — KWin 의 논리 화면이 격자 위가 아니므로 (2259 × 1.7 = 3840.3) edge 에
        // 붙은 창의 원점은 어떤 여백을 골라도 소수다.
        const ml = pxOffset(margin_h_extra, off_pct);
        const mr = margin_h_extra - ml;
        const mt = pxOffset(margin_v_extra, off_pct);
        const mb = margin_v_extra - mt;
        // docked 축 — 붙는 edge 는 margin 0, 반대 edge 가 남는 공간 전부.
        return switch (cfg.dock_position) {
            .top => LayerLayout{
                .anchor = a_top | a_bottom | a_left | a_right,
                .width = 0,
                .height = 0,
                .margin_top = 0,
                .margin_right = mr,
                .margin_bottom = margin_v_extra,
                .margin_left = ml,
            },
            .bottom => LayerLayout{
                .anchor = a_top | a_bottom | a_left | a_right,
                .width = 0,
                .height = 0,
                .margin_top = margin_v_extra,
                .margin_right = mr,
                .margin_bottom = 0,
                .margin_left = ml,
            },
            .left => LayerLayout{
                .anchor = a_top | a_bottom | a_left | a_right,
                .width = 0,
                .height = 0,
                .margin_top = mt,
                .margin_right = margin_h_extra,
                .margin_bottom = mb,
                .margin_left = 0,
            },
            .right => LayerLayout{
                .anchor = a_top | a_bottom | a_left | a_right,
                .width = 0,
                .height = 0,
                .margin_top = mt,
                .margin_right = 0,
                .margin_bottom = mb,
                .margin_left = margin_h_extra,
            },
        };
    }

    /// #210/#238 — preferred_scale 변경 적용. 두 scale source 의 단일 진입점:
    /// `wp_fractional_scale_v1`(KDE) 와 `wl_output` 정수 scale fallback(GNOME
    /// mutter). new_scale 은 /120 단위(120=1.0x, 240=2.0x). renderer scale 갱신
    /// + (layer 면) layout 재송신 + grid 재계산 + redraw 로 폰트·탭바·전체 chrome
    /// 을 동기 반영. xdg(GNOME)는 layer 재송신 대신 configure 가 viewport/size 를
    /// 새 scale 로 맞춘다 — wl_output scale 은 초기 bind roundtrip 에서 첫 surface
    /// configure *이전* 에 도착하므로 첫 frame 부터 올바른 크기.
    fn applyScaleChange(self: *Client, new_scale: u32, source: []const u8) !void {
        if (new_scale == 0 or new_scale == self.preferred_scale) return;
        self.preferred_scale = new_scale;
        log.appendLineVerbose("wayland", "scale preferred={d}/120 (≈{d}.{d:0>2}x) source={s}", .{
            new_scale,
            new_scale / 120,
            (new_scale * 100 / 120) % 100,
            source,
        });
        // #631 — **배율이 바뀌면 논리 화면 크기도 바뀐다** (compositor 의 논리 화면 = 물리 ÷ 배율).
        // #351 의 work-area latch 는 한 번만 받으므로, 그대로 두면 이 함수가 **옛 배율 기준의
        // 논리 화면**으로 layout 을 다시 계산해 보낸다. latch 를 버리는 `applyScreenDimsChange` 는
        // `wl_output.mode` (물리 해상도) 와 basis output 전환에서만 불렸고 — 배율만 바뀌는 경로가
        // 빠져 있었다 (`xdg_output` 도 bind 하지 않아 다른 갱신 경로가 없다).
        //
        // 2026-09-05 실측 (KDE 6.7.4 · `width_percent = 50`): 1.7 에서 뜬 창의 latch 는 2259 다.
        // 사용자가 배율을 1.6 으로 바꾸면 논리 화면이 2400 이 되는데, 우리는 옛 2259 로 계산한
        // 여백 1129 를 그대로 보내 compositor 가 `2400 − 1129 = 1271` 을 준다 — **50 % 요청이
        // 53 % 로 뜬다** (사용자가 "너비가 늘어났다" 로 알아봤다). 새로 띄운 창은 그 배율로 latch
        // 하므로 정상이라, 증상이 "배율을 바꾼 그때 켜져 있던 창" 에만 남는 것도 이 때문이다.
        //
        // 배율이 실제로 달라졌을 때만 버린다 — boot 는 배율 event 가 첫 configure 보다 **먼저**
        // 오는 compositor 도 있고 (KWin 실측), 방금 그 배율로 받은 latch 를 버리면 첫 layout 이
        // fallback 추정을 쓴다.
        if (self.screen_logical_w != 0 and self.screen_logical_scale != new_scale) {
            // 순서 주의 — latch 를 **먼저** 버려야 아래 layout 재송신이 옛 work-area 를 안 쓴다
            // (`applyBasisOutput` 이 같은 순서다). `caller_resends_layout = true` 는 이 함수가
            // 아래에서 다시 보내기 때문이다.
            try self.applyScreenDimsChange("preferred_scale", true);
        }
        // #619 — **buffer 크기를 새 배율로 다시 계산한다.** compositor 는 우리가 요청한 논리
        // layout 이 그대로면 configure 를 다시 보내지 않는다 (배율이 바뀌어도 논리 크기는
        // 안 바뀌므로 흔한 경우다 — `height_percent = 100` 이 늘 그렇다). 그런데 buffer
        // 크기는 configure 핸들러에서만 계산해 왔으니, 그 경우 buffer 가 옛 배율의 물리
        // 크기로 남고 viewport 목적지 (논리) 는 새 배율의 물리 크기를 뜻하게 되어
        // compositor 가 옛 buffer 를 늘려 그린다.
        //
        // 2026-09-04 실측 (Hyprland 0.56.2 · 1.25x · height_percent 50 → 논리 864):
        // 앱은 셀 25 px 로 그렸는데 화면의 띠 한 칸 (3 셀) 이 93 px 였다 — 75 px 를
        // 1.25 배 늘린 값이다. 격자 맞춤 (#619 첫 수정) 이 논리 크기를 바꾸는 회차에서는
        // 새 configure 가 와서 가려졌고, 이미 격자 위였던 회차에서만 드러났다.
        if (self.layer_surface_id != 0 and self.last_configure_w_logical > 0 and self.last_configure_h_logical > 0) {
            self.pending_width = self.logicalToPhysicalSize(self.last_configure_w_logical);
            self.pending_height = self.logicalToPhysicalSize(self.last_configure_h_logical);
            self.applyPendingSize();
            log.appendLineVerbose("wayland", "buffer resized for scale {d}/120 from last configure (logical {}x{} → {}x{})", .{
                new_scale,
                self.last_configure_w_logical,
                self.last_configure_h_logical,
                self.window_width,
                self.window_height,
            });
        }
        // #932 — KWin 의 일반 창은 크기를 우리가 정한다.
        if (self.plasma_surface_id != 0) {
            if (!self.configured) {
                // 아직 뜨기 전이다 — KWin 은 새 창의 배율을 첫 configure 보다 먼저 보낸다
                // (`XdgToplevelWindow::sendRoleConfigure`). 만들 때 쓴 배율이 낡았으니 자리와 크기를
                // 새 배율로 다시 계산한다 (격자 맞춤이 배율을 탄다, #619). 자리는 첫 그림의 commit 에
                // 함께 적용된다.
                try self.sendPlacedGeometry();
            } else {
                // 떠 있는 창 — 논리 크기는 그대로고 buffer 만 새 배율로 다시 만든다.
                self.setPlacedLogicalSize(self.placed_logical_w, self.placed_logical_h);
            }
        }
        // renderer scale apply — paint 가 1x layout 그리면 큰 buffer 안 작은
        // content (#210). 실패해도 default scale 로 진행.
        const renderer_scale_applied = blk: {
            self.rebuildRendererFonts(self.font_size.spec(), new_scale) catch |err| {
                log.appendLine("wayland", "renderer rebuildFonts failed: {s} — keeping default scale", .{@errorName(err)});
                break :blk false;
            };
            break :blk true;
        };
        // dialog surface가 map된 뒤 preferred_scale이 도착할 수 있다. font만
        // 바꾸고 1x 요청 폭을 유지하면 본문이 불필요하게 더 wrap되므로 dialog
        // role의 size/margin도 같은 scale에서 다시 요청한다 (#306).
        if (renderer_scale_applied and self.dialog.surface_id != 0) {
            try self.sendDialogSurfaceLayout(source);
        }
        // layer surface 재송신 + grid 재계산. layer 없으면(xdg/GNOME) skip —
        // configure 가 viewport/size 처리. boot 중 dialog 가 main 이전이면 main skip.
        if (self.layer_surface_id != 0) {
            // boot 중 preferred_scale 도착이면 여기서 실제 layout 이 나간다. 뒤이어
            // settleInitialLayout 도 한 번 더 보내지만 double-buffered commit 이라
            // idempotent (#336).
            try self.sendLayerSurfaceLayout(false);
        }
        if (self.session != null) try self.ensureSessionGrid();
        self.requestRedraw();
    }

    /// renderer 폰트를 다시 만들고 (`rebuildFonts`) 그 폰트에 묶인 것을 정리한다. 배율 변경
    /// (`applyScaleChange`) 과 글자 크기 단축키 (#693 `handleFontSize`) 가 같이 쓴다. 실패하면
    /// renderer 는 그대로고 아무것도 비우지 않는다.
    fn rebuildRendererFonts(self: *Client, terminal_font: font_spec.Spec, scale_num: u32) !void {
        try self.renderer.rebuildFonts(self.allocator, terminal_font, scale_num, fractional_scale_denominator);
        // #277 S2-4 — 폰트를 새 크기로 다시 raster 했으므로 GL atlas 의 캐시는
        // 이제 이전 크기의 그림을 가리킨다. 비우지 않으면 크기가 바뀐 뒤에도
        // 옛 크기 글리프가 계속 나온다 (캐시 키는 codepoint / glyph_index 라 크기를
        // 구분하지 않는다).
        if (self.gl_atlas_store) |*atlas| atlas.invalidate();
        // #368 — dialog 가 떠 있는 동안 폰트를 다시 만들면 `rebuildFonts` 가 dialog 폰트를
        // 버린다 (지연 생성 정책). 그 상태로 다시 그리면 탭 폰트로 떨어지므로, 열려
        // 있을 때만 즉시 다시 만든다.
        if (self.dialog.surface_id != 0) self.renderer.ensureDialogFonts(self.allocator);
    }

    /// #356 — **화면 dims 가 바뀌었을 때의 처리를 모아 둔 단일 지점.** 출처가 둘이다:
    ///   (1) 같은 output 의 mode 변경 — `handleOutputEvent` 의 `wl_output.mode`
    ///   (2) basis output 전환으로 dims 가 달라짐 — `applyBasisOutput`
    /// 규칙이 두 곳으로 갈리지 않게 여기 하나로 모은다 (AGENTS.md single definition).
    ///
    /// `caller_resends_layout` — 호출측이 직후에 layout 을 다시 보낼 예정이면 true.
    /// `applyBasisOutput` 의 scale 동기(`applyScaleChange`)가 그 경우다 — 여기서 한 번
    /// 더 보내면 같은 내용이 두 번 나간다.
    ///
    /// 호출 순서 주의 — `applyBasisOutput` 은 **scale 동기보다 먼저** 이 helper 를
    /// 불러야 한다. 아래 ①이 latch 를 버려야 뒤따르는 `applyScaleChange` 의 layout
    /// 재송신이 stale work-area 를 쓰지 않는다.
    fn applyScreenDimsChange(self: *Client, source: []const u8, caller_resends_layout: bool) !void {
        // ① #351 이 latch 한 work-area 는 옛 화면 크기 기준이라 버린다. 새 값은 다음
        //    초기 안전 commit 의 configure 가 채운다(`initial_safe_pending` 경로).
        //    그 사이의 layout 계산은 physical → logical 추정 fallback 을 쓴다.
        self.screen_logical_w = 0;
        self.screen_logical_h = 0;
        self.screen_logical_scale = 0;
        // ② #241 판정 보정 — compositor 가 stale margin 으로 폭 0 을 계산해 `closed` 를
        //    보내면, 그 `closed` 는 **같은 dispatch batch** 안에 있다 (KWin 실기: mode /
        //    closed / drainQuitRequest 가 같은 ms). topology 플래그를 안 세우면 main
        //    loop 의 판정이 사용자 Alt+F4 로 오해해 "해상도만 바꿨는데 종료 확인
        //    다이얼로그" 가 뜬다. 이 플래그는 batch-local 이라 iteration 끝에서 clear
        //    되므로 다음의 *진짜* Alt+F4 를 오염시키지 않는다.
        self.output_topology_pending = true;
        log.appendLineVerbose("wayland", "screen dims changed ({s}) — work-area latch dropped + topology pending (#356)", .{source});
        // ③ mapped + visible layer surface — in-place 재송신은 sway 1.7(wlroots 0.15)
        //    이 다음 전역 arrange 까지 시각 반영하지 않으므로 #241 의 seamless 재생성
        //    (create-before-destroy, 깜빡임 없음) 으로 간다. 신규 map 은 모든
        //    compositor 가 즉시 정확히 배치하고, 그 새 surface 의 초기 안전 commit 이
        //    돌아오는 configure 에서 ①이 비운 latch 가 새 값으로 다시 채워진다(#351).
        //    직접 호출 금지(내부 configure pump 가 reentrant) — 예약만 하고 main loop
        //    의 `drainOutputRecreate` 가 dispatch 밖에서 처리한다 (#241 / #295 동일).
        if (self.layer_surface_id != 0 and self.mapped and !self.surface_hidden) {
            self.pending_output_recreate = true;
            log.appendLineVerbose("wayland", "screen dims changed while mapped — seamless recreate scheduled (#356)", .{});
            return;
        }
        // ④ 그 외 — in-place 재계산으로 충분.
        //    · 미mapped(첫 configure 전) / hidden 중 shell 객체가 정리된 상태:
        //      다음 show 의 createShellObjects 가 새 latch 를 받는다.
        //    · xdg-shell(GNOME / Cinnamon): 보낼 layout 이 없다 — 크기는 compositor 의
        //      xdg configure 가 준다. grid / redraw 만 맞춘다.
        if (caller_resends_layout) return;
        if (self.layer_surface_id != 0) try self.sendLayerSurfaceLayout(false);
        if (self.session != null) try self.ensureSessionGrid();
        self.requestRedraw();
    }

    /// L8-β / #295 — wl_output 의 mode (current flag) / scale 처리. geometry /
    /// done / transform 은 미사용(일반 monitor default 0 가정).
    /// #295: 이벤트는 해당 output 의 slot 에 기록하고, 그 output 이 현재 기준
    /// (`basisOutputObjectId`) 일 때만 screen dims / 앱 scale 에 반영.
    /// #238 — `wl_output.scale`(정수) 는 `wp_fractional_scale_v1` 미advertise 환경
    /// (GNOME mutter / Cinnamon muffin) 의 scale source fallback. fractional manager
    /// 가 advertise 된 환경(KDE)은 그쪽이 우선이라 wl_output scale 을 무시한다.
    fn handleOutputEvent(self: *Client, slot: *OutputSlot, opcode: u16, payload: []const u8) !void {
        const is_basis = slot.object_id == self.basisOutputObjectId();
        switch (opcode) {
            wl_output_event_mode => {
                if (payload.len < 16) return;
                const flags = readU32(payload[0..4]);
                if ((flags & wl_output_mode_flag_current) == 0) return;
                const new_width = readI32(payload[4..8]);
                const new_height = readI32(payload[8..12]);
                const new_refresh_millihz = readI32(payload[12..16]);
                // #356 — **이전 값과 비교해 실제 dims 변경만** 처리한다. 세 가지가
                // 걸러진다:
                //  - boot 첫 mode event: `slot.width` 초기값이 0 이라 "변경" 이 아니다.
                //    이 가드가 없으면 부팅마다 surface 재생성이 걸린다.
                //  - refresh rate 만 바뀐 mode: w/h 가 같아 자연히 no-op.
                //  - compositor 가 같은 값을 다시 보내는 경우: 마찬가지로 no-op.
                // (Windows 의 `WM_DISPLAYCHANGE` 도 lParam 해상도를 캐시해 같은 방식으로
                //  spurious broadcast 를 거른다 — `window.zig` 의 `last_display_w/h`.)
                const had_dims = slot.width > 0 and slot.height > 0;
                const dims_changed = had_dims and (new_width != slot.width or new_height != slot.height);
                slot.width = new_width;
                slot.height = new_height;
                slot.refresh_millihz = new_refresh_millihz;
                if (is_basis) {
                    self.screen_width = slot.width;
                    self.screen_height = slot.height;
                    self.logBasisDisplayTiming(slot);
                }
                log.appendLineVerbose("wayland", "output mode object_id={} width={} height={} refresh={} basis={} dims_changed={}", .{
                    slot.object_id,
                    slot.width,
                    slot.height,
                    slot.refresh_millihz,
                    is_basis,
                    dims_changed,
                });
                // #356 — 기준 output 의 해상도가 실제로 바뀐 경우에만 재계산. 이 분기가
                // 없던 게 이슈의 원인이었다 — `applyBasisOutput` 의 `dims_changed` 는
                // basis 가 *다른 output 으로 바뀔 때만* 불리므로 같은 output 의 mode
                // 변경은 어디서도 처리되지 않았다.
                if (is_basis and dims_changed) {
                    try self.applyScreenDimsChange("wl_output.mode", false);
                }
            },
            wl_output_event_scale => {
                if (payload.len < 4) return;
                const factor = readI32(payload[0..4]);
                if (factor < 1) return;
                slot.scale = factor;
                // fractional manager 가 있으면 그쪽이 source of truth → 무시.
                if (self.fractional_scale_manager_id != 0) return;
                if (!is_basis) return;
                const new_scale: u32 = @as(u32, @intCast(factor)) * fractional_scale_denominator;
                try self.applyScaleChange(new_scale, "wl_output");
            },
            // geometry / done / transform 은 미사용.
            else => {},
        }
    }

    /// #295 — entered 집합에서 basis 로 쓸 output 을 안정적으로 고른다. batch 종료
    /// 후 drainSurfaceOutputs 가 호출. 규칙 (진동 방지 우선):
    ///   1. 현재 basis 가 여전히 걸쳐있으면 그대로 유지 (surface 가 인접 output
    ///      경계에 flush 라 양쪽에 걸쳐도 basis 를 안 뒤집는다).
    ///   2. 아니면 build 기준(첫 bind output_id)이 걸쳐있으면 그것.
    ///   3. 아니면 걸쳐있는 첫 output.
    ///   4. 아무 데도 안 걸쳐있으면 null → 호출측이 현재 basis 유지.
    fn pickBasisOutput(self: *Client) ?u32 {
        if (self.current_output_object_id != 0) {
            if (self.findOutputSlot(.{ .object_id = self.current_output_object_id })) |s| {
                if (s.entered) return self.current_output_object_id;
            }
        }
        if (self.output_id != 0) {
            if (self.findOutputSlot(.{ .object_id = self.output_id })) |s| {
                if (s.entered) return self.output_id;
            }
        }
        for (&self.outputs) |*s| {
            if (s.object_id != 0 and s.entered) return s.object_id;
        }
        return null;
    }

    /// #295 — dispatch batch 종료 후 entered 집합을 보고 basis 를 재선택 (main loop
    /// drain). enter/leave 마다 즉시 반응하지 않는 이유는 위 field 주석 참고 —
    /// sway/wlroots 의 양쪽-enter 진동을 막는 핵심.
    fn drainSurfaceOutputs(self: *Client) !void {
        if (!self.surface_outputs_dirty) return;
        self.surface_outputs_dirty = false;
        const basis = self.pickBasisOutput();
        var entered_buf: [64]u8 = undefined;
        var w: usize = 0;
        for (&self.outputs) |*s| {
            if (s.object_id != 0 and s.entered) {
                if (std.mem.print(entered_buf[w..], "{} ", .{s.object_id})) |written| {
                    w += written.len;
                } else |_| {}
            }
        }
        log.appendLineVerbose("wayland", "drainSurfaceOutputs entered=[{s}] current={} picked={} (#295)", .{
            entered_buf[0..w], self.current_output_object_id, basis orelse 0,
        });
        const chosen = basis orelse {
            // 안 걸침 → 현 basis 유지.
            //
            // #932 — KWin 의 일반 창이 어느 모니터에도 걸치지 않는다 — 떠 있던 모니터가 빠졌다.
            // KWin 은 앱이 자리를 정한 창을 옮겨 주지 않는다 (`XdgToplevelWindow::isPlaceable` 이
            // false 라 `Window::checkWorkspacePosition` 이 건너뛴다). 그대로 두면 창이 화면 밖에서
            // 키보드를 받는다. 사용자가 이 창에서 일하던 중이면 남은 모니터에 다시 놓는다
            // (`drainOutputRecreate` — 모니터가 하나도 없으면 돌아올 때까지 미룬다, #859).
            //
            // 포커스가 없었으면 그대로 둔다. 다시 놓으면 KWin 이 새 창을 활성화해 (포커스 뺏기 방지가
            // 낮음 이하일 때) 사용자가 일하던 창에서 포커스를 가져온다. 다음 hotkey 가 지금 모니터에
            // 새로 띄운다 (`raisePlacedToplevel`). layer-shell 창은 compositor 가 `closed` 를 보내
            // 같은 길로 온다 (#241).
            if (self.plasma_surface_id != 0 and self.mapped and self.last_keyboard_focus_surface_id == self.surface_id) {
                self.pending_output_recreate = true;
                log.appendLine("wayland", "placed toplevel left every output while focused — placing it again (#932)", .{});
            }
            return;
        };
        if (chosen == self.current_output_object_id) return; // 변화 없음
        try self.applyBasisOutput(chosen);
    }

    /// #295 — 선택된 basis output 으로 전환. compositor 는 output=NULL layer surface
    /// 를 focused output 에 놓으므로 소환된 모니터가 계산 기준과 달라질 수 있고,
    /// wl_surface.enter 집합이 그 유일한 신호. 전환 후 mode/scale 이 기존 기준과
    /// 다르면 screen dims + scale 재동기 + layout 재송신/재생성 + grid 재계산 —
    /// mixed-monitor 크기/선명도 증상의 해소 지점.
    fn applyBasisOutput(self: *Client, output_object_id: u32) !void {
        const slot = self.findOutputSlot(.{ .object_id = output_object_id }) orelse {
            log.appendLineVerbose("wayland", "basis output unknown object_id={} — ignored (#295)", .{output_object_id});
            return;
        };
        self.current_output_object_id = output_object_id;
        // mode event 이전이면 보류 — 도착 시 handleOutputEvent 가 basis 로 반영.
        if (slot.width <= 0 or slot.height <= 0) return;
        self.logBasisDisplayTiming(slot);
        const dims_changed = slot.width != self.screen_width or slot.height != self.screen_height;
        self.screen_width = slot.width;
        self.screen_height = slot.height;
        log.appendLineVerbose("wayland", "basis output object_id={} {}x{} scale={} dims_changed={} (#295)", .{
            output_object_id,
            slot.width,
            slot.height,
            slot.scale,
            dims_changed,
        });
        // scale 동기 — fractional manager 있으면 per-surface `preferred_scale` 이
        // source of truth (output 이동 시 compositor 가 새 preferred_scale 을
        // 발신하고 그 handler 가 relayout). 없으면 이 output 의 정수 scale 적용.
        //
        // #356 — 여기서는 *바뀌는지 판정만* 하고 적용은 dims 처리 뒤로 미룬다. 이유는
        // 두 가지다: (1) `applyScreenDimsChange` 가 latch 를 버려야 `applyScaleChange`
        // 의 layout 재송신이 stale work-area 를 쓰지 않는다, (2) 재생성 경로도 갱신된
        // scale 로 layout 을 계산해야 하는데 재생성 자체는 main loop 의
        // `drainOutputRecreate` 라 어차피 이 뒤에 일어난다.
        const pending_scale: ?u32 = blk: {
            if (self.fractional_scale_manager_id != 0) break :blk null;
            const new_scale: u32 = @as(u32, @intCast(@max(slot.scale, 1))) * fractional_scale_denominator;
            break :blk if (new_scale != self.preferred_scale) new_scale else null;
        };
        // #356 — 화면 dims 변경 처리는 `wl_output.mode` 경로와 **같은 helper** 로 간다.
        // scale 을 곧 적용할 예정이면 helper 의 in-place 재송신은 생략한다 (아래
        // applyScaleChange 가 같은 일을 한다).
        if (dims_changed) try self.applyScreenDimsChange("basis output 전환", pending_scale != null);
        // applyScaleChange 가 renderer scale + layout 재송신 + grid 재계산 + redraw 를
        // 모두 처리한다.
        if (pending_scale) |new_scale| try self.applyScaleChange(new_scale, "wl_output/enter");
    }

    fn logBasisDisplayTiming(self: *Client, slot: *const OutputSlot) void {
        if (slot.refresh_millihz <= 0) return;
        if (self.logged_display_timing_output_id == slot.object_id and
            self.logged_display_timing_millihz == slot.refresh_millihz) return;

        self.logged_display_timing_output_id = slot.object_id;
        self.logged_display_timing_millihz = slot.refresh_millihz;
        log.logDisplayTiming(@as(f64, @floatFromInt(slot.refresh_millihz)) / 1000.0);
    }

    /// #336 — 초기 안전 commit(createLayerSurface 의 4-edge span) 후 실제 config
    /// layout 을 보내기 전에, compositor 의 preferred_scale 이 도착하길 최대 100ms
    /// 대기한다. 이 대기가 없으면 첫 실제 layout 이 scale=1.0 로 계산돼 낮은
    /// height_percent + fractional 환경에서 유효 높이가 음수가 되고 surface 가 closed 된다.
    ///
    /// wp_fractional_scale_manager_v1 미advertise 환경(GNOME xdg / non-fractional
    /// wlroots)은 preferred_scale 이 default 120(1.0x, no-op 변환)으로 이미 정확하니
    /// 대기 없이 즉시 실제 layout 을 보낸다. (KWin 은 layer role + 첫 commit 이후에야
    /// preferred_scale 을 보내므로 "commit 없이 기다리기"는 불가 — 초기 안전 commit 이
    /// output 배정을 먼저 트리거해야 한다.)
    ///
    /// 실측(#336 로그): preferred_scale 은 첫 commit 과 같은 ms 에 도착 — 실제 대기는
    /// roundtrip 수 ms 수준이고 100ms 는 안전 상한. 상한 초과 시엔 현재 scale 로 실제
    /// layout 을 보내고(fallback), map 전 closed 는 bringUpInitialSurface 가 destroy+재생성.
    fn settleInitialLayout(self: *Client) !void {
        if (self.layer_surface_id == 0) return; // xdg-shell(GNOME) 경로 — 무관.
        if (self.fractional_scale_manager_id == 0) {
            // fractional 미advertise — scale 확정 불필요, 즉시 실제 layout.
            try self.sendLayerSurfaceLayout(false);
            return;
        }
        // #336 — preferred_scale 도착은 실측 <0.14ms(첫 commit 과 사실상 동시 — KWin
        // Plasma 6, 1.7x fractional 에서 7/7 회 28~137us)라 정상 boot 는 첫 poll 에서
        // 즉시 확정된다. 상한은 event 가 아예 안 오는 극단에서만 걸리고 그땐 (b) 재생성
        // 이 받는다. 실측 근거로 10ms(도착의 ~70배 여유). poll 도 2ms 로 짧게 — 상한이
        // 기본 frame poll(16ms)보다 작아 극단에서 첫 poll 한 번이 상한을 넘겨버리지 않도록.
        const settle_budget_ns: u64 = 10 * std.time.ns_per_ms;
        const settle_poll_ms: i32 = 2;
        var timer: Timer = .start(self.rt);
        while (!self.preferred_scale_received and !self.init_layer_closed and timer.read() < settle_budget_ns) {
            try self.pollAndDispatch(settle_poll_ms);
        }
        if (self.init_layer_closed) return; // boot 루프가 destroy+재생성으로 처리.
        if (!self.preferred_scale_received) {
            log.appendLine("wayland", "preferred_scale not received within 10ms — layout at current scale={d}/120 (#336)", .{self.preferred_scale});
        }
        // 도착 케이스: applyScaleChange 가 이미 실제 layout 을 보냈을 수 있으나(값이
        // 바뀐 경우), 120→120 no-op 이면 미송신이므로 여기서 보장 송신(idempotent).
        //
        // #351 — 초기 안전 commit 의 configure 가 아직 안 왔으면 이 송신은 보류되고,
        // 뒤이은 waitForConfigure 가 그 configure 를 받아 work-area 를 latch 한 뒤
        // continuation 이 보낸다. 실측(KWin Plasma 6): 그 configure 는 초기 안전
        // commit 과 거의 동시에 socket 에 도착해 있으므로 boot 지연이 없다 — 기존에
        // 관측된 63ms 간격은 compositor 지연이 아니라 그 사이의 renderer.rebuildFonts
        // (font chain 재빌드) 이 socket 을 안 읽은 시간이었다.
        try self.sendLayerSurfaceLayout(false);
    }

    fn waitForConfigure(self: *Client) !void {
        while (!self.configured) {
            // #336 — map 전 closed 는 boot 재시도 신호. quit(pending_quit_request)이
            // 아니라 여기서 빠져나가 bringUpInitialSurface 가 destroy+재생성한다.
            if (self.init_layer_closed) return error.InitLayerClosed;
            try self.readAndDispatch();
        }
    }

    /// #336 — boot 첫 표시 시퀀스. createShellObjects 의 초기 안전 commit(4-edge
    /// span) → preferred_scale 대기(settleInitialLayout) → 실제 config layout →
    /// configure 를 한 세트로 돌린다. 첫 frame(map) 전에 layer-surface 가 closed
    /// 되면(첫 실제 layout 이 잘못 나가 compositor 가 거부한 극단) quit 이 아니라
    /// destroy + 재생성으로 재시도하고, 상한(3회)을 넘기면 정직하게 안내(showError,
    /// host overlay 또는 stderr fallback) 후 실패를 반환한다. (a)가 정상 동작하면
    /// 재시도 분기는 거의 타지 않는 순수 안전망이다.
    /// 창을 처음 띄운다 — 창 · 첫 configure · 터미널 세션 · 첫 그림 · (sway) 위치. 시작할 때와
    /// `auto_start_hidden` 의 첫 show 가 **이 함수 하나**를 쓴다.
    ///
    /// 예전에는 첫 show 가 `createShellObjects` 만 하고 세션 생성을 configure 처리기에 맡겼다.
    /// 그 처리기가 창 방식 (layer-shell · `xdg_toplevel`) 마다 따로라, `8d62efb` 가 layer-shell
    /// 쪽만 고친 뒤로 sway (`xdg_toplevel`, #454) 에서 같은 증상이 남았다 — 창은 토글되는데 셸이
    /// 없어 비어 있었다 (2026-10-18 실제 sway 세션, #760). 숨김 시작은 보통 시작을 미룬 것뿐이라
    /// 같은 길을 타게 했다. configure 처리기는 이제 이미 있는 세션의 크기만 맞춘다.
    const InitialShow = enum { boot, first_toggle };
    fn showInitialWindow(self: *Client, comptime phase: InitialShow) !void {
        const logPhase = if (phase == .boot) logBootElapsed else logShowElapsed;
        try self.bringUpInitialSurface();
        logPhase(self, "first configure");
        try self.ensureSessionGrid();
        logPhase(self, "session+PTY");
        _ = try self.redraw();
        logPhase(self, "first frame");

        log.appendLine("linux", "Wayland terminal window mapped", .{});
        // #454 — sway 는 크기를 `for_window` 가 잡고 **위치는 map 후**에 준다
        // (`sway_ipc.moveWindowIfSway` 주석). gate 는 `is_sway` (peer PID 비교) —
        // 함수 내부의 SWAYSOCK 존재 확인만 믿으면 stale 변수가 남은 세션에서
        // 무의미한 IPC 가 나가고, 응답 없는 소켓이면 map 직후 hang 이다.
        if (self.is_sway) sway_ipc.moveWindowIfSway(self.rt, self.allocator, self.config);
    }

    fn drainInitialShow(self: *Client) void {
        if (!self.pending_initial_show) return;
        self.pending_initial_show = false;
        self.initial_show_running = true;
        defer self.initial_show_running = false;
        self.showInitialWindow(.first_toggle) catch |err| {
            log.appendLine("toggle", "first window (auto_start_hidden) failed: {s}", .{@errorName(err)});
            return;
        };
        log.appendLine("toggle", "show — first window (auto_start_hidden)", .{});
    }

    fn bringUpInitialSurface(self: *Client) !void {
        const max_attempts: u8 = 3;
        var attempt: u8 = 0;
        while (true) {
            attempt += 1;
            try self.createShellObjects();
            self.logBootElapsed("createShellObjects");
            try self.settleInitialLayout();
            self.waitForConfigure() catch |err| switch (err) {
                error.InitLayerClosed => {
                    log.appendLine("input", "main layer-surface closed before first map (attempt {d}/{d}) — destroy + recreate, NOT quit (#336)", .{ attempt, max_attempts });
                    try self.destroyShellObjects();
                    self.init_layer_closed = false;
                    if (attempt >= max_attempts) {
                        dialog_mod.showError(self.rt, messages.startup_layer_unmappable_title, messages.startup_layer_unmappable_msg);
                        return error.MainSurfaceUnmappable;
                    }
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    fn allocId(self: *Client) u32 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    // fractional scaling 변환. 우리 코드 내부 단위 = physical pixel. compositor
    // 와 I/O 시 logical 단위로 변환 / 역변환. KDE Plasma 6 의 170% 환경에서
    // preferred_scale=204 (= 120×1.7) → logical × 204 / 120 = physical.
    // fallback (advertise 안 된 compositor): preferred_scale=120 → no-op.
    //
    // **좌표와 크기는 반올림 규칙이 다르다.** 하나로 합치지 않는다 — 아래 두
    // 함수의 주석이 각각 이유를 적는다.

    /// **좌표** (포인터 위치) 전용 변환.
    ///
    /// `wl_fixed` (24.8 고정소수점) 를 논리 정수로 **먼저 자르지 않는다.** 자른 뒤에
    /// 배율을 곱하면 버린 소수부 × 배율만큼 (1.7x 에서 최대 2 px) 항상 작아지는 쪽으로
    /// 치우쳤다 (#552). 고정소수점 상태에서 곱하고 마지막에 한 번만 내린다.
    ///
    /// 내림인 것은 크기와 달리 **의도한 것**이다 — 좌표는 "이 점이 몇 번 픽셀 안에
    /// 있는가" 라서, 반올림하면 히트테스트가 반 픽셀 밀린다. 크기 (`logicalToPhysicalSize`)
    /// 쪽이 반올림인 이유는 그쪽 주석에 있다.
    fn fixedLogicalToPhysicalPx(self: *const Client, fixed: i32) i32 {
        return physicalPxForFixedLogical(fixed, self.preferred_scale);
    }

    /// **크기** (buffer / surface 크기) 전용 변환 — 위 좌표용과 반올림 규칙이 다르다.
    ///
    /// `fractional-scale-v1` 은 버퍼 크기를 *"surface 크기 × 배율, 0 에서 먼 쪽으로
    /// 반올림"* 으로 규정한다 (protocol description: *"the size is rounded halfway
    /// away from zero"*). 내림하면 버퍼가 compositor 의 목적지 사각형보다 최대 1 px
    /// 짧아지고, compositor 가 그 축으로 창 전체를 늘려 **글자까지 번진다** (#539 —
    /// scale 1.7 · 논리 높이 735 에서 1249.5 를 1249 로 버려 발생).
    ///
    /// 어긋남은 소수부가 0.5 이상일 때만 생기므로 배율과 창 크기의 조합에 따라
    /// 나타났다 사라진다 — "이 배율에서는 괜찮더라" 로 판정하면 안 된다.
    fn logicalToPhysicalSize(self: *const Client, logical: i32) i32 {
        return physicalSizeForLogical(logical, self.preferred_scale);
    }

    fn physicalToLogical(self: *const Client, physical: i32) i32 {
        const num: i32 = @intCast(self.preferred_scale);
        const den: i32 = @intCast(fractional_scale_denominator);
        // fractional scale 환경의 logical 추정 — `preferred_scale / 120` 비율
        // 로 physical → logical. 단 KWin 내부의 정확한 screen_logical 과 round
        // 정책 차이로 1px 오차 가능 — fallback 용. xdg-output-unstable-v1 의
        // `logical_size` event 가 와서 `screen_logical_*` 이 채워지면 layout
        // 계산은 그 정확한 값을 직접 사용 (이 함수 미사용).
        if (physical <= 0) return 0;
        return @divFloor(physical * den, num);
    }

    /// dialog surface 요청은 계산한 physical content보다 작아지면 마지막 glyph가
    /// 잘릴 수 있으므로 positive ceil을 쓴다. configure의 `logicalToPhysicalSize`와
    /// 짝을 이뤄 요청한 buffer 크기를 보존한다 (#306). 그쪽이 내림에서 반올림으로
    /// 바뀌어도(#539) 보존은 유지된다 — 반올림은 내림보다 작아지지 않는다.
    fn physicalToLogicalCeil(self: *const Client, physical: i32) i32 {
        if (physical <= 0) return 0;
        const num: i64 = @intCast(self.preferred_scale);
        const den: i64 = fractional_scale_denominator;
        const value: i64 = @intCast(physical);
        return @intCast(@divFloor(value * den + num - 1, num));
    }

    fn applyPendingSize(self: *Client) void {
        if (self.pending_width > 0) self.window_width = @max(self.pending_width, min_width);
        if (self.pending_height > 0) self.window_height = @max(self.pending_height, min_height);
    }

    fn requestRedraw(self: *Client) void {
        self.gate.request();
    }

    fn maybeRedraw(self: *Client) !void {
        if (!self.gate.open) return;
        // #473 · #481 ② — Windows · macOS 의 frame tick 과 같은 자리다. Linux 는 tick 을
        // 기다리지 않고 **같은 poll 반복에서 바로** 그리므로 이 값이 0 에 가까워야 한다 —
        // 그래서 이 host 가 계측 자체의 대조군이 된다 (#473 본문 표).
        perf.noteFrameTick();
        // 그리기 시작할 때 닫고, 못 그렸으면 (숨김 · configure 전 · frame callback 대기 ·
        // 버퍼 상한 · GL 실패) 다시 연다. 그리는 도중의 요청은 닫은 뒤에 열려 남는다.
        self.gate.begin();
        errdefer self.gate.notDrawn();
        if (!try self.redraw()) self.gate.notDrawn();
    }

    fn gridSize(self: *const Client) struct { cols: u16, rows: u16 } {
        const cw = self.renderer.cellWidth();
        const ch = self.renderer.cellHeight();
        const pad = self.renderer.paddingPx();
        const tab_bar_h = self.effectiveTabBarHeightPx();
        return .{
            // #350 — 열 수는 공통 `ui_metrics.terminalCols` (좌우 padding +
            // scrollbar 자리 차감). 이전에는 scrollbar 를 안 빼서 마지막 열이
            // scrollbar 와 겹쳤다.
            .cols = ui_metrics.terminalCols(self.window_width, pad, self.renderer.scrollbarWPx(), cw),
            // #352 — 행 수도 공통 `ui_metrics.terminalRows`. L12-α — 상단 tab bar
            // 영역만큼 grid height 축소. 단일 탭이면 `effectiveTabBarHeightPx` 가
            // 0 → 탭바 자리 안 띄움 (#127, mac / Win 동등).
            .rows = ui_metrics.terminalRows(self.window_height, tab_bar_h, pad, ch),
        };
    }

    /// 현재 세션 탭 수 기준 탭바 픽셀 높이. `Renderer.tabBarHeightPx(count)`
    /// 가 count < 2 시 0 반환 (#127, mac `tabBarHeightPx` / Win
    /// `effectiveTabBarHeight` 동등). 세션 미초기화면 count = 0 으로 자연 0.
    /// #483 4b — pane 격자 계산 입력. `gridSize` 가 쓰는 값에 분할선 두께를 더한 것.
    fn paneMetrics(self: *const Client) pane_layout.Metrics {
        return .{
            .cell_w = self.renderer.cellWidth(),
            .cell_h = self.renderer.cellHeight(),
            .pad = self.renderer.paddingPx(),
            .scrollbar_w = self.renderer.scrollbarWPx(),
            .separator_w = @intFromFloat(ui_metrics.linePx(ui_metrics.PANE_SEPARATOR_W_PT, self.renderer.scale)),
        };
    }

    /// #483 4b — 탭바를 뺀 터미널 영역 (`pane_layout.layout` 의 `rect`). 창 크기 기준이다 — 프레임
    /// 조립 (`frameInputs`) 은 buffer 크기로 같은 것을 따로 만든다.
    fn paneArea(self: *const Client) pane_layout.Rect {
        const tab_bar_h = self.effectiveTabBarHeightPx();
        return .{ .x = 0, .y = tab_bar_h, .w = self.window_width, .h = self.window_height - tab_bar_h };
    }

    /// #483 4b — 활성 탭의 pane 배치. 결과는 `buf` 안을 가리킨다. 세션 · 탭이 없으면 빈 slice.
    fn activeLayout(self: *const Client, buf: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect) []pane_layout.PaneRect {
        const sess = if (self.session) |*s| s else return buf[0..0];
        if (sess.active_tab >= sess.tabs.items.len) return buf[0..0];
        return sess.tabs.items[sess.active_tab].layout(self.paneArea(), self.paneMetrics(), buf);
    }

    /// #483 4c — 활성 탭의 회색 분할선 목록 (최대화 중이면 없다). 결과는 `buf` 안을 가리킨다.
    fn activeSeparators(self: *const Client, buf: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator) []pane_layout.Separator {
        const sess = if (self.session) |*s| s else return buf[0..0];
        if (sess.active_tab >= sess.tabs.items.len) return buf[0..0];
        return sess.tabs.items[sess.active_tab].separators(self.paneArea(), self.paneMetrics(), buf);
    }

    /// #483 4c — 포인터 아래의 분할선 (양쪽 `PANE_SEPARATOR_HIT_SLOP_PT` 까지). dialog · 메뉴가 떠 있으면 null.
    fn separatorUnderPointer(self: *const Client) ?pane_layout.Separator {
        if (self.dialog.active() or self.command_menu_open) return null;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
        const slop: i32 = ui_metrics.scaledPx(i32, ui_metrics.PANE_SEPARATOR_HIT_SLOP_PT, self.renderer.scale);
        return pane_layout.separatorAt(self.activeSeparators(&buf), self.pointer_x_px, self.pointer_y_px, slop);
    }

    /// #483 4c — 커서 모양의 근거. 드래그 중이면 그 축의 리사이즈 커서를 유지한다 (포인터가 선을 벗어나도).
    fn pointerRegion(self: *const Client) PointerRegion {
        if (self.sep_drag) |d| return if (d.axis == .side_by_side) .separator_v else .separator_h;
        if (self.separatorUnderPointer()) |s| return if (s.axis == .side_by_side) .separator_v else .separator_h;
        // #646 — 검색바는 셀 위에 떠 있다. 입력칸은 I-beam 그대로 두고 (셀 영역이 이미
        // 그렇다) 컨트롤 · 여백은 화살표로 돌린다.
        if (self.searchBarViewConst()) |v| {
            const sc = self.renderer.scale;
            const x = @as(f32, @floatFromInt(self.pointer_x_px)) / sc;
            const y = @as(f32, @floatFromInt(self.pointer_y_px)) / sc;
            if (search_bar.contains(v, x, y)) {
                const in_field = x >= v.field.x and x < v.field.x + v.field.w;
                if (!in_field) return .other;
            }
        }
        if (!self.pointerInCellArea()) return .other;
        // #647 — 포인터 아래가 링크면 손 커서. 판정은 hover 가 이미 해 뒀다 (motion 에서
        // 갱신). 여기서 다시 찾지 않는 이유는 사용자가 *보는 것* (밑줄) 과 커서가 같아야
        // 하기 때문이다.
        if (self.pixelToCell(self.pointer_x_px, self.pointer_y_px)) |c| {
            if (self.link_hover.urlAt(.{ .x = c.col, .y = c.row }) != null) return .link;
        }
        return .cell;
    }

    /// #483 4b — 활성 pane 의 배치 (영역 · 격자 · 격자 원점). 세션 · 탭이 없으면 null.
    fn activePaneRect(self: *const Client) ?pane_layout.PaneRect {
        const sess = if (self.session) |*s| s else return null;
        if (sess.active_tab >= sess.tabs.items.len) return null;
        var buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        return pane_layout.find(self.activeLayout(&buf), sess.tabs.items[sess.active_tab].active_pane);
    }

    /// #483 4b — 활성 pane 의 첫 셀 좌상 px. 세션이 없으면 pane 하나일 때의 값 (`pad` · `tab_bar_h + pad`).
    fn activeGridOrigin(self: *const Client) struct { x: i32, y: i32 } {
        if (self.activePaneRect()) |pr| return .{ .x = pr.grid_x, .y = pr.grid_y };
        const pad = self.renderer.paddingPx();
        return .{ .x = pad, .y = self.effectiveTabBarHeightPx() + pad };
    }

    /// #483 4b — pane 의 scrollbar track 을 윗변에서 내리는 양. 단일 탭의 컨트롤 스트립 (`[+][×][…]`,
    /// #329) 은 오른쪽 위에 얹히므로 **그 모서리를 가진 pane 만** 내린다 (pane 하나면 이전의
    /// `scrollbar_top − tab_bar_h` 와 같은 값). 탭바가 있으면 (탭 2개 이상) 스트립이 탭바 안이라 0.
    fn paneScrollbarTopInset(self: *const Client, rect: pane_layout.Rect, area: pane_layout.Rect) i32 {
        const inset = self.scrollbarTopInsetPx() - self.effectiveTabBarHeightPx();
        if (inset <= 0) return 0;
        const top_right = rect.y == area.y and rect.x + rect.w == area.x + area.w;
        return if (top_right) inset else 0;
    }

    /// #483 4b — 포인터가 활성 pane 의 scrollbar 자리 (오른쪽 `scrollbar_w` 폭, pane 높이 전체) 안인가.
    /// pane 하나면 이전의 `x >= window_width − scrollbar_w` 와 같다.
    fn pointerInActiveScrollbarColumn(self: *const Client) bool {
        const pr = self.activePaneRect() orelse return false;
        const sbw = self.renderer.scrollbarWPx();
        const x = self.pointer_x_px;
        const y = self.pointer_y_px;
        return x >= pr.rect.x + pr.rect.w - sbw and x < pr.rect.x + pr.rect.w and y >= pr.rect.y and y < pr.rect.y + pr.rect.h;
    }

    fn effectiveTabBarHeightPx(self: *const Client) i32 {
        const count: usize = if (self.session) |*s| s.count() else 0;
        return self.renderer.tabBarHeightPx(count);
    }

    /// #329 — scrollbar는 단일 탭의 항상-visible control strip과도 겹치지
    /// 않아야 한다. Terminal grid top과 분리된 scrollbar 전용 inset.
    fn scrollbarTopInsetPx(self: *const Client) i32 {
        const session = if (self.session) |*s| s else return 0;
        return if (session.count() > 0) self.renderer.chromeHeightPx() else 0;
    }

    /// #205 — boot phase elapsed log. `boot_timer` 가 `runBaselineWindow` 진입에
    /// start 됐을 때만 동작. 사용자 *체감* 1-2 sec startup latency 가 어느
    /// phase 에 모이는지 확정 위한 진단.
    fn logBootElapsed(self: *Client, phase: []const u8) void {
        if (self.boot_timer) |*t| {
            const elapsed_ms = t.read() / std.time.ns_per_ms;
            log.appendLineVerbose("startup", "boot phase={s} elapsed={d}ms (#205)", .{ phase, elapsed_ms });
        }
    }

    /// #205 — show phase elapsed log. `show_timer` 는 매 `handleActivatedToggle`
    /// show 분기 시작에 reset. hotkey activation → first frame 까지.
    fn logShowElapsed(self: *Client, phase: []const u8) void {
        if (self.show_timer) |*t| {
            const elapsed_ms = t.read() / std.time.ns_per_ms;
            log.appendLineVerbose("startup", "show phase={s} elapsed={d}ms (#205)", .{ phase, elapsed_ms });
        }
    }

    /// [#506](https://github.com/ensky0/tildaz/issues/506) — `-size` 요청을 이 화면에서
    /// 지킬 수 있는지. 못 지키면 실행하지 않는다 (`run_options.exitSizeDoesNotFit`).
    ///
    /// **판정에 탭바를 포함한다.** 지금 탭이 하나여서 탭바가 0 이어도 (#127) 사용자는
    /// 언제든 탭을 하나 더 만들 수 있고, 그때 창이 그만큼 커져야 요청 격자가 유지된다.
    /// 탭바까지 넣어 미리 재 두면 통과한 요청은 탭을 만들어도 안전하다 — "시작은 됐는데
    /// 탭에서 밀리는" 경우가 아예 없어진다.
    ///
    /// **work-area 가 아직 latch 되지 않았으면 판정을 미룬다** (#351 의 ①). 그 구간의
    /// 값은 physical → logical 추정이라 ±1 px 오차가 있고 (compositor 마다 올림/내림이
    /// 갈린다), 그 값으로 거부하면 실제로는 들어가는 요청을 막을 수 있다. latch 는 첫
    /// configure 에 오고 `ensureSessionGrid` 는 그 뒤에 불리므로 실제로는 첫 호출에서
    /// 판정된다.
    fn guardRequestedGridFits(self: *const Client, want: run_options.Grid) void {
        // **아직 시작하지 않았을 때만 판정한다.** session 이 없다는 것이 곧 "PTY 를 아직
        // 안 띄웠다" 이고, 이 가드가 막으려는 것은 *처음부터 성립하지 않는 측정* 이다.
        // 이 함수는 configure 마다 불리므로 이 가드가 없으면 실행 중에 더 작은 모니터로
        // 옮겼을 때 (`applyScreenDimsChange` 가 새 work-area 를 latch 한 직후) 돌고 있던
        // 터미널이 죽는다. macOS · Windows 의 같은 이름 함수도 boot 에서 한 번만 부른다.
        if (self.session != null) return;
        if (self.screen_logical_w <= 0 or self.screen_logical_h <= 0) return;
        const cw = self.renderer.cellWidth();
        const ch = self.renderer.cellHeight();
        if (cw <= 0 or ch <= 0) return;
        // 화면은 logical, viewport 는 physical 이다. `computeLayerLayout` 이 창 크기를
        // 정할 때 쓰는 것과 **같은 scale** 로 맞춰야 판정과 실제 창이 어긋나지 않는다.
        const scale_f: f32 = if (self.renderer.scale > 0.0) self.renderer.scale else 1.0;
        const screen_w_px: i64 = @intFromFloat(@floor(@as(f32, @floatFromInt(self.screenLogicalWidth())) * scale_f));
        const screen_h_px: i64 = @intFromFloat(@floor(@as(f32, @floatFromInt(self.screenLogicalHeight())) * scale_f));
        const fit = ui_metrics.gridFitsScreen(
            want.cols,
            want.rows,
            self.renderer.paddingPx(),
            self.renderer.scrollbarWPx(),
            // 탭 수와 무관한 탭바 높이 — 위 주석의 "탭을 하나 더 만들 수 있다".
            self.renderer.chromeHeightPx(),
            cw,
            ch,
            screen_w_px,
            screen_h_px,
        );
        if (fit.fits) return;
        run_options.exitSizeDoesNotFit(want, fit.needed_w, fit.needed_h, screen_w_px, screen_h_px);
    }

    /// #506 — 탭 수가 1↔2 로 바뀌면 탭바가 세로 공간을 먹거나 돌려준다. `-size` 는 격자를
    /// 요청값으로 고정하므로 (#382) 창이 그만큼 커지지 않으면 맨 아래 행이 창 밖으로
    /// 밀린다. 그래서 탭바 높이가 달라진 순간 layout 을 다시 보내 창 크기를 맞춘다.
    ///
    /// **마지막으로 보낸 높이를 기억해 값이 바뀔 때만 보낸다.** 이 함수는 configure
    /// 핸들러가 부르는 `ensureSessionGrid` 안에 있어서, 조건 없이 보내면 재송신 →
    /// configure → 재송신 의 무한 루프가 된다.
    ///
    /// layer-shell 이 없으면 (xdg-shell 경로) 보낼 layout 자체가 없다. 그 환경은
    /// `guardLayerShellForGrid` 가 boot 에서 이미 걸러 여기 도달하지 않지만, 이 함수
    /// 하나만 봐도 안전하도록 가드를 둔다.
    fn resendLayoutForGridIfTabBarChanged(self: *Client) !void {
        if (self.layer_surface_id == 0) return;
        const tab_bar_h = self.effectiveTabBarHeightPx();
        if (self.grid_layout_tab_bar_h == tab_bar_h) return;
        self.grid_layout_tab_bar_h = tab_bar_h;
        log.appendLine("stress", "tab bar height is now {}px — resizing window to keep the requested grid", .{tab_bar_h});
        try self.sendLayerSurfaceLayout(false);
    }

    /// #790 — 세션이 아직 없고, `showInitialWindow` 가 `-size` 요청 격자를 담은 configure 를
    /// 기다리며 세션 생성을 미뤄 둔 상태. `grid_wait_configures` 는 아래 기다림 갈래에서만 오르고
    /// (`run_opts.grid` 가 있을 때뿐), 세션이 생기는 호출에서 0 으로 돌아가거나 상한에서 멈춘 채
    /// 세션이 생긴다 — 그래서 `session == null` 과 함께 보면 이 상태와 정확히 같다.
    fn sessionAwaitsGrid(self: *const Client) bool {
        return self.session == null and self.grid_wait_configures > 0;
    }

    fn ensureSessionGrid(self: *Client) !void {
        const grid = self.gridSize();
        // #382 — 측정 모드는 격자를 `-size` 로 **고정한다.** 창 크기에서 뽑은 `gridSize()` 를
        // 그대로 쓰면 격자가 측정 중에 움직인다: 창 크기는 renderer 가 준비된 뒤에야 `-size` 로
        // 맞춰지므로 (`computeLayerLayout` 의 같은 이슈 주석) 그 전에 도착한 첫 configure
        // (config 퍼센트 크기) 가 격자를 그 값으로 끌고 갔다가 되돌아온다. Linux 실기에서
        // `120x40 → 139x41 → 120x40` 왕복을 확인했고, producer 는 그 사이 SIGWINCH 를 두 번
        // 받는다 — 줄바꿈 횟수가 달라져 측정이 오염되는데 **timing 파일은 시작과 끝만 남기므로
        // 그 왕복이 보이지 않는다.**
        if (self.run_opts.grid) |want| {
            // #506 — 요청 격자를 이 화면에서 끝까지 지킬 수 있는지 **PTY 를 띄우기
            // 전에** 확인한다. 못 지키면 여기서 실행이 끝난다.
            self.guardRequestedGridFits(want);
            // #506 — 탭 수가 바뀌어 탭바 높이가 달라졌으면 창을 그만큼 다시 요청한다.
            try self.resendLayoutForGridIfTabBarChanged();
            if (grid.cols != want.cols or grid.rows != want.rows) {
                // #583 B12 — **창이 요청 격자를 담을 때까지 세션을 건드리지 않는다.** "창을 요청
                // 격자에 맞추고 격자는 창에서 나온다" (Windows · macOS 방식) 로 통일한 2026-09-04
                // 결정이다. 예전에는 이 자리에서 격자를 요청값으로 **고정**했고, 그 고정이 `-size`
                // 특례를 두 곳 (`computeLayerLayout` · 여기) 으로 갈랐다.
                //
                // 기다리는 이유는 #382 그대로다 — 격자가 측정 중에 움직이면 producer 가 SIGWINCH 를
                // 더 받아 측정이 오염되는데, timing 파일은 시작과 끝만 남기므로 그 왕복이 보이지
                // 않는다. 실측 (KDE 1.7x · 요청 120x40): 첫 configure 는 초기 안전 commit 의 것이라
                // 작업 영역 전체 (237x62) 이고 요청 layout 의 configure 가 그다음에 온다. 기다리면
                // 세션이 처음부터 120x40 으로 생겨 `terminal resized` 가 한 줄도 없다.
                //
                // 세션이 이미 있을 때도 같다 — 탭이 늘어 탭바가 생기면 창을 다시 요청하는데
                // (`resendLayoutForGridIfTabBarChanged`), 그 사이의 한 행 모자란 격자를 셸에 주면
                // 그것이 곧 오염이다. 그 configure 를 기다린다.
                if (self.grid_wait_configures < max_grid_wait_configures) {
                    self.grid_wait_configures += 1;
                    log.appendLineVerbose("stress", "window holds {}x{} — waiting for the configure that gives the requested {}x{} ({}/{})", .{
                        grid.cols,
                        grid.rows,
                        want.cols,
                        want.rows,
                        self.grid_wait_configures,
                        max_grid_wait_configures,
                    });
                    return;
                }
                // 상한까지 기다려도 안 맞았다 (compositor 가 크기를 깎는 환경). PTY 없이 서 있거나
                // 창과 어긋난 격자를 들고 있는 것보다 창을 따르는 것이 낫다 — 대신 로그로 남긴다.
                log.appendLine("stress", "window holds {}x{} after {} configures — using the window grid (requested {}x{})", .{
                    grid.cols, grid.rows, self.grid_wait_configures, want.cols, want.rows,
                });
            } else {
                // 맞았다 — 다음 전이 (탭 추가 등) 가 같은 예산으로 기다릴 수 있게 되돌린다.
                self.grid_wait_configures = 0;
            }
        }
        if (self.session) |*session| {
            const tab = session.activeTab() orelse return;
            const before_cols = tab.terminal.cols;
            const before_rows = tab.terminal.rows;
            // #555 — `-size` 의 격자 고정은 **pane 이 하나일 때만** 뜻이 있다. 예전에는 `-size`
            // 이기만 하면 `resizeAll` 로 모든 pane 에 창 전체 격자를 줬는데, 근거가 *"측정
            // 인스턴스에는 창 안 단축키가 없어 분할이 일어나지 않는다"* (#382) 였고 **그 전제가
            // 거짓이다** — 단축키 유무는 `-size` 가 아니라 그 회차가 뜰 때 config 파일이 있었는지가
            // 정한다 (AGENTS.md `# config_N.toml 이 없는 실행에는 창 안 단축키가 하나도 없어요`).
            // 분할된 채 그 갈래를 타면 pane 이 분할선을 넘어 그려진다.
            //
            // Windows · macOS 는 창 자체를 요청 격자에 맞추므로 이 갈래가 아예 없다. Linux 만
            // 위에서 `grid` 를 요청값으로 덮어쓰기 때문에 (측정 중 격자가 흔들리는 것을 막는 #382)
            // 여기서 조건을 둔다.
            // #483 4b — pane 마다 격자가 다르다. 창 · 탭바 · metrics 로 layout 을 다시 펴서 모든 탭의
            // pane 에 준다 (`applyLayouts` 는 같은 격자면 건너뛴다). pane 하나면 `gridSize` 와 같은 값.
            //
            // #583 B12 — `-size` 특례가 여기서 사라졌다. 예전에는 pane 이 하나면 `resizeAll` 로 요청
            // 격자를 그대로 밀어넣었고 (#382 가 넣고 #555 가 `has_split` 로 좁힌 갈래다), 위에서 창이
            // 요청 격자를 담을 때까지 기다리므로 창에서 나온 격자가 곧 요청 격자다.
            session.applyLayouts(self.paneArea(), self.paneMetrics());
            if (tab.terminal.cols != before_cols or tab.terminal.rows != before_rows) {
                log.appendLine("linux", "terminal resized cols={} rows={}", .{ tab.terminal.cols, tab.terminal.rows });
            }
            return;
        }

        const theme = self.config.theme orelse fallback_theme;
        self.session = session_core.SessionCore.init(
            self.rt,
            self.allocator,
            // `-e <실행파일>` 이면 셸 대신 그것을 띄운다 (#382).
            self.run_opts.command orelse self.config.shell,
            // #381 — `-scrollback N` 이면 config 를 무시한다 (측정용 override). override 가
            // 먹었는지 확인 가능하게 아래에서 로그도 남긴다 (Windows host 와 같은 이유).
            self.run_opts.scrollLines(self.config.max_scroll_lines),
            theme,
            &self.extra_env_storage,
            linuxTabExit,
            self,
        );
        // #439 — 첫 탭을 만들기 전에 배선한다 (`setOutputWake` 는 이미 있는 탭에도
        // 전파하지만, 여기서 먼저 걸면 첫 탭이 태어날 때부터 통보가 붙는다).
        self.session.?.setOutputWake(linuxOutputWake, self);
        // #814 — ring 이 차면 무조건 깨운다 (`linuxOutputFull`). 같은 이유로 첫 탭 전에 건다.
        self.session.?.setOutputFull(linuxOutputFull, self);
        // #266 — OSC 52 복사. 같은 이유로 첫 탭 전에 건다.
        self.session.?.setClipboardWrite(linuxClipboardWrite, self);
        if (self.output_eventfd >= 0) {
            log.logOutputWakeInstalled();
        } else {
            // eventfd 를 못 만들어도 앱은 정상이다 — 유휴 응답이 예전처럼 `poll` timeout 을 기다릴 뿐이다.
            log.appendLine("startup", "output wake unavailable — idle output waits for poll timeout", .{});
        }
        try self.session.?.createTab(grid.cols, grid.rows);
        log.appendLine("linux", "terminal session created cols={} rows={}", .{ grid.cols, grid.rows });
        if (self.run_opts.scrollback) |n| {
            log.logScrollbackOverride(n, self.config.max_scroll_lines);
        }
    }

    fn redraw(self: *Client) !bool {
        // #160 — onrender(프레임 tick 전체) 계측. Windows app_controller 동등. paint 못
        // 한 frame(awaiting_frame / not configured 등)은 skip(extra) 으로 카운트.
        const onrender_t0 = perf.now();
        var painted_frame = false;
        defer {
            perf.addTimed(&perf.onrender, onrender_t0);
            if (!painted_frame) perf.incExtra(&perf.onrender);
        }
        // #535 — IME cursor rectangle 은 **paint 를 마친 뒤 여기서 한 번** 보낸다.
        // 예전엔 `paintBuffer` 안에 있었는데, #277 이 GL 분기를 `paintIntoBuffer` 에
        // 만들면서 그 분기가 `paintBuffer` 를 지나치게 됐다. 기본 경로 (`gpu-gl`) 에서만
        // rect 가 `enableTextInput` 때 보낸 값 (활성 pane 의 격자 원점) 에 멈춰, 한자
        // 후보창이 cursor 를 안 따라왔다. 경로가 또 갈려도 프레임 부수 효과가 떨어지지
        // 않도록 세 경로 (GL · dma-buf CPU 매핑 · shm) 의 공통 상위에 둔다.
        //
        // **paint 뒤여야 한다.** rect 가 읽는 `render_state.cursor.viewport` 를 채우는
        // 것이 paint 자신이라 (`buildGlFrame` · `paint` 의 `state.update`), 앞에 두면
        // 한 프레임 낡은 자리를 보낸다. `painted_frame` 게이트 — 그리지 못한 frame 은
        // 보낼 새 값이 없다. error 는 main loop 를 멈추지 않게 swallow.
        defer {
            if (painted_frame) self.updateCursorRectangle() catch {};
        }
        // L9-γ hide / show — layer-shell spec 의 re-map sequence 준수:
        // 1. hide path 가 `surface_hidden=true` set → 어떤 attach 도 skip.
        // 2. show path 가 `surface_hidden=false` + `configured=false` + commit
        //    only → compositor 가 new configure event 발신. configure handler
        //    가 `configured=true` set + requestRedraw.
        // 3. 그 사이 (`surface_hidden=false` 인데 `configured=false`) 의 main
        //    loop iteration 에선 *어떤 attach 도 skip* — 아니면 protocol error
        //    "a buffer has been attached to a layer surface prior to the
        //    first layer_surface.configure event".
        if (self.surface_hidden) return false;
        if (!self.configured) return false;
        // issue #196: compositor 의 frame callback 받기 전엔 다음 commit skip
        // — fast typing 시 over-commit 차단 (60Hz 보다 빠르게 commit 안 함).
        // 게이트는 열린 채 남아 (`maybeRedraw`) callback 도착 후 다음 main loop
        // iter 가 자연스럽게 redraw 진행.
        if (self.awaiting_frame) return false;
        self.applyPendingSize();
        self.discardReleasedRetiredBuffersExcept(self.window_width, self.window_height);
        // #205 B-phase 진단 — show_timer valid (= show 의 첫 frame 까지) 동안만
        // 3 phase elapsed log: paint / commit / frame_done. show_timer null 면
        // 모든 호출 no-op (logShowElapsed 안 가드). spam 차단.
        self.logShowElapsed("redraw begin");
        if (self.active_buffer) |*buffer| {
            if (buffer.width == self.window_width and buffer.height == self.window_height) {
                if (buffer.released) {
                    // #277 — 그리지 못했으면 attach 하지 않는다. GPU 경로에서
                    // GL 그리기가 실패한 경우인데, 아래 `disableGpu` 로 다음
                    // frame 은 software buffer 를 새로 만들어 정상 복귀한다.
                    if (!self.paintIntoBuffer(buffer)) {
                        self.disableGpu("GL paint failed (active buffer)");
                        return false;
                    }
                    self.logShowElapsed("paint done (reuse)");
                    try self.attachAndCommit(buffer.*);
                    self.logShowElapsed("commit done (reuse)");
                    buffer.released = false;
                    self.noteMainMapped();
                    painted_frame = true;
                    return true;
                }
            }
        }

        var buffer = if (self.takeReusableBuffer(self.window_width, self.window_height)) |reusable|
            reusable
        else blk: {
            if (self.bufferCountForSize(self.window_width, self.window_height) >= max_buffers_per_size) return false;
            break :blk try self.createBuffer(self.window_width, self.window_height);
        };
        errdefer {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        if (!self.paintIntoBuffer(&buffer)) {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            self.disableGpu("GL paint failed (pooled buffer)");
            return false;
        }
        self.logShowElapsed("paint done (new buf)");
        try self.retireActiveBuffer();
        try self.attachAndCommit(buffer);
        self.logShowElapsed("commit done (new buf)");
        self.active_buffer = buffer;
        self.noteMainMapped();
        painted_frame = true;
        return true;
    }

    /// #932 — 숨기기 직전에 본 창의 buffer 를 맡아 둔다. `destroyShellObjects` 가 버리지 않게
    /// 목록에서 뺀다. 표면이 없어지면 compositor 가 놓아 주고, 그 통보는 `handleBufferEvent` 가 받는다.
    fn stashBuffersForNextShow(self: *Client) void {
        if (self.active_buffer) |buffer| {
            self.active_buffer = null;
            self.stashed_buffers.append(self.allocator, buffer) catch {
                self.destroyBufferObject(buffer.id);
                var owned = buffer;
                owned.deinit();
            };
        }
        for (self.retired_buffers.items) |buffer| {
            self.stashed_buffers.append(self.allocator, buffer) catch {
                self.destroyBufferObject(buffer.id);
                var owned = buffer;
                owned.deinit();
            };
        }
        self.retired_buffers.clearRetainingCapacity();
    }

    /// #932 — 맡아 둔 buffer 가운데 compositor 가 놓아 준 것만 재사용 목록에 넣는다. 아직 잡혀 있는
    /// 것은 버린다 — 들고 있으면 크기당 buffer 수 한도 (`max_buffers_per_size`) 를 채워, 끝내 놓아
    /// 주지 않을 때 새 buffer 를 못 만든다. 크기가 달라진 것은 다음 redraw 가 버린다.
    fn restoreStashedBuffers(self: *Client) void {
        if (self.stashed_buffers.items.len == 0) return;
        var reused: usize = 0;
        var dropped: usize = 0;
        for (self.stashed_buffers.items) |buffer| {
            if (buffer.released) {
                if (self.retired_buffers.append(self.allocator, buffer)) |_| {
                    reused += 1;
                    continue;
                } else |_| {}
            }
            self.destroyBufferObject(buffer.id);
            var owned = buffer;
            owned.deinit();
            dropped += 1;
        }
        self.stashed_buffers.clearRetainingCapacity();
        log.appendLineVerbose("wayland", "stashed buffers: {d} reusable, {d} dropped (#932)", .{ reused, dropped });
    }

    fn retireActiveBuffer(self: *Client) !void {
        if (self.active_buffer) |buffer| {
            if (buffer.released) {
                self.destroyBufferObject(buffer.id);
                var owned = buffer;
                owned.deinit();
            } else {
                try self.retired_buffers.append(self.allocator, buffer);
            }
            self.active_buffer = null;
        }
    }

    fn discardReleasedRetiredBuffersExcept(self: *Client, width: i32, height: i32) void {
        var i: usize = 0;
        while (i < self.retired_buffers.items.len) {
            const buffer = &self.retired_buffers.items[i];
            if (buffer.released and (buffer.width != width or buffer.height != height)) {
                self.destroyBufferObject(buffer.id);
                buffer.deinit();
                _ = self.retired_buffers.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    fn takeReusableBuffer(self: *Client, width: i32, height: i32) ?SurfaceBuffer {
        for (self.retired_buffers.items, 0..) |*buffer, i| {
            if (buffer.released and buffer.width == width and buffer.height == height) {
                return self.retired_buffers.orderedRemove(i);
            }
        }
        return null;
    }

    fn bufferCountForSize(self: *const Client, width: i32, height: i32) usize {
        var count: usize = 0;
        if (self.active_buffer) |buffer| {
            if (buffer.width == width and buffer.height == height) count += 1;
        }
        for (self.retired_buffers.items) |buffer| {
            if (buffer.width == width and buffer.height == height) count += 1;
        }
        return count;
    }

    /// #277 — GPU (dma-buf) 경로를 쓸 수 있으면 준비한다.
    ///
    /// 실패는 전부 **조용한 software fallback** 이다. 어느 한 단계라도 안 되면
    /// `gpu_enabled` 를 false 로 두고 기존 `wl_shm` 경로로 돈다 — 두 경로의 렌더
    /// 결과가 같으므로 사용자에게 보이는 차이는 없고, 어느 쪽인지는 로그에 남는다.
    /// 대상 환경: NVIDIA proprietary · llvmpipe · VM · render node 없는 시스템.
    fn initGpuIfAvailable(self: *Client) void {
        // 진단용 탈출구. GPU 경로를 강제로 끈다 (`TILDAZ_DISABLE_GPU=1`). GL 이 기본이
        // 된 뒤 (#277 S2-6) 되돌리는 길은 이 하나다 — `TILDAZ_GL_RENDER=0` (GPU buffer 에
        // CPU 로 그리기) 은 #764 에서 그 경로와 함께 없앴다.
        // 두 가지 용도가 있다 — (1) 사용자 문제 보고에서 렌더 경로를 원인
        // 후보에서 배제하고 재현, (2) #277 의 "픽셀 동일" 검증에서 **같은
        // 바이너리로** software / GPU 두 경로를 각각 찍어 비교.
        if (self.rt.environ.getPosix("TILDAZ_DISABLE_GPU")) |value| {
            if (!std.mem.eql(u8, value, "0")) {
                log.appendLine("gpu", "software path — disabled by TILDAZ_DISABLE_GPU", .{});
                return;
            }
        }
        if (self.linux_dmabuf_id == 0) {
            log.appendLineVerbose("gpu", "software path — compositor does not advertise zwp_linux_dmabuf_v1", .{});
            return;
        }
        var api = gbm.Api.load() catch |err| {
            log.appendLineVerbose("gpu", "software path — libgbm load failed ({s})", .{@errorName(err)});
            return;
        };
        const drm_fd = gbm.openRenderNode() orelse {
            log.appendLineVerbose("gpu", "software path — cannot open DRM render node", .{});
            api.deinit();
            return;
        };
        const device = api.createDevice(drm_fd) orelse {
            log.appendLineVerbose("gpu", "software path — gbm device creation failed", .{});
            closeFd(drm_fd);
            api.deinit();
            return;
        };
        self.gpu = .{ .api = api, .device = device, .drm_fd = drm_fd };

        // GLES 렌더러가 이 환경에서 가능한지 판정한다. 창 크기를 아직 모르므로 작은
        // 크기로 판정하고, 실제 크기에서 할당이 안 되면 그때 그 크기로 다시 고른다
        // (#367 — `createDmabufBuffer`).
        self.negotiateGlModifier(256, 256);

        // #277 S2 — GL 로 그린다. CPU 매핑이 필요 없으므로 LINEAR 가 아니어도 된다 —
        // NVIDIA 처럼 LINEAR 를 공표하지 않는 환경도 이 경로로 열린다. 실패하면
        // software 로 떨어진다 (#764 — GPU buffer 에 CPU 로 그리는 중간 경로는 없앴다).
        if (self.gl_modifier != null) {
            // context 는 협상이 이미 열어 뒀다 (`negotiateGlModifier`).
            if (self.gl_context) |*ctx| {
                // 셰이더 / 정점 버퍼 / atlas 는 context 와 수명을 같이 한다. 하나라도
                // 실패하면 GL 경로를 켜지 않는다 — 반만 그리면 화면이 깨진다.
                const gl_api = &ctx.api;
                if (gl_rects.Batch.create(gl_api)) |batch| {
                    self.gl_batch = batch;
                    if (gl_text.Batch.create(gl_api)) |text_batch| {
                        self.gl_text_batch = text_batch;
                        self.gl_atlas_store = gl_atlas.Atlas.create(gl_api, self.allocator);
                        if (gpuTimingRequested(self.rt)) {
                            software_terminal.timing_enabled = true;
                            software_terminal.timing_io = self.rt.io;
                            self.gpu_timer = egl.GpuTimer.create(gl_api);
                            log.appendLine("gpu", "GPU timing {s} (TILDAZ_GPU_TIMING)", .{
                                if (self.gpu_timer != null) @as([]const u8, "on") else "unavailable — no GL_EXT_disjoint_timer_query",
                            });
                        }
                        self.gpu_enabled = true;
                        log.appendLine("gpu", "GL render enabled — modifier=0x{x:0>16}", .{self.gl_modifier.?});
                        return;
                    }
                    self.gl_batch.?.deinit(gl_api, self.allocator);
                    self.gl_batch = null;
                }
                log.appendLine("gpu", "shader setup failed — continuing without GL", .{});
            }
        }
        // 여기까지 왔으면 GL 을 쓰지 않는다 — 협상용 context 와 GPU 자원을 놓고
        // software 로 돈다. 아직 만든 GPU buffer 가 없으므로 지금 놓아도 안전하다.
        self.releaseNegotiationContext();
        log.appendLineVerbose("gpu", "software path — no usable GL renderer", .{});
        if (self.gpu) |*gpu| {
            gpu.deinit();
            self.gpu = null;
        }
    }

    /// #277 — GLES 렌더러가 쓸 수 있는 modifier 를 고른다.
    ///
    /// compositor 가 공표한 후보를 "할당 → EGLImage import → FBO complete" 까지
    /// 시도해 **처음 통과한 것**을 채택한다. 고정 규칙으로는 벤더를 못 덮는다는
    /// 것이 실측으로 확인됐다:
    ///
    ///   - AMD (Radeon 780M / Mesa): DCC(압축) modifier 는 할당은 되지만 import 가
    ///     `EGL_BAD_MATCH`. LINEAR 는 정상.
    ///   - NVIDIA (RTX 3060 Ti / 610.43.03): LINEAR 는 공표조차 안 하고, 억지로
    ///     할당해도 FBO 가 불완전. tiled 12 종은 전부 정상.
    ///
    /// 두 제약이 정반대라 "LINEAR 를 쓴다" 도 "GBM 이 고르게 둔다" 도 한쪽에서
    /// 깨진다. 실제로 시도해 보는 것만이 양쪽을 덮는다.
    ///
    /// #369 — `TILDAZ_GPU_TIMING=1` 이면 프레임 GPU 시간을 잰다.
    fn gpuTimingRequested(rt: Runtime) bool {
        const value = rt.environ.getPosix("TILDAZ_GPU_TIMING") orelse return false;
        return !std.mem.eql(u8, value, "0");
    }

    /// #369 — `TILDAZ_GL_MODIFIER=<hex>` 로 modifier 를 고정한다 (A/B 측정용).
    /// 협상 결과를 무시하므로 **진단 전용**이다 — 그 modifier 로 할당·import 가
    /// 안 되면 평소 경로대로 software 로 떨어진다.
    fn forcedModifier(rt: Runtime) ?u64 {
        const value = rt.environ.getPosix("TILDAZ_GL_MODIFIER") orelse return null;
        const trimmed = if (std.mem.startsWith(u8, value, "0x")) value[2..] else value;
        return std.fmt.parseInt(u64, trimmed, 16) catch null;
    }

    /// wayland array 인자에서 `dev_t` (8 byte) 를 읽는다. 앞 4 byte 는 배열 크기다.
    fn readDevT(payload: []const u8) u64 {
        if (payload.len < 12) return 0;
        const size = readU32(payload[0..4]);
        if (size < 8) return 0;
        return (@as(u64, readU32(payload[8..12])) << 32) | @as(u64, readU32(payload[4..8]));
    }

    /// `tranche_formats` — 표 index 배열을 modifier 로 풀어 현재 tranche 에 모은다.
    /// 표가 없으면 (format_table 이 안 왔거나 mmap 실패) 아무것도 못 한다.
    fn collectTrancheFormats(self: *Client, payload: []const u8) void {
        const table = self.dmabuf_format_table orelse return;
        if (payload.len < 4) return;
        const size: usize = @intCast(readU32(payload[0..4]));
        const body = payload[4..];
        const count = @min(size, body.len) / 2;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const index: usize = @as(usize, body[i * 2]) | (@as(usize, body[i * 2 + 1]) << 8);
            const entry = index * 16;
            if (entry + 16 > table.len) continue;
            const format = std.mem.readInt(u32, table[entry..][0..4], .little);
            if (format != gbm.FORMAT_ARGB8888) continue;
            const modifier = std.mem.readInt(u64, table[entry + 8 ..][0..8], .little);
            if (modifier == gbm.MOD_INVALID) continue; // 명시 modifier 를 넘길 수 없다.
            if (self.dmabuf_tranche_count >= max_dmabuf_mods) return;
            self.dmabuf_tranche_mods[self.dmabuf_tranche_count] = modifier;
            self.dmabuf_tranche_count += 1;
        }
    }

    /// `tranche_done` — 모인 modifier 를 후보 목록 **뒤에** 붙인다. tranche 자체가
    /// 선호 내림차순이므로 순서를 그대로 보존하면 된다.
    ///
    /// 다른 device 를 겨냥한 tranche 는 건너뛴다 — 우리는 한 device 에만 할당한다.
    /// tranche 안에서는 모든 항목의 선호가 같으므로 (프로토콜 명시) 순서를 그대로
    /// 두고, **안쪽 순위는 협상이 드라이버에게 맡긴다** (#367) — 드라이버는 자기
    /// tiling·압축 순위를 안다.
    fn flushDmabufTranche(self: *Client) void {
        defer {
            self.dmabuf_tranche_count = 0;
            self.dmabuf_tranche_scanout = false;
            self.dmabuf_tranche_index += 1;
        }
        if (self.dmabuf_main_device != 0 and self.dmabuf_tranche_device != self.dmabuf_main_device) {
            log.appendLineVerbose("gpu", "dmabuf tranche {d} skipped — different device (0x{x} != 0x{x})", .{
                self.dmabuf_tranche_index,
                self.dmabuf_tranche_device,
                self.dmabuf_main_device,
            });
            return;
        }
        for (self.dmabuf_tranche_mods[0..self.dmabuf_tranche_count]) |modifier| {
            if (self.dmabuf_mod_count >= max_dmabuf_mods) break;
            self.dmabuf_mods[self.dmabuf_mod_count] = modifier;
            self.dmabuf_mod_count += 1;
        }
        // 경계를 남긴다 — 협상이 이 묶음 단위로 드라이버에게 고르게 한다.
        if (self.dmabuf_tranche_count > 0 and self.dmabuf_tranche_end_count < max_dmabuf_tranches) {
            self.dmabuf_tranche_ends[self.dmabuf_tranche_end_count] = self.dmabuf_mod_count;
            self.dmabuf_tranche_end_count += 1;
        }
        log.appendLineVerbose("gpu", "dmabuf tranche {d}: ARGB8888 modifiers={d}{s}", .{
            self.dmabuf_tranche_index,
            self.dmabuf_tranche_count,
            if (self.dmabuf_tranche_scanout) @as([]const u8, " (scanout)") else "",
        });
    }

    /// `done` — 표는 더 필요 없다. 결과를 한 줄로 남긴다.
    fn finishDmabufFeedback(self: *Client) void {
        self.dmabuf_mods_ordered = self.dmabuf_mod_count > 0;
        if (self.dmabuf_format_table) |table| {
            posix.munmap(@constCast(table));
            self.dmabuf_format_table = null;
        }
        log.appendLine("gpu", "dmabuf feedback — main_device=0x{x} tranches={d} ARGB8888 candidates={d} (preferred first)", .{
            self.dmabuf_main_device,
            self.dmabuf_tranche_index,
            self.dmabuf_mod_count,
        });
    }

    /// 협상에 쓴 EGL context 를 **버리지 않고 `self.gl_context` 에 남긴다.** 호출처가
    /// GL 을 켜면 그대로 쓰고, 안 켜면 정리한다.
    ///
    /// 이유는 실측이다 — NVIDIA (RTX 3060 Ti / 610.43.03) 는 context 생성이 비싸서,
    /// 협상용과 렌더용을 따로 만들면 부팅이 **120 ms** 더 걸렸다 (AMD · Intel 은
    /// 30 ms 안쪽이라 안 드러났다).
    fn negotiateGlModifier(self: *Client, probe_w: u32, probe_h: u32) void {
        const gpu = if (self.gpu) |*g| g else return;
        if (self.dmabuf_mod_count == 0) return;
        self.gl_modifier = null;

        // 이미 열어 둔 context 가 있으면 그것을 쓴다 (재협상). 없으면 만든다.
        var owned_ctx: ?egl.Context = null;
        if (self.gl_context == null) {
            owned_ctx = egl.Context.create(gpu.device) orelse {
                log.appendLine("gpu", "GLES renderer unavailable — EGL context creation failed", .{});
                return;
            };
            self.gl_context = owned_ctx;
        }
        var ctx = self.gl_context.?;

        // v3 평면 목록에는 tranche 가 없다 — 전체를 한 묶음으로 본다. 그러면 아래
        // 루프가 그 묶음 안에서 드라이버에게 고르게 하므로, feedback 이 없는
        // compositor 에서도 순위 판단이 드라이버 몫이 된다.
        if (self.dmabuf_tranche_end_count == 0 and self.dmabuf_mod_count > 0) {
            self.dmabuf_tranche_ends[0] = self.dmabuf_mod_count;
            self.dmabuf_tranche_end_count = 1;
        }

        // **시험 크기가 중요하다.** 압축 modifier (AMD DCC / Intel CCS) 는 표면 크기와
        // 정렬에 제약이 있어, 작은 시험 크기에서 되던 것이 실제 창 크기에서 할당
        // 실패할 수 있다 — AMD 실기에서 256×256 으로 고른 DCC 가 실제 창에서
        // `gbm_bo_create_with_modifiers` 를 실패시켜 software 로 떨어졌다 (#367).
        // 그래서 실제 크기를 아는 시점(첫 buffer 생성)에 다시 부른다.

        // #369 — 진단용 고정. A/B 측정에서 modifier 만 바꿔 같은 워크로드를 돌린다.
        if (forcedModifier(self.rt)) |forced| {
            const bo = gpu.api.createWithModifier(gpu.device, forced, probe_w, probe_h);
            if (bo) |b| {
                var planes: [gbm.MAX_PLANES]gbm.Plane = undefined;
                if (gpu.api.exportPlanes(b, &planes)) |n| {
                    if (ctx.importAsTarget(planes[0..n], b)) |t| {
                        ctx.destroyTarget(t);
                        self.gl_modifier = forced;
                        self.gl_plane_count = n;
                    }
                    gbm.Api.closePlanes(planes[0..n]);
                }
                gpu.api.destroyBo(b);
            }
            log.appendLine("gpu", "modifier pin requested 0x{x:0>16} — {s} (TILDAZ_GL_MODIFIER)", .{
                forced,
                if (self.gl_modifier != null) @as([]const u8, "accepted") else "failed, falling back to negotiation",
            });
            if (self.gl_modifier != null) {
                self.gl_context = ctx;
                return;
            }
        }

        // **tranche 단위로 드라이버에게 고르게 하고 검증한다** (#367).
        //
        //   바깥 루프 = tranche 순서  → compositor 가 정한 선호 내림차순
        //   안쪽      = GBM 에 목록 통째로 → 드라이버가 자기 순위로 고른다
        //   그다음    = import + FBO 검증 → 실패하면 그 modifier 를 빼고 재시도
        //
        // 두 선호 원천이 각자 맞는 층에서 작동한다. tranche 안은 프로토콜상 선호가
        // 같아 우리가 순서를 정할 근거가 없고, 드라이버는 Y_TILED > X_TILED 같은
        // 자기 순위를 안다 (Intel 실기에서 우리 규칙은 X_TILED 를 골랐다).
        //
        // 예전에 GBM 위임을 버린 이유는 "AMD 에서 DCC 를 골랐는데 EGL import 가
        // EGL_BAD_MATCH" 였는데, 그건 아래 **검증 후 재시도** 가 흡수한다.
        var pool: [max_dmabuf_mods]u64 = undefined;
        var tranche_start: usize = 0;
        for (self.dmabuf_tranche_ends[0..self.dmabuf_tranche_end_count]) |tranche_end| {
            defer tranche_start = tranche_end;
            if (tranche_end <= tranche_start) continue;
            var pool_len = tranche_end - tranche_start;
            @memcpy(pool[0..pool_len], self.dmabuf_mods[tranche_start..tranche_end]);

            while (pool_len > 0) {
                const bo = gpu.api.createWithModifiers(gpu.device, pool[0..pool_len], probe_w, probe_h) orelse break;
                const chosen = bo.modifier;
                var planes: [gbm.MAX_PLANES]gbm.Plane = undefined;
                const plane_count = gpu.api.exportPlanes(bo, &planes) orelse {
                    gpu.api.destroyBo(bo);
                    break;
                };
                const target = ctx.importAsTarget(planes[0..plane_count], bo);
                gbm.Api.closePlanes(planes[0..plane_count]);
                gpu.api.destroyBo(bo);
                if (target) |t| {
                    ctx.destroyTarget(t);
                    self.gl_modifier = chosen;
                    self.gl_plane_count = plane_count;
                    break;
                }
                // 드라이버가 고른 것을 GL 이 못 받는다 — 빼고 다시 고르게 한다.
                log.appendLineVerbose("gpu", "modifier 0x{x:0>16} (plane {d}) import failed — dropped from candidates", .{ chosen, plane_count });
                var w: usize = 0;
                for (pool[0..pool_len]) |m| {
                    if (m == chosen) continue;
                    pool[w] = m;
                    w += 1;
                }
                if (w == pool_len) break; // 못 지웠다 — 무한 루프 방지
                pool_len = w;
            }
            if (self.gl_modifier != null) break;
        }

        if (self.gl_modifier) |modifier| {
            log.appendLine("gpu", "GLES renderer available — modifier=0x{x:0>16}{s} plane={d}{s} renderer={s} version={s}", .{
                modifier,
                if (modifier == gbm.MOD_LINEAR) @as([]const u8, " (LINEAR)") else " (tiled)",
                self.gl_plane_count,
                if (self.dmabuf_mods_ordered) @as([]const u8, " feedback-preferred") else " v3-list",
                ctx.rendererName(),
                ctx.versionName(),
            });
        } else {
            log.appendLine("gpu", "GLES renderer unavailable — all {d} advertised modifiers failed FBO", .{self.dmabuf_mod_count});
        }
        self.gl_context = ctx;
    }

    /// 협상용으로 열어 둔 context 를 쓰지 않기로 했을 때 정리한다.
    fn releaseNegotiationContext(self: *Client) void {
        if (self.gpu_enabled) return; // 렌더에 쓰는 중이면 건드리지 않는다.
        if (self.gl_context) |*ctx| {
            ctx.deinit();
            self.gl_context = null;
        }
    }

    /// GPU 경로에서 실패했을 때 software 로 되돌린다. 자원(gbm device)은 그대로
    /// 두고 **새 할당만** 멈춘다 — 살아 있는 buffer 의 bo 를 파괴하려면 device 가
    /// 필요해서, 여기서 device 를 없애면 파괴 순서가 위험해진다. 이미 붙어 있는
    /// GPU buffer 는 평소 회수 경로(`released` → `discard…`)로 자연히 빠진다.
    fn disableGpu(self: *Client, reason: []const u8) void {
        if (!self.gpu_enabled) return;
        self.gpu_enabled = false;
        log.appendLine("gpu", "GL render path aborted — {s}. falling back to software wl_shm", .{reason});
    }

    /// #277 — GPU 경로 buffer 하나. 실패하면 null 을 돌려주고 호출처가 shm 으로
    /// 떨어진다 (여기서 fatal 로 만들지 않는다).
    ///
    /// `create_immed` 가 아니라 `create` 를 쓴다. compositor 가 이 dma-buf 를
    /// 거부할 때 `create_immed` 는 **protocol error (연결 종료 = 앱 종료)** 지만
    /// `create` 는 `failed` 이벤트로 와서 조용히 fallback 할 수 있다. 낯선
    /// compositor / 드라이버 조합에서 앱이 죽지 않게 하는 것이 이 선택의 목적이다.
    fn createDmabufBuffer(self: *Client, width: i32, height: i32) ?SurfaceBuffer {
        const gpu = if (self.gpu) |*g| g else return null;
        // 협상된 modifier 를 쓴다. GL 이 그리므로 CPU 매핑이 필요 없어 LINEAR 가 아니어도 된다.
        const want_modifier = self.gl_modifier.?;
        const bo = gpu.api.createWithModifier(gpu.device, want_modifier, @intCast(width), @intCast(height)) orelse blk: {
            // #367 — 시험 크기에서 되던 modifier 가 실제 크기에서 실패할 수 있다
            // (압축은 표면 크기·정렬 제약이 있다). GPU 를 통째로 포기하기 전에
            // **이 크기로 다시 고른다** — 협상 루프가 할당까지 검증하므로, 이 크기에
            // 안 되는 후보는 자연히 걸러진다.
            log.appendLine("gpu", "modifier 0x{x:0>16} allocation failed at {d}x{d} — renegotiating for this size", .{ want_modifier, width, height });
            self.negotiateGlModifier(@intCast(width), @intCast(height));
            const retry_modifier = self.gl_modifier orelse {
                self.disableGpu("no modifier works at this size");
                return null;
            };
            break :blk gpu.api.createWithModifier(gpu.device, retry_modifier, @intCast(width), @intCast(height)) orelse {
                self.disableGpu("gbm allocation failed after renegotiation");
                return null;
            };
        };
        var planes: [gbm.MAX_PLANES]gbm.Plane = undefined;
        const plane_count = gpu.api.exportPlanes(bo, &planes) orelse {
            gpu.api.destroyBo(bo);
            self.disableGpu("dma-buf fd export failed");
            return null;
        };
        defer gbm.Api.closePlanes(planes[0..plane_count]);

        const params_id = self.allocId();
        const buffer_id = self.sendDmabufCreate(params_id, planes[0..plane_count], bo) catch {
            gpu.api.destroyBo(bo);
            self.disableGpu("dmabuf protocol send failed");
            return null;
        } orelse {
            gpu.api.destroyBo(bo);
            self.disableGpu("compositor rejected the dma-buf (params.failed)");
            return null;
        };

        var buffer: SurfaceBuffer = .{
            .id = buffer_id,
            .fd = -1,
            .memory = null,
            .width = width,
            .height = height,
            .stride = @intCast(bo.stride),
            .released = false,
            .gbm_api = gpu.api,
            .bo = bo,
        };

        // #277 S2 — 렌더 타깃까지 붙여 둔다. 매 frame 만들지 않고 buffer 수명과 함께
        // 간다 (buffer 는 재사용되므로). 블록은 import 용 fd 를 `defer` 로 바로 닫으려고 둔다.
        {
            const ctx = self.gl_context.?;
            // import 용 fd 를 다시 얻는다 — 위에서 프로토콜에 넘긴 fd 는 곧 닫힌다.
            var gl_planes: [gbm.MAX_PLANES]gbm.Plane = undefined;
            const gl_plane_count = gpu.api.exportPlanes(bo, &gl_planes) orelse {
                self.destroyBufferObject(buffer.id);
                buffer.deinit();
                self.disableGpu("dma-buf fd export for GL import failed");
                return null;
            };
            defer gbm.Api.closePlanes(gl_planes[0..gl_plane_count]);
            buffer.gl_target = ctx.importAsTarget(gl_planes[0..gl_plane_count], bo) orelse {
                self.destroyBufferObject(buffer.id);
                buffer.deinit();
                self.disableGpu("could not make the dma-buf a GL render target");
                return null;
            };
            buffer.gl_ctx = ctx;
        }

        return buffer;
    }

    /// `zwp_linux_buffer_params_v1` 왕복. `created` 면 server 가 할당한 wl_buffer
    /// id, `failed` 면 null.
    fn sendDmabufCreate(self: *Client, params_id: u32, planes: []const gbm.Plane, bo: gbm.Bo) !?u32 {
        // zwp_linux_dmabuf_v1.create_params (opcode 1).
        try self.sendArgs(self.linux_dmabuf_id, 1, &.{params_id});
        // params.add (opcode 1) — (fd, plane_idx, offset, stride, mod_hi, mod_lo).
        // **plane 마다 한 번씩** 보낸다 (#367 — 압축 modifier 는 메타데이터 평면을
        // 더 갖는다). modifier 는 plane 마다 같은 값을 반복한다 (프로토콜 계약).
        for (planes, 0..) |plane, i| {
            var msg = Msg.init(params_id, 1);
            try msg.putU32(@intCast(i));
            try msg.putU32(plane.offset);
            try msg.putU32(plane.stride);
            try msg.putU32(@truncate(bo.modifier >> 32));
            try msg.putU32(@truncate(bo.modifier & 0xffff_ffff));
            try msg.sendWithFd(self.wayland_fd, plane.fd);
        }
        {
            // params.create (opcode 2) — (width, height, format, flags).
            var msg = Msg.init(params_id, 2);
            try msg.putI32(@intCast(bo.width));
            try msg.putI32(@intCast(bo.height));
            try msg.putU32(gbm.FORMAT_ARGB8888);
            try msg.putU32(0);
            try msg.send(self.wayland_fd);
        }

        self.pending_dmabuf_params = params_id;
        self.pending_dmabuf_result = null;
        defer self.pending_dmabuf_params = 0;
        while (self.pending_dmabuf_result == null) try self.readAndDispatch();
        // params 객체는 결과와 무관하게 더 쓰지 않는다 (spec: create 이후 destroy).
        self.sendNoArgs(params_id, 0) catch {};
        return switch (self.pending_dmabuf_result.?) {
            .created => |bid| bid,
            .failed => null,
        };
    }

    /// u8 색 채널 → GL 의 0..1. 한 방향 변환만 한다 (왕복하면 1 비트가 깎인다 —
    /// `software_terminal.SolidRect` 주석 참고).
    fn colorF(v: u8) f32 {
        return @as(f32, @floatFromInt(v)) / 255.0;
    }

    /// #277 S2-4 — 사각형 목록 한 계층을 그린다.
    fn glDrawRects(
        self: *Client,
        ctx: egl.Context,
        batch: *gl_rects.Batch,
        rects: []const software_terminal.SolidRect,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        if (rects.len == 0) return;
        batch.clear();
        for (rects) |r| {
            batch.add(self.allocator, .{
                .x = @floatFromInt(r.x),
                .y = @floatFromInt(r.y),
                .w = @floatFromInt(r.w),
                .h = @floatFromInt(r.h),
                .color = .{ colorF(r.color.r), colorF(r.color.g), colorF(r.color.b), 1.0 },
            }, r.shade);
        }
        batch.flush(&ctx.api, viewport_w, viewport_h);
    }

    /// #277 S2-5 — chrome 명령 목록을 **순서 그대로** 그린다.
    ///
    /// 종류(사각형 / 글리프)나 clip 경계가 바뀌는 지점에서만 batch 를 flush 한다 —
    /// 그 지점이 곧 software 경로의 그리기 순서 경계다. 탭바 한 프레임에서 전환은
    /// 몇 번뿐이라 draw call 이 늘어나는 폭이 작다.
    ///
    /// 아이콘은 글리프와 같은 회색 atlas 를 쓰므로 같은 batch 에 들어간다.
    fn glDrawChrome(
        self: *Client,
        ctx: egl.Context,
        rect_batch: *gl_rects.Batch,
        text_batch: *gl_text.Batch,
        atlas: *gl_atlas.Atlas,
        items: []const software_terminal.ChromeItem,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        if (items.len == 0) return;
        const Kind = enum { none, rect, glyph };
        var kind: Kind = .none;
        var clip: [2]i32 = .{ 0, 0 };
        rect_batch.clear();
        text_batch.clear();

        for (items) |item| {
            const item_kind: Kind = switch (item) {
                .rect => .rect,
                .glyph, .icon => .glyph,
            };
            const item_clip: [2]i32 = switch (item) {
                .glyph => |g| .{ g.clip_x0, g.clip_x1 },
                else => .{ 0, @trunc(viewport_w) },
            };
            if (kind != .none and (item_kind != kind or !std.mem.eql(i32, &item_clip, &clip))) {
                self.glFlushChrome(ctx, rect_batch, text_batch, atlas, kind == .rect, clip, viewport_w, viewport_h);
            }
            kind = item_kind;
            clip = item_clip;

            switch (item) {
                .rect => |r| rect_batch.add(self.allocator, .{
                    .x = @floatFromInt(r.x),
                    .y = @floatFromInt(r.y),
                    .w = @floatFromInt(r.w),
                    .h = @floatFromInt(r.h),
                    .color = .{ colorF(r.color.r), colorF(r.color.g), colorF(r.color.b), 1.0 },
                }, r.shade),
                .glyph => |g| self.glAddGlyph(ctx, text_batch, atlas, &g.item, clip, viewport_w, viewport_h),
                .icon => |ic| {
                    // #584 ① — 글리프와 같은 안전망. 아이콘도 gray surface 를 쓰므로 여기서 찰 수 있다.
                    var entry_opt = atlas.iconEntry(&ctx.api, self.allocator, ic.kind, ic.size, ic.stroke);
                    if (entry_opt == null and atlas.full != null) {
                        glFlushText(ctx, text_batch, atlas, clip, viewport_w, viewport_h);
                        atlas.resetFull();
                        entry_opt = atlas.iconEntry(&ctx.api, self.allocator, ic.kind, ic.size, ic.stroke);
                    }
                    const entry = entry_opt orelse continue;
                    text_batch.add(self.allocator, .{
                        .x = @floatFromInt(ic.x),
                        .y = @floatFromInt(ic.y),
                        .w = @floatFromInt(entry.w),
                        .h = @floatFromInt(entry.h),
                        .entry = entry,
                        .color = .{ colorF(ic.color.r), colorF(ic.color.g), colorF(ic.color.b), 1.0 },
                    });
                },
            }
        }
        if (kind != .none) {
            self.glFlushChrome(ctx, rect_batch, text_batch, atlas, kind == .rect, clip, viewport_w, viewport_h);
        }
    }

    /// clip 이 화면 전체가 아니면 `glScissor` 로 자른다. scissor 는 `gl_FragCoord`
    /// 와 같은 window 좌표계라 세로는 손대지 않고 가로만 준다 (#277 S0-b — 우리
    /// FBO 는 GL y=0 행이 화면 최상단이다).
    fn glFlushChrome(
        self: *Client,
        ctx: egl.Context,
        rect_batch: *gl_rects.Batch,
        text_batch: *gl_text.Batch,
        atlas: *gl_atlas.Atlas,
        is_rect: bool,
        clip: [2]i32,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        _ = self;
        if (!is_rect) {
            glFlushText(ctx, text_batch, atlas, clip, viewport_w, viewport_h);
            return;
        }
        const clipped = glClipped(clip, viewport_w);
        if (clipped) glApplyClip(ctx, clip, viewport_h);
        rect_batch.flush(&ctx.api, viewport_w, viewport_h);
        rect_batch.clear();
        if (clipped) ctx.api.disable(egl.GL_SCISSOR_TEST);
    }

    fn glClipped(clip: [2]i32, viewport_w: f32) bool {
        return clip[0] > 0 or clip[1] < @as(i32, @trunc(viewport_w));
    }

    fn glApplyClip(ctx: egl.Context, clip: [2]i32, viewport_h: f32) void {
        ctx.api.enable(egl.GL_SCISSOR_TEST);
        ctx.api.scissor(clip[0], 0, @max(0, clip[1] - clip[0]), @trunc(viewport_h));
    }

    /// 텍스트 batch 를 지금 그린다. **`clip` 을 함께 받는 것이 요점이다** — chrome 은 항목마다
    /// clip 이 달라서 (탭 제목이 탭 밖으로 새지 않게 자른다), 그 clip 을 빼고 그리면 글자가
    /// 탭 경계를 넘는다.
    ///
    /// [#584](https://github.com/ensky0/tildaz/issues/584) ① 의 안전망도 이 자리를 쓴다 —
    /// atlas 가 프레임 중간에 차면 *지금까지 쌓은 정점*을 이 함수로 먼저 그린 뒤 비운다.
    /// 그래서 chrome 한가운데서 차도 clip 이 유지된다.
    fn glFlushText(
        ctx: egl.Context,
        text_batch: *gl_text.Batch,
        atlas: *gl_atlas.Atlas,
        clip: [2]i32,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        const clipped = glClipped(clip, viewport_w);
        if (clipped) glApplyClip(ctx, clip, viewport_h);
        text_batch.flush(&ctx.api, atlas, viewport_w, viewport_h);
        text_batch.clear();
        if (clipped) ctx.api.disable(egl.GL_SCISSOR_TEST);
    }

    /// #277 S2-4 — 글리프 목록 한 계층을 그린다. atlas 에 없는 글리프는 여기서
    /// 업로드된다 (목록이 이미 raster 결과를 들고 있어 폰트를 다시 조회하지 않는다).
    ///
    /// 위치는 목록의 값 그대로다. 컬러 글리프만 공통 `colorGlyphFit` 으로 대상
    /// 사각형을 구하는데, 그 함수는 software 경로의 `drawGlyphBgra` 도 쓴다.
    fn glDrawGlyphs(
        self: *Client,
        ctx: egl.Context,
        batch: *gl_text.Batch,
        atlas: *gl_atlas.Atlas,
        items: []const software_terminal.GlyphItem,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        if (items.len == 0) return;
        batch.clear();
        // 이 계층은 화면 전체라 자를 것이 없다. #584 ① 의 안전망 flush 도 같은 clip 을 쓴다.
        const clip: [2]i32 = .{ 0, @intFromFloat(@trunc(viewport_w)) };
        for (items) |*item| self.glAddGlyph(ctx, batch, atlas, item, clip, viewport_w, viewport_h);
        batch.flush(&ctx.api, atlas, viewport_w, viewport_h);
    }

    /// 글리프 하나를 atlas 에 확보하고 정점을 쌓는다. 위치는 목록의 값 그대로다 —
    /// 컬러 글리프만 공통 `colorGlyphFit` 으로 대상 사각형을 구하는데, 그 함수는
    /// software 경로의 `drawGlyphBgra` 도 쓴다.
    fn glAddGlyph(
        self: *Client,
        ctx: egl.Context,
        batch: *gl_text.Batch,
        atlas: *gl_atlas.Atlas,
        item: *const software_terminal.GlyphItem,
        clip: [2]i32,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        var entry_opt = atlas.glyphForItem(&ctx.api, self.allocator, item);
        if (entry_opt == null and atlas.full != null) {
            // #584 ① — atlas 가 이 프레임 중간에 찼다. **지금까지 쌓은 정점을 먼저 그린다.**
            // 그 정점들의 UV 는 비우기 전 좌표를 가리키므로 (UV 는 `Batch.add` 시점에 굽는다),
            // 비운 뒤에 그리면 그 자리에 새로 올라온 다른 글리프가 그려진다.
            glFlushText(ctx, batch, atlas, clip, viewport_w, viewport_h);
            atlas.resetFull();
            // 재시도는 한 번뿐이다 — 또 실패하면 그림 하나가 atlas 보다 큰 경우라 이 셀을
            // 건너뛴다 (Windows `emitClusterInstance` 와 같은 규칙, 무한 루프가 없다).
            entry_opt = atlas.glyphForItem(&ctx.api, self.allocator, item);
        }
        const entry = entry_opt orelse return;
        if (entry.is_color) {
            const fit = software_terminal.colorGlyphFit(item.w, item.h, item.glyph.width, item.glyph.height) orelse return;
            batch.add(self.allocator, .{
                .x = @floatFromInt(item.x + fit.off_x),
                .y = @floatFromInt(item.y + fit.off_y),
                .w = @floatFromInt(fit.w),
                .h = @floatFromInt(fit.h),
                .entry = entry,
                // 컬러 텍셀을 그대로 쓴다 — rgb 는 무시되고 알파만 곱해진다.
                .color = .{ 0, 0, 0, 1.0 },
            });
            return;
        }
        batch.add(self.allocator, .{
            .x = @floatFromInt(item.x),
            .y = @floatFromInt(item.y),
            .w = @floatFromInt(entry.w),
            .h = @floatFromInt(entry.h),
            .entry = entry,
            .color = .{ colorF(item.fg.r), colorF(item.fg.g), colorF(item.fg.b), 1.0 },
        });
    }

    /// buffer 의 픽셀을 채운다. GPU buffer 는 GL 이 렌더 타깃 (`gl_target`) 에 그리고,
    /// software buffer 는 CPU 가 상주 mapping 에 바로 그린다 (`paintBuffer`). 두 경로는
    /// 같은 그리기 목록을 쓴다 (아래 주석).
    ///
    /// false = 이번 frame 을 그리지 못했다. 호출처는 attach 하지 않는다 (덜 그린
    /// buffer 를 붙이면 깨진 화면이 보인다).
    fn paintIntoBuffer(self: *Client, buffer: *SurfaceBuffer) bool {
        // #277 S2-4 — GL 경로. **그리기 목록은 CPU 경로와 같은 수집기가 만든다**
        // (`buildGlFrame` → `collectTerminalLayer`). 여기서 하는 일은 그 목록을
        // 정점으로 옮기는 것뿐이고, "무엇을 어디에" 는 한 글자도 다시 쓰지 않는다.
        //
        // dialog 만 이 경로 밖이다 — layer-shell dialog surface 는 항상 `wl_shm` 이라
        // GPU buffer 가 붙지 않는다.
        if (buffer.gl_target) |target| {
            const ctx = buffer.gl_ctx orelse return false;
            // #393 — render(그리기, present 제외) 계측. 목록 생성부터 `glFlush`
            // 까지가 범위이고, 이 자리는 Windows 의 마지막 draw 제출 ·
            // macOS 의 `endEncoding` 과 같다 (표시는 `attachAndCommit` = present).
            // `glFinish` 가 아니라 `flush` 라 GPU 실행 대기는 안 섞인다.
            //
            // #362 때는 `buildGlFrame` 만 GPU 타이밍 스위치에서 쟀다. 그러면 같은
            // 이름의 카운터가 platform 마다 다른 것을 재고, 기본 설정 (GL 경로 +
            // `TILDAZ_GPU_TIMING` 없음) 에서는 아예 안 찍힌다.
            const render_t0 = perf.now();
            const theme = self.config.theme orelse fallback_theme;

            var titles_storage: [session_core.MAX_TABS][]const u8 = undefined;
            var pane_storage: [pane_layout.MAX_PANES_PER_TAB]pane_draw.PaneDraw = undefined;
            var sep_storage: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
            var frame: software_terminal.GlFrame = .{
                .background = theme.background,
                .layer = self.renderer.emptyLayer(),
            };
            if (self.session) |*session| {
                if (session.activeTab() != null) {
                    // #362 의 "목록 생성 비용" 은 `TILDAZ_GPU_TIMING=1` 의 gpu 로그가
                    // update / collect / cell walk 로 나눠 찍는다 (아래 블록) —
                    // 여기서 따로 재지 않는다.
                    frame = self.renderer.buildGlFrame(self.allocator, self.frameInputs(
                        session,
                        buffer.width,
                        buffer.height,
                        &titles_storage,
                        &pane_storage,
                        &sep_storage,
                    ));
                }
            }

            if (self.gpu_timer) |*t| t.begin(&ctx.api);
            ctx.api.bindFramebuffer(egl.GL_FRAMEBUFFER, target.framebuffer);
            ctx.api.viewport(0, 0, buffer.width, buffer.height);
            ctx.api.clearColor(
                colorF(frame.background.r),
                colorF(frame.background.g),
                colorF(frame.background.b),
                colorF(self.renderer.opacity_alpha),
            );
            ctx.api.clear(egl.GL_COLOR_BUFFER_BIT);
            // L13-γ — 알파는 `glClear` 가 칠한 `opacity_alpha` 하나로 끝낸다. 이후
            // 드로가 알파를 건드리지 못하게 막으면 software 경로가 마지막에 도는
            // "alpha sweep" 과 정확히 같은 결과가 된다. 막지 않으면 사각형이 그린
            // 자리만 불투명해져 반투명 창이 얼룩진다.
            ctx.api.colorMask(1, 1, 1, 0);

            const viewport_w: f32 = @floatFromInt(buffer.width);
            const viewport_h: f32 = @floatFromInt(buffer.height);
            if (self.gl_batch) |*batch| {
                if (self.gl_text_batch) |*text_batch| {
                    if (self.gl_atlas_store) |*atlas| {
                        // 목록 순서 그대로 (`TerminalLayer` 참고). 계층마다 flush 하는
                        // 것이 곧 그 순서를 지키는 방법이다.
                        self.glDrawChrome(ctx, batch, text_batch, atlas, frame.layer.chrome_before.items, viewport_w, viewport_h);
                        self.glDrawRects(ctx, batch, frame.layer.cell_bg.items, viewport_w, viewport_h);
                        self.glDrawGlyphs(ctx, text_batch, atlas, frame.layer.glyphs.items, viewport_w, viewport_h);
                        self.glDrawRects(ctx, batch, frame.layer.overlay.items, viewport_w, viewport_h);
                        self.glDrawRects(ctx, batch, frame.layer.preedit_bg.items, viewport_w, viewport_h);
                        self.glDrawGlyphs(ctx, text_batch, atlas, frame.layer.preedit_glyphs.items, viewport_w, viewport_h);
                        self.glDrawChrome(ctx, batch, text_batch, atlas, frame.layer.chrome_after.items, viewport_w, viewport_h);
                    }
                }
            }
            ctx.api.colorMask(1, 1, 1, 1);

            // compositor 는 dma-buf 의 implicit fence 를 기다린다. glFinish 로
            // 동기 대기하면 그 비용이 프레임 시간에 섞이므로 flush 만 한다.
            ctx.api.flush();
            perf.addTimed(&perf.render, render_t0);
            if (self.gpu_timer) |*t| {
                t.end(&ctx.api);
                self.gpu_timer_frames += 1;
                // 120 프레임마다 한 줄. 매 프레임 찍으면 로그가 계측을 방해한다.
                if (self.gpu_timer_frames % 120 == 0) {
                    if (t.averageNs()) |avg| {
                        const nf = @max(software_terminal.acc_frames, 1);
                        // #393 — 예전엔 `perf.render` 평균을 `[total]` 로 함께 찍었다.
                        // 그런데 `perf.snapshot` 은 읽으면서 카운터를 0 으로 비우므로
                        // (`swap(0)`) 덤프 (Ctrl+Shift+F12) 의 render 값을 120 프레임
                        // 마다 깎았다. 값도 `update + collect` 와 중복이라 없앴다.
                        log.appendLine("gpu", "frame CPU avg update={d:.1} collect={d:.1} µs (cell walk {d:.1}) (frames {d})", .{
                            @as(f64, @floatFromInt(software_terminal.acc_update_ns)) / @as(f64, @floatFromInt(nf)) / 1000.0,
                            @as(f64, @floatFromInt(software_terminal.acc_collect_ns)) / @as(f64, @floatFromInt(nf)) / 1000.0,
                            @as(f64, @floatFromInt(software_terminal.acc_cells_ns)) / @as(f64, @floatFromInt(nf)) / 1000.0,
                            software_terminal.acc_frames,
                        });
                        software_terminal.acc_update_ns = 0;
                        software_terminal.acc_collect_ns = 0;
                        software_terminal.acc_cells_ns = 0;
                        software_terminal.acc_frames = 0;
                        log.appendLine("gpu", "frame GPU avg {d:.1} µs (samples {d}, discarded {d}, {d}x{d}, modifier=0x{x:0>16} plane={d})", .{
                            @as(f64, @floatFromInt(avg)) / 1000.0,
                            t.samples,
                            t.discarded,
                            buffer.width,
                            buffer.height,
                            self.gl_modifier orelse 0,
                            self.gl_plane_count,
                        });
                    }
                    t.reset();
                }
            }
            return true;
        }
        // GPU buffer 는 모두 GL 렌더 타깃을 갖는다 (#764 — CPU 로 그리는 중간 경로를 없앴다).
        // 여기 오는 것은 software buffer 뿐이고, 상주 mapping 이 없으면 그리지 않는다.
        const memory = buffer.memory orelse return false;
        self.paintBuffer(memory, buffer.width, buffer.height, buffer.stride);
        return true;
    }

    fn createBuffer(self: *Client, width: i32, height: i32) !SurfaceBuffer {
        // #277 — GPU 경로 우선. 실패하면 아래 software 경로로 그대로 흘러간다
        // (`disableGpu` 가 이미 불려서 다음 frame 부터는 시도조차 하지 않는다).
        if (self.gpu_enabled) {
            if (self.createDmabufBuffer(width, height)) |gpu_buffer| {
                var owned = gpu_buffer;
                if (self.paintIntoBuffer(&owned)) return owned;
                self.destroyBufferObject(owned.id);
                owned.deinit();
                self.disableGpu("GL paint failed (new buffer)");
            }
        }

        const stride: i32 = width * 4;
        const size_i32: i32 = stride * height;
        const size: usize = @intCast(size_i32);
        const pool_id = self.allocId();
        const new_buffer_id = self.allocId();

        const fd = try createMemfd("tildaz-wayland-buffer");
        errdefer closeFd(fd);
        // #451 — `posix.ftruncate` 가 없어졌다. `Io.File.setLength` 가 그 자리다
        // (릴리즈 노트 *fs.File.setEndPos ➡️ std.Io.File.setLength*).
        try (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).setLength(self.rt.io, size);

        const memory = try posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);

        self.paintBuffer(memory, width, height, stride);

        try self.sendCreatePool(fd, size_i32, pool_id);
        try self.sendArgs(pool_id, 0, &.{
            new_buffer_id,
            0,
            @intCast(width),
            @intCast(height),
            @intCast(stride),
            shm_format_argb8888,
        });
        try self.sendNoArgs(pool_id, 1);

        return .{
            .id = new_buffer_id,
            .fd = fd,
            .memory = memory,
            .width = width,
            .height = height,
            .stride = stride,
            .released = false,
        };
    }

    /// #277 S2-5 — 한 프레임의 렌더 입력을 모은다. **CPU 경로(`paintBuffer`)와 GL
    /// 경로(`paintIntoBuffer`)가 같은 함수를 쓴다** — 입력이 갈리면 그리기 목록을
    /// 공유해도 소용이 없다.
    ///
    /// `titles_storage` 는 호출처 stack 이고 반환값이 그 안을
    /// 가리킨다 — paint 가 끝날 때까지 살아 있어야 한다.
    fn frameInputs(
        self: *Client,
        session: *session_core.SessionCore,
        width: i32,
        height: i32,
        titles_storage: *[session_core.MAX_TABS][]const u8,
        /// #483 — pane 목록과 분할선의 저장 공간. `FrameInputs` 가 이 안을 가리킨다.
        pane_storage: *[pane_layout.MAX_PANES_PER_TAB]pane_draw.PaneDraw,
        sep_storage: *[pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator,
    ) software_terminal.FrameInputs {
        const tabs = session.tabsSlice();
        const count = @min(tabs.len, titles_storage.len);
        for (tabs[0..count], 0..) |group, i| {
            // #483 3단계 — 탭바 제목은 그 탭의 활성 pane 의 것.
            const t = group.activeTab();
            titles_storage[i] = t.title[0..t.title_len];
        }
        // L12-γ — tab_layout.compute 로 arrow/plus/tab area 영역 분할. override 가
        // false 면 ensureActiveVisible 로 활성 탭이 보이는 위치로 scroll_x 보정.
        // compute / ensureActiveVisible 둘 다 cross-platform pure function —
        // side effect 없음, client field 갱신은 여기서.
        const layout_inputs = tab_layout.Inputs{
            .viewport_w = @floatFromInt(width),
            .tab_count = @intCast(count),
            .tab_w = @floatFromInt(self.renderer.tabWidthPx()),
            .arrow_w = @floatFromInt(self.renderer.tabArrowWPx()),
            .plus_w = @floatFromInt(self.renderer.tabPlusWPx()),
            .plus_enabled = self.tabPlusEnabled(),
            .close_w = @floatFromInt(self.renderer.tabCloseWPx()),
            .more_w = @floatFromInt(self.renderer.tabMoreWPx()),
            .scroll_x = self.tab_scroll_x,
        };
        const layout = tab_layout.compute(layout_inputs);
        if (!self.tab_scroll_override) {
            self.tab_scroll_x = tab_layout.ensureActiveVisible(layout_inputs, layout, @intCast(session.active_tab));
        }
        // #483 4b — 활성 탭의 pane 마다 `PaneDraw` 하나 (`pane_layout.layout` 순서). rect 는 탭바를 뺀
        // 영역을 트리로 나눈 것 — pane 하나면 `{0, tab_bar_h, W, H − tab_bar_h}` 라 2단계와 같은 값이다.
        // 영역은 이 프레임의 buffer 크기로 잡는다 (격자는 `ensureSessionGrid` 가 창 크기로 잡는데,
        // 둘이 다른 순간은 configure 직후 한 프레임뿐이다).
        const tab_bar_h = self.renderer.tabBarHeightPx(count);
        const area: pane_layout.Rect = .{ .x = 0, .y = tab_bar_h, .w = width, .h = height - tab_bar_h };
        const m = self.paneMetrics();
        const group = session.activeGroup().?;
        var rect_buf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.PaneRect = undefined;
        const lay = group.layout(area, m, &rect_buf);
        const seps = group.separators(area, m, sep_storage);
        // 4c — 드래그 중이면 트리 복사본에 놓아 보고 그 분할선 자리를 고스트로 (스냅 · 최소 크기 판정을
        // 실제 놓기와 같은 함수가 한다). 놓을 수 없는 자리면 고스트 없음.
        var ghost: ?pane_layout.Rect = null;
        if (self.sep_drag) |d| {
            var trial = group.tree;
            if (trial.setSeparatorPx(d.node, d.px, area, m) != null) {
                var gbuf: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
                for (pane_layout.separators(&trial, area, m, &gbuf)) |s| {
                    if (s.node == d.node) ghost = s.rect;
                }
            }
        }
        var active_rect: ?pane_layout.Rect = null;
        // #646 — 검색바가 맨 아랫줄 (프롬프트) 을 가리지 않도록 활성 pane 격자의 아래
        // 가장자리를 잰다. `rect.h` 가 아니라 **줄 수 × 셀 높이** 인 이유는 격자가 pane
        // 높이에 딱 안 떨어져 자투리가 남기 때문이다.
        var active_grid_bottom_px: ?i32 = null;
        // #675 — 검색바는 활성 pane 의 오른쪽 아래에 뜬다. 그 pane 의 사각형.
        var active_pane_px: ?pane_layout.Rect = null;
        const search_focused_now = self.searchFocused();
        // #646 — 이번 프레임의 검색바 배치를 재서 **남겨 둔다** (`search_geom`). 마우스 히트
        // 테스트가 그린 것과 같은 사각형을 봐야 하는데, 격자 바닥은 pane 배치를 돌아야 나오는
        // 값이라 마우스 경로에서 다시 구하면 어긋날 여지가 생긴다. 실제 대입은 아래 루프가
        // `active_grid_bottom_px` 를 채운 뒤에 한다.
        for (lay, 0..) |pr, i| {
            const t = group.panes[pr.pane].?;
            const is_active = pr.pane == group.active_pane;
            if (is_active) {
                active_pane_px = pr.rect;
                active_grid_bottom_px = pr.rect.y + @as(i32, @intCast(m.pad)) +
                    @as(i32, @intCast(t.terminal.rows)) * @as(i32, @intCast(m.cell_h));
            }
            // 최대화 중이면 pane 하나여도 넘긴다 — 네 변 amber 가 최대화 표시다 (2026-08-27 결정 A).
            if (is_active and (lay.len > 1 or group.zoomed != null)) active_rect = pr.rect;
            pane_storage[i] = .{
                .terminal = &t.terminal,
                .state = &t.render_state,
                .rect = pr.rect,
                .cell_w = m.cell_w,
                .cell_h = m.cell_h,
                .pad = m.pad,
                .scrollbar_w = @floatFromInt(m.scrollbar_w),
                .scrollbar_min_thumb_h = @floatFromInt(self.renderer.scrollbarMinThumbHPx()),
                // 단일 탭의 컨트롤 스트립 (#329) 아래로 track 을 내린다 — 오른쪽 위 pane 만.
                .scrollbar_top_inset = self.paneScrollbarTopInset(pr.rect, area),
                // IME 조합 글자는 키보드가 가는 pane (활성) 에만. #530 — IME preedit 이 없으면 dead key 조합 중 표시
                // (`compose_preview`) 를 같은 자리에 (둘 다 있으면 IME 가 우선).
                .preedit_utf8 = if (!is_active) "" else if (self.renderer.preedit_text.len > 0) self.renderer.preedit_text else self.renderer.compose_preview,
                .blink_faint = self.gate.blink_phase,
                .search = &t.search,
                // #647 — hover 는 창에 하나뿐이라 활성 pane 에만 싣는다.
                .link_hover = if (is_active) &self.link_hover else null,
                .is_active = is_active,
            };
        }

        // 스크롤바 판정은 그리는 쪽과 같은 기준이다 — 스크롤백이 보이는 영역보다 길면 뜬다
        // (`scrollbar.geom`).
        {
            const t = group.activeTab();
            const sb = t.terminal.screens.active.pages.scrollbar();
            const sp = active_pane_px orelse area;
            self.search_geom = .{
                .pane = search_bar.paneRectPt(sp.x, sp.y, sp.w, sp.h, self.renderer.scale),
                .cell_w_pt = @as(f32, @floatFromInt(self.renderer.font_ctx.cell_width_px)) / self.renderer.scale,
                .cell_h_pt = @as(f32, @floatFromInt(self.renderer.font_ctx.cell_height_px)) / self.renderer.scale,
                .scrollbar_w_pt = if (sb.total > sb.len)
                    @as(f32, @floatFromInt(ui_metrics.SCROLLBAR_W_PT))
                else
                    0,
                .grid_bottom_pt = if (active_grid_bottom_px) |px|
                    @as(f32, @floatFromInt(px)) / self.renderer.scale
                else
                    0,
            };
        }

        return .{
            .panes = pane_storage[0..lay.len],
            .separators = seps,
            .pane_area = area,
            .active_pane_rect = active_rect,
            .zoomed = group.zoomed != null,
            .drag_ghost = ghost,
            .theme = self.config.theme orelse fallback_theme,
            .width = width,
            .height = height,
            .tab_titles = titles_storage[0..count],
            .active_tab_idx = session.active_tab,
            .layout = layout,
            .tab_scroll_x = self.tab_scroll_x,
            .drag_view = self.tab_drag.view(),
            .tab_hover = self.tab_hover,
            .menu_ui = .{
                .open = self.command_menu_open,
                .hover = self.command_menu_hover,
                .focused = self.command_menu_focus,
                .first_visible = self.command_menu_first,
                .fullscreen_workarea = self.fullscreen_mode == .avoid,
            },
            // #682 — `init` 에서 한 번 만든 표.
            .menu_hints = &self.menu_hints,
            // #376 — main loop 의 blink 게이트가 방금 갱신한 값을 그대로 내린다. 렌더러가
            // 시계를 다시 읽으면 500 ms 경계에서 게이트와 화면이 갈릴 수 있다.
            .blink_faint = self.gate.blink_phase,
            // #646 — 검색바는 활성 pane 의 상태를 비춘다. 배치는 바로 위에서 잰 값이다.
            .search_ui = search_bar.uiFrom(
                &group.activeTab().search,
                if (search_focused_now) self.preedit_text.items else &.{},
                search_focused_now,
                self.search_hover,
                @as(f32, @floatFromInt(self.renderer.tab_font_ctx.cell_width_px)) / self.renderer.scale,
                self.search_geom,
            ),
        };
    }

    fn paintBuffer(self: *Client, memory: []u8, width: i32, height: i32, stride: i32) void {
        // #160 — render(그리기, present 제외) 계측. Windows renderer/windows.zig 동등.
        const render_t0 = perf.now();
        defer perf.addTimed(&perf.render, render_t0);
        if (self.session) |*session| {
            if (session.activeTab() != null) {
                // Titles slice / hotkey 힌트는 **호출처 stack** 에 둔다 —
                // `FrameInputs` 가 그 안을 가리키므로 paint 동안만 valid 하다.
                var titles_storage: [session_core.MAX_TABS][]const u8 = undefined;
                var pane_storage: [pane_layout.MAX_PANES_PER_TAB]pane_draw.PaneDraw = undefined;
                var sep_storage: [pane_layout.MAX_PANES_PER_TAB]pane_layout.Separator = undefined;
                const in = self.frameInputs(session, width, height, &titles_storage, &pane_storage, &sep_storage);
                self.renderer.paint(self.allocator, memory, stride, in);
                return;
            }
        }
        fillBuffer(memory, width, height, stride);
    }

    fn attachAndCommit(self: *Client, buffer: SurfaceBuffer) !void {
        // #160 — present(attach + damage + commit) 계측. Windows present(swap) 동등.
        const present_t0 = perf.now();
        defer perf.addTimed(&perf.present, present_t0);
        // #441 축 ② — 대기 중인 키가 있으면 여기까지가 그 키의 응답 지연이다.
        // `defer` 는 LIFO 라 이 줄이 위의 `addTimed` 보다 먼저 돌지만, 둘 다 attach +
        // commit 을 마친 함수 종료 시점이라 present 이후인 것은 같다. `completeInput`
        // 은 자기가 `now()` 를 다시 부르므로 순서 차이가 값에 섞이지 않는다.
        defer perf.completeInput();
        defer perf.completeOutput();
        defer perf.completeEcho(); // #473
        // wl_surface.attach (opcode 1) — (buffer_id, x=0, y=0).
        try self.sendArgs(self.surface_id, 1, &.{ buffer.id, 0, 0 });
        // wl_surface.damage_buffer (opcode 9) — viewport 적용된 surface 에서는
        // `wl_surface.damage` (surface-local 좌표) 가 modeled scale 누적으로
        // 부정확. `damage_buffer` 는 buffer-local 좌표 (= physical) 라 viewport
        // 와 무관하게 일관. 시연 사이클 (KDE 170%) 에서 타이핑마다 1-frame
        // 노이즈 (배경 비침) 추적 — `damage` 를 surface coords 로 보내며 viewport
        // scale 의 sub-pixel 정렬과 충돌하던 게 후보.
        try self.sendArgs(self.surface_id, 9, &.{
            0,
            0,
            @intCast(buffer.width),
            @intCast(buffer.height),
        });
        // wl_surface.frame (opcode 3) — compositor 가 next frame 준비됐을 때
        // wl_callback.done 발신. spec 상 *commit 전에* request — pending state
        // 의 일부로 atomic 적용. issue #196: KDE Plasma 6 fractional scaling
        // 의 잔류 flicker (타이핑 burst 마다 짧은 시각 disturbance) 대응.
        // 미throttle 하면 user typing 속도 따라 60Hz 보다 빠르게 commit → KWin
        // shader-scaling tick 과 비동기. frame callback 을 한 번 받기 전까지
        // 다음 commit skip 하면 자연스럽게 vsync 와 정렬.
        const callback_id = self.allocId();
        try self.sendNewId(self.surface_id, 3, callback_id);
        self.frame_callback_id = callback_id;
        self.awaiting_frame = true;
        // wl_surface.commit (opcode 6) — pending double-buffered state apply.
        try self.sendNoArgs(self.surface_id, 6);
    }

    fn roundtrip(self: *Client) !void {
        const callback_id = self.allocId();
        self.wait_callback_id = callback_id;
        self.wait_callback_done = false;
        try self.sendNewId(display_id, 0, callback_id);
        while (!self.wait_callback_done) {
            try self.readAndDispatch();
        }
    }

    fn readAndDispatch(self: *Client) !void {
        if (self.input_len == self.input.len) return error.WaylandReadBufferFull;
        const n = try self.recvWaylandBytes(self.input[self.input_len..]);
        if (n == 0) return error.WaylandConnectionClosed;
        self.input_len += n;
        try self.dispatchBuffered();
    }

    fn recvWaylandBytes(self: *Client, buf: []u8) !usize {
        var iov = [_]posix.iovec{.{
            .base = buf.ptr,
            .len = buf.len,
        }};
        var control: [cmsgSpace(@sizeOf(c_int) * 8)]u8 align(@alignOf(Cmsghdr)) = @splat(0);
        var msg = posix.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = iov.len,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };

        while (true) {
            const rc = linux.recvmsg(self.wayland_fd, &msg, linux.MSG.CMSG_CLOEXEC);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if ((msg.flags & linux.MSG.CTRUNC) != 0) return error.WaylandControlMessageTruncated;
                    try self.storeReceivedFds(control[0..msg.controllen]);
                    return @intCast(rc);
                },
                .INTR => continue,
                .AGAIN => return 0,
                else => return error.WaylandReadFailed,
            }
        }
    }

    fn storeReceivedFds(self: *Client, control: []const u8) !void {
        var offset: usize = 0;
        while (offset + @sizeOf(Cmsghdr) <= control.len) {
            const hdr: *const Cmsghdr = @ptrCast(@alignCast(control.ptr + offset));
            if (hdr.len < @sizeOf(Cmsghdr) or offset + hdr.len > control.len) return error.WaylandBadControlMessage;
            if (hdr.level == linux.SOL.SOCKET and hdr.type == 1) {
                const data_start = offset + cmsgAlign(@sizeOf(Cmsghdr));
                const data_end = offset + hdr.len;
                var data_offset = data_start;
                while (data_offset + @sizeOf(c_int) <= data_end) : (data_offset += @sizeOf(c_int)) {
                    const fd: *const c_int = @ptrCast(@alignCast(control.ptr + data_offset));
                    try self.received_fds.append(self.allocator, fd.*);
                }
            }
            offset += cmsgAlign(hdr.len);
        }
    }

    fn pollAndDispatch(self: *Client, timeout_ms: i32) !void {
        if (self.input_len > 0) {
            try self.dispatchBuffered();
            return;
        }

        // #198 — wayland fd + toggle listener fd 둘 다 polling. listener fd 가
        // -1 (생성 실패 또는 비활성) 이면 OS poll 이 자동 skip (POSIX 표준).
        // #770 — 앞 다섯 자리는 고정이고, 그 뒤에 D-Bus watch 가 붙는다 (`dbus.WatchSet`).
        const fixed_fds = 5;
        var fds: [fixed_fds + dbus.WatchSet.max]posix.pollfd = undefined;
        fds[0..fixed_fds].* = .{
            .{
                .fd = self.wayland_fd,
                .events = posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP,
                .revents = 0,
            },
            .{
                .fd = self.toggle_listener_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            },
            // #439 — PTY 출력 도착 통보. 이것이 없으면 유휴에서 `timeout_ms` 가 유일한
            // 깨우기라 그 값이 그대로 응답 지연이 된다.
            .{
                .fd = self.output_eventfd,
                .events = posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = self.sway_reload_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = self.hyprland_reload_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            },
        };
        var dbus_watch_buf: [dbus.WatchSet.max]*dbus.DBusWatch = undefined;
        var dbus_watch_count: usize = 0;
        if (self.dbus_watches_installed) {
            if (self.dbus_session) |*bus| {
                dbus_watch_count = self.dbus_watches.pollEntries(&bus.api, fds[fixed_fds..], &dbus_watch_buf);
            }
        }
        const n = try posix.poll(fds[0 .. fixed_fds + dbus_watch_count], timeout_ms);
        if (n == 0) return;
        if ((fds[0].revents & posix.POLL.NVAL) != 0) return error.WaylandConnectionClosed;
        if ((fds[0].revents & (posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP)) != 0) {
            try self.readAndDispatch();
        }
        // #439 — 출력 통보. **비우기만 한다** — 드레인과 렌더는 이 함수를 부른 메인 루프가
        // iteration 마다 이미 하므로 (`drainOutputForRender` → `maybeRedraw`), 여기서 할 일은
        // 카운터를 0 으로 되돌려 다음 도착이 다시 깨울 수 있게 하는 것뿐이다. 그래서 Linux 는
        // 렌더 경로를 건드리지 않는다 (Windows · macOS 는 렌더가 프레임 tick 에만 묶여 있어
        // 사정이 다르다).
        if (self.output_eventfd >= 0 and (fds[2].revents & posix.POLL.IN) != 0) {
            // #814 — **비운 뒤에** coalescing 을 푼다. 반대로 (풀고 비우면) 그 사이에 read thread
            // 가 쓴 통보를 이 `read` 가 지운다. 그러면 플래그는 서 있는데 eventfd 는 비어, 그 뒤
            // 통보가 전부 건너뛰어지고 메인 루프는 다음 Wayland 사건까지 잔다. 폭포에서 ring 이
            // 차 read thread 도 함께 자서 `plain` 처리량이 반 아래로 떨어졌다 (#812 ⑰ 계측).
            //
            // 비운 뒤 풀기 전에 온 출력은 통보를 건너뛰지만 이미 ring 에 있어 이 바퀴의 드레인이
            // 처리한다. 그래서 `swap` (acq_rel) 으로 푼다 — read thread 가 플래그를 세운 RMW 와
            // 동기화돼야 그 앞의 ring 쓰기가 드레인에 보인다. libuv `uv__async_io` 도 먼저 읽고
            // 그다음 플래그를 내린다.
            var counter: u64 = undefined;
            _ = posix.read(self.output_eventfd, std.mem.asBytes(&counter)) catch {};
            _ = self.output_wake_pending.swap(false, .acq_rel);
        }
        if (self.sway_reload_fd >= 0 and (fds[3].revents & (posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP)) != 0) {
            self.handleSwayReloadEvent();
        }
        if (self.hyprland_reload_fd >= 0 and (fds[4].revents & (posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP)) != 0) {
            self.handleHyprlandReloadEvent();
        }
        // #770 — D-Bus watch 가 준비됐으면 libdbus 에 알린다. 메시지 처리는 main loop 의
        // `dispatchDbusMessages` 가 같은 바퀴에 한다.
        if (dbus_watch_count > 0) {
            if (self.dbus_session) |*bus| {
                dbus.WatchSet.handleReady(&bus.api, fds[fixed_fds .. fixed_fds + dbus_watch_count], dbus_watch_buf[0..dbus_watch_count]);
            }
        }
        if (self.toggle_listener_fd >= 0 and (fds[1].revents & posix.POLL.IN) != 0) {
            // #198 — `tildaz --toggle` 두 번째 인스턴스로부터 toggle 신호.
            // 모든 native hotkey backend와 같은 path로 hide/show.
            const command = single_instance.acceptCommand(self.toggle_listener_fd) catch null;
            if (command) |cmd| switch (cmd) {
                .toggle => self.handleActivatedToggle() catch |err| {
                    log.appendLine("toggle-ipc", "handleActivatedToggle failed: {s}", .{@errorName(err)});
                },
                .new_instance => {
                    if (@import("../../instance_context.zig").requireWorkerIndex() == 0) {
                        self.pending_new_instance_request = true;
                    }
                },
            };
        }
    }

    /// dispatchBuffered 의 post-loop 버퍼 compaction — `offset` 바이트만큼 소비한
    /// 뒤 남은 바이트를 buffer 앞으로 당기고 새 length 반환.
    ///
    /// #213 — `input_len - offset` 은 usize 라 `input_len < offset` 이면 underflow
    /// → integer overflow panic. 이 상황은 `handleEvent` 안에서 inner reentrant
    /// `dispatchBuffered` (예: `createDialogSurface` 의 `roundtrip`) 가 공유
    /// `input` 을 *이미* compact 해 `input_len` 을 줄였는데 outer 의 `offset` 은
    /// stale 일 때 발생. 그 경우 inner 가 이미 올바른 remaining 으로 compact 했으니
    /// outer 는 재compact 하지 않고 현재 `input_len` 을 그대로 반환 (1935 루프
    /// 가드의 2 차 방어 대응). 근본 fix 는 dialog open 을 main loop 로 deferred 한
    /// 것 (`drainAboutRequest` / `drainQuitRequest` / `drainPendingDialogDismiss`).
    /// `offset == 0` (소비 없음) / `input_len == offset` (전량 소비, rem=0) 은 정상.
    fn compactInput(input: []u8, input_len: usize, offset: usize) usize {
        if (offset == 0 or input_len < offset) return input_len;
        const rem = input_len - offset;
        std.mem.copyForwards(u8, input[0..rem], input[offset..input_len]);
        return rem;
    }

    fn dispatchBuffered(self: *Client) !void {
        var offset: usize = 0;
        // #203 Phase C — `offset + 8 <= input_len` 형태로 작성 (이전: `input_len
        // - offset >= 8`). usize 라 input_len < offset 일 때 underflow → 거대한
        // 값 → loop 재진입 → garbage parse → BadMessage. inner reentrancy 가
        // outer state 를 corrupt 시키는 경로 (사용자 시연 진단으로 확정) 의 2 차
        // 방어. inner reentrancy 자체는 `pending_dialog_dismiss` 로 차단.
        while (offset + 8 <= self.input_len) {
            const id = readU32(self.input[offset..][0..4]);
            const word = readU32(self.input[offset + 4 ..][0..4]);
            const opcode: u16 = @intCast(word & 0xffff);
            const size: usize = @intCast(word >> 16);
            if (size < 8 or size > self.input.len) return error.WaylandBadMessage;
            if (self.input_len - offset < size) break;
            try self.handleEvent(id, opcode, self.input[offset + 8 .. offset + size]);
            offset += size;
        }

        self.input_len = compactInput(&self.input, self.input_len, offset);
    }

    fn handleEvent(self: *Client, id: u32, opcode: u16, payload: []const u8) !void {
        if (id == display_id) {
            if (opcode == 0) return self.handleDisplayError(payload);
            return;
        }
        if (id == registry_id) {
            if (opcode == 0) {
                try self.handleRegistryGlobal(payload);
            } else if (opcode == 1) {
                self.handleRegistryGlobalRemove(payload);
            }
            return;
        }
        if (id == self.wait_callback_id and opcode == 0) {
            self.wait_callback_done = true;
            return;
        }
        // issue #196: frame callback done — compositor 가 next frame 준비됨.
        // commit gate 해제. callback id 는 one-shot 이라 한 번 받으면 reset.
        if (self.frame_callback_id != 0 and id == self.frame_callback_id and opcode == 0) {
            self.awaiting_frame = false;
            self.frame_callback_id = 0;
            // #205 — show path 의 *visible 까지* 측정. boot path 의 first frame
            // elapsed 와 다른 metric: compositor 가 우리 buffer 를 화면에 그리고
            // next frame ready 신호. 사용자 perception "show 가 느림" 의 객관
            // 측정 (createShellObjects~configure 까지의 0ms vs visible 까지의
            // 실제 시간 격차 잡기). first frame done 후 timer null 로 매 frame
            // spam 차단 — 다음 show 분기 진입 시 handleActivatedToggle 가 재
            // start.
            self.logShowElapsed("first frame done");
            self.show_timer = null;
            self.requestPlacedFocus();
            return;
        }
        if (id == self.shm_id and opcode == 0 and payload.len >= 4) {
            const fmt = readU32(payload[0..4]);
            if (fmt == shm_format_xrgb8888) self.saw_xrgb8888 = true;
            if (fmt == shm_format_argb8888) self.saw_argb8888 = true;
            return;
        }
        // #277 — zwp_linux_dmabuf_v1.modifier (opcode 1, since v3):
        // (format, modifier_hi, modifier_lo). v1~v2 의 `format` event (opcode 0)
        // 는 modifier 를 알려주지 않아 무시한다 — 명시 modifier 후보가 없으면 GL 협상이
        // 고를 것이 없어 software 로 돈다.
        if (self.linux_dmabuf_id != 0 and id == self.linux_dmabuf_id and opcode == 1 and payload.len >= 12) {
            const format = readU32(payload[0..4]);
            const modifier = (@as(u64, readU32(payload[4..8])) << 32) | @as(u64, readU32(payload[8..12]));
            if (format == gbm.FORMAT_ARGB8888) {
                // INVALID 는 후보가 아니다 — 명시 modifier 를 넘길 수 없다.
                if (modifier != gbm.MOD_INVALID and self.dmabuf_mod_count < max_dmabuf_mods) {
                    self.dmabuf_mods[self.dmabuf_mod_count] = modifier;
                    self.dmabuf_mod_count += 1;
                }
            }
            return;
        }
        // #277 S2-6 — zwp_linux_dmabuf_feedback_v1 (v4+).
        //
        //   0 done                   모든 파라미터 전송 끝
        //   1 format_table  (fd, u32 size)      16 byte 항목 표 (fd 는 cmsg 로)
        //   2 main_device   (array dev_t)
        //   3 tranche_done                      현재 tranche 확정
        //   4 tranche_target_device (array dev_t)
        //   5 tranche_formats (array of u16)    표의 index 목록
        //   6 tranche_flags (uint)              bit 0 = scanout
        //
        // tranche 는 **선호 내림차순**으로 온다. 우리는 그 순서를 그대로
        // `dmabuf_mods` 에 쌓아 협상이 앞에서부터 시험하게 한다.
        if (self.dmabuf_feedback_id != 0 and id == self.dmabuf_feedback_id) {
            switch (opcode) {
                0 => self.finishDmabufFeedback(),
                1 => {
                    const fd = self.takeReceivedFd() catch return;
                    defer closeFd(fd);
                    if (payload.len < 4) return;
                    const size: usize = @intCast(readU32(payload[0..4]));
                    if (size == 0) return;
                    if (self.dmabuf_format_table) |old| posix.munmap(@constCast(old));
                    self.dmabuf_format_table = posix.mmap(
                        null,
                        size,
                        .{ .READ = true },
                        .{ .TYPE = .PRIVATE },
                        fd,
                        0,
                    ) catch null;
                },
                2 => self.dmabuf_main_device = readDevT(payload),
                3 => self.flushDmabufTranche(),
                4 => self.dmabuf_tranche_device = readDevT(payload),
                5 => self.collectTrancheFormats(payload),
                6 => if (payload.len >= 4) {
                    self.dmabuf_tranche_scanout = (readU32(payload[0..4]) & 1) != 0;
                },
                else => {},
            }
            return;
        }
        // #277 — zwp_linux_buffer_params_v1: created (0, new_id) / failed (1).
        if (self.pending_dmabuf_params != 0 and id == self.pending_dmabuf_params) {
            if (opcode == 0 and payload.len >= 4) {
                self.pending_dmabuf_result = .{ .created = readU32(payload[0..4]) };
            } else if (opcode == 1) {
                self.pending_dmabuf_result = .failed;
            }
            return;
        }
        if (id == self.seat_id) {
            try self.handleSeatEvent(opcode, payload);
            return;
        }
        if (id == self.keyboard_id) {
            try self.handleKeyboardEvent(opcode, payload);
            return;
        }
        if (self.text_input_id != 0 and id == self.text_input_id) {
            try self.handleTextInputEvent(opcode, payload);
            return;
        }
        if (self.prompt_shortcuts_inhibitor_id != 0 and id == self.prompt_shortcuts_inhibitor_id) {
            if (opcode == keyboard_shortcuts_inhibitor_event_active) {
                log.appendLineVerbose("dialog", "keyboard shortcuts inhibitor active", .{});
            } else if (opcode == keyboard_shortcuts_inhibitor_event_inactive) {
                log.appendLine("dialog", "keyboard shortcuts inhibitor inactive; compositor bindings may intercept prompt input", .{});
            }
            return;
        }
        if (self.pointer_id != 0 and id == self.pointer_id) {
            try self.handlePointerEvent(opcode, payload);
            return;
        }
        for ([_]*SelectionChannel{ &self.clipboard, &self.primary }) |ch| {
            if (ch.device_id != 0 and id == ch.device_id) {
                self.handleSelectionDeviceEvent(ch, opcode, payload);
                return;
            }
            if (ch.source_id != 0 and id == ch.source_id) {
                self.handleSelectionSourceEvent(ch, opcode, payload);
                return;
            }
            if (ch.pending_offer_id != 0 and id == ch.pending_offer_id) {
                handleSelectionOfferEvent(ch, opcode, payload, true);
                return;
            }
            if (ch.paste_offer_id != 0 and id == ch.paste_offer_id) {
                handleSelectionOfferEvent(ch, opcode, payload, false);
                return;
            }
        }
        if (self.handleBufferEvent(id, opcode)) return;
        if (self.workspaces.owns(id)) return self.handleWorkspaceEvent(id, opcode, payload);
        if (self.findOutputSlot(.{ .object_id = id })) |slot| {
            try self.handleOutputEvent(slot, opcode, payload);
            return;
        }
        if (self.xdg_output_manager_id != 0) {
            for (&self.outputs) |*slot| {
                if (slot.xdg_output_id != 0 and slot.xdg_output_id == id) {
                    handleXdgOutputEvent(slot, opcode, payload);
                    return;
                }
            }
        }
        // #295 — main surface 의 enter/leave (surface 가 걸친 output 알림). 여기선
        // entered 집합만 갱신하고 basis 판정은 batch 종료 후 drainSurfaceOutputs 로
        // 미룬다 — 한 batch 에 여러 enter 가 와도 중간값으로 recreate 예약하지 않게.
        if (self.surface_id != 0 and id == self.surface_id and
            (opcode == wl_surface_event_enter or opcode == wl_surface_event_leave))
        {
            if (payload.len >= 4) {
                if (self.findOutputSlot(.{ .object_id = readU32(payload[0..4]) })) |slot| {
                    slot.entered = (opcode == wl_surface_event_enter);
                    self.surface_outputs_dirty = true;
                }
            }
            return;
        }
        // #203 Phase C — xdg_activation_token_v1.done(token: string) event.
        // get_activation_token 후 한 번만 도착. payload = length(u32) + utf8
        // bytes + padding. dismissDialog 의 roundtrip 가 done event 받을 때까지
        // pump → 이후 activate(token, main_surface) 송신.
        // #932 — 바깥 앱을 열려고 요청한 토큰. 받은 값을 환경변수로 넘겨 연다.
        if (self.pending_open_token_id != 0 and id == self.pending_open_token_id and opcode == xdg_activation_token_v1_event_done) {
            var p = Parser{ .buf = payload };
            const token: ?[]const u8 = p.readString() catch null;
            log.appendLineVerbose("open", "activation token received (len={}) — opening", .{if (token) |t| t.len else 0});
            system_open.openWithActivationToken(self.rt, self.allocator, self.pending_open_path.items, token);
            self.sendNoArgs(id, xdg_activation_token_v1_request_destroy) catch {};
            self.pending_open_token_id = 0;
            return;
        }
        if (self.pending_activation_token_id != 0 and id == self.pending_activation_token_id and opcode == xdg_activation_token_v1_event_done) {
            var p = Parser{ .buf = payload };
            const token = p.readString() catch return;
            self.pending_activation_token.clearRetainingCapacity();
            self.pending_activation_token.appendSlice(self.allocator, token) catch return;
            self.pending_activation_token_done = true;
            return;
        }
        // #210 — dialog 의 fractional_scale 객체 event 도 같은 path 처리. 같은
        // output 의 preferred_scale 라 같은 변수 갱신. 단 layout 재송신은 dialog
        // 가 별 path — handleDialogConfigure 가 자체 logicalToPhysical 사용.
        const matches_main = self.fractional_scale_id != 0 and id == self.fractional_scale_id;
        const matches_dialog = self.dialog.fractional_scale_id != 0 and id == self.dialog.fractional_scale_id;
        if (matches_main or matches_dialog) {
            if (opcode == wp_fractional_scale_v1_event_preferred_scale and payload.len >= 4) {
                const new_scale = readU32(payload[0..4]);
                // #336 — main surface 의 preferred_scale 수신 표시. settleInitialLayout
                // 의 대기 종료 조건 (값이 안 바뀌는 100%(120→120) 케이스도 event 수신
                // 자체로 확정 처리 — applyScaleChange 의 값 비교와 무관).
                if (matches_main) self.preferred_scale_received = true;
                try self.applyScaleChange(new_scale, if (matches_dialog) "fractional/dialog" else "fractional/main");
            }
            return;
        }
        if (id == self.wm_base_id and opcode == 0 and payload.len >= 4) {
            try self.sendArgs(self.wm_base_id, 3, &.{readU32(payload[0..4])});
            return;
        }
        if (self.toplevel_id != 0 and id == self.toplevel_id and opcode == 0) {
            try self.handleToplevelConfigure(payload);
            return;
        }
        if (self.toplevel_id != 0 and id == self.toplevel_id and opcode == xdg_toplevel_event_configure_bounds) {
            // #932 — 뒤따르는 `xdg_surface.configure` 에서 쓴다 (`fitPlacedAreaToBounds`).
            if (payload.len >= 8 and self.plasma_surface_id != 0) {
                self.placed_bounds_w = readI32(payload[0..4]);
                self.placed_bounds_h = readI32(payload[4..8]);
                self.placed_bounds_pending = true;
            }
            return;
        }
        if (self.toplevel_id != 0 and id == self.toplevel_id and opcode == 1) {
            // #241 — hide 상태의 close 는 사용자 Alt+F4 가 아니라 compositor 측
            // 이벤트(output 변화 등). xdg_toplevel.close 는 권고일 뿐이고 surface 는
            // 살아있으므로 아무 것도 안 하고 무시 — 다음 show(remap)가 정상 동작.
            // (재생성하면 GNOME 확장 #228/#231 이 새 map 을 다시 placement/minimize
            // 로 가로채 숨겨버림 → 재생성 금지.) quit 으로 안 감.
            if (self.surface_hidden) {
                log.appendLine("input", "xdg-shell toplevel close while hidden — ignored (surface alive), NOT quit (#241)", .{});
                return;
            }
            // step 4 — xdg-shell toplevel close 도 quit confirm 거침. KWin /
            // GNOME mutter 의 Alt+F4 가 fallback 경로일 때 (= xdg-shell mode).
            log.appendLine("input", "xdg-shell toplevel close — set pending_quit_request", .{});
            self.pending_quit_request = true;
            return;
        }
        if (self.xdg_surface_id != 0 and id == self.xdg_surface_id and opcode == 0 and payload.len >= 4) {
            try self.sendArgs(self.xdg_surface_id, 4, &.{readU32(payload[0..4])});
            // issue #196: configure 는 surface 가 다시 보이거나 크기 변경된
            // 신호 — 이전 frame callback 이 fire 안 했을 수도 있으므로 reset.
            self.awaiting_frame = false;
            self.frame_callback_id = 0;
            if (self.placed_bounds_pending) {
                self.placed_bounds_pending = false;
                try self.fitPlacedAreaToBounds();
            }
            self.applyPendingSize();
            if (self.viewport_id != 0 and self.window_width > 0 and self.window_height > 0) {
                // #932 — KWin 의 일반 창은 논리 크기를 안다. 물리 크기에서 되돌려 계산하면 내림이라
                // 1 논리 px 작아질 수 있다 (논리 801 · 1.25x → 물리 1001 → 800).
                const placed = self.plasma_surface_id != 0 and self.placed_logical_w > 0 and self.placed_logical_h > 0;
                const dw: u32 = @intCast(if (placed) self.placed_logical_w else self.physicalToLogical(self.window_width));
                const dh: u32 = @intCast(if (placed) self.placed_logical_h else self.physicalToLogical(self.window_height));
                try self.sendArgs(
                    self.viewport_id,
                    wp_viewport_request_set_destination,
                    &.{ dw, dh },
                );
            }
            if (self.session != null) try self.ensureSessionGrid();
            self.configured = true;
            // Fresh xdg-shell recreate는 아직 mapped=false지만 visible이다.
            // 첫 non-null buffer attach가 일어나도록 layer-shell configure와
            // 같은 조건으로 redraw를 요청한다.
            if (self.mapped or !self.surface_hidden) self.requestRedraw();
            return;
        }
        // #203 Phase C — dialog layer-surface events. main layer-surface 와
        // 동일 protocol (`zwlr_layer_surface_v1`) — opcode / payload 동등. main
        // 분기 *앞에* 위치 — dialog 가 inactive (id=0) 일 때만 main 분기 fall
        // through. closed event 시 dismiss (compositor 측 dismiss 가능성).
        if (self.dialog.layer_surface_id != 0 and id == self.dialog.layer_surface_id) {
            if (opcode == zwlr_layer_surface_v1_event_configure and payload.len >= 12) {
                const serial = readU32(payload[0..4]);
                const w = readU32(payload[4..8]);
                const h = readU32(payload[8..12]);
                try self.handleDialogConfigure(serial, w, h);
                return;
            }
            if (opcode == zwlr_layer_surface_v1_event_closed) {
                log.appendLine("dialog", "dialog layer-surface closed by compositor", .{});
                self.requestDismissDialog();
                return;
            }
        }
        // #231 — dialog xdg_toplevel events (layer-shell 없는 mutter/muffin).
        // configure(opcode 0): width/height(+states) — 0 이면 "you decide" 라
        // 보관한 요청 크기 유지. close(opcode 1): 사용자가 창 닫음 → dismiss.
        if (self.dialog.xdg_toplevel_id != 0 and id == self.dialog.xdg_toplevel_id) {
            if (opcode == 0 and payload.len >= 8) {
                const w = readU32(payload[0..4]);
                const h = readU32(payload[4..8]);
                if (w > 0) self.dialog.pending_w_logical = w;
                if (h > 0) self.dialog.pending_h_logical = h;
                return;
            }
            if (opcode == 1) {
                log.appendLine("dialog", "dialog xdg_toplevel closed by user/compositor", .{});
                self.requestDismissDialog();
                return;
            }
        }
        // #231 — dialog xdg_surface configure(opcode 0): ack(opcode 4) 후 보관한
        // 크기로 공통 paint. (layer 경로의 handleDialogConfigure 와 ack opcode 만 다름.)
        if (self.dialog.xdg_surface_id != 0 and id == self.dialog.xdg_surface_id and opcode == 0 and payload.len >= 4) {
            const serial = readU32(payload[0..4]);
            try self.sendArgs(self.dialog.xdg_surface_id, 4, &.{serial});
            try self.applyDialogSizeAndPaint(self.dialog.pending_w_logical, self.dialog.pending_h_logical);
            return;
        }
        // L8-α — zwlr_layer_surface_v1 events. configure(serial, w, h) 와
        // closed 두 가지. configure 는 xdg_surface configure 와 동일한 ack
        // + size apply 흐름이지만 ack opcode 가 6 (xdg 는 4), payload 도
        // (serial + w + h) 합쳐서 12 바이트.
        if (self.layer_surface_id != 0 and id == self.layer_surface_id) {
            if (opcode == zwlr_layer_surface_v1_event_configure and payload.len >= 12) {
                const serial = readU32(payload[0..4]);
                const w = readU32(payload[4..8]);
                const h = readU32(payload[8..12]);
                // issue #196: configure 는 surface 재출현 / 크기 변경 신호 —
                // 이전 frame callback 이 fire 안 했을 수도 있으므로 reset.
                self.awaiting_frame = false;
                self.frame_callback_id = 0;
                // 진단 — KWin 이 우리 anchor + margin 설정을 받아 계산한 surface
                // 의 logical 크기. 우리가 보낸 margin 의 합과 screen logical
                // 크기 사이 mismatch 가 보이면 KWin 의 round 정책 추정 가능.
                log.appendLineVerbose("wayland", "layer-surface configure serial={} logical_w={} logical_h={} scale={d}/120", .{
                    serial,
                    w,
                    h,
                    self.preferred_scale,
                });
                try self.sendArgs(self.layer_surface_id, zwlr_layer_surface_v1_request_ack_configure, &.{serial});
                // compositor 가 0 으로 보내면 "you decide" — 기존 size 유지.
                // 보통은 anchor L+R 기반 full screen width + 우리 요청 height
                // 그대로 돌려보냄. w/h 는 *logical pixel* (layer-shell spec).
                // 우리 코드 내부는 physical 이라 변환.
                const w_logical: i32 = @intCast(@min(w, @as(u32, std.math.maxInt(i32))));
                const h_logical: i32 = @intCast(@min(h, @as(u32, std.math.maxInt(i32))));
                // #351 — 초기 안전 commit (4-edge span + size 0 + margin 0 +
                // exclusive_zone 0) 의 configure 는 곧 **logical work-area** 다.
                // 이후 layout 계산이 이 값을 쓴다. **one-shot** — Hyprland 는 같은
                // 상태에서 configure 를 여러 번 보내므로 (실측 14회) 플래그를 바로
                // 내려 재latch 와 무한 전환을 막는다 (`configured` 도 이 핸들러 끝에서
                // 세워지므로 두 조건 다 재진입을 막는다).
                if (self.initial_safe_pending and !self.configured and w > 0 and h > 0) {
                    self.initial_safe_pending = false;
                    self.screen_logical_w = w_logical;
                    self.screen_logical_h = h_logical;
                    self.screen_logical_scale = self.preferred_scale;
                    log.appendLineVerbose("wayland", "logical work-area latched {}x{} (initial-safe configure, #351)", .{ w_logical, h_logical });
                    // continuation — 보류했던 실제 layout 을 이제 정확한 work-area 로
                    // 보낸다. 이 지점이 초기 안전 commit 을 보내는 모든 경로
                    // (boot 의 bringUpInitialSurface, #241/#295 의 swapMainSurfaceSeamless)
                    // 에서 실제 layout 송신을 보장하는 단일 위치다.
                    try self.sendLayerSurfaceLayout(false);
                }
                // #631 — **받은 크기가 우리가 보낸 layout 의 산술과 어긋나면 latch 가 낡았다.**
                // 4-edge anchor + `size=0` 에서 compositor 가 주는 크기는 정의상 `work-area − 여백`
                // 이므로, 그것과 다르면 work-area 가 우리 모르게 바뀐 것이다. 배율 변경은 위(#631 의
                // `applyScaleChange` 훅)가 선제로 막지만, **패널이 생기거나 사라지거나 높이가 바뀌면**
                // 신호가 없어 이 사후 검사만이 잡는다.
                //
                // 2026-09-05 실측 (KDE · 배율 1.6 · `height_percent = 60`): 패널 높이를 46 → 34 로
                // 줄이자 work-area 가 1304 → 1316 이 됐는데 우리는 옛 여백 524 를 그대로 들고 있어
                // compositor 가 `1316 − 524 = 792` 를 줬다 (60 % 가 아니라 60.2 %). 이 검사가 그
                // 792 ≠ 780 을 보고 latch 를 다시 받는다.
                //
                // 1 px 은 봐준다 — compositor 의 반올림 차이를 재생성으로 되갚지 않는다. 상한
                // (`work_area_recheck_max`) 을 둔 이유는 다시 받은 뒤에도 계속 어긋나는 환경에서
                // 무한 재생성이 되지 않게 하기 위해서다.
                if (self.configured and self.expected_logical_w > 0 and self.expected_logical_h > 0 and w > 0 and h > 0) {
                    const dw = @abs(w_logical - self.expected_logical_w);
                    const dh = @abs(h_logical - self.expected_logical_h);
                    if (dw > 1 or dh > 1) {
                        if (self.work_area_recheck_left > 0) {
                            self.work_area_recheck_left -= 1;
                            log.appendLine("wayland", "configure {}x{} differs from the layout we sent ({}x{}) — work-area latch is stale, re-latching ({d} left)", .{
                                w_logical,
                                h_logical,
                                self.expected_logical_w,
                                self.expected_logical_h,
                                self.work_area_recheck_left,
                            });
                            try self.applyScreenDimsChange("work-area changed", false);
                        } else {
                            log.appendLine("wayland", "configure {}x{} still differs from the layout we sent ({}x{}) — following the compositor", .{
                                w_logical, h_logical, self.expected_logical_w, self.expected_logical_h,
                            });
                        }
                    } else {
                        self.work_area_recheck_left = work_area_recheck_max;
                    }
                }
                // 아래 크기 적용 / grid 생성 / `configured` 는 이 configure 로 그대로
                // 진행한다 (#351 이 바꾸지 않음). `width_percent`=`height_percent`=100
                // 이면 실제 layout 의 크기가 초기 안전 commit 과 같아 compositor 가 두
                // 번째 configure 를 안 보낼 수 있으므로, 이 configure 를 boot 진행
                // 신호로 계속 써야 한다 (안 그러면 그 config 에서 boot 가 멈춘다).
                if (w > 0) self.pending_width = self.logicalToPhysicalSize(w_logical);
                if (h > 0) self.pending_height = self.logicalToPhysicalSize(h_logical);
                // #619 — 배율이 나중에 바뀔 때 buffer 를 다시 계산할 근거. 이 핸들러가
                // buffer 크기 계산의 유일한 지점이면 configure 가 안 오는 배율 변경에서
                // 옛 크기가 그대로 남는다 (`applyScaleChange` 의 재계산이 짝이다).
                if (w > 0) self.last_configure_w_logical = w_logical;
                if (h > 0) self.last_configure_h_logical = h_logical;
                self.applyPendingSize();
                // viewport.set_destination — compositor 가 우리 buffer (physical)
                // 를 logical surface size 안에 1:1 매핑하게. 호출 안 하면 buffer
                // 가 logical size 로 stretch 되어 흐려짐 (fractional scale 환경).
                if (self.viewport_id != 0 and w > 0 and h > 0) {
                    try self.sendArgs(
                        self.viewport_id,
                        wp_viewport_request_set_destination,
                        &.{ w, h },
                    );
                }
                // 이미 있는 세션의 크기만 맞춘다. 세션은 `showInitialWindow` 가 만든다 —
                // `xdg_toplevel` 처리기와 같은 규칙이다 (#760).
                // #790 — 예외 하나. `showInitialWindow` 가 `-size` 격자를 기다리며 세션을 미뤘으면
                // (`sessionAwaitsGrid`) 그 기다림은 여기서만 끝난다 — 요청 격자를 담은 configure 가
                // 이 처리기로 온다. `-size` 는 layer-shell 에서만 허용돼서 (`guardLayerShellForGrid`)
                // `xdg_toplevel` 처리기에는 이 예외가 필요 없다.
                if (self.session != null or self.sessionAwaitsGrid()) try self.ensureSessionGrid();
                self.configured = true;
                self.logShowElapsed("configure");
                // mapped 면 단순 redraw. unmapped + show 대기 (surface_hidden=false)
                // 인 경우도 redraw — hide 후 re-map sequence 의 첫 attach.
                if (self.mapped or !self.surface_hidden) self.requestRedraw();
                return;
            }
            if (opcode == zwlr_layer_surface_v1_event_closed) {
                // #241 — `closed` 는 의미가 둘: (1) 사용자/compositor 의 닫기 요청
                // (KWin Alt+F4 등), (2) surface 가 올라간 output 이 사라짐 (모니터
                // 분리, compositor 재구성 — wlr-layer-shell spec 에 "output may
                // have been destroyed" 명시). hide 상태(surface_hidden)면 안 보이는
                // 창을 사용자가 닫을 수 없으므로 (2) 로 확정 — quit 으로 오해하지
                // 않는다. layer-surface 는 closed 후 재사용 불가라 destroyShellObjects
                // 로 정리(surface_id=0) → 다음 show 가 createShellObjects 로 현재
                // 모니터(output=NULL)에 완전 재생성. Win/mac 처럼 hide 는 순수
                // visibility 토글로 유지.
                if (self.surface_hidden) {
                    log.appendLine("input", "main layer-surface closed while hidden (output gone) — destroy + recreate on next show, NOT quit (#241)", .{});
                    try self.destroyShellObjects();
                    return;
                }
                // #336 — 아직 map(첫 frame) 전이면 이 closed 는 사용자 Alt+F4 가 아니라
                // 첫 실제 layout 이 잘못 나가 compositor 가 거부한 것(fractional + 낮은
                // height_percent). quit 이 아니라 boot 재시도 신호만 세운다 —
                // waitForConfigure 가 error.InitLayerClosed 로 빠져 bringUpInitialSurface
                // 가 destroy+재생성(상한)한다. map 이후 closed(아래)만 Alt+F4 / output re-home.
                if (!self.mapped) {
                    log.appendLine("input", "main layer-surface closed before first map — boot retry signal, NOT quit (#336)", .{});
                    self.init_layer_closed = true;
                    return;
                }
                // #241 Fix B — visible 상태의 closed 는 즉시 판정하지 않는다.
                // 모니터 분리(global_remove)뿐 아니라 재연결(global add)도 surface
                // re-home 을 위해 closed 를 보내며(KWin 시연 확인), 둘 다 같은 batch
                // 의 topology 이벤트와 함께 온다. closed 시점엔 그 topology 이벤트가
                // 이 batch 의 앞/뒤 어디 있을지 모르므로, 일단 quit 요청만 세우고
                // main loop drain 이 batch 전체를 본 뒤 output_topology_pending 으로
                // "Alt+F4 vs output re-home" 을 판정한다(아래 step 4 와 동일 경로).
                // step 4 — main layer-surface closed event 가 KWin 의 Alt+F4
                // 단축키 ("Close window") 도 같은 path. 사용자 시연 진단 결과:
                // KWin 이 F4 key event 를 우리에게 보내지 않고 (system shortcut
                // 가로챔) 대신 closed event 발송. 즉 *우리 Alt+F4 keysym 핸들러*
                // 우회. step 4 정책: closed event 도 quit confirm 거침. confirm
                // OK = 종료, Cancel = 사용자가 다시 F1 으로 표시 (현재 단순 path,
                // 후속 polish 에서 자동 main surface 재생성 가능).
                log.appendLine("input", "main layer-surface closed — set pending_quit_request", .{});
                self.pending_quit_request = true;
                return;
            }
        }
    }

    fn handleSeatEvent(self: *Client, opcode: u16, payload: []const u8) !void {
        if (opcode == 0 and payload.len >= 4) {
            const prev = self.seat_capabilities;
            const caps = readU32(payload[0..4]);
            self.seat_capabilities = caps;
            // #347 — capability 를 **잃으면** 그 객체는 compositor 쪽에서 죽는다. spec (`wl_seat.capabilities`)
            // 은 상실 시 `release` 를 요구하고, v5+ 객체는 *"added capability 통보 전에 만들어진 것은 이벤트를
            // 보내면 안 된다"* 고 못박는다 — wlroots 는 그 자리에서 inert 로 만든다. 예전엔 `id != 0` 이라
            // 다음 gain 에서 재생성을 건너뛰어, 키보드가 하나뿐인 데스크톱에서 USB 키보드를 뽑았다 꽂으면
            // 입력이 영원히 죽었다 (headless sway 에서 가상 키보드 착탈로 재현 — #583). 잃을 때 놓고 id 를
            // 0 으로 되돌리면 아래 create 가 새 객체를 만든다. 전이는 production 로그로 남긴다 — 재현이
            // 장치 착탈 타이밍에 걸려 있어 verbose 를 켠 세션만 잡히면 놓친다.
            const t = seatCapabilityTransition(prev, caps);
            if (prev != caps) {
                log.appendLine("wayland", "wl_seat capabilities {d} -> {d}: keyboard {s}, pointer {s} (#347)", .{ prev, caps, @tagName(t.keyboard), @tagName(t.pointer) });
            }
            if (t.keyboard == .lost) self.releaseKeyboard();
            if (t.pointer == .lost) self.releasePointer();
            if (self.keyboard_id == 0) try self.createKeyboardIfAvailable();
            if (self.pointer_id == 0) try self.createPointerIfAvailable();
            try self.createSelectionDevicesIfAvailable();
            return;
        }
    }

    /// #347 — keyboard capability 상실. `wl_keyboard.release` (v3+) 를 보내고 그 객체에 묶인 상태를
    /// 접는다. keymap · xkb state 는 다음 `wl_keyboard` 의 `keymap` 이벤트가 다시 세우므로 여기서 건드리지
    /// 않는다. focus 상실과 같은 정리 (repeat 타이머 · preedit · compose) 는 `wl_keyboard.leave` 와 맞춘다 —
    /// 객체가 죽으면 `leave` 도 오지 않는다.
    fn releaseKeyboard(self: *Client) void {
        const id = self.keyboard_id;
        if (self.seat_version >= 3) {
            self.sendNoArgs(id, wl_keyboard_request_release) catch |err| {
                log.appendLine("wayland", "wl_keyboard.release failed: {s}", .{@errorName(err)});
            };
        }
        self.keyboard_id = 0;
        self.key_repeat_keycode = 0;
        self.last_keyboard_focus_surface_id = 0;
        self.commitPendingInput();
        self.resetCompose();
        log.appendLine("wayland", "wl_keyboard id={d} released — seat lost keyboard capability; will recreate on gain (#347)", .{id});
    }

    /// #347 — pointer capability 상실. cursor_shape_device 는 `wl_pointer` 와 1:1 (#193) 이라 함께 놓는다.
    fn releasePointer(self: *Client) void {
        const id = self.pointer_id;
        if (self.cursor_shape_device_id != 0) {
            self.sendNoArgs(self.cursor_shape_device_id, wp_cursor_shape_device_v1_request_destroy) catch {};
            self.cursor_shape_device_id = 0;
        }
        if (self.seat_version >= 3) {
            self.sendNoArgs(id, wl_pointer_request_release) catch |err| {
                log.appendLine("wayland", "wl_pointer.release failed: {s}", .{@errorName(err)});
            };
        }
        self.pointer_id = 0;
        self.pointer_inside = false;
        self.pointer_x_px = -1;
        self.pointer_y_px = -1;
        self.last_pointer_enter_serial = 0;
        self.last_pointer_enter_surface_id = 0;
        self.pointer_left_down = false;
        self.pointer_middle_down = false;
        self.pointer_right_down = false;
        log.appendLine("wayland", "wl_pointer id={d} released — seat lost pointer capability; will recreate on gain (#347)", .{id});
    }

    fn handleKeyboardEvent(self: *Client, opcode: u16, payload: []const u8) !void {
        switch (opcode) {
            wl_keyboard_event_keymap => try self.handleKeyboardKeymap(payload),
            // foot terminal 패턴 동등 — enable / disable 은 `text_input.enter
            // / leave` event 시점에만. wl_keyboard.enter / leave 시점은 별도
            // 처리 없음. fcitx5 의 wayland frontend 가 자기 enter/leave event
            // 보내는 시점을 정확히 제어.
            //
            // #203 Phase C — focus surface 만 추적 (text-input 동작 영향 없음).
            // payload[4..8] = surface object id. xdg-activation token 발급 가드
            // (`requestMainFocusViaActivation`) 에서 dialog 가 *실제* keyboard
            // focus 인지 확인 용.
            wl_keyboard_event_enter => {
                if (payload.len >= 8) {
                    self.last_keyboard_focus_surface_id = readU32(payload[4..8]);
                    // #741 — 키보드 포커스가 언제 오고 가는지는 이 두 줄로만 보인다. 합성 키가
                    // 앱에 안 닿을 때 "포커스가 떠났나" 를 가르는 근거다. 매 포커스 변화마다라 verbose.
                    log.appendLineVerbose("wayland", "wl_keyboard enter surface={d} main={}", .{ self.last_keyboard_focus_surface_id, self.last_keyboard_focus_surface_id == self.surface_id });
                    // #877 — 확장이 최소화한 창을 복원하며 포커스를 줬다 (`self_minimized` 주석).
                    if (self.last_keyboard_focus_surface_id == self.surface_id) self.self_minimized = false;
                    // #929 — 물러난 창을 클릭했다 (포커스는 이미 왔다).
                    if (self.last_keyboard_focus_surface_id == self.surface_id and self.layer_yielded and self.layerFollowsFocus())
                        try self.raiseMainLayer(false);
                }
            },
            wl_keyboard_event_leave => {
                if (payload.len >= 8) {
                    const left_surface = readU32(payload[4..8]);
                    log.appendLineVerbose("wayland", "wl_keyboard leave surface={d} main={}", .{ left_surface, left_surface == self.surface_id });
                    if (left_surface == self.last_keyboard_focus_surface_id) {
                        self.last_keyboard_focus_surface_id = 0;
                    }
                    // #390 — main surface 가 focus 를 잃으면 열린 command menu 를
                    // 닫는다. 창 *밖* 클릭은 compositor 가 다른 surface 로 라우팅해
                    // pointer button 이 우리에게 오지 않으므로 (native menu 의
                    // pointer grab 이 우리 overlay 에는 없다) focus 상실이 유일한
                    // 훅이다. `wl_pointer.leave` 는 훅이 아니다 — 마우스만 창 밖으로
                    // 움직여도 닫히면 native menu 와 다르다.
                    //
                    // main surface 로 게이팅하는 이유: `wl_keyboard.leave` 는 client
                    // 전체 대상이라 *우리 자신의* dialog surface 가 focus 를 받아도
                    // main 에 leave 가 온다. 지금은 `executeCommandMenu` 가 dialog
                    // 를 띄우기 전에 이미 menu 를 닫아 실질 오탐이 없지만, 그 순서에
                    // 기대지 않는다.
                    if (left_surface == self.surface_id and self.command_menu_open) {
                        self.closeCommandMenu();
                    }
                    if (left_surface == self.surface_id and left_surface != 0) self.yieldLayerOnFocusLoss();
                }
                // L12-γ-5 — focus 떠나면 key repeat timer disarm (release event
                // 못 받는 stuck 방지).
                self.key_repeat_keycode = 0;
                // L12-γ-2 — macOS #175 동등. focus loss = commit (preedit
                // 보존). Escape 만 cancel.
                self.commitPendingInput();
                // #530 — 조합 중이던 dead key 는 **버린다** (IME preedit 은 commit, dead key 는
                // 버림 — GTK 의 focus-out 과 같다). 화면 표시도 함께 지운다.
                self.resetCompose();
                // 시연 사이클 발견: focus loss 마다 `text_input.disable + commit`
                // 호출하면 fcitx5 가 매 cycle 한글 모드 상태 reset → 사용자가
                // 다시 focus 받았을 때 한글 모드인데 영문만 들어오는 회귀.
                // 다른 wayland terminal (gnome-terminal / kitty) 도 명시 disable
                // 안 보냄 — fcitx5 가 자체 wl_keyboard focus 추적해서 비활성.
                // 우리도 disable 생략 + state 만 동기.
                self.text_input_enabled = false;
                self.last_cursor_rect_x = -1;
            },
            wl_keyboard_event_key => try self.handleKeyboardKey(payload),
            wl_keyboard_event_modifiers => self.handleKeyboardModifiers(payload),
            wl_keyboard_event_repeat_info => self.handleKeyboardRepeatInfo(payload),
            else => {},
        }
    }

    /// L12-β — cross-platform `tab_actions.Host` build. callback ptr 와
    /// override_ptr 가 Client 의 stable 주소를 가리키도록 매 호출 시 fresh.
    /// session 이 null (createTab 전) 이면 fatal — 호출자가 보장해야 한다.
    fn buildTabActionsHost(self: *Client) tab_actions.Host {
        return .{
            .session = &self.session.?,
            .override_ptr = &self.tab_scroll_override,
            .invalidate = linuxTabInvalidate,
            .clipboard_copy = linuxTabClipboardCopy,
            .primary_copy = linuxTabPrimaryCopy,
            .terminate = linuxTabTerminate,
            .keep_alive = linuxTabKeepAlive,
            .user_data = self,
        };
    }

    /// L12-γ-2 — macOS `commitPendingInput` 동등. focus loss / hide / 단축키
    /// 등 "지금 멈춰" 시점에 진행 중인 입력 (cell preedit + IME pending) 을
    /// 활성 탭 PTY 로 **commit** (cancel 아님). Escape 만 명시적 cancel —
    /// macOS Cocoa quirk (#175) 동등 정책.
    fn commitPendingInput(self: *Client) void {
        self.settlePendingInput(.commit);
    }

    /// #646 — 검색바가 키보드를 갖고 있는가. 바가 열려 있으면 언제나 참이다 — 포커스를
    /// 터미널과 나누지 않는다 (`host/macos.zig` 의 `searchFocused` 에 근거가 있다).
    fn searchFocused(self: *Client) bool {
        const session = if (self.session) |*s| s else return false;
        const tab = session.activeTab() orelse return false;
        return tab.search.is_open;
    }

    /// #646 — 검색 입력이 만든 변화를 화면에 반영한다.
    fn applySearchEffect(self: *Client, eff: search_input.Effect) void {
        // #646 — 바가 닫히면 hover 도 푼다. 안 그러면 `×` 로 닫은 뒤 다음에 열었을 때
        // 마우스를 움직이기 전까지 옛 강조가 남는다 (macOS 와 같은 규칙).
        if (eff.closed) self.search_hover = null;
        if (eff.redraw) self.requestRedraw();
    }

    /// #646 — 검색 입력칸에 키 하나. 의미는 `search_input` 이 정한다.
    fn searchApplyKey(self: *Client, k: search_input.Key) void {
        const session = if (self.session) |*s| s else return;
        const tab = session.activeTab() orelse return;
        const eff = search_input.key(&tab.search, self.allocator, k, tab.title_clock.read()) catch return;
        self.applySearchEffect(eff);
    }

    /// #646 — 확정된 글자를 검색어에 끼운다. 타이핑 · dead key 조합 · IME 확정 · paste 가
    /// 모두 이리로 온다.
    fn searchInsertText(self: *Client, text: []const u8) void {
        const session = if (self.session) |*s| s else return;
        const tab = session.activeTab() orelse return;
        const eff = search_input.insertText(&tab.search, self.allocator, text, tab.title_clock.read()) catch return;
        self.applySearchEffect(eff);
    }

    /// #646 — 검색바 caret 이 차지하는 사각형 (physical px, surface 기준). IME 후보창을 그
    /// 아래에 띄우는 데 쓴다. 바가 안 떠 있으면 `null`.
    ///
    /// 자리 계산은 renderer 가 caret 을 그릴 때와 **같은 helper** 를 탄다
    /// (`search_bar.caretOffsetPt`) — 둘이 갈리면 후보 목록이 caret 에서 떨어져 뜬다.
    fn searchCaretRectPx(self: *Client) ?CursorRect {
        const v = self.searchBarViewNow() orelse return null;
        const session = if (self.session) |*s| s else return null;
        const tab = session.activeTab() orelse return null;
        const sc = self.renderer.scale;
        const cw = @as(f32, @floatFromInt(self.renderer.tab_font_ctx.cell_width_px)) / sc;
        const ch = @as(f32, @floatFromInt(self.renderer.tab_font_ctx.cell_height_px)) / sc;
        const offset = search_bar.caretOffsetPt(
            tab.search.needle.items,
            self.preedit_text.items,
            tab.search.caret,
            cw,
            tab.search.field_scroll_px,
        );
        // 입력칸을 벗어나면 가장자리에 붙인다 — 후보창이 화면 밖으로 나가는 것보다 낫다.
        const x_pt = std.math.clamp(v.field.x + offset, v.field.x, v.field.x + v.field.w);
        const top_pt = v.field.y + (v.field.h - ch) * 0.5;
        return .{
            .x = @intFromFloat(@round(x_pt * sc)),
            .y = @intFromFloat(@round(top_pt * sc)),
            .w = @intFromFloat(@round(cw * sc)),
            .h = @intFromFloat(@round(ch * sc)),
        };
    }

    /// #646 — `searchBarViewNow` 의 `const` 판. 커서 모양 판정처럼 상태를 안 바꾸는
    /// 자리에서 쓴다.
    fn searchBarViewConst(self: *const Client) ?search_bar.View {
        const session = if (self.session) |*s| s else return null;
        if (session.active_tab >= session.tabs.items.len) return null;
        if (!session.tabs.items[session.active_tab].activeTab().search.is_open) return null;
        if (self.search_geom.pane.w <= 0) return null;
        return search_bar.view(self.search_geom);
    }

    /// #646 — 지금 화면에 있는 검색바의 배치. 안 떠 있으면 `null`.
    fn searchBarViewNow(self: *Client) ?search_bar.View {
        if (!self.searchFocused()) return null;
        if (self.search_geom.pane.w <= 0) return null; // 아직 한 프레임도 안 그렸다
        return search_bar.view(self.search_geom);
    }

    /// #646 — 검색바 위 누름을 처리한다. **처리했으면 `true`** — 그때 호출자는 터미널
    /// 경로로 넘기지 않는다. 바가 터미널 셀 **위에 떠 있어서** 가로채지 않으면 바 위 드래그가
    /// 터미널 선택을 만들고 마우스 리포팅을 켠 앱에 좌표가 전송된다.
    fn searchBarMouseDown(self: *Client) bool {
        const v = self.searchBarViewNow() orelse return false;
        const s = self.renderer.scale;
        const x = @as(f32, @floatFromInt(self.pointer_x_px)) / s;
        const y = @as(f32, @floatFromInt(self.pointer_y_px)) / s;
        if (!search_bar.contains(v, x, y)) return false;

        const session = if (self.session) |*sess| sess else return true;
        const tab = session.activeTab() orelse return true;
        if (search_bar.hit(v, x, y)) |c| {
            const eff = search_input.control(&tab.search, self.allocator, c, tab.title_clock.read()) catch return true;
            self.applySearchEffect(eff);
            return true;
        }
        if (x >= v.field.x and x < v.field.x + v.field.w) {
            const cw = @as(f32, @floatFromInt(self.renderer.tab_font_ctx.cell_width_px)) / s;
            tab.search.caret = search_bar.fieldCaret(
                tab.search.needle.items,
                cw,
                tab.search.field_scroll_px,
                x - v.field.x,
            );
            self.requestRedraw();
        }
        return true;
    }

    /// #646 — xkb keysym → 검색 입력칸이 뜻을 두는 키. `null` 이면 입력칸이 안 쓰는 키다.
    fn searchKeyFromSym(sym: u32, shift: bool) ?search_input.Key {
        return switch (sym) {
            // Return / KP_Enter — 기본은 아래로, Shift 면 위로.
            xkb_key_return, 0xff8d => if (shift) .match_up else .match_down,
            xkb_key_escape => .close,
            0xff08 => .backspace, // BackSpace
            0xffff => .delete, // Delete
            0xff51 => .left,
            0xff53 => .right,
            0xff50 => .home,
            0xff57 => .end,
            else => null,
        };
    }

    /// #646 — 한 줄 입력칸이 뜻을 두지 않는 나브키. 삼키지 않으면 검색어를 치는 동안 방향키
    /// escape sequence 가 셸로 새어 히스토리가 넘어간다 (#282 A9 와 같은 샘).
    fn searchNavSym(sym: u32) bool {
        return switch (sym) {
            0xff52, 0xff54, xkb_key_page_up, xkb_key_page_down, 0xff63, 0xff09 => true,
            else => false, // Up · Down · Page_Up · Page_Down · Insert · Tab
        };
    }

    /// #583 B14 — 진행 중인 입력을 **PTY 로 보내지 않고 버린다.** 확정 대상 셸이 이미 죽은
    /// 자리 (`drainExitedTabs`) 를 위해 있다 — 자세한 근거는 `abandonShell` 주석.
    fn discardPendingInput(self: *Client) void {
        self.settlePendingInput(.abandon);
    }

    /// 두 모드의 차이는 **cell preedit 을 PTY 로 보내는지 하나뿐**이다. IME 쪽 정리 (아래 3)) 는
    /// 양쪽 다 필요하므로 한 함수에 둔다 — 나누면 fcitx5 자모 buffer 를 비우는 절차가 복제된다.
    fn settlePendingInput(self: *Client, mode: enum { commit, abandon }) void {
        const had_preedit = self.preedit_text.items.len > 0 or self.pending_preedit.items.len > 0;
        // 1) Cell preedit (terminal IME 조합 중) — PTY 로 직접 송신.
        if (self.preedit_text.items.len > 0) {
            // #646 — commit 은 **지금의 sink** 로 간다. 검색바가 키보드를 갖고 있으면
            // 검색어, 아니면 PTY 다 (`input_policy.Pending.commit` 이 뜻하는 것).
            if (mode == .commit) {
                if (self.searchFocused())
                    self.searchInsertText(self.preedit_text.items)
                else
                    self.queueInput(self.preedit_text.items);
            }
            self.preedit_text.clearRetainingCapacity();
            self.renderer.preedit_text = "";
        }
        // 2) Wayland text-input pending (다음 done 안 온 batch) 도 cleanup.
        self.pending_preedit.clearRetainingCapacity();
        self.pending_commit.clearRetainingCapacity();
        // 3) 시연 사이클 발견: client 가 preedit 자모를 PTY 송신해도 fcitx5
        //    의 internal IME state 의 자모 buffer 는 그대로 남음 → 다음
        //    typing 시 *이전 자모 + 새 자모* 가 한 음절로 commit 됨.
        //    text_input.disable + commit → fcitx5 가 자기 IME session 종료
        //    + 자모 buffer 비움. 즉시 enable + commit 으로 새 session 시작.
        if (had_preedit and self.text_input_id != 0 and self.text_input_enabled) {
            self.sendNoArgs(self.text_input_id, text_input_request_disable) catch {};
            self.sendNoArgs(self.text_input_id, text_input_request_commit) catch {};
            self.text_input_enabled = false;
            self.enableTextInput() catch {};
        }
        self.gate.request();
    }

    /// #544 — 마우스 chrome 의 `×` 가 부르는 자리. **탭바의 `×` 와 단일 탭 컨트롤 스트립의 `×`
    /// 가 같은 함수를 타게** 둔다 — 예전에는 전자가 `closeIndex(activeIndex())`, 후자가
    /// `handleCloseTab` 이라 helper 가 갈렸고, #483 이 그 helper 하나만 pane 닫기로 바꾸는
    /// 순간 **같은 버튼이 탭 수에 따라 다른 것을 닫았다.** `handleCloseTab` (단축키) 과 결과는
    /// 같지만, 두 `×` 가 한 자리를 공유한다는 사실을 코드로 남기려고 따로 둔다.
    fn closeActiveTabFromChrome(self: *Client) void {
        if (self.session == null) return;
        self.leaveShell();
        var host = self.buildTabActionsHost();
        const outcome = tab_actions.closeIndex(&host, self.session.?.activeIndex());
        // #127 — 2 → 1 전환 시 탭바 사라짐 → grid 재계산.
        if (outcome == .changed) {
            self.ensureSessionGrid() catch |err| {
                log.appendLine("tab", "ensureSessionGrid after close 'x' failed: {s}", .{@errorName(err)});
            };
        }
    }

    /// #692 — `app_actions` 에 넘기는 host 어댑터. 세션이 아직 없으면 null — 액션이 할 일이 없다.
    /// `tabs()` 가 그 안의 `tab_actions.Host` 를 가리키므로 호출자는 `var` 로 받아 포인터를 넘긴다.
    fn actionHost(self: *Client) ?LinuxActionHost {
        if (self.session == null) return null;
        return .{ .client = self, .tab_host = self.buildTabActionsHost() };
    }

    /// #692 — 공통 액션 처리부 (`app_actions.zig`) 가 부르는 Linux 쪽 훅.
    const LinuxActionHost = struct {
        client: *Client,
        tab_host: tab_actions.Host,

        pub fn session(h: *LinuxActionHost) *session_core.SessionCore {
            return &h.client.session.?;
        }
        pub fn tabs(h: *LinuxActionHost) *tab_actions.Host {
            return &h.tab_host;
        }
        pub fn rt(h: *LinuxActionHost) Runtime {
            return h.client.rt;
        }
        pub fn allocator(h: *LinuxActionHost) std.mem.Allocator {
            return h.client.allocator;
        }
        pub fn shell(h: *LinuxActionHost) []const u8 {
            return h.client.config.shell;
        }
        pub fn paneArea(h: *LinuxActionHost) pane_layout.Rect {
            return h.client.paneArea();
        }
        pub fn paneMetrics(h: *LinuxActionHost) pane_layout.Metrics {
            return h.client.paneMetrics();
        }
        /// #536 — IME preedit 은 확정하고 조합 중인 dead key 는 버린다. dead key 를 앱이 직접
        /// 조합하는 host 는 Linux 뿐이다.
        pub fn leaveShell(h: *LinuxActionHost) void {
            h.client.leaveShell();
        }
        pub fn stopAutoScroll(h: *LinuxActionHost) void {
            h.client.sel_autoscroll_dir = 0;
        }
        pub fn syncGrids(h: *LinuxActionHost) void {
            h.client.ensureSessionGrid() catch |err| {
                log.appendLine("pane", "ensureSessionGrid failed: {s}", .{@errorName(err)});
            };
        }
        /// 탭바가 생기거나 사라진 것도 `ensureSessionGrid` 가 맞춘다 (`-size` 회차의 창 다시 요청 포함).
        pub fn syncAfterTabCountChange(h: *LinuxActionHost) void {
            h.syncGrids();
        }
        pub fn layoutChanged(h: *LinuxActionHost) void {
            h.client.gate.request();
        }
        /// `-size` 회차는 격자를 요청값에 고정한다. 글자가 커져 화면에 안 들어가면
        /// `guardRequestedGridFits` 가 실행을 끝내므로 글자 크기 단축키를 받지 않는다.
        pub fn fixedGrid(h: *LinuxActionHost) bool {
            return h.client.run_opts.grid != null;
        }
        pub fn fontSize(h: *LinuxActionHost) *terminal_size.TerminalFontSize {
            return &h.client.font_size;
        }
        pub fn cellSize(h: *LinuxActionHost) app_actions.CellSize {
            return .{ .w = @intCast(h.client.renderer.cellWidth()), .h = @intCast(h.client.renderer.cellHeight()) };
        }
        pub fn rebuildFonts(h: *LinuxActionHost, spec: font_spec.Spec) !void {
            try h.client.rebuildRendererFonts(spec, h.client.preferred_scale);
        }
        pub fn yieldTopmost(h: *LinuxActionHost) void {
            h.client.yieldTopmostUntilNextShow();
        }
        pub fn fullscreenKind(h: *LinuxActionHost) ?app_actions.FullscreenKind {
            return switch (h.client.fullscreen_mode) {
                .none => null,
                .cover => .screen,
                .avoid => .workarea,
            };
        }
        pub fn toggleFullscreen(h: *LinuxActionHost, kind: app_actions.FullscreenKind) void {
            h.client.toggleFullscreen(switch (kind) {
                .screen => .cover,
                .workarea => .avoid,
            });
        }
        pub fn toggleVisibility(h: *LinuxActionHost) void {
            h.client.handleActivatedToggle() catch |err| {
                log.appendLine("command-menu", "toggle failed: {s}", .{@errorName(err)});
            };
        }
        /// #929 — 물러나 있어도 앞으로 가져오지 않고 늘 숨긴다.
        pub fn hideWindow(h: *LinuxActionHost) void {
            if (!h.windowVisible()) return;
            h.client.toggleVisible() catch |err| {
                log.appendLine("command-menu", "hide failed: {s}", .{@errorName(err)});
            };
        }
        pub fn windowVisible(h: *LinuxActionHost) bool {
            return !h.client.surface_hidden and !h.client.self_minimized;
        }
        /// #213 — About 은 reentrancy 밖 `drainAboutRequest` 가 연다. 여기서는 flag 만.
        pub fn showAbout(h: *LinuxActionHost) void {
            h.client.pending_about_request = true;
        }
        pub fn paste(h: *LinuxActionHost) void {
            h.client.requestPaste();
        }
        /// #831 — 가운데 클릭과 같은 PRIMARY.
        pub fn pasteSelection(h: *LinuxActionHost) void {
            h.client.requestPasteFrom(&h.client.primary);
        }
        /// main loop 의 `drainQuitRequest` 가 확인 다이얼로그를 띄운다.
        pub fn quit(h: *LinuxActionHost) void {
            h.client.pending_quit_request = true;
        }
    };

    /// #483 4c — `+` 클릭. Alt 를 누르고 있으면 새 탭이 아니라 활성 pane 분할 (Windows Terminal 의 Alt+클릭
    /// 선례). 방향은 활성 pane 의 모양대로 — 넓으면 오른쪽, 높으면 아래 (WT 의 `auto`).
    fn handlePlusClick(self: *Client) void {
        // #536 — 조합 버림은 `app_actions.newTab` · `app_actions.split` 안에 있다 (여기서 먼저 부르면 활성 pane
        // 을 못 찾아 아무 일도 안 하는 경우에도 조합이 사라진다).
        var h = self.actionHost() orelse return;
        if (!self.keyboard.altActive()) return app_actions.newTab(&h);
        const pr = self.activePaneRect() orelse return;
        app_actions.split(&h, if (pr.rect.w >= pr.rect.h) .right else .down);
    }

    /// #483 4c — 분할선 드래그를 놓았다: 여기서 한 번만 트리에 적용하고 격자를 맞춘다 (PTY resize 한 번).
    /// 최소 크기 아래 자리면 아무 일도 없다 — 고스트도 그 자리에는 안 그려졌다.
    fn finishSeparatorDrag(self: *Client, d: SepDrag) void {
        const session = if (self.session) |*s| s else return;
        const axis = if (d.axis == .side_by_side) "x" else "y";
        if (session.setSeparatorPx(d.node, d.px, self.paneArea(), self.paneMetrics())) |placed| {
            log.logPaneSeparatorMoved(d.node, axis, placed);
        } else {
            log.logPaneSeparatorUnchanged(d.node);
        }
        self.gate.request();
    }

    /// #483 4b — 포인터 아래 pane 이 활성 pane 이 아니면 그 pane 으로 포커스를 옮기고 true. 분할선 위 ·
    /// 탭바 · pane 하나 · 이미 활성이면 false. 떠나는 pane 에 preedit 을 확정하고 진행 중 pointer mode 를
    /// 정리한 **뒤** 옮긴다 — 순서가 바뀌면 자모가 새 pane 의 PTY 로 간다.
    fn focusPaneUnderPointer(self: *Client) bool {
        const session = if (self.session) |*s| s else return false;
        const group = session.activeGroup() orelse return false;
        const id = session.paneIdAt(self.pointer_x_px, self.pointer_y_px, self.paneArea(), self.paneMetrics()) orelse return false;
        if (id == group.active_pane) return false;
        self.leaveShell();
        group.activeTab().interaction.cancelPointerModes();
        self.sel_autoscroll_dir = 0;
        _ = session.setActivePane(id);
        log.logPaneFocusByClick(id);
        self.gate.request();
        return true;
    }

    /// #583 B14 — 지금 키를 받는 셸의 식별자 (`pending_close_buf` 의 원소와 같은 표현 —
    /// `Tab.exit_token`, #877). 세션이 없거나 활성 탭이 없으면 0 이라 어떤 close 와도 같지 않다
    /// (토큰은 1 부터다).
    fn activeShellToken(self: *Client) usize {
        if (self.session) |*session| {
            if (session.activeTab()) |tab| return tab.exit_token;
        }
        return 0;
    }

    /// L12-β — read thread 가 `pending_close_buf` 에 쌓아둔 ptr 들 main thread
    /// 에서 일괄 처리. `tab_actions.closeByPtr` 의 outcome 가 `.ended` (마지막
    /// 탭) 면 shell_exited true → main loop 종료. `.changed` 면 redraw.
    fn drainExitedTabs(self: *Client) void {
        if (self.session == null) return;
        self.pending_close_mutex.lockUncancelable(self.rt.io);
        const closes = self.pending_close_buf.toOwnedSlice(self.allocator) catch &.{};
        self.pending_close_mutex.unlock(self.rt.io);
        defer self.allocator.free(closes);
        if (closes.len == 0) return;

        var host = self.buildTabActionsHost();
        var any_changed = false;
        for (closes) |ptr| {
            // #583 B14 — 이 close 가 **활성 셸**을 치우는지 먼저 본다. 닫은 뒤에는 형제 pane 이
            // 활성이라 구별할 수 없고, 그 상태로 조합을 확정하면 그 형제 셸로 샌다.
            const closing_active = ptr == self.activeShellToken();
            switch (tab_actions.closeByPtr(&host, ptr) orelse continue) {
                .ended => {
                    log.appendLine("tab", "last tab exited — shutting down", .{});
                    self.shell_exited.store(true, .release);
                    return;
                },
                .changed => {
                    any_changed = true;
                    if (closing_active) self.abandonShell();
                },
            }
        }
        if (any_changed) {
            // #127 — 탭 카운트 변화 시 cell 영역 동기화. 2 → 1 전환이면
            // 탭바 사라짐 → 남은 탭 grid 확장.
            self.ensureSessionGrid() catch |err| {
                log.appendLine("tab", "ensureSessionGrid after drain failed: {s}", .{@errorName(err)});
            };
            self.gate.request();
        }
    }

    /// L12-β/γ — tab bar 영역 좌클릭. cross-platform `tab_layout.hitArea`
    /// 로 분기 — `<` `>` 화살표 / `+` plus / tab area. tab area 면 hitTab
    /// 으로 어떤 탭인지. close 'x' → closeIndex.
    fn handleTabBarClick(self: *Client, px: i32, py: i32) void {
        if (self.session == null) return;
        const session = &self.session.?;
        const tab_w_px = self.renderer.tabWidthPx();
        const layout_inputs = tab_layout.Inputs{
            .viewport_w = @floatFromInt(self.window_width),
            .tab_count = @intCast(session.count()),
            .tab_w = @floatFromInt(tab_w_px),
            .arrow_w = @floatFromInt(self.renderer.tabArrowWPx()),
            .plus_w = @floatFromInt(self.renderer.tabPlusWPx()),
            .plus_enabled = self.tabPlusEnabled(),
            .close_w = @floatFromInt(self.renderer.tabCloseWPx()),
            .more_w = @floatFromInt(self.renderer.tabMoreWPx()),
            .scroll_x = self.tab_scroll_x,
        };
        const layout = tab_layout.compute(layout_inputs);
        const px_f: f32 = @floatFromInt(px);
        const py_f: f32 = @floatFromInt(py);
        const tab_bar_h_f: f32 = @floatFromInt(self.effectiveTabBarHeightPx());
        const area = tab_layout.hitArea(px_f, py_f, tab_bar_h_f, layout);
        // #282 A6 — SPEC §4.1 "영역 무관 mouse_down = commit". 탭바 컨트롤
        // (화살표 / `+` / `×`) 클릭도 진행 중 preedit 을 확정한다.
        switch (area) {
            .left_arrow => {
                self.commitPendingInput();
                if (tab_layout.scrollByArrow(layout_inputs, layout, .left)) |sx| {
                    self.tab_scroll_x = sx;
                    self.tab_scroll_override = true;
                    self.gate.request();
                }
            },
            .right_arrow => {
                self.commitPendingInput();
                if (tab_layout.scrollByArrow(layout_inputs, layout, .right)) |sx| {
                    self.tab_scroll_x = sx;
                    self.tab_scroll_override = true;
                    self.gate.request();
                }
            },
            // #329 — MAX_TABS 도달 시 비활성 `+` 클릭은 완전 noop (dialog
            // 없음 — 비활성 overflow 화살표와 같은 관례).
            .plus => if (layout.plus_enabled) self.handlePlusClick(),
            // #268 — 우측 끝 `x` = 활성 탭 닫기 (per-tab close 대체).
            .close => self.closeActiveTabFromChrome(),
            .more => {
                self.commitPendingInput();
                self.command_menu_open = !self.command_menu_open;
                self.command_menu_hover = null;
                self.gate.request();
            },
            .tab_area => {
                const hit_index = tab_layout.hitTab(
                    px_f,
                    layout,
                    @floatFromInt(tab_w_px),
                    self.tab_scroll_x,
                    @intCast(session.count()),
                ) orelse return;
                self.leaveShell();
                var host = self.buildTabActionsHost();
                tab_actions.switchTab(&host, hit_index);
                // L12-γ-3 — drag-begin. `world_x = (px - tab_area_x) + scroll_x`
                // — DragState 의 mouse_x 는 idx 0 의 left edge 부터 측정한
                // 좌표 (= 탭 area world 좌표). single-click 이면 `move` 가
                // threshold (5px) 안 넘어 `dragging=false` 유지 → release
                // 의 `finish` 가 null 반환 → reorder 일어나지 않음.
                const world_x: f32 = px_f - layout.tab_area_x + self.tab_scroll_x;
                const tab_w_int: c_int = @intCast(tab_w_px);
                _ = self.tab_drag.begin(@trunc(world_x), tab_w_int, session.count());
            },
            .none => {},
        }
    }

    /// L12-γ-3 — drag 중 pointer motion 처리. tab area 가장자리 hover 시
    /// auto-scroll + `DragState.move` 호출. mouse 가 cell 영역 / scrollbar
    /// 영역으로 벗어나도 drag 자체는 wayland implicit grab 으로 우리 surface
    /// 까지 도달 — `pointer_inside=false` 와 무관.
    fn handleTabDragMotion(self: *Client) void {
        if (self.session == null) return;
        const session = &self.session.?;
        const tab_w_px = self.renderer.tabWidthPx();
        const layout_inputs = tab_layout.Inputs{
            .viewport_w = @floatFromInt(self.window_width),
            .tab_count = @intCast(session.count()),
            .tab_w = @floatFromInt(tab_w_px),
            .arrow_w = @floatFromInt(self.renderer.tabArrowWPx()),
            .plus_w = @floatFromInt(self.renderer.tabPlusWPx()),
            .plus_enabled = self.tabPlusEnabled(),
            .close_w = @floatFromInt(self.renderer.tabCloseWPx()),
            .more_w = @floatFromInt(self.renderer.tabMoreWPx()),
            .scroll_x = self.tab_scroll_x,
        };
        const layout = tab_layout.compute(layout_inputs);
        const px_f: f32 = @floatFromInt(self.pointer_x_px);
        const tab_area_end_f: f32 = layout.tab_area_x + layout.tab_area_w;

        // Drag auto-scroll — pointer 가 tab area 좌/우 가장자리 hover 시 한
        // step 이동. `auto_scroll_w` 안으로 들어오면 한 motion 당 step 만큼.
        const auto_scroll_w: f32 = 30;
        const auto_scroll_step: f32 = 12;
        const total_tabs_w_f: f32 = @as(f32, @floatFromInt(session.count())) *
            @as(f32, @floatFromInt(tab_w_px));
        const max_scroll: f32 = @max(0, total_tabs_w_f - layout.tab_area_w);
        if (px_f < layout.tab_area_x + auto_scroll_w and self.tab_scroll_x > 0) {
            self.tab_scroll_x = @max(0, self.tab_scroll_x - auto_scroll_step);
            self.tab_scroll_override = true;
        } else if (px_f > tab_area_end_f - auto_scroll_w and self.tab_scroll_x < max_scroll) {
            self.tab_scroll_x = @min(max_scroll, self.tab_scroll_x + auto_scroll_step);
            self.tab_scroll_override = true;
        }

        // DragState.move 는 world_x (idx 0 의 left edge 부터 측정) — `begin`
        // 과 같은 좌표계. surface_x - tab_area_x + scroll_x.
        const world_x: f32 = px_f - layout.tab_area_x + self.tab_scroll_x;
        _ = self.tab_drag.move(@trunc(world_x));
        self.gate.request();
    }

    /// L10-α — `text_input.enable()` + content_type + cursor_rect + commit 한
    /// batch. foot terminal (`enter` handler in `ime.c`) 의 정확한 sequence
    /// 동등 — wayland-native terminal 의 검증된 패턴. foot 은 enable 전에
    /// 정확한 cursor 위치 set (0,0,0,0 같은 placeholder 안 보냄) — fcitx5
    /// 가 IME session init 시 cursor 정확한 위치 알아야 자기 한/영 state
    /// 정상 보존.
    fn enableTextInput(self: *Client) !void {
        if (self.text_input_id == 0 or self.text_input_enabled) return;
        try self.sendNoArgs(self.text_input_id, text_input_request_enable);
        try self.sendArgs(self.text_input_id, text_input_request_set_content_type, &.{
            text_input_content_hint_none,
            text_input_content_purpose_terminal,
        });
        // Cursor rectangle — 활성 탭 cursor 의 surface pixel 위치. 정확한
        // 위치 set 후 batch commit (foot 패턴 동등). text-input v3 spec 의
        // cursor_rectangle 단위 = *logical pixel* — 우리 rect 는 physical 이라
        // 변환 후 송신 (fractional scale 환경에서 IME candidate window 정확 위치).
        const rect = self.computeCursorRect();
        var rect_msg = Msg.init(self.text_input_id, text_input_request_set_cursor_rectangle);
        try rect_msg.putI32(self.physicalToLogical(rect.x));
        try rect_msg.putI32(self.physicalToLogical(rect.y));
        try rect_msg.putI32(self.physicalToLogical(rect.w));
        try rect_msg.putI32(self.physicalToLogical(rect.h));
        try rect_msg.send(self.wayland_fd);
        try self.sendNoArgs(self.text_input_id, text_input_request_commit);
        self.text_input_enabled = true;
        self.last_cursor_rect_x = rect.x;
        self.last_cursor_rect_y = rect.y;
        self.last_cursor_rect_w = rect.w;
        self.last_cursor_rect_h = rect.h;
    }

    /// 활성 탭 cursor 의 surface-relative pixel rect. cursor 미가시 / session
    /// 없음이면 (0, 0, cw, ch) — fcitx5 한테 의미 있는 placeholder.
    fn computeCursorRect(self: *const Client) struct { x: i32, y: i32, w: i32, h: i32 } {
        const cw = self.renderer.cellWidth();
        const ch = self.renderer.cellHeight();
        // #483 4b — 활성 pane 의 격자 원점 (pane 하나면 `pad` · `tab_bar_h + pad`).
        const origin = self.activeGridOrigin();
        if (if (self.activeRenderState()) |st| st.cursor.viewport else null) |vp| {
            const x: i32 = origin.x + @as(i32, @intCast(vp.x)) * cw;
            const y: i32 = origin.y + @as(i32, @intCast(vp.y)) * ch;
            return .{ .x = x, .y = y, .w = cw, .h = ch };
        }
        return .{ .x = origin.x, .y = origin.y, .w = cw, .h = ch };
    }

    /// #483 2단계 ① — 활성 탭의 렌더 스냅숏. 이전에는 렌더러가 하나를 들고 있었다.
    /// 세션이 없거나 탭이 없으면 null.
    fn activeRenderState(self: *const Client) ?*const ghostty.RenderState {
        const sess = if (self.session) |*s| s else return null;
        if (sess.active_tab >= sess.tabs.items.len) return null;
        return &sess.tabs.items[sess.active_tab].activeTab().render_state;
    }

    /// IME cursor rectangle 의 named 형 — `updateCursorRectangle` 용.
    const CursorRect = struct { x: i32, y: i32, w: i32, h: i32 };

    /// L10-γ — `set_cursor_rectangle(x, y, w, h)` + commit. surface-relative
    /// pixel 좌표. fcitx5 popover (한자 / 확장 candidate window) 가 cursor 근처
    /// 에 정렬되도록. text-input-v3 spec 의 cursor_rectangle 단위 = **logical
    /// pixel** — fractional scale 환경 (KDE 1.5x / 1.7x 등) 에서 우리 physical
    /// 좌표를 그대로 넘기면 IME 가 큰 logical 좌표로 해석 → popup 화면 중간 등
    /// 엉뚱한 위치. `enableTextInput` 의 변환과 같은 패턴 (사용자 시연 발견).
    ///
    /// 캐시 비교로 cursor 가 실제로 이동했을 때만 전송 (spam 회피). text_input
    /// 미활성이면 no-op.
    fn updateCursorRectangle(self: *Client) !void {
        if (!self.text_input_enabled or self.text_input_id == 0) return;

        const cw = self.renderer.cellWidth();
        const ch = self.renderer.cellHeight();
        const rect: CursorRect = blk: {
            // #646 — 검색 중이면 후보창은 **검색바 caret** 아래에 떠야 한다. 그러지 않으면
            // 화면 저 아래 터미널 커서 옆에 떠서 치는 자리와 후보가 따로 논다.
            if (self.searchCaretRectPx()) |r| break :blk r;

            const st = self.activeRenderState() orelse return;
            const vp = st.cursor.viewport orelse return;
            // #483 4b — 활성 pane 의 격자 원점.
            const origin = self.activeGridOrigin();
            const x: i32 = origin.x + @as(i32, @intCast(vp.x)) * cw;
            const y: i32 = origin.y + @as(i32, @intCast(vp.y)) * ch;
            break :blk CursorRect{ .x = x, .y = y, .w = cw, .h = ch };
        };

        if (rect.x == self.last_cursor_rect_x and
            rect.y == self.last_cursor_rect_y and
            rect.w == self.last_cursor_rect_w and
            rect.h == self.last_cursor_rect_h) return;
        var msg = Msg.init(self.text_input_id, text_input_request_set_cursor_rectangle);
        try msg.putI32(self.physicalToLogical(rect.x));
        try msg.putI32(self.physicalToLogical(rect.y));
        try msg.putI32(self.physicalToLogical(rect.w));
        try msg.putI32(self.physicalToLogical(rect.h));
        try msg.send(self.wayland_fd);
        try self.sendNoArgs(self.text_input_id, text_input_request_commit);
        self.last_cursor_rect_x = rect.x;
        self.last_cursor_rect_y = rect.y;
        self.last_cursor_rect_w = rect.w;
        self.last_cursor_rect_h = rect.h;
    }

    /// L10-α + L10-β — zwp_text_input_v3 server → client events. spec 상
    /// preedit / commit / delete 는 한 batch 로 들어와 `done(serial)` 에서 한
    /// 번에 apply. preedit/commit 텍스트는 pending buffer 에 누적했다가 done
    /// 시점에 commit → PTY 송신, preedit → renderer overlay 갱신.
    fn handleTextInputEvent(self: *Client, opcode: u16, payload: []const u8) !void {
        switch (opcode) {
            text_input_event_enter => {
                // payload: object<wl_surface>. spec 정확한 시점에 enable() 호출 — fcitx5 의
                // IME session init 이 우리 wayland frontend 에 align.
                //
                // #870 — **터미널 surface 에서만 켠다.** 다이얼로그는 자기 surface 를 따로 갖고
                // 키보드를 독점하는데, 거기에는 글자를 넣는 칸이 없다 (캡처 창의 칸은 키 이름을
                // 보여 주는 자리다). 프로토콜은 글자를 넣는 곳에 포커스가 있을 때만 켜라고 한다
                // (text-input-v3: *"as the keyboard focus moves across editable and non-editable
                // elements of the UI"*). 예전에는 surface 를 보지 않고 켜서, 다이얼로그가 떠
                // 있는 동안 입력기가 키를 먼저 받아 조합했고 그 글자가 뒤의 터미널로 들어갔다 —
                // 다이얼로그는 그 키를 보지도 못했다.
                const entered = if (payload.len >= 4) readU32(payload[0..4]) else 0;
                if (entered != self.surface_id) {
                    // 켜지 않는 것만으로는 모자란다 — **끄라고 알려야 한다.** 터미널이 포커스를
                    // 잃을 때 우리는 `disable` 을 보내지 않는다 (`wl_keyboard.leave` 가 상태만
                    // 맞춘다 — 그 자리의 주석). 그래서 compositor 쪽에는 켜진 상태가 남고, 포커스가
                    // 우리 다이얼로그로 옮겨 와도 입력기가 계속 조합한다 (2026-12-05 KDE 실기:
                    // 켜지 않았는데도 preedit · commit 이 왔다).
                    log.appendLineVerbose("wayland", "text_input enter on a non-terminal surface id={d} — disabling (#870)", .{entered});
                    if (self.text_input_id != 0) {
                        try self.sendNoArgs(self.text_input_id, text_input_request_disable);
                        try self.sendNoArgs(self.text_input_id, text_input_request_commit);
                    }
                    self.text_input_enabled = false;
                    return;
                }
                try self.enableTextInput();
            },
            text_input_event_leave => {
                // foot `ime_disable` 동등 — disable + commit + state clear.
                // fcitx5 가 leave 시 명시 disable 받아야 자기 IME session
                // 정확히 종료.
                if (self.text_input_id != 0 and self.text_input_enabled) {
                    try self.sendNoArgs(self.text_input_id, text_input_request_disable);
                    try self.sendNoArgs(self.text_input_id, text_input_request_commit);
                }
                self.text_input_enabled = false;
                // pending preedit / commit batch 도 cleanup (foot `ime_reset_
                // pending` / `ime_reset_preedit` 동등).
                self.pending_preedit.clearRetainingCapacity();
                self.pending_commit.clearRetainingCapacity();
                self.preedit_text.clearRetainingCapacity();
                self.renderer.preedit_text = "";
                self.last_cursor_rect_x = -1;
            },
            text_input_event_preedit_string => {
                // string text + int cursor_begin + int cursor_end. text 만
                // 사용 (cursor_begin/end 는 split 표시용 — L10 단순화 scope 밖).
                var cursor = Parser{ .buf = payload };
                const text = cursor.readString() catch "";
                self.pending_preedit.clearRetainingCapacity();
                try self.pending_preedit.appendSlice(self.allocator, text);
            },
            text_input_event_commit_string => {
                // string text. fcitx5 가 음절 완성 시점에 보내준다. 한 batch
                // 안에 한 commit_string 이 보통이라 append 누적 (spec 상 둘 이상
                // 와도 안전).
                var cursor = Parser{ .buf = payload };
                const text = cursor.readString() catch "";
                try self.pending_commit.appendSlice(self.allocator, text);
            },
            text_input_event_delete_surrounding_text => {
                // uint before + uint after. surrounding_text 미설정이라 보통
                // 안 온다. 로그만.
                log.appendLine("wayland", "text_input delete_surrounding (unexpected — no surrounding set)", .{});
            },
            text_input_event_done => {
                if (payload.len >= 4) {
                    self.text_input_done_serial = readU32(payload[0..4]);
                }
                try self.applyTextInputBatch();
            },
            else => {},
        }
    }

    /// L10-β — text-input-v3 `done` 시점의 batch apply. spec 상 한 batch 의
    /// commit 은 PTY 로, preedit 는 화면 overlay 로 갱신. 매 batch 마다 preedit
    /// 은 새 값 (= empty 도 정상, "조합 끝" 의미) 으로 reset 된다.
    fn applyTextInputBatch(self: *Client) !void {
        // #763 — preedit 이 이 batch 에서 실제로 바뀌는지는 덮어쓰기 **전에** 견준다.
        const preedit_changed = !std.mem.eql(u8, self.preedit_text.items, self.pending_preedit.items);
        var moved = false;
        if (self.pending_commit.items.len > 0) {
            log.appendLineVerbose("wayland", "text_input commit text_len={}", .{self.pending_commit.items.len});
            // #646 — 검색 중이면 확정 글자는 PTY 가 아니라 검색어로 간다.
            if (self.searchFocused())
                self.searchInsertText(self.pending_commit.items)
            else
                self.queueInput(self.pending_commit.items);
            self.pending_commit.clearRetainingCapacity();
        }
        // pending_preedit → preedit_text 로 옮긴 뒤 renderer slice 갱신. paint
        // 호출 시점에 storage 가 valid 해야 하므로 ArrayList 의 owned 메모리에
        // 보관. pending_preedit 가 비어 있으면 preedit_text 도 비움 (overlay
        // 사라짐 = 조합 끝).
        if (self.pending_preedit.items.len > 0) {
            log.appendLineVerbose("wayland", "text_input preedit text_len={}", .{self.pending_preedit.items.len});
        }
        self.preedit_text.clearRetainingCapacity();
        try self.preedit_text.appendSlice(self.allocator, self.pending_preedit.items);
        self.pending_preedit.clearRetainingCapacity();
        // #646 — 검색바가 키보드를 가지면 조합 글자는 터미널 커서가 아니라 **입력칸 안**에
        // 보인다. 조합이 보이는 자리는 하나여야 한다.
        self.renderer.preedit_text = if (self.searchFocused()) "" else self.preedit_text.items;
        // #530 — IME 가 preedit 을 들면 dead key 조합은 버린다. IME 가 키를 가로채는 세션에서는
        // `processKeyEvent` 가 오지 않아 그쪽 defer 로는 지워지지 않는다.
        if (self.preedit_text.items.len > 0) self.resetCompose();
        // #242 — preedit(조합 중)도 사용자 입력 → 맨 아래로(scroll-on-keystroke).
        // composition 은 cursor(맨 아래 live line)에 inline 표시되므로 스크롤백
        // 올린 상태에서 안 내려가면 자기 조합이 안 보임. commit 은 위
        // queueInput 이 scroll.
        //
        // #646 — 검색 중에는 조합이 터미널이 아니라 검색바 안에 보이므로 내릴 이유가 없다.
        // 오히려 검색 결과를 보려고 올려 둔 화면을 맨 아래로 끌어내린다.
        if (self.preedit_text.items.len > 0 and !self.searchFocused()) {
            if (self.session) |*session| moved = session.scrollActiveToBottom();
        }
        // IME 활성 시 wl_keyboard.key event 는 IME 로 raised 되어 우리한테 안
        // 온다. text_input event 만 들어오는 동안 다른 갱신 트리거가 없어
        // 그리기 게이트가 자동으로 안 열린다. preedit 변화가 화면에 보이려면
        // 명시 트리거 필수 — commit batch 면 PTY echo 가 다음 frame 을 어차피
        // 끌고 오지만 preedit 만 변하는 경우는 이 줄이 유일 트리거.
        //
        // #763 — 다만 **바뀐 것이 있을 때만** 켠다. fcitx5 는 키마다 preedit 이 빈 채로 batch 를
        // 보내는데, 그때마다 그리면 그 빈 프레임이 에코 commit 을 대신해 8.5 ms 늦춘다 (#763 ②).
        // 확정 글자의 화면 변화는 위 `queueInput` 과 에코가 맡는다.
        if (preedit_changed or moved) self.gate.request();
    }

    /// #530 — 조합 중 표시에 dead key 문자를 덧붙인다 (`^` 다음 `´` 면 `^´`). 표시할 문자가
    /// 없는 keysym (`Multi_key` · 결합 근사 항목) 은 조용히 건너뛴다 — 조합은 그대로 된다.
    fn appendComposePreview(self: *Client, keysym: u32) void {
        const cp = xkb.Keyboard.deadKeyPreview(keysym) orelse return;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch return;
        if (self.compose_preview_len + n > self.compose_preview_buf.len) return;
        @memcpy(self.compose_preview_buf[self.compose_preview_len..][0..n], enc[0..n]);
        self.compose_preview_len += n;
        self.renderer.compose_preview = self.compose_preview_buf[0..self.compose_preview_len];
        // #242 — IME preedit 과 같은 규칙: 조합 중 표시도 사용자 입력이라 맨 아래로.
        // 표시가 늘었으니 viewport 와 무관하게 그린다.
        if (self.session) |*session| _ = session.scrollActiveToBottom();
        self.gate.request();
    }

    /// #530 — 조합 중 표시를 지운다. 표시가 있었을 때만 다시 그린다.
    fn dropComposePreview(self: *Client) void {
        if (self.compose_preview_len == 0) return;
        self.compose_preview_len = 0;
        self.renderer.compose_preview = "";
        self.gate.request();
    }

    /// #494 · #530 — 조합 중이던 dead key 를 버린다: 상태 기계와 화면 표시를 함께.
    fn resetCompose(self: *Client) void {
        self.keyboard.composeReset();
        self.dropComposePreview();
    }

    /// #536 — **활성 셸을 떠날 때의 입력 정리.** IME preedit 은 확정하고 (`commitPendingInput`)
    /// **조합 중인 dead key 는 버린다** (`resetCompose`). 규칙은 #530 이 창 포커스 이탈에 정한 것과
    /// 같다 — IME 는 commit, dead key 는 버림 (GTK 동등).
    ///
    /// **활성 pane · 탭을 바꾸는 handler 는 예외 없이 이것을 부른다.** 예전에는 그 자리마다
    /// `commitPendingInput` 만 있어서, `^` 를 띄운 채 옆 pane 을 클릭하면 조합 표시가 **따라가서 그
    /// 셸에서 확정됐다** (`ê` 가 조합을 시작하지 않은 셸에 들어갔다 — KDE 실기). 키보드 경로는
    /// `processKeyEvent` 의 `defer` 가 이미 버리고 있어 (#494 의 "Ctrl · Alt 조합은 compose 에 넣지
    /// 않는다") 마우스 · 메뉴만 갈라져 있었다.
    ///
    /// 호출처를 handler 안에 두는 이유는 **진입점 수와 무관해지기 때문**이다. 새 탭 · 분할 · 닫기는
    /// 단축키 · `+` 클릭 · `⋯` 메뉴 세 진입점에서 오는데, 진입점마다 부르면 하나가 빠진다 (첫 수정이
    /// `⋯` 메뉴와 단일 탭 컨트롤 스트립의 `×` 를 그렇게 놓쳤다). 키보드 경로에서 defer 와 겹쳐 두 번
    /// 도는 것은 무해하다 — `resetCompose` 는 idempotent 다.
    fn leaveShell(self: *Client) void {
        self.commitPendingInput();
        self.resetCompose();
    }

    /// #583 B14 — **활성 셸이 스스로 죽어서 떠나는 자리의 입력 정리.** `leaveShell` 과 달리 IME
    /// preedit 도 확정하지 않고 버린다.
    ///
    /// 2026-09-04 결정 (사용자). 확정할 대상이 없다 — 그 셸의 PTY 는 이미 닫혔으므로 확정한
    /// 바이트는 사라지고, 닫은 *뒤에* 확정하면 형제 pane 의 셸로 샌다. 그것이 #536 이 사용자
    /// 조작 경로에서 고친 바로 그 오입력이다 (그때는 `^` 를 띄운 채 옆 pane 을 클릭하니 `ê` 가
    /// 그 셸에 들어갔다). 이 경로는 사용자 조작이 아니라 PTY 종료가 원인이라 #536 의 handler
    /// 목록에 없었고, `drainExitedTabs` 가 `leaveShell` 을 부르지 않아 조합이 남아 있었다.
    ///
    /// **활성 pane · 탭이 실제로 바뀔 때만** 부른다 — 백그라운드 탭의 셸이 끝나는 것은 활성
    /// 셸을 바꾸지 않으므로 그때 버리면 멀쩡한 조합을 이유 없이 깬다.
    fn abandonShell(self: *Client) void {
        self.discardPendingInput();
        self.resetCompose();
    }

    /// #494 — Compose 표를 한 번 올린다. dead key (`^` `¨` `´` `` ` `` …) 는 keymap 만으로는 글자가
    /// 되지 않고 (`xkb_state_key_get_utf8` 이 빈 문자열), 다음 키와의 조합은 locale 의 Compose
    /// 파일이 정한다. GTK · Qt 가 같은 표를 쓴다.
    ///
    /// locale 은 libxkbcommon 규약대로 `LC_ALL` → `LC_CTYPE` → `LANG` 순으로 읽고, 다 비어 있으면
    /// `C` 다 — 그러면 `setComposeLocale` 안에서 `en_US.UTF-8` 로 떨어진다. 결과는 로그 한 줄로
    /// 남긴다: dead key 가 조합되지 않는다는 신고가 오면 이 줄이 첫 갈림길이다.
    fn ensureCompose(self: *Client) void {
        if (self.compose_setup_done) return;
        self.compose_setup_done = true;
        var locale_buf: [128]u8 = undefined;
        const locale = self.composeLocale(&locale_buf);
        // 네 갈래 모두 항상 남긴다 — 성공 줄만 verbose 로 두면 "dead key 가 안 된다" 는 제보에서
        // 평소 로그로는 성공/실패를 가를 수 없다 (실기 검증에서 실제로 한 번 헛돌았다, #494).
        // 부팅에 한 줄이고 `keyboard keymap loaded` 도 같은 자리에 항상 남는다.
        switch (self.keyboard.setComposeLocale(locale)) {
            .ready => log.appendLine("wayland", "compose table loaded locale={s}", .{locale}),
            .fallback_locale => log.appendLine("wayland", "compose table for locale={s} not found -- using en_US.UTF-8", .{locale}),
            .unavailable => log.appendLine("wayland", "compose table unavailable locale={s} -- dead keys will not combine", .{locale}),
            .no_symbols => log.appendLine("wayland", "libxkbcommon has no compose symbols -- dead keys will not combine", .{}),
        }
    }

    /// `LC_ALL` → `LC_CTYPE` → `LANG` 중 첫 비어 있지 않은 값을 NUL 종단으로 `buf` 에 담는다.
    /// 없으면 `"C"`. 버퍼를 넘는 값은 건너뛴다 — locale 이름은 길어도 수십 바이트다.
    fn composeLocale(self: *Client, buf: []u8) [:0]const u8 {
        for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |key| {
            const value = self.rt.environ.getPosix(key) orelse continue;
            if (value.len == 0 or value.len >= buf.len) continue;
            @memcpy(buf[0..value.len], value);
            buf[value.len] = 0;
            return buf[0..value.len :0];
        }
        return "C";
    }

    fn handleKeyboardKeymap(self: *Client, payload: []const u8) !void {
        if (payload.len < 8) return error.WaylandBadMessage;
        const format = readU32(payload[0..4]);
        const size_u32 = readU32(payload[4..8]);
        const fd = try self.takeReceivedFd();
        defer closeFd(fd);

        if (format != wl_keyboard_keymap_format_xkb_v1) {
            log.appendLine("wayland", "unsupported keyboard keymap format={}", .{format});
            return;
        }
        if (size_u32 == 0) return error.WaylandBadKeymap;

        const size: usize = @intCast(size_u32);
        const memory = try posix.mmap(
            null,
            size,
            .{ .READ = true },
            .{ .TYPE = .PRIVATE },
            fd,
            0,
        );
        defer posix.munmap(memory);

        try self.keyboard.setKeymap(self.allocator, memory);
        // #494 — dead key 조합 (Compose). `xkb_context` 가 첫 keymap 에서 생기므로 여기서 올린다.
        // 두 번째 keymap 부터는 아무 일도 안 한다 — 표는 layout 이 아니라 locale 의 것이다.
        self.ensureCompose();
        // #513 — **받은 keymap 이 어느 layout 인지 남긴다.** COSMIC 에서 키보드를 꽂으면
        // 위치 표기 hotkey 가 직전 layout 의 글자로 재등록되는데, 로그만 봐서는
        // *compositor 가 옛 keymap 을 보낸 것*인지 *우리가 잘못 읽은 것*인지 구분할 수
        // 없었다. 아래 `writeCosmicPositionHotkey` 가 남기는 `key=` 와 나란히 읽으면
        // 그 자리에서 갈린다 — 이름이 직전 layout 이면 compositor 쪽, 지금 layout 인데
        // 글자가 엉뚱하면 우리 쪽이다.
        var layout_buf: [256]u8 = undefined;
        if (self.keyboard.layoutNames(&layout_buf)) |names| {
            log.appendLine("wayland", "keyboard keymap loaded size={} layouts=[{s}]", .{ size, names });
        } else {
            log.appendLineVerbose("wayland", "keyboard keymap loaded size={}", .{size});
        }
        // #496 1-a — layout 이 바뀌면 이 event 가 다시 온다. 그래서 매번 다시 푼다.
        self.resolveBindingFallbacks();
        self.refreshKdeKeymapHotkey();
        self.writeCosmicPositionHotkey();
    }

    fn handleKeyboardKey(self: *Client, payload: []const u8) !void {
        if (payload.len < 16) return error.WaylandBadMessage;
        const serial = readU32(payload[0..4]);
        const key = readU32(payload[8..12]);
        const state = readU32(payload[12..16]);
        // #441 축 ② — 응답 지연은 **눌림**에서 시작한다 (뗌은 화면을 안 바꾼다).
        if (state == wl_keyboard_key_state_pressed) perf.markInput();
        // L12-γ-5 — pressed 면 repeat timer arm, released 면 disarm (같은
        // key 한정 — 다른 key 가 이미 repeat 중이면 그건 새 key 의 press 가
        // swap 했을 때만 cancel).
        if (state == wl_keyboard_key_state_pressed) {
            self.key_repeat_keycode = key;
            self.key_repeat_next_ms = self.rt.nowMs() + @as(i64, self.key_repeat_delay_ms);
        } else if (state == wl_keyboard_key_state_released and self.key_repeat_keycode == key) {
            // released — same key disarm.
            //
            // #546 — 이 disarm 이 `maybeRepeatKey` 의 스테일 발동 방어의 전제다. 그 함수가
            // 발동 전에 큐를 비우는 목적이 *여기서* disarm 이 걸리게 하는 것이라서,
            // #538 이 release 를 `processKeyEvent` 로 흘리려고 아래 조기 반환을 없앨 때도
            // 이 disarm 은 그 자리에 그대로 남아야 한다. 옮기거나 순서를 바꾸면 `Ctrl+Shift+W`
            // 한 번에 탭 둘이 닫히는 증상이 조용히 되돌아온다.
            self.key_repeat_keycode = 0;
        }
        // #538 — 뗌(release) 은 **`processKeyEvent` 를 타지 않는다.** 그 함수는 다이얼로그
        // 라우팅 · 커맨드 메뉴 · compose · 단축키 분류가 전부 엮여 있어서, 뗌을 흘리면
        // 단축키가 두 번 발동하고 compose 상태가 깨진다. 뗌에 필요한 것은 인코딩뿐이라
        // `sendEncodedKey` 로 직행한다.
        //
        // 모드 검사는 하지 않는다 — 인코더가 거른다 (`key_encode.Event.action` 주석).
        // 다만 **다이얼로그 · 메뉴가 떠 있으면 보내지 않는다.** 그때 press 는 PTY 로
        // 가지 않았으므로 뗌만 가면 앱이 짝 없는 release 를 본다.
        if (state == wl_keyboard_key_state_released) {
            if (self.dialog.active() or self.command_menu_open) return;
            self.last_serial = serial;
            self.sendEncodedKey(key, key + wayland_xkb_keycode_offset, "", .release);
            return;
        }
        if (state != wl_keyboard_key_state_pressed and state != wl_keyboard_key_state_repeated) return;
        try self.processKeyEvent(serial, key, if (state == wl_keyboard_key_state_repeated) .repeat else .press);
    }

    /// L12-γ-5 — main loop 의 매 iteration 에서 repeat timer 검사. timer 가
    /// arm 되어 있고 (`key_repeat_keycode != 0`) 현재 시간이 next_ms 넘으면
    /// `processKeyEvent` 를 simulated `repeated` state 로 재호출.
    ///
    /// #546 — 발동 전에 소켓 큐를 한 번 비운다. 반복을 내보내는 근거는 *키가 아직
    /// 눌려 있다* 는 것인데, 그 근거는 우리가 마지막으로 읽은 이벤트까지만 유효하다.
    /// 오래 걸린 핸들러 (탭을 닫으면 pane 마다 `Pty.deinit` 의 500 ms 유예가 직렬로
    /// 쌓인다 — `terminal/posix/pty.zig`) 동안 도착한 release 는 아직 큐에 있어서,
    /// 그대로 발동하면 **이미 뗀 키로** 반복이 한 번 더 나간다. `Ctrl+Shift+W` 한 번이
    /// 탭 둘을 닫은 것이 그 결과였다 (2 pane 탭 = 약 1 초 블록 > KDE 기본 반복 지연
    /// 600 ms). 큐를 먼저 비우면 `handleKeyboardKey` 의 disarm 이 걸려 발동이 취소된다.
    ///
    /// 문턱 상수를 두지 않은 이유는 블록 시간이 pane 수 · 자식 프로그램에 따라 달라서
    /// 어떤 값도 근거가 없기 때문이다. 대신 *사실을 다시 읽어* 판단한다.
    ///
    /// 비용은 타이머가 만료된 순간에만 든다 (평소에는 위 두 early return 에서 끝난다).
    /// 재진입 안전 — 이 함수의 호출처 셋 (main loop · confirm pump · prompt pump) 이
    /// 모두 `pollAndDispatch` 가 *반환한 뒤* 라, #213 의 `dispatchBuffered` 중첩이 아니다.
    fn maybeRepeatKey(self: *Client) !void {
        if (self.key_repeat_keycode == 0) return;
        if (self.key_repeat_rate_hz <= 0) return;
        if (self.rt.nowMs() < self.key_repeat_next_ms) return;

        // 밀린 입력을 먼저 반영한다. 오류는 삼킨다 — 이 드레인은 발동 여부를 가리기 위한
        // 기회적 확인이고, 진짜 dispatch 경로는 루프 자신의 `pollAndDispatch` 라서 연결이
        // 끊겼으면 다음 iteration 이 같은 오류를 제대로 올린다.
        self.drainInputBeforeRepeat() catch {};

        if (self.key_repeat_keycode == 0) return; // release 가 disarm 했다
        if (self.key_repeat_rate_hz <= 0) return; // repeat_info 가 그 사이에 바뀌었다
        // 드레인이 앱을 끝냈으면 (마지막 탭이 닫혔다 등) 단축키를 한 번 더 태우지 않는다.
        if (!self.running or self.shell_exited.load(.acquire)) return;

        const now = self.rt.nowMs();
        if (now < self.key_repeat_next_ms) return; // 새 press 가 arm 을 다시 잡았다
        try self.processKeyEvent(self.last_serial, self.key_repeat_keycode, .repeat);
        self.key_repeat_next_ms = now + @divTrunc(1000, @as(i64, self.key_repeat_rate_hz));
    }

    /// #546 — 반복 발동 전에 wayland 입력을 논블로킹으로 한 번 비운다.
    ///
    /// `pollAndDispatch(0)` 을 쓰지 않는 이유는 그 함수가 buffer 에 partial message 가
    /// 남아 있으면 **소켓을 아예 읽지 않고** 돌아오기 때문이다 (`input_len > 0` early
    /// return). 이 자리가 봐야 하는 것은 *블록 동안 새로 도착한* release 라서 그 경로로는
    /// 부족하다. `readAndDispatch` 는 받은 바이트를 `input_len` 뒤에 이어 붙이므로
    /// partial message 도 이 호출로 완성된다.
    ///
    /// `readAndDispatch` 는 EAGAIN 을 `n == 0` 으로 받아 `WaylandConnectionClosed` 로
    /// 올리므로, **poll 로 읽을 것이 있음을 확인한 뒤에만** 부른다.
    fn drainInputBeforeRepeat(self: *Client) !void {
        if (self.input_len > 0) try self.dispatchBuffered();
        var fds = [_]posix.pollfd{.{
            .fd = self.wayland_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        if (try posix.poll(&fds, 0) == 0) return;
        if ((fds[0].revents & posix.POLL.IN) != 0) try self.readAndDispatch();
    }

    /// L12-γ-5 — keyboard.key 의 실제 처리 (byte parsing 분리 후). pressed /
    /// repeated 둘 다 같은 path. serial 은 clipboard 등 시점 기록용으로 자기
    /// 자신에게 보관 (matchClipboardSerial 같은 path 에서 사용).
    fn processKeyEvent(self: *Client, serial: u32, key: u32, action: key_encode.Action) !void {
        self.last_serial = serial;

        // #494 — compose 를 거치지 않고 끝난 키 (다이얼로그 · 메뉴 · 단축키 · Ctrl/Alt
        // 조합 · IME preedit 중) 가 끼면 조합 중이던 dead key 를 버린다. `^` 를 누른 뒤 Enter 나
        // Ctrl+C 를 쳤으면 조합 의도는 끝난 것이고, 그 뒤 `e` 에서 `ê` 가 튀어나오면 더 놀랍다.
        // modifier 키 자체 (Shift 를 누르는 것) 는 `composeFeed` 가 IGNORED 로 받아 상태를 지키므로
        // `^` → Shift+`e` → `Ê` 는 그대로 된다.
        // (#530) 화면의 `^` 표시도 함께 지운다.
        var fed_compose = false;
        defer if (!fed_compose) self.resetCompose();

        // #203 Phase C — dialog 활성 시 모든 키 dialog 로 라우팅 (Enter / Esc /
        // Tab 만 의미). modal — 다른 키 swallow. preedit / 단축키 모두
        // 이 위로 통과 못 함 (NSAlert / MessageBoxW 의 modal 동등).
        if (self.dialog.active()) {
            self.handleDialogKey(key);
            return;
        }

        // #329 — command menu 가 열려 있으면 키는 메뉴 계층이 소비한다.
        // 단 Ctrl/Alt 조합(단축키·paste·interrupt)은 **메뉴를 닫고 아래 기존
        // 경로로 정상 실행** — SPEC §3 "단축키·명시적 paste 는 메뉴 닫고
        // 정상 실행" + Ctrl+C 도 동일(2026-07-23 사용자 확정 (a)). 재감사에서
        // Linux 만 모든 키를 삼켜 Ctrl+Shift+T 가 noop 이고 Alt+Enter 가
        // Return 으로 오인돼 focus 항목을 실행하던 결함 수정. Windows
        // (.shortcut/.paste/.interrupt 이벤트에서 close 후 실행) / macOS
        // (Cmd·Ctrl 조합이면 close 후 기존 경로)와 대칭.
        if (self.command_menu_open) {
            if (self.keyboard.ctrlActive() or self.keyboard.altActive()) {
                self.closeCommandMenu();
                // fallthrough — 아래 classifyInput → input_policy 경로가 처리.
            } else {
                self.handleCommandMenuKey(key);
                return;
            }
        }

        const xkb_key = key + wayland_xkb_keycode_offset;
        const sym_opt = self.keyboard.oneSym(xkb_key);
        const ctrl = self.keyboard.ctrlActive();
        const shift = self.keyboard.shiftActive();
        const alt = self.keyboard.altActive();

        // #296 — 상태-의존 정책(terminal preedit × 입력)은 공통
        // input_policy.resolve 한 곳에서 결정한다. host 는 native → Input 분류만.
        // 정책 대상이 아니면(일반 문자 / 터미널 control char / preedit-Ctrl
        // commit / scroll) 아래 기존 PTY 경로로 흘린다.
        if (sym_opt) |sym| {
            // #493 3-c — 분류의 기준이 config 다. #496 — 같은 event 의 물리 위치를
            // 함께 넘겨 위치로 적은 binding 도 매칭되게 한다. `key` 는 wl_keyboard 가
            // 준 raw evdev keycode 다 (xkb 는 여기에 8 을 더한 값을 쓴다).
            const code = physical_key.fromEvdev(key);
            const super = self.keyboard.superActive();
            const bindings = self.config.key_bindings[0..self.config.key_binding_count];
            const fallbacks = self.binding_fallbacks[0..self.config.key_binding_count];
            // #483 6단계 — Shift 를 누른 채면 level-0 keysym 도 넘긴다 (`shift+alt+0` 이 US 에서 `parenright` 로 와도 맞게).
            const unshifted: u32 = if (shift) (self.keyboard.keysymAtEvdev(@intCast(key)) orelse 0) else 0;
            if (classifyInput(bindings, fallbacks, sym, unshifted, code, ctrl, shift, alt, super)) |classified| {
                // #333 — paste 는 우클릭 / command menu 와 공통 semantic helper(requestPaste)
                // 로 정책을 정확히 한 번 적용한다. generic resolve/switch 보다 먼저 분기해
                // 이중 commit 을 막는다.
                if (classified.input == .paste) {
                    // #831 — `paste_selection` (`shift+insert`) 은 가운데 클릭과 같은 PRIMARY.
                    switch (classified.paste_source) {
                        .clipboard => self.requestPaste(),
                        .selection => self.requestPasteFrom(&self.primary),
                    }
                    return;
                }
                const searching = self.searchFocused();
                const disp = input_policy.resolve(classified.input, .{
                    // #646 — 조합 중 글자가 검색 입력칸으로 갈 때는 *터미널* preedit 이
                    // 아니다. sink 가 다르므로 `search_active` 쪽으로 센다.
                    .terminal_preedit_active = self.preedit_text.items.len > 0 and !searching,
                    .search_active = searching,
                });
                switch (disp.pending) {
                    .leave => {},
                    // SPEC §4.1 — preedit 을 현재 값으로 확정(단축키 진입).
                    .commit => self.commitPendingInput(),
                    // #282 A5 §5.1 — Ctrl+C: 터미널 preedit 자모 폐기(SIGINT line abort,
                    // fcitx5 IME state 도 다음 typing 에서 reset).
                    .discard => {
                        self.pending_preedit.clearRetainingCapacity();
                        self.pending_commit.clearRetainingCapacity();
                        self.preedit_text.clearRetainingCapacity();
                        self.renderer.preedit_text = "";
                        self.gate.request();
                    },
                }
                switch (disp.target) {
                    .run_action => {
                        // `.paste` 는 위에서 돌아갔고 `.interrupt` 의 target 은 `.pty`
                        // 이므로 여기 오는 것은 `.shortcut` 뿐이다.
                        // #692 — 실행은 공통 처리부 (`app_actions.run`). pending (preedit) 은 위
                        // `disp.pending` 이 이미 처리했다.
                        var h = self.actionHost() orelse return;
                        _ = app_actions.run(&h, classified);
                        return;
                    },
                    // interrupt \x03 는 아래 escape / utf8 로. paste 는 위에서 처리.
                    .pty => {},
                    // #646 — 검색 중 Ctrl+C 는 삼킨다. 검색어를 치다가 셸이 SIGINT 를 받으면
                    // 안 되고, 벗어나는 키는 Esc 다. (`.search_field` 는 `.paste` · `.text` ·
                    // `.edit_key` 의 target 인데 셋 다 이 분기 앞에서 처리된다.)
                    .search_field, .drop => return,
                }
            }
        }

        // #646 — 검색바가 포커스를 가지면 키는 입력칸이 먹는다. **여기서 하는 것은 분류뿐**
        // 이고, 어디로 갈지는 `input_policy.resolve` 가, 무엇을 할지는 `search_input` 이
        // 정한다 — 세 host 가 각자 판정하다 어긋난 것이 #282 의 결함이었다.
        //
        // 자리가 여기인 이유가 둘이다. 위의 `[keys]` 조회보다 **뒤**라 검색 중에도 단축키가
        // 그대로 돈다 (검색바 포커스 중 pane 이동). 아래 compose · PTY 경로보다 **앞**이라
        // 편집키가 셸로 새지 않는다.
        if (self.searchFocused()) {
            if (sym_opt) |sym| {
                if (searchKeyFromSym(sym, shift)) |k| {
                    if (input_policy.resolve(.edit_key, .{ .search_active = true }).target == .search_field) {
                        self.searchApplyKey(k);
                        return;
                    }
                } else if (ctrl and !alt) {
                    // Ctrl 조합은 한 줄 입력칸이 쓰지 않는다. Ctrl+C 는 `interrupt`, 나머지는
                    // `nav_key` 인데 검색 중에는 **둘 다 `drop`** 이라 결과가 같다.
                    if (input_policy.resolve(.interrupt, .{ .search_active = true }).target == .drop) return;
                } else if (searchNavSym(sym)) {
                    if (input_policy.resolve(.nav_key, .{ .search_active = true }).target == .drop) return;
                }
            }
            // 그 밖의 키는 글자다 — 아래 compose · utf8 경로가 만든 텍스트를 그 자리에서
            // 입력칸으로 보낸다 (dead key 조합이 검색어에서도 그대로 된다).
        }

        // ── 기존 PTY 경로 (정책 target=pty 또는 미분류 키) ──────────────
        if (sym_opt) |sym| {
            // Ctrl + 터미널 preedit(Ctrl+C 아님) → 자모를 PTY 로 commit 후 진행
            // (terminal readline 이 자모 먼저 받고 Ctrl byte 처리). Ctrl+C 는 위
            // interrupt 경로가 discard 로 처리하므로 여기 도달 안 함.
            if (ctrl and self.preedit_text.items.len > 0) self.commitPendingInput();
            // SPEC §2.5 — Shift+PgUp / Shift+PgDn scrollback (정책 아님 — 별도).
            if (shift and !ctrl and !alt and (sym == xkb_key_page_up or sym == xkb_key_page_down)) {
                self.commitPendingInput();
                if (self.session) |*session| {
                    // #483 4b — 한 페이지 = 활성 pane 의 행 수 (pane 마다 다르다). pane 하나일 때 창
                    // 높이에서 계산한 이전 값과 같다.
                    const visible_rows: u16 = @max(1, (session.activeTab() orelse return).terminal.rows);
                    const dir: app_event.PageDirection = if (sym == xkb_key_page_up) .up else .down;
                    const did = session.scrollActive(.{ .page = dir }, visible_rows);
                    if (did) self.requestRedraw();
                }
                return;
            }
        }

        // #494 — dead key 조합 (Compose). `^` (`dead_circumflex`) 는 아래 `utf8()` 이 빈 문자열이라
        // 지금까지는 아무것도 보내지 않고 끝났다 — 그래서 AZERTY 에서 `^` 를 칠 수 없었고, 독일어 ·
        // 스페인어 자판은 backtick 을 아예 낼 수 없었다. 여기서 keysym 을 Compose 상태 기계에 먹여
        // `^`+`e` → `ê`, `^`+space → `^`, `^`+`^` → `^` 를 만든다.
        //
        // **단축키 · 다이얼로그 · 메뉴 · 검색바 편집키 · scrollback 은 위에서 이미 돌아갔다.** nav 키
        // (화살표 · Home · End 등) 와 Enter 는 여기를 지나 compose 를 거친 뒤 아래 `sendEncodedKey` 로
        // 간다 — 조합 중이 아니면 `NOTHING` 이라 그대로 나가고, `^` 다음이면 `CANCELLED` 라 함께
        // 버려진다 (#626). 남은 둘은 여기서 가른다:
        //   - **IME 가 preedit 을 들고 있으면 IME 가 주인이다.** compose 를 건너뛴다 (위 defer 가
        //     상태를 비운다). IME 가 키를 가로채는 세션에서는 이 함수까지 키가 오지 않으므로 둘이
        //     동시에 조합할 일은 원래 없고, 이 조건은 preedit 이 있는 채로 키가 온 경계를 막는다.
        //   - **Ctrl / Alt 가 눌린 키는 compose 를 거치지 않는다.** `^` 다음 `Ctrl+C` 를 feed 하면
        //     `c` 가 시퀀스를 깨며 (`CANCELLED`) `\x03` 까지 삼킨다. GTK 도 modifier 가 붙은 키는
        //     compose 에 넣지 않는다. AltGr 은 `Mod5` 라 여기에 걸리지 않는다 — AltGr 로 내는 dead
        //     key (fr 의 `dead_grave` 등) 도 조합된다.
        var buf: [64]u8 = undefined;
        if (sym_opt) |sym| {
            if (self.preedit_text.items.len == 0 and !ctrl and !alt) {
                fed_compose = true;
                switch (self.keyboard.composeFeed(sym, &buf)) {
                    // 시퀀스와 무관한 키 (또는 modifier 키) — 기존 utf8 경로. 표시는 건드리지
                    // 않는다: modifier 키는 상태를 안 바꾸므로 `^` 가 그대로 기다리고 있다.
                    .passthrough => {},
                    // #530 — 조합 중: `^` 를 화면에 보여 준다 (GTK · macOS 와 같다).
                    .composing => {
                        self.appendComposePreview(sym);
                        return;
                    },
                    .cancelled => {
                        self.dropComposePreview();
                        return;
                    },
                    // #533 — 조합 결과만 인코더를 거치지 않는다. 이 경로는 위에서
                    // `!ctrl and !alt` 일 때만 들어오므로 실어 보낼 modifier 가 없고,
                    // 결과는 조합이 만든 글자 그대로다 (#494 에서 검증된 동작).
                    .composed => |text| {
                        self.dropComposePreview();
                        // #646 — 검색 중이면 조합 결과도 입력칸으로. dead key 가 검색어에서
                        // 그대로 동작한다 (`^` + `e` → `ê`).
                        if (self.searchFocused()) self.searchInsertText(text) else self.queueInput(text);
                        return;
                    },
                }
            }
        }
        // #533 — 여기서 PTY 로 나가는 바이트가 정해진다. 예전엔 `utf8()` 결과를 그대로
        // 보냈고 (그래서 Alt 가 사라졌다) 그 위에 `terminalSequenceForKeysym` 이 특수키를
        // 따로 적고 있었다. 이제 둘 다 인코더 한 곳으로 모은다 — modifier 가 실린다.
        const utf8_out = self.keyboard.utf8(xkb_key, &buf);
        // #646 — 검색 중에는 **글자만** 입력칸으로 보낸다. 제어문자 · 특수키는 위 분기에서
        // 이미 걸렀고, 여기 남은 제어문자는 입력칸이 쓸 것이 없으므로 삼킨다.
        if (self.searchFocused()) {
            if (utf8_out.len > 0 and utf8_out[0] >= 0x20 and utf8_out[0] != 0x7f) {
                self.searchInsertText(utf8_out);
            }
            return;
        }
        self.sendEncodedKey(key, xkb_key, utf8_out, action);
    }

    /// #533 — 키 하나를 `key_encode` 로 인코딩해 PTY 로 보낸다.
    ///
    /// `key` 는 wl_keyboard 가 준 raw evdev keycode, `xkb_key` 는 거기에 8 을 더한 xkb 값이다
    /// (둘 다 필요하다 — 물리 위치는 evdev 로, xkb 조회는 xkb 값으로 한다).
    fn sendEncodedKey(self: *Client, key: u32, xkb_key: u32, utf8_in: []const u8, action: key_encode.Action) void {
        const consumed = self.keyboard.consumedMods(xkb_key);

        // #533 — **제어문자는 Ctrl 을 뺀 글자로 바꿔서 넘긴다.** xkb 의 `utf8()` 은 Ctrl
        // 을 적용해 `Ctrl+A` 에 `"\x01"` 을 주는데, 그것을 그대로 넘기면 인코더가
        // "글자에 ctrl 이 붙었다" 로 보고 CSI u 로 감싸고 (`\x1b[3;5u`), 비워서 넘기면
        // **물리 키의 US 글자**로 제어문자를 만든다 — AZERTY 의 `A`(물리 `Q` 자리) 가
        // `\x11` XOFF 가 되어 화면이 멈추고, Dvorak 의 `Ctrl+C` 는 SIGINT 를 잃는다.
        //
        // keysym 은 배열을 반영하면서 Ctrl 은 적용하지 않으므로 (AZERTY 의 A 키 →
        // keysym `a`) 그 글자를 쓴다. ghostty macOS 의
        // `characters(byApplyingModifiers: mods − control)` 와 같은 뜻이다.
        var ctrl_free_buf: [8]u8 = undefined;
        var utf8 = utf8_in;
        if (utf8.len == 1 and (utf8[0] < 0x20 or utf8[0] == 0x7f)) {
            utf8 = "";
            if (self.keyboard.oneSym(xkb_key)) |sym| {
                if (self.keyboard.keysymToUtf32(sym)) |cp| {
                    const n = std.unicode.utf8Encode(cp, &ctrl_free_buf) catch 0;
                    if (n > 0) utf8 = ctrl_free_buf[0..n];
                }
            }
        }

        // #533 — 수식키를 다 뺀 글자. kitty keyboard protocol 이 항목의 `code` 로 쓰며,
        // **0 이면 그 프로토콜에서 Ctrl · Alt 조합이 통째로 사라진다** (항목이 안 생기고
        // utf8 도 없어 바이트 0 개). press 에도 필요한 값이라 release 보고와 함께 미룰 수
        // 없다. `keysymAtEvdev` 가 level 0 (수식키 없음) 을 준다.
        const unshifted: u21 = blk: {
            const sym = self.keyboard.keysymAtEvdev(@intCast(key)) orelse break :blk 0;
            break :blk self.keyboard.keysymToUtf32(sym) orelse 0;
        };
        // #533 후속 — **비라틴 배열에서 Alt 조합에 붙일 ASCII.** 러시아어 · 그리스어 배열은 글자 키가
        // Cyrillic 을 내므로 (`Alt+ф`) 인코더가 `ESC` 를 붙일 1 바이트를 못 찾아 그 글자가 그냥 나간다 —
        // `Alt+n` (zellij · tmux) 이 안 닿는다. 물리 키의 US 글자로 되짚는다. **AltGr 로 만든 글자는
        // 건드리지 않는다** (`consumed.alt` — 프랑스 자판의 `AltGr+2` → `~`).
        const alt_down = self.keyboard.altActive();
        var us_buf: [1]u8 = undefined;
        if (alt_down and !consumed.alt and (utf8.len != 1 or utf8[0] > 0x7f)) {
            if (key_encode.usAscii(physical_key.fromEvdev(key))) |c| {
                us_buf[0] = if (self.keyboard.shiftActive() and c >= 'a' and c <= 'z') c - 32 else c;
                utf8 = us_buf[0..1];
            }
        }
        var out_buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&out_buf);
        const outcome = key_encode.encode(&writer, .{
            .code = physical_key.fromEvdev(key),
            .mods = .{
                .shift = self.keyboard.shiftActive(),
                .ctrl = self.keyboard.ctrlActive(),
                .alt = self.keyboard.altActive(),
                .super = self.keyboard.superActive(),
            },
            // #533 정책 ③ — AltGr 처럼 이미 문자를 낸 조합에 ESC 가 붙지 않게 한다.
            .consumed_mods = .{
                .shift = consumed.shift,
                .ctrl = consumed.ctrl,
                .alt = consumed.alt,
                .super = consumed.super,
            },
            .utf8 = utf8,
            .unshifted_codepoint = unshifted,
            .action = action,
        }, self.keyEncodeOptions()) catch return;
        const bytes = writer.buffered();
        // #648 — macOS · Windows 와 같은 판정 함수를 쓴다. 이 host 에는 안전망이 없어
        // `.consume` 과 `.fallback` 이 같은 동작이지만, 셋이 같은 자리를 보게 둔다.
        switch (key_encode.hostAction(outcome, bytes)) {
            .write => self.queueInput(bytes),
            .consume, .fallback => {},
        }
    }

    /// #533 — 인코딩 옵션. 여덟 개 중 일곱 개는 터미널 상태가 정하고
    /// (`alt_esc_prefix` 같은 DEC mode · kitty flags), 나머지 하나 `macos_option_as_alt`
    /// 는 macOS 전용이라 이 host 에서는 기본값 그대로다.
    fn keyEncodeOptions(self: *Client) key_encode.Options {
        const session = if (self.session) |*s| s else return .{};
        const tab = session.activeTab() orelse return .{};
        return key_encode.Options.fromTerminal(&tab.terminal);
    }

    fn executeCommandMenu(self: *Client, command: command_menu.Command) void {
        self.closeCommandMenu();
        // #692 — 실행은 공통 처리부. 조합 정리는 각 액션이 `leaveShell` 훅으로 한다.
        var h = self.actionHost() orelse return;
        app_actions.runMenuCommand(&h, command);
        self.gate.request();
    }

    /// #329 — 현재 viewport / scroll 기준의 menu View (renderer 와 같은 계산).
    fn commandMenuView(self: *const Client) command_menu.View {
        const scale = self.renderer.scale;
        return command_menu.view(
            @as(f32, @floatFromInt(self.window_width)) / scale,
            @as(f32, @floatFromInt(self.window_height)) / scale,
            @floatFromInt(ui_metrics.TAB_BAR_HEIGHT_PT),
            self.command_menu_first,
        );
    }

    /// #329 — 메뉴 닫기 공통 지점. focus / scroll / wheel 누적까지 초기화해
    /// 다음 열기가 항상 처음 상태에서 시작한다.
    fn closeCommandMenu(self: *Client) void {
        self.command_menu_open = false;
        self.command_menu_hover = null;
        self.command_menu_focus = null;
        self.command_menu_first = 0;
        self.command_menu_axis_remainder = 0;
        self.gate.request();
    }

    fn commandMenuHit(self: *const Client, x: i32, y: i32) ?command_menu.Command {
        if (!self.command_menu_open or x < 0 or y < 0) return null;
        // #329 — software renderer 의 draw 와 같은 `@round` px 경계로 판정.
        // pt 공간 비교는 1.7x 같은 fractional scale 에서 draw 의 round 와
        // 어긋나 경계에 ~1px dead band 가 생겼다 (pointer 는 정수 px).
        const scale = self.renderer.scale;
        const v = self.commandMenuView();
        const mx: i32 = @round(v.rect.x * scale);
        const my: i32 = @round(v.rect.y * scale);
        const mw: i32 = @round(v.rect.w * scale);
        const mh: i32 = @round(v.rect.h * scale);
        if (x < mx or x >= mx + mw or y < my or y >= my + mh) return null;
        for (v.first..v.first + v.count) |i| {
            const command = command_menu.entries[i] orelse continue;
            const r = command_menu.entryRect(v, i).?;
            const ix: i32 = @round(r.x * scale);
            const iy: i32 = @round(r.y * scale);
            const iw: i32 = @round(r.w * scale);
            const ih: i32 = @round(r.h * scale);
            if (x >= ix and x < ix + iw and y >= iy and y < iy + ih) return command;
        }
        return null;
    }

    /// #329 — 메뉴가 열린 동안의 키 입력 (Ctrl/Alt 조합은 호출 전에
    /// processKeyEvent 가 메뉴를 닫고 기존 단축키 경로로 보냄 — 여기 오는
    /// 키는 modifier 없는 navigation/문자뿐). 메뉴 계층이 소비한다 (native
    /// menu 동등) — PTY 로 보내지 않는다.
    fn handleCommandMenuKey(self: *Client, key: u32) void {
        const xkb_key = key + wayland_xkb_keycode_offset;
        const sym = self.keyboard.oneSym(xkb_key) orelse return;
        const shift = self.keyboard.shiftActive();
        const menu_key: command_menu.MenuKey = switch (sym) {
            0xff1b => .escape, // XKB_KEY_Escape
            0xff52 => .up, // XKB_KEY_Up
            0xff54 => .down, // XKB_KEY_Down
            0xff50 => .home, // XKB_KEY_Home
            0xff57 => .end, // XKB_KEY_End
            0xff09 => if (shift) command_menu.MenuKey.shift_tab else .tab, // XKB_KEY_Tab
            0xfe20 => .shift_tab, // XKB_KEY_ISO_Left_Tab (Shift+Tab)
            0xff0d, 0xff8d => .enter, // Return / KP_Enter
            ' ' => .space,
            else => .other,
        };
        switch (command_menu.onKey(menu_key, &self.command_menu_focus)) {
            .consumed => {
                // #334 — 키보드를 쓰는 순간 pointer hover 강조를 지운다.
                // 마우스가 항목 위에 머물러 있으면 hover 가 focus 를 덮어
                // 키보드 이동이 화면에 안 보였다 (사용자 시연 발견). 마우스를
                // 다시 움직이면 hover 가 재적용되며 focus 도 동기화된다.
                self.command_menu_hover = null;
                if (self.command_menu_focus) |focused| {
                    const scale = self.renderer.scale;
                    self.command_menu_first = command_menu.ensureVisible(
                        @as(f32, @floatFromInt(self.window_width)) / scale,
                        @as(f32, @floatFromInt(self.window_height)) / scale,
                        @floatFromInt(ui_metrics.TAB_BAR_HEIGHT_PT),
                        self.command_menu_first,
                        focused,
                    );
                }
                self.gate.request();
            },
            .close => self.closeCommandMenu(),
            .activate => |command| {
                // outside click 실행과 동일 — pending 입력 commit 후 실행.
                self.commitPendingInput();
                self.executeCommandMenu(command);
            },
        }
    }

    fn handleKeyboardModifiers(self: *Client, payload: []const u8) void {
        if (payload.len < 20) return;
        const group = readU32(payload[16..20]);
        // #496 1-a — **layout group 전환이 여기로 온다** (`keymap` event 가 아니다).
        // 라틴 fallback 판정이 활성 group 종속이므로 바뀔 때마다 다시 푼다. 이것이
        // 없으면 `us,ru` 사용자가 ru group 으로 전환했을 때 fallback 이 생기지 않아
        // 글자 단축키가 죽는다 — 비라틴 사용자의 가장 흔한 설정이다.
        const group_changed = group != self.keyboard.active_group;
        self.keyboard.updateMask(
            readU32(payload[4..8]),
            readU32(payload[8..12]),
            readU32(payload[12..16]),
            group,
        );
        if (group_changed) {
            self.resolveBindingFallbacks();
            self.refreshKdeKeymapHotkey();
            self.writeCosmicPositionHotkey();
        }
        self.promptModifiersChanged();

        // #647 — `Ctrl` 을 누르거나 뗀 그 순간 링크 판정을 다시 한다. 마우스가 가만히
        // 있으면 motion 이 오지 않아서, 이것이 없으면 포인터를 흔들어야 밑줄 · 손 커서가
        // 따라온다. 앱이 마우스를 잡은 동안에만 실제로 달라진다 — 평소에는 `active` 가
        // 수식키와 무관해 `needsUpdate` 가 걸러 낸다.
        self.updateLinkHover();
        self.updateCursorShape() catch {};
    }

    fn handleKeyboardRepeatInfo(self: *Client, payload: []const u8) void {
        if (payload.len < 8) return;
        const rate = readI32(payload[0..4]);
        const delay = readI32(payload[4..8]);
        self.key_repeat_rate_hz = rate;
        self.key_repeat_delay_ms = delay;
        log.appendLineVerbose("wayland", "keyboard repeat rate={} delay={}", .{ rate, delay });
    }

    fn handlePointerEvent(self: *Client, opcode: u16, payload: []const u8) !void {
        switch (opcode) {
            0 => self.handlePointerEnter(payload),
            1 => self.handlePointerLeave(payload),
            2 => self.handlePointerMotion(payload),
            3 => self.handlePointerButton(payload),
            4 => self.handlePointerAxis(payload),
            else => {},
        }
    }

    /// wl_pointer.enter(serial, surface, surface_x_fixed, surface_y_fixed).
    /// 좌표 = *surface-local logical pixel* (fixed 24.8). 우리 paint area / cell
    /// metric 은 physical 이라 fixed → logical → physical 변환.
    fn handlePointerEnter(self: *Client, payload: []const u8) void {
        if (payload.len < 16) return;
        const serial = readU32(payload[0..4]);
        self.last_serial = serial;
        // #193 — set_shape 의 serial 은 pointer enter event serial 이어야 함.
        self.last_pointer_enter_serial = serial;
        // #203 Phase C — pointer focus surface 추적. dialog active 시 modal
        // click filter (main surface click 은 dismiss 안 함) 에 사용.
        self.last_pointer_enter_surface_id = readU32(payload[4..8]);
        const sx = readI32(payload[8..12]);
        const sy = readI32(payload[12..16]);
        self.pointer_x_px = self.fixedLogicalToPhysicalPx(sx);
        self.pointer_y_px = self.fixedLogicalToPhysicalPx(sy);
        self.pointer_inside = true;
        // #193 — enter 시 우리 surface 가 받는 첫 serial. 이 시점에 cursor 첫
        // 송신해야 compositor 의 default cursor 가 우리 의도 (cell I-beam 또는
        // arrow) 로 즉시 전환. enter 후 cached shape 가 stale 할 수 있어 강제
        // reset.
        self.last_cursor_shape = 0;
        // #647 — **들어온 그 자리로 링크 판정을 한다.** `wl_pointer.enter` 는 좌표를 함께 싣고
        // 오므로, 들어온 뒤 포인터가 멈춰 있으면 `motion` 이 아예 오지 않는다. 그러면 링크 위에
        // 들어와도 밑줄 · 손 커서가 없다가 1 px 움직여야 나타난다 (2026-09-15 Linux 실기).
        // 드롭다운이라 *포인터를 안 움직이고 핫키로 창을 여는* 것이 흔한 사용이라 실제로 닿는다.
        // `handleKeyboardModifiers` · macOS `refreshLinkHoverMac` 과 같은 자리다 — 이벤트가 없는
        // 순간에 마지막 포인터 위치로 다시 판정한다. `updateCursorShape` 가 이 판정을 읽으므로
        // **앞에** 둔다.
        self.updateLinkHover();
        self.updateCursorShape() catch {};
    }

    /// wl_pointer.leave(serial, surface) — drag 중이면 selection 은 유지.
    /// SPEC.md §3 / macOS `tildazMouseUp` 패턴 — drag 종료는 button release 에서만.
    fn handlePointerLeave(self: *Client, payload: []const u8) void {
        // #203 Phase C — leave 한 surface 가 현재 추적 중인 pointer focus 와
        // 같으면 0 으로 reset. 다른 surface (이미 다른 곳으로 enter 했음) 의
        // 늦은 leave 면 무시.
        if (payload.len >= 8) {
            const left_surface = readU32(payload[4..8]);
            if (left_surface == self.last_pointer_enter_surface_id) {
                self.last_pointer_enter_surface_id = 0;
            }
        }
        self.pointer_inside = false;
        self.pointer_x_px = -1;
        self.pointer_y_px = -1;
        // #268 2b — 창 밖으로 나가면 hover 해제 (안 하면 강조 박스가 남음).
        if (self.tab_hover != .none) {
            self.tab_hover = .none;
            self.gate.request();
        }
        // #334 재감사 — 메뉴 항목 hover 도 창 이탈 시 해제 (keyboard focus
        // 는 유지 — 표준 메뉴의 마지막 selection 기억과 동일).
        if (self.command_menu_hover != null) {
            self.command_menu_hover = null;
            self.gate.request();
        }
        // #646 — 포인터가 창을 떠나면 "바에서 시작한 누름" 도 푼다. Wayland 는 leave 뒤의
        // 뗌이 우리에게 오지 않을 수 있어, 안 풀면 터미널 마우스가 영영 죽는다.
        self.search_press = false;
        // #646 — 검색바 컨트롤 hover 도 같은 이유로 푼다.
        if (self.search_hover != null) {
            self.search_hover = null;
            self.gate.request();
        }
        // #647 — 링크 hover 도 같은 이유로 푼다. 안 풀면 **창을 떠난 뒤에도 밑줄이 남는다**
        // (2026-09-15 Linux 실기 — 216 px 이 그대로 있었다). 창 안에서 링크 밖 칸으로 옮기는
        // 것은 `motion` 이 와서 이미 풀리고, 빠지는 것은 이 경로뿐이다.
        // macOS `tildazMouseExited` 가 `g_link_hover.clear` 를 부르는 것과 같다.
        if (self.link_hover.clear(self.allocator)) self.gate.request();
    }

    /// wl_pointer.motion(time, surface_x_fixed, surface_y_fixed). 좌표 = logical.
    fn handlePointerMotion(self: *Client, payload: []const u8) void {
        if (payload.len < 12) return;
        // payload[0..4]=time.
        const sx = readI32(payload[4..8]);
        const sy = readI32(payload[8..12]);
        self.pointer_x_px = self.fixedLogicalToPhysicalPx(sx);
        self.pointer_y_px = self.fixedLogicalToPhysicalPx(sy);
        // #193 — region 변경 시만 set_shape (캐시 hit 시 no-op).
        self.updateCursorShape() catch {};

        // Dialog 본문 scrollbar drag는 modal 입력이므로 terminal selection/tab
        // drag보다 먼저 처리한다. 다른 dialog motion도 뒤 terminal로 통과시키지 않는다.
        if (self.dialog.active()) {
            if (self.dialog.scrollbar_drag_grab != null) self.scrollDialogToPointer();
            return;
        }
        // #646 — 누름이 검색바에서 시작했으면 이어지는 이동은 터미널이 보면 안 된다.
        if (self.search_press) return;
        // 검색바 컨트롤 hover. 바 위에 있으면 아래 탭바 · 터미널 판정을 건너뛴다 (바가 위다).
        {
            const v = self.searchBarViewNow();
            const sc = self.renderer.scale;
            const hx = @as(f32, @floatFromInt(self.pointer_x_px)) / sc;
            const hy = @as(f32, @floatFromInt(self.pointer_y_px)) / sc;
            const new_hover: ?search_bar.Control = if (v) |vv| search_bar.hit(vv, hx, hy) else null;
            if (new_hover != self.search_hover) {
                self.search_hover = new_hover;
                self.gate.request();
            }
            if (v) |vv| if (search_bar.contains(vv, hx, hy)) return;
        }

        // #268 2b — 탭바 컨트롤 버튼 hover 갱신 (변경 시에만 재렌더).
        self.updateTabHover();

        // L12-γ-3 — tab drag 활성이면 selection / scrollbar 우선이 아니라
        // drag move 만 처리. mouse 가 cell 영역으로 벗어나도 drag 자체는
        // tab area 의 가장자리 auto-scroll + drop_idx 업데이트.
        if (self.tab_drag.active) {
            self.handleTabDragMotion();
            return;
        }
        // #483 4c — 분할선 드래그 중: 좌표만 기억하고 고스트를 다시 그린다. 트리는 놓을 때.
        if (self.sep_drag) |*d| {
            d.px = if (d.axis == .side_by_side) self.pointer_x_px else self.pointer_y_px;
            self.gate.request();
            return;
        }

        const tab = self.activeTabOrNull() orelse return;
        // 스크롤바 drag 중 — selection 검사보다 먼저. drag 가 cell 영역 밖으로
        // 나가도 follow (Windows `app_controller.scrollToY` 와 동등).
        if (tab.interaction.scrollbar.active) {
            self.scrollToY(self.pointer_y_px);
            return;
        }
        if (!tab.interaction.selection.active) {
            // #502 — 우리 pointer mode 가 아무것도 아니면 앱의 드래그 / hover 다.
            // 버튼 없는 hover 는 `?1003` (any) 만 받고, 탭바 위 hover 는 viewport
            // 밖이라 인코더가 걸러 낸다.
            // **오른쪽은 motion 도 안 보낸다** — 우클릭은 paste 로 남기므로 press ·
            // release 를 안 보내는데 motion 만 보내면 앱의 드래그 상태가 갇힌다
            // (`mouse_report.motionReportable` — 2026-08-24 Linux 실기 발견).
            if (self.pointerHeldButton()) |held| {
                if (mouse_report.motionReportable(held)) {
                    _ = self.routeMouseLinux(.motion, held, true);
                }
            } else {
                _ = self.routeMouseLinux(.motion, null, false);
            }
            // #647 — 링크 판정. 셀이 바뀌지 않았으면 `needsUpdate` 가 걸러서 스냅숏
            // 갱신까지 건너뛴다 (motion 은 픽셀마다 온다).
            self.updateLinkHover();
            return;
        }
        // #245 — 경계 밖이어도 null 대신 clamp 된 cell 로 선택 연장 + 위/아래 경계면
        // auto-scroll 방향 arm. pixelToCell(클릭용, 범위 밖 null)과 분리.
        const sc = self.selectionCellAndDir(tab);
        tab.interaction.selection.update(tab.terminal.screens.active, sc.cell, self.pointerPx());
        const prev_dir = self.sel_autoscroll_dir;
        self.sel_autoscroll_dir = sc.dir;
        // 0→nonzero 전환이면 즉시 첫 tick (다음 run loop iteration 에서 스크롤 시작).
        if (sc.dir != 0 and prev_dir == 0) self.sel_autoscroll_next_ms = 0;
        self.requestRedraw();
    }

    /// wl_pointer.button(serial, time, button, state).
    fn handlePointerButton(self: *Client, payload: []const u8) void {
        if (payload.len < 16) return;
        self.last_serial = readU32(payload[0..4]);
        const time_ms = readU32(payload[4..8]);
        const button = readU32(payload[8..12]);
        const state = readU32(payload[12..16]);

        // #502 — 눌린 버튼 추적. Wayland motion 은 버튼 상태를 싣지 않아 여기서
        // 기억해야 드래그를 보고할 수 있다. 물리 상태라 dialog 분기보다 먼저 둔다.
        {
            const down = state == wl_pointer_button_state_pressed;
            switch (button) {
                wl_pointer_button_left => self.pointer_left_down = down,
                wl_pointer_button_middle => self.pointer_middle_down = down,
                wl_pointer_button_right => self.pointer_right_down = down,
                else => {},
            }
        }

        // #203 Phase C — dialog 활성 시 모든 클릭 무시 (modal). 단 *dialog
        // surface 위 + OK / Cancel 버튼 좌표 안* 의 누름만 dismiss 트리거이고,
        // About overflow scrollbar는 왼쪽 누름/drag만 자체 처리한다.
        //   - 본문 (텍스트 / 여백) 누름 → 무시 + dismiss X (포커스 회복만)
        //   - terminal 영역 누름 → 무시 + dismiss X
        //   - OK 버튼 → dismiss + result=true (confirm 시)
        //   - Cancel 버튼 → dismiss + result=false (confirm 시)
        //   - Enter / Esc → handleDialogKey 가 처리
        // 다른 단축키 (tab bar / scrollbar / selection / paste) 보다 우선.
        if (self.dialog.active()) {
            // #210 진단 — dialog 활성 시 pointer button 도착 여부 + enter_surface
            // 매칭 + hit-test 결과 추적. 사용자 시연에서 *Esc/Enter 동작 / 마우스
            // click 안 동작* 보고. enter event 가 dialog 로 안 오면 가드 reject —
            // 그 여부 확인.
            log.appendLineVerbose("dialog", "pointer button kind={s} state={d} button=0x{x} last_enter={} dialog_surface={} pointer_xy=({},{})", .{
                @tagName(self.dialog.kind),
                state,
                button,
                self.last_pointer_enter_surface_id,
                self.dialog.surface_id,
                self.pointer_x_px,
                self.pointer_y_px,
            });
            if (button == wl_pointer_button_left and state == wl_pointer_button_state_released) {
                self.dialog.scrollbar_drag_grab = null;
                return;
            }
            if (state == wl_pointer_button_state_pressed and
                self.last_pointer_enter_surface_id == self.dialog.surface_id)
            {
                if (button == wl_pointer_button_left and
                    self.hitDialogRect(self.renderer.last_dialog_scrollbar_hit_rect) and
                    self.beginDialogScrollbarDrag())
                {
                    return;
                } else if (self.hitDialogRect(self.renderer.last_dialog_ok_rect)) {
                    log.appendLineVerbose("dialog", "OK hit — dismiss request", .{});
                    if (self.dialog.kind == .prompt) {
                        self.acceptPrompt();
                        return;
                    }
                    if (self.dialog.kind == .confirm) self.pending_confirm_result = true;
                    self.requestDismissDialog();
                } else if (self.hitDialogRect(self.renderer.last_dialog_cancel_rect)) {
                    // #655 — 안내 모드면 이 자리가 취소가 아니라 **행동**이고, 창을
                    // **닫지 않는다**. 사용자는 목록을 보면서 파일을 고친다.
                    if (self.notice_inline_action) |inline_action| {
                        log.appendLineVerbose("dialog", "notice action hit — keeping the dialog open", .{});
                        inline_action();
                        return;
                    }
                    log.appendLineVerbose("dialog", "Cancel hit — dismiss request", .{});
                    if (self.dialog.kind == .confirm) self.pending_confirm_result = false;
                    if (self.dialog.kind == .prompt) self.pending_prompt_result = false;
                    self.requestDismissDialog();
                } else {
                    log.appendLineVerbose("dialog", "button in dialog area but no OK/Cancel rect hit (ok={any} cancel={any})", .{ self.renderer.last_dialog_ok_rect, self.renderer.last_dialog_cancel_rect });
                }
            } else if (state == wl_pointer_button_state_pressed) {
                log.appendLineVerbose("dialog", "button rejected — enter_surface mismatch (need {} got {})", .{ self.dialog.surface_id, self.last_pointer_enter_surface_id });
            }
            return;
        }

        if (button == wl_pointer_button_right) {
            // #329 — 열린 menu 는 모든 pointer button 보다 우선. 우클릭은
            // 메뉴만 닫고 paste 하지 않는다 (SPEC §5.3 — menu 밖 click 은 닫고
            // 해당 click 은 terminal 에 전달하지 않음).
            if (self.command_menu_open) {
                if (state == wl_pointer_button_state_pressed) self.closeCommandMenu();
                return;
            }
            // #483 4b — 비활성 pane 우클릭은 포커스만 옮기고 붙여넣지 않는다 (확정 설계 축 3).
            if (state == wl_pointer_button_state_pressed and self.focusPaneUnderPointer()) return;
            // 우클릭 — pressed edge 에서 paste (cmd.exe console 표준 + Windows /
            // macOS 와 같은 정책. SPEC.md §3). #333 — preedit 정책은 requestPaste.
            if (state == wl_pointer_button_state_pressed) {
                // #656 — `copy_on_select` 가 꺼져 있고 선택이 있으면 붙여넣지 않고 복사한다
                // (Windows Terminal 과 같다).
                if (self.session != null) {
                    var host = self.buildTabActionsHost();
                    if (tab_actions.rightClickCopiesSelection(&host, self.allocator, self.config.copy_on_select)) return;
                }
                self.requestPaste();
            }
            return;
        }
        // #502 · #657 — 가운데 버튼은 앱이 마우스를 켰으면 앱에 간다 (reporting). 앱이 안 가져가면
        // (reporting 꺼짐 · Shift 우회) 누르는 순간 PRIMARY 를 붙인다 — xterm 관례. 우클릭처럼 열린
        // 메뉴는 닫기만 하고, 비활성 pane 은 포커스만 옮긴다.
        if (button == wl_pointer_button_middle) {
            const down = state == wl_pointer_button_state_pressed;
            if (self.command_menu_open) {
                if (down) self.closeCommandMenu();
                return;
            }
            if (!self.routeMouseLinux(if (down) .press else .release, .middle, down)) return;
            if (!down) return;
            if (self.focusPaneUnderPointer()) return;
            self.requestPasteFrom(&self.primary);
            return;
        }
        if (button != wl_pointer_button_left) return;

        // #483 4b — 누름이 다른 pane 으로 포커스를 옮기면 아래에서 다시 잡는다.
        var tab = self.activeTabOrNull() orelse return;
        switch (state) {
            wl_pointer_button_state_pressed => {
                if (self.command_menu_open) {
                    // #334 — 스크롤 표시 행 클릭 = 한 entry 스크롤, 메뉴 유지.
                    {
                        const menu_view = self.commandMenuView();
                        const s = self.renderer.scale;
                        const px_pt = @as(f32, @floatFromInt(self.pointer_x_px)) / s;
                        const py_pt = @as(f32, @floatFromInt(self.pointer_y_px)) / s;
                        if (command_menu.hitScrollIndicator(menu_view, px_pt, py_pt)) |dir| {
                            self.command_menu_first = command_menu.scrollStep(menu_view, dir == .down);
                            self.gate.request();
                            return;
                        }
                    }
                    const hit = self.commandMenuHit(self.pointer_x_px, self.pointer_y_px);
                    self.closeCommandMenu();
                    // #329 — menu 위 클릭(항목 실행)이든 외부 클릭(close)이든
                    // outside click — 진행 중 입력(cell preedit)을 먼저
                    // commit. macOS tildazMouseDown 의 공통 commit 지점과 동등.
                    self.commitPendingInput();
                    if (hit) |command| self.executeCommandMenu(command);
                    return;
                }
                // #646 — 검색바가 터미널 셀 위에 떠 있다. 터미널로 넘기기 **전에** 가로챈다.
                // **새 누름마다 플래그를 다시 정한다** — 뗌에서만 풀면 뗌이 오지 않는 경로에서
                // 참으로 걸린 채 남아 터미널 마우스가 죽는다.
                self.search_press = false;
                if (self.searchBarMouseDown()) {
                    tab.interaction.cancelPointerModes();
                    self.search_press = true;
                    return;
                }
                if (self.session.?.count() == 1) {
                    switch (self.singleControlHit(self.pointer_x_px, self.pointer_y_px)) {
                        .plus => {
                            tab.interaction.cancelPointerModes();
                            self.handlePlusClick();
                            return;
                        },
                        .close => {
                            tab.interaction.cancelPointerModes();
                            // #544 — 탭바의 `×` 와 같은 자리를 탄다 (예전에는 `handleCloseTab` 을
                            // 타서 #483 이후 이 경로만 pane 을 닫았다).
                            self.closeActiveTabFromChrome();
                            return;
                        },
                        .more => {
                            tab.interaction.cancelPointerModes();
                            self.commitPendingInput();
                            self.command_menu_open = !self.command_menu_open;
                            self.command_menu_hover = null;
                            self.gate.request();
                            return;
                        },
                        else => {},
                    }
                }
                // L12-β/γ — tab bar 영역 클릭 → tab_layout.hitArea 로 분기.
                // 다른 모든 pointer mode (scrollbar / selection / 더블클릭)
                // 보다 *우선* 검사 — tab bar 안에서 selection drag 안 시작.
                if (self.pointer_y_px >= 0 and self.pointer_y_px < self.effectiveTabBarHeightPx()) {
                    self.handleTabBarClick(self.pointer_x_px, self.pointer_y_px);
                    return;
                }
                // #483 4c — 분할선 (±slop) 누름 = 드래그 시작. pane 안 판정으로 내려가지 않는다.
                if (self.separatorUnderPointer()) |s| {
                    self.commitPendingInput();
                    self.sep_drag = .{ .node = s.node, .axis = s.axis, .px = if (s.axis == .side_by_side) self.pointer_x_px else self.pointer_y_px };
                    self.gate.request();
                    return;
                }
                // #483 4b — 다른 pane 을 눌렀으면 먼저 그 pane 으로 포커스를 옮기고, 그 pane 기준으로
                // 아래 scrollbar · 셀 판정을 이어 간다 (포커스 이동과 선택 시작이 한 클릭).
                if (self.focusPaneUnderPointer()) tab = self.activeTabOrNull() orelse return;
                // 활성 pane 의 스크롤바 자리 클릭 — selection / 더블클릭 보다 우선.
                // Windows `app_controller.zig:835` 와 동등.
                if (self.pointerInActiveScrollbarColumn()) {
                    // #282 A6 — SPEC §4.1 "영역 무관 mouse_down = commit".
                    // 스크롤바 click 도 preedit 을 확정한다(Windows/macOS 동등).
                    self.commitPendingInput();
                    tab.interaction.scrollbar.begin(self.scrollbarGrabAt(self.pointer_y_px));
                    self.scrollToY(self.pointer_y_px);
                    return;
                }

                // L12-γ-2 — cell 영역 클릭 진입 시 commitPendingInput.
                // preedit 보존.
                self.commitPendingInput();

                // #647 — 링크 위 누름은 **앱에 보내지 않는다** (이 클릭은 링크 것이다).
                // 열기는 뗌에서 한다 — 드래그로 선택한 경우와 갈라야 해서다. 아래 selection
                // 은 그대로 시작하므로 링크 위에서 글자를 끌어 고르는 것도 된다.
                const on_link = self.linkUrl() != null;

                const cell = self.pixelToCell(self.pointer_x_px, self.pointer_y_px) orelse return;

                // #502 — 앱이 mouse tracking 을 켰으면 셀 영역 클릭은 앱 것이다.
                // Shift 를 누르면 우리 selection 으로 돌아온다 (bypass). 더블클릭의
                // *의미* 도 앱이 정하므로 word selection 으로 가로채지 않는다.
                if (!on_link and !self.routeMouseLinux(.press, .left, true)) return;

                // 더블클릭 검출 — 같은 cell + threshold 이내 두 번째 좌클릭.
                // wayland `wl_pointer.button` event 에는 click count 정보가 없어
                // 직접 추적. SPEC.md §3 더블클릭 word selection.
                const is_double_click = blk: {
                    const prev_cell = self.last_left_click_cell orelse break :blk false;
                    if (time_ms -% self.last_left_click_time_ms > double_click_threshold_ms) break :blk false;
                    if (prev_cell.col != cell.col or prev_cell.row != cell.row) break :blk false;
                    break :blk true;
                };
                self.last_left_click_time_ms = time_ms;
                self.last_left_click_cell = cell;

                if (is_double_click) {
                    // selectWord 는 screen.selection 을 직접 갱신 (cross-platform
                    // 단일 구현 — [`terminal_interaction.selectWord`](src/terminal_interaction.zig)).
                    // SelectionState.begin 안 함 → 다음 release 의 finish 가 false
                    // → 중복 방지. 선택이 끝난 것이라 여기서 부른다 (#656 · #657).
                    if (terminal_interaction.selectWord(tab.terminal.screens.active, cell)) {
                        self.selectionFinished();
                        self.requestRedraw();
                    }
                    return;
                }

                tab.interaction.selection.begin(tab.terminal.screens.active, cell, self.pointerPx(), self.selectionSlop(), on_link);
                self.requestRedraw();
            },
            wl_pointer_button_state_released => {
                // #646 — 누름이 검색바에서 시작했으면 뗌도 터미널이 보면 안 된다.
                if (self.search_press) {
                    self.search_press = false;
                    return;
                }
                // #245 — 어떤 release 든 drag-select auto-scroll 해제 (선택 끝/취소).
                self.sel_autoscroll_dir = 0;
                // #483 4c — 분할선 드래그 끝.
                if (self.sep_drag) |d| {
                    self.sep_drag = null;
                    self.finishSeparatorDrag(d);
                    return;
                }
                // L12-γ-3 — drag 활성이면 reorder 처리. `dragging=true`
                // (= move 5px threshold 넘김) 였으면 `finish` 가 ReorderRequest
                // 반환 → `session.reorderTabs`. single-click 이면 finish 가 null
                // → reset 만 일어남 (defer reset 으로 자동). 어느 경우든 selection
                // / scrollbar 분기보다 우선.
                if (self.tab_drag.active) {
                    const tab_w_int: c_int = @intCast(self.renderer.tabWidthPx());
                    if (self.session) |*session_ptr| {
                        if (self.tab_drag.finish(tab_w_int, session_ptr.count())) |req| {
                            _ = session_ptr.reorderTabs(req.from, req.to) catch |err| {
                                log.logTabReorderFailed(err);
                            };
                            // 활성 탭 위치 변경 — auto-scroll override 해제 +
                            // 다음 paint 의 `ensureActiveVisible` 가 갱신.
                            self.tab_scroll_override = false;
                            self.requestRedraw();
                        }
                    } else {
                        self.tab_drag.reset();
                    }
                    return;
                }
                if (tab.interaction.scrollbar.active) {
                    tab.interaction.scrollbar.end();
                    return;
                }
                // #647 — 드래그로 고르지 않은 **순수 클릭**이 링크 위면 연다. 뗌에서 하는
                // 이유가 이것이다 — 누름에서 열면 링크 위에서 글자를 끌어 고를 수 없다.
                if (tab.interaction.selection.active and !tab.interaction.selection.armed) {
                    if (self.linkUrl()) |url| {
                        _ = tab.interaction.selection.finish();
                        link.open(self.rt, self.allocator, url);
                        return;
                    }
                }

                // #502 — 뗌은 앱에게 먼저. viewport 밖에서 놓아도 항상 보내야 앱이
                // 버튼 상태를 잃지 않는다 (그 규칙은 인코더가 갖는다).
                if (!self.routeMouseLinux(.release, .left, false)) return;
                if (tab.interaction.selection.finish()) {
                    self.selectionFinished();
                    self.requestRedraw();
                }
            },
            else => {},
        }
    }

    /// 현재 활성 탭의 scrollbar `Hit` (track + thumb geometry). 스크롤백이 없거나
    /// thumb 여유가 없으면 null. 렌더러(`software_terminal.zig`)와 같은
    /// `scrollbar.hit` 입력을 써서 그림 영역과 클릭 영역을 일치시킨다 (#259).
    /// track_top 은 `tab_bar_h + pad` — 이전엔 탭바 높이를 빼지 않아 멀티탭에서
    /// 스크롤바 클릭이 탭바 높이만큼 어긋났다.
    fn scrollbarHit(self: *Client) ?scrollbar.Hit {
        const tab = self.activeTabOrNull() orelse return null;
        // #483 4b — track 은 활성 pane 기준. 렌더러 `collectScrollbar` 의 `thumbRect` 인자와 같은 값 —
        // pane 의 아래 가장자리와 `rect.y + inset` (pane 하나면 이전의 `window_height` · `scrollbarTopInsetPx`).
        const pr = self.activePaneRect() orelse return null;
        const sb = tab.terminal.screens.active.pages.scrollbar();
        return scrollbar.hit(
            sb.total,
            sb.len,
            sb.offset,
            @floatFromInt(pr.rect.y + pr.rect.h),
            @floatFromInt(pr.rect.y + self.paneScrollbarTopInset(pr.rect, self.paneArea())),
            @floatFromInt(self.renderer.paddingPx()),
            @floatFromInt(self.renderer.scrollbarMinThumbHPx()),
        );
    }

    /// mouse-down 시 grab offset (#259). 스크롤바 없으면 0.
    fn scrollbarGrabAt(self: *Client, mouse_y: i32) f64 {
        const h = self.scrollbarHit() orelse return 0;
        return h.grab(@floatFromInt(mouse_y));
    }

    /// 스크롤바 드래그 시 thumb 위치 따라 viewport scroll. grab offset 은 down 때
    /// `scrollbar.begin` 으로 저장된 값을 사용 — thumb 어디를 잡아도 그 지점이
    /// 커서 아래 고정돼 따라온다 (#259, 이전엔 thumb 윗변이 커서로 점프).
    fn scrollToY(self: *Client, mouse_y: i32) void {
        const tab = self.activeTabOrNull() orelse return;
        const h = self.scrollbarHit() orelse return;
        const target_row = h.target(@floatFromInt(mouse_y), tab.interaction.scrollbar.grab_offset);
        const delta = @as(isize, @intCast(target_row)) - @as(isize, @intCast(h.offset));
        if (delta != 0) {
            tab.terminal.scrollViewport(.{ .delta = delta });
            self.requestRedraw();
        }
    }

    /// wl_pointer.axis(time, axis, value).
    ///
    /// 변환: wayland axis value 는 wl_fixed_t. mouse wheel 한 notch ≈ 10.0 (=2560 fixed).
    /// 부호는 wayland 가 *positive=scroll down* (content 가 위로 이동) 인 반면
    /// 우리 `ScrollEvent.wheel` 은 Windows 패턴 (positive=notch up = view 위로) — 부호 반전.
    /// Magnitude: 한 notch 당 wheel=120 (Windows WHEEL_DELTA 표준), session_core 의
    /// `@divTrunc(raw, 40)` 로 3 lines 가 default 가 되는 흐름과 호환.
    fn handlePointerAxis(self: *Client, payload: []const u8) void {
        if (payload.len < 12) return;
        const axis = readU32(payload[4..8]);
        if (axis != wl_pointer_axis_vertical) return;
        const value_fixed = readI32(payload[8..12]);

        if (self.dialog.active()) {
            if (self.dialog.message_scroll_max > 0 and
                self.last_pointer_enter_surface_id == self.dialog.surface_id)
            {
                self.dialog.scroll_axis_remainder_fixed += @as(i64, value_fixed);
                const rows = @divTrunc(self.dialog.scroll_axis_remainder_fixed * 3, 2560);
                if (rows != 0) {
                    self.dialog.scroll_axis_remainder_fixed -= @divTrunc(rows * 2560, 3);
                    // Wayland positive axis = 아래로 이동 = 더 뒤의 본문 행 표시.
                    self.scrollDialogRows(@intCast(rows));
                }
            }
            return;
        }

        // #329 — 열린 menu 는 wheel 도 소비한다. 작은 viewport 에서 잘린
        // 항목에 pointer 로 도달하는 경로 (entry 단위 scroll). terminal
        // scrollback 으로 보내지 않는다.
        if (self.command_menu_open) {
            self.command_menu_axis_remainder += @as(i64, value_fixed);
            var steps = @divTrunc(self.command_menu_axis_remainder, 2560);
            self.command_menu_axis_remainder -= steps * 2560;
            while (steps != 0) {
                const down = steps > 0; // Wayland positive axis = 아래
                const next = command_menu.scrollStep(self.commandMenuView(), down);
                if (next == self.command_menu_first) break;
                self.command_menu_first = next;
                self.gate.request();
                steps += if (down) @as(i64, -1) else 1;
            }
            return;
        }

        // 한 notch (2560) → -120, 부호 반전 + magnitude 정규화.
        const wheel_i32: i32 = -@divTrunc(value_fixed * 120, 2560);
        if (wheel_i32 == 0) return;
        const wheel_i16: i16 = @intCast(std.math.clamp(wheel_i32, -32768, 32767));

        // #502 — 앱이 tracking 을 켰으면 휠은 앱 것 (`Cb` 64/65). 안 켰지만 alt screen
        // + `?1007` 이면 화살표 키로 바꿔 보낸다.
        if (self.routeWheelLinux(wheel_i16)) return;

        if (self.session) |*session| {
            // #483 6단계 결정 B — 휠은 **포인터 아래 pane** 을 스크롤하고 포커스는 바꾸지 않는다. 분할선 위나
            // pane 밖이면 활성 pane. 행 수는 그 pane 의 것 (같은 인터페이스라 함께 전달 — wheel 은 i16 만 본다).
            const target = session.paneTabAt(self.pointer_x_px, self.pointer_y_px, self.paneArea(), self.paneMetrics()) orelse
                session.activeTab() orelse return;
            session_core.SessionCore.scrollTab(target, .{ .wheel = .{ .delta = wheel_i16 } }, @max(1, target.terminal.rows));
            self.requestRedraw();
        }
    }

    /// selection device 이벤트 (#657 — CLIPBOARD · PRIMARY 공통, 번호는 `ch.proto`).
    /// - data_offer(new_id) — compositor 가 새 offer 객체를 알린다. selection event 직전 단계라
    ///   일단 pending 자리에 기록.
    /// - selection(id) — 현재 owner 의 offer (id=0 이면 빈). pending 을 paste 위치로 승격하거나,
    ///   이전 paste offer 를 정리한다.
    /// - 그 외 (CLIPBOARD 의 enter / leave / motion / drop) — drag-and-drop 용이라 무관.
    fn handleSelectionDeviceEvent(self: *Client, ch: *SelectionChannel, opcode: u16, payload: []const u8) void {
        if (opcode == ch.proto.ev_data_offer) {
            if (payload.len < 4) return;
            self.discardPendingOffer(ch);
            ch.pending_offer_id = readU32(payload[0..4]);
            ch.pending_offer_has_utf8 = false;
        } else if (opcode == ch.proto.ev_selection) {
            self.handleSelectionDeviceSelection(ch, payload);
        }
    }

    fn handleSelectionDeviceSelection(self: *Client, ch: *SelectionChannel, payload: []const u8) void {
        const offer_id: u32 = if (payload.len >= 4) readU32(payload[0..4]) else 0;

        // 이전 paste offer 정리.
        if (ch.paste_offer_id != 0) {
            self.sendNoArgs(ch.paste_offer_id, ch.proto.offer_destroy) catch {};
            ch.paste_offer_id = 0;
            ch.paste_offer_has_utf8 = false;
        }

        if (offer_id != 0 and offer_id == ch.pending_offer_id) {
            ch.paste_offer_id = ch.pending_offer_id;
            ch.paste_offer_has_utf8 = ch.pending_offer_has_utf8;
            ch.pending_offer_id = 0;
            ch.pending_offer_has_utf8 = false;
        } else {
            // 빈 selection 또는 우리가 추적 못 한 offer — pending 도 청소.
            self.discardPendingOffer(ch);
        }
    }

    fn discardPendingOffer(self: *Client, ch: *SelectionChannel) void {
        if (ch.pending_offer_id != 0) {
            self.sendNoArgs(ch.pending_offer_id, ch.proto.offer_destroy) catch {};
            ch.pending_offer_id = 0;
            ch.pending_offer_has_utf8 = false;
        }
    }

    /// offer 이벤트. 우리가 관심 있는 것은 offer(mime) 만 — CLIPBOARD 의 source_actions /
    /// action 은 dnd 전용이라 무시. `is_pending` 은 caller 가 분기 — 같은 코드, 다른 flag 슬롯.
    fn handleSelectionOfferEvent(ch: *SelectionChannel, opcode: u16, payload: []const u8, is_pending: bool) void {
        if (opcode != ch.proto.ev_offer_mime) return;
        var p = Parser{ .buf = payload };
        const mime = p.readString() catch return;
        if (!isAcceptableTextMime(mime)) return;
        if (is_pending) {
            ch.pending_offer_has_utf8 = true;
        } else {
            ch.paste_offer_has_utf8 = true;
        }
    }

    /// 우클릭 paste — Windows / macOS 와 같은 패턴 ([SPEC.md §3 우클릭 paste]).
    /// #333 — paste semantic entry. 우클릭(BTN_RIGHT) / keyboard / command menu 가
    /// 공통으로 이걸 거쳐 input_policy.resolve(.paste)를 정확히 한 번 적용한다.
    /// terminal preedit 이면 먼저 commit(자모 flush 로 '하'+'X' 순서 보존,
    /// #282 A2/A4).
    fn requestPaste(self: *Client) void {
        self.requestPasteFrom(&self.clipboard);
    }

    /// #657 — 붙여넣을 채널을 고른다. 가운데 클릭은 PRIMARY, 그 밖은 CLIPBOARD (`requestPaste`).
    /// 입력 정책은 둘이 같다 — 조합 중이던 글자를 먼저 확정한다.
    fn requestPasteFrom(self: *Client, ch: *SelectionChannel) void {
        const searching = self.searchFocused();
        const disp = input_policy.resolve(.paste, .{
            .terminal_preedit_active = self.preedit_text.items.len > 0 and !searching,
            .search_active = searching,
        });
        switch (disp.pending) {
            .leave => {},
            // terminal preedit — commit 후 PTY paste ('하X', #282 A4/A2).
            .commit => self.commitPendingInput(),
            // paste 정책에 discard 없음 (input_policy.resolve 참고).
            .discard => unreachable,
        }
        self.pasteFromSelection(ch);
    }

    /// 현재 paste offer 가 utf8 을 광고했으면 pipe 를 만들어 offer.receive 로 write end 를
    /// 송신측에 넘기고, read end 에서 끝까지 읽어 PTY 로 paste.
    fn pasteFromSelection(self: *Client, ch: *SelectionChannel) void {
        if (ch.paste_offer_id == 0 or !ch.paste_offer_has_utf8) return;
        const session = if (self.session) |*s| s else return;
        _ = session.activeTab() orelse return;

        // self-paste 가드: 우리 자신이 owner 면 wayland 경유 시 compositor 가 우리 source.send
        // event 를 main thread 로 보내는데 우리는 아래 posix.read 에서 blocking → wayland event
        // 못 들어와 deadlock. 우리 buffer 직접 사용.
        if (ch.source_id != 0) {
            if (ch.text) |text| {
                self.routePasteToSink(text);
            }
            return;
        }

        // #451 — `posix.pipe` 가 없어졌다. raw syscall 로 내린다 — 이 fd 는 wayland 에게
        // `SCM_RIGHTS` 로 넘길 것이라 `Io` 가 감싼 타입이 아니라 raw fd 여야 한다.
        var pipe_fds: [2]posix.fd_t = undefined;
        if (checkErr(posix.system.pipe2(&pipe_fds, .{})) != null) return;
        // read end 는 우리, write end 는 wayland 가 보낼 송신측.
        const read_fd = pipe_fds[0];
        const write_fd = pipe_fds[1];

        self.sendStringWithFd(
            ch.paste_offer_id,
            ch.proto.offer_receive,
            clipboard_mime_utf8,
            write_fd,
        ) catch {
            closeFd(read_fd);
            closeFd(write_fd);
            return;
        };
        closeFd(write_fd); // 우리 쪽 write end 는 안 씀.

        // wayland 가 우리 송신 후 다른 쪽 fd 에 write 하기 시작. blocking read 로
        // 끝까지 (EOF) 받는다. text paste 가 일반적으로 짧고 fd 가 pipe 라 deadlock
        // 없음 — 송신측이 close 하면 우리 read 0 반환.
        defer closeFd(read_fd);
        var buf: [4096]u8 = undefined;
        var accumulated: std.ArrayList(u8) = .empty;
        defer accumulated.deinit(self.allocator);
        while (true) {
            const n = posix.read(read_fd, &buf) catch break;
            if (n == 0) break;
            accumulated.appendSlice(self.allocator, buf[0..n]) catch break;
        }
        if (accumulated.items.len == 0) return;
        if (self.session != null) self.routePasteToSink(accumulated.items);
    }

    /// #646 — paste payload 를 **지금의 sink** 로. 검색바가 키보드를 갖고 있으면 검색어,
    /// 아니면 PTY 다 (`tab_actions.routePaste` — bracketed paste · wrap 은 그쪽이 든다).
    fn routePasteToSink(self: *Client, text: []const u8) void {
        if (self.searchFocused()) {
            self.searchInsertText(text);
            return;
        }
        var host = self.buildTabActionsHost();
        tab_actions.routePaste(&host, text);
        self.requestRedraw();
    }

    /// selection source 이벤트 분기.
    /// - send(mime, fd) — compositor 가 paste 요청. fd 에 우리 text 를 동기 write 후 close.
    /// - cancelled — 다른 앱이 그 selection 을 점유. 우리 source 정리.
    /// - 그 외 (CLIPBOARD 의 target / dnd_*) — drag-and-drop 용이라 우리 흐름에 무관.
    fn handleSelectionSourceEvent(self: *Client, ch: *SelectionChannel, opcode: u16, payload: []const u8) void {
        if (opcode == ch.proto.ev_source_send) {
            self.handleSelectionSourceSend(ch, payload);
        } else if (opcode == ch.proto.ev_source_cancelled) {
            self.clearSelectionOwnership(ch);
        }
    }

    fn handleSelectionSourceSend(self: *Client, ch: *SelectionChannel, payload: []const u8) void {
        _ = payload; // mime 문자열은 우리가 advertise 한 유일 mime 라 검사 생략.
        const fd = self.takeReceivedFd() catch return;
        defer closeFd(fd);

        const text = ch.text orelse return;
        // fd 가 pipe 이므로 한 번에 다 못 보낼 수 있다 — 짧은 selection 위주라
        // loop 으로 끝까지 시도. SIGPIPE 는 wayland 가 자기 reader 쪽에서 처리한다.
        var offset: usize = 0;
        while (offset < text.len) {
            // #451 — `posix.write` 가 없어졌다. 이 fd 는 wayland 가 넘겨준 pipe 라
            // raw syscall 로 쓴다.
            const rc = posix.system.write(fd, text.ptr + offset, text.len - offset);
            if (checkErr(rc)) |e| switch (e) {
                .INTR => continue,
                else => return,
            };
            const n: usize = @intCast(rc);
            if (n == 0) break;
            offset += n;
        }
    }

    /// #656 · #657 — 마우스 선택이 끝났을 때 (버튼을 놓을 때 · 더블 클릭). PRIMARY 는 늘,
    /// CLIPBOARD 는 `[input] copy_on_select` 일 때 (`tab_actions.selectionFinished`).
    fn selectionFinished(self: *Client) void {
        if (self.session == null) return;
        var host = self.buildTabActionsHost();
        tab_actions.selectionFinished(&host, self.allocator, self.config.copy_on_select);
    }

    /// `tab_actions` 의 콜백이 넘긴 sentinel 본을 sentinel 없는 사본으로 바꿔 그 채널에 맡긴다
    /// (해제 규칙은 `linuxTabClipboardCopy` 주석). 채널이 없으면 (compositor 가 프로토콜을 안
    /// 내줌) 조용히 끝난다.
    fn copyToSelectionChannel(self: *Client, ch: *SelectionChannel, text: [:0]const u8) void {
        if (ch.device_id == 0) return;
        const owned = self.allocator.dupe(u8, text) catch return;
        self.setSelectionText(ch, owned) catch self.allocator.free(owned);
    }

    /// 새 text 로 그 채널의 owner 갱신. 기존 source 가 있으면 cleanup 후 새로.
    /// `text` ownership 을 self 가 가져간다. 호출 후 호출자는 free 하지 않는다.
    fn setSelectionText(self: *Client, ch: *SelectionChannel, text: []const u8) !void {
        if (self.last_serial == 0) {
            // 어떤 input event 도 아직 못 받았으면 wayland 가 set_selection 을 거부.
            // 실용적으로 거의 불가능한 path 지만 안전상 명시.
            self.allocator.free(text);
            return;
        }
        self.clearSelectionOwnership(ch);

        const source_id = self.allocId();
        try self.sendNewId(ch.manager_id, ch.proto.create_source, source_id);
        try self.sendString(source_id, ch.proto.source_offer, clipboard_mime_utf8);
        try self.sendArgs(ch.device_id, ch.proto.set_selection, &.{ source_id, self.last_serial });

        ch.source_id = source_id;
        ch.text = text;
    }

    fn clearSelectionOwnership(self: *Client, ch: *SelectionChannel) void {
        if (ch.source_id != 0) {
            self.sendNoArgs(ch.source_id, ch.proto.source_destroy) catch {};
            ch.source_id = 0;
        }
        if (ch.text) |buf| {
            self.allocator.free(buf);
            ch.text = null;
        }
    }

    /// surface pixel → grid cell. tab bar / padding 영역 / grid 범위 밖이면
    /// null. L12-α — grid 영역이 tab_bar_height_px + padding 만큼 아래로
    /// 밀려있으므로 py 의 origin 도 같이 보정.
    /// #502 — mouse reporting 의 Linux 기하. 계산은 cross-platform
    /// `terminal_interaction.reportEvent` 한 곳 (세 host 공용) 이고 여기서는 Linux 의
    /// 값만 채운다.
    fn reportGeometryLinux(self: *Client) ?terminal_interaction.ReportGeometry {
        const tab = self.activeTabOrNull() orelse return null;
        // #483 4b — 격자 원점은 활성 pane 의 것.
        const pr = self.activePaneRect() orelse return null;
        return .{
            .cell_w = self.renderer.cellWidth(),
            .cell_h = self.renderer.cellHeight(),
            .cols = @intCast(tab.terminal.cols),
            .rows = @intCast(tab.terminal.rows),
            .grid_x = pr.grid_x,
            .grid_y = pr.grid_y,
        };
    }

    /// 인코더 `Cb` modifier. keyboard 쪽 상태를 그대로 쓴다 — Wayland 는 pointer
    /// 이벤트에 modifier 를 싣지 않고 `wl_keyboard.modifiers` 로만 알린다.
    fn pointerMods(self: *Client) mouse_report.Mods {
        return .{
            .shift = self.keyboard.shiftActive(),
            .ctrl = self.keyboard.ctrlActive(),
            .alt = self.keyboard.altActive(),
        };
    }

    /// motion 에 실을 버튼 하나. 여러 개가 눌려 있으면 왼 > 가운데 > 오른쪽 —
    /// 프로토콜이 버튼 하나만 담는다 (`app_event.MouseMoveEvent.heldButton` 동등).
    fn pointerHeldButton(self: *const Client) ?mouse_report.Button {
        if (self.pointer_left_down) return .left;
        if (self.pointer_middle_down) return .middle;
        if (self.pointer_right_down) return .right;
        return null;
    }

    /// 셀 영역 pointer 이벤트를 앱에 보낼지 결정하고, 보낼 것이면 PTY 로 보낸다.
    /// 반환값 = **우리 기존 동작을 계속해야 하는지** (Windows `routeMouseToApp` 동등).
    fn routeMouseLinux(
        self: *Client,
        action: mouse_report.Action,
        button: ?mouse_report.Button,
        any_button: bool,
    ) bool {
        const tab = self.activeTabOrNull() orelse return true;
        const geom = self.reportGeometryLinux() orelse return true;
        const ev = terminal_interaction.reportEvent(
            action,
            button,
            self.pointerMods(),
            self.pointer_x_px,
            self.pointer_y_px,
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

    /// 휠을 앱이 가져가야 하면 보내고 true. false 면 기존 scrollback 스크롤.
    /// `wheel_delta` 는 `WHEEL_DELTA` (120 = 한 notch) 눈금 · 양수 = 위로.
    fn routeWheelLinux(self: *Client, wheel_delta: i16) bool {
        const tab = self.activeTabOrNull() orelse return false;
        if (wheel_delta == 0) return false;

        const tracking = terminal_interaction.reportTracking(&tab.terminal);
        const alt_scroll = tracking == .none and
            tab.terminal.screens.active_key == .alternate and
            tab.terminal.modes.get(.mouse_alternate_scroll);
        if (tracking == .none and !alt_scroll) return false;

        // Shift bypass — Shift+휠은 우리 scrollback 스크롤로 남긴다.
        const mods = self.pointerMods();
        if (mods.shift and terminal_interaction.reportShiftCapture(&tab.terminal) != .app) return false;

        self.report_wheel_accum += wheel_delta;
        const steps = @divTrunc(self.report_wheel_accum, 120);
        self.report_wheel_accum -= steps * 120;
        // 앱 것이지만 아직 한 notch 가 안 찼다 — 소비하고 우리 스크롤도 안 한다.
        if (steps == 0) return true;

        const up = steps > 0;
        const n: usize = @intCast(@abs(steps));

        if (alt_scroll) {
            // xterm 은 notch 당 3 줄을 보낸다.
            const key = mouse_report.alternateScrollKey(up, tab.terminal.modes.get(.cursor_keys));
            var i: usize = 0;
            while (i < n * 3) : (i += 1) tab.queueWrite(key);
            return true;
        }

        const geom = self.reportGeometryLinux() orelse return true;
        var buf: [mouse_report.max_len]u8 = undefined;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const ev = terminal_interaction.reportEvent(
                .press,
                if (up) .wheel_up else .wheel_down,
                mods,
                self.pointer_x_px,
                self.pointer_y_px,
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

    // ── #647 링크 (Ctrl + 클릭으로 브라우저 열기) ────────────────────────────

    /// 지금 이 클릭이 링크로 갈 수 있는가 — 앱이 마우스를 잡지 않았거나 `Ctrl` 이 눌렸을 때.
    ///
    /// 앱이 mouse tracking 을 켠 동안 (vim · htop) 클릭은 앱 것이라, 그때 밑줄을 보여 주면
    /// "보이는데 안 열리는" 어긋남이 된다. kitty 의 `ungrabbed` 조건과 같다 (#647).
    fn linkActive(self: *Client) bool {
        const sess = if (self.session) |*s| s else return false;
        const tab = sess.activeTab() orelse return false;
        if (terminal_interaction.reportTracking(&tab.terminal) == .none) return true;
        return self.keyboard.ctrlActive();
    }

    /// 포인터가 있는 셀과 "지금 링크로 갈 수 있는가".
    fn linkProbe(self: *Client) link.Hover.Probe {
        const cell = self.pixelToCell(self.pointer_x_px, self.pointer_y_px);
        return .{
            .cell = if (cell) |c| .{ .x = c.col, .y = c.row } else null,
            .active = self.linkActive(),
            // 활성 탭(pane)을 가리키는 값이면 된다 — 포인터가 곧 그 pane 의 화면을 본다.
            .pane = if (self.session) |*sess| blk: {
                const t = sess.activeTab() orelse break :blk 0;
                break :blk @intFromPtr(t);
            } else 0,
        };
    }

    /// 포인터 · 수식키가 바뀌었을 때 판정을 갱신한다.
    ///
    /// **`render_state.update` 를 여기서 부른다.** `link.hitTest` 가 `RenderState.Row.pin` 을
    /// 역참조하는데 그 pin 은 마지막 `update` 이후 터미널이 바뀌지 않았을 때만 유효해서, 이벤트
    /// 시점에 스냅숏을 맞춰 두고 판정해야 한다. 프레임 밖 갱신이 안전한 근거는 macOS 의
    /// `fillImeSnapshot` 과 같다 — 다음 프레임의 `update` 가 dirty 를 이어받는다.
    fn updateLinkHover(self: *Client) void {
        const sess = if (self.session) |*sess| sess else return;
        const tab = sess.activeTab() orelse return;
        const probe = self.linkProbe();
        if (!self.link_hover.needsUpdate(probe)) return;

        tab.render_state.update(self.allocator, &tab.terminal) catch return;
        const changed = self.link_hover.update(self.allocator, &tab.render_state, probe) catch return;
        if (changed) self.gate.request();
    }

    /// 포인터 아래 링크의 URL. 없으면 `null`. 판정을 먼저 갱신하므로 포인터를 움직이지 않고
    /// 누른 경우에도 맞는다.
    ///
    /// 반환이 `null` 이 아니면 **밑줄이 그려져 있다는 뜻** 이기도 하다 (`Hover.urlAt` 주석).
    fn linkUrl(self: *Client) ?[]const u8 {
        self.updateLinkHover();
        const cell = self.linkProbe().cell orelse return null;
        return self.link_hover.urlAt(cell);
    }

    fn pixelToCell(self: *const Client, px: i32, py: i32) ?terminal_interaction.Cell {
        // #483 4b — 활성 pane 의 격자 기준 (`pane_layout.cellAt` — padding · 남는 px · scrollbar 자리는
        // null). pane 하나면 이전의 `pad` · `tab_bar_h + pad` 원점 계산과 같다.
        const pr = self.activePaneRect() orelse return null;
        const c = pane_layout.cellAt(pr, px, py, self.paneMetrics()) orelse return null;
        return .{ .col = c.col, .row = c.row };
    }

    /// #245 — 선택 드래그용 포인터→cell. `pixelToCell`(클릭용, 범위 밖 null)과 달리
    /// 경계 밖이어도 가장자리로 clamp 한 cell + 위/아래 경계 방향(dir)을 함께 반환.
    /// 음수 좌표를 위해 `@divFloor` 사용(py < grid_top 이면 row 가 음수 → dir=-1).
    fn selectionCellAndDir(self: *Client, tab: *session_core.Tab) struct { cell: terminal_interaction.Cell, dir: i8 } {
        // #483 4b — 활성 pane 의 격자 원점 기준.
        const origin = self.activeGridOrigin();
        const cw = self.renderer.cellWidth();
        const ch = self.renderer.cellHeight();
        const cols: u16 = tab.terminal.cols;
        const rows: u16 = tab.terminal.rows;
        const col_i32: i32 = @divFloor(self.pointer_x_px - origin.x, cw);
        const row_i32: i32 = @divFloor(self.pointer_y_px - origin.y, ch);
        return .{
            .cell = terminal_interaction.clampCell(col_i32, row_i32, cols, rows),
            .dir = terminal_interaction.edgeScrollDir(row_i32, rows),
        };
    }

    /// #245 — drag-select auto-scroll tick (main loop 매 iteration 호출). 포인터가
    /// grid 위/아래 경계 밖(dir!=0)이고 선택 활성이면 주기적으로 viewport 를 dir
    /// 방향으로 한 step 스크롤 + 마지막 포인터 위치(clamp cell)로 selection.update
    /// → 포인터를 멈춰 둬도 scrollback 까지 선택이 따라 연장된다. key repeat tick 과
    /// 같은 timestamp-gate 패턴.
    /// #483 6단계 — 지금 포인터 자리 (물리 px) · 선택 시작 문턱. 배율 · 셀 크기가 바뀌면 따라 바뀐다.
    fn pointerPx(self: *Client) terminal_interaction.Px {
        return .{ .x = @floatFromInt(self.pointer_x_px), .y = @floatFromInt(self.pointer_y_px) };
    }

    fn selectionSlop(self: *Client) f32 {
        return ui_metrics.selectionDragSlopPx(@floatFromInt(self.renderer.cellWidth()), self.renderer.scale);
    }

    fn maybeAutoScrollSelection(self: *Client) void {
        if (self.sel_autoscroll_dir == 0) return;
        const tab = self.activeTabOrNull() orelse {
            self.sel_autoscroll_dir = 0;
            return;
        };
        if (!tab.interaction.selection.active) {
            self.sel_autoscroll_dir = 0;
            return;
        }
        const now = self.rt.nowMs();
        if (now < self.sel_autoscroll_next_ms) return;
        // scrollViewport: delta<0 = older(위로), >0 = newer(아래로).
        const delta: isize = if (self.sel_autoscroll_dir < 0) -sel_autoscroll_step else sel_autoscroll_step;
        tab.terminal.scrollViewport(.{ .delta = delta });
        // 스크롤 뒤 가장자리 cell 로 선택 end 재계산 — 새로 보이는 scrollback 행을 가리킴.
        const sc = self.selectionCellAndDir(tab);
        tab.interaction.selection.update(tab.terminal.screens.active, sc.cell, self.pointerPx());
        self.requestRedraw();
        self.sel_autoscroll_next_ms = now + sel_autoscroll_interval_ms;
    }

    fn activeTabOrNull(self: *Client) ?*session_core.Tab {
        if (self.session) |*session| return session.activeTab();
        return null;
    }

    fn takeReceivedFd(self: *Client) !posix.fd_t {
        if (self.received_fds.items.len == 0) return error.WaylandMissingFd;
        return self.received_fds.orderedRemove(0);
    }

    fn queueInput(self: *Client, bytes: []const u8) void {
        if (self.session) |*session| {
            // #282 A8 — Ctrl+C(ETX 0x03) 는 write_queue 우회 즉시 송신(SIGINT). 대량
            // paste 로 큐가 가득 차면 SIGINT 가 뒤에 밀려 늦게 도착하는 것을 막는다
            // (macOS/Windows 동등). 단독 0x03 = Ctrl+C (nav 키는 multi-byte escape).
            const moved = if (bytes.len == 1 and bytes[0] == 0x03)
                session.interruptActive(bytes)
            else
                session.queueInputToActive(bytes);
            // #763 — 화면이 바뀔 때만 그린다. 이미 맨 아래면 바뀐 것이 없고, 지금 commit 한 빈 프레임의
            // frame callback 을 기다리느라 곧 도착한 에코가 한 프레임 늦는다 (KDE Plasma 평균 14 ms, #763 ②).
            // 에코는 PTY 출력으로 오니 출력 경로가 그린다.
            if (moved) self.requestRedraw();
        }
    }

    fn handleToplevelConfigure(self: *Client, payload: []const u8) !void {
        if (payload.len < 12) return error.WaylandBadMessage;
        // xdg-shell configure 의 width/height = *logical pixel* (compositor 단위).
        // 우리 내부 단위는 physical 이라 변환.
        const logical_w = readI32(payload[0..4]);
        const logical_h = readI32(payload[4..8]);
        // #932 — KWin 의 일반 창은 논리 크기를 따로 든다 (`placed_logical_w`). 0x0 은 "앱이 정해라"
        // 라 계산해 둔 크기를 그대로 쓰고, 크기가 오면 (cover 전체화면 · 사용자가 KWin 으로 창 크기를
        // 바꿈) 그 값을 따른다. 물리 크기는 지금 배율로 다시 계산한다 — 배율 이벤트가 먼저 온다.
        if (self.plasma_surface_id != 0) {
            if (logical_w > 0 and logical_h > 0) {
                self.placed_logical_w = logical_w;
                self.placed_logical_h = logical_h;
            }
            self.pending_width = self.logicalToPhysicalSize(self.placed_logical_w);
            self.pending_height = self.logicalToPhysicalSize(self.placed_logical_h);
            return;
        }
        self.pending_width = self.logicalToPhysicalSize(logical_w);
        self.pending_height = self.logicalToPhysicalSize(logical_h);
    }

    fn handleBufferEvent(self: *Client, id: u32, opcode: u16) bool {
        if (opcode != 0) return false;

        if (self.active_buffer) |*buffer| {
            if (buffer.id == id) {
                buffer.released = true;
                return true;
            }
        }

        for (self.retired_buffers.items) |*buffer| {
            if (buffer.id == id) {
                buffer.released = true;
                return true;
            }
        }

        for (self.stashed_buffers.items) |*buffer| {
            if (buffer.id == id) {
                buffer.released = true;
                return true;
            }
        }

        // Dialog active/retired buffer도 main surface와 같은 release 수명으로
        // 관리한다. 현재 표시 중인 buffer는 compositor가 release하지 않을 수
        // 있으므로 입력 갱신 때 새 buffer로 교체하고, 여기서 이전 것을 회수한다.
        if (self.dialog.active_buffer) |*buffer| {
            if (buffer.id == id) {
                buffer.released = true;
                return true;
            }
        }
        for (self.dialog.retired_buffers.items, 0..) |*buffer, i| {
            if (buffer.id == id) {
                self.destroyBufferObject(buffer.id);
                buffer.deinit();
                _ = self.dialog.retired_buffers.orderedRemove(i);
                return true;
            }
        }

        return false;
    }

    /// layer-shell 을 못 본 것으로 둘 세션인가 (`Capabilities.record` 주석). 확장 상태는
    /// `runBaselineWindow` 가 registry 를 읽기 전 (`run` 앞) 에 넣는다.
    fn skipsLayerShell(self: *const Client) bool {
        return self.is_sway or self.shell_extension_status != .not_applicable;
    }

    fn handleRegistryGlobal(self: *Client, payload: []const u8) !void {
        if (payload.len < 12) return error.WaylandBadMessage;
        const name = readU32(payload[0..4]);
        var p = Parser{ .buf = payload[4..] };
        const interface = try p.readString();
        const advertised_version = try p.readU32();
        self.caps.record(name, interface, advertised_version, self.skipsLayerShell());
        // #241/#295 — wl_output 의 global 추가(모니터 연결/재구성). 이번 batch
        // 안에서 들어오는 layer-surface closed 는 사용자 Alt+F4 가 아니라 output
        // re-home 이다 → drain 단계에서 quit 대신 recreate 로 전환(batch-local 판정).
        // #295: 모든 wl_output 을 `outputs` slot 에 기록. startup registry dump 는
        // bindGlobals 가 일괄 bind, 그 이후 (hotplug 연결/재연결) 는 여기서 즉시
        // bind — 새 output 이 geometry/mode/scale/done 자동 발신 → handleOutputEvent
        // 가 slot 갱신 (+기준 output 이면 screen dims/scale 재동기).
        if (std.mem.eql(u8, interface, "wl_output")) {
            self.output_topology_pending = true;
            const slot = self.findOutputSlot(.{ .global_name = name }) orelse self.findOutputSlot(.empty) orelse {
                log.appendLine("wayland", "wl_output name={} ignored — exceeds {} tracked outputs (#295)", .{ name, max_tracked_outputs });
                return;
            };
            if (slot.global_name == 0) slot.* = .{ .global_name = name, .version = advertised_version };
            if (self.globals_bound and slot.object_id == 0) {
                slot.object_id = self.allocId();
                self.bind(slot.global_name, "wl_output", @min(slot.version, 2), slot.object_id) catch |err| {
                    log.appendLine("wayland", "wl_output bind failed: {s} (#241)", .{@errorName(err)});
                    slot.* = .{};
                    return;
                };
                if (self.output_id == 0) self.output_id = slot.object_id;
                self.attachXdgOutput(slot) catch {};
                log.appendLine("wayland", "wl_output bound after hotplug name={} object_id={} (#241/#295)", .{ slot.global_name, slot.object_id });
            }
        }
    }

    /// #295 — `outputs` slot 조회. `.empty` = 빈 slot, `.global_name`/`.object_id`
    /// = 해당 키 매칭.
    const OutputSlotKey = union(enum) { empty, global_name: u32, object_id: u32 };
    fn findOutputSlot(self: *Client, key: OutputSlotKey) ?*OutputSlot {
        for (&self.outputs) |*slot| {
            switch (key) {
                .empty => if (slot.global_name == 0) return slot,
                .global_name => |n| if (slot.global_name != 0 and slot.global_name == n) return slot,
                .object_id => |id| if (slot.object_id != 0 and slot.object_id == id) return slot,
            }
        }
        return null;
    }

    /// #295 — 현재 layout/scale 계산 기준 output 의 object id.
    /// wl_surface.enter 로 확정된 output 최우선, 없으면 첫 bind output.
    fn basisOutputObjectId(self: *const Client) u32 {
        if (self.current_output_object_id != 0) return self.current_output_object_id;
        return self.output_id;
    }

    /// #241/#295 — `wl_registry.global_remove` (opcode 1). payload = 제거된
    /// global name (u32). 우리가 bind 한 wl_output 이 사라진 경우(모니터 분리 등):
    /// (1) output_topology_pending set — 이번 batch 의 layer-surface closed 를
    ///     quit 아닌 output 변화로 보게 함(판정은 main loop drain, batch-local).
    /// (2) 해당 slot clear. wl_output 은 v≤2 로 bind 해 release(v3) destructor 가
    ///     없으므로 proxy id 는 그냥 버린다(server 측 이미 소멸).
    ///     screen_width/height 는 대체 output 의 mode event 또는 재생성 surface 의
    ///     enter 가 갱신할 때까지 last-known 유지 — replug 전 transient fallback
    ///     layout 회피.
    /// (3) #295: 기준 output 이 제거됐으면 기준을 남은 첫 output 으로 fall back.
    fn handleRegistryGlobalRemove(self: *Client, payload: []const u8) void {
        if (payload.len < 4) return;
        const name = readU32(payload[0..4]);
        const slot = self.findOutputSlot(.{ .global_name = name }) orelse {
            log.appendLineVerbose("wayland", "registry global_remove name={} (not bound output) (#241)", .{name});
            return;
        };
        const removed_object_id = slot.object_id;
        if (slot.xdg_output_id != 0) self.sendNoArgs(slot.xdg_output_id, zxdg_output_v1_request_destroy) catch {};
        slot.* = .{};
        self.output_topology_pending = true;
        if (self.current_output_object_id == removed_object_id) self.current_output_object_id = 0;
        if (self.output_id == removed_object_id) {
            self.output_id = 0;
            for (&self.outputs) |*s| {
                if (s.object_id != 0) {
                    self.output_id = s.object_id;
                    break;
                }
            }
        }
        log.appendLine("wayland", "bound wl_output removed name={} object_id={} — slot cleared, topology_pending set (#241/#295)", .{ name, removed_object_id });
    }

    fn handleDisplayError(_: *Client, payload: []const u8) !void {
        if (payload.len < 12) return error.WaylandDisplayError;
        const object_id = readU32(payload[0..4]);
        const code = readU32(payload[4..8]);
        var p = Parser{ .buf = payload[8..] };
        const msg = p.readString() catch "(unparseable)";
        log.appendLine("wayland", "protocol error object={} code={} message={s}", .{ object_id, code, msg });
        return error.WaylandDisplayError;
    }

    /// #510 — 기동 hotkey 획득 실패 한 건. 문자열을 struct 안 고정 버퍼에 복사해 두므로
    /// 기록 시점의 임시 버퍼가 사라져도 안전하다 (`self` 에 값으로 들어간다).
    const HotkeyClaimFailure = struct {
        /// 등록 상대 — `messages.hotkey_owner_*` 중 하나 (정적 문자열).
        owner: []const u8,
        reason_buf: [256]u8,
        reason_len: usize,

        fn reason(self: *const HotkeyClaimFailure) []const u8 {
            return self.reason_buf[0..self.reason_len];
        }
    };

    /// #510 — hotkey 를 못 잡았다고 기록한다. 실제 안내 · 종료는
    /// `fatalIfHotkeyClaimFailed` 가 한다 (이유는 `hotkey_claim_failure` 주석).
    ///
    /// **첫 실패만 남긴다.** 한 인스턴스가 상대를 여럿 갖는 경우가 없어서 (데스크톱 하나당
    /// 등록 경로 하나) 실제로는 한 번만 불리지만, 덮어쓰면 나중 것이 이기는 규칙이 조용히
    /// 생기므로 명시한다.
    fn recordHotkeyClaimFailure(self: *Client, owner: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.hotkey_claim_failure != null) return;
        var failure: HotkeyClaimFailure = .{ .owner = owner, .reason_buf = undefined, .reason_len = 0 };
        const text = std.mem.print(&failure.reason_buf, fmt, args) catch blk: {
            const fallback = messages.hotkey_reason_taken_unnamed_msg;
            const n = @min(fallback.len, failure.reason_buf.len);
            @memcpy(failure.reason_buf[0..n], fallback[0..n]);
            break :blk failure.reason_buf[0..n];
        };
        failure.reason_len = text.len;
        self.hotkey_claim_failure = failure;
        log.appendLine("hotkey", "claim failed: owner={s} — {s}", .{ owner, failure.reason() });
    }

    /// #510 — 등록 상대가 **이미 그 조합을 다른 동작에 쓰고 있는지** 확인한다.
    ///
    /// KDE 와 sway 는 여기 없다 — 그쪽은 등록 자체가 답을 준다 (KDE 는 `claimKey` 의 4 단
    /// 검사, sway 는 IPC 응답). 나머지는 등록이 fire-and-forget 이라 **쓰기 전에 읽어야만**
    /// 안다. 자세한 근거는 `shortcut_sync/linux.zig` 의 같은 이름 절 주석에 있다.
    ///
    /// **판정에 실패하면 (도구 없음 · 파일 못 읽음) 조용히 넘어간다.** 못 봤다는 것이
    /// 충돌했다는 뜻은 아니고, 잘못된 fatal 은 멀쩡한 환경에서 앱을 못 뜨게 한다.
    fn checkCompositorHotkeyOwner(self: *Client) void {
        if (self.hotkey_claim_failure != null) return;

        var desc_buf: [shortcut_sync_linux.foreign_binding_desc_max]u8 = undefined;

        if (currentDesktopContains(self.rt, "hyprland")) {
            const found = shortcut_sync_linux.hyprlandForeignBinding(
                self.rt,
                self.allocator,
                self.config.hotkey,
                &desc_buf,
            ) catch |err| {
                log.appendLine("hyprland", "hotkey owner check skipped: {s}", .{@errorName(err)});
                return;
            };
            if (found) |desc| {
                self.recordHotkeyClaimFailure(
                    messages.hotkey_owner_hyprland,
                    messages.hotkey_reason_taken_by_format,
                    .{desc},
                );
            }
            return;
        }

        if (cosmicCompositor(self.rt)) {
            const found = shortcut_sync_linux.cosmicForeignBinding(
                self.rt,
                self.allocator,
                self.config.hotkey,
                &desc_buf,
            ) catch |err| {
                log.appendLine("cosmic", "hotkey owner check skipped: {s}", .{@errorName(err)});
                return;
            };
            if (found) |desc| {
                self.recordHotkeyClaimFailure(
                    messages.hotkey_owner_cosmic,
                    messages.hotkey_reason_taken_by_format,
                    .{desc},
                );
            }
            return;
        }

        // GNOME · Cinnamon — extension 이 `grab_accelerator` / `addHotKey` 로 셸 안에서
        // 이미 판정한 결과를 읽는다. 여기서 직접 물을 수 없는 이유는 **셸 안에서만 답이
        // 나오기 때문**이고, 그 결과가 worker 보다 먼저 확정되는 것까지 포함해 자세한
        // 사정은 `paths.instanceHotkeyStatePath` 주석에 있다.
        switch (self.shell_extension_status) {
            .not_applicable => return,
            .inactive => |owner| {
                self.shell_extension_required = owner;
                return;
            },
            // 확장의 응답은 다시 로그인하기 전에는 오지 않으니 기다리지 않는다.
            .relogin_required => |relogin| {
                self.shell_extension_relogin = relogin;
                return;
            },
            .active => |owner| switch (gsettings_hotkey.waitForShellExtensionHotkeyState(
                self.rt,
                self.allocator,
                instance_context.requireWorkerIndex(),
            )) {
                .unavailable => self.shell_extension_required = owner,
                .ok => {},
                .failed => self.recordHotkeyClaimFailure(
                    if (owner == .cinnamon) messages.hotkey_owner_cinnamon else messages.hotkey_owner_gnome_shell,
                    "{s}",
                    .{messages.hotkey_reason_grab_refused_msg},
                ),
            },
        }
    }

    /// #510 — 기록된 hotkey 획득 실패를 안내하고 종료한다. **세 platform 공통 정책**
    /// (못 잡으면 멈춘다) 의 Linux 쪽 구현이고, Windows 의 `window.registerGlobalHotkey`
    /// · macOS 의 `showPermDialogTrampoline` 과 같은 자리다.
    ///
    /// 호출 시점은 shell · font 검증과 같은 구간이다 — Wayland globals + keyboard 가
    /// 준비돼 overlay 를 그릴 수 있고, 첫 탭 PTY 를 아직 안 띄웠다.
    fn fatalIfHotkeyClaimFailed(self: *Client) void {
        if (self.shell_extension_relogin) |relogin| {
            var msg_buf: [512]u8 = undefined;
            const desktop = relogin.owner.displayName();
            const msg = std.mem.print(&msg_buf, messages.linux_shell_extension_relogin_format, .{
                if (relogin.updated) "updated" else "installed", desktop, desktop,
            }) catch messages.linux_shell_extension_relogin_fallback_msg;
            log.userFacing("fatal", msg);
            self.runFatalDialog(messages.linux_shell_extension_relogin_title, msg);
            std.process.exit(1);
        }
        if (self.shell_extension_required) |owner| {
            var msg_buf: [1536]u8 = undefined;
            const msg = std.mem.print(&msg_buf, messages.linux_shell_extension_required_format, .{
                owner.displayName(),
            }) catch messages.linux_shell_extension_required_fallback_msg;
            log.userFacing("fatal", msg);
            self.runFatalDialog(messages.linux_shell_extension_required_title, msg);
            std.process.exit(1);
        }
        const failure = self.hotkey_claim_failure orelse return;

        var key_buf: [64]u8 = undefined;
        const key = config_mod.hotkeyDisplay(&key_buf, self.config.hotkey);

        // 경로는 **진짜 allocator** 로 얻는다. `paths.configPath` 는 `rt.envAlloc` 를
        // 거치고 그 함수는 조회 한 번에 환경 전체를 할당하므로 (zig 0.16 `Environ.getAlloc`
        // → `createMap`), 작은 고정 버퍼로는 항상 `OutOfMemory` 가 되어 경로 대신
        // `(unknown)` 이 나온다.
        const cfg_path = paths.configPath(self.rt, self.allocator) catch null;
        defer if (cfg_path) |p| self.allocator.free(p);

        var msg_buf: [2048]u8 = undefined;
        const msg = std.mem.print(&msg_buf, messages.linux_hotkey_failed_format, .{
            key,
            failure.owner,
            failure.reason(),
            cfg_path orelse messages.unknown_path_msg,
        }) catch messages.linux_hotkey_failed_fallback_msg;

        // overlay 를 못 띄우는 환경 (headless 등) 에서도 원인이 남게 stderr + log 를 먼저.
        log.userFacing("fatal", msg);
        self.runFatalDialog(messages.linux_hotkey_failed_title, msg);
        std.process.exit(1);
    }

    /// #244 — KDE Plasma에서만 session bus에 연결해 KGlobalAccel에 direct
    /// 등록한다. 다른 desktop은 launcher/extension/compositor가 `--toggle N`
    /// IPC를 호출하므로 worker에서 D-Bus hotkey client를 만들지 않는다.
    /// #510 — 연결 · 등록 실패는 **기동을 멈춘다.** 예전에는 로그만 남기고 hotkey 없이
    /// 계속 돌았는데, KDE 는 Linux 에서 유일하게 "남이 그 키를 쥐고 있다" 를 아는 경로라
    /// (`claimKey` 의 사전 조회 → 사용자 확인 → 인수 → 사후 검증) 그 앎을 버리는 것이
    /// 아까웠다. 실제 안내 · 종료는 `fatalIfHotkeyClaimFailed` 가 나중에 한다 — 여기서는
    /// overlay 를 아직 못 그린다 (`hotkey_claim_failure` 주석).
    fn tryConnectKGlobalAccel(self: *Client, keysym: u32, modifiers: u32, codepoint: ?u21) void {
        if (!kglobalaccel.isCurrentDesktop(self.rt)) return;
        const session = dbus.SessionBus.connect() catch |err| {
            self.recordHotkeyClaimFailure(
                messages.hotkey_owner_kglobalaccel,
                messages.hotkey_reason_backend_failed_format,
                .{@errorName(err)},
            );
            return;
        };
        self.dbus_session = session;
        // #770 — main loop 가 무한히 잘 수 있게 D-Bus 를 watch 로 잇는다 (`dbus.WatchSet`).
        self.dbus_watches_installed = self.dbus_watches.install(&self.dbus_session.?);
        if (!self.dbus_watches_installed) {
            log.appendLine("dbus", "watch functions not installed — polling D-Bus every {d} ms", .{frame_poll_ms});
        }
        // direct 등록이 성공한 뒤에만 auto_start_hidden가 surface 생성을 미룬다.
        kglobalaccel.cleanupLegacyIdentity(self.rt, &self.dbus_session.?);
        const client = kglobalaccel.Client.create(
            self.rt,
            self.allocator,
            &self.dbus_session.?,
            keysym,
            modifiers,
            codepoint,
            onKGlobalAccelPressed,
            self,
        ) catch |err| {
            // #510 — **인수 거절은 실패가 아니라 사용자의 선택이다.** 일반 경로로 흘리면
            // 본문에 `KGlobalAccelTakeoverDeclined` 라는 내부 이름이 찍히고 (실측), 무엇을
            // 해야 하는지도 안 보인다. 상대 이름을 아는 `claimKey` 가 남겨 둔 값을 써서
            // "누가 쥐고 있으니 거기서 풀거나 다른 조합을 골라라" 로 바꾼다.
            if (err == error.KGlobalAccelTakeoverDeclined) {
                if (kglobalaccel.lastConflictOwner()) |owner| {
                    self.recordHotkeyClaimFailure(
                        messages.hotkey_owner_kglobalaccel,
                        messages.hotkey_reason_takeover_declined_format,
                        .{owner},
                    );
                } else {
                    self.recordHotkeyClaimFailure(
                        messages.hotkey_owner_kglobalaccel,
                        "{s}",
                        .{messages.hotkey_reason_takeover_declined_msg},
                    );
                }
                return;
            }
            self.recordHotkeyClaimFailure(
                messages.hotkey_owner_kglobalaccel,
                messages.hotkey_reason_backend_failed_format,
                .{@errorName(err)},
            );
            return;
        };
        self.kglobalaccel_client = client;
    }

    /// main loop 매 iteration 마다 D-Bus message를 dispatch.
    /// `read_write_dispatch(conn, 0)` 는 socket 의 pending data read + 누적된
    /// message dispatch (filter callback 호출 포함) + 0 timeout 이라 즉시 반환.
    /// #770 — 바퀴를 깨우는 것은 `dbus.WatchSet` 이 `poll` 에 넣은 watch 다 (문서가 정한
    /// main loop 통합). 그 바퀴에 여기서 읽고 큐를 다 비운다 (`dispatchAll`).
    fn dispatchDbusMessages(self: *Client) void {
        if (self.dbus_session) |*bus| {
            const r = bus.api.read_write_dispatch(bus.conn, 0);
            // r == 0 은 connection disconnected — fatal 아니지만 KDE hotkey 더 안 옴.
            if (r == 0) {
                log.appendLine("dbus", "connection disconnected — KDE hotkey routing stopped", .{});
            } else {
                // #770 — main loop 가 다시 잠들기 전에 받은 메시지를 다 처리한다. 이미 읽어 둔
                // 메시지는 fd 를 다시 깨우지 않는다.
                bus.dispatchAll();
            }
        }
        if (self.kglobalaccel_client) |client| {
            // #496 1-c · #760 — keymap 으로 푼 hotkey (위치 표기 · Shift+기호) 는 config 값을
            // 그대로 넘기면 안 맞는다. 우리가 풀어 둔 값을 준다.
            if (self.kdeNeedsKeymap()) {
                client.drainOwnerRestart(self.kde_keymap_keysym, self.kde_keymap_modifiers, self.keyboard.keysymToUtf32(self.kde_keymap_keysym));
            } else {
                client.drainOwnerRestart(self.config.hotkey.keysym, self.config.hotkey.modifiers, null);
            }
        }
        if (self.kglobalaccel_toggle_pending) {
            self.kglobalaccel_toggle_pending = false;
            self.handleActivatedToggle() catch |err| {
                log.appendLine("kglobalaccel", "toggle failed: {s}", .{@errorName(err)});
            };
        }
    }

    /// #496 1-c — 위치 표기 hotkey 가 **지금 layout 에서** 내는 keysym.
    ///
    /// KDE 와 COSMIC 은 자리를 받지 못하고 글자만 받으므로, 그 자리를 눌렀을 때 실제로
    /// 나오는 글자로 등록한다. AZERTY 에서 `[Backquote]` 는 `twosuperior` 가 된다 —
    /// #484 가 요청한 그 키다.
    fn positionHotkeyKeysym(self: *Client) ?u32 {
        const code = self.config.hotkey.code orelse return null;
        return self.keyboard.keysymAtEvdev(physical_key.evdev(code));
    }

    /// #496 1-c — **dead keysym 은 글자로 넘길 수 없다.**
    ///
    /// KDE 실측에서 `Qt::Key_Dead_Circumflex` 를 주니 엉뚱한 문자 (`ោ`) 로 적혔다.
    /// 독일어 자판의 `[Backquote]` 자리가 `dead_circumflex` 라 실제로 닿는 경로다
    /// (`xkbcli compile-keymap --layout de` 의 `<TLDE>`). 자리를 그대로 받는 경로
    /// (sway · Hyprland · GNOME) 는 해당이 없다 — 거기엔 글자가 끼지 않는다.
    ///
    /// 범위는 `xkbcommon-keysyms.h` 의 `XKB_KEY_dead_*` 다.
    fn isDeadKeysym(keysym: u32) bool {
        return keysym >= 0xfe50 and keysym <= 0xfe93;
    }

    /// #496 1-c — 위치 표기 hotkey 를 COSMIC 의 RON 에 쓴다 (`keyboard ready` 직후).
    ///
    /// launcher 가 이 인스턴스의 항목을 건너뛰고 기존 줄을 남겨 두므로
    /// (`shortcut_sync/linux.zig` 의 `cosmicDeferredToWorker`), 여기서 쓰지 않으면
    /// 항목이 없거나 낡은 채로 남는다.
    fn writeCosmicPositionHotkey(self: *Client) void {
        if (self.config.hotkey.code == null) return;
        if (!cosmicCompositor(self.rt)) return;
        const keysym = self.positionHotkeyKeysym() orelse {
            log.appendLine("cosmic", "position hotkey unresolved -- keymap has no keysym at that spot", .{});
            return;
        };
        if (isDeadKeysym(keysym)) {
            // **직전 등록을 거둔다.** KDE 의 같은 자리 (`drainKdeLayoutChange`) 와 짝이다 —
            // 남겨 두면 옛 layout 의 글자가 COSMIC 단축키 목록에 죽은 항목으로 남는다
            // (실기: fr → de 로 바꾸니 `key: "twosuperior"` 가 그대로 남았다).
            //
            // `cosmic_position_keysym` 을 보지 않고 항상 부르는 이유는 **부팅 경로** 때문이다.
            // 그 값은 매 실행 0 에서 시작하는데 RON 은 파일이라 지난 실행의 줄이 남아 있다.
            // dead key layout 에서 tildaz 를 켜면 여기가 유일한 정리 시점이다. 실제 쓰기는
            // `writeFileIfChanged` 가 거르므로 keymap 이벤트마다 파일이 바뀌지는 않는다.
            self.cosmic_position_keysym = 0;
            shortcut_sync_linux.removeCosmicPositionEntry(
                self.rt,
                self.allocator,
                instance_context.requireWorkerIndex(),
            ) catch |err| {
                log.appendLine("cosmic", "position hotkey entry removal failed: {s}", .{@errorName(err)});
            };
            log.appendLine("cosmic", "position hotkey is a dead key on this layout -- not registered (use a function key)", .{});
            return;
        }
        if (keysym == self.cosmic_position_keysym) return;
        var name_buf: [64]u8 = undefined;
        const name = self.keyboard.keysymName(keysym, &name_buf) orelse {
            log.appendLine("cosmic", "position hotkey keysym 0x{x} has no xkb name -- not registered", .{keysym});
            return;
        };
        shortcut_sync_linux.writeCosmicPositionEntry(
            self.rt,
            self.allocator,
            instance_context.requireWorkerIndex(),
            name,
            self.config.hotkey.modifiers,
        ) catch |err| {
            log.appendLine("cosmic", "position hotkey entry write failed: {s}", .{@errorName(err)});
            return;
        };
        self.cosmic_position_keysym = keysym;
    }

    /// #760 — KDE 에 등록하려면 keymap 이 필요한 hotkey 인가. 위치 표기 (`[KeyW]`, #496 1-c) 와
    /// **Shift + 기호 · 숫자** (`ctrl+shift+]`) 다.
    ///
    /// KDE 는 Shift 를 글자에 접어 본다. `Ctrl+Shift+]` 로 등록하면 실제 키를 눌러도 안 맞고,
    /// `Ctrl+}` 로 등록해야 맞았다 (2026-10-18 KDE Plasma 실측 — `dbus-monitor` 의
    /// `globalShortcutPressed`). 같은 측정에서 sway · Hyprland · GNOME · Cinnamon · COSMIC ·
    /// Windows · macOS 는 그대로 맞아서 보정은 KDE 등록에만 둔다 (#760 3단계 댓글). 글자 키
    /// (`ctrl+shift+t`) 는 Qt 도 Shift 를 따로 쳐서 보정하지 않는다 — 알파벳은 Qt 키가 대문자
    /// 하나라 접을 것이 없다.
    fn kdeNeedsKeymap(self: *const Client) bool {
        if (self.config.hotkey.code != null) return true;
        if ((self.config.hotkey.modifiers & config_mod.Hotkey.MOD_SHIFT) == 0) return false;
        const k = self.config.hotkey.keysym;
        const printable = k >= 0x21 and k <= 0x7e;
        const letter = (k >= 'a' and k <= 'z') or (k >= 'A' and k <= 'Z');
        return printable and !letter;
    }

    const KdeRegistration = struct { keysym: u32, modifiers: u32 };

    /// #760 — `kdeNeedsKeymap` 인 hotkey 를 **지금 layout** 으로 풀어 KDE 에 등록할 값.
    /// 위치 표기는 그 자리가 내는 글자 (#496 1-c), Shift + 기호 · 숫자는 그 키를 Shift 로 누른
    /// 글자에서 Shift 를 뺀 것이다 (US 의 `ctrl+shift+]` → `Ctrl+}`). null 은 풀 수 없다는 뜻이다.
    fn kdeKeymapRegistration(self: *Client) ?KdeRegistration {
        if (self.config.hotkey.code != null) {
            const keysym = self.positionHotkeyKeysym() orelse return null;
            return .{ .keysym = keysym, .modifiers = self.config.hotkey.modifiers };
        }
        const shifted = self.keyboard.shiftedKeysymFor(self.config.hotkey.keysym) orelse return null;
        return .{ .keysym = shifted, .modifiers = self.config.hotkey.modifiers & ~config_mod.Hotkey.MOD_SHIFT };
    }

    /// #496 1-c · #760 — keymap 이 필요한 hotkey 를 KDE 에 등록한다 (`keyboard ready` 직후).
    fn registerKdeKeymapHotkey(self: *Client) void {
        if (!self.kdeNeedsKeymap()) return;
        if (!kglobalaccel.isCurrentDesktop(self.rt)) return;
        const reg = self.kdeKeymapRegistration() orelse {
            if (self.config.hotkey.code != null) {
                log.appendLine("kglobalaccel", "position hotkey unresolved -- keymap has no keysym at that spot, hotkey disabled", .{});
                return;
            }
            // Shift 단계를 못 찾으면 (그 글자를 기본 단계로 내는 키가 이 배열에 없다) 적힌 대로
            // 등록한다. 보정 전과 같은 동작이다.
            log.appendLine("kglobalaccel", "shifted symbol hotkey -- no shifted keysym on this layout, registered as written", .{});
            self.kde_keymap_keysym = self.config.hotkey.keysym;
            self.kde_keymap_modifiers = self.config.hotkey.modifiers;
            self.tryConnectKGlobalAccel(self.config.hotkey.keysym, self.config.hotkey.modifiers, null);
            return;
        };
        if (isDeadKeysym(reg.keysym)) {
            log.appendLine("kglobalaccel", "position hotkey is a dead key on this layout -- not registered (use a function key)", .{});
            return;
        }
        if (self.config.hotkey.code == null) {
            log.appendLine("kglobalaccel", "shifted symbol hotkey -- registering keysym=0x{x} without Shift (KDE folds Shift into the character)", .{reg.keysym});
        }
        self.kde_keymap_keysym = reg.keysym;
        self.kde_keymap_modifiers = reg.modifiers;
        self.tryConnectKGlobalAccel(reg.keysym, reg.modifiers, self.keyboard.keysymToUtf32(reg.keysym));
    }

    /// #496 1-c — KDE 가 D-Bus 로 알려 준 layout 전환을 처리한다.
    ///
    /// **포커스가 없어도 온다는 것이 이 경로의 전부다.** Wayland 의 group 전환은 포커스한
    /// client 에게만 가는데 드롭다운은 대개 숨어 있고, 그때 layout 을 바꾸면 hotkey 가 옛
    /// 글자로 남아 **창을 부를 수단이 사라진다** (실기 확인).
    ///
    /// `active_group` 을 여기서 직접 세우는 이유도 같다 — `wl_keyboard.modifiers` 가 오지
    /// 않았으므로 그 값이 낡아 있고, 그대로 조회하면 옛 글자를 다시 등록한다. KDE 의
    /// layout index 가 곧 xkb group 이라 그 자리에 쓸 수 있다.
    fn drainKdeLayoutChange(self: *Client) void {
        const client = self.kglobalaccel_client orelse return;
        const index = client.takeLayoutChange() orelse return;
        if (!self.kdeNeedsKeymap()) return;
        self.keyboard.active_group = index;
        self.refreshKdeKeymapHotkey();
    }

    /// #496 1-c — layout 이 바뀌면 그 자리가 내는 글자도 바뀌므로 다시 등록한다.
    ///
    /// 자리를 그대로 받는 경로 (sway `bindcode`) 는 이것이 필요 없다 — 한 번 고정하면
    /// 끝이다. KDE 는 글자만 받아서 따라다녀야 한다.
    /// #760 — Shift + 기호 · 숫자도 같다. 그 키를 Shift 로 누른 글자가 배열마다 다르다.
    fn refreshKdeKeymapHotkey(self: *Client) void {
        const client = self.kglobalaccel_client orelse return;
        if (!self.kdeNeedsKeymap()) return;
        const reg = self.kdeKeymapRegistration() orelse return;
        const keysym = reg.keysym;
        if (keysym == self.kde_keymap_keysym and reg.modifiers == self.kde_keymap_modifiers) return;
        self.kde_keymap_keysym = keysym;
        self.kde_keymap_modifiers = reg.modifiers;
        // **가드가 여기에도 있어야 한다.** 처음엔 등록 경로에만 뒀는데, 실기에서 독일어로
        // 전환하니 dead key 가 그대로 `rebind` 로 흘러 일반 실패
        // (`KGlobalAccelUnsupportedKey`) 로 끝났다 — 결과는 "등록 안 됨" 으로 같지만
        // 원인이 로그에 남지 않아 진단이 어렵다 (#496 1-c 검증).
        if (isDeadKeysym(keysym)) {
            // 직전 등록을 거둔다. 남겨 두면 옛 layout 의 글자가 KDE 단축키 목록에 죽은
            // 항목으로 남는다 (실기에서 독일어로 바꾼 뒤 `Ctrl+Ё` 가 그대로 남았다).
            client.unbind();
            log.appendLine("kglobalaccel", "layout changed -- position is a dead key now, hotkey unregistered", .{});
            return;
        }
        client.rebind(keysym, reg.modifiers, self.keyboard.keysymToUtf32(keysym));
    }

    fn onKGlobalAccelPressed(user_data: ?*anyopaque, timestamp: i64) void {
        const self: *Client = @ptrCast(@alignCast(user_data.?));
        log.appendLineVerbose("kglobalaccel", "globalShortcutPressed received timestamp={}", .{timestamp});
        self.kglobalaccel_toggle_pending = true;
    }

    /// surface visibility flip. mac `toggleWindow` 동등 — hide 시점에
    /// `commitPendingInput` (preedit 보존). show 는 `mapped=false`
    /// + `requestRedraw` 로 maybeRedraw 가 buffer 다시 attach (자연 re-map).
    ///
    /// hide / show — wl_surface + layer_surface (또는 xdg_toplevel + xdg_surface)
    /// 둘 다 destroy / recreate.
    ///
    /// 배경:
    /// - [wlr-layer-shell spec](https://wayland.app/protocols/wlr-layer-shell-unstable-v1)
    ///   는 "perform a commit without any buffer attached, waiting for a
    ///   configure event" 로 re-map 가능하다고 명시.
    /// - KDE Plasma 6.6.5 시연에서 그 sequence
    ///   가 동작 안 함 — `commit only` 후 compositor 가 configure event 안 보냄.
    ///   KWin 의 wlr-layer-shell impl 이 spec 의 commit-only re-map 안 따르는
    ///   것으로 보임. 검증된 reference (wlroots compositor: Sway / Hyprland)
    ///   환경에선 commit-only re-map 동작 가능.
    /// - [wayland-book](https://wayland-book.com/) 의 "Destroying the role
    ///   object does not remove the role from the wl_surface" 에 따라, role
    ///   object (layer_surface) 만 destroy 후 같은 wl_surface 에 new role
    ///   부여는 protocol error 가능 — wl_surface 도 destroy + recreate 필수.
    ///
    /// → 모든 compositor 일관 동작 위해 destroy + recreate 정공 채택.
    ///
    /// #929 — hotkey 의 진입점. 보이는데 포커스가 없는 창은 숨기지 않고 앞으로 가져온다 (KWin · cosmic-comp). GNOME ·
    /// Cinnamon 은 확장이 같은 일을 하고, 나머지는 창이 늘 위에 있어 숨긴다.
    fn handleActivatedToggle(self: *Client) !void {
        if (self.hotkeyRaises()) {
            log.logToggleRaise();
            if (self.plasma_surface_id != 0) return self.raisePlacedToplevel();
            // 이미 포커스가 있으면 (바깥 앱을 띄우며 비켜 준 직후, #655) 층만 올린다.
            return self.raiseMainLayer(self.last_keyboard_focus_surface_id != self.surface_id);
        }
        return self.toggleVisible();
    }

    /// #932 — KWin 의 일반 창을 앞으로 가져온다. **새 창을 띄우고 옛 창을 없앤다**
    /// (`swapMainSurfaceSeamless` — 새 창이 그려진 뒤에 옛 창을 없애 빈 순간이 없다).
    ///
    /// 떠 있는 창을 그대로 활성화하지 않는 이유는 가상 데스크톱이다. 일반 창은 뜬 데스크톱에만
    /// 있고, KWin 은 다른 데스크톱의 창을 활성화하면 기본 설정에서 **그 데스크톱으로 화면을 넘긴다**
    /// (`Workspace::activateWindow` 의 `SwitchToOtherDesktop`). 새 창은 지금 데스크톱 · 커서가 있는
    /// 모니터에 뜬다 — 같은 데스크톱에서 뒤에 있었든 다른 데스크톱에 있었든 결과가 같다.
    /// 포커스는 새 창의 첫 그림이 나간 뒤에 요청한다 (`requestPlacedFocus`).
    ///
    /// hotkey 는 이벤트 처리 밖에서 온다 (toggle 소켓 · D-Bus) — 여기서 바로 바꿔도 된다. D-Bus 로
    /// 온 hotkey 는 main loop 의 `drainOutputRecreate` 보다 뒤라, 예약만 하면 다음 사건까지 밀린다.
    fn raisePlacedToplevel(self: *Client) void {
        // 출력이 하나도 없으면 만들지 않는다 (#859). 모니터가 돌아온 뒤 다시 누르면 된다.
        if (!self.hasBoundOutput()) {
            log.appendLine("toggle", "raise skipped — no output (#859)", .{});
            return;
        }
        self.show_timer = .start(self.rt);
        self.swapMainSurfaceSeamless();
    }

    fn hotkeyRaises(self: *Client) bool {
        if (self.surface_hidden or self.dialog.active()) return false;
        // 첫 창이 뜨는 중이면 `toggleVisible` 이 무시한다 (#760 · #790).
        if (self.pending_initial_show or self.initial_show_running or self.sessionAwaitsGrid()) return false;
        // 키보드가 없으면 포커스를 알 수 없다 — 예전처럼 숨긴다.
        if (self.keyboard_id == 0) return false;
        // #932 — KWin 의 일반 창은 포커스가 없으면 앞으로 가져온다. 다른 창 뒤에 있거나, 다른 가상
        // 데스크톱에 있거나, 사용자가 최소화했다.
        if (self.plasma_surface_id != 0) return self.last_keyboard_focus_surface_id != self.surface_id;
        if (!self.layerFollowsFocus()) return false;
        // 물러나 있으면 지금의 데스크톱 설정과 상관없이 앞으로 가져온다 (물러난 뒤에 설정을 바꿨을 수 있다).
        if (self.layer_yielded) return true;
        if (self.last_keyboard_focus_surface_id == self.surface_id) return false;
        return self.yieldsOnFocusLoss();
    }

    fn toggleVisible(self: *Client) !void {
        // #790 — `-size` 격자를 기다리는 중 (`sessionAwaitsGrid`) 도 첫 창이 뜨는 중이다. 아래
        // `session == null` 갈래가 그 상태를 숨김 시작의 첫 show 로 읽어 `showInitialWindow` 를 한 번
        // 더 타지 않게 막는다.
        if (self.pending_initial_show or self.initial_show_running or self.sessionAwaitsGrid()) {
            log.appendLineVerbose("toggle", "ignored — the first window is still coming up (#760)", .{});
            return;
        }
        // #877 — 스스로 최소화한 창은 앱이 되살릴 수 없다 (xdg-shell 에 그 요청이 없다). 확장의
        // hotkey 가 되살린다. 여기서 다시 숨김으로 가면 이미 숨은 창에 같은 요청을 또 보낼 뿐이다.
        if (self.self_minimized) {
            log.appendLine("toggle", "show skipped — the window is minimized; the shell extension's hotkey restores it (#877)", .{});
            return;
        }
        if (self.surface_hidden) {
            // #859 — 출력이 하나도 없으면 보이지 않는다. layer-shell 의 보이기는 표면을 새로
            // 만들거나 다시 붙이는데, 출력 없이 만든 표면은 cosmic-comp 에서 출력이 돌아와도
            // 안 보인다 (`drainOutputRecreate` 주석). 숨긴 상태를 그대로 두어, 모니터가 돌아온 뒤
            // 단축키를 다시 누르면 보인다. mutter 도 출력이 없으면 창 이동을 건너뛴다
            // (`meta_window_idle_move_resize`). sway · xdg 경로는 이 자리를 안 탄다.
            if (self.layer_shell_id != 0 and !self.hasBoundOutput()) {
                log.appendLine("toggle", "show skipped — no output (#859)", .{});
                return;
            }
            // #801 — 숨은 채 다이얼로그 (host overlay) 가 떠 있었으면 터미널을 그 뒤에 띄우고
            // 다이얼로그를 앞에 둔다. 아래 갈래가 모두 여기서 끝나므로 `defer` 로 건다.
            defer if (dialog_mod.isOpen()) dialog_mod.bringToFront();
            log.logToggle(true);
            // #205 — show phase elapsed timer. hotkey activation → first frame.
            // configure handler / ensureSessionGrid / redraw 가 후속 호출에서
            // 발생하므로 그 site 에 별도 logShowElapsed.
            self.show_timer = .start(self.rt);
            self.surface_hidden = false;
            // 첫 show (auto_start_hidden=true 의 첫 hotkey activation) 면 세션도 surface 도
            // 아직 없으므로 보통 시작과 같은 `showInitialWindow`. 이후 hide/show cycle 은 unmap/remap
            // path (#205 — wl_surface + layer_surface 유지가 ~165ms → ~16ms 줄임,
            // KWin Bug 503121 의 kitty workaround pattern).
            // #454 — sway 는 surface 를 유지한 채 scratchpad 로 숨겼다. 그래서 show 도
            // 재생성이 아니라 scratchpad 에서 꺼내는 것이다 (`sway_ipc.showFromScratchpad`).
            // 첫 show (auto_start_hidden) 는 아직 surface 가 없으므로 아래 `showInitialWindow` 로 간다.
            if (self.is_sway and self.surface_id != 0) {
                // #454 — sway 는 scratchpad 로 옮기는 순간 fullscreen 을 해제한다 (실기
                // 확인 — hide 중 트리의 fullscreen_mode 가 0 으로 떨어짐). 앱의
                // fullscreen_mode 는 그대로이므로 show 때 같은 상태를 재적용해
                // hide/show 간 유지 (SPEC §2.8) 와 상태 동기화를 함께 지킨다.
                //
                // cover 는 **scratchpad show 보다 먼저** 상태를 세워야 맵 configure 가
                // 전체화면 크기로 온다 — show 후에 보내면 (xdg 든 IPC 든) 전환
                // 트랜잭션과 겹쳐 configure 가 유실된다. `fullscreenEnableIfSway` 주석.
                if (self.fullscreen_mode == .cover)
                    _ = sway_ipc.fullscreenEnableIfSway(self.rt, self.allocator);
                // cover 는 reposition 금지 — move 가 전체화면 컨테이너를 dock 위치로
                // 밀어낸다 (`showFromScratchpad` 주석). floating 저장 위치는 유지된다.
                _ = sway_ipc.showFromScratchpad(
                    self.rt,
                    self.allocator,
                    self.config,
                    self.fullscreen_mode != .cover,
                );
                // avoid 는 일반 배치 명령이라 전환 트랜잭션 문제가 없다 — show 후
                // 재적용이 실기에서 그대로 먹는다 (2차 재검증 [2]).
                if (self.fullscreen_mode == .avoid)
                    _ = sway_ipc.applyAvoidLayoutIfSway(self.rt, self.allocator);
                self.logShowElapsed("scratchpad show");
                log.appendLineVerbose("toggle", "show — scratchpad show (#454 sway)", .{});
                return;
            }
            if (self.session == null) {
                // auto_start_hidden 의 첫 show — 보통 시작과 같은 길 (`showInitialWindow` 주석). 이벤트
                // 처리 밖에서 띄운다 (`pending_initial_show` 주석).
                self.pending_initial_show = true;
            } else if (self.surface_id == 0) {
                try self.createShellObjects();
                self.logShowElapsed("createShellObjects (recreate)");
                log.appendLineVerbose("toggle", "show — recreated shell objects", .{});
            } else {
                try self.remapShellObjects();
                self.logShowElapsed("remapShellObjects");
                // per-toggle — verbose (#197 Option B, 3 플랫폼 공통 category "toggle").
                log.appendLineVerbose("toggle", "show — remapped shell objects (#205)", .{});
            }
            return;
        }
        // #801 — 다이얼로그가 떠 있으면 숨기지 않는다. 다이얼로그 펌프 (`runConfirmDialog`) 도
        // toggle 소켓 · kglobalaccel 을 돌려서 여기로 오고, 예전에는 터미널만 숨고 overlay 가 남았다.
        if (dialog_mod.isOpen()) {
            log.logToggleKeptForDialog();
            dialog_mod.bringToFront();
            return;
        }
        // hide 진입 — mac #175 동등 정책: preedit commit (cancel
        // 아님), 다음 show 때 사용자가 이어서 작업 가능.
        log.logToggle(false);
        self.commitPendingInput();
        // #329 — 열린 menu 는 hide 때 닫는다. global hotkey 로 show 했을 때
        // 이전 menu 가 남아 있지 않게 (transient overlay 는 복원 대상 아님).
        if (self.command_menu_open) self.closeCommandMenu();
        // hide/show 재표시는 **기본이 destroy/recreate** (다음 show 는 surface_id==0
        // → createShellObjects, 첫 show 와 동일 경로 = 모든 compositor 에서 동작).
        // 단 KWin 만 surface 재생성이 ~165ms 로 느려(Bug 503121) #205 의 unmap→remap
        // (wl_surface/layer_surface 유지) 워크어라운드를 쓴다 — 예외는 버그 있는 KWin
        // 한 곳뿐. (smithay/cosmic-comp 은 remap 미지원 #230, wlroots 는 recreate 도 빠름.)
        // 세션(PTY/shell)은 destroyShellObjects 가 안 건드림 → 재표시 후 그대로 유지.
        // #454 — sway 는 surface 를 **살려 둔 채** scratchpad 로 보낸다. destroy/recreate 로
        // 가면 xdg_toplevel 경로에서 창이 돌아오지 않는다 (`sway_ipc.hideToScratchpad`).
        if (self.is_sway) {
            _ = sway_ipc.hideToScratchpad(self.rt, self.allocator);
            self.surface_hidden = true;
            log.appendLineVerbose("toggle", "hide — moved to scratchpad (#454 sway)", .{});
            return;
        }
        // #877 — GNOME · Cinnamon 은 확장이 창을 최소화 · 복원으로 토글한다. 창을 없애면 확장이
        // 되살릴 창이 없어 hotkey 가 죽는다 (확장의 `_toggle` 은 창이 없으면 아무 일도 안 한다 —
        // nested GNOME 51.2 실측). 같은 방식으로 숨긴다. 메뉴의 Show / Hide 도 이 길이다.
        if (self.extensionTogglesWindow()) {
            try self.sendNoArgs(self.toplevel_id, xdg_toplevel_request_set_minimized);
            self.self_minimized = true;
            log.appendLineVerbose("toggle", "hide — asked the compositor to minimize (shell extension restores it, #877)", .{});
            return;
        }
        // #932 — 그 워크어라운드는 layer-shell 창의 것이다. 일반 창으로 놓는 세션은 창을 없앤다 —
        // 다음에 보일 때 그 순간의 가상 데스크톱 · 모니터 · 패널에 맞춰 새로 만든다. layer-shell 로
        // 물러선 창 (영역을 못 물은 한 번) 도 없애서, 다음에는 일반 창으로 뜰 기회를 준다.
        if (kwinCompositor(self.rt) and self.layer_surface_id != 0 and !self.prefersPlacedToplevel()) {
            try self.unmapShellObjects();
            self.surface_hidden = true;
            // per-toggle — verbose (#197 Option B, 3 플랫폼 공통 category "toggle").
            log.appendLineVerbose("toggle", "hide — unmapped shell objects (#205 KWin 503121 workaround)", .{});
            return;
        }
        // #932 — 일반 창은 다음에 보일 때 buffer 를 다시 쓴다.
        if (self.plasma_surface_id != 0) self.stashBuffersForNextShow();
        try self.destroyShellObjects();
        self.surface_hidden = true;
        log.appendLineVerbose("toggle", "hide — destroyed shell objects (recreate path)", .{});
    }

    /// #877 — 이 창의 보이기 · 숨기기를 셸 확장이 맡는가 (GNOME · Cinnamon 의 xdg-shell 경로).
    fn extensionTogglesWindow(self: *const Client) bool {
        return self.toplevel_id != 0 and self.shell_extension_status == .active;
    }

    /// #205 — kitty pattern hide: `wl_surface.attach(null) + commit`. wl_surface
    /// + layer_surface + buffer 모두 유지 — show 시 fresh surface mapping cost
    /// (~165ms) 회피. configure 다시 받아야 하므로 `configured=false` reset.
    ///
    /// active_buffer / retired_buffers 는 유지 — 다음 paint 가 재사용 가능.
    /// kitty 의 `swaps_disallowed=true` 와 동등 효과는 `surface_hidden=true` +
    /// `redraw()` 의 가드.
    fn unmapShellObjects(self: *Client) !void {
        self.layer_yielded = false; // 다시 보일 때는 앞에 뜬다 (#929)
        if (self.surface_id != 0) {
            // wl_surface.attach (opcode 1) — buffer=null (id 0) + x=0 + y=0.
            try self.sendArgs(self.surface_id, 1, &.{ 0, 0, 0 });
            // wl_surface.commit (opcode 6) — pending state (= null buffer) 적용.
            try self.sendNoArgs(self.surface_id, 6);
        }
        self.configured = false;
        self.mapped = false;
        // issue #196: 이전 frame callback 은 unmap 후 더 이상 fire 안 함.
        // 재 map 후 첫 attachAndCommit 가 새 frame request — reset 필수.
        self.frame_callback_id = 0;
        self.awaiting_frame = false;
        // #295 — unmap 하면 output 소속이 무효 (remap 시 새 enter 를 받는다). stale
        // entered flag 를 남기면 다른 output 으로 재소환해도 옛 basis 를 유지해
        // 폭/dims 가 안 바뀐다 (sway focus 이동 후 hide/show 실측). clear.
        for (&self.outputs) |*s| s.entered = false;
    }

    /// #205 — kitty pattern show: layer properties 재송신 + commit. KWin Bug
    /// 503121 workaround — KWin 의 wlr-layer-shell 이 "commit-only re-map"
    /// (= commit 만으로 configure 트리거) 미구현. set_anchor / set_size /
    /// set_exclusive_zone / set_margin / set_keyboard_interactivity 재송신
    /// → KWin 이 *state 변경* 으로 인식 → configure event 발신.
    ///
    /// Sway / Hyprland 등 wlroots 계열은 commit-only 만으로 충분하지만 redundant
    /// set_* 도 spec 가 명시 prohibit 안 함 + double-buffered 라 idempotent
    /// 효과 (compositor 가 pending state overwrite). kitty 가 모든 compositor
    /// 에 동일 path 적용 — compositor 분기 불필요.
    ///
    /// configure 도착 시 handler 가 `configured=true` set + `requestRedraw` —
    /// 다음 main loop redraw 가 active_buffer (유지된 것) 재 attach + commit.
    fn remapShellObjects(self: *Client) !void {
        if (self.layer_surface_id != 0) {
            try self.sendLayerSurfaceLayout(false);
        } else if (self.surface_id != 0) {
            // xdg-shell fallback (mutter 등) — set_* 같은 toplevel state 송신
            // 필요. 일단 commit 만 — 충분한지 검증 필요 (현재 xdg-shell 환경
            // 에서 unmap/remap 시연 안 됨).
            try self.sendNoArgs(self.surface_id, 6);
        }
    }

    /// wl_surface + role object (layer_surface 또는 xdg_toplevel+xdg_surface) +
    /// 모든 wl_buffer destroy. pending/active flag reset. hide path 의 핵심.
    fn destroyShellObjects(self: *Client) !void {
        self.layer_yielded = false; // 다시 보일 때는 앞에 뜬다 (#929)
        // 모든 buffer destroy + release. compositor 가 surface destroy 시 자체
        // 적으로 attach 해제하지만, 우리 wl_buffer object 는 직접 destroy.
        if (self.active_buffer) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            self.active_buffer = null;
        }
        for (self.retired_buffers.items) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        self.retired_buffers.clearRetainingCapacity();

        // layer_surface destroy (opcode 7).
        if (self.layer_surface_id != 0) {
            try self.sendNoArgs(self.layer_surface_id, zwlr_layer_surface_v1_request_destroy);
            self.layer_surface_id = 0;
        }
        // xdg_toplevel.destroy (opcode 0) + xdg_surface.destroy (opcode 0) —
        // layer-shell fallback path (mutter 등 GNOME).
        if (self.toplevel_id != 0) {
            try self.sendNoArgs(self.toplevel_id, 0);
            self.toplevel_id = 0;
        }
        if (self.xdg_surface_id != 0) {
            try self.sendNoArgs(self.xdg_surface_id, 0);
            self.xdg_surface_id = 0;
        }
        // #932 — plasma surface 도 wl_surface 에 붙은 객체라 그보다 먼저 놓는다.
        if (self.plasma_surface_id != 0) {
            try self.sendNoArgs(self.plasma_surface_id, org_kde_plasma_surface_request_destroy);
            self.plasma_surface_id = 0;
            // #295 — 표면이 없어지면 모니터 소속도 무효다. 남겨 두면 다른 모니터에 다시 띄워도 옛
            // 모니터를 기준으로 삼는다 (다이얼로그 크기 · 주사율 로그). KWin 의 layer-shell 창은
            // 숨길 때 `unmapShellObjects` 가 같은 일을 했다 — 일반 창은 숨길 때 이 길로 온다.
            for (&self.outputs) |*s| s.entered = false;
        }
        self.placed_focus_pending = false; // 그 창의 frame callback 은 이제 오지 않는다
        // fractional scaling — viewport + fractional_scale_v1 destroy. surface
        // 보다 먼저 destroy (둘 다 surface 의 extension 이라 surface 보다 nested).
        if (self.viewport_id != 0) {
            try self.sendNoArgs(self.viewport_id, wp_viewport_request_destroy);
            self.viewport_id = 0;
        }
        if (self.fractional_scale_id != 0) {
            try self.sendNoArgs(self.fractional_scale_id, wp_fractional_scale_v1_request_destroy);
            self.fractional_scale_id = 0;
        }
        // wl_surface destroy (opcode 0).
        if (self.surface_id != 0) {
            try self.sendNoArgs(self.surface_id, 0);
            self.surface_id = 0;
        }

        self.mapped = false;
        self.configured = false;
        // #351 — 이 surface 의 초기 안전 configure 는 이제 오지 않는다 (surface destroy).
        // 남겨두면 다음 surface 의 첫 실제 layout 송신이 보류 조건에 걸린다.
        self.initial_safe_pending = false;
        // issue #196: surface destroy → 이전 frame callback 은 더 이상 fire
        // 안 함 (surface 가 사라졌으니 compositor 가 callback 발신 안 함).
        // 재생성 (show) 후 첫 redraw 가 막히지 않도록 reset.
        self.frame_callback_id = 0;
        self.awaiting_frame = false;
    }

    fn dialogViewportPhysicalSize(self: *const Client) dialog_layout.Size {
        return .{
            .w = if (self.screen_width > 0) self.screen_width else screen_fallback_width,
            .h = if (self.screen_height > 0) self.screen_height else screen_fallback_height,
        };
    }

    fn dialogLayoutKind(kind: DialogOverlay.Kind) dialog_layout.Kind {
        return switch (kind) {
            .none, .info => .info,
            .about => .about,
            .confirm => .confirm,
            .prompt => .prompt,
        };
    }

    /// #655 — 두 번째 버튼 자리의 글자. 없으면 `null` (표준 `Cancel`). 그리기와 배치가 같은 값을 쓴다 (#872).
    fn dialogSecondaryLabel(self: *const Client) ?[]const u8 {
        return if (self.dialog.secondary_len > 0) self.dialog.secondary_buf[0..self.dialog.secondary_len] else null;
    }

    fn computeCurrentDialogLayout(self: *const Client) dialog_layout.Layout {
        const viewport = self.dialogViewportPhysicalSize();
        return self.renderer.computeDialogLayout(
            self.dialog.title(),
            self.dialog.message(),
            dialogLayoutKind(self.dialog.kind),
            self.dialogSecondaryLabel(),
            viewport.w,
            viewport.h,
        );
    }

    /// 배치 결과를 그리기 상태로 옮긴다. 두 계산 경로 (`compute` · `computeForSurface`) 가
    /// 같은 필드를 옮겨야 해서 한 곳에 둔다 — 필드가 늘 때 한쪽만 고치는 일이 없게.
    fn storeDialogLayout(self: *Client, layout: dialog_layout.Layout) void {
        self.dialog.wrap_width = layout.wrap_width;
        self.dialog.status_wrap_width = layout.status_wrap_width;
        self.dialog.message_rows = layout.message_rows;
        self.dialog.visible_message_rows = layout.visible_message_rows;
        self.dialog.message_scroll_max = layout.message_scroll_max;
        self.dialog.message_scroll_row = @min(self.dialog.message_scroll_row, layout.message_scroll_max);
        self.dialog.show_icon = layout.show_icon;
        self.dialog.layout_fits = layout.fits;
    }

    fn applyCurrentDialogLayout(self: *Client) dialog_layout.Layout {
        const layout = self.computeCurrentDialogLayout();
        self.storeDialogLayout(layout);
        return layout;
    }

    fn applyCurrentDialogLayoutForSurface(self: *Client, surface: dialog_layout.Size) dialog_layout.Layout {
        const layout = self.renderer.computeDialogLayoutForSurface(
            self.dialog.title(),
            self.dialog.message(),
            dialogLayoutKind(self.dialog.kind),
            self.dialogSecondaryLabel(),
            surface.w,
            surface.h,
        );
        self.storeDialogLayout(layout);
        return layout;
    }

    fn sendDialogSurfaceLayout(self: *Client, source: []const u8) !void {
        if (!self.dialog.active() or self.dialog.surface_id == 0) return;

        const layout = self.applyCurrentDialogLayout();
        const logical_w: u32 = @intCast(self.physicalToLogicalCeil(layout.size.w));
        const logical_h: u32 = @intCast(self.physicalToLogicalCeil(layout.size.h));

        if (self.dialog.layer_surface_id != 0) {
            try self.sendArgs(
                self.dialog.layer_surface_id,
                zwlr_layer_surface_v1_request_set_size,
                &.{ logical_w, logical_h },
            );
            // anchor=0이면 compositor가 현재 output 중앙에 배치한다. main 창의
            // dock/width_percent margin과 분리해 오른쪽 50% 설정에도 화면 중앙 유지.
            try self.sendArgs(
                self.dialog.layer_surface_id,
                zwlr_layer_surface_v1_request_set_anchor,
                &.{0},
            );
            var margin = Msg.init(self.dialog.layer_surface_id, zwlr_layer_surface_v1_request_set_margin);
            try margin.putI32(0);
            try margin.putI32(0);
            try margin.putI32(0);
            try margin.putI32(0);
            try margin.send(self.wayland_fd);
        } else if (self.dialog.xdg_toplevel_id != 0) {
            try self.sendArgs(self.dialog.xdg_toplevel_id, 7, &.{ logical_w, logical_h });
            try self.sendArgs(self.dialog.xdg_toplevel_id, 8, &.{ logical_w, logical_h });
            self.dialog.pending_w_logical = logical_w;
            self.dialog.pending_h_logical = logical_h;
        } else {
            // createDialogSurface의 fractional-scale roundtrip 중 아직 role을
            // 만들기 전이면 caller가 갱신된 scale로 최초 요청을 계산한다.
            return;
        }

        try self.sendNoArgs(self.dialog.surface_id, 6);
        log.appendLine("dialog", "relayout source={s} logical={}x{} wrap_px={} icon={} fits={}", .{
            source,
            logical_w,
            logical_h,
            layout.wrap_width,
            layout.show_icon,
            layout.fits,
        });
    }

    /// #203 Phase C — info / error dialog 표시. content 저장 + box 크기 계산 →
    /// dialog surface 생성 (이미 떠 있으면 새 크기로 재생성). cross-platform
    /// `dialog.showInfo` / `dialog.showAboutAlert` 등의 종착점 (dialog/linux.zig
    /// callback 통과). fire-and-forget — 사용자가 Enter / Esc / 클릭으로 dismiss.
    fn openInfoDialog(self: *Client, severity: dialog_mod.Severity, title: []const u8, message: []const u8) !void {
        try self.openDialog(.info, severity, title, message);
    }

    fn openAboutDialog(self: *Client, title: []const u8, message: []const u8) !void {
        try self.openDialog(.about, .info, title, message);
    }

    /// #203 Phase C step 4 — confirm dialog (OK + Cancel). `dialogShowConfirmCb`
    /// 의 inner pump 가 결과 (`pending_confirm_result`) 를 받아 호출자에게 반환.
    /// dismiss 전 default `pending_confirm_result = null` — Cancel 등 명시 결정.
    fn openConfirmDialog(self: *Client, title: []const u8, message: []const u8) !void {
        try self.openDialog(.confirm, .info, title, message);
    }

    fn openPromptDialog(self: *Client, title: []const u8, message: []const u8) !void {
        self.dialog.input_len = 0;
        self.dialog.input_kind = .empty;
        self.dialog.prompt_modifiers = 0;
        self.dialog.status_len = 0;
        self.dialog.prompt_available = false;
        self.pending_prompt_result = null;
        // #869 — 쓰임새는 검증자가 들고 온다. 크기 계산 (`openDialog`) 보다 먼저 정한다.
        self.renderer.dialog_prompt_purpose = if (self.prompt_validator) |v| v.purpose else .new_instance;
        try self.openDialog(.prompt, .info, title, message);
        try self.createPromptShortcutsInhibitor();
    }

    fn createPromptShortcutsInhibitor(self: *Client) !void {
        if (self.keyboard_shortcuts_inhibit_manager_id == 0 or self.seat_id == 0 or self.dialog.surface_id == 0) return;
        std.debug.assert(self.prompt_shortcuts_inhibitor_id == 0);
        self.prompt_shortcuts_inhibitor_id = self.allocId();
        try self.sendArgs(
            self.keyboard_shortcuts_inhibit_manager_id,
            keyboard_shortcuts_inhibit_manager_request_inhibit_shortcuts,
            &.{ self.prompt_shortcuts_inhibitor_id, self.dialog.surface_id, self.seat_id },
        );
        log.appendLineVerbose("dialog", "keyboard shortcuts inhibitor requested for prompt surface_id={}", .{self.dialog.surface_id});
    }

    fn openDialog(self: *Client, kind: DialogOverlay.Kind, severity: dialog_mod.Severity, title: []const u8, message: []const u8) !void {
        const message_owned = self.allocator.dupe(u8, message) catch null;

        const title_len = @min(title.len, self.dialog.title_buf.len);
        @memcpy(self.dialog.title_buf[0..title_len], title[0..title_len]);
        self.dialog.title_len = title_len;
        if (self.dialog.message_owned) |old| self.allocator.free(old);
        self.dialog.message_owned = message_owned;
        self.dialog.msg_len = if (self.dialog.message_owned) |owned|
            owned.len
        else
            dialog_linux.copyMessage(&self.dialog.msg_buf, message);
        self.dialog.kind = kind;
        self.dialog.severity = severity;
        self.dialog.message_scroll_row = 0;
        self.dialog.scrollbar_drag_grab = null;
        self.dialog.repaint_requested = false;
        self.dialog.scroll_axis_remainder_fixed = 0;
        if (self.dialog.msg_len != message.len) {
            log.appendLine("dialog", "message truncated at UTF-8 boundary original_len={} stored_len={} capacity={}", .{
                message.len,
                self.dialog.msg_len,
                dialog_linux.message_capacity,
            });
        }
        // Confirm pending 새로 시작 — 이전 dialog 의 result 가 남아 있을 가능성 0.
        self.pending_confirm_result = null;

        // #368 — dialog 폰트를 여기서 만든다 (지연 생성). 아래 layout 계산부터
        // 이미 dialog 폰트의 cell 크기를 쓰므로 **그보다 먼저** 있어야 한다.
        // 대부분의 세션은 이 지점에 오지 않아 시작 시간에서 그만큼을 아낀다.
        self.renderer.ensureDialogFonts(self.allocator);

        // #306 — basis output viewport 안에서 실제 텍스트 폭/줄 수로 surface를
        // 계산한다. physical→logical은 ceil로 왕복 축소를 막는다.
        const layout = self.applyCurrentDialogLayout();
        const logical_w: u32 = @intCast(self.physicalToLogicalCeil(layout.size.w));
        const logical_h: u32 = @intCast(self.physicalToLogicalCeil(layout.size.h));
        if (!layout.fits) {
            log.appendLine("dialog", "content exceeds supported viewport={}x{} title={s} msg_len={} (#306)", .{
                self.dialogViewportPhysicalSize().w,
                self.dialogViewportPhysicalSize().h,
                self.dialog.title(),
                self.dialog.message().len,
            });
        }

        // 이미 떠 있으면 destroy 후 새 크기로 재생성. 같은 surface 에 set_size
        // 만 다시 보낼 수도 있으나, buffer 크기 / configure 흐름 일관성을 위해
        // recreate. 사용자가 같은 dialog 를 두 번 못 띄우는 시나리오라 부담 없음.
        if (self.dialog.surface_id != 0) {
            try self.destroyDialogSurface();
        }
        const requested = try self.createDialogSurface(logical_w, logical_h);
        log.appendLine("dialog", "open {s} severity={s} title={s} msg_len={d} initial_logical={}x{}", .{
            @tagName(kind),
            @tagName(severity),
            self.dialog.title(),
            self.dialog.message().len,
            requested.w,
            requested.h,
        });
    }

    /// #203 Phase C — dialog 닫기. focus return 정통 fix (xdg-activation-v1):
    ///   1) dialog (현 활성) 가 token 발급 요청
    ///   2) roundtrip 으로 done event 동기 wait
    ///   3) token 으로 main_surface activate 요청
    ///   4) token destroy + dialog surface destroy + kind=.none
    ///
    /// KWin 의 layer-shell focus return 거동이 pointer 위치 기반이라 (시연
    /// 진단 확정 — 16:55:48 / 16:55:54 등 로그 패턴), xdg-activation 표준
    /// 으로 명시 양도 신호. xdg_activation_v1 미advertise 환경은 fallback
    /// (자동 focus return 안 됨, 사용자 직접 main 클릭 필요).
    ///
    /// 출처: https://wayland.app/protocols/xdg-activation-v1
    /// step 4 에서 confirm result 전달 추가.
    /// #203 Phase C — dismiss 요청 (deferred). 진짜 dismiss 는 main loop 의
    /// `drainPendingDialogDismiss` 가 호출. inner roundtrip reentrancy 차단.
    fn requestDismissDialog(self: *Client) void {
        if (self.dialog.kind == .none) return;
        self.pending_dialog_dismiss = true;
    }

    /// main loop 에서 매 iteration 호출. pending flag 가 set 이면 실제 dismiss
    /// 수행. dispatchBuffered 의 reentrant context 밖이라 roundtrip 안전.
    fn drainPendingDialogDismiss(self: *Client) void {
        if (!self.pending_dialog_dismiss) return;
        self.pending_dialog_dismiss = false;
        self.dismissDialog();
    }

    /// #203 Phase C step 4 — Alt+F4 quit confirm. mac `applicationShouldTerminate:`
    /// / Win `app_controller.onQuitRequest` 동등 정책 — count == 0 (PTY 자동
    /// 종료) 만 skip, 단일 / 다중 탭 *항상* confirm. `dialog.showConfirm` 이 inner
    /// pump 라 main loop 의 deferred phase 에서 호출 (outer dispatchBuffered
    /// reentrancy 안전).
    /// #213 — Ctrl+Shift+I 가 set 한 deferred About 를 main loop 에서 실제 표시.
    /// `about.showAboutDialog` → `dialog.showAboutAlert` → `openInfoDialog` →
    /// `createDialogSurface` 가 inner roundtrip (dispatchBuffered) 을 돌리는데,
    /// 여기는 outer dispatchBuffered 밖이라 reentrancy 위험 없음. dismiss /
    /// quit 의 deferred 패턴과 동일.
    fn drainAboutRequest(self: *Client) void {
        if (!self.pending_about_request) return;
        self.pending_about_request = false;
        // #682 — Tip 도 메뉴와 같은 표에서 읽는다.
        about.showAboutDialog(self.rt, &self.menu_hints);
    }

    /// #216 — KWin Alt+F4 `closed` 후 메인 surface 를 **깜박임 없이** 교체.
    ///
    /// KWin 은 `closed` 를 보낸 뒤에도 메인 surface 의 마지막 frame 을 화면에
    /// *유지* 한다 (사용자 시연 확정 — Cancel 전까지 터미널이 다이얼로그 뒤에
    /// 계속 보임). 따라서 깜박임의 원인은 KWin 의 unmap 이 아니라 우리의
    /// `destroyShellObjects`(→ 유지 frame 제거 → 데스크톱 노출) → `createShellObjects`
    /// (→ 재 paint) **순서** 였다.
    ///
    /// fix = **create-before-destroy**: 옛 surface 객체를 스냅샷으로 보존한 채
    /// (KWin 이 옛 frame 계속 표시), 새 surface 를 만들어 첫 frame 까지 paint 한
    /// *뒤에* 옛 surface 를 destroy. 옛 frame 이 새 frame 준비될 때까지 화면에
    /// 남아 빈 frame (깜박임) 이 없다. `closed` 된 옛 surface 는 protocol 상 재사용
    /// 불가라 새로 만들어야 하고, 새 surface 는 다음 Alt+F4 `closed` 도 다시 받는다.
    fn swapMainSurfaceSeamless(self: *Client) void {
        // 옛 surface 객체 스냅샷 — destroy 는 새 frame paint 후로 미룬다.
        const old_surface_id = self.surface_id;
        const old_layer_surface_id = self.layer_surface_id;
        const old_viewport_id = self.viewport_id;
        const old_fractional_scale_id = self.fractional_scale_id;
        const old_xdg_surface_id = self.xdg_surface_id;
        const old_toplevel_id = self.toplevel_id;
        const old_plasma_surface_id = self.plasma_surface_id;
        var old_active = self.active_buffer;
        var old_retired = self.retired_buffers;

        // self 필드 초기화 → createShellObjects 가 fresh id 할당. 옛 객체는
        // 스냅샷이 보유 (KWin 이 옛 frame 화면에 유지).
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.viewport_id = 0;
        self.fractional_scale_id = 0;
        self.xdg_surface_id = 0;
        self.toplevel_id = 0;
        self.plasma_surface_id = 0;
        self.placed_focus_pending = false;
        self.active_buffer = null;
        self.retired_buffers = .empty;
        self.configured = false;
        self.mapped = false;
        self.frame_callback_id = 0;
        self.awaiting_frame = false;
        // #295 — 옛 surface 의 entered 집합은 새 surface 에 무효. 새 surface 가
        // enter 를 새로 받으므로 clear (dirty 는 set 안 함 — 새 enter 도착 시 set).
        // current_output_object_id 는 유지 (새 surface 가 같은 basis 로 map → 그
        // enter 가 current 를 그대로 확인, 다른 데 놓이면 그 enter 가 전환).
        for (&self.outputs) |*s| s.entered = false;

        self.swapping_yielded = self.layer_yielded;
        // 새 surface 생성 + 첫 frame 동기 paint (옛 frame 위에 동일 내용 올림).
        self.createShellObjects() catch |err| {
            log.appendLine("dialog", "swapMainSurface: createShellObjects failed: {s} — fatal", .{@errorName(err)});
            self.running = false;
            return;
        };
        // 새 layer-surface 첫 configure 까지 pump (bounded — 안 오면 main loop 의
        // 다음 redraw 가 그림). drainQuitRequest 는 outer dispatchBuffered 밖에서
        // 호출되어 reentrancy 안전 (#213 무관).
        var tries: u8 = 0;
        while (!self.configured and tries < 64) : (tries += 1) {
            self.readAndDispatch() catch break;
        }
        self.gate.request();
        _ = self.redraw() catch |err| {
            log.appendLine("dialog", "swapMainSurface: redraw failed: {s}", .{@errorName(err)});
        };

        // 새 frame 이 올라왔으니 옛 surface destroy (KWin 이 유지하던 옛 frame 제거).
        if (old_active) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        for (old_retired.items) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        old_retired.deinit(self.allocator);
        if (old_layer_surface_id != 0) self.sendNoArgs(old_layer_surface_id, zwlr_layer_surface_v1_request_destroy) catch {};
        if (old_toplevel_id != 0) self.sendNoArgs(old_toplevel_id, 0) catch {};
        if (old_xdg_surface_id != 0) self.sendNoArgs(old_xdg_surface_id, 0) catch {};
        if (old_plasma_surface_id != 0) self.sendNoArgs(old_plasma_surface_id, org_kde_plasma_surface_request_destroy) catch {};
        if (old_viewport_id != 0) self.sendNoArgs(old_viewport_id, wp_viewport_request_destroy) catch {};
        if (old_fractional_scale_id != 0) self.sendNoArgs(old_fractional_scale_id, wp_fractional_scale_v1_request_destroy) catch {};
        if (old_surface_id != 0) self.sendNoArgs(old_surface_id, 0) catch {};
        // #929 — 물러난 채 만든 표면은 키보드를 안 받는 상태로 떴다. 이제 클릭으로 포커스를 받게 한다.
        if (self.swapping_yielded) {
            self.swapping_yielded = false;
            self.sendLayerSurfaceLayout(false) catch |err| {
                log.appendLine("dialog", "swapMainSurface: relayout failed: {s}", .{@errorName(err)});
            };
        }

        log.appendLineVerbose("dialog", "swapMainSurface — create-before-destroy (new surface_id={} configured={})", .{ self.surface_id, self.configured });
    }

    /// #241 — visible 상태에서 output 소멸로 layer-surface 가 closed 된 경우의
    /// deferred 재생성. closed 핸들러(dispatchBuffered 안)는 pending_output_recreate
    /// 만 set → 여기(outer dispatchBuffered 밖, drainQuitRequest 와 같은 위치)서
    /// swapMainSurfaceSeamless(내부 configure pump = reentrant dispatch) 실행해
    /// reentrancy 회피. layer-shell 전용 — xdg-shell 의 close 는 advisory 라 이
    /// 경로로 안 온다(handleEvent 의 toplevel close 분기에서 hidden 무시).
    fn drainOutputRecreate(self: *Client) void {
        if (!self.pending_output_recreate) return;
        // #932 — KWin 의 일반 창도 여기서 다시 만든다 (전체화면 전환 — `toggleFullscreen`).
        if (self.layer_surface_id == 0 and self.plasma_surface_id == 0) {
            self.pending_output_recreate = false;
            self.output_recreate_deferred = false;
            return;
        }
        // #859 — 출력이 하나도 없으면 다시 만들지 않고 기다린다. 이때 만든 표면은 compositor 가
        // 마음대로 다뤄요. cosmic-comp 은 이미 없어진 옛 출력에 붙이고 (`new_layer_surface` 가
        // seat 의 마지막 활성 출력을 씀), 출력이 다시 붙어도 옮기지도 닫지도 않아서 창이 영영
        // 안 보였다 (2026-11-06 실측). 프로토콜은 `closed` 뒤 새 표면을 언제 만들지 client 에게
        // 맡기고 (*"create a new surface if they so choose"*), waybar 도 출력이 붙을 때 만든다.
        // 요청은 남겨 두어, 새 wl_output 이 bind 된 batch 의 drain 에서 바로 처리된다.
        if (!self.hasBoundOutput()) {
            if (!self.output_recreate_deferred) {
                self.output_recreate_deferred = true;
                log.appendLine("wayland", "no output — surface recreate deferred until one returns (#859)", .{});
            }
            return;
        }
        self.pending_output_recreate = false;
        if (self.output_recreate_deferred) {
            self.output_recreate_deferred = false;
            log.appendLine("wayland", "output returned — recreating the deferred surface (#859)", .{});
        }
        log.appendLineVerbose("input", "drainOutputRecreate — swapMainSurfaceSeamless (output loss #241, or hotkey raise on COSMIC #929)", .{});
        self.swapMainSurfaceSeamless();
    }

    /// #859 — bind 한 wl_output 이 하나라도 있는가. 모든 모니터가 빠지면 (KVM 전환 · 케이블
    /// 분리) false 다. `handleRegistryGlobalRemove` 가 slot 을 비우고, 새 global 이 오면
    /// `handleRegistryGlobal` 이 bind 해 다시 채운다.
    fn hasBoundOutput(self: *const Client) bool {
        for (self.outputs) |slot| {
            if (slot.object_id != 0) return true;
        }
        return false;
    }

    fn drainQuitRequest(self: *Client) void {
        if (!self.pending_quit_request) return;
        self.pending_quit_request = false;
        log.appendLineVerbose("dialog", "drainQuitRequest — calling dialog.showConfirm", .{});

        const n: usize = if (self.session) |*session| session.count() else 0;
        if (n == 0) {
            self.running = false;
            return;
        }
        const panes: usize = if (self.session) |*session| session.totalPaneCount() else 0;

        var msg_buf: [256]u8 = undefined;
        const msg = dialog_mod.quitConfirmMessage(&msg_buf, n, panes) orelse {
            self.running = false;
            return;
        };
        // 다이얼로그 동안엔 KWin 이 옛 메인 frame 을 유지 → 터미널이 뒤에 보임
        // (원래 동작, Alt+F4 시점 깜박임 없음).
        if (dialog_mod.showConfirm(self.rt, messages.quit_confirm_title, msg)) {
            self.running = false;
            return;
        }
        // Cancel — 메인 surface 처리는 close 가 온 경로에 따라 다르다.
        // - layer-shell(KWin): `closed` 가 메인 surface 를 죽이므로(재사용 불가)
        //   create-before-destroy 로 깜박임 없이 교체해야 다음 Alt+F4 가 동작(#216).
        // - xdg-shell(mutter/muffin): `xdg_toplevel.close` 는 권고일 뿐 surface 가
        //   살아있다 → 재생성 불필요. 재생성하면 새 map 을 GNOME 확장(#228)이 다시
        //   잡아 placement+(auto_start_hidden면)minimize 로 *숨겨버린다*(#231 시연 회귀).
        //   surface 가 그대로라 아무것도 안 하면 터미널이 그 자리에 유지된다.
        if (self.layer_surface_id != 0) {
            self.swapMainSurfaceSeamless();
        }
    }

    fn dismissDialog(self: *Client) void {
        if (self.dialog.kind == .none) return;
        log.appendLine("dialog", "dismiss kind={s}", .{@tagName(self.dialog.kind)});

        // #203 Phase C — 진입 *즉시* kind=.none. (1) inner roundtrip 중 다른
        // button event 처리 → dismissDialog 재호출 시 위 early-return 으로 차단.
        // (2) 사용자 시연 발견 crash 의 한 축 — focus 없는 dialog 가 activation
        // token 발급 시 KWin protocol error → connection 종료 → exit 의 cause
        // 가 재진입 가능 path 도 포함.
        self.dialog.kind = .none;

        // (1~3) xdg-activation token 발급 + main activate. 실패해도 fallback
        // (focus return 안 되지만 dialog 는 정상 dismiss).
        self.requestMainFocusViaActivation() catch |err| {
            log.appendLine("dialog", "focus return via xdg-activation failed: {s} — fallback (manual focus)", .{@errorName(err)});
        };

        self.destroyDialogSurface() catch |err| {
            log.appendLine("dialog", "destroyDialogSurface in dismiss failed: {s}", .{@errorName(err)});
        };
        if (self.dialog.message_owned) |message| self.allocator.free(message);
        self.dialog.message_owned = null;
        self.dialog.msg_len = 0;
        self.dialog.message_scroll_row = 0;
        self.dialog.message_scroll_max = 0;
        self.dialog.scrollbar_drag_grab = null;
        self.dialog.scroll_axis_remainder_fixed = 0;
    }

    /// #203 Phase C — xdg-activation-v1 표준으로 main surface 에 focus 양도.
    /// dialog 가 *현 활성* 상태에서만 호출 가능 (compositor 가 활성 surface
    /// 의 token 만 발급). xdg_activation_v1 미advertise / main 미존재 / token
    /// done 안 옴 모두 graceful fallback.
    ///
    /// **사용자 시연 발견 crash fix**: spec 명시 "The compositor may use this
    /// information to verify that the request comes from a focused window."
    /// 시연: dialog 가 focus 잃은 후 (다른 앱으로 양도) 어떤 클릭이든 →
    /// dismissDialog → 여기 → KWin 이 *focus 없는 surface* 의 token 요청을
    /// protocol error 로 응답 → wayland connection 종료 → tildaz exit.
    /// 가드: dialog 가 *실제 keyboard focus* 일 때만 token 발급. 아니면 skip
    /// (사용자가 이미 다른 surface 에 focus 줬으니 자동 return 의미 없음).
    fn requestMainFocusViaActivation(self: *Client) !void {
        if (self.xdg_activation_id == 0) return; // compositor 미지원
        if (self.surface_id == 0) return; // main 미존재 (hidden 등)
        if (self.dialog.surface_id == 0) return; // dialog 이미 사라짐
        // #929 — 안내에서 편집기를 열며 물러난 뒤다. 포커스를 가져오면 편집기를 도로 덮는다.
        if (self.layer_yielded and self.layerFollowsFocus()) return;
        if (self.last_keyboard_focus_surface_id != self.dialog.surface_id) {
            // dialog 가 keyboard focus 가 아님 — 사용자가 이미 다른 곳에 focus
            // 양도. token 발급 자체가 spec 위반 + KWin 의 protocol error 유발
            // path. skip + log (focus 자동 return 의미도 없음).
            log.appendLineVerbose("dialog", "skip xdg-activation: dialog not focused (kbd_focus={} dialog_surface={})", .{ self.last_keyboard_focus_surface_id, self.dialog.surface_id });
            return;
        }

        // (1) get_activation_token — 새 token object id.
        const token_id = self.allocId();
        try self.sendNewId(self.xdg_activation_id, xdg_activation_v1_request_get_activation_token, token_id);

        self.pending_activation_token_id = token_id;
        self.pending_activation_token_done = false;
        self.pending_activation_token.clearRetainingCapacity();

        // (2) set_serial (마지막 input event serial + seat) + set_surface (현
        // 활성 = dialog) + commit. compositor 가 done event 로 token 응답.
        if (self.seat_id != 0) {
            try self.sendArgs(token_id, xdg_activation_token_v1_request_set_serial, &.{ self.last_serial, self.seat_id });
        }
        try self.sendArgs(token_id, xdg_activation_token_v1_request_set_surface, &.{self.dialog.surface_id});
        try self.sendNoArgs(token_id, xdg_activation_token_v1_request_commit);

        // (3) done event 동기 wait — roundtrip 동안 dispatchBuffered 가 위
        // handleEvent 의 token done 분기로 들어가 pending_activation_token 채움.
        try self.roundtrip();

        if (!self.pending_activation_token_done) {
            // done 안 옴 — token destroy + 종료.
            try self.sendNoArgs(token_id, xdg_activation_token_v1_request_destroy);
            self.pending_activation_token_id = 0;
            return error.ActivationTokenTimeout;
        }

        // (4) activate(token_string, main_surface) — compositor 가 main 활성화.
        var msg = Msg.init(self.xdg_activation_id, xdg_activation_v1_request_activate);
        try msg.putString(self.pending_activation_token.items);
        try msg.putU32(self.surface_id);
        try msg.send(self.wayland_fd);

        // token object destroy.
        try self.sendNoArgs(token_id, xdg_activation_token_v1_request_destroy);
        self.pending_activation_token_id = 0;
        log.appendLineVerbose("dialog", "xdg-activation token activated for main surface_id={}", .{self.surface_id});
    }

    /// dialog 활성 시 모든 키 라우팅. SPEC §6 — Enter / Esc / 클릭 dismiss.
    /// 그 외 키 무시 (modal). Confirm 모드: Enter = OK (true), Esc = Cancel (false).
    fn handleDialogKey(self: *Client, key: u32) void {
        const xkb_key = key + wayland_xkb_keycode_offset;
        const sym = self.keyboard.oneSym(xkb_key) orelse return;
        if (self.dialog.kind == .prompt) {
            var modifiers: u32 = 0;
            if (self.keyboard.altActive()) modifiers |= config_mod.CAPTURE_MOD_ALT;
            if (self.keyboard.ctrlActive()) modifiers |= config_mod.CAPTURE_MOD_CTRL;
            if (self.keyboard.shiftActive()) modifiers |= config_mod.CAPTURE_MOD_SHIFT;
            if (self.keyboard.superActive()) modifiers |= config_mod.CAPTURE_MOD_PRIMARY;
            // #869 — Enter · Esc · Backspace 는 창을 조작한다. 키 이름 도구는 수식키 없이 누를 때만
            // 그렇고, 수식키와 함께면 아래에서 이름으로 잡는다 (`hotkey_status.isControlKey`).
            if (hotkey_status.isControlKey(self.renderer.dialog_prompt_purpose, modifiers)) {
                if (sym == xkb_key_return) {
                    self.acceptPrompt();
                    return;
                }
                if (sym == xkb_key_escape) {
                    self.pending_prompt_result = false;
                    self.requestDismissDialog();
                    return;
                }
                if (sym == xkb_key_backspace) {
                    self.dialog.input_len = 0;
                    self.dialog.input_kind = .empty;
                    self.clearPromptStatus();
                    return;
                }
            }
            // #760 — Shift 를 누른 채면 Shift 를 뺀 키 값으로 이름을 정한다. `Ctrl+Shift+]` 는
            // `braceright` 로 와서 이름표에 없었다. Windows · macOS 는 키 코드가 Shift 와 무관해
            // 이미 `ctrl+shift+]` 로 적는다 — 세 OS 가 같은 글자가 된다.
            const capture_sym = if (self.keyboard.shiftActive()) self.keyboard.keysymAtEvdev(@intCast(key)) orelse sym else sym;
            var capture_buf: [64]u8 = undefined;
            // #869 — `key` 는 evdev 코드다. 라벨 이름이 없는 키는 그 자리로 이름을 낸다.
            switch (config_mod.captureKey(&capture_buf, capture_sym, modifiers, physical_key.fromEvdev(key), self.renderer.dialog_prompt_purpose)) {
                .name => |captured| {
                    @memcpy(self.dialog.input_buf[0..captured.len], captured);
                    self.dialog.input_len = captured.len;
                    self.dialog.input_kind = .name;
                    _ = self.validatePromptInput();
                },
                // 수식키는 `wl_keyboard.modifiers` 가 따로 알린다 (`promptModifiersChanged`) —
                // 누를 때와 뗄 때 둘 다 온다.
                .ignore, .modifier => {},
                .unsupported => {
                    // 무슨 키였는지는 보여 준다 — 칸이 비면 눌린 것인지조차 알 수 없다. 유명한
                    // 키는 세 OS 가 같이 쓰는 이름이다 (`Hangul` · `VolumeMute` —
                    // `config.unnamedKeyLabel`). 표에 없으면 xkb 의 keysym 이름이다
                    // (`XF86Calculator`). config 에 적는 이름이 아니라서 고를 수 없게
                    // 표시해 둔다.
                    var name_buf: [64]u8 = undefined;
                    const key_name = config_mod.linuxUnnamedKeyLabel(sym) orelse self.keyboard.keysymName(sym, &name_buf) orelse "";
                    // 누르고 있는 수식키를 앞에 붙인다 (`ctrl+VolumeMute`) — 빼면 조합이 안 먹는
                    // 것으로 읽힌다 (`config.unusableKeyText`).
                    var shown_buf: [128]u8 = undefined;
                    const shown = config_mod.unusableKeyText(&shown_buf, modifiers, key_name);
                    const len = @min(shown.len, self.dialog.input_buf.len);
                    @memcpy(self.dialog.input_buf[0..len], shown[0..len]);
                    self.dialog.input_len = len;
                    self.dialog.input_kind = if (len > 0) .unusable else .empty;
                    self.setPromptStatus(.unsupported_key);
                },
            }
            return;
        }
        switch (sym) {
            xkb_key_return => {
                if (self.dialog.kind == .confirm) self.pending_confirm_result = true;
                self.requestDismissDialog();
            },
            xkb_key_escape => {
                if (self.dialog.kind == .confirm) self.pending_confirm_result = false;
                self.requestDismissDialog();
            },
            else => {}, // modal — 다른 키 swallow
        }
    }

    fn dialogScrollbarGeom(self: *const Client) ?scrollbar.Geom {
        if (self.dialog.message_scroll_max == 0) return null;
        const track = self.renderer.last_dialog_scrollbar_track_rect;
        if (track.h <= 0) return null;
        const scale_num: i64 = @intCast(self.preferred_scale);
        const scale_den: i64 = fractional_scale_denominator;
        // 여기만 `ui_metrics.scaledPx` 를 쓰지 않는다 (#350). 그 helper 는 f32
        // scale 을 받는데, 이 자리는 `preferred_scale` 을 **유리수 그대로**
        // (204/120 등) 정수 산술로 반올림해 f32 변환 오차를 아예 만들지 않는다
        // (`+ den/2` 후 나누기 = 반올림). `font/spec.zig` 의 rational scale 과
        // 같은 이유다. 규칙(반올림)은 helper 와 동일하므로 결과도 일치한다.
        const min_thumb_h = @divTrunc(
            @as(i64, ui_metrics.SCROLLBAR_MIN_THUMB_H_PT) * scale_num + @divTrunc(scale_den, 2),
            scale_den,
        );
        return scrollbar.geom(
            self.dialog.message_rows,
            self.dialog.visible_message_rows,
            self.dialog.message_scroll_row,
            @floatFromInt(track.h),
            @floatFromInt(min_thumb_h),
        );
    }

    fn beginDialogScrollbarDrag(self: *Client) bool {
        const geom = self.dialogScrollbarGeom() orelse return false;
        const track = self.renderer.last_dialog_scrollbar_track_rect;
        self.dialog.scrollbar_drag_grab = scrollbar.grabOffset(
            geom,
            @floatFromInt(self.pointer_y_px - track.y),
        );
        self.scrollDialogToPointer();
        return true;
    }

    fn scrollDialogToPointer(self: *Client) void {
        const grab = self.dialog.scrollbar_drag_grab orelse return;
        const geom = self.dialogScrollbarGeom() orelse return;
        const track = self.renderer.last_dialog_scrollbar_track_rect;
        const target = scrollbar.targetOffset(
            self.dialog.message_rows,
            self.dialog.visible_message_rows,
            geom,
            @floatFromInt(self.pointer_y_px - track.y),
            grab,
        );
        _ = self.dialog.setDragScrollRow(target);
    }

    fn scrollDialogRows(self: *Client, delta: i32) void {
        if (self.dialog.message_scroll_max == 0 or delta == 0) return;
        const current: i64 = @intCast(self.dialog.message_scroll_row);
        const max_row: i64 = @intCast(self.dialog.message_scroll_max);
        const target: usize = @intCast(std.math.clamp(current + @as(i64, delta), 0, max_row));
        if (target == self.dialog.message_scroll_row) return;
        self.dialog.message_scroll_row = target;
        self.repaintDialog();
    }

    /// pointer 가 *dialog surface-local* rect 안인지. `last_dialog_*_rect`
    /// 가 그리기 때 set + destroyDialogSurface 가 reset (w == 0 → 자동 miss).
    fn hitDialogRect(self: *const Client, r: anytype) bool {
        return r.w > 0 and
            self.pointer_x_px >= r.x and self.pointer_x_px < r.x + r.w and
            self.pointer_y_px >= r.y and self.pointer_y_px < r.y + r.h;
    }

    fn validatePromptInput(self: *Client) bool {
        if (!self.dialog.hasPromptInput()) {
            self.clearPromptStatus();
            return false;
        }
        const validator = self.prompt_validator orelse {
            self.clearPromptStatus();
            return false;
        };
        self.setPromptStatus(validator.validate(self.dialog.input()));
        return self.dialog.prompt_available;
    }

    /// 캡처 창의 상태 칸과 primary 버튼을 한 결과로 맞춘다.
    fn setPromptStatus(self: *Client, result: dialog_mod.HotkeyValidation) void {
        self.dialog.prompt_available = hotkey_status.accepts(result);
        self.renderer.dialog_prompt_status_tone = hotkey_status.tone(result);
        var status_buf: [256]u8 = undefined;
        const status = dialog_mod.hotkeyValidationMessage(&status_buf, result);
        const len = @min(status.len, self.dialog.status_buf.len);
        @memcpy(self.dialog.status_buf[0..len], status[0..len]);
        self.dialog.status_len = len;
        self.repaintDialog();
        self.logPromptState();
    }

    /// 상태 줄을 비우고 primary 버튼을 막는다 — 고를 것이 없는 상태다.
    fn clearPromptStatus(self: *Client) void {
        self.dialog.status_len = 0;
        self.dialog.prompt_available = false;
        self.repaintDialog();
        self.logPromptState();
    }

    /// 캡처 창에 지금 보이는 것을 자세한 로그에 남긴다 (`log.logPromptState` — 검사 도구가 읽는다).
    fn logPromptState(self: *Client) void {
        log.logPromptState(
            self.dialog.input(),
            @tagName(self.dialog.input_kind),
            self.dialog.status(),
            @tagName(self.renderer.dialog_prompt_status_tone),
            self.dialog.prompt_available,
        );
    }

    /// #869 — 수식키 상태가 바뀌었다 (`wl_keyboard.modifiers`). 키 이름 도구는 누른 순간 칸에
    /// 수식키를 보인다. 규칙은 `hotkey_status.onModifiers` 가 정한다.
    fn promptModifiersChanged(self: *Client) void {
        if (self.dialog.kind != .prompt or self.renderer.dialog_prompt_purpose != .identify) return;
        var modifiers: u32 = 0;
        if (self.keyboard.altActive()) modifiers |= config_mod.CAPTURE_MOD_ALT;
        if (self.keyboard.ctrlActive()) modifiers |= config_mod.CAPTURE_MOD_CTRL;
        if (self.keyboard.shiftActive()) modifiers |= config_mod.CAPTURE_MOD_SHIFT;
        if (self.keyboard.superActive()) modifiers |= config_mod.CAPTURE_MOD_PRIMARY;
        const old = self.dialog.prompt_modifiers;
        self.dialog.prompt_modifiers = modifiers;
        switch (hotkey_status.onModifiers(self.dialog.input_kind, old, modifiers)) {
            .keep => {},
            .show => {
                var buf: [32]u8 = undefined;
                const text = config_mod.modifiersText(&buf, modifiers);
                @memcpy(self.dialog.input_buf[0..text.len], text);
                self.dialog.input_len = text.len;
                self.dialog.input_kind = .modifiers;
                self.setPromptStatus(.modifiers_held);
            },
            .clear => {
                self.dialog.input_len = 0;
                self.dialog.input_kind = .empty;
                self.clearPromptStatus();
            },
        }
    }

    /// 캡처 창의 primary 버튼 · Return. 새 인스턴스는 창을 닫고 글자를 돌려준다. 키 이름
    /// 도구 (#869) 는 그 자리에서 복사하고 창을 연 채로 둔다.
    fn acceptPrompt(self: *Client) void {
        // 잡힌 키가 없으면 아무 일도 하지 않는다 — 상태 칸의 안내 ("쓸 수 없는 키") 를 지우지 않는다.
        if (!self.dialog.hasPromptInput()) return;
        if (!self.validatePromptInput()) return;
        if (self.prompt_validator) |validator| {
            if (validator.acceptInPlace(self.dialog.input())) {
                self.setPromptStatus(.copied);
                return;
            }
        }
        self.pending_prompt_result = true;
        self.requestDismissDialog();
    }

    /// 별 layer-shell `overlay` surface 생성. 새 wl_surface + zwlr_layer_surface
    /// (layer=overlay, anchor=0 → compositor 중앙 배치, set_size=박스 크기,
    /// set_keyboard_interactivity=exclusive). 첫 commit 은 buffer 없이 send —
    /// layer-shell spec: "buffer 는 첫 configure event ack 전에 attach 불가".
    /// `handleDialogConfigure` 가 ack + buffer attach 담당.
    fn createDialogSurface(self: *Client, initial_logical_w: u32, initial_logical_h: u32) !dialog_layout.Size {
        if (self.dialog.surface_id != 0) return .{
            .w = @intCast(initial_logical_w),
            .h = @intCast(initial_logical_h),
        };
        var logical_w = initial_logical_w;
        var logical_h = initial_logical_h;
        if (self.layer_shell_id == 0 and self.wm_base_id == 0) {
            // role object 를 만들 protocol 이 전혀 없음 — surface 만 만들면 영영
            // 안 뜨는 trap 이라 skip. (createShellObjects 가 wm_base 를 필수로
            // 요구하므로 실제로는 거의 도달 안 함.)
            log.appendLine("dialog", "createDialogSurface skipped — neither layer-shell nor xdg_wm_base available", .{});
            self.dialog.kind = .none;
            return .{ .w = 0, .h = 0 };
        }
        self.dialog.surface_id = self.allocId();
        try self.sendNewId(self.compositor_id, 0, self.dialog.surface_id);

        // viewporter (fractional scaling) — main surface 와 동일 패턴.
        if (self.viewporter_id != 0) {
            self.dialog.viewport_id = self.allocId();
            try self.sendArgs(
                self.viewporter_id,
                wp_viewporter_request_get_viewport,
                &.{ self.dialog.viewport_id, self.dialog.surface_id },
            );
        }
        // #210 — dialog 자체 fractional_scale 객체 + roundtrip 으로 preferred_scale
        // event 받음 보장. dialog 가 main createShellObjects *이전* 호출 시
        // (boot 중 hotkey dialog 등) main 의 preferred_scale 가 아직
        // default 120 (1x) → dialog physical=logical (1x 표시) → click 좌표
        // 변환 mismatch (main 의 1.7x 변환 잘못 적용) 의 cause. main 의
        // createShellObjects 와 같은 pattern.
        if (self.fractional_scale_manager_id != 0) {
            self.dialog.fractional_scale_id = self.allocId();
            try self.sendArgs(
                self.fractional_scale_manager_id,
                wp_fractional_scale_manager_v1_request_get_fractional_scale,
                &.{ self.dialog.fractional_scale_id, self.dialog.surface_id },
            );
            try self.roundtrip();
            // Boot fatal dialog는 main surface보다 먼저 열릴 수 있다. dialog 자체
            // preferred_scale을 받은 뒤 고정 15/18 typography와 viewport를 다시
            // 계산해야 첫 1x 추정 크기가 fractional output에 남지 않는다 (#306).
            const scaled_layout = self.applyCurrentDialogLayout();
            logical_w = @intCast(self.physicalToLogicalCeil(scaled_layout.size.w));
            logical_h = @intCast(self.physicalToLogicalCeil(scaled_layout.size.h));
        }

        // role object — surface 종류만 compositor 별로 갈린다. 그리기/버퍼/
        // 입력/dismiss 는 surface_id 기준이라 이후 경로 공유.
        if (self.layer_shell_id != 0) {
            // get_layer_surface(new_id, surface, output=NULL, layer=OVERLAY, namespace).
            // overlay layer 라 panel / 알림 위까지 덮음 — modal 가시화.
            self.dialog.layer_surface_id = self.allocId();
            var msg = Msg.init(self.layer_shell_id, zwlr_layer_shell_v1_request_get_layer_surface);
            try msg.putU32(self.dialog.layer_surface_id);
            try msg.putU32(self.dialog.surface_id);
            try msg.putU32(0);
            try msg.putU32(zwlr_layer_shell_layer_overlay);
            try msg.putString("tildaz-dialog");
            try msg.send(self.wayland_fd);

            try self.sendArgs(
                self.dialog.layer_surface_id,
                zwlr_layer_surface_v1_request_set_size,
                &.{ logical_w, logical_h },
            );
            // anchor=0 — layer-shell compositor가 현재 output 중앙에 배치한다.
            // main 창의 dock/width_percent와 독립이므로 오른쪽 50%에서도 화면 중앙.
            try self.sendArgs(
                self.dialog.layer_surface_id,
                zwlr_layer_surface_v1_request_set_anchor,
                &.{0},
            );
            var dlg_margin = Msg.init(self.dialog.layer_surface_id, zwlr_layer_surface_v1_request_set_margin);
            try dlg_margin.putI32(0);
            try dlg_margin.putI32(0);
            try dlg_margin.putI32(0);
            try dlg_margin.putI32(0);
            try dlg_margin.send(self.wayland_fd);
            // exclusive — modal 입력. 사용자가 main surface 클릭해도 키 입력은
            // 우리 dialog 로 옴.
            try self.sendArgs(
                self.dialog.layer_surface_id,
                zwlr_layer_surface_v1_request_set_keyboard_interactivity,
                &.{zwlr_layer_surface_keyboard_interactivity_exclusive},
            );
            try self.sendNoArgs(self.dialog.surface_id, 6);

            log.appendLineVerbose("dialog", "createDialogSurface surface_id={} layer_surface_id={} size={}x{} (logical) layer=overlay anchor=0 keyboard=exclusive", .{
                self.dialog.surface_id,
                self.dialog.layer_surface_id,
                logical_w,
                logical_h,
            });
        } else {
            // #231 — layer-shell 미advertise (GNOME mutter / Cinnamon muffin):
            // 일반 xdg_toplevel 로 띄운다. xdg_surface(get_xdg_surface) →
            // xdg_toplevel(get_toplevel) → title/app_id → main 을 parent 로 →
            // min=max size 로 고정 크기 → commit. compositor 가 새 toplevel 에
            // 키보드 focus 를 줘 Enter/Esc(handleDialogKey)·클릭(hit-test) 동작.
            self.dialog.xdg_surface_id = self.allocId();
            try self.sendArgs(self.wm_base_id, 2, &.{ self.dialog.xdg_surface_id, self.dialog.surface_id });
            self.dialog.xdg_toplevel_id = self.allocId();
            try self.sendNewId(self.dialog.xdg_surface_id, 1, self.dialog.xdg_toplevel_id);
            try self.sendString(self.dialog.xdg_toplevel_id, 2, self.dialog.title()); // set_title
            // set_app_id — 메인 창과 *다른* id. GNOME 확장(#228)이 메인 app_id 인 창을
            // drop-down 으로 가로채(opacity 0 + 상단 배치) dialog 가 안 보이던
            // 버그(#231 시연) 회피 — 확장의 exact match 에서 제외돼 mutter 가 transient
            // child 로 중앙에 정상 표시한다. 이름은 신원을 탄다 (#654).
            try self.sendString(self.dialog.xdg_toplevel_id, 3, instance_identity.dialog_app_id); // set_app_id
            // set_parent(main toplevel) — main 이 xdg_toplevel (layer-shell 없는
            // 환경이라 main 도 xdg) 일 때만. transient grouping + 중앙 배치 유도.
            if (self.toplevel_id != 0) {
                try self.sendArgs(self.dialog.xdg_toplevel_id, 1, &.{self.toplevel_id});
            }
            // set_max_size(7) + set_min_size(8) = 같은 크기 → 고정 크기 dialog
            // 창. compositor 의 tile/maximize 회피.
            try self.sendArgs(self.dialog.xdg_toplevel_id, 7, &.{ logical_w, logical_h });
            try self.sendArgs(self.dialog.xdg_toplevel_id, 8, &.{ logical_w, logical_h });
            // xdg_toplevel.configure 가 0x0("you decide")을 줄 수 있으니 요청 크기를
            // 미리 보관 — xdg_surface.configure 에서 이 값으로 paint. toplevel.configure
            // 가 non-zero 면 덮어씀.
            self.dialog.pending_w_logical = logical_w;
            self.dialog.pending_h_logical = logical_h;
            try self.sendNoArgs(self.dialog.surface_id, 6); // commit — 첫 configure 유도

            log.appendLineVerbose("dialog", "createDialogSurface surface_id={} xdg_surface_id={} xdg_toplevel_id={} size={}x{} (logical) role=xdg_toplevel parent={}", .{
                self.dialog.surface_id,
                self.dialog.xdg_surface_id,
                self.dialog.xdg_toplevel_id,
                logical_w,
                logical_h,
                self.toplevel_id,
            });
        }
        return .{ .w = @intCast(logical_w), .h = @intCast(logical_h) };
    }

    /// dialog surface 의 모든 wayland 객체 destroy. content state (kind /
    /// title / message) 는 caller 가 별도 관리 — 본 함수는 wayland 객체만.
    ///
    /// 이전 시도 (focus v1: main 의 set_keyboard_interactivity 재송신,
    /// focus v2: dialog 의 keyboard_interactivity=none 토글) 모두 시연 실패 +
    /// 진짜 분석으로 잘못된 방향 확정 (Sway #7936 / Hyprland #8293 / Wayfire
    /// #1204 — wlroots 기반 모두 같은 패턴이 *compositor 측 버그* 였고 *client*
    /// 측 fix 불가). 사용자 단서: pointer 가 main 위에 있을 때만 focus 자동
    /// 복귀 → KWin 의 focus return 이 pointer 위치 기반. xdg-activation-v1
    /// 표준으로 정공 fix (focus 가드 포함). 자세한 학습 기록은 #203 코멘트 chain.
    fn destroyDialogSurface(self: *Client) !void {
        if (self.dialog.surface_id == 0) return;

        if (self.prompt_shortcuts_inhibitor_id != 0) {
            try self.sendNoArgs(self.prompt_shortcuts_inhibitor_id, keyboard_shortcuts_inhibitor_request_destroy);
            self.prompt_shortcuts_inhibitor_id = 0;
        }

        if (self.dialog.active_buffer) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            self.dialog.active_buffer = null;
        }
        for (self.dialog.retired_buffers.items) |*buffer| {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
        }
        self.dialog.retired_buffers.clearRetainingCapacity();
        if (self.dialog.layer_surface_id != 0) {
            try self.sendNoArgs(self.dialog.layer_surface_id, zwlr_layer_surface_v1_request_destroy);
            self.dialog.layer_surface_id = 0;
        }
        // #231 — xdg role 객체 정리 (toplevel 먼저, 그 다음 xdg_surface). 둘 다
        // destroy 가 opcode 0.
        if (self.dialog.xdg_toplevel_id != 0) {
            try self.sendNoArgs(self.dialog.xdg_toplevel_id, 0);
            self.dialog.xdg_toplevel_id = 0;
        }
        if (self.dialog.xdg_surface_id != 0) {
            try self.sendNoArgs(self.dialog.xdg_surface_id, 0);
            self.dialog.xdg_surface_id = 0;
        }
        self.dialog.pending_w_logical = 0;
        self.dialog.pending_h_logical = 0;
        if (self.dialog.viewport_id != 0) {
            try self.sendNoArgs(self.dialog.viewport_id, wp_viewport_request_destroy);
            self.dialog.viewport_id = 0;
        }
        if (self.dialog.fractional_scale_id != 0) {
            try self.sendNoArgs(self.dialog.fractional_scale_id, wp_fractional_scale_v1_request_destroy);
            self.dialog.fractional_scale_id = 0;
        }
        try self.sendNoArgs(self.dialog.surface_id, 0);
        self.dialog.surface_id = 0;
        self.dialog.configured = false;
        self.dialog.buffer_w = 0;
        self.dialog.buffer_h = 0;
        // #203 Phase C — OK / Cancel 버튼 hit-test 좌표 reset. dialog 없는 동안
        // stale rect 로 hit 되지 않게. Confirm pending 도 reset (dismiss 가 결과
        // 미설정 시 default Cancel 보장).
        self.renderer.last_dialog_ok_rect = .{};
        self.renderer.last_dialog_cancel_rect = .{};
        self.renderer.last_dialog_scrollbar_track_rect = .{};
        self.renderer.last_dialog_scrollbar_hit_rect = .{};
        self.renderer.last_dialog_scrollbar_thumb_rect = .{};
        self.dialog.scrollbar_drag_grab = null;
        self.dialog.repaint_requested = false;
        log.appendLineVerbose("dialog", "destroyDialogSurface", .{});
    }

    /// dialog surface buffer painting. `drawDialogContent` 호출 — title /
    /// separator / message / footer / border / alpha sweep 모두 renderer 처리.
    /// step 4 — confirm 모드 (`kind == .confirm`) 면 `confirm_focus_ok = true`
    /// 전달 (OK 버튼 + Cancel 버튼 그림). Info 모드 면 null (OK 하나만).
    fn paintDialogBuffer(self: *Client, memory: []u8, w: i32, h: i32, stride: i32) void {
        const focus_arg: ?bool = if (self.dialog.kind == .confirm or self.dialog.kind == .prompt) true else null;
        self.renderer.drawDialogContent(
            memory,
            w,
            h,
            stride,
            self.dialog.severity,
            self.dialog.title(),
            self.dialog.message(),
            focus_arg,
            if (self.dialog.kind == .prompt) self.dialog.input() else null,
            if (self.dialog.kind == .prompt) self.dialog.status() else null,
            self.dialog.status_wrap_width,
            self.dialog.prompt_available,
            self.dialog.wrap_width,
            self.dialog.message_rows,
            self.dialog.visible_message_rows,
            self.dialog.message_scroll_row,
            self.dialog.show_icon,
            self.dialogSecondaryLabel(),
        );
    }

    fn repaintDialog(self: *Client) void {
        const current = self.dialog.active_buffer orelse return;
        var buffer = if (current.released) current else self.createDialogBuffer(current.width, current.height) catch |err| {
            log.appendLine("dialog", "repaint buffer creation failed: {s}", .{@errorName(err)});
            return;
        };

        if (!current.released) {
            self.dialog.retired_buffers.append(self.allocator, current) catch {
                self.destroyBufferObject(buffer.id);
                buffer.deinit();
                return;
            };
        }
        self.dialog.active_buffer = null;
        buffer.released = false;
        // #277 — dialog surface 는 항상 software `wl_shm` 이다 (GPU 경로는 main
        // surface 에만 적용). `createDialogBuffer` 가 memfd mapping 을 반드시
        // 채우므로 null 이 될 수 없지만, panic 대신 조용히 건너뛴다.
        const dialog_memory = buffer.memory orelse {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            return;
        };
        self.paintDialogBuffer(dialog_memory, buffer.width, buffer.height, buffer.stride);
        self.sendArgs(self.dialog.surface_id, 1, &.{ buffer.id, 0, 0 }) catch {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            return;
        };
        self.sendArgs(self.dialog.surface_id, 9, &.{ 0, 0, @as(u32, @intCast(buffer.width)), @as(u32, @intCast(buffer.height)) }) catch {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            return;
        };
        self.sendNoArgs(self.dialog.surface_id, 6) catch {
            self.destroyBufferObject(buffer.id);
            buffer.deinit();
            return;
        };
        self.dialog.active_buffer = buffer;
    }

    /// 한 번의 Wayland 입력 batch에서 들어온 drag motion을 최신 row 하나로
    /// 합쳐 전체 dialog buffer를 한 번만 다시 그린다. 즉시 repaint하면 긴 About
    /// 의 13MB대 buffer paint가 pointer event 처리를 막아 thumb가 뒤처진다.
    fn drainDialogRepaint(self: *Client) void {
        if (!self.dialog.takeRepaintRequest()) return;
        if (!self.dialog.active() or self.dialog.surface_id == 0) return;
        self.repaintDialog();
    }

    /// dialog surface 용 buffer 생성. main createBuffer 패턴 (memfd + mmap +
    /// shm pool + wl_buffer). main 의 retired_buffers cycle 미사용 — dialog 는
    /// configure 한 번에 그리고 dismiss 까지 그대로.
    fn createDialogBuffer(self: *Client, width: i32, height: i32) !SurfaceBuffer {
        const stride: i32 = width * 4;
        const size_i32: i32 = stride * height;
        const size: usize = @intCast(size_i32);
        const pool_id = self.allocId();
        const new_buffer_id = self.allocId();

        const fd = try createMemfd("tildaz-wayland-dialog-buffer");
        errdefer closeFd(fd);
        // #451 — `posix.ftruncate` 가 없어졌다. `Io.File.setLength` 가 그 자리다
        // (릴리즈 노트 *fs.File.setEndPos ➡️ std.Io.File.setLength*).
        try (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).setLength(self.rt.io, size);

        const memory = try posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);

        self.paintDialogBuffer(memory, width, height, stride);

        try self.sendCreatePool(fd, size_i32, pool_id);
        try self.sendArgs(pool_id, 0, &.{
            new_buffer_id,
            0,
            @intCast(width),
            @intCast(height),
            @intCast(stride),
            shm_format_argb8888,
        });
        try self.sendNoArgs(pool_id, 1);

        return .{
            .id = new_buffer_id,
            .fd = fd,
            .memory = memory,
            .width = width,
            .height = height,
            .stride = stride,
            .released = false,
        };
    }

    /// dialog layer-surface configure event handler. ack_configure (opcode 6)
    /// 후 공통 paint. #231 — xdg fallback 은 `handleDialogXdgSurfaceConfigure`
    /// 가 opcode 4 로 ack 한 뒤 같은 `applyDialogSizeAndPaint` 를 부른다.
    fn handleDialogConfigure(self: *Client, serial: u32, w_logical: u32, h_logical: u32) !void {
        try self.sendArgs(
            self.dialog.layer_surface_id,
            zwlr_layer_surface_v1_request_ack_configure,
            &.{serial},
        );
        try self.applyDialogSizeAndPaint(w_logical, h_logical);
    }

    /// #231 — surface role(layer/xdg) 무관 공통 paint. viewport set_destination
    /// → buffer (재)생성 + attach + damage_buffer + commit. frame callback
    /// throttling 없음 — dialog 는 정적. ack_configure 는 호출자(role별 opcode)가
    /// 먼저 보낸다.
    fn applyDialogSizeAndPaint(self: *Client, w_logical: u32, h_logical: u32) !void {
        // compositor 가 0 으로 답하면 (= "you decide") 우리 요청 크기 그대로 —
        // 새로 계산 (openInfoDialog 가 보낸 set_size 값 회수). 다만 그 값은
        // 이미 보냈으니 0 fall-back 은 거의 안 닿음. 보수적으로 renderer 재계산.
        const physical: dialog_layout.Size = blk: {
            if (w_logical > 0 and h_logical > 0) {
                const w_clamped: i32 = @intCast(@min(w_logical, @as(u32, std.math.maxInt(i32))));
                const h_clamped: i32 = @intCast(@min(h_logical, @as(u32, std.math.maxInt(i32))));
                const configured = dialog_layout.Size{
                    .w = self.logicalToPhysicalSize(w_clamped),
                    .h = self.logicalToPhysicalSize(h_clamped),
                };
                const configured_layout = self.applyCurrentDialogLayoutForSurface(configured);
                if (!configured_layout.fits) {
                    log.appendLine("dialog", "configured surface cannot fit content: physical={}x{} title={s} msg_len={} (#306)", .{
                        configured.w,
                        configured.h,
                        self.dialog.title(),
                        self.dialog.message().len,
                    });
                }
                break :blk configured;
            }
            const want = self.applyCurrentDialogLayout();
            break :blk .{ .w = want.size.w, .h = want.size.h };
        };
        // viewport set_destination — buffer (physical) 를 surface (logical) 에
        // 1:1 매핑. compositor 자체 stretch 차단.
        if (self.dialog.viewport_id != 0 and w_logical > 0 and h_logical > 0) {
            try self.sendArgs(
                self.dialog.viewport_id,
                wp_viewport_request_set_destination,
                &.{ w_logical, h_logical },
            );
        }
        // 크기 변경 또는 buffer 부재 시 (재)생성.
        const need_new = self.dialog.active_buffer == null or self.dialog.buffer_w != physical.w or self.dialog.buffer_h != physical.h;
        if (need_new) {
            if (self.dialog.active_buffer) |*old| {
                self.destroyBufferObject(old.id);
                old.deinit();
                self.dialog.active_buffer = null;
            }
            const buffer = try self.createDialogBuffer(physical.w, physical.h);
            self.dialog.active_buffer = buffer;
            self.dialog.buffer_w = physical.w;
            self.dialog.buffer_h = physical.h;
        }
        if (self.dialog.active_buffer) |buffer| {
            try self.sendArgs(self.dialog.surface_id, 1, &.{ buffer.id, 0, 0 });
            try self.sendArgs(self.dialog.surface_id, 9, &.{
                0,
                0,
                @intCast(buffer.width),
                @intCast(buffer.height),
            });
            try self.sendNoArgs(self.dialog.surface_id, 6);
        }
        self.dialog.configured = true;
        log.appendLine("dialog", "configured logical={}x{} physical={}x{} wrap_px={} status_px={} rows={}/{} scroll_max={} icon={} fits={}", .{
            w_logical,
            h_logical,
            physical.w,
            physical.h,
            self.dialog.wrap_width,
            self.dialog.status_wrap_width,
            self.dialog.visible_message_rows,
            self.dialog.message_rows,
            self.dialog.message_scroll_max,
            self.dialog.show_icon,
            self.dialog.layout_fits,
        });
    }

    /// dialog_linux 의 info / error callback. cross-platform `dialog.show*` /
    /// `dialog.showAboutAlert` 가 종착점으로 도달.
    fn dialogShowInfoCb(ctx: *anyopaque, severity: dialog_mod.Severity, title: []const u8, message: []const u8) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.queueInfoDialog(severity, title, message, false);
    }

    fn dialogShowAboutCb(ctx: *anyopaque, title: []const u8, message: []const u8) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.queueInfoDialog(.info, title, message, true);
    }

    fn queueInfoDialog(self: *Client, severity: dialog_mod.Severity, title: []const u8, message: []const u8, is_about: bool) void {
        // #282 C1 — 즉시 열지 않고 deferred. 호출부(handleNewTab 등)가 dispatchBuffered
        // reentrant 라 여기서 createDialogSurface(roundtrip)를 돌리면 buffer corrupt.
        // title/message 는 호출부 stack buffer 일 수 있어 owned 로 복사.
        if (self.pending_info_msg_owned) |old| self.allocator.free(old);
        self.pending_info_msg_owned = null;
        const tlen = @min(title.len, self.pending_info_title_buf.len);
        const owned = self.allocator.dupe(u8, message) catch null;
        const mlen = if (owned) |full_message| blk: {
            self.pending_info_msg_owned = full_message;
            break :blk full_message.len;
        } else dialog_linux.copyMessage(&self.pending_info_msg_buf, message);
        @memcpy(self.pending_info_title_buf[0..tlen], title[0..tlen]);
        self.pending_info_title_len = tlen;
        self.pending_info_msg_len = mlen;
        self.pending_info_severity = severity;
        self.pending_info_is_about = is_about;
        self.pending_info_request = true;
        if (mlen != message.len) {
            log.appendLine("dialog", "deferred info message truncated at UTF-8 boundary original_len={} stored_len={} capacity={}", .{
                message.len,
                mlen,
                dialog_linux.message_capacity,
            });
        }
    }

    fn pendingInfoMessage(self: *const Client) []const u8 {
        if (self.pending_info_msg_owned) |message| return message;
        return self.pending_info_msg_buf[0..self.pending_info_msg_len];
    }

    fn clearPendingInfoMessage(self: *Client) void {
        if (self.pending_info_msg_owned) |message| self.allocator.free(message);
        self.pending_info_msg_owned = null;
    }

    /// #282 C1 — deferred info dialog 를 reentrancy 밖(main loop)에서 연다.
    /// 다른 dialog 가 이미 떠 있으면(About/confirm 등) 이번 info 는 버린다
    /// (advisory 알림 — 탭 한도/shell 소실). fire-and-forget 이라 pump 불필요.
    /// #496 1-b — sway 전역 핫키를 **물리 위치**로 등록한다. keymap 이 온 뒤에 한 번만
    /// 돈다 (`pending_sway_toggle_register` 주석 참고).
    ///
    /// 자리를 고르는 규칙이 1-a 와 같다 — 활성 layout 이 그 문자를 내면 **그 키**,
    /// 못 내면 US 자판에서 그 문자가 있던 자리. 판정할 수 없으면 (libxkbcommon 이
    /// keymap 조회 심볼을 안 내준다) 위치를 포기하고 예전처럼 keysym 으로 등록한다 —
    /// 핫키를 아예 잃는 것보다 낫다.
    ///
    /// **한 번 자리에 고정하면 group 전환에 영향받지 않는다.** 그래서 재등록이 없다 —
    /// 그것이 위치 등록을 고른 이유다. `bindsym` 으로 두면 활성 layout 이 바뀔 때마다
    /// 죽었다 살았다 한다.
    /// #700 — sway 가 설정을 다시 읽으면 IPC 로 건 것이 모두 사라진다. 단축키는 기존 등록
    /// 경로 (`drainSwayToggleRegister`) 를 다시 태우고, 창 규칙 (`for_window`) 도 다시 건다.
    /// 소켓이 끊기면 (sway 가 끝났다) 닫고 더 듣지 않는다.
    fn handleSwayReloadEvent(self: *Client) void {
        const reloaded = sway_ipc.readReloadEvent(self.sway_reload_fd) catch |err| {
            log.appendLine("sway", "reload subscription closed: {s}", .{@errorName(err)});
            closeFd(self.sway_reload_fd);
            self.sway_reload_fd = -1;
            return;
        };
        if (!reloaded) return;
        log.appendLine("sway", "config reloaded — registering the hotkey and window rules again", .{});
        sway_ipc.registerWindowRuleIfSway(self.rt, self.allocator, self.config);
        self.pending_sway_toggle_register = true;
    }

    /// #700 — Hyprland 이 설정을 다시 읽으면 런타임 바인딩이 모두 지워진다. config 번호마다
    /// 다시 맞춘다 (`shortcut_sync.resyncHyprland` — worker 여럿이 동시에 받아도 잠금으로
    /// 한 번씩 돌고, 뒤에 도는 쪽은 이미 걸린 것을 보고 아무것도 안 한다).
    fn handleHyprlandReloadEvent(self: *Client) void {
        const reloaded = hyprland_ipc.readReloadEvent(self.hyprland_reload_fd, &self.hyprland_event_tail) catch |err| {
            log.appendLine("hyprland", "reload subscription closed: {s}", .{@errorName(err)});
            closeFd(self.hyprland_reload_fd);
            self.hyprland_reload_fd = -1;
            return;
        };
        if (!reloaded) return;
        log.appendLine("hyprland", "config reloaded — registering the hotkeys again", .{});
        shortcut_sync_linux.resyncHyprland(self.rt, self.allocator);
    }

    fn drainSwayToggleRegister(self: *Client) void {
        if (!self.pending_sway_toggle_register) return;
        if (self.keyboard.keymap == null) return;
        self.pending_sway_toggle_register = false;

        // #496 1-c — 위치 표기는 **판정이 필요 없다.** 자리가 곧 답이라 layout 을 물어볼
        // 것이 없다. 라벨은 "지금 자판이 그 글자를 내는가" 를 물어야 하지만 자리는 아니다.
        const keycode: ?u16 = if (self.config.hotkey.code) |code|
            physical_key.evdev(code)
        else blk: {
            const keysym = self.config.hotkey.keysym;
            break :blk switch (self.keyboard.canProduceKeysym(keysym) orelse break :blk null) {
                true => self.keyboard.evdevKeycodeForKeysym(keysym),
                false => inner: {
                    const code = config_mod.fallbackCandidate(self.config.hotkey) orelse break :inner null;
                    break :inner physical_key.evdev(code.code);
                },
            };
        };

        // #510 — 실패하면 기록한다. 실제 안내 · 종료는 `fatalIfHotkeyClaimFailed` 몫이다.
        var reason_buf: [256]u8 = undefined;
        if (sway_ipc.registerToggleIfSway(self.rt, self.allocator, self.config, keycode, &reason_buf)) |reason| {
            self.recordHotkeyClaimFailure(messages.hotkey_owner_sway, "{s}", .{reason});
        }
    }

    /// #496 1-a — **비라틴 layout 에서 글자 단축키를 살린다.**
    ///
    /// 키릴 · 그리스 · 아랍 layout 에서는 그 자판의 어느 키도 라틴 글자를 내지 않아
    /// `ctrl+shift+w` 가 영원히 발동하지 않고, **다른 글자로 재바인딩해도 해결되지
    /// 않는다** (라틴 알파벳 전체가 없다). 그럴 때만 US 자판에서 그 글자가 있던
    /// **자리**로 대신 매칭하게 표를 채운다.
    ///
    /// **"그럴 때만" 이 요점이다.** 현재 keymap 이 그 글자를 낼 수 있으면 항목을
    /// 만들지 않는다 — AZERTY 는 `w` 를 낼 수 있으므로 fallback 이 없고, 따라서 `Z` 라
    /// 인쇄된 키 (US `w` 자리) 가 `close_tab` 을 발동시키지 않는다. 무조건 2 차 pass 를
    /// 돌리면 그 layout 에서 한 동작에 키가 둘 생기고 사용자가 설명할 수 없다.
    ///
    /// 판정할 수 없으면 (libxkbcommon 이 keymap 조회 심볼을 안 내준다) **아무것도
    /// 만들지 않는다.** "낼 수 없다" 로 읽으면 없어도 되는 fallback 이 생긴다.
    fn resolveBindingFallbacks(self: *Client) void {
        const bindings = self.config.key_bindings[0..self.config.key_binding_count];
        var resolved: usize = 0;
        for (bindings, 0..) |b, i| {
            self.binding_fallbacks[i] = null;
            const candidate = config_mod.fallbackCandidate(b.hotkey) orelse continue;
            const reachable = self.keyboard.canProduceKeysym(candidate.keysym) orelse continue;
            if (reachable) continue;
            self.binding_fallbacks[i] = candidate.code;
            resolved += 1;
        }
        if (resolved > 0) {
            // 이 로그가 있어야 "왜 이 키가 저 동작을 했는가" 를 사후에 설명할 수 있다.
            log.appendLine("keys", "latin fallback active for {d} binding(s) — layout cannot type their labels", .{resolved});
        }
    }

    /// #501 — 로드 실패 안내를 한 번 보여준다. **fatal 이 아니다** — 기본값으로 계속
    /// 돈다. 다른 다이얼로그가 떠 있으면 다음 iteration 으로 미룬다 (info 경로처럼
    /// 그냥 버리지 않는다 — 이 안내는 사용자가 놓치면 증상만 남는다).
    fn drainConfigNotice(self: *Client) void {
        if (self.dialog.active()) return;
        // #932 — 방금 뜬 일반 창의 포커스 요청이 먼저 나가야 한다 (`showMainBeforeNewInstancePrompt` 와
        // 같은 이유). 다음 바퀴 — 첫 frame callback 뒤 — 에 낸다.
        if (self.placed_focus_pending) return;
        if (self.pending_config_notice) |notice| {
            self.pending_config_notice = null;
            config_mod.showLoadNoticeText(self.rt, notice);
            // 한 iteration 에 하나만 낸다 — 위 호출이 방금 다이얼로그를 걸었으므로
            // 이어서 내면 `drainInfoRequest` 가 뒤엣것을 버린다.
            return;
        }
        // #655 — config 를 고쳐서 띄운 경우. 위 안내와 **같은 자리**에서 낸다: Wayland
        // backend 가 붙기 전에는 다이얼로그가 보이지 않아, 아이콘으로 띄운 사용자에게
        // 안내가 한 번도 닿지 않는다 (#501 이 고친 바로 그 구멍이다).
        if (self.pending_config_repair) {
            self.pending_config_repair = false;
            // #655 Linux 회차에서 **실제로 가려지는 것을 확인했다** — 터미널 layer surface 가
            // 편집기의 절반을 덮었다. `yieldTopmostUntilNextShow` 가 `set_layer` 로 비켜 준다
            // (version 가드는 그 함수 안에 있다). 콜백에 ctx 자리가 없어 (세 host 공용
            // 시그니처) macOS `g_window` · Windows `g_notice_window` 처럼 파일 전역을 쓴다 —
            // `showConfigNotice` 가 동기라 이 호출 동안만 산다.
            g_notice_client = self;
            defer g_notice_client = null;
            config_mod.showConfigNotice(self.rt, self.allocator, self.run_opts.isStressRun(), yieldTopmostForNotice);
        }
        // #701 — launcher 가 sway · Hyprland 자동 실행을 처음 넣었다는 안내. 위 안내와 같은 이유로
        // 창이 뜬 뒤 여기서 낸다. `-e` 측정 인스턴스는 가져가지 않는다 — 사용자의 창이 보여 줘야 한다.
        if (!self.desktop_notice_checked and !self.dialog.active()) {
            self.desktop_notice_checked = true;
            if (self.run_opts.isStressRun()) return;
            const notice = autostart_notice.take(self.rt, self.allocator) orelse return;
            defer notice.deinit(self.allocator);
            var buf: [2048]u8 = undefined;
            const text = std.mem.print(&buf, messages.desktop_autostart_added_format, .{ notice.desktop, notice.path, notice.line }) catch return;
            log.appendLine("desktop", "autostart notice shown ({s})", .{notice.desktop});
            dialog_mod.showInfo(self.rt, messages.desktop_autostart_added_title, text);
        }
    }

    fn drainInfoRequest(self: *Client) void {
        if (!self.pending_info_request) return;
        self.pending_info_request = false;
        defer self.clearPendingInfoMessage();
        if (self.dialog.active()) {
            log.appendLine("dialog", "deferred info dropped — another dialog active", .{});
            return;
        }
        const title = self.pending_info_title_buf[0..self.pending_info_title_len];
        const message = self.pendingInfoMessage();
        const result = if (self.pending_info_is_about)
            self.openAboutDialog(title, message)
        else
            self.openInfoDialog(self.pending_info_severity, title, message);
        result catch |err| {
            log.appendLine("dialog", "openInfoDialog failed: {s} — falling back to log only", .{@errorName(err)});
            if (self.pending_info_is_about) {
                self.openInfoDialog(.info, title, messages.about_prepare_failed_msg) catch |fallback_err| {
                    log.appendLine("dialog", "About fallback dialog failed: {s}", .{@errorName(fallback_err)});
                };
            }
        };
    }

    /// dialog_linux 의 confirm callback. step 4 — confirm dialog 띄움 + inner
    /// wayland event pump 로 사용자 선택 (OK / Cancel / Enter / Esc / external
    /// dismiss) 대기. 결과 반환.
    ///
    /// **reentrancy 안전성**: 호출 site (예: `app_controller.onQuitRequest`) 는
    /// *main loop 의 keyboard handler* 가 아니라 *deferred path* (Linux 의 경우
    /// Alt+F4 핸들러도 곧 deferred 으로 만듦 — main loop 의 quit check phase).
    /// 즉 *outer dispatchBuffered 안 호출 X* — inner pump 의 `pollAndDispatch`
    /// + `drainPendingDialogDismiss` 패턴 안전. dismiss 의 xdg-activation
    /// roundtrip 도 main loop 의 drain 시점에서 *outer pump cycle 밖* 에 처리.
    fn dialogIsOpenCb(ctx: *anyopaque) bool {
        const self: *Client = @ptrCast(@alignCast(ctx));
        return self.dialog.active();
    }

    /// #801 — 따로 할 일이 없다. layer-shell 경로의 overlay 는 overlay 층에 있고 키보드를
    /// 독점해서 (`keyboard_interactivity=exclusive`) 이미 맨 앞이다. xdg_toplevel fallback
    /// (sway) 은 떠 있는 floating 창이고, GNOME · Cinnamon 은 셸 확장이 hotkey 를 처리한다.
    fn dialogBringToFrontCb(ctx: *anyopaque) void {
        _ = ctx;
    }

    fn dialogShowConfirmCb(ctx: *anyopaque, title: []const u8, message: []const u8) bool {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.dialog.secondary_len = 0;
        return self.runConfirmDialog(.confirm, title, message);
    }

    /// #655 — 안내 + 그 자리에서 할 수 있는 일. `runConfirmDialog` 를 그대로 타되 두 번째
    /// 버튼의 글자를 갈아 끼우고, 그 버튼이 **창을 닫지 않게** 한다.
    fn dialogShowNoticeActionCb(ctx: *anyopaque, title: []const u8, message: []const u8, action_label: []const u8, on_action: *const fn () void) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const n = @min(action_label.len, self.dialog.secondary_buf.len);
        @memcpy(self.dialog.secondary_buf[0..n], action_label[0..n]);
        self.dialog.secondary_len = n;
        defer self.dialog.secondary_len = 0;
        self.notice_inline_action = on_action;
        defer self.notice_inline_action = null;
        _ = self.runConfirmDialog(.confirm, title, message);
    }

    /// [#521](https://github.com/ensky0/tildaz/issues/521) — 다이얼로그 펌프가 `SIGTERM` 을
    /// 삼키지 않게 하는 공통 판정.
    ///
    /// 아래 펌프들은 사용자가 버튼을 누를 때까지 돈다. **기다리는 것 자체는 의도다** —
    /// 안내를 읽지 않고 사라지면 안 된다. 문제는 그 사이 세션 로그아웃 · 재부팅이 보낸
    /// `SIGTERM` 이다. 핸들러는 플래그만 세우는데 (`signal_exit`) 펌프가 그것을 보지 않으면
    /// **신호가 무시된다** — 기본 동작 (즉시 종료) 을 없앤 셈이라 고치기 전보다 나쁘고,
    /// `signal_exit.zig` 의 주석이 정확히 이 함정을 경고한다. main loop 는 이미 보고 있었지만
    /// 펌프가 도는 동안에는 main loop 가 돌지 않는다.
    ///
    /// `running` 을 함께 내려서 **바깥 loop 도 같이 빠져나오게** 한다. 그 전이가 한 번뿐이라
    /// 펌프가 매 바퀴 불러도 로그는 한 줄만 남는다.
    fn signalExitRequested(self: *Client) bool {
        if (!signal_exit.requested()) return false;
        if (self.running) {
            self.running = false;
            log.appendLine("exit", "SIGTERM received while a dialog pump was running — leaving the pump", .{});
        }
        return true;
    }

    fn runConfirmDialog(self: *Client, kind: DialogOverlay.Kind, title: []const u8, message: []const u8) bool {
        // Confirm dialog 띄움. 실패 시 안전 default Cancel.
        std.debug.assert(kind == .confirm);
        self.openConfirmDialog(title, message) catch |err| {
            log.appendLine("dialog", "openConfirmDialog failed: {s} — default Cancel", .{@errorName(err)});
            return false;
        };

        // Inner pump — 결과 받을 때까지 (`pending_confirm_result != null`) 또는
        // app 종료 (`self.running == false`). 각 iteration 의 work 는 main loop
        // 의 그것과 일치 (dispatch / drain dismiss / drain exited tabs / dbus /
        // key repeat / redraw).
        while (self.running and self.pending_confirm_result == null) {
            // #521 — 신호가 오면 안전 default (Cancel) 로 빠진다. main loop 의 기존 검사가
            // 뒤이어 평소의 종료 경로를 태운다.
            if (self.signalExitRequested()) {
                self.pending_confirm_result = false;
                break;
            }
            self.pollAndDispatch(frame_poll_ms) catch |err| {
                log.appendLine("dialog", "confirm inner pump pollAndDispatch failed: {s} — break + Cancel", .{@errorName(err)});
                self.pending_confirm_result = false;
                break;
            };
            self.drainPendingDialogDismiss();
            self.drainDialogRepaint();
            self.drainExitedTabs();
            self.dispatchDbusMessages();
            self.maybeRepeatKey() catch {};
            if (self.session) |*session| {
                if (session.drainOutputForRender()) {
                    self.requestRedraw();
                }
            }
            self.maybeRedraw() catch {};
        }

        const result = self.pending_confirm_result orelse false;
        self.pending_confirm_result = null;
        log.appendLine("dialog", "confirm result={s} title={s}", .{ if (result) "OK" else "Cancel", title });
        return result;
    }

    /// #282 C2 — fatal 안내를 overlay 로 띄우고 사용자가 닫을 때까지(Enter / Esc /
    /// OK 클릭 / 창 닫기) event loop 를 pump 한 뒤 반환한다. info dialog 는
    /// fire-and-forget 이라 그냥 띄우고 exit 하면 paint 전에 프로세스가 죽어 아무것도
    /// 안 보인다(#282 F9). confirm pump(`runConfirmDialog`)와 같은 패턴이지만 결과값이
    /// 없고, main terminal surface 없이도 dialog 는 layer-shell overlay(exclusive
    /// keyboard) / 독립 xdg_toplevel 로 자체 focus·paint 하므로 startup 시점에도 동작한다.
    /// 호출자는 반환 후 exit 한다. backend 미가용(dialog 생성 실패) 시 즉시 반환 —
    /// 메시지는 호출자가 이미 stderr / log 에 남겼다.
    fn runFatalDialog(self: *Client, title: []const u8, message: []const u8) void {
        self.openInfoDialog(.err, title, message) catch |err| {
            log.appendLine("dialog", "openInfoDialog (fatal) failed: {s} — stderr/log only", .{@errorName(err)});
            return;
        };
        // dialog.kind 가 .none 이 되면(= dismiss 처리 완료) 종료. running=false(외부
        // 종료 신호)면 무한 대기 방지로 함께 탈출.
        while (self.running and self.dialog.kind != .none) {
            // #521 — 신호가 오면 안내를 접고 빠진다. 세 호출처 모두 이 함수 직후가
            // `std.process.exit(1)` 이라 그대로 종료된다. 그 시점엔 세션이 아직 없어서
            // (`ensureSessionGrid` 는 더 뒤) `deinit` 을 건너뛰어도 거둘 PTY 자식이 없다.
            if (self.signalExitRequested()) break;
            self.pollAndDispatch(frame_poll_ms) catch |err| {
                log.appendLine("dialog", "fatal dialog pump pollAndDispatch failed: {s} — break", .{@errorName(err)});
                break;
            };
            self.drainPendingDialogDismiss();
            self.drainDialogRepaint();
        }
    }

    fn dialogPromptHotkeyCb(ctx: *anyopaque, allocator: std.mem.Allocator, title: []const u8, message: []const u8, validator: dialog_mod.HotkeyValidator) ?[]u8 {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.prompt_validator = validator;
        defer self.prompt_validator = null;
        self.openPromptDialog(title, message) catch return null;
        // Inner pump — confirm pump(`runConfirmDialog`)와 동일 work 로 (#282 C4).
        // 이전엔 key repeat / PTY drain / redraw 를 생략해 캡처 dialog 동안
        // 배경 터미널이 정지했다 (Windows GetMessageW / macOS runModal 은 계속 그림).
        while (self.running and self.pending_prompt_result == null) {
            // #521 — 신호가 오면 취소로 빠진다 (`accepted = false` → 호출처가 `null` 을 받는다).
            if (self.signalExitRequested()) {
                self.pending_prompt_result = false;
                break;
            }
            self.pollAndDispatch(frame_poll_ms) catch {
                self.pending_prompt_result = false;
                break;
            };
            self.drainPendingDialogDismiss();
            self.drainDialogRepaint();
            self.drainExitedTabs();
            self.dispatchDbusMessages();
            self.maybeRepeatKey() catch {};
            if (self.session) |*session| {
                if (session.drainOutputForRender()) {
                    self.requestRedraw();
                }
            }
            self.maybeRedraw() catch {};
        }
        const accepted = self.pending_prompt_result orelse false;
        self.pending_prompt_result = null;
        if (!accepted) return null;
        return allocator.dupe(u8, self.dialog.input()) catch null;
    }

    fn drainNewInstanceRequest(self: *Client) void {
        if (!self.pending_new_instance_request) return;
        if (self.dialog.active()) return;
        self.pending_new_instance_request = false;
        self.showMainBeforeNewInstancePrompt() catch |err| {
            log.appendLine("dialog", "show main before new-instance prompt failed: {s}", .{@errorName(err)});
            return;
        };
        @import("../../new_instance.zig").handle(self.rt, self.allocator);
    }

    fn showMainBeforeNewInstancePrompt(self: *Client) !void {
        if (!self.surface_hidden) return;

        try self.handleActivatedToggle();
        // KWin Bug 503121 workaround는 surface/role/active buffer를 유지한 채
        // layer state를 재전송한다. KWin은 화면을 복원해도 새 configure/non-null
        // attach를 생략할 수 있어 protocol-state `mapped`가 false로 남는다. display
        // sync로 remap request 처리 순서를 보장한 뒤, configure가 왔다면 redraw까지
        // 수행하고 prompt 생성으로 진행한다. 다른 compositor의 recreate path는 아래서
        // 실제 non-null buffer attach (`mapped=true`)를 계속 기다린다.
        if (kwinCompositor(self.rt) and self.layer_surface_id != 0) {
            try self.roundtrip();
            try self.maybeRedraw();
            log.appendLine("dialog", "main remap processed before new-instance prompt (KWin)", .{});
            return;
        }

        var timer: Timer = .start(self.rt);
        // #932 — KWin 의 일반 창은 포커스 요청이 나갈 때까지 (첫 frame callback) 더 기다린다. 안내가
        // 먼저 뜨면 그 요청을 보내지 않아서 (`requestPlacedFocus`), 포커스 뺏기 방지 2 단계 이상에서
        // 본 창이 다른 창 뒤에 남는다.
        while (self.running and (!self.mapped or self.placed_focus_pending) and timer.read() < 5 * std.time.ns_per_s) {
            // #521 — 여기는 5 초 상한이 있어 신호를 영원히 삼키지는 않지만, 로그아웃을
            // 최대 5 초 늦출 이유가 없다. 빠져나가면 아래 `!self.mapped` 가 걸려 새 instance
            // prompt 를 접는다 — `running` 이 이미 false 라 곧 종료 경로로 간다.
            if (self.signalExitRequested()) break;
            try self.pollAndDispatch(frame_poll_ms);
            self.drainPendingDialogDismiss();
            self.drainExitedTabs();
            self.dispatchDbusMessages();
            // Fresh surface의 configure handler가 예약한 첫 frame을 이 bounded
            // pump 안에서 attach해야 mapped=true가 된다. outer main loop의 redraw는
            // 이 함수가 반환한 뒤라 여기서 기다리는 동안에는 실행될 수 없다.
            try self.maybeRedraw();
        }
        if (!self.mapped) return error.MainWindowShowTimeout;
        log.appendLine("dialog", "main window shown before new-instance prompt", .{});
    }

    fn logCapabilities(self: *Client) void {
        // #197 — production capabilities 요약 (once per boot). lifecycle 성격이라 [startup].
        log.appendLine(
            "startup",
            "wayland capabilities: compositor={} shm={} xdg_wm_base={} layer_shell={} text_input_v3={} data_device_manager={} primary_selection={} shortcuts_inhibit={} shm_xrgb8888={} shm_argb8888={} dmabuf={} dmabuf_modifiers={} gles_capable={} render_path={s}",
            .{
                self.caps.compositor.name != 0,
                self.caps.shm.name != 0,
                self.caps.xdg_wm_base.name != 0,
                self.caps.layer_shell.name != 0,
                self.caps.text_input_v3.name != 0,
                self.caps.data_device_manager.name != 0,
                self.caps.primary_selection_manager.name != 0,
                self.caps.keyboard_shortcuts_inhibit.name != 0,
                self.saw_xrgb8888,
                self.saw_argb8888,
                self.caps.linux_dmabuf.name != 0,
                self.dmabuf_mod_count,
                // #277 — GLES 렌더러(S2)가 이 환경에서 가능한가. 사용자 보고에서
                // "이 머신은 GPU 로 갈 수 있는가" 를 한 줄로 판정하는 값이다.
                self.gl_modifier != null,
                // #277 — 어느 경로로 그리는지. 사용자 보고를 진단할 때 첫 번째로
                // 볼 값이라 capability 줄에 같이 남긴다. 예전에는 GPU buffer 에 CPU 가
                // 그리는 `gpu-dmabuf` 도 있었다 (#764 에서 없앴다).
                if (self.gpu_enabled) @as([]const u8, "gpu-gl") else "software-shm",
            },
        );
    }

    fn bind(self: *Client, name: u32, interface: []const u8, bind_version: u32, new_id: u32) !void {
        var msg = Msg.init(registry_id, 0);
        try msg.putU32(name);
        try msg.putString(interface);
        try msg.putU32(bind_version);
        try msg.putU32(new_id);
        try msg.send(self.wayland_fd);
    }

    fn sendCreatePool(self: *Client, fd: posix.fd_t, size: i32, pool_id: u32) !void {
        var msg = Msg.init(self.shm_id, 0);
        try msg.putU32(pool_id);
        try msg.putI32(size);
        try msg.sendWithFd(self.wayland_fd, fd);
    }

    fn sendStringWithFd(self: *Client, id: u32, opcode: u16, text: []const u8, fd: posix.fd_t) !void {
        var msg = Msg.init(id, opcode);
        try msg.putString(text);
        try msg.sendWithFd(self.wayland_fd, fd);
    }

    fn sendNoArgs(self: *Client, id: u32, opcode: u16) !void {
        var msg = Msg.init(id, opcode);
        try msg.send(self.wayland_fd);
    }

    fn sendNewId(self: *Client, id: u32, opcode: u16, new_id: u32) !void {
        var msg = Msg.init(id, opcode);
        try msg.putU32(new_id);
        try msg.send(self.wayland_fd);
    }

    fn sendString(self: *Client, id: u32, opcode: u16, text: []const u8) !void {
        var msg = Msg.init(id, opcode);
        try msg.putString(text);
        try msg.send(self.wayland_fd);
    }

    fn sendArgs(self: *Client, id: u32, opcode: u16, args: []const u32) !void {
        var msg = Msg.init(id, opcode);
        for (args) |arg| try msg.putU32(arg);
        try msg.send(self.wayland_fd);
    }

    fn destroyBufferObject(self: *Client, id: u32) void {
        self.sendNoArgs(id, 0) catch {};
    }
};

/// L12-β — read thread callback. shell process exit (PTY EOF) 시 호출.
/// 직접 closeTab 면 self-join deadlock + multi-tab cascade 잘못된 종료. macOS
/// 패턴 동등 — buf 에 ptr append 만, main loop 의 `drainExitedTabs` 가 처리.
fn linuxTabExit(tab_ptr: usize, userdata: ?*anyopaque) void {
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    {
        client.pending_close_mutex.lockUncancelable(client.rt.io);
        defer client.pending_close_mutex.unlock(client.rt.io);
        client.pending_close_buf.append(client.allocator, tab_ptr) catch {};
    }
    // #770 — main loop 가 무한히 자고 있어도 탭을 닫게 깨운다. 출력 통보와 같은 eventfd 를 쓰되
    // coalescing 플래그는 건너뛴다 — 그 플래그는 출력용이고, 여기서 한 번 더 쓰는 것은 무해하다.
    if (client.output_eventfd >= 0) {
        const one: u64 = 1;
        _ = posix.system.write(client.output_eventfd, std.mem.asBytes(&one), @sizeOf(u64));
    }
}

/// #439 — PTY 출력이 ring 에 들어갔다는 통보. **PTY read thread 에서 불린다.**
///
/// `write(2)` 하나뿐이라 다른 스레드에서 불러도 안전하다 (`eventfd` 는 커널이 카운터를
/// 원자적으로 더한다). 카운터가 넘칠 일은 없다 — 최대값이 `u64` 최대 - 1 이고 메인 루프가
/// 매 iteration 비운다. 넘치더라도 `NONBLOCK` 이라 막히지 않고 `EAGAIN` 으로 떨어지는데,
/// 그때는 이미 통보가 밀려 있다는 뜻이라 잃을 것이 없다.
fn linuxOutputWake(userdata: ?*anyopaque) void {
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    if (client.output_eventfd < 0) return;
    if (client.output_wake_pending.swap(true, .acq_rel)) return;
    // #451 — `posix.write` 가 없어져 raw syscall 을 쓴다 (같은 파일의 clipboard 쓰기와
    // 같은 처리). `eventfd` 는 8 byte 를 원자적으로 더하므로 부분 쓰기가 없고, 실패해도
    // (`EAGAIN` = 카운터 포화) 이미 통보가 밀려 있다는 뜻이라 잃을 것이 없다.
    const one: u64 = 1;
    _ = posix.system.write(client.output_eventfd, std.mem.asBytes(&one), @sizeOf(u64));
}

/// #814 — ring 이 차서 read thread 가 잠들기 직전의 통보. **PTY read thread 에서 불린다.**
///
/// coalescing 플래그를 보지 않고 eventfd 를 **무조건** 쓴다. 메인 루프가 자는 채로 ring 이
/// 차면 두 스레드가 서로를 기다리며 다음 Wayland 사건까지 멈추는데, 이 통보가 그 멈춤을
/// 끊는다. `linuxOutputWake` 의 플래그가 어떤 이유로 어긋나도 (#814 의 원인이 그것이었다)
/// 폭포가 멈추지 않게 하는 안전망이다. macOS (`macOutputFull`) · Windows (`onOutputFull`)
/// 와 같은 역할이다 (#728).
fn linuxOutputFull(userdata: ?*anyopaque) void {
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    if (client.output_eventfd < 0) return;
    const one: u64 = 1;
    _ = posix.system.write(client.output_eventfd, std.mem.asBytes(&one), @sizeOf(u64));
}

// L12-β — tab_actions.Host callbacks. `user_data` 가 `*Client`. 모두 module-
// level fn 이라 ptr 가 static — host build 마다 fresh 해도 stable.

fn linuxTabInvalidate(host: *tab_actions.Host) void {
    const client: *Client = @ptrCast(@alignCast(host.user_data.?));
    client.gate.request();
}

/// `tab_actions.copyActiveSelection` 이 고른 텍스트를 Wayland clipboard 로 넘긴다 (#692 — 예전에는
/// Linux 만 같은 추출을 따로 했다).
///
/// ghostty `selectionString` 의 결과는 sentinel slice (할당 = len+1) 라 helper 가 그 타입 그대로
/// 해제한다. 여기서는 sentinel 없는 사본을 맡긴다 — `setSelectionText` 가 `[]const u8` (길이 N) 로
/// 해제하므로, sentinel 본을 넘기면 길이가 안 맞는다 (#189 의 "invalid free panic" 이 그것이었다).
/// `setSelectionText` 가 실패하면 사본은 우리가 해제한다 (`copyToSelectionChannel`).
fn linuxTabClipboardCopy(host: *tab_actions.Host, text: [:0]const u8) void {
    const client: *Client = @ptrCast(@alignCast(host.user_data.?));
    client.copyToSelectionChannel(&client.clipboard, text);
}

/// #657 — 마우스 선택을 PRIMARY 로 (`tab_actions.selectionFinished`). 해제 규칙은 위와 같다.
fn linuxTabPrimaryCopy(host: *tab_actions.Host, text: [:0]const u8) void {
    const client: *Client = @ptrCast(@alignCast(host.user_data.?));
    client.copyToSelectionChannel(&client.primary, text);
}

/// #266 — 프로그램이 OSC 52 로 쓴 글자. `c` 는 CLIPBOARD, `s` · `p` 는 PRIMARY 다 (foot 와
/// 같다). 마우스 복사와 같은 채널을 타고, 해제 규칙도 위와 같다. set_selection 의 serial 은
/// 마우스 복사처럼 마지막 입력의 것을 쓴다 — foot 도 같다.
fn linuxClipboardWrite(userdata: ?*anyopaque, target: session_core.SessionCore.ClipboardTarget, text: [:0]const u8) void {
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    const ch = switch (target) {
        .clipboard => &client.clipboard,
        .primary => &client.primary,
    };
    client.copyToSelectionChannel(ch, text);
}

/// #877 — 마지막 탭이 닫혔을 때 숨김 설정이면 새 셸로 이어 간다.
fn linuxTabKeepAlive(host: *tab_actions.Host) bool {
    const client: *Client = @ptrCast(@alignCast(host.user_data.?));
    var h = client.actionHost() orelse return false;
    return app_actions.keepAliveAfterLastTab(&h, client.config.on_last_tab_close);
}

fn linuxTabTerminate(host: *tab_actions.Host) void {
    const client: *Client = @ptrCast(@alignCast(host.user_data.?));
    client.shell_exited.store(true, .release);
}

pub fn runBaselineWindow(
    rt: Runtime,
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    opts: run_options.RunOptions,
    shell_extension_status: gsettings_hotkey.Status,
) !void {
    // #198 / #230 — single-instance. 이미 살아있는 인스턴스가 있으면 toggle 신호만
    // 보내고 종료해 기존 인스턴스를 보여준다. #267 이후 중복 재실행(앱 아이콘 /
    // autostart)은 launcher 의 advisory lock 이 먼저 차단하므로, 이 분기는 lock
    // 파일 훼손 같은 edge 에서만 도달하는 잔존 방어층이다. socket 을 빼앗지
    // 않으므로 orphan/hotkey 라우팅 깨짐 없음. Client.init(wayland 연결) *전에*
    // 검사 — 두 번째 인스턴스가 창을 안 만든다.
    // #382 — 측정 모드는 single-instance 검사를 건너뛴다. 그러지 않으면 평소 쓰는
    // TildaZ 가 이미 있을 때 toggle 만 보내고 종료해서 (아래 `AlreadyRunning` 분기)
    // 측정용 창이 아예 뜨지 않는다. socket 도 만들지 않아 기존 인스턴스의 hotkey
    // 라우팅을 건드리지 않는다.
    const listener_fd: posix.fd_t = if (opts.isStressRun()) -1 else single_instance.createListener(rt) catch |err| switch (err) {
        error.AlreadyRunning => {
            log.appendLine("toggle-ipc", "already running — sending toggle to existing instance + exiting", .{});
            single_instance.sendToggle(rt, @import("../../instance_context.zig").requireWorkerIndex()) catch |e| {
                log.appendLine("toggle-ipc", "delegate toggle failed: {s}", .{@errorName(e)});
            };
            return;
        },
        // 그 외(권한 등)는 fatal 아님 — listener 없이 진행 (graceful degrade).
        else => blk: {
            log.appendLine("toggle-ipc", "listener disabled: {s}", .{@errorName(err)});
            break :blk @as(posix.fd_t, -1);
        },
    };
    var client = try Client.init(rt, allocator, cfg, opts);
    defer client.deinit();
    client.toggle_listener_fd = listener_fd;
    // #880 — registry 를 읽기 (`client.run`) 전에 넣어야 한다. 이 값으로 layer-shell 을 건너뛸지 정한다.
    client.shell_extension_status = shell_extension_status;
    // #207 — toggle listener가 준비된 직후, sway 세션이면 `tildaz --toggle`을 sway의
    // `bindsym` 으로 자동 등록 (config = source of truth). 비-sway 면 no-op.
    // 측정 모드는 자기 단축키를 DE 에 등록하지 않는다 (#382) — 사용자의 기존 binding 을
    // 덮어쓰면 측정이 끝난 뒤에도 그 상태가 남는다.
    // #458 — SIGTERM 을 정상 종료로 바꾼다. **검사하는 쪽과 같은 자리에서 건다** —
    // 핸들러만 걸고 아무도 플래그를 안 보면 SIGTERM 이 무시돼 앱이 안 죽는다 (기본 동작을
    // 없앤 셈이라 지금보다 나쁘다). Linux 는 아래 main loop 가 `signal_exit.requested()` 를
    // 매 바퀴 검사하므로 여기서 거는 것이 안전하다. macOS · Windows 는 loop 구조가 달라
    // 각자의 host 가 검사를 갖출 때 함께 건다.
    signal_exit.install();
    // #770 — main loop 는 그릴 것이 없으면 무한히 잔다. SIGTERM 이 출력 통보 eventfd 에 써서 깨운다
    // (`posix.poll` 은 `EINTR` 에서 다시 기다려 시그널만으로는 깨지 않는다).
    signal_exit.setWakeFd(client.output_eventfd);
    // #454 — 이 호출도 `client.is_sway` (peer PID 비교) 뒤에 있어야 한다. 렌더링하지
    // 않는 compositor 에 bindsym 을 등록하는 것은 무의미하고, 무엇보다 stale `SWAYSOCK`
    // 이 **응답 없는 소켓**을 가리키면 `runCommand` 의 read 가 부팅을 영원히 막는다
    // (KDE 실기 — mute 소켓 시뮬레이션에서 boot 로그 후 hang 확정).
    // #496 1-b — 등록을 loop 로 미룬다. 위치 (`bindcode`) 로 등록하려면 keymap 이
    // 필요한데 여기서는 아직 오지 않았다 (`pending_sway_toggle_register` 주석).
    if (!opts.isStressRun() and client.is_sway) client.pending_sway_toggle_register = true;
    // #454 — sway 면 창 규칙(`for_window`)을 **창을 만들기 전에** 등록한다. layer-shell 을
    // 쓰지 않는 대신 배치를 이 규칙이 맡는다. `client.run()` 안에서 창이 뜨므로 순서가
    // 여기서 보장된다. 측정 인스턴스는 제외 — 사용자의 드롭다운이 아니다 (#382).
    // gate 는 `client.is_sway` (peer PID 비교) 다 — SWAYSOCK 존재만 보면 stale 변수가
    // 남은 KDE 세션에서 무의미한 IPC 시도가 나간다 (`isSwayCompositor` 주석).
    if (!opts.isStressRun() and client.is_sway) sway_ipc.registerWindowRuleIfSway(rt, allocator, cfg);
    // #700 — 데스크톱이 설정을 다시 읽으면 IPC 로 건 단축키가 사라진다. 그 소식을 듣는다.
    // 측정 인스턴스는 단축키를 걸지 않으므로 듣지도 않는다.
    if (!opts.isStressRun()) {
        if (client.is_sway) client.sway_reload_fd = sway_ipc.subscribeReload(rt, allocator) orelse -1;
        if (currentDesktopContains(rt, "hyprland")) client.hyprland_reload_fd = hyprland_ipc.subscribeReload(rt) orelse -1;
    }
    client.run() catch |err| switch (err) {
        // #613 — main loop 의 `pollAndDispatch` 는 이 오류를 안에서 잡지만, 종료를 **write 로 먼저** 만나면
        // (`maybeRedraw` · `maybeRepeatKey` 등 `try` 로 올라오는 송신) 여기까지 온다. 어느 쪽이든 compositor 가
        // 먼저 끝난 것이라 정상 종료다 — 위 `defer client.deinit()` 이 PTY 자식을 거둔다 (#129). 통합 회차
        // `headless-check_linux.sh compositor-exit` 가 이 경로를 잡아냈다 (가상 키보드가 붙은 채 `swaymsg exit`).
        error.WaylandConnectionClosed => {
            log.appendLine("exit", "compositor closed the connection — shutting down", .{});
            return;
        },
        else => return err,
    };
}

/// #577 — **창도 PTY 도 없이 fatal 다이얼로그 하나만 띄운다.**
///
/// launcher (`main.zig` 의 `runLauncher`) 는 `host.run` 을 거치지 않아 `Client` 가 아예
/// 없다. 그래서 Linux 에서는 기동 실패 안내가 `log.userFacing` 으로 stderr + 로그에만
/// 갔고, `.desktop` (메뉴 · autostart) 실행에서 stderr 는 어디에도 붙지 않으므로
/// **사용자는 아무것도 보지 못했다.** Windows (`MessageBoxW`) · macOS (`NSAlert`) 는 OS 가
/// 모달을 주므로 같은 자리에서 그냥 떴다 — SPEC §0 #1 (세 platform 동등) 이 깨진 자리다.
///
/// 그릴 수 있는 근거: dialog 는 **자기 layer-shell surface** 이고 항상 `wl_shm` 이라
/// (GPU 불필요) Wayland 연결 + globals + keyboard 까지만 있으면 된다. 그리고
/// `runFatalDialog` 는 이미 "터미널 세션이 없는 상태에서 blocking 안내" 를 하는 경로다
/// (#282 C2 — 그 함수 주석의 *"그 시점엔 세션이 아직 없어서 `deinit` 을 건너뛰어도 거둘
/// PTY 자식이 없다"*). 여기서는 그 상태를 **처음부터** 만든다.
///
/// config 는 **기본값**을 쓴다 (`Config{}`). 이 경로가 알리는 것은 config 과 무관한
/// 실패 (spawn 실패 · lock 실패 · worker 무응답) 이고, 애초에 config 을 읽지 못한
/// 실행일 수도 있다. 다이얼로그 폰트도 시스템 폰트로 고정한다 — 사용자 폰트 설정이
/// 잘못됐을 가능성을 이 화면이 다시 밟지 않게 한다 (폰트 오류 안내가 쓰는 것과 같은
/// 이유, #406).
///
/// **`deinit` 을 부르지 않는다.** 호출처가 곧 `exit(1)` 하고, 이 시점에는 거둘 PTY
/// 자식도 KDE 등록도 없다 (`runFatalDialog` 의 세 기존 호출처와 같은 성질).
///
/// 실패하면 **조용히 돌아간다.** 호출처가 이미 stderr + 로그에 같은 문구를 남겼으므로,
/// 여기서 또 오류를 내면 "안내를 못 띄웠다" 가 원래 오류를 덮는다.
pub fn showFatalStandalone(rt: Runtime, allocator: std.mem.Allocator, title: []const u8, message: []const u8) void {
    const cfg = config_mod.Config{};
    var client = Client.init(rt, allocator, &cfg, .{}) catch |err| {
        // Wayland 연결 자체가 안 되는 환경 (headless · X11 세션). `Client.init` 이
        // socket path 와 env 를 이미 stderr + 로그에 남겼다 (`reportWaylandSocketFailure`).
        log.appendLine("dialog", "standalone fatal dialog unavailable: {s} — stderr/log only", .{@errorName(err)});
        return;
    };
    // 사용자 폰트 설정과 무관하게 읽히게 한다.
    client.renderer.dialog_use_system_font = true;

    // `Client.run` 의 앞부분과 **같은 순서**다 — registry → globals → keyboard. GPU
    // (`initGpuIfAvailable`) 와 전역 hotkey 등록은 건너뛴다: dialog 는 `wl_shm` 으로
    // 그리고, 곧 종료할 프로세스가 KDE 단축키 레지스트리를 건드릴 이유가 없다.
    client.bringUpForDialog() catch |err| {
        log.appendLine("dialog", "standalone fatal dialog bring-up failed: {s} — stderr/log only", .{@errorName(err)});
        return;
    };

    client.runFatalDialog(title, message);
}

/// #869 — **창도 PTY 도 없이 `Key Identifier Tool` 하나만 띄운다** (`tildaz --key`).
///
/// `showFatalStandalone` 과 같은 길이다 — Wayland 연결 · globals · keyboard 까지만 올리고
/// dialog surface 하나를 그린다. TildaZ 가 숨어 있거나 뜨지 못할 때 쓰는 진입점이라 config 는
/// 읽지 않고 (기본값), 글꼴도 시스템 글꼴로 고정한다.
///
/// Wayland 에 연결할 수 없으면 조용히 돌아간다 — 그때는 그릴 방법이 없다 (#869 사용자 결정).
/// `Client.init` 이 socket path 와 env 를 이미 stderr + 로그에 남겼다.
pub fn runKeyToolStandalone(rt: Runtime, allocator: std.mem.Allocator) void {
    const cfg = config_mod.Config{};
    var client = Client.init(rt, allocator, &cfg, .{}) catch |err| {
        log.appendLine("key-tool", "standalone dialog unavailable: {s}", .{@errorName(err)});
        return;
    };
    client.renderer.dialog_use_system_font = true;
    client.bringUpForDialog() catch |err| {
        log.appendLine("key-tool", "standalone dialog bring-up failed: {s}", .{@errorName(err)});
        return;
    };
    // `Copy` · `Close` 를 마우스로도 누를 수 있게 한다. 없어도 Enter · Esc 로 된다.
    client.createPointerIfAvailable() catch {};
    // 클립보드는 있으면 쓴다. 없어도 이름은 터미널에 찍힌다 (`echo`).
    client.createSelectionDevicesIfAvailable() catch |err| {
        log.appendLine("key-tool", "clipboard unavailable: {s} — the name is still printed", .{@errorName(err)});
    };
    // `key_tool.prompt` 는 `dialog.promptHotkey` 로 들어온다 — 그 뒤가 이 client 다.
    dialog_linux.registerCallbacks(.{
        .ctx = &client,
        .show_info = Client.dialogShowInfoCb,
        .show_about = Client.dialogShowAboutCb,
        .show_confirm = Client.dialogShowConfirmCb,
        .show_notice_action = Client.dialogShowNoticeActionCb,
        .prompt_hotkey = Client.dialogPromptHotkeyCb,
        .is_open = Client.dialogIsOpenCb,
        .bring_to_front = Client.dialogBringToFrontCb,
    });
    defer dialog_linux.unregisterCallbacks();
    const Copy = struct {
        fn copy(ctx: *anyopaque, text: [:0]const u8) void {
            const c: *Client = @ptrCast(@alignCast(ctx));
            c.copyToSelectionChannel(&c.clipboard, text);
        }
    };
    key_tool.run(rt, allocator, .{ .copier = .{ .ctx = &client, .copy_fn = Copy.copy }, .echo = true });
}

const Msg = struct {
    buf: [512]u8 = undefined,
    len: usize = 8,
    id: u32,
    opcode: u16,

    fn init(id: u32, opcode: u16) Msg {
        return .{ .id = id, .opcode = opcode };
    }

    fn putU32(self: *Msg, value: u32) !void {
        if (self.len + 4 > self.buf.len) return error.WaylandMessageTooLarge;
        writeU32(self.buf[self.len..][0..4], value);
        self.len += 4;
    }

    fn putI32(self: *Msg, value: i32) !void {
        try self.putU32(@bitCast(value));
    }

    fn putString(self: *Msg, value: []const u8) !void {
        const wire_len = value.len + 1;
        const padded = align4(wire_len);
        if (self.len + 4 + padded > self.buf.len) return error.WaylandMessageTooLarge;
        try self.putU32(@intCast(wire_len));
        @memcpy(self.buf[self.len..][0..value.len], value);
        self.buf[self.len + value.len] = 0;
        @memset(self.buf[self.len + wire_len .. self.len + padded], 0);
        self.len += padded;
    }

    fn finish(self: *Msg) []const u8 {
        writeU32(self.buf[0..4], self.id);
        const word = (@as(u32, @intCast(self.len)) << 16) | self.opcode;
        writeU32(self.buf[4..8], word);
        return self.buf[0..self.len];
    }

    fn send(self: *Msg, wayland_fd: posix.fd_t) !void {
        unix_socket.writeAll(wayland_fd, self.finish()) catch |err| switch (err) {
            // #613 — compositor 가 먼저 끝난 것을 read (poll 의 HUP) 가 아니라 write 로 먼저 만난 경우.
            // 같은 이름으로 올려야 main loop · `runBaselineWindow` 의 정상 종료 판정이 한 자리에 모인다.
            error.PeerClosed => return error.WaylandConnectionClosed,
            error.WriteFailed => return error.WriteFailed,
        };
    }

    fn sendWithFd(self: *Msg, wayland_fd: posix.fd_t, fd: posix.fd_t) !void {
        const bytes = self.finish();
        var iov = [_]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};

        const fd_payload_size = @sizeOf(c_int);
        const control_len = cmsgLen(fd_payload_size);
        var control: [cmsgSpace(fd_payload_size)]u8 align(@alignOf(Cmsghdr)) = @splat(0);
        const hdr: *Cmsghdr = @ptrCast(@alignCast(&control));
        hdr.* = .{
            .len = control_len,
            .level = linux.SOL.SOCKET,
            .type = 1, // SCM_RIGHTS
        };
        const fd_i32: c_int = fd;
        const data_offset = cmsgAlign(@sizeOf(Cmsghdr));
        @memcpy(control[data_offset..][0..fd_payload_size], std.mem.asBytes(&fd_i32));

        const msg = posix.msghdr_const{
            .name = null,
            .namelen = 0,
            .iov = iov[0..].ptr,
            .iovlen = iov.len,
            .control = control[0..].ptr,
            .controllen = control_len,
            .flags = 0,
        };
        // #451 — `posix.sendmsg` 도 없어졌다. `SCM_RIGHTS` 를 표현할 길이 `Io.net` 에
        // 없으므로 (`unix_socket.zig`) raw syscall 로 내린다. `MSG_NOSIGNAL` 은 #613 — compositor 가
        // 먼저 끝난 뒤의 송신이 SIGPIPE 로 프로세스를 죽이지 않게 (`unix_socket.writeAll` 과 같은 이유).
        const rc = posix.system.sendmsg(wayland_fd, &msg, linux.MSG.NOSIGNAL);
        if (unix_socket.checkErr(rc)) |e| switch (e) {
            .PIPE, .CONNRESET => return error.WaylandConnectionClosed, // #613 — `Msg.send` 와 같은 판정
            else => return error.WaylandFdWriteFailed,
        };
        if (@as(usize, @intCast(rc)) != bytes.len) return error.WaylandShortFdWrite;
    }
};

const Cmsghdr = extern struct {
    len: usize,
    level: c_int,
    type: c_int,
};

const Parser = struct {
    buf: []const u8,
    pos: usize = 0,

    fn readU32(self: *Parser) !u32 {
        if (self.pos + 4 > self.buf.len) return error.WaylandBadMessage;
        const v = wayland_minimal_readU32(self.buf[self.pos..][0..4]);
        self.pos += 4;
        return v;
    }

    fn readString(self: *Parser) ![]const u8 {
        const wire_len = try self.readU32();
        if (wire_len == 0) return error.WaylandBadMessage;
        const len_usize: usize = @intCast(wire_len);
        const padded = align4(len_usize);
        if (self.pos + padded > self.buf.len) return error.WaylandBadMessage;
        const raw = self.buf[self.pos .. self.pos + len_usize];
        self.pos += padded;
        if (raw[raw.len - 1] != 0) return error.WaylandBadMessage;
        return raw[0 .. raw.len - 1];
    }
};

/// Wayland compositor 의 Unix 소켓에 연결한다 — 예전 `std.net.connectUnixSocket` 자리
/// ([#451](https://github.com/ensky0/tildaz/issues/451)).
///
/// `CLOEXEC` 를 붙인다. 이 fd 는 PTY 자식에게 물려줄 이유가 없고, 새는 fd 는 compositor 가
/// 연결이 닫힌 것을 늦게 알아채는 원인이 된다.
fn connectWaylandSocket(path: []const u8) !posix.fd_t {
    const fd = try unix_socket.openSocket(posix.SOCK.CLOEXEC);
    errdefer unix_socket.closeFd(fd);
    try unix_socket.connect(fd, path);
    return fd;
}

/// `connectWaylandSocket` 실패 컨텍스트를 log + stderr 에 같이 남긴다. 사용자
/// 메시지 텍스트는 `messages.linux_wayland_socket_unavailable_format` 단일
/// 진입점 (AGENTS.md "사용자 표시 텍스트 / 다이얼로그" 정책). env 값은
/// `(unset)` 로 정직하게 노출 — X11 세션일 때 `WAYLAND_DISPLAY=(unset)` /
/// `XDG_SESSION_TYPE=x11` 가 보이면 즉시 원인 식별 가능.
fn reportWaylandSocketFailure(
    rt: Runtime,
    allocator: std.mem.Allocator,
    path: []const u8,
    err: anyerror,
) void {
    const display_owned = rt.envAlloc(allocator, "WAYLAND_DISPLAY") catch null;
    defer if (display_owned) |s| allocator.free(s);
    const session_owned = rt.envAlloc(allocator, "XDG_SESSION_TYPE") catch null;
    defer if (session_owned) |s| allocator.free(s);
    const runtime_owned = rt.envAlloc(allocator, "XDG_RUNTIME_DIR") catch null;
    defer if (runtime_owned) |s| allocator.free(s);

    const display_str: []const u8 = if (display_owned) |s| s else "(unset)";
    const session_str: []const u8 = if (session_owned) |s| s else "(unset)";
    const runtime_str: []const u8 = if (runtime_owned) |s| s else "(unset)";

    // #197 — 사용자 메시지(path / errno / 환경변수 3종 포함 = 진단 정보 전부)를
    // 한 번 렌더해 stderr + 로그 양쪽에 동일하게. 이전엔 compact 진단 한 줄을
    // 따로 log 하고 friendly 본문을 따로 print 해 같은 데이터를 두 번 포맷했음.
    var buf: [1536]u8 = undefined;
    const text = std.mem.print(
        &buf,
        messages.linux_wayland_socket_unavailable_format,
        .{ path, @errorName(err), display_str, session_str, runtime_str },
    ) catch messages.run_failed_fallback_msg;
    log.userFacing("fatal", text);
}

/// #701 — launcher 도 지금 compositor 를 알아보려고 이 경로에 잠깐 붙는다
/// (`desktop_setup/linux.zig` 의 `currentCompositor`).
pub fn waylandSocketPath(rt: Runtime, allocator: std.mem.Allocator) ![]u8 {
    if (rt.envAlloc(allocator, "WAYLAND_DISPLAY")) |display| {
        if (display.len > 0 and display[0] == '/') return display;
        errdefer allocator.free(display);
        const runtime = try rt.envAlloc(allocator, "XDG_RUNTIME_DIR");
        defer allocator.free(runtime);
        const path = try allocator.print("{s}/{s}", .{ runtime, display });
        allocator.free(display);
        return path;
    } else |_| {
        const runtime = try rt.envAlloc(allocator, "XDG_RUNTIME_DIR");
        defer allocator.free(runtime);
        return allocator.print("{s}/wayland-0", .{runtime});
    }
}

fn fillBuffer(memory: []u8, width: i32, height: i32, stride: i32) void {
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const s: usize = @intCast(stride);
    for (0..h) |y| {
        for (0..w) |x| {
            const green: u32 = @intCast(92 + (x * 80 / @max(w, 1)));
            const blue: u32 = @intCast(48 + (y * 70 / @max(h, 1)));
            // ARGB8888 — alpha=255 (fully opaque). 이 fallback path 는
            // session 미연결 placeholder 라 사용자 opacity 적용 무의미.
            const color: u32 = (0xFF << 24) | (0x24 << 16) | (green << 8) | blue;
            writeU32(memory[y * s + x * 4 ..][0..4], color);
        }
    }
}

/// Surface-local pointer 좌표는 서로 비교할 수 없으므로, terminal text cursor는
/// main surface 위에서만 선택한다. Dialog surface는 같은 좌표가 terminal cell
/// 범위와 겹쳐도 기본 arrow를 유지한다.
/// 포인터가 main surface 의 어디에 있는가 — 커서 모양의 근거. #483 4c 로 분할선 둘이 늘었다.
/// #647 — `link` 는 포인터 아래가 클릭 가능한 링크일 때. 밑줄과 같은 규칙으로 **수식키를
/// 보지 않는다** (여는 데만 `Ctrl` 이 필요하다).
/// #655 — config 안내의 `Open Config` 가 바깥 앱을 띄우기 직전에 비켜 주기 위한 자리.
/// `showConfigNotice` 의 콜백이 ctx 를 받지 않아 (세 host 공용 시그니처) 여기에 둔다.
/// 그 호출이 동기라 **그 동안만** 살아 있고, 부르는 쪽이 `defer` 로 비운다.
var g_notice_client: ?*Client = null;

/// #932 — `system_open.linux_deferred_open` 훅이 Client 를 찾는 자리. 그 훅은 세 OS 공용
/// 호출부 (`app_actions` · `link` · config 안내) 가 ctx 없이 부른다. `run` 이 채우고 `deinit` 이 비운다.
var g_open_client: ?*Client = null;

fn deferredOpenHook(path: []const u8) bool {
    const c = g_open_client orelse return false;
    return c.requestExternalOpen(path);
}

fn yieldTopmostForNotice() void {
    if (g_notice_client) |c| c.yieldTopmostUntilNextShow();
}

const PointerRegion = enum { other, cell, separator_v, separator_h, link };

/// #483 4c — 분할선 드래그 상태 (`Client.sep_drag`).
const SepDrag = struct {
    node: u8,
    axis: pane_layout.Axis,
    /// 분할 축의 포인터 좌표 (세로 분할선이면 x, 가로면 y).
    px: i32,
};

fn cursorShapeForSurface(focused_surface_id: u32, main_surface_id: u32, region: PointerRegion) u32 {
    if (focused_surface_id == 0 or focused_surface_id != main_surface_id) return wp_cursor_shape_v1_default;
    return switch (region) {
        .cell => wp_cursor_shape_v1_text,
        .link => wp_cursor_shape_v1_pointer,
        .separator_v => wp_cursor_shape_v1_col_resize,
        .separator_h => wp_cursor_shape_v1_row_resize,
        .other => wp_cursor_shape_v1_default,
    };
}

test "#314 dialog surface keeps arrow cursor while main text areas use I-beam" {
    try std.testing.expectEqual(
        wp_cursor_shape_v1_default,
        cursorShapeForSurface(200, 100, .cell),
    );
    try std.testing.expectEqual(
        wp_cursor_shape_v1_text,
        cursorShapeForSurface(100, 100, .cell),
    );
    try std.testing.expectEqual(
        wp_cursor_shape_v1_default,
        cursorShapeForSurface(100, 100, .other),
    );
    try std.testing.expectEqual(
        wp_cursor_shape_v1_default,
        cursorShapeForSurface(0, 0, .cell),
    );
    // #483 4c — 분할선 위는 리사이즈 커서, 다른 surface 위에서는 여전히 기본.
    try std.testing.expectEqual(wp_cursor_shape_v1_col_resize, cursorShapeForSurface(100, 100, .separator_v));
    try std.testing.expectEqual(wp_cursor_shape_v1_row_resize, cursorShapeForSurface(100, 100, .separator_h));
    try std.testing.expectEqual(wp_cursor_shape_v1_default, cursorShapeForSurface(200, 100, .separator_v));
}

/// paste 인입으로 받아들일 mime. 셋 중 하나만 광고돼도 paste 가능. 셋 다
/// UTF-8 plain text 표기 — 우리는 byte 그대로 PTY 로 넣으므로 charset
/// fallback 가공 없음.
fn isAcceptableTextMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, clipboard_mime_utf8) or
        std.mem.eql(u8, mime, clipboard_mime_utf8_string) or
        std.mem.eql(u8, mime, clipboard_mime_text_plain);
}

/// wl_fixed_t (signed 24.8 fixed-point packed in i32) 논리 좌표 → 물리 픽셀 인덱스.
/// `Client.fixedLogicalToPhysicalPx` 의 계산부로, Client 없이 검증할 수 있게
/// file-scope 순수 함수로 둔다.
///
/// 나눗셈이 한 번뿐인 것이 핵심이다 — `wl_fixed` 를 논리 정수로 자른 뒤 배율을
/// 곱하면 정밀도를 먼저 버려 결과가 한쪽으로 치우친다 (#552).
///
/// surface 좌표는 음수가 정상 흐름엔 안 들어오지만 leave 직후 등 edge case 가 있다.
/// `@divFloor` 라 바깥 점이 음수로 남고, pixelToCell 의 범위 검사가 그것을 reject
/// 한다 (예전 `@divTrunc` 는 논리 -0.5 를 0 으로 만들어 안쪽으로 보이게 했다).
fn physicalPxForFixedLogical(fixed: i32, scale_num: u32) i32 {
    const num: i64 = @intCast(scale_num);
    const den: i64 = @as(i64, fractional_scale_denominator) * 256;
    return @intCast(@divFloor(@as(i64, fixed) * num, den));
}

test "#552 포인터 좌표는 논리 정수로 자르지 않고 고정소수점에서 곱한다" {
    const s17: u32 = 204; // 1.7x
    const fx = struct {
        fn v(whole: i32, two_fifty_sixths: i32) i32 {
            return whole * 256 + two_fifty_sixths;
        }
    };

    // 논리 100.996 → 171.69 → 171. 논리 정수로 먼저 자르면 170 이었다.
    try std.testing.expectEqual(@as(i32, 171), physicalPxForFixedLogical(fx.v(100, 255), s17));
    // 논리 10.996 → 18.69 → 18. 자르면 17 이었다.
    try std.testing.expectEqual(@as(i32, 18), physicalPxForFixedLogical(fx.v(10, 255), s17));
    // 논리 정수 자리는 자르던 때와 같아야 한다 — 회귀 가드.
    try std.testing.expectEqual(@as(i32, 170), physicalPxForFixedLogical(fx.v(100, 0), s17));

    // 내림이다 (반올림 아님) — 점이 들어 있는 픽셀 인덱스라서.
    try std.testing.expectEqual(@as(i32, 1), physicalPxForFixedLogical(fx.v(1, 0), s17)); // 1.7 → 1

    // fractional 미advertise (120) 는 논리 = 물리.
    try std.testing.expectEqual(@as(i32, 100), physicalPxForFixedLogical(fx.v(100, 0), 120));
    try std.testing.expectEqual(@as(i32, 100), physicalPxForFixedLogical(fx.v(100, 255), 120));

    // surface 바깥 (음수) 은 음수로 남아야 한다 — `@divTrunc` 는 -0.5 를 0 으로 만들어
    // 바깥 점을 안쪽으로 보이게 했다.
    try std.testing.expectEqual(@as(i32, -1), physicalPxForFixedLogical(-128, s17)); // 논리 -0.5
}

/// logical 크기 → physical buffer 크기. `Client.logicalToPhysicalSize` 의 계산부로,
/// Client 없이 검증할 수 있게 file-scope 순수 함수로 둔다.
///
/// 반올림은 **0 에서 먼 쪽** (half away from zero) 이다 — `fractional-scale-v1` 의
/// 규정이자 compositor 가 목적지 사각형을 잡는 방식이라, 이것과 어긋나면 창이
/// 그 축으로 리샘플된다 (#539).
/// #347 — `wl_seat.capabilities` 전이. 한 비트가 `lost` 면 그 객체를 놓아야 하고 (`releaseKeyboard` ·
/// `releasePointer`), `gained` 면 새로 만든다. 순수 함수라 테스트로 고정한다.
const CapabilityChange = enum { absent, gained, kept, lost };
const SeatCapabilityTransition = struct { keyboard: CapabilityChange, pointer: CapabilityChange };

fn capabilityChange(prev: u32, next: u32, bit: u32) CapabilityChange {
    const had = (prev & bit) != 0;
    const has = (next & bit) != 0;
    if (had and has) return .kept;
    if (had) return .lost;
    if (has) return .gained;
    return .absent;
}

fn seatCapabilityTransition(prev: u32, next: u32) SeatCapabilityTransition {
    return .{
        .keyboard = capabilityChange(prev, next, wl_seat_capability_keyboard),
        .pointer = capabilityChange(prev, next, wl_seat_capability_pointer),
    };
}

test "#347 seat capability 전이 — 잃으면 lost, 다시 얻으면 gained" {
    const kb = wl_seat_capability_keyboard;
    const ptr = wl_seat_capability_pointer;
    // 부팅: 둘 다 처음 받음.
    try std.testing.expectEqual(CapabilityChange.gained, seatCapabilityTransition(0, kb | ptr).keyboard);
    try std.testing.expectEqual(CapabilityChange.gained, seatCapabilityTransition(0, kb | ptr).pointer);
    // 유일한 키보드를 뽑음: keyboard 만 lost, pointer 는 kept.
    const unplug = seatCapabilityTransition(kb | ptr, ptr);
    try std.testing.expectEqual(CapabilityChange.lost, unplug.keyboard);
    try std.testing.expectEqual(CapabilityChange.kept, unplug.pointer);
    // 다시 꽂음: keyboard 가 gained — 여기서 `keyboard_id == 0` 이어야 새 객체가 만들어진다.
    try std.testing.expectEqual(CapabilityChange.gained, seatCapabilityTransition(ptr, kb | ptr).keyboard);
    // 로그인 직후 둘 다 없는 seat (#347 본문 §1): absent 는 아무것도 놓지 않는다.
    try std.testing.expectEqual(CapabilityChange.absent, seatCapabilityTransition(0, 0).keyboard);
    // 같은 값이 다시 와도 (#347 §5 — capability 만 변할 때만 오지만) 전이는 없다.
    try std.testing.expectEqual(CapabilityChange.kept, seatCapabilityTransition(kb, kb).keyboard);
}

fn physicalSizeForLogical(logical: i32, scale_num: u32) i32 {
    const num: i64 = @intCast(scale_num);
    const den: i64 = fractional_scale_denominator;
    const scaled: i64 = @as(i64, logical) * num;
    const half: i64 = @divFloor(den, 2);
    const rounded: i64 = if (scaled >= 0)
        @divFloor(scaled + half, den)
    else
        -@divFloor(-scaled + half, den);
    return @intCast(rounded);
}

test "#619 논리 크기는 물리 픽셀 격자에 맞춰진다 (논리 × scale 이 정수)" {
    const s125: u32 = 150; // 1.25x — 격자 간격 4
    const s150: u32 = 180; // 1.5x  — 격자 간격 2
    const s170: u32 = 204; // 1.7x  — gcd 12 → 격자 간격 10
    const s200: u32 = 240; // 2.0x  — 격자 없음
    // 실측 회차의 값 — 논리 1037 이 1296.25 px 를 만들어 표면 전체가 리샘플됐다.
    try std.testing.expectEqual(@as(u32, 1036), snapLogicalToDeviceGrid(1037, s125, false));
    try std.testing.expectEqual(@as(u32, 1040), snapLogicalToDeviceGrid(1037, s125, true));
    // 맞춘 값은 물리 픽셀이 정수다 — buffer 와 compositor 의 device 사각형이 같아진다.
    try std.testing.expectEqual(@as(i32, 1295), physicalSizeForLogical(1036, s125));
    try std.testing.expectEqual(@as(i32, 1295), @divExact(1036 * 150, 120));
    // 이미 격자 위면 그대로. 논리 화면 (3072 = 3840÷1.25) 이 그 경우라 100 % 점유는 안 줄어든다.
    try std.testing.expectEqual(@as(u32, 1036), snapLogicalToDeviceGrid(1036, s125, false));
    try std.testing.expectEqual(@as(u32, 3072), snapLogicalToDeviceGrid(3072, s125, false));
    // 배율마다 간격이 다르다 — 1.5x 는 짝수, 1.7x 는 10 의 배수, 2.0x 는 제약 없음.
    try std.testing.expectEqual(@as(u32, 1036), snapLogicalToDeviceGrid(1037, s150, false));
    try std.testing.expectEqual(@as(u32, 864), snapLogicalToDeviceGrid(864, s150, false));
    try std.testing.expectEqual(@as(u32, 730), snapLogicalToDeviceGrid(735, s170, false));
    try std.testing.expectEqual(@as(u32, 1037), snapLogicalToDeviceGrid(1037, s200, false));
    try std.testing.expectEqual(@as(u32, 1037), snapLogicalToDeviceGrid(1037, fractional_scale_denominator, false));
    // 0 과 scale 없음은 그대로 (계산 전 구간에서도 안전해야 한다).
    try std.testing.expectEqual(@as(u32, 0), snapLogicalToDeviceGrid(0, s125, false));
    try std.testing.expectEqual(@as(u32, 1037), snapLogicalToDeviceGrid(1037, 0, false));
}

test "#539 buffer 크기는 0 에서 먼 쪽으로 반올림한다 (내림이 아니다)" {
    const s17: u32 = 204; // 1.7x
    // 이슈의 실측 조합 — 논리 735 는 1249.5 라 내림하면 1 px 짧아진다.
    try std.testing.expectEqual(@as(i32, 1250), physicalSizeForLogical(735, s17));
    // 같은 화면의 논리 폭 2259 는 3840.3 이라 반올림해도 그대로 — 가로가 또렷했던 이유.
    try std.testing.expectEqual(@as(i32, 3840), physicalSizeForLogical(2259, s17));
    // 로그에서 확인한 dialog 값들 (내림일 때 897 / 545 였다).
    try std.testing.expectEqual(@as(i32, 898), physicalSizeForLogical(528, s17)); // 897.6
    try std.testing.expectEqual(@as(i32, 546), physicalSizeForLogical(321, s17)); // 545.7
    try std.testing.expectEqual(@as(i32, 476), physicalSizeForLogical(280, s17)); // 476.0 정확
    // 정확히 .5 는 0 에서 먼 쪽 = 올림 (5 × 1.7 = 8.5).
    try std.testing.expectEqual(@as(i32, 9), physicalSizeForLogical(5, s17));

    // 정수 배율과 fractional 미advertise (120) 는 내림과 결과가 같아야 한다 — 회귀 가드.
    try std.testing.expectEqual(@as(i32, 1271), physicalSizeForLogical(1271, 120));
    try std.testing.expectEqual(@as(i32, 2542), physicalSizeForLogical(1271, 240));

    // 0 과 음수 (compositor 가 0 을 보내는 경로가 있다).
    try std.testing.expectEqual(@as(i32, 0), physicalSizeForLogical(0, s17));
    try std.testing.expectEqual(@as(i32, -1250), physicalSizeForLogical(-735, s17));
}

fn readU32(bytes: *const [4]u8) u32 {
    return wayland_minimal_readU32(bytes);
}

fn readI32(bytes: *const [4]u8) i32 {
    return @bitCast(readU32(bytes));
}

fn wayland_minimal_readU32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

fn writeU32(bytes: *[4]u8, value: u32) void {
    std.mem.writeInt(u32, bytes, value, .little);
}

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn cmsgAlign(n: usize) usize {
    const a = @sizeOf(usize);
    const mask: usize = a - 1;
    return (n + mask) & ~mask;
}

fn cmsgLen(payload_len: usize) usize {
    return cmsgAlign(@sizeOf(Cmsghdr)) + payload_len;
}

fn cmsgSpace(payload_len: usize) usize {
    return cmsgAlign(@sizeOf(Cmsghdr)) + cmsgAlign(payload_len);
}

// #213 회귀 가드 — About 를 dispatchBuffered (outer) 안에서 직접 열면
// `createDialogSurface` 의 inner `roundtrip` 이 reentrant `dispatchBuffered` 를
// 돌려 공유 `input` 을 compact, `input_len` 을 outer 의 `offset` 밑으로 줄인다.
// 그 뒤 outer post-loop 의 `input_len - offset` 가 usize underflow → integer
// overflow panic. 근본 fix 는 About 를 main loop 로 deferred (`pending_about_
// request` / `drainAboutRequest`) 한 것이고, 이 테스트는 2 차 방어인
// `compactInput` 의 underflow guard 를 직접 검증한다 (compositor 불필요).
test "#213 compactInput — input_len < offset 일 때 underflow 없이 length 보존" {
    var buf: [256]u8 = undefined;

    // 정상 compaction: offset=10 소비, input_len=40 → 남은 30 bytes 를 앞으로.
    for (0..40) |i| buf[i] = @intCast(i);
    try std.testing.expectEqual(@as(usize, 30), Client.compactInput(&buf, 40, 10));
    // [10..40] (값 10..39) 이 [0..30] 으로 이동했는지 표본 확인.
    try std.testing.expectEqual(@as(u8, 10), buf[0]);
    try std.testing.expectEqual(@as(u8, 39), buf[29]);

    // underflow 방어 ①: input_len=0, offset=24 (inner 가 전량 compact) → 0 그대로.
    try std.testing.expectEqual(@as(usize, 0), Client.compactInput(&buf, 0, 24));

    // underflow 방어 ②: input_len(10) < offset(24) → input_len 보존 (재compact X).
    try std.testing.expectEqual(@as(usize, 10), Client.compactInput(&buf, 10, 24));

    // 전량 소비: input_len == offset → rem 0.
    try std.testing.expectEqual(@as(usize, 0), Client.compactInput(&buf, 24, 24));

    // 소비 없음: offset == 0 → length 불변.
    try std.testing.expectEqual(@as(usize, 50), Client.compactInput(&buf, 50, 0));
}
