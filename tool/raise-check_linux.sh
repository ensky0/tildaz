#!/usr/bin/env bash
# #929 — KDE Plasma · GNOME · Cinnamon · COSMIC 의 z-order 양보와 hotkey (물러난 창은 앞으로, 위에 있는 창은 숨김) 를 잰다.
# 타일링 (Hyprland · sway · 타일링을 켠 COSMIC) 과 `always_on_top = true` 는 늘 위에 남는지를 잰다.
#
#   tool/raise-check_linux.sh kde                # `kwin_wayland --virtual` — 일반 창 경로 (#932). KWIN_FSP=3 이면 포커스 뺏기 방지 3 단계
#   KDE_LAYER=1 tool/raise-check_linux.sh kde    # plasmashell 이 답하지 않을 때의 layer-shell 경로 (#929)
#   tool/raise-check_linux.sh gnome              # nested `gnome-shell --headless`
#   tool/raise-check_linux.sh cinnamon           # headless sway 안의 `cinnamon --nested`
#   tool/raise-check_linux.sh cosmic             # headless sway 안의 `cosmic-comp`
#   tool/raise-check_linux.sh hyprland           # `kwin_wayland --virtual` 안의 Hyprland — 타일링이라 늘 위인지
#   tool/raise-check_linux.sh sway               # headless sway — 위와 같다
#   ALWAYS_ON_TOP=1 tool/raise-check_linux.sh kde    # `always_on_top = true` — 물러나지 않는지 (네 모드 모두)
#   COSMIC_AUTOTILE=1 tool/raise-check_linux.sh cosmic   # 타일링을 켠 COSMIC — 물러나지 않는지
#   … --bin /path/to/tildaz                      # 다른 판 (고치기 전 판 대조)
#
# 화면에 아무것도 안 뜨고 사용자 세션을 건드리지 않는다. config · dconf · 세션 버스 · runtime 폴더가
# 모두 임시 폴더다. 다른 창은 foot 이다. 창 상태는 셸에 직접 묻는다 (GNOME 은 `--unsafe-mode` 의
# `org.gnome.Shell.Eval`, Cinnamon 은 늘 열려 있는 `org.Cinnamon.Eval`,
# KDE 는 KWin 스크립트). KDE 는 진짜 클릭 · 키를 넣는다 (`kwin-input_linux.py`).
#
# KDE 의 본 창은 일반 창이다 (#932). 앱은 놓을 자리를 plasmashell 에 묻는데 가상 KWin 에는 plasmashell 이
# 없어서, 같은 이름으로 답하는 가짜를 띄운다 (`fake-plasmashell_linux.py` — 아래 44 px 가 패널인 척, KWin 쪽 예약은 `fake-panel_linux.py`).
# `KDE_LAYER=1` 이면 띄우지 않는다. 그러면 앱이 layer-shell 로 물러서고, 창이 층을 오간다 (#929).
#
# COSMIC 은 창 상태를 물을 길이 없다. 앞뒤는 캡처의 픽셀로 (다른 창은 흰색, 터미널은 빨강), 포커스는 앱
# 로그의 `wl_keyboard enter` · `leave` 로 본다. 진짜 클릭 · 키를 바깥 sway 에 넣는다. hotkey 는 COSMIC 의
# 단축키가 실행하는 명령 (`tildaz --toggle 9`) 을 직접 부른다 — nested 에서는 단축키가 발화하지 않는다.
#
# hotkey 는 GNOME 에서 가상 키보드로 누른다. nested muffin 에는 가상 키가 안 먹어서 (AGENTS.md 의 #859 절)
# Cinnamon 은 등록된 바인딩의 콜백을 부른다 — 키가 잡히는지는 이 도구로 못 본다.
#
# 필요한 것: foot · gdbus · python3, KDE 는 kwin_wayland · kscreen-doctor, GNOME 은 gnome-shell, Cinnamon 은 cinnamon + sway,
# COSMIC 은 cosmic-comp + sway · grim · magick.
set -u
SELF=$(readlink -f "$0"); ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
DE=${1:-}; case "$DE" in kde | gnome | cinnamon | cosmic | hyprland | sway) shift ;; *) sed -n 2,15p "$0"; exit 2 ;; esac

# ---- KDE Plasma: 가상 KWin. 확장이 없다. 본 창은 일반 창이고 (#932), layer-shell 로 물러서면 앱이 층을 바꾼다 (#929).
# 순서는 KWin 스크립트로 묻는다. ----
if [ $DE = kde ] && [ "${1:-}" = --inner ]; then
  W=$2 BIN=$3 RESULT=0
  export WAYLAND_DISPLAY=wl-raise
  # 시험용 D-Bus 는 이 주소를 모르는 채로 서비스를 띄운다. 알리지 않으면 포털 · ksecretd 가 화면을 못 찾고 abort 한다.
  dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP
  KWIN_WAYLAND_NO_PERMISSION_CHECKS=1 QT_FORCE_STDERR_LOGGING=1 QT_LOGGING_RULES='js.debug=true' \
    kwin_wayland --virtual --width 1600 --height 900 --no-lockscreen --no-kactivities --socket $WAYLAND_DISPLAY > "$W/shell.log" 2>&1 & SHELL_PID=$!
  kw() { gdbus call --session --dest org.kde.KWin --object-path "$1" --method "$2" "${@:3}" 2>&1; }
  for _ in $(seq 60); do kw /Scripting org.kde.kwin.Scripting.isScriptLoaded x | grep -q false && break; sleep 0.2; done
  js() { # js <코드> — 코드가 print 한 "R<번호> …" 를 돌려준다
    N=$RANDOM$RANDOM; echo "$1" | sed "s/@@/R$N/" > "$W/s$N.js"; local id i
    id=$(kw /Scripting org.kde.kwin.Scripting.loadScript "$W/s$N.js" "s$N" | grep -oE '[0-9]+' | head -1)
    kw "/Scripting/Script$id" org.kde.kwin.Script.run > /dev/null
    for i in $(seq 20); do grep -q "R$N " "$W/shell.log" && break; sleep 0.05; done
    sed -n "s/.*R$N //p" "$W/shell.log" | tail -1
  }
  WINS="const all=workspace.stackingOrder.filter(w=>!w.deleted&&!w.hidden); const tzs=all.filter(w=>w.layer!=6&&w.resourceClass.startsWith('tildaz')); const f=all.find(w=>w.resourceClass=='foot');"
  WINS="$WINS const t=tzs.reduce((a,w)=>!a||w.height>a.height?w:a,undefined); const d=tzs.find(w=>w!==t&&w.height<t.height);"
  state() { # above|below|hidden + focus|- (다이얼로그가 있으면 +dialog)
    js "$WINS const a=workspace.activeWindow; print('@@ '+(!t?'hidden':!f||all.indexOf(t)>all.indexOf(f)?'above':'below')+' '+(t&&a==t?'focus':'-')+(d?' +dialog':''))"
  }
  expect() {
    local s i; for i in $(seq 8); do s=$(state); [ "$s" = "$2" ] && break; sleep 0.15; done
    if [ "$s" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; fi
  }
  send() { python3 "$ROOT/tool/kwin-input_linux.py" "$@" || { echo "FAIL 입력을 못 넣었다: $*"; RESULT=1; }; sleep 0.3; }
  # 포커스 뺏기 방지가 2 단계 이상이면 KWin 이 새로 뜬 다이얼로그 · 편집기에 포커스를 안 준다 (#929 와 무관)
  DLG="above - +dialog" EDIT="below -"
  [ "$(kreadconfig6 --file kwinrc --group Windows --key FocusStealingPreventionLevel)" -ge 2 ] && DLG="above focus +dialog" EDIT="below focus"
  foot_click() { send click 300 400 , type abc; }   # 글자까지 쳐야 포커스 뺏기 방지가 산다
  hotkey() { send key f1; }
  LOG=$W/state/tildaz-dev/tildaz_9.log

  # #932 — 가짜 plasmashell 이 "패널을 뺀 화면" 을 답하면 앱이 일반 창으로 뜬다. `always_on_top` 은 그래도 layer-shell 이다.
  PLACED='' STRUT='' PANEL=''
  if [ -z "${KDE_LAYER:-}" ]; then
    # KWin 쪽에도 같은 패널을 예약한다 — 앱은 plasmashell 의 답을 KWin 의 배치 영역에 맞춘다
    python3 "$ROOT/tool/fake-panel_linux.py" "$W/panel.ready" 0:bottom:44 > "$W/panel.out" 2>&1 & PANEL=$!
    for _ in $(seq 80); do [ -s "$W/panel.ready" ] && break; sleep 0.1; done
    python3 "$ROOT/tool/fake-plasmashell_linux.py" "$W/strut.log" 0,0,1600,856 > "$W/strut.out" 2>&1 & STRUT=$!
    for _ in $(seq 40); do grep -q ready "$W/strut.log" 2>/dev/null && break; sleep 0.1; done
    [ -n "$ONTOP" ] || PLACED=1
  fi

  "$BIN" --instance 9 > "$W/app.out" 2>&1 & APP=$!
  for _ in $(seq 40); do [ "$(state)" != 'hidden -' ] && break; sleep 0.2; done; sleep 0.5
  foot cat > "$W/foot.out" 2>&1 & FOOT=$!; sleep 1
  place_foot() { js "$WINS f.frameGeometry={x:100,y:100,width:1000,height:600}; print('@@ ok')" > /dev/null; }
  place_foot
  # 어느 경로로 떴는지 — layer-shell 창은 모든 가상 데스크톱에 있고 일반 창은 한 곳에만 있다
  kind() { js "$WINS print('@@ '+(!t?'없음':t.onAllDesktops?'layer-shell':'일반 창'))"; }
  WANT='layer-shell'; [ -z "$PLACED" ] || WANT='일반 창'
  [ "$(kind)" = "$WANT" ] && echo "PASS K0 본 창의 종류 — $WANT" || { echo "FAIL K0 본 창의 종류 — $(kind) (기대 $WANT)"; RESULT=1; }

  if [ -n "$ONTOP" ]; then # 늘 위 — `always_on_top = true` 나 타일링을 켠 COSMIC
  foot_click;  expect "T1 다른 창을 클릭해도 터미널이 위" "above -"
  hotkey;      expect "T2 그때 hotkey 는 숨김" "hidden -"
  hotkey;      expect "T3 다시 hotkey → 보임" "above focus"
  else
  foot_click;  expect "K1 다른 창을 클릭하면 그 창이 위" "below -"
  hotkey;      expect "K2 물러난 창에서 hotkey → 앞으로 + 포커스" "above focus"
  hotkey;      expect "K3 위에 있는 창에서 hotkey → 숨김" "hidden -"
  hotkey;      expect "K4 숨은 창에서 hotkey → 보임" "above focus"
  foot_click;  send click 1400 800; expect "K5 물러난 창의 보이는 곳을 클릭 → 앞으로" "above focus"
  send key ctrl+shift+i; sleep 0.5; expect "K6 다이얼로그가 떠도 물러나지 않는다" "$DLG"
  send key esc;  expect "K7 다이얼로그를 닫으면 터미널이 포커스" "above focus"
  foot_click;  kscreen-doctor output.1.scale.1.25 > "$W/scale.out" 2>&1; sleep 1
  expect "K8 물러난 채 배율이 바뀌어도 물러나 있다" "below -"
  if [ -n "$PLACED" ]; then # 일반 창은 떠 있는 동안 자리를 다시 잡지 않는다 — 다음에 보일 때 새 화면을 따른다 (#932)
  grep -q 'scale preferred=150/120' "$LOG" && echo "PASS K9 앱이 새 배율을 받았다" || { echo "FAIL K9 배율이 안 바뀌었다"; RESULT=1; }
  else
  grep -q 'scale=150/120' "$LOG" && echo "PASS K9 앱이 새 배율로 다시 배치했다" || { echo "FAIL K9 배율이 안 바뀌었다"; RESULT=1; }
  fi
  kscreen-doctor output.1.scale.1 > /dev/null 2>&1; sleep 1; place_foot
  send click 1400 800; expect "K10 그 뒤에도 보이는 곳을 클릭하면 앞으로" "above focus"
  if [ -n "$PLACED" ]; then # 편집기 (둘째 foot) 가 터미널 위에 오고 포커스를 받는다 — 터미널은 제자리에 남는다 (#932)
  send key ctrl+shift+p; sleep 0.9
  ED=$(js "$WINS const feet=all.filter(w=>w.resourceClass=='foot'); const e=feet[feet.length-1]; print('@@ 창 '+feet.length+' · 편집기가 터미널 '+(all.indexOf(t)<all.indexOf(e)?'위':'아래')+' · 포커스 '+(workspace.activeWindow===e?'편집기':workspace.activeWindow===t?'터미널':'다른 창'))")
  [ "$ED" = "창 2 · 편집기가 터미널 위 · 포커스 편집기" ] && echo "PASS K11 설정 파일을 열면 편집기가 터미널 위 + 포커스 (#655) — $ED" || { echo "FAIL K11 설정 파일을 열면 편집기가 터미널 위 + 포커스 (#655) — $ED"; RESULT=1; }
  else
  send key ctrl+shift+p; sleep 0.7; expect "K11 설정 파일을 열면 편집기가 위 (#655)" "$EDIT"
  fi
  hotkey;      expect "K12 그 뒤 hotkey → 앞으로" "above focus"
  kill "$(cat "$W/editor.pid")"; sleep 0.3
  send key alt+return; js "$WINS workspace.activeWindow=f; print('@@ ok')" > /dev/null
  expect "K13 전체화면도 물러난다" "below -"
  hotkey;      expect "K14 전체화면이 다시 앞으로" "above focus"
  send key alt+return
  kwriteconfig6 --file kwinrc --group Windows --key FocusPolicy FocusFollowsMouse; kw /KWin org.kde.KWin.reconfigure > /dev/null; sleep 0.3
  js "$WINS workspace.activeWindow=f; print('@@ ok')" > /dev/null
  if [ -n "$PLACED" ]; then # 떠 있던 일반 창은 그대로 두고, 다음에 보일 때 layer-shell 로 뜬다 (#932)
  expect "K15 마우스를 따라가는 포커스로 바꿔도 떠 있던 창은 그대로 뒤에 있다" "below -"
  hotkey;      expect "K16 그때 hotkey → 앞으로" "above focus"
  [ "$(kind)" = 'layer-shell' ] && echo "PASS K16a 다시 뜬 창의 종류 — layer-shell" || { echo "FAIL K16a 다시 뜬 창의 종류 — $(kind)"; RESULT=1; }
  js "$WINS workspace.activeWindow=f; print('@@ ok')" > /dev/null
  expect "K16b 이제는 물러나지 않는다" "above -"
  hotkey;      expect "K16c 그때 hotkey 는 숨김" "hidden -"
  else
  expect "K15 마우스를 따라가는 포커스에서는 물러나지 않는다" "above -"
  hotkey;      expect "K16 그때 hotkey 는 숨김" "hidden -"
  fi
  kwriteconfig6 --file kwinrc --group Windows --key FocusPolicy ClickToFocus; kw /KWin org.kde.KWin.reconfigure > /dev/null; sleep 0.3
  hotkey;      send click 1400 800; send type 'sleep 2; exit' , key return; foot_click
  expect "K17 셸이 끝나기 전 — 물러나 있다" "below -"
  sleep 2;     expect "K18 물러난 채 셸이 끝나면 튀어나오지 않고 숨는다" "hidden -"
  fi
  kill -0 $APP 2>/dev/null && kill -0 $SHELL_PID 2>/dev/null && echo "PASS K19 앱과 KWin 이 살아 있다" || { echo "FAIL K19 앱이나 KWin 이 끝났다"; RESULT=1; }
  kill -TERM $APP $FOOT $STRUT $PANEL 2>/dev/null; sleep 0.3; kill -TERM $SHELL_PID 2>/dev/null; sleep 0.5; kill -KILL $SHELL_PID $APP 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

# ---- COSMIC: 바깥 sway (wayland-1) 안의 cosmic-comp (wayland-2). 확장이 없고 앱이 층을 바꾼다. ----
if [ $DE = cosmic ] && [ "${1:-}" = --inner ]; then
  W=$2 BIN=$3 RESULT=0; LOG=$W/state/tildaz-dev/tildaz_9.log
  if [ -n "${COSMIC_AUTOTILE:-}" ]; then # 타일링을 켠 COSMIC — 물러나지 않는다. 새 워크스페이스의 기본값을 켜 두면 앱은 그것을 워크스페이스 프로토콜로 안다
    mkdir -p "$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1"; echo true > "$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1/autotile"
  fi
  WAYLAND_DISPLAY=wayland-1 cosmic-comp > "$W/shell.log" 2>&1 & SHELL_PID=$!
  export WAYLAND_DISPLAY=wayland-2
  for _ in $(seq 60); do [ -S "$XDG_RUNTIME_DIR/wayland-2" ] && break; sleep 0.1; done; sleep 0.5
  for d in vptr vkbd; do
    WAYLAND_DISPLAY=wayland-1 PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/tool/${d}_linux.py" --fifo "$XDG_RUNTIME_DIR/$d" > "$W/$d.out" 2>&1 &
  done
  for _ in $(seq 40); do [ -p "$XDG_RUNTIME_DIR/vptr" ] && [ -p "$XDG_RUNTIME_DIR/vkbd" ] && break; sleep 0.1; done; sleep 0.3
  ptr() { echo "$1" > "$XDG_RUNTIME_DIR/vptr"; sleep 0.1; }
  key() { echo "$1" > "$XDG_RUNTIME_DIR/vkbd"; sleep 0.3; }
  click() { ptr "move $(($1 - 9)) $2"; ptr "move $1 $2"; ptr 'click left'; sleep 0.2; }
  # foot 은 화면 가운데 1000x600, 터미널은 오른쪽 절반. 겹친 자리 (1000,600) 와 터미널만 있는 자리 (1500,850) 를 본다.
  px() { magick "$W/shot.png" -format "%[fx:round(255*p{$1,$2}.r)] %[fx:round(255*p{$1,$2}.g)]" info:; }
  state() { # above|below|hidden + focus|-
    WAYLAND_DISPLAY=wayland-1 grim "$W/shot.png"
    local over only foc; over=$(px 1000 600) only=$(px 1500 850)
    foc=$(grep -aoE 'wl_keyboard (enter|leave) surface=[0-9]+ main=(true|false)' "$LOG" | tail -1)
    case "$only" in "160 0") [ "$over" = "160 0" ] && printf above || printf below ;; *) printf hidden ;; esac
    case "$foc" in *enter*main=true) echo ' focus' ;; *) echo ' -' ;; esac
  }
  expect() {
    local s i; for i in $(seq 8); do s=$(state); [ "$s" = "$2" ] && break; sleep 0.1; done
    if [ "$s" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; cp "$W/shot.png" "$W/fail-${1%% *}.png"; fi
  }
  hotkey() { "$BIN" --toggle 9 > /dev/null 2>&1; sleep 0.3; }
  foot_click() { click 400 400; }

  "$BIN" --instance 9 > "$W/app.out" 2>&1 & APP=$!
  for _ in $(seq 40); do case "$(state)" in hidden*) sleep 0.1 ;; *) break ;; esac; done; sleep 0.5
  expect "C0 처음 뜨면 위 + 포커스" "above focus"
  foot -w 1000x600 -o colors-dark.background=ffffff cat > "$W/foot.out" 2>&1 & FOOT=$!; sleep 1

  if [ -n "$ONTOP" ]; then # 늘 위 — `always_on_top = true` 나 타일링을 켠 COSMIC
  expect "T0 다른 창이 새로 떠도 터미널이 위" "above -"
  foot_click;  expect "T1 다른 창을 클릭해도 터미널이 위" "above -"
  hotkey;      expect "T2 그때 hotkey 는 숨김" "hidden -"
  hotkey;      expect "T3 다시 hotkey → 보임" "above focus"
  else
  foot_click;  expect "C1 다른 창을 클릭하면 그 창이 위" "below -"
  hotkey;      expect "C2 물러난 창에서 hotkey → 앞으로 + 포커스" "above focus"
  hotkey;      expect "C3 위에 있는 창에서 hotkey → 숨김" "hidden -"
  hotkey;      expect "C4 숨은 창에서 hotkey → 보임" "above focus"
  foot_click;  click 1500 800; expect "C5 물러난 창의 보이는 곳을 클릭 → 앞으로" "above focus"
  # 실제로 글자가 들어가는지 — 표면을 새로 만든 뒤에도 셸이 그대로여야 한다
  foot_click;  hotkey; key 'type echo ok>c6'; key 'key Return'
  for _ in $(seq 20); do [ -s "$W/home/c6" ] && break; sleep 0.1; done
  [ -s "$W/home/c6" ] && echo "PASS C6 앞으로 온 뒤 글자가 셸에 들어간다" || { echo "FAIL C6 글자가 안 들어갔다"; RESULT=1; }
  key 'key ctrl+shift+i'; sleep 0.5; key 'key Escape'; sleep 0.3
  grep -aq 'dismiss kind=' "$LOG" && echo "PASS C7 다이얼로그가 떴다 닫혔다" || { echo "FAIL C7 다이얼로그가 안 떴다"; RESULT=1; }
  # 다이얼로그를 닫은 뒤의 포커스는 cosmic-comp 이 정한다 — 앞에 있는지만 다시 만들어 놓고 잇는다
  case "$(state)" in 'above focus') ;; *) echo "INFO C7 다이얼로그를 닫은 뒤: $(state)"; click 1500 800 ;; esac
  foot_click;  hotkey; key 'key alt+Return'; key 'type f'; key 'key Return'; foot_click
  expect "C8 (전체화면에서는 클릭이 터미널에 닿는다)" "above focus"
  key 'key alt+Return'; foot_click; expect "C9 전체화면을 풀면 다시 물러난다" "below -"
  # 배율이 바뀌면 표면을 새로 만든다. 그때 앞으로 튀어나오면 안 된다 (KDE 의 K8 · K10 과 같은 칸)
  cosmic-randr mode WINIT-0 1600 900 --scale 1.25 > "$W/scale.out" 2>&1; sleep 1
  grep -aq 'scale=150/120' "$LOG" && [ "$(tail -1 <<< "$(state)" | grep -o 'focus\|-')" = - ] && [ "$(px 1000 600)" = "255 255" ] &&
    echo "PASS C9b 물러난 채 배율이 바뀌어도 물러나 있다" || { echo "FAIL C9b 배율: $(state) · $(px 1000 600)"; RESULT=1; cp "$W/shot.png" "$W/fail-C9b.png"; }
  cosmic-randr mode WINIT-0 1600 900 --scale 1 >> "$W/scale.out" 2>&1; sleep 1
  click 1500 800; key 'type f'; key 'key Return'; expect "C9c 그 뒤에도 보이는 곳을 클릭하면 앞으로" "above focus"
  foot_click
  mkdir -p "$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1"
  echo true > "$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1/focus_follows_cursor"; sleep 0.3
  hotkey;      expect "C10 물러난 뒤에 마우스를 따라가는 포커스로 바꿔도 hotkey 는 앞으로" "above focus"
  hotkey;      expect "C10b 위에 있으면 hotkey 는 숨김" "hidden -"
  hotkey;      foot_click; expect "C11 그때는 물러나지 않는다" "above -"
  echo false > "$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1/focus_follows_cursor"; sleep 0.3
  click 1500 800; key 'type sleep 1; exit'; key 'key Return'; foot_click
  expect "C12 셸이 끝나기 전 — 물러나 있다" "below -"
  sleep 1;     expect "C13 물러난 채 셸이 끝나면 튀어나오지 않고 숨는다" "hidden -"
  hotkey;      expect "C14 그 뒤 hotkey → 앞에 뜬다" "above focus"
  fi
  kill -0 $APP 2>/dev/null && kill -0 $SHELL_PID 2>/dev/null && echo "PASS C15 앱과 cosmic-comp 이 살아 있다" || { echo "FAIL C15 앱이나 cosmic-comp 이 끝났다"; RESULT=1; }
  echo quit > "$XDG_RUNTIME_DIR/vptr"; echo quit > "$XDG_RUNTIME_DIR/vkbd"
  kill -TERM $APP $FOOT 2>/dev/null; sleep 0.3; kill -TERM $SHELL_PID 2>/dev/null; sleep 0.5; kill -KILL $SHELL_PID $APP 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

# ---- Hyprland: 가상 KWin (wl-outer) 안에서 뜬다. 타일링이라 늘 위다 (SPEC §3). ----
if [ $DE = hyprland ] && [ "${1:-}" = --inner ]; then
  W=$2 BIN=$3 RESULT=0; LOG=$W/state/tildaz-dev/tildaz_9.log
  kwin_wayland --virtual --width 1600 --height 900 --no-lockscreen --socket wl-outer > "$W/kwin.log" 2>&1 & OUT_PID=$!
  for _ in $(seq 50); do [ -S "$XDG_RUNTIME_DIR/wl-outer" ] && break; sleep 0.1; done; sleep 0.5
  # 다른 창 (foot) 이 타일로 화면을 채우므로, 둘레를 비워 두어 물러난 터미널의 보이는 곳을 만든다
  cat > "$W/h.lua" <<'LUA'
hl.config({ animations = { enabled = false }, general = { gaps_out = 60 }, misc = { disable_hyprland_logo = true, disable_splash_rendering = true } })
hl.monitor({ output = "", mode = "1280x720", position = "0x0", scale = 1 })
LUA
  WAYLAND_DISPLAY=wl-outer Hyprland -c "$W/h.lua" > "$W/shell.log" 2>&1 & SHELL_PID=$!
  for _ in $(seq 60); do SOCK=$(ls "$XDG_RUNTIME_DIR" | grep -E '^wayland-[0-9]+$' | head -1); [ -n "$SOCK" ] && break; sleep 0.1; done; sleep 1
  [ -n "$SOCK" ] || { echo "FAIL Hyprland 가 안 떴다"; tail -5 "$W/shell.log"; kill $OUT_PID; exit 1; }
  export WAYLAND_DISPLAY=$SOCK HYPRLAND_INSTANCE_SIGNATURE; HYPRLAND_INSTANCE_SIGNATURE=$(ls "$XDG_RUNTIME_DIR/hypr" | head -1)
  for d in vptr vkbd; do
    PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/tool/${d}_linux.py" --fifo "$XDG_RUNTIME_DIR/$d" > "$W/$d.out" 2>&1 &
  done
  for _ in $(seq 40); do [ -p "$XDG_RUNTIME_DIR/vptr" ] && [ -p "$XDG_RUNTIME_DIR/vkbd" ] && break; sleep 0.1; done; sleep 0.3
  ptr() { echo "$1" > "$XDG_RUNTIME_DIR/vptr"; sleep 0.1; }
  key() { echo "$1" > "$XDG_RUNTIME_DIR/vkbd"; sleep 0.3; }
  hover() { ptr "move $(($1 - 9)) $2"; ptr "move $1 $2"; }
  click() { hover "$1" "$2"; ptr 'click left'; sleep 0.2; }
  lua() { hyprctl eval "$1" >> "$W/eval.out" 2>&1; sleep 0.3; }
  px() { magick "$W/shot.png" -format "%[fx:round(255*p{$1,$2}.r)] %[fx:round(255*p{$1,$2}.g)]" info:; }
  # 터미널은 오른쪽 절반. 겹친 자리 (900,600) 와 터미널만 있는 자리 (1245,600)
  state() { # above|below|hidden + focus|-
    grim "$W/shot.png"
    local over only foc; over=$(px 900 600) only=$(px 1245 600)
    foc=$(grep -aoE 'wl_keyboard (enter|leave) surface=[0-9]+ main=(true|false)' "$LOG" | tail -1)
    case "$only" in "160 0") [ "$over" = "160 0" ] && printf above || printf below ;; *) printf hidden ;; esac
    case "$foc" in *enter*main=true) echo ' focus' ;; *) echo ' -' ;; esac
  }
  expect() {
    local s i; for i in $(seq 8); do s=$(state); [ "$s" = "$2" ] && break; sleep 0.1; done
    if [ "$s" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; cp "$W/shot.png" "$W/fail-${1%% *}.png"; fi
  }
  ok() { if [ "$2" = "$3" ]; then echo "PASS $1 — $2"; else echo "FAIL $1 — $2 (기대 $3)"; RESULT=1; fi; }
  hotkey() { key 'key F1'; sleep 0.2; }
  binds() { hyprctl -j binds | grep -c '"description": "tildaz-dev-click"'; }

  # 다른 창은 받은 마우스 바이트를 파일에 적는다 — 클릭이 막히지 않고 닿는지 본다
  printf '#!/bin/sh\nprintf "\\033[?1000h\\033[?1006h"\nstty raw -echo\nexec cat > %s/clicks\n' "$W" > "$W/clicks.sh"; chmod +x "$W/clicks.sh"
  foot -o colors-dark.background=ffffff "$W/clicks.sh" > "$W/foot.out" 2>&1 & FOOT=$!; sleep 0.8
  "$BIN" --instance 9 > "$W/app.out" 2>&1 & APP=$!
  for _ in $(seq 40); do case "$(state)" in hidden*) sleep 0.1 ;; *) break ;; esac; done; sleep 0.5
  hyprctl reload > /dev/null; sleep 1   # worker 가 단축키를 건다 (평소에는 launcher 가 건다)
  foot_click() { click 200 600; }

  hover 900 600; expect "Y1 처음 뜨면 위 + 포커스" "above focus"
  foot_click;  expect "Y2 다른 창을 클릭해도 터미널이 위 (타일링)" "above -"
  ok "Y3 그 클릭이 다른 창에 그대로 닿는다" "$(tr '\033' '\n' < "$W/clicks" | grep -cE '^\[<0;[0-9]+;[0-9]+[Mm]')" 2
  hotkey;      expect "Y4 그때 hotkey 는 숨김" "hidden -"
  hotkey;      expect "Y5 다시 hotkey → 보임" "above focus"
  ok "Y6 클릭 바인딩을 걸지 않는다" "$(hyprctl -j binds | grep -c 'mouse:272')" 0
  kill -0 $APP 2>/dev/null && kill -0 $SHELL_PID 2>/dev/null && echo "PASS Y7 앱과 Hyprland 가 살아 있다" || { echo "FAIL Y7 앱이나 Hyprland 가 끝났다"; RESULT=1; }
  echo quit > "$XDG_RUNTIME_DIR/vptr"; echo quit > "$XDG_RUNTIME_DIR/vkbd"
  kill -TERM $APP $FOOT 2>/dev/null; sleep 0.3; kill -TERM $SHELL_PID 2>/dev/null; sleep 0.5; kill -TERM $OUT_PID 2>/dev/null; sleep 0.4
  kill -KILL $SHELL_PID $APP $OUT_PID 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

# ---- sway: headless sway 에 바로 뜬다. 떠 있는 일반 창 (scratchpad) 이고 타일 창 위에 남는다. ----
if [ $DE = sway ] && [ "${1:-}" = --inner ]; then
  W=$2 BIN=$3 RESULT=0; LOG=$W/state/tildaz-dev/tildaz_9.log
  export WAYLAND_DISPLAY=wayland-1 SWAYSOCK; SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock | head -1)
  for d in vptr vkbd; do
    PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/tool/${d}_linux.py" --fifo "$XDG_RUNTIME_DIR/$d" > "$W/$d.out" 2>&1 &
  done
  for _ in $(seq 40); do [ -p "$XDG_RUNTIME_DIR/vptr" ] && [ -p "$XDG_RUNTIME_DIR/vkbd" ] && break; sleep 0.1; done; sleep 0.3
  ptr() { echo "$1" > "$XDG_RUNTIME_DIR/vptr"; sleep 0.1; }
  click() { ptr "move $(($1 - 9)) $2"; ptr "move $1 $2"; ptr 'click left'; sleep 0.3; }
  px() { magick "$W/shot.png" -format "%[fx:round(255*p{$1,$2}.r)] %[fx:round(255*p{$1,$2}.g)]" info:; }
  # 터미널은 오른쪽 절반, foot 은 타일로 화면 전체. 터미널 자리 (1300,600) 가 빨강이면 위다.
  state() { # above|hidden + focus|-
    grim "$W/shot.png"
    case "$(px 1300 600)" in "160 0") printf above ;; *) printf hidden ;; esac
    if swaymsg -t get_tree | grep -B40 '"app_id": "tildaz' | grep -q '"focused": true'; then echo ' focus'; else echo ' -'; fi
  }
  expect() {
    local s i; for i in $(seq 8); do s=$(state); [ "$s" = "$2" ] && break; sleep 0.15; done
    if [ "$s" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; cp "$W/shot.png" "$W/fail-${1%% *}.png"; fi
  }
  hotkey() { "$BIN" --toggle 9 > /dev/null 2>&1; sleep 0.5; }
  foot -o colors-dark.background=ffffff cat > "$W/foot.out" 2>&1 & FOOT=$!; sleep 0.8
  "$BIN" --instance 9 > "$W/app.out" 2>&1 & APP=$!
  for _ in $(seq 40); do case "$(state)" in hidden*) sleep 0.15 ;; *) break ;; esac; done; sleep 0.5
  expect "S1 처음 뜨면 위" "above focus"
  click 300 600; expect "S2 타일 창을 클릭해도 터미널이 위" "above -"
  hotkey;      expect "S3 그때 hotkey 는 숨김" "hidden -"
  hotkey;      expect "S4 다시 hotkey → 보임" "above focus"
  kill -0 $APP 2>/dev/null && echo "PASS S5 앱이 살아 있다" || { echo "FAIL S5 앱이 끝났다"; RESULT=1; }
  echo quit > "$XDG_RUNTIME_DIR/vptr"; echo quit > "$XDG_RUNTIME_DIR/vkbd"
  kill -TERM $APP $FOOT 2>/dev/null; sleep 0.3; kill -KILL $APP 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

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

  if [ -n "$ONTOP" ]; then # 늘 위 — `always_on_top = true` 나 타일링을 켠 COSMIC
  foot_focus;  expect "T1 다른 창이 포커스를 받아도 터미널이 위" "above - tz"
  hotkey;      expect "T2 그때 hotkey 는 숨김" "hidden - foot"
  hotkey;      expect "T3 다시 hotkey → 보임" "above focus tz"
  else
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
  fi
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
case $DE in
  kde) EXT=$W/none CUR=KDE ;;
  gnome) EXT=$W/data/gnome-shell/extensions CUR=GNOME ;;
  cinnamon) EXT=$W/data/cinnamon/extensions CUR=X-Cinnamon ;;
  cosmic) EXT=$W/none CUR=COSMIC ;;
  hyprland) EXT=$W/none CUR=Hyprland ;;
  sway) EXT=$W/none CUR=sway ;;
esac
mkdir -p "$EXT/tildaz-dev@tildaz.dev" "$W/config" "$W/state" "$W/home" "$W/cache"
E=(env -i PATH="$PATH" LANG=C.UTF-8 HOME="$W/home" XDG_CONFIG_HOME="$W/config" XDG_DATA_HOME="$W/data" XDG_STATE_HOME="$W/state"
   XDG_CACHE_HOME="$W/cache" XDG_RUNTIME_DIR="$R" XDG_CURRENT_DESKTOP=$CUR GSETTINGS_BACKEND=dconf TILDAZ_VERBOSE=1 COSMIC_AUTOTILE="${COSMIC_AUTOTILE:-}" KDE_LAYER="${KDE_LAYER:-}" ONTOP="${ALWAYS_ON_TOP:-}${COSMIC_AUTOTILE:-}")
# 그 판의 확장 파일과 config_9 를 만든다 — 셸은 시작할 때만 확장을 읽는다 (zero-monitor-check 와 같다)
"${E[@]}" timeout 10 "$BIN" --instance 9 > /dev/null 2>&1
[ "$EXT" = "$W/none" ] || [ -s "$EXT/tildaz-dev@tildaz.dev/extension.js" ] || { echo "확장을 못 만들었다" >&2; exit 1; }
[ -s "$W/config/tildaz-dev/config_9.toml" ] || { echo "config 를 못 만들었다" >&2; exit 1; }
if [ -n "${ALWAYS_ON_TOP:-}" ]; then
  sed -i -E 's/^always_on_top *=.*/always_on_top = true/' "$W/config/tildaz-dev/config_9.toml"
  grep -q '^always_on_top = true' "$W/config/tildaz-dev/config_9.toml" || { echo "always_on_top 을 못 켰다" >&2; exit 1; }
fi
if [ "$EXT" = "$W/none" ]; then
  sed -i -E 's/^dock_position *=.*/dock_position = "right"/; s/^width_percent *=.*/width_percent = 50/; s/^height_percent *=.*/height_percent = 100/; s/^hotkey *=.*/hotkey = "f1"/; s/^on_last_tab_close *=.*/on_last_tab_close = "hide"/' "$W/config/tildaz-dev/config_9.toml"
fi
if [ $DE = kde ]; then
  printf '[Windows]\nFocusStealingPreventionLevel=%s\n' "${KWIN_FSP:-1}" > "$W/config/kwinrc"
  # 설정 파일을 여는 편집기 대신 foot 을 띄운다
  mkdir "$W/bin"; printf '#!/bin/sh\necho $$ > %s/editor.pid\nexec foot sleep 60\n' "$W" > "$W/bin/xdg-open"; chmod +x "$W/bin/xdg-open"
  E+=(PATH="$W/bin:$PATH")
fi
OUTER=
if [ $DE = cosmic ] || [ $DE = hyprland ] || [ $DE = sway ]; then
  # 터미널을 단색 빨강으로 채워 캡처에서 알아본다. 창이 커진 뒤에는 `f` 로 다시 채운다.
  printf 'f() { printf "\\033[48;2;160;0;0m\\033[2J\\033[H"; }\nPS1=\ncd "$HOME"\nf\n' > "$W/rc"
  printf '#!/bin/sh\nENV=%s/rc exec sh -i\n' "$W" > "$W/red.sh"; chmod +x "$W/red.sh"
  sed -i -E "s|^shell *=.*|shell = \"$W/red.sh\"|" "$W/config/tildaz-dev/config_9.toml"
fi
if [ $DE = cosmic ] || [ $DE = sway ]; then
  printf '%s\n' 'output HEADLESS-1 resolution 1600x900' 'default_border none' > "$W/sway.conf"
  "${E[@]}" WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 sway -c "$W/sway.conf" > "$W/sway.log" 2>&1 & SWAY=$!
  for _ in $(seq 40); do [ -S "$R/wayland-1" ] && break; sleep 0.1; done
fi
if [ $DE = cinnamon ]; then
  # nested muffin 은 X11 창으로 뜬다 — sway 의 Xwayland 번호를 받아 넘긴다
  printf '%s\n' 'output HEADLESS-1 resolution 1600x900' "exec sh -c 'echo \$DISPLAY > $W/display'" > "$W/sway.conf"
  "${E[@]}" WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 sway -c "$W/sway.conf" > "$W/sway.log" 2>&1 & SWAY=$!
  for _ in $(seq 40); do OUTER=$(cat "$W/display" 2>/dev/null); [ -n "$OUTER" ] && break; sleep 0.2; done
  [ -n "$OUTER" ] || { echo "sway 의 Xwayland 가 안 떴다" >&2; exit 1; }
fi
echo "판: $BIN · $DE"
"${E[@]}" OUTER="$OUTER" timeout 58 dbus-run-session -- bash "$SELF" $DE --inner "$W" "$BIN" 2> "$W/session.err"
