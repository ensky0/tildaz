/*
 * TildaZ Drop-down — GNOME Shell extension (#228)
 *
 * 왜 extension 인가: mutter 는 wlr-layer-shell 을 구현하지 않고, Wayland 는 client
 * 가 자기 창의 화면 위치를 지정하는 것을 금지한다(보안 + compositor 권한). 따라서
 * drop-down 의 핵심(상단 anchor + always-on-top + hotkey 토글)은 GNOME Shell
 * 프로세스 안(=이 extension)에서 privileged Meta API 로만 가능하다. tildaz 본체는
 * 평범한 Wayland xdg-shell client(app_id="tildaz.instanceN")로 두고, 이 extension
 * 이 번호별 창을 잡아 배치/토글한다. tildaz.desktop은 launcher 전용이라 앱 아이콘
 * 재클릭도 기존 창 activate가 아니라 launcher Exec을 호출한다.
 *
 * config = single source of truth: $XDG_CONFIG_HOME/tildaz/config_N.toml
 * (fallback: ~/.config/tildaz) 의 hotkey 와
 * window.{dock_position,width_percent,height_percent,offset_percent} 를 읽는다.
 *
 * 동작: app_id 감지 + config 기반 placement(move_resize_frame) + make_above +
 * stick + skip_taskbar(overview/Alt-Tab 에서 숨김) + hotkey 토글(위에 있으면 minimize
 * / 다른 창 뒤로 물러났으면 앞으로 (#929) / minimized 면 show). hotkey 는 toggle 전용 — tildaz 가 안 떠 있으면 무동작(KDE/sway/
 * Win/mac 과 동일한 일관모델). 실행은 autostart(enable 시 launch)/메뉴가 담당.
 * slide 애니메이션 / 멀티모니터 선택은 향후.
 */

import Meta from "gi://Meta";
import Shell from "gi://Shell";
import GLib from "gi://GLib";
import Gio from "gi://Gio";
import GDesktopEnums from "gi://GDesktopEnums";
import { Extension } from "resource:///org/gnome/shell/extensions/extension.js";
import * as Main from "resource:///org/gnome/shell/ui/main.js";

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
const EXTENSION_UUID = "__TILDAZ_EXT_UUID__";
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
const DESKTOP_ID = `${APP}.desktop`;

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
 *
 * 성공도 적는다. 실패 파일만 두면 지운 뒤에 남는 창이 생기고, 그 사이에 뜬 worker 가
 * 옛 실패를 읽는다.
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
    console.log(`${LOG_TAG} could not record hotkey state for index ${index}: ${e}`);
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
      console.log(`${LOG_TAG} could not remove the old extension's hotkey state ${name}: ${e}`);
    }
  }
  children.close(null);
}

/** #510 — 확장이 물러나면 기록도 거둔다. 남겨 두면 worker 가 없는 실패를 읽는다. */
function clearHotkeyState(index) {
  try {
    GLib.unlink(hotkeyStatePath(index));
  } catch (e) {
    console.log(`${LOG_TAG} could not clear hotkey state for index ${index}: ${e}`);
  }
}

/* #859 — 모니터가 하나도 없는지. KVM 전환 · 케이블 분리 때 잠깐 0 개가 된다. 그동안 창의
 * 모니터는 NULL 이고, mutter 의 `move_to_monitor` 는 검사 없이 `window->monitor->number` 를 읽어
 * 셸이 죽는다 (#856). mutter 도 이때는 창을 옮기지 않는다 (`meta_window_idle_move_resize` 의
 * headless 확인). `get_current_monitor()` 는 0 을 돌려주니 번호로는 가를 수 없다. */
function noMonitors() {
  return global.display.get_n_monitors() === 0 || Main.layoutManager.primaryIndex < 0;
}

/* #859 — 놓을 모니터 (SPEC `표시 모니터`). 보일 때는 마우스 모니터 (`keep` false), 해상도 · 구성이
 * 바뀔 때는 창이 있던 모니터 (`keep` true). 창의 모니터가 없거나 범위 밖이면 마우스 모니터예요.
 * 예전에는 늘 주 모니터 (`primaryIndex`) 였어요 — Cinnamon · Windows · macOS 와 달랐어요.
 * `noMonitors()` 가 false 일 때만 부른다. */
function targetMonitor(win, keep) {
  const n = global.display.get_n_monitors();
  if (keep) {
    const m = win.get_monitor();
    if (m >= 0 && m < n) return m;
  }
  const cur = global.display.get_current_monitor();
  return cur >= 0 && cur < n ? cur : 0;
}

function isDialog(win) {
  return win?.get_wm_class?.()?.toLowerCase() === DIALOG_APP_ID;
}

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
  const expected = `${WORKER_APP_ID_PREFIX}${index}`;
  const c = win.get_wm_class?.();
  const ci = win.get_wm_class_instance?.();
  const matches = value => typeof value === "string" && value.toLowerCase() === expected;
  return matches(c) || matches(ci) ? index : null;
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
 * 붙으므로 (Mutter 는 틀린 숫자를 거부하지 않는다) zig 쪽 test 가 두 표를 묶는다 —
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

export default class TildazExtension extends Extension {
  enable() {
    removeLegacyHotkeyState();
    this._appSystem = Shell.AppSystem.get_default();
    this._configs = this._readConfigs();
    this._mapWaitId = 0;
    this._windowCreatedId = 0;
    this._dialogClassWatchers = new Map();
    this._dialogIdleIds = new Set();
    this._dialogFollowers = new Map(); // #782 dialog → 부모 창 시그널 (_followDialogParent)
    this._managed = new Set();
    this._taskbarPatched = new Set();
    this._unmanagedIds = new Map(); // #859 관리 중인 창 → `unmanaged` 시그널 (_manage)
    this._startupHookId = 0; // hidden preload 의 startup-complete overview 닫기 hook
    this._shellSettings = null;
    this._shellSettingsId = 0;
    this._monitorsChangedId = 0; // #373 해상도 / 모니터 구성 변경 시 재배치
    this._workAreasChangedId = 0; // #373 work-area 확정 시점의 재계산
    // #929 — 다른 창이 포커스를 받으면 위 고정을 푼다 (`_yieldToFocusWindow`).
    this._focusWindowId = global.display.connect("notify::focus-window", () =>
      this._yieldToFocusWindow()
    );

    this._accelerators = new Map();
    this._acceleratorSignalId = global.display.connect(
      "accelerator-activated",
      (_display, action) => {
        const index = this._accelerators.get(action);
        if (index !== undefined) this._toggle(index);
      }
    );
    this._registerAccelerators();
    const configDir = Gio.File.new_for_path(configDirPath());
    try {
      this._configMonitor = configDir.monitor_directory(Gio.FileMonitorFlags.NONE, null);
      this._configMonitorId = this._configMonitor.connect("changed", () => this._scheduleConfigReload());
    } catch (_e) {
      this._configMonitor = null;
    }
    // #758 — 앱이 남기는 "이 config 는 기본값으로 읽었다" 표시도 감시한다 (`ignoredConfigPath`).
    // 모르는 번호의 worker 가 뜬 것 (`ENDPOINT_NAME`, #933) 도 여기서 본다.
    // **이 두 이름에만 반응한다** — 같은 디렉터리의 `instanceN.hotkey` 는 이 확장이 쓰므로, 거기
    // 반응하면 재등록 → 재기록의 자가 루프가 된다.
    try {
      GLib.mkdir_with_parents(hotkeyStateDirPath(), 0o700);
      this._runMonitor = Gio.File.new_for_path(hotkeyStateDirPath()).monitor_directory(Gio.FileMonitorFlags.NONE, null);
      this._runMonitorId = this._runMonitor.connect("changed", (_monitor, file) => {
        const name = file?.get_basename() || "";
        if (IGNORED_CONFIG_NAME.test(name) || isUnknownWorkerEndpoint(name, this._configs)) this._scheduleConfigReload();
      });
    } catch (_e) {
      this._runMonitor = null;
    }

    // 배치(우측 드롭다운) 핸들러는 auto_start 와 무관하게 *항상* 건다 — 그래야 앱
    // 그리드/터미널로 수동 실행해도(auto_start=false) extension 이 그 창을 잡아
    // 드롭다운으로 만든다. (전엔 _launch 안에서만 걸려 수동 실행이 일반 창으로 떴다.)
    this._armDialogCreationHandler();
    this._armMapHandler();

    // #373 — 해상도 / 모니터 구성 변경 시 재배치. 이게 없으면 다음 단축키로 보일 때까지
    // 옛 work-area 기준 크기로 남는다 (숨겨 둔 창도 지금 맞춰 둔다).
    // 세 platform 의 동작(Windows WM_DISPLAYCHANGE / macOS
    // NSApplicationDidChangeScreenParameters / Linux layer-shell wl_output.mode)과 맞춘다.
    //
    // **두 시그널을 모두 듣는 이유** — `monitors-changed` 는 패널 strut 이 반영되기
    // *전에* 온다. 그 시점의 `get_work_area_for_monitor` 는 아직 옛 값(혹은 패널을 안
    // 뺀 전체 화면)이라, 여기서만 배치하면 틀린 rect 를 요청하게 된다. Cinnamon 실측
    // (2026-08-02): 2560x1440 으로 내릴 때 `monitors-changed` 시점 work-area 가
    // 2560x1440 이고 확정값 2560x1400 은 뒤이은 `workareas-changed` 에서 온다. 그동안
    // 결과가 맞아 보였던 건 muffin 이 사후에 창을 work-area 로 clamp 해줬기 때문이고,
    // 그 보정에 기대면 타이밍에 따라 어긋난다 (사용자가 본 간헐적 오배치).
    // `workareas-changed` 는 확정값과 함께 오므로 여기서 다시 계산해 바로잡는다.
    // 반대로 `monitors-changed` 만 오고 work-area 가 안 바뀌는 경우(모니터 재배열로
    // *커서 모니터* 만 달라짐)도 있어 둘 다 필요하다. 중복 호출은 아래 `_place` 의
    // 멱등 가드가 흡수한다.
    this._monitorsChangedId = Main.layoutManager.connect("monitors-changed", () =>
      this._replaceAllForMonitorChange()
    );
    this._workAreasChangedId = global.display.connect("workareas-changed", () =>
      this._replaceAllForMonitorChange()
    );

    // auto_start 면 로그인(enable) 시 미리 launch. 표시/숨김은 map 핸들러가
    // config(auto_start_hidden) 와 앱의 자동 실행 표시로 결정한다 (#900 — 자동 실행 +
    // true → 배치 후 숨김, hotkey 로 등장. 그 밖에는 우측에 바로 표시). auto_start=false 면 로그인 시 안 뜨고(앱 그리드/터미널로
    // 수동 실행), F1 은 실행 중일 때만 toggle(미실행 시 무동작). zig 는 GNOME 에서
    // autostart .desktop 을 삭제하므로 launch lifecycle 은 여기(extension)가 담당한다.
    if (this._configs.size === 0 || [...this._configs.values()].some(c => c.autoStart)) this._scheduleAutostart();
  }

  /** config 를 다시 읽고 hotkey 를 다시 잡는다. 몰려 오는 파일 이벤트를 한 번으로 묶는다. */
  _scheduleConfigReload() {
    if (this._configReloadId) GLib.source_remove(this._configReloadId);
    this._configReloadId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 150, () => {
      this._configReloadId = 0;
      this._configs = this._readConfigs();
      this._unregisterAccelerators();
      this._registerAccelerators();
      return GLib.SOURCE_REMOVE;
    });
  }

  _registerAccelerators() {
    for (const [index, cfg] of this._configs) {
      if (!cfg.accel) {
        // #510 — accel 로 옮기지 못한 것도 "hotkey 를 못 잡았다" 다 (알 수 없는 위치
        // 이름 등). 셸에서는 grab 을 시도조차 못 하므로 여기서 실패로 기록한다.
        console.log(`${LOG_TAG} no usable accelerator — index ${index} hotkey ${JSON.stringify(cfg.hotkey)}`);
        writeHotkeyState(index, cfg.hotkey, false);
        continue;
      }
      const action = global.display.grab_accelerator(cfg.accel, Meta.KeyBindingFlags.NONE);
      if (action && action !== Meta.KeyBindingAction.NONE) {
        this._accelerators.set(action, index);
        Main.wm.allowKeybinding(
          Meta.external_binding_name_for_action(action),
          Shell.ActionMode.NORMAL | Shell.ActionMode.OVERVIEW | Shell.ActionMode.POPUP
        );
        writeHotkeyState(index, cfg.hotkey, true);
      } else {
        // **실패가 조용하면 진단이 안 된다.** #496 1-c 검증에서 위치 표기가
        // `<Control>[backquote]` 로 흘러 grab 이 0 을 냈는데, 로그가 없어 nested
        // GNOME 에 계측을 심고서야 원인을 봤다. 그 한 줄을 여기 남긴다.
        //
        // #510 — 로그는 셸 journal 이라 tildaz 가 못 읽는다. 같은 사실을 worker 가
        // 읽을 수 있는 자리에도 남긴다. 그래야 "부를 수 없는 창" 대신 안내 후 종료가 된다.
        console.log(`${LOG_TAG} accelerator grab failed — index ${index} accel ${JSON.stringify(cfg.accel)}`);
        writeHotkeyState(index, cfg.hotkey, false);
      }
    }
  }

  _unregisterAccelerators() {
    for (const action of this._accelerators?.keys() || []) global.display.ungrab_accelerator(action);
    this._accelerators = new Map();
  }

  /** #510 — 확장이 hotkey 를 더는 맡지 않으면 기록도 거둔다 (`disable`). */
  _clearHotkeyStates() {
    for (const index of this._configs?.keys() || []) clearHotkeyState(index);
  }

  disable() {
    loggedIgnoredConfig.clear();
    if (this._monitorsChangedId) {
      try {
        Main.layoutManager.disconnect(this._monitorsChangedId);
      } catch (_e) {}
      this._monitorsChangedId = 0;
    }
    if (this._workAreasChangedId) {
      try {
        global.display.disconnect(this._workAreasChangedId);
      } catch (_e) {}
      this._workAreasChangedId = 0;
    }
    if (this._acceleratorSignalId) global.display.disconnect(this._acceleratorSignalId);
    this._unregisterAccelerators();
    // #510 — grab 기록도 함께 거둔다. `_configs` 를 아래에서 비우므로 그 전에 해야 한다.
    this._clearHotkeyStates();
    if (this._configMonitorId) this._configMonitor.disconnect(this._configMonitorId);
    if (this._configMonitor) this._configMonitor.cancel();
    if (this._runMonitorId) this._runMonitor.disconnect(this._runMonitorId);
    if (this._runMonitor) this._runMonitor.cancel();
    if (this._configReloadId) GLib.source_remove(this._configReloadId);
    this._configReloadId = 0;
    if (this._mapWaitId) {
      global.window_manager.disconnect(this._mapWaitId);
      this._mapWaitId = 0;
    }
    if (this._windowCreatedId) {
      global.display.disconnect(this._windowCreatedId);
      this._windowCreatedId = 0;
    }
    for (const [win, id] of this._dialogClassWatchers || []) {
      try {
        win.disconnect(id);
      } catch (_e) {}
    }
    for (const id of this._dialogIdleIds || []) GLib.source_remove(id);
    this._dialogClassWatchers?.clear();
    this._dialogIdleIds?.clear();
    for (const win of [...(this._dialogFollowers?.keys() || [])]) this._stopFollowingDialogParent(win);
    if (this._focusWindowId) {
      global.display.disconnect(this._focusWindowId);
      this._focusWindowId = 0;
    }
    for (const win of this._managed || []) {
      try {
        // #676 — 확장을 끌 때 숨겨 둔 터미널을 최소화 상태로 남기면 사용자가
        // 전역 단축키도 창 목록도 없는 창을 잃는다. map handler를 위에서 먼저
        // 끊었으므로 여기서 복원해도 auto_start_hidden가 다시 minimize하지 않는다.
        const actor = win.get_compositor_private();
        if (actor) actor.opacity = 255;
        if (win.minimized) win.unminimize();
        win.unmake_above();
        win.unstick();
      } catch (_e) {}
    }
    for (const [win, id] of this._unmanagedIds || []) {
      try {
        win.disconnect(id);
      } catch (_e) {}
    }
    for (const win of this._taskbarPatched || []) {
      // configurable:true 로 정의했으므로 delete → GObject prototype getter 복귀.
      try {
        delete win.skip_taskbar;
      } catch (_e) {}
    }
    if (this._startupHookId) {
      try {
        Main.layoutManager.disconnect(this._startupHookId);
      } catch (_e) {}
      this._startupHookId = 0;
    }
    if (this._shellSettingsId) {
      this._shellSettings.disconnect(this._shellSettingsId);
      this._shellSettingsId = 0;
    }
    this._shellSettings = null;
    this._appSystem = null;
    this._configs = null;
    this._managed = null;
    this._taskbarPatched = null;
    this._unmanagedIds = null;
    this._accelerators = null;
    this._dialogClassWatchers = null;
    this._dialogIdleIds = null;
    this._dialogFollowers = null;
  }

  // `gnome-extensions enable` 전환 중에는 extension 이 이미 활성인데도
  // disabled-extensions 에 UUID 가 아직 남아 있다 (#676 GNOME 50.5 실측).
  // 이 순간 앱을 띄우면 앱은 사용자가 확장을 끈 것으로 올바르게 판정하고
  // 시작을 멈춘다. 고정 지연으로 덮지 않고, GNOME 이 세 설정을 모두
  // 활성 상태로 반영했다는 changed 신호를 받은 뒤 실행한다.
  _scheduleAutostart() {
    if (this._shellSettingsId) return;
    try {
      this._shellSettings = new Gio.Settings({ schema_id: "org.gnome.shell" });
    } catch (e) {
      console.log(`${LOG_TAG} Shell settings watch failed: ${e}`);
      return;
    }

    const launchWhenEnabled = () => {
      const enabled = this._shellSettings.get_strv("enabled-extensions").includes(EXTENSION_UUID);
      const disabled = this._shellSettings.get_strv("disabled-extensions").includes(EXTENSION_UUID);
      const allDisabled = this._shellSettings.get_boolean("disable-user-extensions");
      if (!enabled || disabled || allDisabled) return;

      if (this._shellSettingsId) {
        this._shellSettings.disconnect(this._shellSettingsId);
        this._shellSettingsId = 0;
      }
      // changed 신호를 받은 Shell 프로세스와 달리 지금 띄울 worker 는
      // 새 GSettings client 다. pending write 를 backend 에 먼저 반영해야 새
      // 프로세스가 옛 enabled=false / disabled=true 를 읽지 않는다.
      Gio.Settings.sync();
      this._launchAutostart();
    };
    this._shellSettingsId = this._shellSettings.connect("changed", launchWhenEnabled);
    launchWhenEnabled();
  }

  /** XDG config의 config_N.toml 읽기 (실패 시 해당 항목 제외). */
  _readConfig(index) {
    // #719 — 빠진 줄 · 읽을 수 없는 값은 앱이 그 config 로 쓰는 키다 (`defaultHotkeyFor`).
    const fallback = defaultHotkeyFor(index);
    const out = {
      accel: fallback ? this._toAccel(fallback) : null,
      // #510 — config 에 적힌 **원문**. worker 가 grab 결과 기록의 stale 여부를 이 값으로
      // 판정하므로 `accel` 로 변환하기 전 문자열이 그대로 필요하다. 줄이 없으면 기본 키 글자다 —
      // worker 도 같은 글자를 본다 (`instances.configHotkeyText`).
      hotkey: fallback,
      dock: "top",
      wp: 50,
      hp: 100,
      op: 100,
      // #719 — 앱의 `Defaults.auto_start` 와 같다 (dev 판은 끈다).
      autoStart: !IS_DEV,
      // #900 — 앱의 `Defaults.auto_start_hidden` 과 같다.
      autoStartHidden: true,
      // #929 — 앱의 `Defaults.always_on_top` 과 같다.
      alwaysOnTop: false,
    };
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
        logIgnoredConfigOnce(index, bytes, (m) => console.log(m));
      } else if (ok) {
        const j = parseTomlSubset(new TextDecoder().decode(bytes));
        if (typeof j.hotkey === "string") {
          // 못 읽는 값은 앱과 같이 그 번호의 기본 키로 간다 (#719). 예전에는 `<Super>grave` 로
          // 떨어져 사용자가 적지 않은 조합이 걸렸고 (#496 1-c), 그래서 아예 안 잡게 했었다 —
          // 걱정은 *앱과 다른* 키였고, 지금 기본값은 앱이 실제로 쓰는 키다.
          const accel = this._toAccel(j.hotkey);
          if (accel) {
            out.accel = accel;
            out.hotkey = j.hotkey;
          }
        }
        const w = j.window || {};
        if (typeof w.dock_position === "string") out.dock = w.dock_position;
        if (typeof w.width_percent === "number") out.wp = w.width_percent;
        if (typeof w.height_percent === "number") out.hp = w.height_percent;
        if (typeof w.offset_percent === "number") out.op = w.offset_percent;
        if (typeof j.auto_start === "boolean") out.autoStart = j.auto_start;
        if (typeof j.auto_start_hidden === "boolean") out.autoStartHidden = j.auto_start_hidden;
        if (typeof j.always_on_top === "boolean") out.alwaysOnTop = j.always_on_top;
      }
    } catch (e) {
      console.log(`${LOG_TAG} config read failed: ${e}`);
    }
    return out;
  }

  _readConfigs() {
    const configs = new Map();
    const dirPath = configDirPath();
    try {
      const dir = GLib.Dir.open(dirPath, 0);
      let name;
      while ((name = dir.read_name()) !== null) {
        const match = /^config_(0|[1-9][0-9]*)\.toml$/.exec(name);
        if (match) configs.set(Number(match[1]), this._readConfig(Number(match[1])));
      }
      dir.close();
    } catch (e) {
      console.log(`${LOG_TAG} config directory read failed: ${e}`);
    }
    return new Map([...configs.entries()].sort((a, b) => a[0] - b[0]));
  }

  /** tildaz hotkey 문자열("ctrl+shift+t" / "f1" / "super+grave") → GTK accelerator. */

  _toAccel(s) {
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
    // **정확히 두 자리** hex 만 keycode 로 인정하고, Mutter 는 그 값을 변환 없이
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
    // a-z / 0-9 는 그대로 (GTK accelerator 는 소문자 letter 수용).
    return mods + key;
  }

  /** app_id와 title이 모두 같은 번호인 worker 창 찾기. */
  _find(index) {
    const wins = global.display.list_all_windows();
    for (const w of wins) {
      if (workerIndex(w) === index) return w;
    }
    return null;
  }

  _toggle(index) {
    const win = this._find(index);

    if (!win) {
      // 일관모델: hotkey = toggle 전용. tildaz 가 안 떠 있으면 무동작
      // (KDE/sway/Win/mac 모두 동일 — hotkey 는 실행 중인 창을 show/hide 만).
      // 실행은 autostart(enable 시 launch) 또는 메뉴/터미널이 담당한다.
      return;
    }

    // 떠 있고 위에 있음 → 숨김. 다른 창 뒤로 물러났으면 (#929) 앞으로 가져온다. minimize 의 mutter 기본 애니메이션은 skip
    // (drop-down 은 즉시 사라지는 게 자연스러움; slide 는 Phase 2).
    if (!win.minimized) {
      // #801 — 다이얼로그가 떠 있으면 숨기지 않고 다이얼로그를 앞으로. 숨기면 아래
      // _defocusAfterHide 가 다이얼로그를 활성화하고, mutter 는 창을 활성화할 때 조상을 모두
      // 되살려서 (meta_window_activate_full → unminimize_window_and_all_transient_parents)
      // 터미널이 바로 다시 나타났다 — hotkey 가 안 먹는 것처럼 보였다.
      const dialog = this._openDialogOf(win);
      if (dialog) {
        console.log(`${LOG_TAG} hide skipped — a dialog is open; brought it to the front`);
        Main.activateWindow(dialog);
        return;
      }
      // #929 — 물러난 창은 다른 창에 가려져 있을 수 있다. 숨기면 사용자가 부른 창이 안 보인다.
      if (!win.is_above()) {
        console.log(`${LOG_TAG} brought ${index} back to the front`);
        win.make_above();
        Main.activateWindow(win);
        return;
      }
      this._skipEffect(win);
      win.minimize();
      this._defocusAfterHide(win);
      return;
    }

    // 보이기 — #859 마우스 모니터에 놓는다 (SPEC `표시 모니터`). 숨은 채로 먼저 옮기고 나서
    // 되살려 옮기는 모습이 안 보이게 한다. 위치가 같으면 `_place` 가 창을 건드리지 않아
    // (#373) 예전의 "show 마다 재배치하면 희번덕인다" 는 걱정이 없다 — 그래서 1 회 가드
    // (`_ensurePlacedOnce`) 를 없앴다. 그 가드가 다른 모니터로 옮기는 것까지 막고 있었다.
    // hidden preload(_launch hidden=true)는 opacity 0 으로 숨겨둔 상태라 여기서
    // 처음 보일 때 255 로 복원한다 — 복원 누락 시 unminimize 해도 안 보인다.
    this._skipEffect(win);
    this._place(win, this._configs.get(index), false);
    const actor = win.get_compositor_private();
    if (actor) actor.opacity = 255;
    if (win.minimized) win.unminimize();
    Main.activateWindow(win);
    // #801 — 숨은 채 다이얼로그가 떠 있었으면 터미널을 그 뒤에 두고 다이얼로그를 앞으로.
    // 위 activateWindow 가 터미널에 포커스를 줘서 그대로 두면 다이얼로그가 뒤로 밀린다.
    const dialog = this._openDialogOf(win);
    if (dialog) Main.activateWindow(dialog);
  }

  // #929 — z-order 양보 (SPEC §3). 다른 창이 포커스를 받으면 터미널의 위 고정을 풀어 그 창이
  // 위로 오게 하고, 터미널이 다시 포커스를 받으면 고정한다. Windows `WM_ACTIVATEAPP` · macOS
  // `applicationDidResignActive` 와 같은 동작이다. hotkey 는 고정 여부 (`is_above`) 로 숨길지
  // 앞으로 가져올지 가른다 (`_toggle`).
  //
  // `unmake_above` 는 고정을 풀면서 창을 맨 위로 올린다 (mutter `meta_window_unmake_above` →
  // `meta_window_raise`). 그래서 푼 뒤에 포커스 창을 다시 올린다. 클릭 포커스가 아닌 설정
  // (sloppy · mouse) 에서는 포인터가 스치기만 해도 순서가 바뀌므로 양보하지 않는다.
  _yieldToFocusWindow() {
    const focus = global.display.focus_window;
    // 셸 자신 (overview · Alt-Tab) 이 포커스를 가지면 null 이다. 바탕화면 · 패널은 가릴 창이 아니다.
    if (!focus || isDialog(focus)) return;
    const type = focus.get_window_type();
    if (type === Meta.WindowType.DESKTOP || type === Meta.WindowType.DOCK) return;
    if (this._managed.has(focus) && !focus.is_above()) focus.make_above();
    if (Meta.prefs_get_focus_mode() !== GDesktopEnums.FocusMode.CLICK) return;
    let yielded = false;
    for (const win of this._managed) {
      if (win === focus || win.minimized || !win.is_above()) continue;
      if (this._openDialogOf(win)) continue; // 다이얼로그가 위에 있는 동안은 부모도 그 자리에 둔다
      if (this._configs?.get(workerIndex(win))?.alwaysOnTop) continue; // config 가 늘 위를 골랐다
      win.unmake_above();
      yielded = true;
    }
    if (yielded) focus.raise();
  }

  _skipEffect(win) {
    const actor = win.get_compositor_private();
    if (actor) Main.wm.skipNextEffect(actor);
  }

  // 숨김 시 keyboard focus 를 다른 창으로 넘긴다 (#247). mutter 는 sticky+above 인
  // tildaz 를 minimize 해도 focus 를 자동 이양하지 않아, 숨김 중에도 client 가
  // wl_keyboard focus 를 유지한다 — Alt+Enter 토글이 먹고, 숨긴 직후 타이핑이
  // 안 보이는 터미널로 새어든다(최대 ~2.3s, mutter 가 suspended 보낼 때까지).
  // MRU tab list 의 다음 일반 창으로 focus 를 넘겨 "숨김=비focus" 로 만든다 — 그러면
  // tildaz 가 키를 못 받아 자연히 no-op (Win/macOS 의 hidden=unfocused 모델 동등).
  _defocusAfterHide(win) {
    try {
      const ws = global.workspace_manager.get_active_workspace();
      const now = global.get_current_time();
      for (const w of global.display.get_tab_list(Meta.TabList.NORMAL, ws)) {
        if (w !== win && !w.minimized) {
          Main.activateWindow(w, now);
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

  // hidden preload 시 로그인 startup overview 를 닫는다. 지금 한 번 닫고, 아직
  // startup 중이면 startup 애니메이션이 overview 를 다시 SHOWN 으로 만들 수 있어
  // startup-complete 직후 한 번 더 닫는다(이미 끝났으면 신호가 안 와 no-op).
  _dismissOverview() {
    try {
      Main.overview.hide();
    } catch (_e) {}
    if (this._startupHookId) return;
    const lm = Main.layoutManager;
    this._startupHookId = lm.connect("startup-complete", () => {
      lm.disconnect(this._startupHookId);
      this._startupHookId = 0;
      try {
        Main.overview.hide();
      } catch (_e) {}
    });
  }

  // Mutter는 minimize된 parent의 transient dialog를 MetaWindow로 생성하지만 map하지
  // 않는다. map handler만으로는 parent 복원에 진입할 수 없으므로 window-created에서
  // app_id가 설정될 때까지 기다린 뒤, 같은 Wayland request 묶음의 set_parent가 반영된
  // idle 시점에 parent를 먼저 복원한다. 일반 worker는 기존 map 경로가 담당한다.
  _armDialogCreationHandler() {
    if (this._windowCreatedId) global.display.disconnect(this._windowCreatedId);
    this._windowCreatedId = global.display.connect("window-created", (_display, win) => {
      this._watchDialogBeforeMap(win);
    });
  }

  _watchDialogBeforeMap(win) {
    let watcherId = 0;
    const stopWatching = () => {
      if (!watcherId) return;
      try {
        win.disconnect(watcherId);
      } catch (_e) {}
      this._dialogClassWatchers.delete(win);
      watcherId = 0;
    };
    const inspect = () => {
      const c = win.get_wm_class?.();
      if (!c) return;
      stopWatching();
      if (c.toLowerCase() !== DIALOG_APP_ID) return;

      let idleId = 0;
      idleId = GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
        this._dialogIdleIds?.delete(idleId);
        const term = win.get_transient_for?.() || null;
        if (term) this._restoreDialogParent(term);
        return GLib.SOURCE_REMOVE;
      });
      this._dialogIdleIds.add(idleId);
    };

    watcherId = win.connect("notify::wm-class", inspect);
    this._dialogClassWatchers.set(win, watcherId);
    inspect();
  }

  // tildaz 의 map 시그널을 잡아 우측 드롭다운으로 배치하는 핸들러를 건다. enable()
  // 에서 auto_start 와 무관하게 항상 호출 — 앱 그리드/터미널로 *수동* 실행해도
  // extension 이 그 창을 잡아 드롭다운으로 만든다. 숨김은 #900 부터 로그인 자동 실행으로
  // 뜬 창에만 건다 — config(auto_start_hidden) + 앱의 자동 실행 표시 (핸들러 안에서 읽음).
  // window-created 는 Wayland 에서 app_id(wm_class) 미설정 시점이라 worker를 놓친다
  // (실측). map 은 app_id 확정 후라 wm_class 로 안정 식별 가능 — 여기서 잡는다.
  // 핸들러는 close→relaunch 도 잡도록 계속 살려두고, disable() 에서만 해제한다.
  _armMapHandler() {
    const wm = global.window_manager;
    if (this._mapWaitId) wm.disconnect(this._mapWaitId);
    this._mapWaitId = wm.connect("map", (_wm, actor) => {
      const win = actor.meta_window;
      const c = win.get_wm_class();
      if (c === DIALOG_APP_ID || (c && c.toLowerCase() === DIALOG_APP_ID)) {
        this._showParentAndPlaceDialog(win);
        return;
      }
      const index = workerIndex(win);
      if (index === null) return;

      // tildaz 가 뜰 때마다 config 를 다시 읽는다 (config = single source of truth).
      // 사용자가 config_N.toml 의 auto_start_hidden / 위치(dock/width/...) 를 바꾸고 tildaz 만
      // 재실행해도 extension reload 없이 반영된다. (hotkey 는 enable 의 gschema 바인딩
      // 이라 예외 — 바꾸면 extension reload/relogin 이 필요하다.)
      const cfg = this._readConfig(index);
      this._configs.set(index, cfg);

      // #900 — 숨김은 로그인 자동 실행으로 뜬 창에만 건다. config(auto_start_hidden)가 true
      // 이고 앱이 남긴 자동 실행 표시가 있을 때만 배치 후 minimize (첫 hotkey 로 등장).
      // 앱 그리드 / 터미널 / 메뉴로 사람이 띄운 창은 늘 우측 드롭다운으로 바로 표시한다.
      // 표시는 여기서 지운다 (`consumeAutostartMarker`) — 조건과 상관없이 늘 읽어 지운다.
      // #801 — 다이얼로그 (시작 안내) 가 이미 있으면 숨기지 않는다. 다이얼로그가 이 map 보다
      // 먼저 생기면 부모 되살리기 (_watchDialogBeforeMap) 가 먼저 끝나고, 그 뒤의 minimize 가
      // 다이얼로그까지 숨겨 아무것도 안 보였다 (headless GNOME 51.1 · 2 회 중 2 회).
      const startHidden = consumeAutostartMarker(index) && cfg.autoStartHidden;
      const hidden = startHidden && !this._dialogChildOf(win);
      if (startHidden && !hidden)
        console.log(`${LOG_TAG} auto_start_hidden ignored — a dialog needs the window behind it`);

      // map 직후엔 mutter 의 map 애니메이션(opacity 0→255 ease)이 진행 중이다.
      // kill-window-effects 로 그 애니메이션을 *먼저* 끝낸 뒤(끝나면 opacity 가
      // 255/중간값으로 남는다) opacity 0 을 박아야 placement(기본 위치→우측) 이동이
      // 안 보인다. 순서를 반대로(0 먼저 → kill) 하면 kill 이 0 을 덮어써 왼쪽→우측
      // 이동이 그대로 보인다(실측 버그).
      wm.emit("kill-window-effects", actor);
      actor.opacity = 0;
      this._place(win, cfg, false);

      if (hidden) {
        // preload: 절대 보이지 않게. opacity 0(invisible) 인 채로 배치까지 끝낸 뒤
        // minimize 만 한다. opacity 255 복원은 첫 hotkey show(_toggle)에서 한다.
        // (여기서 255 로 올렸다가 minimize 하면 우측에 한 프레임 번쩍인다 — 기존 버그.)
        this._skipEffect(win);
        win.minimize();
        // GNOME 은 로그인 시 overview 에서 startup 한다(layout.js
        // _startupAnimationSession → overview.runStartupAnimation). 보통 첫 창이
        // map 되며 activate 경로로 overview 가 닫히는데, hidden preload 는 minimize
        // 라 그 트리거가 없어 overview 에 남는다(실측). 명시적으로 닫는다.
        this._dismissOverview();
        return;
      }

      // 표시(수동 실행, 또는 자동 실행 + auto_start_hidden=false): placement 가 정착
      // (repaint)해 보일 준비가 되면 opacity 복원 + activate. stage-views-changed 가
      // 먼저 오면 그때, 안 오면 200ms 안전망.
      let shown = false;
      const reveal = () => {
        if (shown) return;
        shown = true;
        actor.opacity = 255;
        Main.activateWindow(win);
      };
      const svId = actor.connect("stage-views-changed", () => {
        actor.disconnect(svId);
        reveal();
      });
      GLib.timeout_add(GLib.PRIORITY_DEFAULT, 200, () => {
        try {
          actor.disconnect(svId);
        } catch (_e) {}
        reveal();
        return GLib.SOURCE_REMOVE;
      });
    });
  }

  // socket 요청을 받은 기존 worker가 만드는 dialog에는 새 launcher의 activation
  // context가 없다. transient parent가 minimize 상태면 Mutter가 child도 사용자에게
  // 보이지 않게 두므로 parent를 먼저 복원·활성화하고 dialog를 그 위에 올린다.
  _showParentAndPlaceDialog(win) {
    const transient =
      typeof win.get_transient_for === "function" ? win.get_transient_for() : null;
    const term = transient || this._managed.values().next().value;

    if (term) {
      this._restoreDialogParent(term);
      // #859 — 모니터가 없으면 옮기지 않는다. 모니터가 돌아와 부모가 제자리로 가면
      // `_followDialogParent` 가 가운데로 다시 놓는다.
      if (!noMonitors()) {
        win.move_to_monitor(term.get_monitor());
        this._centerDialogOn(win, term);
      }
      this._followDialogParent(win, term);
    } else if (noMonitors()) {
      console.log(`${LOG_TAG} no monitor — dialog left where it is`);
    } else {
      const dr = win.get_frame_rect();
      const mi = global.display.get_current_monitor();
      const a = win.get_work_area_for_monitor(mi);
      if (!a) return;
      win.move_to_monitor(mi);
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

  _centerDialogOn(win, term) {
    if (noMonitors()) return; // #859
    const dr = win.get_frame_rect();
    const tr = term.get_frame_rect();
    const x = tr.x + Math.round((tr.width - dr.width) / 2);
    const y = tr.y + Math.round((tr.height - dr.height) / 2);
    if (dr.x !== x || dr.y !== y) win.move_frame(true, x, y);
  }

  // #782 — dialog 가 떠 있는 동안 부모를 따라간다. 부모 (worker) 가 map 직후 `_place` 의
  // `move_resize_frame` 으로 제자리에 가는 중이면, mutter 는 크기가 바뀌는 이동을 앱이 새
  // 크기로 commit 할 때까지 미룬다 (meta-window-wayland.c `can_move_now = FALSE`). 그 사이에
  // dialog 가 map 되면 위 계산이 옛 rect 를 써서 화면 밖에 놓였다 (Cinnamon 실기). 부모의
  // 위치 · 크기가 실제로 바뀔 때마다 다시 가운데로 놓는다 — 해상도 변경으로 부모가 옮겨
  // 갈 때도 같다 (mutter 의 attach-modal-dialogs 가 modal dialog 를 부모에 붙여 두는 것과 같은 관례).
  _followDialogParent(win, term) {
    if (this._dialogFollowers.has(win)) return;
    const recenter = () => {
      try {
        this._centerDialogOn(win, term);
      } catch (e) {
        console.log(`${LOG_TAG} dialog recenter failed: ${e}`);
      }
    };
    const stop = () => this._stopFollowingDialogParent(win);
    this._dialogFollowers.set(win, {
      term,
      termIds: [
        term.connect("position-changed", recenter),
        term.connect("size-changed", recenter),
        term.connect("unmanaged", stop),
      ],
      dialogId: win.connect("unmanaged", stop),
    });
  }

  /** #801 — `term` 을 부모로 둔 tildaz dialog. 아직 map 되지 않은 것도 창 목록에는 있다. */
  _dialogChildOf(term) {
    for (const actor of global.get_window_actors()) {
      const w = actor.meta_window;
      const c = w?.get_wm_class();
      if (c && c.toLowerCase() === DIALOG_APP_ID && w.get_transient_for?.() === term) return w;
    }
    return null;
  }

  /** #801 — 부모가 `term` 인, 떠 있는 dialog. `_followDialogParent` 가 dialog 가 사는 동안 기록한다. */
  _openDialogOf(term) {
    for (const [dialog, f] of this._dialogFollowers || []) {
      if (f.term === term) return dialog;
    }
    return null;
  }

  _stopFollowingDialogParent(win) {
    const f = this._dialogFollowers?.get(win);
    if (!f) return;
    this._dialogFollowers.delete(win);
    for (const id of f.termIds) {
      try {
        f.term.disconnect(id);
      } catch (_e) {}
    }
    try {
      win.disconnect(f.dialogId);
    } catch (_e) {}
  }

  _restoreDialogParent(term) {
    this._skipEffect(term);
    const actor = term.get_compositor_private();
    if (actor) actor.opacity = 255;
    if (term.minimized) term.unminimize();
    Main.activateWindow(term);
  }

  // tildaz 를 실행. 이미 떠 있으면 no-op. 배치/숨김은 map 핸들러(_armMapHandler,
  // enable 에서 이미 걸림)가 config(auto_start_hidden) + 앱의 자동 실행 표시로 처리한다. auto_start
  // preload 전용 경로다(수동 실행은 .desktop activate 가 직접 같은 핸들러를 탄다).
  _launchAutostart() {
    const exe = this._launcherExecutable();
    if (!exe) {
      Main.notify("TildaZ", `${DESKTOP_ID} not found — start TildaZ once from a terminal`);
      return;
    }
    try {
      Gio.Subprocess.new([exe, "--autostart"], Gio.SubprocessFlags.NONE);
    } catch (e) {
      console.log(`${LOG_TAG} autostart launch failed: ${e}`);
    }
  }

  // 띄울 실행 파일. 메뉴 항목 (`<APP>.desktop`) 은 패키지와 install.sh 가 까는데, AppImage 에는
  // 없다 — AppImage 의 메뉴 항목은 통합 도구 (appimaged · AppImageLauncher) 가 경로 해시를 붙인
  // 이름으로 만들어서 이 이름으로는 찾을 수 없다. 그때는 앱이 실행될 때마다 스스로 쓰는 instance
  // 0 항목 (NoDisplay) 의 실행 파일을 쓴다. AppImage 면 그 값이 AppImage 파일 경로다 (#706).
  // (#707)
  _launcherExecutable() {
    const launcher = this._appSystem.lookup_app(DESKTOP_ID)?.get_app_info()?.get_executable();
    if (launcher) return launcher;
    // instance 항목의 Exec 는 공백 있는 경로를 지키려고 경로를 큰따옴표로 감싼다
    // (`instance_identity.ensureDesktopEntry`). `get_executable()` 은 Exec 를 첫 공백에서
    // 자르기만 하고 따옴표를 벗기지 않아서 (GLib 2.90 `binary_from_exec`) 따옴표가 붙은
    // 이름을 돌려준다 — 2026-10-09 GNOME 51 실기에서 그 이름으로 띄우다 실패했다. GLib 이
    // 앱을 띄울 때처럼 명령줄을 `shell_parse_argv` 로 나눠 첫 단어를 쓴다.
    const cmdline = Gio.DesktopAppInfo.new(`${APP}.instance0.desktop`)?.get_commandline();
    if (!cmdline) return null;
    try {
      const [, argv] = GLib.shell_parse_argv(cmdline);
      return argv[0] ?? null;
    } catch (e) {
      console.log(`${LOG_TAG} could not read the instance entry's command: ${e}`);
      return null;
    }
  }

  /** config 의 dock_position/width/height/offset 으로 `targetMonitor` 의 workArea 기준 배치.
   *  모니터가 없으면 아무것도 안 한다 (#859). 다음 단축키나 모니터가 돌아올 때의 재배치가 놓는다. */
  _place(win, c, keep) {
    // 관리 목록에는 먼저 넣는다 — 모니터가 돌아올 때 `_replaceAllForMonitorChange` 가 이 창을 놓는다.
    this._manage(win);
    this._skipTaskbar(win); // 위치와 무관해서 모니터가 없어도 한다 (숨겨 둔 창이 목록에 안 보이게)
    if (noMonitors()) {
      console.log(`${LOG_TAG} no monitor — placement skipped until one returns`);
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
    // #373 — 목표 rect 가 지금과 같으면 창을 건드리지 않는다. monitors-changed 나 단축키가
    // 예상보다 자주 오더라도 *위치 · 크기가 실제로 달라질 때만* move_resize_frame 이 나가므로
    // show 마다 재배치해도 희번덕이지 않는다. (Windows 는
    // WM_DISPLAYCHANGE 의 lParam 해상도를 캐시해 spurious broadcast 를 거르고 —
    // window.zig 의 last_display_w/h — Linux layer-shell 은 wl_output.mode 를 이전 값과
    // 비교한다. 같은 규칙을 여기에도 둔다.)
    const cur = win.get_frame_rect();
    if (!cur || cur.x !== x || cur.y !== y || cur.width !== w || cur.height !== h) {
      win.move_resize_frame(false, x, y, w, h);
      // 드문 일이라 남긴다 — 어느 모니터에 놓았는지가 진단 근거다 (#859 · tool/zero-monitor-check).
      console.log(`${LOG_TAG} placed ${workerIndex(win)} on monitor ${mi}: ${x},${y} ${w}x${h}`);
    }
    // #929 — 모니터 변경 (`keep`) 때는 물러나 있던 창을 위로 올리지 않는다.
    if (!keep) win.make_above();
    win.stick();
  }

  // #859 — 관리 목록에 넣고, 창이 닫히면 뺀다. 빼지 않으면 닫힌 창이 목록에 남아 재배치와
  // 다이얼로그의 부모 고르기 (`_showParentAndPlaceDialog`) 가 그 창을 집는다.
  _manage(win) {
    if (this._unmanagedIds.has(win)) return;
    this._managed.add(win);
    this._unmanagedIds.set(
      win,
      win.connect("unmanaged", () => {
        this._managed?.delete(win);
        this._taskbarPatched?.delete(win);
        this._unmanagedIds?.delete(win);
      })
    );
  }

  // #373 — 해상도 / 모니터 구성이 바뀌면 관리 중인 창을 모두 다시 배치한다. 모니터는
  // 창이 있던 그대로다 (SPEC `표시 모니터` — relayout 은 현재 모니터 유지, #859).
  // minimized(auto_start_hidden / F1 로 숨긴) 창도 재배치한다: mutter 가 minimize
  // 중에도 frame geometry 를 보존하므로 지금 맞춰 두면 다음 show 가 옳은 크기로 뜬다.
  _replaceAllForMonitorChange() {
    for (const win of this._managed || []) {
      try {
        const index = workerIndex(win);
        if (index === null) continue;
        const cfg = this._configs?.get(index);
        if (!cfg) continue;
        this._place(win, cfg, true);
      } catch (e) {
        console.log(`${LOG_TAG} monitors-changed replace failed: ${e}`);
      }
    }
  }

  // overview(Activities)/Alt-Tab window switcher 에서 창을 숨긴다. mutter 가
  // skip_taskbar 창을 두 목록에서 제외하므로, getter 를 true 로 override 한다
  // (creation 시점에 GObject property 라 set 은 못 하고 instance getter 만 덮어씀).
  // reference: quake-terminal quake-mode.js _configureSkipTaskbarProperty.
  // auto_start_hidden=true 의 로그인 백그라운드 대기(minimize)에서 단독 창이라도
  // overview thumbnail 로 안 보이게 하는 게 목적 — KDE 의 숨김과 동일한 결과.
  _skipTaskbar(win) {
    if (this._taskbarPatched.has(win)) return;
    Object.defineProperty(win, "skip_taskbar", {
      get() {
        return true;
      },
      configurable: true,
    });
    this._taskbarPatched.add(win);
  }
}
