/*
 * TildaZ Drop-down — Cinnamon (muffin) extension (#229 Phase 2)
 *
 * 왜 extension 인가: muffin 6.6 이하는 mutter 처럼 wlr-layer-shell 을 구현하지 않고, Wayland
 * 는 client 가 자기 창의 화면 위치를 지정하는 것을 금지한다. muffin 6.8 은 layer-shell 을
 * 내주지만 앱이 Cinnamon 에서는 쓰지 않는다 — 모든 버전이 이 extension 한 길로 간다 (#880).
 * 따라서 drop-down 배치
 * (상단 anchor + always-on-top + hotkey 토글)는 Cinnamon 셸 프로세스 안(=이 extension)
 * 에서 privileged Meta API(muffin)로만 가능하다. GNOME Shell extension(#228)과 동일
 * 구조를 Cinnamon 용 Cjs(`imports.*`) 로 포팅. TildaZ 본체는 평범한 Wayland xdg-shell
 * client(app_id="tildaz.instanceN")로 두고, 이 extension이 번호별 창을 잡아 배치/토글한다.
 *
 * 전제: Cinnamon on Wayland 세션 전용. tildaz 는 Wayland client 라 X11 Cinnamon
 * 세션에는 아예 못 뜬다. muffin 이 xdg-shell set_app_id 를 wm_class 로 매핑하므로
 * (meta-wayland-xdg-shell.c) win.get_wm_class() 로 감지한다.
 *
 * 동작:
 *   - 실행(autostart/메뉴) → map 시그널에서 tildaz 창을 잡아 config 위치로 배치.
 *     배치 모니터 = 마우스 커서가 있는 모니터(SPEC: Windows show() 와 동일 — 전
 *     platform 정규 스펙). `global.display.get_current_monitor()`.
 *   - hotkey(F1 등) → extension 이 직접 minimize/unminimize 로 토글. 예전 gsettings
 *     `tildaz --toggle` 에 맡기지 않는다 — tildaz 의 --toggle 은 wl_surface.attach
 *     (NULL) 로 숨겼다 재-attach 하는데, 그 재표시 때 muffin 이 'map' 재발동 없이
 *     위치를 리셋해 extension 배치가 깨진다(#229 실측). minimize/unminimize 는
 *     surface 를 unmap 하지 않아 muffin 이 frame geometry 를 보존한다(GNOME 동일).
 *     그래서 #676부터 Shell extension이 hotkey를 전담하고 앱은 gsettings
 *     fallback을 만들지 않는다.
 *   - hotkey = toggle 전용: tildaz 가 안 떠 있으면 무동작(전 platform/DE 일관).
 *   - 로그인 자동 실행 + auto_start_hidden=true → map 시 배치 후 minimize (첫 hotkey 로 등장).
 *     사람이 띄운 창은 늘 보인다 (#900 — 앱이 남기는 `instanceN.autostart` 표시로 가른다).
 *     아니면 배치 후 창을 활성화한다 — muffin 이 새 창에 포커스를 안 줄 때가 있다 (#883).
 *   - 목록 숨김(패널 window-list / Alt-Tab / grouped-list / workspace-switcher):
 *     Cinnamon 은 두 경로로 필터한다 — (a) 메서드 `is_skip_taskbar()` (Alt-Tab /
 *     grouped-list), (b) `Main.isInteresting`→C `tracker.is_window_interesting()`
 *     (window-list / workspace-switcher). muffin 에 set_skip_taskbar 세터가 없어 C
 *     상태를 못 바꾸므로, (a) 는 window 인스턴스 메서드 override, (b) 는 WindowTracker
 *     인스턴스 메서드 패치로 둘 다 JS 레벨에서 가린다. (GNOME 의 property getter
 *     override 는 Cinnamon 이 안 읽어 무효 — #229 실측.)
 *   - Expo(워크스페이스 오버뷰) 숨김: Expo 썸네일은 skip_taskbar / is_window_interesting
 *     을 안 보고 `ExpoWorkspaceThumbnail.prototype.isExpoWindow(win)`(expoThumbnail.js)로
 *     클론 생성을 거른다. 원본은 window TYPE(DESKTOP/DOCK)만 검사 → 일반 worker 창 통과.
 *     이 메서드는 `this.isExpoWindow` 로 호출되는 prototype 메서드라 override 가 내부에
 *     닿는다(is_window_interesting 패치와 동형) → enable 에서 패치해 TildaZ worker 클론을
 *     막는다. worker가 stick()(is_on_all_workspaces)이라 전 workspace 썸네일에 뜨던 것 +
 *     비활성 workspace 가 stale snapshot 으로 그려져(linuxmint/Cinnamon #8095) 현재만 안 보이고
 *     2·3·4 엔 보이던 비대칭까지 함께 해소(클론 자체를 안 만들므로 active/stale 무관).
 *   - drop-down 은 `stick()`(전 워크스페이스)이라 보이는 동안 워크스페이스를 바꿔도
 *     따라온다 — yakuake/guake 등 drop-down 표준 동작(숨김=minimize 면 안 보임).
 *   - dialog(quit confirm/About): tildaz 가 별도 toplevel(app_id="tildaz-dialog",
 *     set_parent(main))로 띄운다(wayland_minimal.zig). client 는 자기 위치를 몰라
 *     화면 중앙에 그리므로(드롭다운 밖), extension 이 잡아 managed 터미널 위 중앙으로
 *     옮긴다(SPEC §6 "main 위 modal" 실현).
 *
 * config = single source of truth: $XDG_CONFIG_HOME/tildaz/config_N.toml
 * (fallback: ~/.config/tildaz) 의 hotkey 와
 * window.{dock_position,width_percent,height_percent,offset_percent} + auto_start_hidden.
 *
 * Cinnamon ↔ GNOME API 차이(실측으로 확정):
 *   - 모듈: 레거시 `imports.gi.*`/`imports.ui.main` (ESM `gi://` 아님).
 *   - lifecycle: 전역 `init/enable/disable` (Extension 클래스 아님).
 *   - hotkey: `Main.keybindingManager.addHotKey(name, accel, cb)` / `removeHotKey`.
 *   - 창 목록: `global.get_window_actors()` (GNOME `display.list_all_windows()` 는
 *     muffin 에 없어 예외 — #229 실측).
 *
 * 다음 라운드(polish): flicker 억제(필요 시), 멀티모니터 추가 케이스.
 */

const GLib = imports.gi.GLib;
const Gio = imports.gi.Gio;
const Meta = imports.gi.Meta;
const CDesktopEnums = imports.gi.CDesktopEnums;
const Cinnamon = imports.gi.Cinnamon;
const Main = imports.ui.main;

/**
 * 개발 빌드와 릴리즈를 가르는 이름 (#654). `shell_extension.zig` (앱이 이 파일을 사용자
 * 디렉터리에 쓸 때) 와 `install.sh` (배포물에서 복사할 때) 가 이 토큰을 치환한다 —
 * `dist/linux/tildaz.desktop` 의 치환 토큰과 같은 방식이다.
 *
 * ⚠️ **이 파일을 그대로 복사하면 동작하지 않는다.** 토큰이 남은 채로는 `tildaz` 도
 * `tildaz-dev` 도 아닌 이름을 찾게 된다. 확장을 손으로 시험할 때는 치환한 사본을 쓴다.
 */
const APP = "__TILDAZ_APP__";
/**
 * #719 — config 에 `hotkey` 줄이 없거나 읽을 수 없을 때의 키. 앱의 `Defaults.hotkeyFor` 와 같은
 * 규칙이다 — dev 판은 표를 거꾸로 읽는다 (같은 키를 두 판이 함께 등록하면 먼저 등록한 쪽만
 * 발화한다). 앱이 그 config 로 실제로 쓰는 키와 같아야 등록 · grab 결과 기록이 어긋나지 않는다.
 * `src/host/linux/shell_extension.zig` 의 테스트가 렌더된 이 표를 Zig 의 표와 대조한다.
 */
const DEFAULT_HOTKEYS = ["F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10"];
const IS_DEV = APP.endsWith("-dev");
function defaultHotkeyFor(index) {
  const i = IS_DEV ? DEFAULT_HOTKEYS.length - 1 - index : index;
  return DEFAULT_HOTKEYS[i] || null;
}
// 셸 로그의 접두어. 두 판 (`tildaz` · `tildaz-dev`) 이 같은 세션 로그에 쓰므로 어느 확장이 낸
// 줄인지 태그로 갈려야 한다 (#654 — 리터럴 `[tildaz]` 였을 때 dev 확장의 줄이 릴리즈 것으로 읽혔다).
const LOG_TAG = `[${APP}]`;
/**
 * worker 창 제목의 접두어 (`TildaZ-` · `TildaZ-dev-`) — `app_id.zig` 의 `window_title_prefix`
 * 와 같은 값이어야 한다. 제목은 `<접두어><index>` 이고 `workerIndex()` 가 이것으로 번호를
 * 읽는다. 개발 빌드가 릴리즈와 같은 제목을 쓰면 창 목록에서 어느 판인지 구별할 수 없어
 * 갈랐다 (#654).
 */
const WINDOW_TITLE_PREFIX = "__TILDAZ_TITLE_PREFIX__";

const WORKER_APP_ID_PREFIX = `${APP}.instance`;
const DIALOG_APP_ID = `${APP}-dialog`;

function configDirPath() {
  const xdgConfigHome = GLib.getenv("XDG_CONFIG_HOME");
  const base = xdgConfigHome && GLib.path_is_absolute(xdgConfigHome)
    ? xdgConfigHome
    : GLib.build_filenamev([GLib.get_home_dir(), ".config"]);
  return GLib.build_filenamev([base, APP]);
}

/**
 * #510 — worker 가 부팅 때 읽는 hotkey grab 결과 파일이 놓이는 디렉터리.
 *
 * **zig 의 `paths.lockDir` 와 규칙이 같아야 한다.** 한쪽만 바뀌면 worker 가 파일을 못
 * 찾고, 그러면 grab 실패가 다시 조용해진다 (증상은 "가끔 안 잡힌다" 로 보인다).
 * 순서: `$XDG_RUNTIME_DIR/<앱>/run` → `$XDG_CACHE_HOME/<앱>/run` → `~/.cache/<앱>/run`
 * (#654 가 세 갈래를 같은 모양으로 맞췄다 — 그 전에는 runtime 갈래에만 `/run` 이 없었고,
 * 그때 이 파일이 그 옛 모양을 그대로 들고 있다가 앱과 어긋난 적이 있다. `paths.zig` 의
 * "#510 the Shell extensions record hotkey state where the worker reads it" 테스트가 이제
 * 세 갈래의 모양까지 본다).
 *
 * **config 디렉터리에 두지 않는 이유**는 이 확장 자신이 그 디렉터리를 `FileMonitor` 로
 * 감시하기 때문이다 — 거기 쓰면 감시가 깨어나 config 재독 → 재등록 → 재실패 → 재기록의
 * 자가 루프가 된다.
 */
function hotkeyStateDirPath() {
  const runtime = GLib.getenv("XDG_RUNTIME_DIR");
  if (runtime && GLib.path_is_absolute(runtime))
    return GLib.build_filenamev([runtime, APP, "run"]);
  const cache = GLib.getenv("XDG_CACHE_HOME");
  if (cache && GLib.path_is_absolute(cache))
    return GLib.build_filenamev([cache, APP, "run"]);
  return GLib.build_filenamev([GLib.get_home_dir(), ".cache", APP, "run"]);
}

function hotkeyStatePath(index) {
  return GLib.build_filenamev([hotkeyStateDirPath(), `instance${index}.hotkey`]);
}

/**
 * #758 — 앱이 이 번호의 config 내용을 **무시하고 기본값으로 시작했다**는 표시
 * (`gsettings_hotkey.recordIgnoredConfig`). 내용은 `v1 <그 파일 내용의 SHA-256>` 한 줄이다.
 *
 * 깨졌는지 판정은 앱 한 곳에서만 한다. 아래 `parseTomlSubset` 은 줄 단위라 문법이 깨진 파일에서도
 * 읽히는 줄 (`hotkey = "F5"`) 을 읽는데, 앱은 그 파일을 통째로 기본값으로 읽는다. 둘이 다른 키를
 * 보면 앱이 이 확장의 hotkey 기록을 stale 로 보고 시작을 멈춘다 (#676). 같은 판정을 여기서
 * 하려면 TOML 전체를 검사해야 하고, 그러면 두 판정이 언젠가 어긋난다.
 */
const IGNORED_CONFIG_NAME = /^instance(0|[1-9][0-9]*)\.config-ignored$/;

function ignoredConfigPath(index) {
  return GLib.build_filenamev([hotkeyStateDirPath(), `instance${index}.config-ignored`]);
}

/**
 * #933 — worker 가 뜰 때 쓰는 파일 (`paths.instanceEndpointStatePath`). **모르는 번호** 의 worker 가
 * 뜨면 config 를 다시 읽는다.
 *
 * config 폴더 감시만으로는 늦을 수 있다. 감시를 걸 때 폴더가 없으면 GLib 은 4 초마다 다시 볼
 * 뿐이라 (`gio/inotify/inotify-missing.c` 의 `SCAN_MISSING_TIME`), 설치 뒤 첫 실행에서 앱이
 * hotkey 기록을 기다리는 1 초 (`waitForShellExtensionHotkeyState`) 안에 등록이 끝나지 않는다.
 * 이 폴더는 이 확장이 만들어서 감시가 바로 동작한다. launcher 가 config 를 만든 뒤에 worker 를
 * 띄우므로, 이 파일이 보일 때는 config 가 이미 있다.
 *
 * 아는 번호면 아무것도 하지 않는다 — worker 가 뜨고 내릴 때마다 hotkey 를 다시 잡지 않는다.
 */
const ENDPOINT_NAME = /^instance(0|[1-9][0-9]*)\.endpoint$/;

function isUnknownWorkerEndpoint(name, configs) {
  const match = ENDPOINT_NAME.exec(name);
  return match !== null && !configs.has(Number(match[1]));
}

/**
 * #900 — 앱이 **로그인 자동 실행으로 떴다** 는 표시 (`gsettings_hotkey.recordAutostartLaunch`).
 * `auto_start_hidden` 은 자동 실행에만 걸린다 — 사람이 띄운 창은 늘 보인다. 앱은 창을 map 하기
 * 전에 자동 실행이면 이 파일을 쓰고, 아니면 지운다. 여기서는 map 때 읽고 지운다 — 같은 worker 가
 * 창을 다시 만들어도 (출력이 바뀔 때 등) 한 번만 숨긴다.
 */
function autostartMarkerPath(index) {
  return GLib.build_filenamev([hotkeyStateDirPath(), `instance${index}.autostart`]);
}

function consumeAutostartMarker(index) {
  const file = Gio.File.new_for_path(autostartMarkerPath(index));
  try {
    file.delete(null);
    return true;
  } catch (_e) {
    return false; // 표시가 없다 — 사람이 띄운 실행이다
  }
}

/** 앱이 **지금 이 내용의** config 를 무시했는가. 사용자가 파일을 고치면 해시가 달라져 false 다. */
function appIgnoredConfig(index, bytes) {
  let mark;
  try {
    const [ok, contents] = GLib.file_get_contents(ignoredConfigPath(index));
    if (!ok) return false;
    mark = new TextDecoder().decode(contents).trim();
  } catch (_e) {
    return false; // 표시가 없다 — 앱이 이 파일을 그대로 읽었거나 아직 읽지 않았다
  }
  return mark === `v1 ${GLib.compute_checksum_for_data(GLib.ChecksumType.SHA256, bytes)}`;
}

/**
 * #758 — "앱이 기본값으로 읽었다" 는 번호 · 내용마다 **한 번만** 남긴다. 같은 config 를 두 곳이
 * 정당하게 읽는다 — 표시 파일을 보고 하는 다시 읽기와, 창이 뜰 때의 배치 (`map`) 다. 읽을 때마다
 * 남기면 한 번에 두 줄이었다 (#758 GNOME · Cinnamon 실기). 앱의 `config.ParseFallbackSeen` 과 같은
 * 규칙이다. 확장을 끄면 비운다.
 */
const loggedIgnoredConfig = new Map();
function logIgnoredConfigOnce(index, bytes, log) {
  const digest = GLib.compute_checksum_for_data(GLib.ChecksumType.SHA256, bytes);
  if (loggedIgnoredConfig.get(index) === digest) return;
  loggedIgnoredConfig.set(index, digest);
  log(`${LOG_TAG} config_${index}.toml was read as defaults by the app — using defaults`);
}

/**
 * #510 — grab 결과를 worker 가 읽을 수 있게 남긴다. 형식은 `v1 <ok|failed> <hotkey>`
 * 한 줄이고, hotkey 는 **config 에 적힌 원문 그대로**다 — worker 가 그 값으로 "이 기록이
 * 지금 config 의 것인가" 를 판정해 stale 파일에 속지 않는다.
 */
function writeHotkeyState(index, hotkey, ok) {
  if (typeof hotkey !== "string" || hotkey.length === 0) return;
  try {
    GLib.mkdir_with_parents(hotkeyStateDirPath(), 0o700);
    GLib.file_set_contents(
      hotkeyStatePath(index),
      `v1 ${ok ? "ok" : "failed"} ${hotkey}\n`
    );
  } catch (e) {
    global.logError(LOG_TAG + " could not record hotkey state for index " + index + ": " + e);
  }
}

/**
 * #708 — 옛 확장 (v0.10.1 까지) 은 runtime 갈래에 `/run` 없이
 * `$XDG_RUNTIME_DIR/tildaz/instanceN.hotkey` 에 썼다. 업그레이드 뒤 첫 실행에는 셸에 아직
 * 옛 확장이 올라가 있어서, 앱은 그 자리도 읽는다 (`paths.legacyHotkeyStatePath`). 새 확장이
 * 켜지면 그 파일을 지워 옛 기록이 남지 않게 한다 — 남아 있으면 확장이 꺼진 뒤에도 앱이
 * "확장이 돈다" 로 읽을 수 있다. 릴리즈 이름일 때만이다 (dev 는 그 자리를 쓴 적이 없다).
 */
function removeLegacyHotkeyState() {
  if (APP !== "tildaz") return;
  const runtime = GLib.getenv("XDG_RUNTIME_DIR");
  if (!runtime || !GLib.path_is_absolute(runtime)) return;
  const dir = Gio.File.new_for_path(GLib.build_filenamev([runtime, APP]));
  let children;
  try {
    children = dir.enumerate_children("standard::name", Gio.FileQueryInfoFlags.NONE, null);
  } catch (e) {
    return; // 그 디렉터리가 없다 — 지울 것도 없다
  }
  let info;
  while ((info = children.next_file(null)) !== null) {
    const name = info.get_name();
    if (!/^instance(0|[1-9][0-9]*)\.hotkey$/.test(name)) continue;
    try {
      dir.get_child(name).delete(null);
    } catch (e) {
      global.logError(`${LOG_TAG} could not remove the old extension's hotkey state ${name}: ${e}`);
    }
  }
  children.close(null);
}

/** #510 — 확장이 물러나면 기록도 거둔다. 남겨 두면 worker 가 없는 실패를 읽는다. */
function clearHotkeyState(index) {
  try {
    GLib.unlink(hotkeyStatePath(index));
  } catch (e) {
    global.logError(LOG_TAG + " could not clear hotkey state for index " + index + ": " + e);
  }
}

// #904 — 셸 함수를 고치는 자리는 dev · 릴리즈 확장이 함께 쓴다. 덮어쓰면 나중에 올라온
// 확장만 남아 앞 확장의 창이 패널에 다시 보였다. 그래서 고칠 때 **지금 값** (앞 확장의 패치
// 또는 원본) 을 이어 부른다. 끌 때는 맨 위면 걷어 내고, 위에 다른 패치가 있으면 그대로 두고
// 통과만 한다 — 사슬을 끊으면 위 확장의 패치까지 사라진다. 고리 정보는 함수에 붙여 두어 다른
// 확장의 모듈에서도 읽힌다.
const CHAIN_KEY = "_tildazChainLink";

/** obj[name] 을 make(prev) 가 만든 함수로 고친다. prev 는 고치기 전의 값이다. */
function chainPatch(obj, name, make) {
  const link = {
    obj,
    name,
    prev: obj[name],
    prevOwn: Object.prototype.hasOwnProperty.call(obj, name),
    active: true,
  };
  const patched = make(link.prev);
  const fn = function (...args) {
    return (link.active ? patched : link.prev).apply(this, args);
  };
  fn[CHAIN_KEY] = link;
  link.fn = fn;
  obj[name] = fn;
  return link;
}

/** chainPatch 로 고친 것을 걷어 낸다. 위에 다른 패치가 있으면 통과만 하게 둔다. */
function unchainPatch(link) {
  if (!link) return;
  link.active = false;
  if (link.obj[link.name] !== link.fn) return;
  // 아래쪽에 이미 꺼진 고리가 있으면 함께 걷는다.
  let base = link;
  while (base.prev && base.prev[CHAIN_KEY] && !base.prev[CHAIN_KEY].active) base = base.prev[CHAIN_KEY];
  if (base.prevOwn) link.obj[link.name] = base.prev;
  else delete link.obj[link.name];
}

// 모듈 레벨 상태 (Cinnamon 확장은 전역 init/enable/disable + 모듈 상태 패턴).
let st = null;

function init(_meta) {}

function enable() {
  removeLegacyHotkeyState();
  st = {
    mapId: 0,
    windowCreatedId: 0,
    dialogClassWatchers: new Map(),
    dialogIdleIds: new Set(),
    dialogFollowers: new Map(), // #782 dialog → 부모 창 시그널 (followDialogParent)
    managed: new Set(),
    taskbarPatched: new Set(),
    unmanagedIds: new Map(), // #859 관리 중인 창 → `unmanaged` 시그널 (manage)
    patches: [], // #904 chainPatch 고리 (disable 시 unchainPatch)
    skipEffectActors: new Set(), // 다음 효과 하나를 건너뛸 창 actor (skipNextEffect)
    configs: readConfigs(),
    hotkeys: new Map(),
    configMonitor: null,
    configMonitorId: 0,
    configReloadId: 0,
    monitorsChangedId: 0, // #373 해상도 / 모니터 구성 변경 시 재배치
    workAreasChangedId: 0, // #373 work-area 확정 시점의 재계산
    keybindingSettings: [], // #616 Cinnamon 단축키 목록 감시 (겹침 재판정)
    keybindingSettingIds: [],
    hotkeyResyncId: 0,
  };

  // 패널 window-list / workspace-switcher 는 Main.isInteresting → C
  // `tracker.is_window_interesting()` 로 필터한다(소스: main.js:1569, window-list
  // applet:1438 _shouldAdd, workspace-switcher:413). is_skip_taskbar 메서드 override
  // 는 *C 호출* 인 이 경로엔 안 닿고(muffin 에 set_skip_taskbar 세터도 없음), 게다가
  // window-list 는 _shouldAdd 를 창 생성 시 1회만 평가하므로(map 후 override 는 늦음)
  // tracker 패치가 race 없이 확실하다. tracker 의 JS proxy 메서드를 패치해 TildaZ
  // 터미널을 not-interesting 으로 만든다(Main.isInteresting 이 JS 로 이걸 호출).
  // (Expo 썸네일은 isInteresting 이 아니라 isExpoWindow 로 거르므로 아래에서 별도 패치.)
  st.patches.push(
    chainPatch(Cinnamon.WindowTracker.get_default(), "is_window_interesting", (prev) =>
      function (w) {
        return isTildaz(w) ? false : prev.call(this, w);
      }),
  );

  // Expo(워크스페이스 오버뷰) 숨김. Expo 썸네일은 is_skip_taskbar / is_window_interesting
  // 을 안 보고, ExpoWorkspaceThumbnail.prototype.isExpoWindow(win) 로 클론 생성을 거른다
  // (소스: expoThumbnail.js, this.isExpoWindow 로 호출 → prototype override 가 내부에 닿음
  // — is_window_interesting 패치와 동형). 원본은 window TYPE(DESKTOP/DOCK)만 검사해 일반
  // TildaZ worker가 통과 → 모든 workspace 썸네일에 뜬다(특히 stick() 이라
  // is_on_all_workspaces → main.js isWindowActorDisplayedOnWorkspace 가 전 workspace true).
  // 번호별 worker identity면 false 로 클론 자체를 막는다. (현재 workspace 만 안 보이고
  // 2·3·4 엔 보이던 비대칭은
  // Cinnamon Expo 가 비활성 workspace 를 stale snapshot 으로 그리는 동작(linuxmint/Cinnamon
  // #8095)과 sticky 가 겹친 것 — 클론을 아예 안 만들면 active/stale 무관하게 해소.)
  // ExpoWorkspaceThumbnail 미존재 버전(매우 구형/비표준)이면 guard 로 skip.
  try {
    const ExpoThumb = imports.ui.expoThumbnail;
    const ExpoProto =
      ExpoThumb && ExpoThumb.ExpoWorkspaceThumbnail && ExpoThumb.ExpoWorkspaceThumbnail.prototype;
    if (ExpoProto && typeof ExpoProto.isExpoWindow === "function") {
      st.patches.push(
        chainPatch(ExpoProto, "isExpoWindow", (prev) =>
          function (win) {
            const mw = metaWindowOf(win);
            if (mw && isTildaz(mw)) return false;
            return prev.call(this, win);
          }),
      );
    }
  } catch (e) {
    global.logError(LOG_TAG + " isExpoWindow patch failed: " + e);
  }

  // #709 — 숨기고 꺼낼 때 Cinnamon 의 최소화 · 복원 효과를 건너뛴다. GNOME 확장은
  // `Main.wm.skipNextEffect(actor)` 로 같은 일을 하는데, Cinnamon 6.6 의 WindowManager
  // 에는 그 함수가 없다. 효과는 `_minimizeWindow` · `_unminimizeWindow` 가
  // `this._shouldAnimate(actor)` 에게 물어 정하므로 (js/ui/windowManager.js), 표시해 둔
  // actor 이면 한 번만 false 를 돌려준다 — GNOME 의 "다음 효과 하나" 와 같은 뜻이라 첫
  // 등장 같은 다른 효과는 그대로다. 인스턴스 속성으로 덮으니 prototype 원본은 그대로다.
  try {
    const wm = Main.wm;
    if (wm && typeof wm._shouldAnimate === "function") {
      st.patches.push(
        chainPatch(wm, "_shouldAnimate", (prev) =>
          function (actor, types = null) {
            if (actor && st && st.skipEffectActors.delete(actor)) return false;
            return prev.call(this, actor, types);
          }),
      );
    }
  } catch (e) {
    global.logError(LOG_TAG + " _shouldAnimate patch failed: " + e);
  }

  // hotkey 등록 (config = source of truth). addHotKey(name, accel, cb) — accel 은
  // GTK accelerator(예 "F1" / "<Super>grave"), 여러 개는 "::" 구분. cb 는
  // (display, window, binding) 인자를 받지만 toggle 은 무시.
  for (const [index, cfg] of st.configs) registerHotkey(index, cfg);

  const configDir = Gio.File.new_for_path(
    configDirPath()
  );
  try {
    st.configMonitor = configDir.monitor_directory(Gio.FileMonitorFlags.NONE, null);
    st.configMonitorId = st.configMonitor.connect("changed", () => scheduleConfigReload());
  } catch (e) {
    global.logError(LOG_TAG + " config monitor failed: " + e);
  }
  // #758 — 앱이 남기는 "이 config 는 기본값으로 읽었다" 표시도 감시한다 (`ignoredConfigPath`).
  // 모르는 번호의 worker 가 뜬 것 (`ENDPOINT_NAME`, #933) 도 여기서 본다.
  // **이 두 이름에만 반응한다** — 같은 디렉터리의 `instanceN.hotkey` 는 이 확장이 쓰므로, 거기
  // 반응하면 재등록 → 재기록의 자가 루프가 된다.
  try {
    GLib.mkdir_with_parents(hotkeyStateDirPath(), 0o700);
    st.runMonitor = Gio.File.new_for_path(hotkeyStateDirPath()).monitor_directory(Gio.FileMonitorFlags.NONE, null);
    st.runMonitorId = st.runMonitor.connect("changed", (_monitor, file) => {
      const name = file?.get_basename() || "";
      if (IGNORED_CONFIG_NAME.test(name) || isUnknownWorkerEndpoint(name, st.configs)) scheduleConfigReload();
    });
  } catch (e) {
    global.logError(LOG_TAG + " run directory monitor failed: " + e);
  }

  // #616 — Cinnamon 의 단축키 목록이 바뀌면 겹침 판정을 **다시** 한다.
  //
  // 이것이 없으면 사용자가 충돌하는 단축키를 *없앤 뒤에도* `failed` 기록이 남아 앱이 계속 거부한다
  // (다음 로그인까지). 그건 원래 증상 ("hotkey 가 조용히 안 먹는다") 보다 나쁘다 — 사용자는 원인을
  // 고쳤는데 앱이 여전히 안 뜬다.
  //
  // **개별 항목의 `binding` 은 감시하지 않는다 — Cinnamon 자신도 안 본다.** 그쪽 `KeybindingManager`
  // 는 `changed::custom-list` 와 media-keys 만 듣는다 (`/usr/share/cinnamon/js/ui/keybindings.js`).
  // 그래서 항목의 조합을 제자리에서 고쳐도 **데스크톱의 실제 상태는 그대로**이고 (옛 조합이 계속
  // 잡혀 있다) 우리 `failed` 판정도 그대로 맞다. 그 신호를 우리만 따라가면 바뀐 것이 없는데 재판정만
  // 도는 셈이라 넣지 않는다 (2026-09-04 실측 — 제자리 수정 뒤에도 Cinnamon 의 등록이 옛 조합이었다).
  // dconf 를 거치지 않는 조합 (다른 extension 이 코드로 잡은 것) 도 여기서는 알 수 없다 — 그 두
  // 경우의 답은 재로그인이고, hotkey 실패 다이얼로그가 그것을 안내한다 (`messages.zig`).
  for (const schema of [
    "org.cinnamon.desktop.keybindings",
    "org.cinnamon.desktop.keybindings.wm",
    "org.cinnamon.desktop.keybindings.media-keys",
  ]) {
    try {
      const settings = new Gio.Settings({ schema_id: schema });
      st.keybindingSettingIds.push(settings.connect("changed", () => scheduleHotkeyResync()));
      st.keybindingSettings.push(settings);
    } catch (e) {
      global.logError(`${LOG_TAG} keybinding watch failed for ${schema}: ${e}`);
    }
  }

  // Worker 배치에는 app_id가 확정된 map을 사용한다. Dialog는 hidden parent 때문에
  // map되지 않을 수 있어 window-created + notify::wm-class에서 parent를 먼저 복원한다.
  st.windowCreatedId = global.display.connect("window-created", (_display, win) => {
    watchDialogBeforeMap(win);
  });
  st.mapId = global.window_manager.connect("map", (_wm, actor) => onMap(actor));
  // #929 — 다른 창이 포커스를 받으면 위 고정을 푼다 (`yieldToFocusWindow`).
  st.focusWindowId = global.display.connect("notify::focus-window", () => yieldToFocusWindow());

  // #373 — 해상도 / 모니터 구성 변경 시 재배치. 이게 없으면 보이는 중에 해상도를
  // 바꿨을 때 옛 work-area 기준 크기로 남는다 (다음 F1 hide→show 의 place() 가
  // 뒤늦게 교정할 뿐이다). 세 platform 의 동작(Windows WM_DISPLAYCHANGE / macOS
  // NSApplicationDidChangeScreenParameters / Linux layer-shell wl_output.mode)과 맞춘다.
  //
  // **두 시그널을 모두 듣는 이유** — `monitors-changed` 는 패널 strut 이 반영되기
  // *전에* 온다 (layout.js 의 `_monitorsChanged` 가 `_updateMonitors` / `_updateBoxes`
  // 만 하고 emit 한다). 그 시점의 `get_work_area_for_monitor` 는 아직 확정값이 아니라
  // 여기서만 배치하면 틀린 rect 를 요청한다. 실측 (2026-08-02, Cinnamon 6.6.9 Wayland):
  // 2560x1440 으로 내릴 때 `monitors-changed` 의 work-area 는 2560x1440 이고 확정값
  // 2560x1400 은 뒤이은 `workareas-changed` 에서 왔다. 그런데도 결과가 맞아 보였던 건
  // muffin 이 사후에 창을 work-area 로 clamp 해줬기 때문이고, 그 보정에 기대면 타이밍에
  // 따라 어긋난다 (사용자가 본 간헐적 오배치). `workareas-changed` 는 확정값과 함께
  // 오므로 여기서 다시 계산해 바로잡는다. 반대로 `monitors-changed` 만 오고 work-area 는
  // 그대로인 경우(모니터 재배열로 *커서 모니터* 만 달라짐 — place() 는 커서 모니터
  // 기준이다)도 있어 둘 다 필요하다. 중복 호출은 place() 의 멱등 가드가 흡수한다.
  st.monitorsChangedId = Main.layoutManager.connect("monitors-changed", () =>
    replaceAllForMonitorChange()
  );
  st.workAreasChangedId = global.display.connect("workareas-changed", () =>
    replaceAllForMonitorChange()
  );
}

// #373 — 관리 중인 창을 모두 다시 배치. minimized(auto_start_hidden / F1 로 숨긴) 창도
// 포함한다: muffin 이 minimize 중에도 frame geometry 를 보존하므로 지금 맞춰 두면
// 다음 show 가 옳은 크기로 뜬다.
function replaceAllForMonitorChange() {
  for (const win of st?.managed || []) {
    try {
      const index = workerIndex(win);
      if (index === null) continue;
      const cfg = st.configs.get(index);
      if (!cfg) continue;
      place(win, cfg, true);
    } catch (e) {
      global.logError(LOG_TAG + " monitors-changed replace failed: " + e);
    }
  }
}

function disable() {
  loggedIgnoredConfig.clear();
  if (st?.monitorsChangedId) {
    try {
      Main.layoutManager.disconnect(st.monitorsChangedId);
    } catch (_e) {}
    st.monitorsChangedId = 0;
  }
  if (st?.workAreasChangedId) {
    try {
      global.display.disconnect(st.workAreasChangedId);
    } catch (_e) {}
    st.workAreasChangedId = 0;
  }
  for (const name of st?.hotkeys?.keys() || []) try { Main.keybindingManager.removeHotKey(name); } catch (_e) {}
  // #510 — grab 기록도 함께 거둔다. **`st.hotkeys` 가 아니라 `st.configs` 를 돈다** —
  // 실패한 항목은 `st.hotkeys` 에 애초에 들어가지 않아서 (위 `registerHotkey`) 그쪽만
  // 돌면 지워야 할 실패 기록이 그대로 남는다.
  for (const index of st?.configs?.keys() || []) clearHotkeyState(index);
  if (st?.configMonitorId) st.configMonitor.disconnect(st.configMonitorId);
  if (st?.configMonitor) st.configMonitor.cancel();
  if (st?.runMonitorId) st.runMonitor.disconnect(st.runMonitorId);
  if (st?.runMonitor) st.runMonitor.cancel();
  if (st?.configReloadId) GLib.source_remove(st.configReloadId);
  // #616 — 단축키 목록 감시도 함께 거둔다.
  (st?.keybindingSettings || []).forEach((settings, i) => {
    try { settings.disconnect(st.keybindingSettingIds[i]); } catch (_e) {}
  });
  if (st) { st.keybindingSettings = []; st.keybindingSettingIds = []; }
  if (st?.hotkeyResyncId) GLib.source_remove(st.hotkeyResyncId);
  if (st && st.mapId) {
    global.window_manager.disconnect(st.mapId);
    st.mapId = 0;
  }
  if (st && st.windowCreatedId) {
    global.display.disconnect(st.windowCreatedId);
    st.windowCreatedId = 0;
  }
  for (const [win, id] of st?.dialogClassWatchers || []) {
    try {
      win.disconnect(id);
    } catch (_e) {}
  }
  for (const id of st?.dialogIdleIds || []) GLib.source_remove(id);
  st?.dialogClassWatchers.clear();
  st?.dialogIdleIds.clear();
  for (const win of [...(st?.dialogFollowers?.keys() || [])]) stopFollowingDialogParent(win);
  if (st?.focusWindowId) {
    global.display.disconnect(st.focusWindowId);
    st.focusWindowId = 0;
  }
  for (const win of st?.managed || []) {
    try {
      // #676 — 확장을 끌 때 숨겨 둔 터미널을 최소화 상태로 남기면 사용자가
      // 전역 단축키도 창 목록도 없는 창을 잃는다. map handler를 위에서 먼저
      // 끊었으므로 여기서 복원해도 auto_start_hidden가 다시 minimize하지 않는다.
      if (win.minimized) win.unminimize();
      win.unmake_above();
      win.unstick();
    } catch (_e) {}
  }
  for (const [win, id] of st?.unmanagedIds || []) {
    try {
      win.disconnect(id);
    } catch (_e) {}
  }
  for (const win of st?.taskbarPatched || []) {
    // own 으로 할당한 메서드를 delete → prototype 의 GObject 메서드 복귀.
    try {
      delete win.is_skip_taskbar;
    } catch (_e) {}
  }
  for (const link of (st?.patches || []).reverse()) {
    try {
      unchainPatch(link);
    } catch (_e) {}
  }
  st = null;
}

/** XDG config의 config_N.toml 읽기 (실패 시 해당 항목 제외). */
function readConfig(index) {
  // #510 — `hotkey` 는 config 원문이다. worker 가 grab 결과 기록의 stale 여부를 이 값으로
  // 판정하므로 `accel` 로 변환하기 전 문자열이 그대로 필요하다.
  // #719 — 빠진 줄 · 읽을 수 없는 값은 앱이 그 config 로 쓰는 키다 (`defaultHotkeyFor`).
  const fallback = defaultHotkeyFor(index);
  const out = { accel: (fallback && toAccel(fallback)) || "", hotkey: fallback, dock: "top", wp: 50, hp: 100, op: 100, hidden: true, alwaysOnTop: false };
  try {
    const path = GLib.build_filenamev([
      configDirPath(),
      `config_${index}.toml`,
    ]);
    // #758 — 일반 파일만 읽는다 (앱의 `config.readConfigFile` 과 같은 규칙). 장치를 가리키면 셸이
    // 끝없이 읽게 되고, 앱은 그 파일을 기본값으로 읽는다.
    if (!GLib.file_test(path, GLib.FileTest.IS_REGULAR)) return out;
    const [ok, bytes] = GLib.file_get_contents(path);
    if (ok && appIgnoredConfig(index, bytes)) {
      // #758 — 앱이 이 내용을 무시하고 기본값으로 시작했다. 같은 값을 써야 hotkey 기록이 맞는다.
      logIgnoredConfigOnce(index, bytes, (m) => global.log(m));
    } else if (ok) {
      const j = parseTomlSubset(new TextDecoder().decode(bytes));
      if (typeof j.hotkey === "string") {
        const a = toAccel(j.hotkey);
        if (a) {
          out.accel = a;
          out.hotkey = j.hotkey;
        }
      }
      if (typeof j.auto_start_hidden === "boolean") out.hidden = j.auto_start_hidden;
      if (typeof j.always_on_top === "boolean") out.alwaysOnTop = j.always_on_top;
      const w = j.window || {};
      if (typeof w.dock_position === "string") out.dock = w.dock_position;
      if (typeof w.width_percent === "number") out.wp = w.width_percent;
      if (typeof w.height_percent === "number") out.hp = w.height_percent;
      if (typeof w.offset_percent === "number") out.op = w.offset_percent;
    }
  } catch (e) {
    global.logError(LOG_TAG + " config read failed: " + e);
  }
  return out;
}

/** config 를 다시 읽고 hotkey 를 다시 잡는다. 몰려 오는 파일 이벤트를 한 번으로 묶는다. */
function scheduleConfigReload() {
  if (!st) return;
  if (st.configReloadId) GLib.source_remove(st.configReloadId);
  st.configReloadId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 150, () => {
    st.configReloadId = 0;
    syncHotkeys(readConfigs());
    return GLib.SOURCE_REMOVE;
  });
}

function readConfigs() {
  const configs = new Map();
  try {
    const path = configDirPath();
    const dir = GLib.Dir.open(path, 0);
    let name;
    while ((name = dir.read_name()) !== null) {
      const match = /^config_(0|[1-9][0-9]*)\.toml$/.exec(name);
      if (match) configs.set(Number(match[1]), readConfig(Number(match[1])));
    }
    dir.close();
  } catch (e) {
    global.logError(LOG_TAG + " config directory read failed: " + e);
  }
  return new Map([...configs.entries()].sort((a, b) => a[0] - b[0]));
}

/** #616 — 겹침 판정을 다시 돌린다. Cinnamon 자신이 같은 신호로 목록을 재등록하므로 그 뒤에 재야 한다.
 *
 * 이미 성공한 항목은 `registerHotkey` 의 `st.hotkeys.get(name) === cfg.accel` 조기 반환에 걸려
 * 건너뛴다 — 실패로 남아 있던 것만 다시 시도한다.
 */
function scheduleHotkeyResync() {
  if (st?.hotkeyResyncId) GLib.source_remove(st.hotkeyResyncId);
  if (!st) return;
  st.hotkeyResyncId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 400, () => {
    st.hotkeyResyncId = 0;
    for (const [index, cfg] of st.configs) registerHotkey(index, cfg);
    return GLib.SOURCE_REMOVE;
  });
}

/** GTK accelerator 를 비교용으로 정규화 — 수식키를 **집합**으로 보고 별칭 · 순서 · 대소문자를 없앤다.
 *
 * 우리가 만드는 형식 (`toAccel`) 은 `<Control><Shift>t` 처럼 고정 순서지만, Cinnamon 자신의 바인딩은
 * `<Primary>` (GTK 에서 `<Control>` 의 별칭) 를 쓰고 순서도 다르다. 문자열을 그대로 비교하면 같은
 * 조합을 다른 것으로 읽는다.
 */
function normalizeAccel(accel) {
  const raw = String(accel || "").trim();
  if (!raw) return null;
  const mods = new Set();
  const modRe = /<([A-Za-z0-9]+)>/g;
  let m;
  while ((m = modRe.exec(raw)) !== null) {
    const t = m[1].toLowerCase();
    if (t === "control" || t === "ctrl" || t === "primary") mods.add("control");
    else if (t === "shift") mods.add("shift");
    else if (t === "alt" || t === "mod1") mods.add("alt");
    else if (t === "super" || t === "meta" || t === "mod4" || t === "hyper") mods.add("super");
    else mods.add(t); // 모르는 수식키는 그대로 — 다르면 다른 조합으로 남는다
  }
  const key = raw.replace(modRe, "").trim();
  if (!key) return null;
  // GTK 는 한 글자 키의 대소문자를 구분하지 않는다. keycode 표기 (`0x31`) 도 소문자로 모은다.
  const norm = key.length === 1 || /^0[xX][0-9a-fA-F]+$/.test(key) ? key.toLowerCase() : key;
  return [...mods].sort().join("+") + "|" + norm;
}

/** #616 — 이 accel 을 **우리 것이 아닌** Cinnamon 단축키가 이미 잡고 있는가. 잡은 쪽 이름을 돌려준다.
 *
 * **왜 등록 전에 직접 보는가.** `addHotKey` 는 조합이 겹쳐도 실패하지 않는다 (#510 실측). 그런데
 * 2026-09-04 실기에서 그 다음이 갈렸다 — 같은 조합을 둘이 등록하면 muffin 은 두 등록을 모두 받아
 * 주지만 **먼저 등록된 쪽만 발화하고 나중 것은 조용히 죽는다** (새 이름 두 쌍 · 등록 순서를 뒤집어
 * 두 번 확인). 그리고 Cinnamon 자신의 바인딩은 extension 보다 **먼저** 등록된다 (같은 세션에서
 * 자체 바인딩 id 97~173 · 우리 것 168 — 71 개가 앞선다). 즉 겹치면 **우리 hotkey 가 안 먹는다.**
 *
 * 반환값이 있으면 호출처가 `writeHotkeyState(..., false)` 로 남기고, worker 가 부팅 때 그것을 읽어
 * 안내 후 종료한다 (#510 의 경로 그대로) — "부를 수 없는 창" 으로 남기지 않는다.
 *
 * 판정할 수 없으면 (`bindings` 를 못 읽음 · accel 을 정규화 못 함) `null` 이다. 못 봤다는 것과
 * 겹쳤다는 것은 다르고, 잘못된 종료는 놓친 감지보다 나쁘다 (SPEC §2.1).
 */
function conflictingHotkeyOwner(index, accel) {
  const want = normalizeAccel(accel);
  if (!want) return null;
  const mine = `${APP}-toggle-${index}`;
  try {
    for (const b of Main.keybindingManager.bindings.values()) {
      if (!b || b.name === mine) continue; // 우리 자신의 재등록은 충돌이 아니다
      for (const one of b.bindings || []) {
        if (normalizeAccel(one) === want) return b.name;
      }
    }
  } catch (e) {
    global.logError(`${LOG_TAG} hotkey conflict scan failed: ${e}`);
    return null;
  }
  return null;
}

function registerHotkey(index, cfg) {
  const name = `${APP}-toggle-${index}`;
  if (!cfg.accel) {
    // #510 — accel 로 옮기지 못한 것도 "hotkey 를 못 잡았다" 다 (알 수 없는 위치 이름 등).
    global.logError(`${LOG_TAG} no usable accelerator — index ${index} hotkey ${JSON.stringify(cfg.hotkey)}`);
    writeHotkeyState(index, cfg.hotkey, false);
    return;
  }
  // 이미 같은 accel 로 잡혀 있으면 손대지 않는다 — 성공 기록도 그때 이미 남았다.
  if (st.hotkeys.get(name) === cfg.accel) return;
  if (st.hotkeys.has(name)) {
    try { Main.keybindingManager.removeHotKey(name); } catch (_e) {}
  }
  // #616 — 겹침은 `addHotKey` 가 알려 주지 않으므로 **등록 전에** 목록을 본다 (위 함수 주석).
  // 우리 자신의 옛 바인딩은 바로 위에서 뗐으므로 여기서 자기 자신에 걸리지 않는다.
  const taken = conflictingHotkeyOwner(index, cfg.accel);
  if (taken) {
    global.logError(`${LOG_TAG} hotkey already claimed by "${taken}" — index ${index} accel ${JSON.stringify(cfg.accel)}`);
    writeHotkeyState(index, cfg.hotkey, false);
    return;
  }
  // **실패가 조용하면 진단이 안 된다.** #496 1-c 검증에서 GNOME 쪽 같은 자리가
  // 위치 표기를 못 받아 grab 이 실패했는데 로그가 없어 원인이 안 보였다. 실패한
  // 것은 `st.hotkeys` 에 넣지 않는다 — 넣으면 config 가 다시 와도 재시도하지 않는다.
  //
  // #510 — 로그는 Cinnamon 쪽 journal 이라 tildaz 가 못 읽는다. 같은 사실을 worker 가
  // 읽을 수 있는 자리에도 남긴다. 그래야 "부를 수 없는 창" 대신 안내 후 종료가 된다.
  if (Main.keybindingManager.addHotKey(name, cfg.accel, () => toggle(index)) === false) {
    global.logError(`${LOG_TAG} hotkey registration failed — index ${index} accel ${JSON.stringify(cfg.accel)}`);
    writeHotkeyState(index, cfg.hotkey, false);
    return;
  }
  st.hotkeys.set(name, cfg.accel);
  writeHotkeyState(index, cfg.hotkey, true);
}

function syncHotkeys(nextConfigs) {
  for (const [name, accel] of st.hotkeys) {
    const match = new RegExp(`^${APP}-toggle-(0|[1-9][0-9]*)$`).exec(name);
    const next = match ? nextConfigs.get(Number(match[1])) : null;
    if (next?.accel === accel) continue;
    try { Main.keybindingManager.removeHotKey(name); } catch (_e) {}
    st.hotkeys.delete(name);
  }
  st.configs = nextConfigs;
  for (const [index, cfg] of nextConfigs) registerHotkey(index, cfg);
}

/**
 * TOML 의 **아주 좁은 부분집합** 파서 — 최상위 스칼라와 `[window]` 같은 한 단계
 * 테이블, 문자열 · 숫자 · 참거짓만 본다.
 *
 * GJS 에 TOML 파서가 없어서 직접 둔다. 읽을 파일은 `src/config.zig` 가 만든 템플릿
 * 하나뿐이라 (사용자 편집 포함) 문법 범위가 좁다. 배열 (`glyph_fallback` ·
 * `[keys]` 의 값들) · 여러 줄 문자열 · 점 표기 키는 값을 건너뛴다 — 우리가 읽는
 * 키에는 그런 값이 없다.
 *
 * 주석은 **문자열 밖에서만** 자른다. 안 그러면 `hotkey = "ctrl+#"` 같은 값이 잘린다.
 */
function parseTomlSubset(text) {
  const root = {};
  let table = root;
  for (const rawLine of String(text).split("\n")) {
    const line = tomlStripComment(rawLine).trim();
    if (!line) continue;
    const section = /^\[([A-Za-z0-9_]+)\]$/.exec(line);
    if (section) {
      if (typeof root[section[1]] !== "object" || root[section[1]] === null) root[section[1]] = {};
      table = root[section[1]];
      continue;
    }
    const pair = /^([A-Za-z0-9_-]+)\s*=\s*(.*)$/.exec(line);
    if (!pair) continue;
    const value = tomlValue(pair[2].trim());
    if (value !== undefined) table[pair[1]] = value;
  }
  return root;
}

function tomlStripComment(line) {
  let quoted = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (quoted) {
      if (c === "\\") i++;
      else if (c === '"') quoted = false;
    } else if (c === '"') quoted = true;
    else if (c === "#") return line.slice(0, i);
  }
  return line;
}

function tomlValue(text) {
  if (text.startsWith('"')) {
    let out = "";
    for (let i = 1; i < text.length; i++) {
      const c = text[i];
      if (c === "\\") {
        const next = text[++i];
        out += next === "n" ? "\n" : next === "t" ? "\t" : next;
      } else if (c === '"') {
        return out;
      } else {
        out += c;
      }
    }
    return undefined; // 닫히지 않은 문자열
  }
  if (text === "true") return true;
  if (text === "false") return false;
  if (/^[+-]?(\d+(\.\d+)?|\.\d+)([eE][+-]?\d+)?$/.test(text)) return Number(text);
  return undefined; // 배열 등 — 우리가 안 읽는 값
}

/**
 * #496 1-c — 위치 표기(`[Backquote]`)가 가리키는 **xkb keycode** (= evdev + 8).
 *
 * `src/physical_key.zig` 의 표와 같은 값이어야 한다. 어긋나면 조용히 **옆 키**에
 * 붙으므로 (Muffin 은 틀린 숫자를 거부하지 않는다) zig 쪽 test 가 두 표를 묶는다 —
 * `#496 1-c the Shell extension position tables match physical_key`.
 */
const POSITION_KEYCODES = {
  f1: 0x43, f2: 0x44, f3: 0x45, f4: 0x46, f5: 0x47, f6: 0x48,
  f7: 0x49, f8: 0x4a, f9: 0x4b, f10: 0x4c, f11: 0x5f, f12: 0x60,
  f13: 0xbf, f14: 0xc0, f15: 0xc1, f16: 0xc2, f17: 0xc3, f18: 0xc4,
  f19: 0xc5, f20: 0xc6, f21: 0xc7, f22: 0xc8, f23: 0xc9, f24: 0xca,
  keya: 0x26, keyb: 0x38, keyc: 0x36, keyd: 0x28, keye: 0x1a, keyf: 0x29,
  keyg: 0x2a, keyh: 0x2b, keyi: 0x1f, keyj: 0x2c, keyk: 0x2d, keyl: 0x2e,
  keym: 0x3a, keyn: 0x39, keyo: 0x20, keyp: 0x21, keyq: 0x18, keyr: 0x1b,
  keys: 0x27, keyt: 0x1c, keyu: 0x1e, keyv: 0x37, keyw: 0x19, keyx: 0x35,
  keyy: 0x1d, keyz: 0x34, digit1: 0x0a, digit2: 0x0b, digit3: 0x0c, digit4: 0x0d,
  digit5: 0x0e, digit6: 0x0f, digit7: 0x10, digit8: 0x11, digit9: 0x12, digit0: 0x13,
  backquote: 0x31, minus: 0x14, equal: 0x15, bracketleft: 0x22, bracketright: 0x23, backslash: 0x33,
  semicolon: 0x2f, quote: 0x30, comma: 0x3b, period: 0x3c, slash: 0x3d, intlbackslash: 0x5e,
  intlyen: 0x84, intlro: 0x61, space: 0x41, tab: 0x17, escape: 0x09, enter: 0x24,
  backspace: 0x16, capslock: 0x42, printscreen: 0x6b, scrolllock: 0x4e, pause: 0x7f, contextmenu: 0x87,
  lang1: 0x82, lang2: 0x83, convert: 0x64, nonconvert: 0x66, kanamode: 0x65, insert: 0x76,
  delete: 0x77, home: 0x6e, end: 0x73, pageup: 0x70, pagedown: 0x75, arrowup: 0x6f,
  arrowdown: 0x74, arrowleft: 0x71, arrowright: 0x72, numlock: 0x4d, numpad0: 0x5a, numpad1: 0x57,
  numpad2: 0x58, numpad3: 0x59, numpad4: 0x53, numpad5: 0x54, numpad6: 0x55, numpad7: 0x4f,
  numpad8: 0x50, numpad9: 0x51, numpaddivide: 0x6a, numpadmultiply: 0x3f, numpadsubtract: 0x52, numpadadd: 0x56,
  numpadenter: 0x68, numpaddecimal: 0x5b, numpadequal: 0x7d,
};

/** tildaz hotkey 문자열("ctrl+shift+t" / "f1" / "super+grave") → GTK accelerator. */

function toAccel(s) {
  let mods = "";
  let key = "";
  for (const raw of String(s).split("+")) {
    const t = raw.trim().toLowerCase();
    if (t === "ctrl" || t === "control") mods += "<Control>";
    else if (t === "shift") mods += "<Shift>";
    else if (t === "alt" || t === "option" || t === "opt") mods += "<Alt>";
    else if (["super", "cmd", "command", "win", "meta", "logo"].includes(t))
      mods += "<Super>";
    else if (t.length > 0) key = t;
  }
  if (!key) return null;
  // #496 1-c — 위치 표기 `[Backquote]` 는 **자리**다. GTK 의 `is_keycode()` 가 `0x` +
  // **정확히 두 자리** hex 만 keycode 로 인정하고, Muffin 은 그 값을 변환 없이
  // `combo->keycode` 에 넣어 xkb keycode (= evdev + 8) 와 견준다. 값은
  // `src/physical_key.zig` 의 Linux xkb keycode 표와 같다.
  //
  // 실측 (GNOME 50.4, nested): `<Control>[backquote]` 는 `grab_accelerator` 가 0
  // (`KeyBindingAction.NONE`) 을 내고 `<Control>0x31` 은 받는다 (#496 1-c).
  const position = /^\[(.+)\]$/.exec(key);
  if (position) {
    const code = POSITION_KEYCODES[position[1]];
    if (code === undefined) {
      console.log(`${LOG_TAG} unknown position "${key}" in hotkey "${s}"`);
      return null;
    }
    return mods + "0x" + code.toString(16).padStart(2, "0");
  }
  if (/^f([1-9]|1[0-2])$/.test(key)) key = key.toUpperCase();
  else if (key === "`" || key === "grave" || key === "backquote") key = "grave";
  else if (key === "space") key = "space";
  else if (key === "esc" || key === "escape") key = "Escape";
  else if (key === "enter" || key === "return") key = "Return";
  else if (key === "tab") key = "Tab";
  // #693 — 앱 파서 (`config.zig` `hotkeyKeyFromName`) 가 받는 나머지 이름을 GTK 이름으로.
  // `linuxKeysymName` 과 같은 표다 — 빠지면 `<Control>pageup` 처럼 GTK 가 모르는 이름이 나간다.
  else if (key === "pageup" || key === "pgup" || key === "page_up") key = "Page_Up";
  else if (key === "pagedown" || key === "pgdn" || key === "page_down") key = "Page_Down";
  else if (key === "left") key = "Left";
  else if (key === "right") key = "Right";
  else if (key === "up") key = "Up";
  else if (key === "down") key = "Down";
  else if (key === "[" || key === "bracketleft") key = "bracketleft";
  else if (key === "]" || key === "bracketright") key = "bracketright";
  // a-z / 0-9 는 그대로.
  return mods + key;
}

/** MetaWindowActor → MetaWindow. muffin 은 get_meta_window() 제공. */
function metaWindowOf(actor) {
  if (typeof actor.get_meta_window === "function") return actor.get_meta_window();
  return actor.meta_window || null;
}

function wmClassEq(win, id) {
  if (!win) return false;
  const c = win.get_wm_class();
  return c === id || (c && c.toLowerCase() === id);
}

/* #859 — 모니터가 하나도 없는지. KVM 전환 · 케이블 분리 때 잠깐 0 개가 된다. 그동안 창의
 * 모니터는 NULL 이고, muffin 의 `move_to_monitor` 는 검사 없이 `window->monitor->number` 를 읽어
 * 셸이 죽는다 (#856 은 GNOME 에서 같은 자리). `get_current_monitor()` 는 0 을 돌려주니 번호로는
 * 가를 수 없다. */
function noMonitors() {
  return global.display.get_n_monitors() === 0;
}

/* #859 — 놓을 모니터 (SPEC `표시 모니터`). 보일 때는 마우스 모니터 (`keep` false), 해상도 · 구성이
 * 바뀔 때는 창이 있던 모니터 (`keep` true). 창의 모니터가 없거나 범위 밖이면 마우스 모니터예요.
 * 예전에는 구성이 바뀔 때도 마우스 모니터로 옮겨 SPEC 과 달랐어요. `noMonitors()` 가 false 일
 * 때만 부른다. */
function targetMonitor(win, keep) {
  const n = global.display.get_n_monitors();
  if (keep) {
    const m = win.get_monitor();
    if (m >= 0 && m < n) return m;
  }
  const cur = global.display.get_current_monitor();
  return cur >= 0 && cur < n ? cur : 0;
}

// #859 — 관리 목록에 넣고, 창이 닫히면 뺀다. 빼지 않으면 닫힌 창이 목록에 남아 재배치와
// 다이얼로그의 부모 고르기 (`placeDialog`) 가 그 창을 집는다.
function manage(win) {
  if (st.unmanagedIds.has(win)) return;
  st.managed.add(win);
  st.unmanagedIds.set(
    win,
    win.connect("unmanaged", () => {
      st?.managed.delete(win);
      st?.taskbarPatched.delete(win);
      st?.unmanagedIds.delete(win);
    })
  );
}

/** app_id(wm_class)와 title이 모두 같은 번호인 worker면 index, 아니면 null. */
/* #654 — 제목의 접두어는 `WINDOW_TITLE_PREFIX` 토큰으로 받는다 (`instances.zig` 의
 * `window_title_prefix` 와 짝). 한쪽만 바뀌면 여기서 번호를 못 읽어 확장이 그 창을 통째로
 * 놓친다 — 배치 · 토글 · 전역 hotkey 가 죽는다. 그래서 정규식에 접두어를 박지 않고, 접두어를
 * 문자열로 떼어 낸 뒤 남은 자리만 정수인지 본다. */
function workerIndex(win) {
  if (!win) return null;
  const title = win.get_title?.() || "";
  if (!title.startsWith(WINDOW_TITLE_PREFIX)) return null;
  const match = /^(0|[1-9][0-9]*)$/.exec(title.slice(WINDOW_TITLE_PREFIX.length));
  if (!match) return null;
  const index = Number(match[1]);
  return wmClassEq(win, `${WORKER_APP_ID_PREFIX}${index}`) ? index : null;
}

function isTildaz(win) {
  return workerIndex(win) !== null;
}

/** wm_class === "tildaz-dialog" (quit confirm / About 등 별도 toplevel). */
function isDialog(win) {
  return wmClassEq(win, DIALOG_APP_ID);
}

/** 떠 있는 tildaz 터미널 창 찾기 (없으면 null). global.get_window_actors() 는 muffin·
 *  cinnamon-global.c 에 확실히 있는 API (GNOME 의 display.list_all_windows() 는
 *  muffin 에 없어 toggle 이 예외로 죽었다 — #229 실측). */
function find(index) {
  const actors = global.get_window_actors();
  for (let i = 0; i < actors.length; i++) {
    const win = metaWindowOf(actors[i]);
    if (workerIndex(win) === index) return win;
  }
  return null;
}

// muffin도 minimize된 parent의 transient dialog를 map하지 않을 수 있다. 생성 직후
// 비어 있는 wm_class는 notify에서 받고, idle에서 set_parent 반영 뒤 parent를 복원한다.
function watchDialogBeforeMap(win) {
  let watcherId = 0;
  const stopWatching = () => {
    if (!watcherId) return;
    try {
      win.disconnect(watcherId);
    } catch (_e) {}
    st.dialogClassWatchers.delete(win);
    watcherId = 0;
  };
  const inspect = () => {
    const c = win.get_wm_class?.();
    if (!c) return;
    stopWatching();
    if (c.toLowerCase() !== DIALOG_APP_ID) return;

    let idleId = 0;
    idleId = GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
      st?.dialogIdleIds.delete(idleId);
      const term = win.get_transient_for?.() || null;
      if (term) restoreDialogParent(term);
      return GLib.SOURCE_REMOVE;
    });
    st.dialogIdleIds.add(idleId);
  };

  watcherId = win.connect("notify::wm-class", inspect);
  st.dialogClassWatchers.set(win, watcherId);
  inspect();
}

function onMap(actor) {
  const win = metaWindowOf(actor);
  if (isDialog(win)) {
    placeDialog(win);
    return;
  }
  const index = workerIndex(win);
  if (index === null) return;
  // tildaz 가 뜰 때마다 config 재독 (single source of truth — config 바꾸고 tildaz
  // 만 재실행해도 extension reload 없이 반영). hotkey 변경은 enable 의 addHotKey
  // 라 예외(extension reload/relogin 필요).
  const cfg = readConfig(index);
  st.configs.set(index, cfg);
  registerHotkey(index, cfg);
  place(win, cfg, false);
  // #900 — 로그인 자동 실행으로 뜬 창 + auto_start_hidden=true → 배치 후 숨김(첫 hotkey 로
  // 등장). 사람이 띄운 창은 늘 보인다. tildaz 는 Cinnamon 에서 자기 auto_start_hidden 을
  // 무시하고 항상 창을 만들어 (showing on start), 숨김은 여기서 minimize 로 실현한다. 자동
  // 실행 표시는 조건과 상관없이 늘 읽어 지운다 (`consumeAutostartMarker`).
  const autostarted = consumeAutostartMarker(index);
  if (cfg.hidden && autostarted) {
    // #801 — 다이얼로그 (시작 안내) 가 이미 있으면 숨기지 않는다. 다이얼로그는 뜰 때 부모를
    // 되살리는데 (restoreDialogParent), 다이얼로그가 이 map 보다 먼저 생기면 그 뒤의 minimize 가
    // 다이얼로그까지 숨겨 아무것도 안 보였다 (nested Cinnamon 6.6.9 · 4 회 중 3 회).
    if (dialogChildOf(win)) {
      global.log(`${LOG_TAG} auto_start_hidden ignored — a dialog needs the window behind it`);
    } else {
      skipNextEffect(win);
      win.minimize();
    }
    return;
  }
  // #883 — 보이는 채로 뜬 창을 활성화한다. muffin 은 새로 뜬 창에 포커스를 주지 않을 때가 있어서
  // (메뉴로 띄워도 뒤 창에 입력됐다 — Cinnamon 6.8.4 실기), 창은 보이는데 타이핑이 안 됐다.
  // GNOME extension 의 첫 표시 (`reveal`) 와 같은 동작이다. 다이얼로그가 이미 떠 있으면 toggle 과
  // 같은 순서로 다이얼로그를 앞에 둔다 (#801).
  Main.activateWindow(win);
  const dialog = openDialogOf(win);
  if (dialog) Main.activateWindow(dialog);
}

/** #801 — `term` 을 부모로 둔 tildaz dialog. 아직 map 되지 않은 것도 창 목록에는 있다. */
function dialogChildOf(term) {
  const actors = global.get_window_actors();
  for (let i = 0; i < actors.length; i++) {
    const w = metaWindowOf(actors[i]);
    if (isDialog(w) && w.get_transient_for?.() === term) return w;
  }
  return null;
}

/** #709 — 다음 최소화 · 복원 효과 하나를 건너뛴다 (GNOME `Main.wm.skipNextEffect` 대응). */
function skipNextEffect(win) {
  const actor = win.get_compositor_private();
  if (actor && st) st.skipEffectActors.add(actor);
}

// hotkey toggle — extension 이 직접 minimize/unminimize. tildaz 의 --toggle(null
// buffer)에 맡기지 않는다(위 헤더 주석). 위에 있으면 숨김, 다른 창 뒤로
// 물러났으면 앞으로 (#929), minimized 면 보임 + 위치 재확정.
function toggle(index) {
  try {
    const win = find(index);
    if (!win) return; // toggle 전용 — 미실행 시 무동작(실행은 autostart/메뉴).
    if (!win.minimized) {
      // #801 — 다이얼로그가 떠 있으면 숨기지 않고 다이얼로그를 앞으로. 숨기면 아래
      // defocusAfterHide 가 다이얼로그를 활성화하고, muffin 은 창을 활성화할 때 조상을 모두
      // 되살려서 (meta_window_activate_full → unminimize_window_and_all_transient_parents)
      // 터미널이 바로 다시 나타났다 — hotkey 가 안 먹는 것처럼 보였다.
      const dialog = openDialogOf(win);
      if (dialog) {
        global.log(`${LOG_TAG} hide skipped — a dialog is open; brought it to the front`);
        Main.activateWindow(dialog);
        return;
      }
      // #929 — 물러난 창은 다른 창에 가려져 있을 수 있다. 숨기면 사용자가 부른 창이 안 보인다.
      if (!win.is_above()) {
        global.log(`${LOG_TAG} brought ${index} back to the front`);
        win.make_above();
        Main.activateWindow(win);
        return;
      }
      skipNextEffect(win);
      win.minimize();
      defocusAfterHide(win);
      return;
    }
    if (win.minimized) {
      skipNextEffect(win);
      win.unminimize();
    }
    // 재배치 — minimize/unminimize 는 geometry 를 보존하지만, drift / 첫 show /
    // 다른 모니터로 커서 이동 대비해 위치를 다시 확정(커서 모니터 기준).
    place(win, st.configs.get(index), false);
    Main.activateWindow(win);
    // #801 — 숨은 채 다이얼로그가 떠 있었으면 터미널을 그 뒤에 두고 다이얼로그를 앞으로.
    // 위 activateWindow 가 터미널에 포커스를 줘서 그대로 두면 다이얼로그가 뒤로 밀린다.
    const dialog = openDialogOf(win);
    if (dialog) Main.activateWindow(dialog);
  } catch (e) {
    global.logError(LOG_TAG + " toggle failed: " + e);
  }
}

// #929 — z-order 양보 (SPEC §3). GNOME 확장의 `_yieldToFocusWindow` 와 같은 동작이고 근거도
// 거기 있다. muffin 의 `meta_window_unmake_above` 도 고정을 풀면서 창을 맨 위로 올리므로 푼 뒤에
// 포커스 창을 다시 올린다.
function yieldToFocusWindow() {
  try {
    const focus = global.display.focus_window;
    if (!st || !focus || isDialog(focus)) return;
    const type = focus.get_window_type();
    if (type === Meta.WindowType.DESKTOP || type === Meta.WindowType.DOCK) return;
    if (st.managed.has(focus) && !focus.is_above()) focus.make_above();
    if (Meta.prefs_get_focus_mode() !== CDesktopEnums.FocusMode.CLICK) return;
    let yielded = false;
    for (const win of st.managed) {
      if (win === focus || win.minimized || !win.is_above()) continue;
      if (openDialogOf(win)) continue; // 다이얼로그가 위에 있는 동안은 부모도 그 자리에 둔다
      const cfg = st.configs.get(workerIndex(win));
      if (cfg && cfg.alwaysOnTop) continue; // config 가 늘 위를 골랐다
      win.unmake_above();
      yielded = true;
    }
    if (yielded) focus.raise();
  } catch (e) {
    global.logError(`${LOG_TAG} yield to the focused window failed: ${e}`);
  }
}

// 숨김 시 keyboard focus 를 다른 창으로 넘긴다 (#247). muffin 은 sticky+above 인
// tildaz 를 minimize 해도 focus 를 자동 이양하지 않아, 숨김 중에도 client 가
// wl_keyboard focus 를 유지한다 — Alt+Enter 토글이 먹고, 숨긴 직후 타이핑이 안
// 보이는 터미널로 새어든다. MRU tab list 의 다음 일반 창으로 focus 를 넘겨
// "숨김=비focus" 로 만든다 (Win/macOS 의 hidden=unfocused 모델 동등). GNOME 확장과 동형.
function defocusAfterHide(win) {
  try {
    const wm = global.workspace_manager || global.screen;
    const ws = wm.get_active_workspace();
    const now = global.get_current_time();
    const list = global.display.get_tab_list(Meta.TabList.NORMAL, ws);
    for (let i = 0; i < list.length; i++) {
      const w = list[i];
      if (w !== win && !w.minimized) {
        Main.activateWindow(w);
        return;
      }
    }
    // 넘길 창이 없으면(빈 데스크톱) input focus 자체를 해제.
    if (typeof global.display.unset_input_focus === "function") {
      global.display.unset_input_focus(now);
    }
  } catch (e) {
    global.logError(LOG_TAG + " defocus after hide failed: " + e);
  }
}

/** config 의 dock_position/width/height/offset 으로 `targetMonitor` 의 workArea 기준 배치
 *  (SPEC: drop-down 은 커서 모니터에, relayout 은 현재 모니터 유지). */
function place(win, c, keep) {
  // 관리 목록에는 먼저 넣는다 — 모니터가 돌아올 때 `replaceAllForMonitorChange` 가 이 창을 놓는다.
  manage(win);
  skipTaskbar(win); // 위치와 무관해서 모니터가 없어도 한다
  if (noMonitors()) {
    global.log(`${LOG_TAG} no monitor — placement skipped until one returns`);
    return;
  }
  const mi = targetMonitor(win, keep);
  const a = win.get_work_area_for_monitor(mi);
  if (!a) return;

  let w = Math.round((a.width * Math.min(c.wp, 100)) / 100);
  let h = Math.round((a.height * Math.min(c.hp, 100)) / 100);
  if (w < 1) w = a.width;
  if (h < 1) h = a.height;

  const offX = Math.round(((a.width - w) * c.op) / 100);
  const offY = Math.round(((a.height - h) * c.op) / 100);
  let x = a.x;
  let y = a.y;
  switch (c.dock) {
    case "bottom":
      x = a.x + offX;
      y = a.y + a.height - h;
      break;
    case "left":
      x = a.x;
      y = a.y + offY;
      break;
    case "right":
      x = a.x + a.width - w;
      y = a.y + offY;
      break;
    case "top":
    default:
      x = a.x + offX;
      y = a.y;
      break;
  }

  win.move_to_monitor(mi);
  // #373 — 목표 rect 가 지금과 같으면 창을 건드리지 않는다. monitors-changed 와
  // toggle 이 같은 place() 를 쓰므로, *크기가 실제로 달라질 때만* move_resize_frame 이
  // 나가게 해서 불필요한 재배치를 없앤다. (Windows 는 WM_DISPLAYCHANGE 의 lParam
  // 해상도를 캐시해 spurious broadcast 를 거르고 — window.zig 의 last_display_w/h —
  // Linux layer-shell 은 wl_output.mode 를 이전 값과 비교한다. 같은 규칙이다.)
  const cur = win.get_frame_rect();
  if (!cur || cur.x !== x || cur.y !== y || cur.width !== w || cur.height !== h) {
    win.move_resize_frame(false, x, y, w, h);
    // 드문 일이라 남긴다 — 어느 모니터에 놓았는지가 진단 근거다 (#859 · tool/zero-monitor-check).
    global.log(`${LOG_TAG} placed ${workerIndex(win)} on monitor ${mi}: ${x},${y} ${w}x${h}`);
  }
  // #929 — 모니터 변경 (`keep`) 때는 물러나 있던 창을 위로 올리지 않는다.
  if (!keep) win.make_above();
  win.stick();
}

/** dialog(tildaz-dialog)를 managed 터미널 위 중앙에 배치. 터미널이 없으면 커서
 *  모니터 workArea 중앙으로 fallback. 크기는 dialog 자신의 고정 크기 유지. */
function placeDialog(win) {
  const term = win.get_transient_for?.() || st.managed.values().next().value;
  if (term) {
    restoreDialogParent(term);
    centerDialogOn(win, term);
    followDialogParent(win, term);
  } else if (noMonitors()) {
    // #859 — 모니터가 없으면 옮기지 않는다.
    global.log(`${LOG_TAG} no monitor — dialog left where it is`);
  } else {
    const dr = win.get_frame_rect();
    const mi = global.display.get_current_monitor();
    const a = win.get_work_area_for_monitor(mi);
    if (!a) return;
    win.move_frame(
      true,
      a.x + Math.round((a.width - dr.width) / 2),
      a.y + Math.round((a.height - dr.height) / 2)
    );
  }
  win.make_above();
  win.stick();
  Main.activateWindow(win);
}

function centerDialogOn(win, term) {
  if (noMonitors()) return; // #859 — 부모가 제자리로 가면 followDialogParent 가 다시 놓는다
  const dr = win.get_frame_rect();
  const tr = term.get_frame_rect();
  const x = tr.x + Math.round((tr.width - dr.width) / 2);
  const y = tr.y + Math.round((tr.height - dr.height) / 2);
  if (dr.x !== x || dr.y !== y) win.move_frame(true, x, y);
}

// #782 — dialog 가 떠 있는 동안 부모를 따라간다. 부모 (worker) 가 map 직후 `place()` 의
// `move_resize_frame` 으로 제자리에 가는 중이면, muffin 은 크기가 바뀌는 이동을 앱이 새
// 크기로 commit 할 때까지 미룬다 (meta-window-wayland.c `can_move_now = FALSE`). 그 사이에
// dialog 가 map 되면 위 계산이 옛 rect 를 써서 화면 밖에 놓였다. 부모의 위치 · 크기가 실제로
// 바뀔 때마다 다시 가운데로 놓는다 — 해상도 변경으로 부모가 옮겨 갈 때도 같다
// (GNOME 의 modal dialog 가 부모를 따라 움직이는 것 — attach-modal-dialogs — 과 같은 관례).
function followDialogParent(win, term) {
  if (st.dialogFollowers.has(win)) return;
  const recenter = () => {
    try {
      centerDialogOn(win, term);
    } catch (e) {
      global.logError(`${LOG_TAG} dialog recenter failed: ${e}`);
    }
  };
  const stop = () => stopFollowingDialogParent(win);
  st.dialogFollowers.set(win, {
    term,
    termIds: [
      term.connect("position-changed", recenter),
      term.connect("size-changed", recenter),
      term.connect("unmanaged", stop),
    ],
    dialogId: win.connect("unmanaged", stop),
  });
}

/** #801 — 부모가 `term` 인, 떠 있는 dialog. `followDialogParent` 가 dialog 가 사는 동안 기록한다. */
function openDialogOf(term) {
  for (const [dialog, f] of st?.dialogFollowers || []) {
    if (f.term === term) return dialog;
  }
  return null;
}

function stopFollowingDialogParent(win) {
  const f = st?.dialogFollowers.get(win);
  if (!f) return;
  st.dialogFollowers.delete(win);
  for (const id of f.termIds) {
    try {
      f.term.disconnect(id);
    } catch (_e) {}
  }
  try {
    win.disconnect(f.dialogId);
  } catch (_e) {}
}

function restoreDialogParent(term) {
  if (term.minimized) {
    skipNextEffect(term);
    term.unminimize();
  }
  Main.activateWindow(term);
}

// Alt-Tab(appSwitcher) / grouped-window-list 에서 창을 숨긴다. 이들은 매번 새로
// 질의하는 **메서드 `is_skip_taskbar()`** 로 필터하므로(소스: appSwitcher.js:35/39/43,
// grouped-window-list:1018) 인스턴스 메서드를 override 한다 (GNOME 식 property getter
// override 는 Cinnamon 이 안 읽어 무효 — #229 실측). disable 에서 delete 로 복원.
// (패널 window-list·workspace-switcher 는 is_window_interesting 경로 — enable 의
// tracker 패치가 담당. Expo 는 둘 다 안 닿는 Cinnamon 한계 — 헤더 참고.)
function skipTaskbar(win) {
  if (st.taskbarPatched.has(win)) return;
  win.is_skip_taskbar = () => true;
  st.taskbarPatched.add(win);
}
