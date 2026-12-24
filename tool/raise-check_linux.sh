#!/usr/bin/env bash
# #929 — GNOME · Cinnamon 확장의 z-order 양보와 hotkey (물러난 창은 앞으로, 위에 있는 창은 숨김) 를 잰다.
#
#   tool/raise-check_linux.sh gnome              # nested `gnome-shell --headless`
#   tool/raise-check_linux.sh cinnamon           # headless sway 안의 `cinnamon --nested`
#   … --bin /path/to/tildaz                      # 다른 판 (고치기 전 판 대조)
#
# 화면에 아무것도 안 뜨고 사용자 세션을 건드리지 않는다. config · dconf · 세션 버스 · runtime 폴더가
# 모두 임시 폴더다. 다른 창은 foot 이다. 창 상태는 셸에 직접 묻는다 (GNOME 은 `--unsafe-mode` 의
# `org.gnome.Shell.Eval`, Cinnamon 은 늘 열려 있는 `org.Cinnamon.Eval`).
#
# hotkey 는 GNOME 에서 가상 키보드로 누른다. nested muffin 에는 가상 키가 안 먹어서 (AGENTS.md 의 #859 절)
# Cinnamon 은 등록된 바인딩의 콜백을 부른다 — 키가 잡히는지는 이 도구로 못 본다.
#
# 필요한 것: foot · gdbus · python3, GNOME 은 gnome-shell, Cinnamon 은 cinnamon + sway.
set -u
SELF=$(readlink -f "$0"); ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
DE=${1:-}; case "$DE" in gnome | cinnamon) shift ;; *) sed -n 2,7p "$0"; exit 2 ;; esac

if [ "${1:-}" = --inner ]; then
  W=$2 BIN=$3 RESULT=0
  if [ $DE = gnome ]; then
    DEST=org.gnome.Shell OBJ=/org/gnome/Shell SOCK=wayland-raise
    gsettings set org.gnome.shell enabled-extensions "['tildaz-dev@tildaz.dev']"
    gsettings set org.gnome.shell welcome-dialog-last-shown-version 999999
    gnome-shell --headless --unsafe-mode --wayland --no-x11 --virtual-monitor 1600x900 --wayland-display=$SOCK > "$W/shell.log" 2>&1 &
    SHELL_PID=$!
  else
    DEST=org.Cinnamon OBJ=/org/Cinnamon SOCK=
    gsettings set org.cinnamon enabled-extensions "['tildaz-dev@tildaz.dev']"
    ls "$XDG_RUNTIME_DIR" > "$W/before"
    DISPLAY=$OUTER cinnamon --nested --wayland > "$W/shell.log" 2>&1 &
    SHELL_PID=$!
  fi
  # 결과 JSON 만 꺼낸다. Eval 은 `(true, '<JSON 문자열>')` 을 준다.
  ev() { gdbus call --session --dest $DEST --object-path $OBJ --method $DEST.Eval "$1" 2>&1; }
  for _ in $(seq 80); do ev '1+1' | grep -q "true, '2'" && break; sleep 0.25; done
  if [ -z "$SOCK" ]; then
    SOCK=$(ls "$XDG_RUNTIME_DIR" | grep -vxFf "$W/before" | grep -E '^wayland-[0-9]+$' | head -1)
  fi
  [ -n "$SOCK" ] || { echo "FAIL 셸이 안 떴다"; tail -5 "$W/shell.log"; exit 1; }
  export WAYLAND_DISPLAY=$SOCK
  WINS='global.get_window_actors().map(a=>a.meta_window)'
  TZ="$WINS.find(w=>/^TildaZ-dev-9\$/.test(w.get_title()||''))"
  FT="$WINS.find(w=>w.get_wm_class()==='foot')"
  # 상태 한 줄: hidden|above|below + focus|- + 맨 위 창 (tz · foot · other)
  state() {
    ev "(()=>{const t=$TZ,f=$FT;if(!t)return 'none';const top=global.display.sort_windows_by_stacking($WINS.filter(w=>!w.minimized&&(w===t||w===f))).pop();
      return (t.minimized?'hidden':t.is_above()?'above':'below')+' '+(global.display.focus_window===t?'focus':'-')+' '+(top===t?'tz':top===f?'foot':'other')})()" |
      sed -E "s/^\(true, '\"?//; s/\"?'\)\$//"
  }
  expect() { # expect <이름> <기대 상태> — 3 초까지 기다린다
    local s i; for i in $(seq 15); do s=$(state); [ "$s" = "$2" ] && break; sleep 0.2; done
    if [ "$s" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; fi
  }
  hotkey() {
    if [ $DE = gnome ]; then
      ev "(()=>{const C=imports.gi.Clutter;globalThis._tzkb??=global.stage.context.get_backend().get_default_seat().create_virtual_device(C.InputDeviceType.KEYBOARD_DEVICE);
        const t=global.get_current_time()*1000;_tzkb.notify_keyval(t,C.KEY_F1,C.KeyState.PRESSED);_tzkb.notify_keyval(t+20000,C.KEY_F1,C.KeyState.RELEASED);return 1})()" > "$W/key.out"
    else
      ev "(()=>{for(const [,b] of Main.keybindingManager.bindings)if(b.name==='tildaz-dev-toggle-9'){b.callback(global.display,null,null);return 1}return 0})()" > "$W/key.out"
    fi
    grep -q "true, '1'" "$W/key.out" || { echo "FAIL hotkey 를 못 눌렀다: $(cat "$W/key.out")"; RESULT=1; }
    sleep 0.6
  }
  foot_focus() { ev "($FT).activate(global.get_current_time()),1" > /dev/null; sleep 0.4; }
  focus_mode() {
    if [ $DE = gnome ]; then gsettings set org.gnome.desktop.wm.preferences focus-mode "$1"
    else gsettings set org.cinnamon.desktop.wm.preferences focus-mode "$1"; fi; sleep 0.5
  }

  "$BIN" --instance 9 > "$W/app.out" 2>&1 & APP=$!
  for _ in $(seq 50); do [ "$(state)" != none ] && break; sleep 0.2; done; sleep 1
  foot -o colors-dark.background=ffffff sleep 300 > "$W/foot.out" 2>&1 & FOOT=$!
  for _ in $(seq 30); do ev "!!($FT)" | grep -q "'true'" && break; sleep 0.2; done; sleep 0.5

  foot_focus;  expect "R1 다른 창이 포커스를 받으면 그 창이 위" "below - foot"
  hotkey;      expect "R2 물러난 창에서 hotkey → 앞으로" "above focus tz"
  hotkey;      expect "R3 위에 있는 창에서 hotkey → 숨김" "hidden - foot"
  hotkey;      expect "R4 숨은 창에서 hotkey → 보임" "above focus tz"
  foot_focus
  ev "Main.layoutManager.emit('monitors-changed'),1" > /dev/null; sleep 0.5
  expect "R5 물러난 채 모니터가 바뀌어도 물러나 있다" "below - foot"
  ev "($TZ).activate(global.get_current_time()),1" > /dev/null
  expect "R6 창을 직접 활성화하면 다시 위" "above focus tz"
  focus_mode sloppy; foot_focus
  expect "R7 sloppy 포커스에서는 양보하지 않는다" "above - tz"
  hotkey; expect "R8 그때 hotkey 는 숨김" "hidden - foot"
  focus_mode click
  kill -0 $SHELL_PID 2>/dev/null && echo "PASS R9 셸이 살아 있다" || { echo "FAIL R9 셸이 죽었다"; RESULT=1; }
  if grep -E "tildaz.*(failed|rror)|JS ERROR.*tildaz" "$W/shell.log"; then echo "FAIL R10 확장 오류 로그"; RESULT=1; else echo "PASS R10 확장 오류 로그 없음"; fi
  kill -TERM $APP $FOOT 2>/dev/null; sleep 0.5; kill -TERM $SHELL_PID 2>/dev/null; sleep 1; kill -KILL $SHELL_PID $APP 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

BIN=$ROOT/zig-out/bin/tildaz
[ "${1:-}" = --bin ] && BIN=$(readlink -f "$2")
[ -x "$BIN" ] || { echo "빌드가 없다: $BIN" >&2; exit 1; }
for t in foot gdbus gsettings dbus-run-session; do command -v $t > /dev/null || { echo "없다: $t" >&2; exit 1; }; done
W=$(mktemp -d "${TMPDIR:-/tmp}/tz-raise.XXXXXX"); R=$(mktemp -d "/run/user/$(id -u)/tzr.XXXX")   # 소켓 경로 길이 때문에 짧게
SWAY=
cleanup() { [ -n "$SWAY" ] && kill -TERM "$SWAY" 2>/dev/null; sleep 0.3; rm -rf "$R"; [ "${KEEP:-0}" = 1 ] && echo "작업 폴더: $W" || rm -rf "$W"; }
trap cleanup EXIT
if [ $DE = gnome ]; then EXT=$W/data/gnome-shell/extensions CUR=GNOME; else EXT=$W/data/cinnamon/extensions CUR=X-Cinnamon; fi
mkdir -p "$EXT/tildaz-dev@tildaz.dev" "$W/config" "$W/state" "$W/home" "$W/cache"
E=(env -i PATH="$PATH" LANG=C.UTF-8 HOME="$W/home" XDG_CONFIG_HOME="$W/config" XDG_DATA_HOME="$W/data" XDG_STATE_HOME="$W/state"
   XDG_CACHE_HOME="$W/cache" XDG_RUNTIME_DIR="$R" XDG_CURRENT_DESKTOP=$CUR GSETTINGS_BACKEND=dconf TILDAZ_VERBOSE=1)
# 그 판의 확장 파일과 config_9 를 만든다 — 셸은 시작할 때만 확장을 읽는다 (zero-monitor-check 와 같다)
"${E[@]}" timeout 10 "$BIN" --instance 9 > /dev/null 2>&1
[ -s "$EXT/tildaz-dev@tildaz.dev/extension.js" ] && [ -s "$W/config/tildaz-dev/config_9.toml" ] || { echo "확장 · config 를 못 만들었다" >&2; exit 1; }
OUTER=
if [ $DE = cinnamon ]; then
  # nested muffin 은 X11 창으로 뜬다 — sway 의 Xwayland 번호를 받아 넘긴다
  printf '%s\n' 'output HEADLESS-1 resolution 1600x900' "exec sh -c 'echo \$DISPLAY > $W/display'" > "$W/sway.conf"
  "${E[@]}" WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 sway -c "$W/sway.conf" > "$W/sway.log" 2>&1 & SWAY=$!
  for _ in $(seq 40); do OUTER=$(cat "$W/display" 2>/dev/null); [ -n "$OUTER" ] && break; sleep 0.2; done
  [ -n "$OUTER" ] || { echo "sway 의 Xwayland 가 안 떴다" >&2; exit 1; }
fi
echo "판: $BIN · $DE"
"${E[@]}" OUTER="$OUTER" timeout 58 dbus-run-session -- bash "$SELF" $DE --inner "$W" "$BIN" 2> "$W/session.err"
