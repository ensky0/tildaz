#!/usr/bin/env bash
# #932 — KDE Plasma 에서 본 창이 일반 창으로 뜨는 경로를 잰다: 자리 · 창 속성 · 숨김과 보임 · 다른 창과의 순서 ·
# 가상 데스크톱 · 포커스 뺏기 방지 단계별 hotkey · 다이얼로그 · KWin 의 창 조작 · 숨은 채 뜨는 안내 · 모니터 둘 ·
# plasmashell 이 답하지 않을 때의 layer-shell.
#
#   tool/kde-toplevel-check_linux.sh                      # 전부 (23 회차 · 3 분쯤)
#   tool/kde-toplevel-check_linux.sh basic                # 한 모드만 — 아래 목록
#   KWIN_FSP=3 tool/kde-toplevel-check_linux.sh fsp       # 포커스 뺏기 방지 단계 (0~4 · 기본 1)
#   SCALE=1.5 tool/kde-toplevel-check_linux.sh basic      # 배율 (물리 2400x1350 → 논리 1600x900)
#   REP=30 KWIN_FSP=2 tool/kde-toplevel-check_linux.sh fsprep   # 같은 장면을 여러 번 (기본 12)
#   … --bin /path/to/tildaz                               # 다른 판
#
#   basic     자리 · 속성 · 숨김 · 보임 · 포커스 없이 hotkey · 패널이 바뀐 뒤 · 전체화면 두 가지
#   order     창 셋의 순서 — 클릭한 창만 앞으로 온다
#   desk      가상 데스크톱 둘 — 다른 데스크톱에서 부르면 지금 데스크톱에 뜬다
#   fsp       다른 창이 포커스를 가진 채 부르기 (화면을 다 덮은 창 포함)
#   fsprep    위 장면의 경쟁 조건 — 포커스 없이 떠 있을 때 · 숨었을 때 각각 REP 번
#   dialog    다이얼로그 (About · 종료 확인) 가 뜨고 닫힐 때
#   ops       KWin 이 창을 옮기고 · 최소화하고 · 닫을 때
#   lasttab   마지막 탭이 닫히면 숨기는 설정 (`on_last_tab_close = "hide"` · #877) — 숨김 · 다시 보임 · 포커스 없이 숨김
#   prompt    숨은 채 새 인스턴스 안내가 뜰 때
#   notice    다른 창이 포커스를 가진 채 시작 안내가 뜰 때
#   multi     모니터 둘 — 부른 모니터에 뜬다 · 떠 있던 모니터가 꺼질 때
#   fallback  plasmashell 이 답하지 않으면 layer-shell 로 뜨고, 돌아오면 다시 일반 창
#   panel     떠 있는 패널 (Plasma 6 기본) — plasmashell 의 답이 KWin 의 배치 영역보다 작을 때 KWin 쪽에 맞춘다
#
# `kwin_wayland --virtual` 안에서 돈다. 화면에 아무것도 안 뜨고 사용자 세션을 건드리지 않는다 — config · 세션
# 버스 · runtime 폴더가 모두 임시 폴더다. 진짜 클릭 · 키를 넣고 (`kwin-input_linux.py`) 창 상태는 KWin
# 스크립트로 묻는다. 가상 KWin 에는 plasmashell 이 없어서 같은 이름으로 답하는 가짜를 띄운다
# (`fake-plasmashell_linux.py` — 위 40 px 가 패널인 척). KWin 쪽에는 같은 자리를 예약한 빈 layer-shell 창을
# 띄운다 (`fake-panel_linux.py`) — 앱이 plasmashell 의 답을 KWin 의 배치 영역 크기에 맞추기 때문이다.
#
# z-order 양보와 hotkey 는 `raise-check_linux.sh kde` 가 본다. 이 도구는 일반 창에만 있는 것을 본다.
# 실제 세션에서만 보이는 것은 못 본다 — 창 효과 · 실제 패널 · Overview. 그것은 아래 실기로 본다.
#
# 실기 — **지금의 KDE 세션**에 dev instance 9 창을 띄운다. 시작 전에 사용자에게 알린다.
#
#   tool/kde-toplevel-check_linux.sh real-up              # 띄운다 (hotkey Shift+F11 · 평소 쓰는 릴리즈 설정의 배치를 따른다)
#   ONTOP=true tool/kde-toplevel-check_linux.sh real-up   # 예전 방식 (layer-shell · `always_on_top = true`) 으로 띄워 같은 잣대로 견준다
#   tool/kde-toplevel-check_linux.sh real-measure [N]     # 숨김 · 보임을 N 번 (기본 10) 하고 보이는 데 걸린 시간을 낸다
#   tool/kde-toplevel-check_linux.sh real-down            # 내리고 KDE 에 등록한 단축키를 지운다
#
# config · state · lock 은 임시 폴더다. 세션에 남는 것은 KDE 단축키 항목 하나뿐이고 `real-down` 이 지운다.
# 키를 보내지 않는다 — hotkey 는 KDE 단축키 서비스에 D-Bus (`invokeShortcut`) 로 누른다. `real-measure` 동안
# 창이 떴다 사라지며 포커스를 가져가니 그동안 타이핑하지 않는다. 띄워 둔 동안 손으로 Shift+F11 을 눌러 봐도 된다.
#
# 필요한 것: kwin_wayland · kscreen-doctor · kreadconfig6 · foot · gdbus · dbus-run-session · python3 (PyGObject).
set -u
SELF=$(readlink -f "$0"); ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
MODES='basic order desk fsp fsprep dialog ops lasttab prompt notice multi fallback panel'

# ---- 가상 KWin 안 ----
if [ "${1:-}" = --inner ]; then
  MODE=$2 W=$3 RESULT=0
  OUTPUTS=1; [ "$MODE" = multi ] && OUTPUTS=2
  export WAYLAND_DISPLAY=wl-kdetop
  # 시험용 D-Bus 는 이 주소를 모르는 채로 서비스를 띄운다. 알리지 않으면 포털 · ksecretd 가 화면을 못 찾고 abort 한다.
  dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP
  KWIN_WAYLAND_NO_PERMISSION_CHECKS=1 QT_FORCE_STDERR_LOGGING=1 QT_LOGGING_RULES='js.debug=true' \
    kwin_wayland --virtual --width "$KWIN_W" --height "$KWIN_H" --output-count $OUTPUTS --no-lockscreen --no-kactivities --socket $WAYLAND_DISPLAY > "$W/shell.log" 2>&1 & SHELL_PID=$!
  kw() { gdbus call --session --dest org.kde.KWin --object-path "$1" --method "$2" "${@:3}" 2>&1; }
  for _ in $(seq 60); do kw /Scripting org.kde.kwin.Scripting.isScriptLoaded x | grep -q false && break; sleep 0.2; done
  js() { # js <코드> — 코드가 print 한 "R<번호> …" 를 돌려준다
    local N=$RANDOM$RANDOM id i; echo "$1" | sed "s/@@/R$N/" > "$W/s$N.js"
    id=$(kw /Scripting org.kde.kwin.Scripting.loadScript "$W/s$N.js" "s$N" | grep -oE '[0-9]+' | head -1)
    kw "/Scripting/Script$id" org.kde.kwin.Script.run > /dev/null
    for i in $(seq 20); do grep -q "R$N " "$W/shell.log" && break; sleep 0.05; done
    sed -n "s/.*R$N //p" "$W/shell.log" | tail -1
  }
  send() { python3 "$ROOT/tool/kwin-input_linux.py" "$@" || { echo "FAIL 입력을 못 넣었다: $*"; RESULT=1; }; sleep 0.3; }
  LOG=$W/state/tildaz-dev/tildaz_$INST.log
  # 본 창 = tildaz 창 가운데 다이얼로그 (위층) 가 아닌 것. 둘 이상이면 개수 (n=) 로 드러난다.
  TZ="const tzs=workspace.stackingOrder.filter(w=>!w.deleted&&w.resourceClass.startsWith('tildaz')&&w.layer<6); const T=tzs[tzs.length-1]; const ds=workspace.stackingOrder.filter(w=>!w.deleted&&w.resourceClass.startsWith('tildaz')&&w.layer>=6);"
  tstate() { # 본 창의 상태 한 줄. 없으면 "없음". dlg= 는 다이얼로그 수 (포커스를 가졌으면 *)
    js "$TZ print('@@ '+(T?('n='+tzs.length+' geo='+T.frameGeometry.x+','+T.frameGeometry.y+','+T.frameGeometry.width+'x'+T.frameGeometry.height+' layer='+T.layer+' active='+T.active+' min='+T.minimized+' skipTb='+T.skipTaskbar+' skipSw='+T.skipSwitcher+' noBorder='+T.noBorder+' client='+T.clientGeometry.width+'x'+T.clientGeometry.height+' allDesk='+T.onAllDesktops+' desk='+T.desktops.map(d=>d.name).join('+')+' fs='+T.fullScreen):'없음')+' cur='+workspace.currentDesktop.name+' dlg='+ds.length+(ds.some(d=>d.active)?'*':''))"
  }
  # 아래 → 위. T 가 본 창이고 A · B · M 은 다른 창 (foot) 이다. 포커스를 가진 창에 * 를 붙인다.
  order() { js "print('@@ '+workspace.stackingOrder.filter(w=>!w.deleted&&!w.minimized&&((w.resourceClass.startsWith('tildaz')&&w.layer<6)||w.resourceClass.startsWith('foot'))).map(w=>(w.resourceClass.startsWith('tildaz')?'T':w.resourceClass.replace('foot',''))+(w.active?'*':'')).join(' < '))"; }
  expect() { # expect <이름> <정규식> — 상태 줄이 정규식에 맞을 때까지 잠깐 기다린다
    local s i; for i in $(seq 10); do s=$(tstate); echo "$s" | grep -qE "$2" && break; sleep 0.15; done
    if echo "$s" | grep -qE "$2"; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 /$2/)"; RESULT=1; fi
  }
  expect_order() { # 기대값에 * 가 없으면 순서만 본다
    local s i m; for i in $(seq 10); do s=$(order); m=$s; case "$2" in *\**) ;; *) m=${s//\*/} ;; esac; [ "$m" = "$2" ] && break; sleep 0.15; done
    if [ "$m" = "$2" ]; then echo "PASS $1 — $s"; else echo "FAIL $1 — $s (기대 $2)"; RESULT=1; fi
  }
  FOOTS='' STRUT='' PANEL=''
  foot_at() { # foot_at <이름> <x> <y> <w> <h> — 다른 창을 그 자리에 띄운다
    foot --app-id "foot$1" cat > "$W/foot$1.out" 2>&1 &
    FOOTS="$FOOTS $!"; sleep 0.9
    js "const f=workspace.windowList().find(w=>w.resourceClass=='foot$1'); if(f) f.frameGeometry={x:$2,y:$3,width:$4,height:$5}; print('@@ '+(f?'ok':'없음'))" > /dev/null
  }
  # 가짜 plasmashell — 화면마다 위 40 px 가 패널인 척한다. 인자로 화면별 값을 더 준다.
  # 가짜 패널 — KWin 쪽에 그 자리를 예약한다 (`fake-panel_linux.py`). 앱은 plasmashell 의 답을 KWin 의
  # 배치 영역에 맞추므로, 둘이 같은 패널을 말해야 실제와 같다. 다시 부르면 앞의 것을 내리고 바꾼다.
  panel_start() { # panel_start <모니터>:<변>:<두께> ...
    [ -n "$PANEL" ] && { kill "$PANEL" 2>/dev/null; wait "$PANEL" 2>/dev/null; }
    rm -f "$W/panel.ready"
    python3 "$ROOT/tool/fake-panel_linux.py" "$W/panel.ready" "$@" > "$W/panel.out" 2>&1 & PANEL=$!
    for _ in $(seq 80); do [ -s "$W/panel.ready" ] && break; sleep 0.1; done
    [ -s "$W/panel.ready" ] || { echo "FAIL 가짜 패널이 안 떴다 — $(tail -2 "$W/panel.out")"; RESULT=1; }
  }
  strut_start() { # 패널은 모드가 따로 띄우지 않았으면 첫 모니터 위 40 px 다
    [ -n "$PANEL" ] || panel_start 0:top:40
    python3 "$ROOT/tool/fake-plasmashell_linux.py" "$W/strut.log" "${STRUT_RECT:-0,40,1600,860}" "$@" > "$W/strut.out" 2>&1 & STRUT=$!; for _ in $(seq 40); do grep -q ready "$W/strut.log" 2>/dev/null && break; sleep 0.1; done; }
  start_app() { "$W/tildaz" --instance "$INST" > "$W/app.out" 2>&1 & APP=$!; for _ in $(seq 50); do tstate | grep -q 'n=' && break; sleep 0.2; done; sleep 0.5; }
  hotkey() { send key f1; }
  # 가상 출력은 `--scale` 을 줘도 KWin 의 출력 설정이 1 로 되돌린다. 뜬 뒤에 바꾼다.
  if [ "$SCALE" != 1 ]; then kscreen-doctor "output.Virtual-0.scale.$SCALE" > "$W/kscreen.out" 2>&1; sleep 1; fi
  FSP=$(kreadconfig6 --file kwinrc --group Windows --key FocusStealingPreventionLevel)
  echo "포커스 뺏기 방지 $FSP 단계 · 화면: $(js "print('@@ '+workspace.screens.map(s=>s.name+' '+s.geometry.x+','+s.geometry.y+' '+s.geometry.width+'x'+s.geometry.height+' 배율 '+s.devicePixelRatio).join(' | '))")"
  # 기대 자리 — 영역 (0,40,1600,860) · dock top · 폭 60 % · 높이 50 % · offset 50 % → 320,40 960x430.
  # 일반 창은 KWin 의 보통 층 (2) 에 있다. layer-shell 창은 그 위층 (3) 이고 모든 가상 데스크톱에 있다.
  GEO='geo=320,40,960x430'; PLACED="n=1 $GEO layer=2"

  case $MODE in
  basic)
    strut_start; start_app
    expect "B1 일반 창으로 제자리에 뜬다 — 작업 표시줄 · Alt+Tab 에 안 나온다" "$PLACED active=true min=false skipTb=true skipSw=true noBorder=false client=960x430 allDesk=false"
    grep -q 'availableScreenRect Virtual' "$W/strut.log" && echo "PASS B2 KWin 이 알려 준 모니터 이름으로 영역을 물었다 — $(sed -n 2p "$W/strut.log")" || { echo "FAIL B2 — $(cat "$W/strut.log")"; RESULT=1; }
    send click 800 200
    hotkey;  expect "B3 포커스가 있을 때 hotkey → 숨김 (창이 없어진다)" '^없음'
    hotkey;  expect "B4 숨은 뒤 hotkey → 제자리에 다시 뜨고 포커스" "$PLACED active=true"
    foot_at A 100 520 600 300
    send click 300 650 , type abc
    expect "B5 다른 창을 클릭 → 포커스를 잃고 그대로 있다" "$PLACED active=false min=false"
    hotkey;  expect "B6 포커스 없이 hotkey → 앞으로 + 포커스 (창은 하나)" "$PLACED active=true"
    expect_order "B7 그때 순서" "A < T*"
    hotkey;  expect "B8 다시 hotkey → 숨김" '^없음'
    send click 300 650 , type abc
    hotkey;  expect "B9 다른 창이 포커스를 가진 채 hotkey → 보임 + 포커스" "$PLACED active=true"
    panel_start 0:bottom:80; echo 0,0,1600,820 > "$W/strut.log.rect"   # 패널이 아래로 옮겨졌다 (아래 80 px)
    hotkey; hotkey; expect "B10 패널이 바뀐 뒤 다시 보이면 새 영역을 따른다" 'n=1 geo=320,0,960x410 layer=2'
    panel_start 0:top:40; rm -f "$W/strut.log.rect"; hotkey; hotkey
    send key alt+return; expect "B11 화면 전체화면 → 화면 전부" 'n=1 geo=0,0,1600x900 layer=[0-9] active=true .* fs=true'
    send key alt+return; expect "B12 전체화면을 풀면 제자리" "$PLACED active=true .* fs=false"
    send key shift+alt+return; expect "B13 작업 영역 전체화면 → 패널을 뺀 화면" 'n=1 geo=0,40,1600x860 layer=2 active=true .* fs=false'
    hotkey; hotkey; expect "B14 숨겼다 보여도 그대로" 'n=1 geo=0,40,1600x860 layer=2'
    send key shift+alt+return; expect "B15 풀면 제자리" "$PLACED active=true"
    ;;
  order)
    strut_start; start_app
    foot_at A 100 100 700 500; foot_at B 500 300 700 500
    send click 1250 200;                expect_order "O0 TildaZ 를 클릭" "A < B < T*"
    send click 200 550 , type a;        expect_order "O1 A 를 클릭 → A 만 위로 (TildaZ 는 B 위에 남는다)" "B < T < A*"
    send click 1150 750 , type b;       expect_order "O2 B 를 클릭" "T < A < B*"
    hotkey;                             expect_order "O3 hotkey → TildaZ 가 맨 위 + 포커스" "A < B < T*"
    send click 200 550 , type a;        expect_order "O4 A 를 클릭" "B < T < A*"
    send click 1250 200;                expect_order "O5 TildaZ 의 보이는 곳을 클릭 → 맨 위" "B < A < T*"
    ;;
  desk)
    strut_start; start_app
    js "workspace.createDesktop(1,'two'); print('@@ '+workspace.desktops.map(d=>d.name).join(','))" > /dev/null
    expect "D1 첫 데스크톱에 떠 있다" "$PLACED active=true .* allDesk=false desk=Desktop 1 fs=false cur="
    FIRST=$(js "print('@@ '+workspace.currentDesktop.name)")
    js "workspace.currentDesktop=workspace.desktops[1]; print('@@ ok')" > /dev/null
    expect "D2 다른 데스크톱으로 넘어가면 창은 원래 데스크톱에 남는다" "n=1 .* active=false .* desk=$FIRST fs=false cur=two"
    hotkey;  expect "D3 거기서 hotkey → 지금 데스크톱에 뜬다 (화면이 넘어가지 않는다 · 창은 하나)" "$PLACED active=true .* desk=two fs=false cur=two"
    hotkey;  expect "D4 다시 hotkey → 숨김" '^없음 cur=two'
    js "workspace.currentDesktop=workspace.desktops[0]; print('@@ ok')" > /dev/null
    hotkey;  expect "D5 첫 데스크톱에서 hotkey → 거기에 뜬다" "$PLACED active=true .* desk=$FIRST fs=false cur=$FIRST"
    ;;
  fsp)
    strut_start; start_app
    foot_at A 100 520 600 300
    send click 300 650 , type abc;  expect "F1 다른 창에 타이핑 → 포커스 없이 떠 있다" "$PLACED active=false"
    hotkey;                         expect "F2 뒤에 있는 창에서 hotkey → 앞으로 + 포커스" "$PLACED active=true"
    expect_order "F3 순서" "A < T*"
    hotkey;                         expect "F4 숨김" '^없음'
    send click 300 650 , type abc
    hotkey;                         expect "F5 숨은 창에서 hotkey → 보임 + 포커스" "$PLACED active=true"
    expect_order "F6 순서" "A < T*"
    # 화면을 다 덮는 창 (최대화한 브라우저의 자리) — TildaZ 가 그 뒤에 다 가려진 채 뜨는 경우
    hotkey;                         expect "F7 숨김" '^없음'
    foot_at M 0 0 1600 900
    send click 800 860 , type abc
    hotkey;                         expect "F8 화면을 다 덮은 창이 포커스일 때 부름 → 보임 + 포커스" "$PLACED active=true"
    expect_order "F9 순서" "A < M < T*"
    send click 800 860 , type abc;  expect_order "F10 덮는 창을 클릭 → TildaZ 가 다 가려진다" "A < T < M*"
    hotkey;                         expect "F11 다 가려진 채 hotkey → 앞으로 + 포커스" "$PLACED active=true"
    expect_order "F12 순서" "A < M < T*"
    ;;
  fsprep)
    strut_start; start_app
    foot_at A 100 520 600 300
    OK1=0 OK2=0 N=$REP
    for i in $(seq "$N"); do
      send click 300 650 , type a
      hotkey; sleep 0.25
      s=$(tstate); o=$(order)
      if echo "$s" | grep -q "$GEO layer=2 active=true" && [ "$o" = "A < T*" ]; then OK1=$((OK1+1)); else
        echo "  빗나감 (떠 있을 때) $i: $s | $o"
        hotkey; sleep 0.2; tstate | grep -q '^없음' || { hotkey; sleep 0.2; }; hotkey; sleep 0.3   # 다음 회차를 위해 떠 있는 상태로 되돌린다
      fi
    done
    for i in $(seq "$N"); do
      hotkey; sleep 0.25                      # 숨김 (지금 포커스는 TildaZ)
      tstate | grep -q '^없음' || echo "  숨김 실패 $i: $(tstate)"
      send click 300 650 , type a
      hotkey; sleep 0.25
      s=$(tstate); o=$(order)
      if echo "$s" | grep -q "$GEO layer=2 active=true" && [ "$o" = "A < T*" ]; then OK2=$((OK2+1)); else echo "  빗나감 (숨었을 때) $i: $s | $o"; send click 800 200; fi
    done
    [ $OK1 = "$N" ] && echo "PASS R1 포커스 없이 떠 있을 때 hotkey → 앞 + 포커스: $OK1/$N" || { echo "FAIL R1 포커스 없이 떠 있을 때 hotkey → 앞 + 포커스: $OK1/$N"; RESULT=1; }
    [ $OK2 = "$N" ] && echo "PASS R2 숨었을 때 (다른 창이 포커스) hotkey → 앞 + 포커스: $OK2/$N" || { echo "FAIL R2 숨었을 때 (다른 창이 포커스) hotkey → 앞 + 포커스: $OK2/$N"; RESULT=1; }
    ;;
  dialog)
    # 포커스 뺏기 방지가 2 단계 이상이면 KWin 이 새로 뜬 다이얼로그에 포커스를 안 준다 (#929 때부터 — 키는 본 창이 받아 넘긴다)
    DLG='active=false .* dlg=1\*'; [ "$FSP" -ge 2 ] && DLG='active=true .* dlg=1$'
    strut_start; start_app
    send click 800 200
    send key ctrl+shift+i;  expect "G1 About 을 열어도 본 창은 그대로" "$PLACED $DLG"
    hotkey;                 expect "G2 다이얼로그가 뜬 채 hotkey → 숨기지 않는다 (#801)" "$PLACED .* dlg=1"
    send key esc;           expect "G3 닫으면 본 창이 포커스" "$PLACED active=true .* dlg=0"
    send key alt+f4;        expect "G4 Alt+F4 → 종료 확인이 뜨고 본 창은 그대로" "$PLACED .* dlg=1"
    send key esc;           expect "G5 취소하면 본 창이 그대로 + 포커스" "$PLACED active=true .* dlg=0"
    foot_at A 100 520 600 300
    send click 300 650 , type abc;  expect "G6 다른 창을 클릭" "$PLACED active=false .* dlg=0"
    hotkey;                 expect "G7 hotkey → 앞으로" "$PLACED active=true .* dlg=0"
    send key ctrl+shift+i;  expect "G8 다시 About" "$PLACED .* dlg=1"
    send key esc;           expect "G9 닫으면 본 창이 포커스" "$PLACED active=true .* dlg=0"
    expect_order "G10 순서" "A < T*"
    ;;
  ops)
    strut_start; start_app
    send click 800 200
    js "$TZ T.frameGeometry={x:100,y:100,width:700,height:300}; print('@@ ok')" > /dev/null; sleep 0.6
    expect "M1 KWin 으로 창을 옮기고 크기를 바꾸면 따른다" 'n=1 geo=100,100,700x300 layer=2 .* client=700x300'
    hotkey; hotkey;         expect "M2 숨겼다 보이면 설정한 자리로 돌아온다" "$PLACED active=true"
    js "$TZ T.minimized=true; print('@@ ok')" > /dev/null; sleep 0.4
    expect "M3 KWin 으로 최소화" 'n=1 .* active=false min=true'
    hotkey;                 expect "M4 최소화된 채 hotkey → 새로 뜬다 + 포커스 (창은 하나)" "$PLACED active=true min=false"
    js "$TZ T.closeWindow(); print('@@ ok')" > /dev/null; sleep 0.6
    expect "M5 KWin 으로 창을 닫으면 종료 확인이 뜬다" "$PLACED .* dlg=1"
    send key esc;           expect "M6 취소 → 그대로 + 포커스" "$PLACED active=true .* dlg=0"
    ;;
  lasttab)
    # 숨김은 hotkey 의 숨김과 같은 길이다 (창을 없앤다). 셸은 격리 환경의 기본 셸이고 `exit` 로 끝낸다.
    kept() { grep -ac 'last tab closed — opened a new shell' "$LOG"; }
    strut_start; start_app
    send click 800 200
    send type exit , key return; sleep 0.8
    expect "T1 마지막 셸이 끝나면 새 셸을 띄우고 숨긴다 (창이 없어진다)" '^없음'
    [ "$(kept)" = 1 ] && echo "PASS T2 로그 — 새 셸을 띄우고 숨겼다" || { echo "FAIL T2 로그 $(kept) 줄"; RESULT=1; }
    hotkey;  expect "T3 hotkey → 제자리에 다시 뜨고 포커스" "$PLACED active=true"
    send type exit , key return; sleep 0.8
    expect "T4 한 번 더 — 다시 숨긴다" '^없음'
    hotkey;  expect "T5 hotkey → 다시 뜬다" "$PLACED active=true"
    foot_at A 100 520 600 300
    send click 800 200
    send type "sleep 2;exit" , key return
    send click 300 650 , type abc
    expect "T6 다른 창을 클릭 — 포커스 없이 떠 있다" "$PLACED active=false"
    sleep 2.2
    expect "T7 포커스 없이 떠 있다가 셸이 끝나도 숨긴다" '^없음'
    expect_order "T8 다른 창이 포커스를 그대로 가진다" "A*"
    hotkey;  expect "T9 hotkey → 다른 창 앞에 뜨고 포커스" "$PLACED active=true"
    expect_order "T10 순서" "A < T*"
    [ "$(kept)" = 3 ] && echo "PASS T11 로그 — 세 번 이어 갔다" || { echo "FAIL T11 로그 $(kept) 줄"; RESULT=1; }
    ;;
  prompt)
    # 새 인스턴스 안내는 worker 0 만 처리한다 — 이 모드만 instance 0 으로 돈다 (격리 폴더라 사용자 것과 무관하다)
    strut_start; start_app
    foot_at A 100 520 600 300
    send click 800 200
    hotkey;                 expect "P0 숨김" '^없음'
    send click 300 650 , type abc
    "$W/tildaz" > "$W/launcher.out" 2>&1 &
    sleep 1.5
    expect "P1 새 인스턴스 안내 — 본 창이 뜨고 다이얼로그가 있다" "$PLACED .* dlg=1"
    expect_order "P2 본 창이 다른 창 앞이다" "A < T"
    send key esc;           expect "P3 취소 → 본 창이 포커스" "$PLACED active=true .* dlg=0"
    expect_order "P4 순서" "A < T*"
    ;;
  notice)
    # 시작 안내 — config 에서 키 하나를 지우고, 다른 창이 포커스를 가진 채 띄운다
    strut_start
    foot_at A 100 520 600 300
    send click 300 650 , type abc
    sed -i '/^max_scroll_lines/d' "$XDG_CONFIG_HOME/tildaz-dev/config_$INST.toml"
    start_app; sleep 1
    expect "N1 시작 안내가 뜨고 본 창이 있다" "$PLACED .* dlg=1"
    expect_order "N2 본 창이 다른 창 앞이다" "A < T"
    send key esc;           expect "N3 닫으면 본 창이 포커스" "$PLACED active=true .* dlg=0"
    expect_order "N4 순서" "A < T*"
    ;;
  multi)
    # 가짜 plasmashell 은 화면마다 위 40 px 를 패널로 답한다
    ao() { kw /KWin org.kde.KWin.activeOutputName | tr -d "(),'"; }
    # 모니터가 꺼지면 그 모니터의 가짜 패널도 사라진다 — 켜고 끌 때마다 패널을 다시 띄운다
    off() { kscreen-doctor output.Virtual-1.disable > /dev/null 2>&1; sleep 1.5; panel_start 0:top:40; }
    on() { kscreen-doctor output.Virtual-1.enable > /dev/null 2>&1; sleep 1.5; panel_start 0:top:40 1:top:40; }
    panel_start 0:top:40 1:top:40
    strut_start Virtual-1=1600,40,1600,860; start_app
    P2='n=1 geo=1920,40,960x430 layer=2'
    expect "U1 첫 모니터에 뜬다 (활성 모니터 $(ao))" "$PLACED active=true"
    hotkey;                 expect "U2 숨김" '^없음'
    send click 2400 700
    hotkey;                 expect "U3 둘째 모니터를 클릭한 뒤 부르면 거기에 뜬다 (활성 모니터 $(ao))" "$P2 active=true"
    hotkey;                 expect "U4 숨김" '^없음'
    send click 800 700
    hotkey;                 expect "U5 첫 모니터를 클릭한 뒤 부르면 첫 모니터에 뜬다 (활성 모니터 $(ao))" "$PLACED active=true"
    foot_at A 1700 500 600 300
    send click 2000 650 , type abc
    expect "U6 둘째 모니터의 다른 창이 포커스 — 터미널은 첫 모니터에 그대로" "$PLACED active=false"
    hotkey;                 expect "U7 그때 hotkey → 사용자가 있는 둘째 모니터로 온다 (창은 하나)" "$P2 active=true"
    # 숨겼다 다른 모니터에 띄운 뒤 — 앱이 기억하는 "지금 모니터" 가 하나여야 한다 (#295)
    N_ENT=$(grep -a 'drainSurfaceOutputs entered=' "$LOG" | tail -1 | sed 's/.*entered=\[\([^]]*\)\].*/\1/' | wc -w)
    [ "$N_ENT" = 1 ] && echo "PASS U8 앱이 기억하는 모니터가 하나다" || { echo "FAIL U8 앱이 기억하는 모니터가 $N_ENT 개 — $(grep -a 'drainSurfaceOutputs entered=' "$LOG" | tail -1 | cut -c27-)"; RESULT=1; }
    off;                    expect "U9 포커스를 가진 채 그 모니터가 꺼지면 남은 모니터의 제자리로 온다 (hotkey 없이)" "$PLACED active=true"
    on;                     expect "U10 모니터를 다시 켜도 그대로" "$PLACED active=true"
    hotkey;                 expect "U11 숨김" '^없음'
    send click 2400 700
    hotkey;                 expect "U12 둘째 모니터에 다시 띄운다" "$P2 active=true"
    foot_at B 200 500 600 300
    send click 500 650 , type abc
    expect "U13 첫 모니터의 다른 창이 포커스 — 터미널은 둘째 모니터에" "$P2 active=false"
    off;                    expect "U14 포커스 없이 떠 있던 모니터가 꺼지면 그대로 둔다 (포커스를 가져오지 않는다)" "$P2 active=false"
    hotkey;                 expect "U15 그 뒤 hotkey 한 번 → 남은 모니터의 제자리 (창은 하나)" "$PLACED active=true"
    on
    ;;
  panel)
    # 떠 있는 패널 (Plasma 6 기본) — KWin 에는 두께 46 만 예약하고, plasmashell 은 여백 16 까지 뺀
    # 영역을 답한다. 앱은 KWin 의 배치 영역 (예전 layer-shell 창의 높이) 에 맞춘다.
    FULL='layer=2 active=true'
    panel_start 0:bottom:46; STRUT_RECT=0,0,1600,838; strut_start; start_app
    expect "F1 아래 패널 — 높이 100 % 창이 패널에 닿는다 (plasmashell 838 · KWin 854)" "n=1 geo=320,0,960x854 $FULL"
    grep -aq 'area fitted to KWin bounds 1600x854' "$LOG" && echo "PASS F2 로그에 맞춘 값이 남는다 — $(grep -a 'area fitted' "$LOG" | tail -1 | cut -c27-)" || { echo "FAIL F2 맞춘 로그가 없다"; RESULT=1; }
    send key shift+alt+return; expect "F3 작업 영역 전체화면 → KWin 의 배치 영역 전부" "n=1 geo=0,0,1600x854 $FULL"
    send key shift+alt+return; expect "F4 풀면 제자리" "n=1 geo=320,0,960x854 $FULL"
    send key alt+return; expect "F5 화면 전체화면은 화면 전부" 'n=1 geo=0,0,1600x900 .* fs=true'
    send key alt+return; expect "F6 풀면 제자리" "n=1 geo=320,0,960x854 $FULL"
    panel_start 0:top:46; echo 0,62,1600,838 > "$W/strut.log.rect"
    hotkey; hotkey; expect "F7 위 패널 — 시작점이 패널 바로 아래다" "n=1 geo=320,46,960x854 $FULL"
    panel_start 0:top:46 0:bottom:30; echo 0,62,1600,808 > "$W/strut.log.rect"
    hotkey; hotkey; expect "F8 위아래에 패널 — 어느 쪽 여백인지 몰라 plasmashell 값 그대로" "n=1 geo=320,62,960x808 $FULL"
    panel_start 0:left:50; echo 60,0,1540,900 > "$W/strut.log.rect"
    hotkey; hotkey; expect "F9 왼쪽 패널 — 폭 60 % 를 KWin 의 영역 (1550) 에서 잰다" "n=1 geo=360,0,930x900 $FULL"
    panel_start 0:bottom:46; echo 0,0,1600,854 > "$W/strut.log.rect"
    hotkey; hotkey; expect "F10 붙어 있는 패널 (두 값이 같다) — 그대로" "n=1 geo=320,0,960x854 $FULL"
    ;;
  fallback)
    start_app   # plasmashell 이 없다
    expect "L1 영역을 못 물으면 layer-shell 로 뜬다" 'n=1 geo=320,0,960x450 layer=3 .* allDesk=true'
    grep -q 'falling back to layer-shell' "$LOG" && echo "PASS L2 로그에 이유가 남는다" || { echo "FAIL L2 로그에 이유가 없다"; RESULT=1; }
    strut_start
    send click 800 200
    hotkey;  expect "L3 hotkey → 숨김" '^없음'
    hotkey;  expect "L4 plasmashell 이 돌아온 뒤 다시 보이면 일반 창이다" "$PLACED active=true"
    kill "$STRUT"; STRUT=''; sleep 0.3
    hotkey; hotkey; expect "L5 다시 답이 없으면 layer-shell (패널 아래)" 'n=1 geo=320,40,960x430 layer=3 .* allDesk=true'
    ;;
  esac
  if grep -aiE 'protocol error|wl_display.error|BrokenPipe|WaylandConnectionClosed' "$LOG" "$W/app.out" | head -3 | grep .; then echo "FAIL Z1 프로토콜 오류 로그"; RESULT=1; fi
  kill -0 "$APP" 2>/dev/null && kill -0 $SHELL_PID 2>/dev/null && echo "PASS Z2 앱과 KWin 이 살아 있다" || { echo "FAIL Z2 앱이나 KWin 이 끝났다"; RESULT=1; tail -5 "$W/app.out"; }
  # shellcheck disable=SC2086
  kill -TERM "$APP" $FOOTS $STRUT $PANEL 2>/dev/null; sleep 0.3; kill -TERM $SHELL_PID 2>/dev/null; sleep 0.5; kill -KILL $SHELL_PID "$APP" 2>/dev/null
  echo "RESULT=$RESULT"; exit $RESULT
fi

# ---- 바깥 ----
# ---- 실제 KDE 세션 (실기) ----
case "${1:-}" in real-up | real-measure | real-down)
  RS=/run/user/$(id -u)/tzkreal; RW=${TMPDIR:-/tmp}/tz-kdetop-real; RLOG=$RW/state/tildaz-dev/tildaz_9.log
  rdie() { echo "$*" >&2; exit 1; }
  ralive() { [ -s "$RS/pid" ] && kill -0 "$(cat "$RS/pid")" 2>/dev/null; }
  kga() { gdbus call --session --dest org.kde.kglobalaccel "$@" 2>/dev/null; }
  rhotkey() { kga --object-path /component/tildaz_dev_instance9 --method org.kde.kglobalaccel.Component.invokeShortcut toggle-9 > /dev/null; }
  rsince() { tail -n +$(($1 + 1)) "$RLOG" 2>/dev/null; }
  rwait() { local i; for i in $(seq 30); do rsince "$1" | grep -aq "$2" && return 0; sleep 0.1; done; return 1; }
  strut() { gdbus call --session --dest org.kde.plasmashell --object-path /StrutManager --method org.kde.PlasmaShell.StrutManager.availableScreenRect "" 2>/dev/null; }
  case $1 in
  real-up)
    BIN=$ROOT/zig-out/bin/tildaz; [ "${2:-}" = --bin ] && BIN=$(readlink -f "$3")
    [ -x "$BIN" ] || rdie "빌드가 없다: $BIN"
    case "${XDG_CURRENT_DESKTOP:-}" in *KDE*) ;; *) rdie "KDE 세션이 아니다 (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-})" ;; esac
    WL=${WAYLAND_DISPLAY:?}; case "$WL" in /*) ;; *) WL=$XDG_RUNTIME_DIR/$WL ;; esac
    ralive && rdie "이미 떠 있다 (pid $(cat "$RS/pid")) — real-down 을 먼저"
    strut > /dev/null || echo "주의: plasmashell 이 답하지 않는다 — layer-shell 로 뜬다"
    rm -rf "$RS" "$RW"; mkdir -m 700 -p "$RS/run"; mkdir -p "$RW/config" "$RW/state" "$RW/home" "$RW/data" "$RW/cache"
    cp "$BIN" "$RW/tildaz"
    RE=(HOME="$RW/home" XDG_CONFIG_HOME="$RW/config" XDG_STATE_HOME="$RW/state" XDG_DATA_HOME="$RW/data" XDG_CACHE_HOME="$RW/cache" XDG_RUNTIME_DIR="$RS/run")
    env -i PATH="$PATH" "${RE[@]}" timeout 10 "$RW/tildaz" --instance 9 > /dev/null 2>&1   # Wayland 없이 한 번 — config 만 만든다
    C=$RW/config/tildaz-dev/config_9.toml; [ -s "$C" ] || rdie "config 를 못 만들었다"
    # 평소 쓰는 릴리즈 설정의 배치 · 글꼴 · 테마를 따른다 — 같은 자리 · 같은 모양이어야 견줄 수 있다.
    U=${XDG_CONFIG_HOME:-$HOME/.config}/tildaz/config_0.toml
    if [ -s "$U" ]; then
      for k in dock_position width_percent height_percent offset_percent opacity_percent theme family size_point cell_width_ratio line_height_ratio; do
        v=$(grep -m1 -E "^$k *=" "$U") && sed -i -E "s|^$k *=.*|$(printf '%s' "$v" | sed 's/[\\&|]/\\&/g')|" "$C"
      done
    fi
    sed -i -E 's/^hotkey *=.*/hotkey = "shift+f11"/; s/^auto_start *=.*/auto_start = false/; s/^always_on_top *=.*/always_on_top = '"${ONTOP:-false}"'/' "$C"
    mkdir -p "$(dirname "$RLOG")"; : > "$RLOG"
    # `setsid` — 도구가 끝나도 창이 남는다. PID 는 실행 파일 경로로 찾는다 (이 폴더의 것은 이 도구가 띄운 것뿐이다).
    setsid env "${RE[@]}" WAYLAND_DISPLAY="$WL" TILDAZ_VERBOSE=1 "$RW/tildaz" --instance 9 > "$RW/app.out" 2>&1 < /dev/null &
    for _ in $(seq 60); do grep -aq 'Wayland terminal window mapped' "$RLOG" && break; sleep 0.1; done
    pgrep -f "^$RW/tildaz --instance 9" | head -1 > "$RS/pid"
    ralive || rdie "창이 뜨지 않았다 — $RLOG · $RW/app.out"
    echo "판: $BIN ($(md5sum < "$BIN" | cut -c1-8)) · pid $(cat "$RS/pid")"
    echo "plasmashell 의 영역: $(strut)"
    grep -a 'placed toplevel geometry\|layer-surface configure .*logical_w\|falling back to layer-shell' "$RLOG" | tail -1 | cut -c27-
    grep -a 'boot phase=first frame' "$RLOG" | tail -1 | cut -c27-
    echo "KDE 단축키 항목: $(kga --object-path /kglobalaccel --method org.kde.KGlobalAccel.allComponents | grep -c tildaz_dev_instance9) 개"
    echo "떠 있다 — hotkey 는 Shift+F11. 끝나면 real-down."
    ;;
  real-measure)
    ralive || rdie "떠 있지 않다 — real-up 을 먼저"
    N=${2:-10}; VALS=''
    hide() { # 포커스가 없으면 첫 hotkey 는 앞으로 가져오기라서 한 번 더 누른다
      local m i; for i in 1 2 3; do m=$(wc -l < "$RLOG"); rhotkey; rwait "$m" '\[toggle\] hide$' && return 0; done; return 1; }
    for i in $(seq "$N"); do
      hide || { echo "  $i: 숨기지 못했다"; continue; }
      sleep 0.7
      m=$(wc -l < "$RLOG"); rhotkey
      if rwait "$m" 'show phase=first frame done'; then
        VALS="$VALS $(rsince "$m" | sed -n 's/.*show phase=first frame done elapsed=\([0-9]*\)ms.*/\1/p' | head -1)"
      else echo "  $i: 보임 로그가 없다"; fi
      sleep 0.7
    done
    echo "보임 (hotkey → 첫 프레임) ms:$VALS"
    echo "$VALS" | tr ' ' '\n' | grep . | sort -n | awk '{a[NR]=$1} END{if(NR) printf "  최소 %d · 중앙 %d · 최대 %d (%d 번)\n", a[1], a[int((NR+1)/2)], a[NR], NR}'
    echo "창을 새로 만든 횟수 $(grep -ac 'show — recreated shell objects' "$RLOG") · remap 횟수 $(grep -ac 'show — remapped shell objects' "$RLOG") · 키보드 포커스를 받은 횟수 $(grep -ac 'wl_keyboard enter' "$RLOG")"
    grep -aiE 'protocol error|wl_display.error|BrokenPipe' "$RLOG" "$RW/app.out" | head -3
    ralive && echo "앱이 살아 있다" || echo "앱이 끝났다 — $RW/app.out"
    ;;
  real-down)
    P=$(cat "$RS/pid" 2>/dev/null)
    if [ -n "$P" ]; then kill -TERM "$P" 2>/dev/null; for _ in $(seq 40); do kill -0 "$P" 2>/dev/null || break; sleep 0.1; done; fi
    kga --object-path /kglobalaccel --method org.kde.KGlobalAccel.unregister tildaz-dev.instance9 toggle-9 > /dev/null
    # 단축키 서비스는 빈 항목을 설정을 쓸 때 지운다 — 잠깐 기다려 사라졌는지 본다.
    left() { kga --object-path /kglobalaccel --method org.kde.KGlobalAccel.allComponents | grep -c tildaz_dev_instance9; }
    for _ in $(seq 30); do [ "$(left)" = 0 ] && break; sleep 0.1; done
    echo "앱: $([ -n "$P" ] && kill -0 "$P" 2>/dev/null && echo "남아 있다 (pid $P)" || echo 내려갔다) · KDE 단축키 항목: $(left) 개"
    rm -rf "$RS"; [ "${KEEP:-0}" = 1 ] && echo "작업 폴더: $RW" || rm -rf "$RW"
    ;;
  esac
  exit 0 ;;
esac

MODE=all
case " $MODES " in *" ${1:-} "*) MODE=$1; shift ;; esac
BIN=$ROOT/zig-out/bin/tildaz
[ "${1:-}" = --bin ] && { BIN=$(readlink -f "$2"); shift 2; }
[ $# = 0 ] || { sed -n 2,43p "$0"; exit 2; }
[ -x "$BIN" ] || { echo "빌드가 없다: $BIN" >&2; exit 1; }
for t in kwin_wayland kscreen-doctor kreadconfig6 foot gdbus dbus-run-session dbus-update-activation-environment python3; do command -v $t > /dev/null || { echo "없다: $t" >&2; exit 1; }; done

if [ $MODE = all ]; then # 전부 — 회차마다 한 줄로 요약한다
  FAILED=0 TOTAL=0
  run() { # run <이름> <모드> [환경변수=값 ...]
    local name=$1 mode=$2 out p f; shift 2
    out=$(env "$@" bash "$SELF" "$mode" --bin "$BIN" 2>&1); p=$(echo "$out" | grep -c '^PASS'); f=$(echo "$out" | grep -c '^FAIL')
    echo "$out" | grep -q '^RESULT=0' || [ "$f" != 0 ] || f=1   # 도는 중에 멈춘 회차도 실패다
    printf '%-26s PASS %-3s FAIL %s\n' "$name" "$p" "$f"; echo "$out" | grep '^FAIL\|^  빗나감' | cut -c1-230 | sed 's/^/    /'
    TOTAL=$((TOTAL+p)); FAILED=$((FAILED+f))
  }
  echo "판: $BIN ($(md5sum < "$BIN" | cut -c1-8))"
  run 'basic' basic;               run 'basic · 배율 1.5' basic SCALE=1.5
  run 'order' order
  run 'desk' desk;                 run 'desk · 2 단계' desk KWIN_FSP=2
  for n in 0 1 2 3 4; do run "fsp · $n 단계" fsp KWIN_FSP=$n; done
  run 'fsprep · 2 단계' fsprep KWIN_FSP=2;  run 'fsprep · 4 단계' fsprep KWIN_FSP=4
  run 'dialog' dialog;             run 'dialog · 2 단계' dialog KWIN_FSP=2
  run 'ops' ops
  run 'lasttab' lasttab
  run 'prompt' prompt;             run 'prompt · 2 단계' prompt KWIN_FSP=2
  run 'notice' notice;             run 'notice · 2 단계' notice KWIN_FSP=2
  run 'multi' multi
  run 'fallback' fallback
  run 'panel' panel
  echo "합계: PASS $TOTAL · FAIL $FAILED"
  [ $FAILED = 0 ]; exit $?
fi

INST=9; [ $MODE = prompt ] && INST=0
SCALE=${SCALE:-1}
KWIN_W=$(awk "BEGIN{printf \"%d\", 1600*$SCALE}"); KWIN_H=$(awk "BEGIN{printf \"%d\", 900*$SCALE}")
W=$(mktemp -d "${TMPDIR:-/tmp}/tz-kdetop.XXXXXX"); R=$(mktemp -d "/run/user/$(id -u)/tzk.XXXX")   # 소켓 경로 길이 때문에 짧게
cleanup() { rm -rf "$R"; [ "${KEEP:-0}" = 1 ] && echo "작업 폴더: $W" || rm -rf "$W"; }
trap cleanup EXIT
mkdir -p "$W/config" "$W/state" "$W/home" "$W/cache" "$W/data"
cp "$BIN" "$W/tildaz"   # 도는 동안 다시 빌드해도 흔들리지 않게
E=(env -i PATH="$PATH" LANG=C.UTF-8 HOME="$W/home" XDG_CONFIG_HOME="$W/config" XDG_DATA_HOME="$W/data" XDG_STATE_HOME="$W/state"
   XDG_CACHE_HOME="$W/cache" XDG_RUNTIME_DIR="$R" XDG_CURRENT_DESKTOP=KDE TILDAZ_VERBOSE=1 INST=$INST SCALE="$SCALE" KWIN_W="$KWIN_W" KWIN_H="$KWIN_H" REP="${REP:-12}")
"${E[@]}" timeout 10 "$W/tildaz" --instance $INST > /dev/null 2>&1   # Wayland 없이 한 번 — config 만 만든다
C=$W/config/tildaz-dev/config_$INST.toml
[ -s "$C" ] || { echo "config 를 못 만들었다" >&2; exit 1; }
sed -i -E 's/^dock_position *=.*/dock_position = "top"/; s/^width_percent *=.*/width_percent = 60/; s/^height_percent *=.*/height_percent = 50/; s/^offset_percent *=.*/offset_percent = 50/; s/^hotkey *=.*/hotkey = "f1"/; s/^auto_start *=.*/auto_start = false/' "$C"
[ $MODE = lasttab ] && sed -i -E 's/^on_last_tab_close *=.*/on_last_tab_close = "hide"/' "$C"
[ $MODE = panel ] && sed -i -E 's/^height_percent *=.*/height_percent = 100/' "$C"
printf '[Windows]\nFocusStealingPreventionLevel=%s\n' "${KWIN_FSP:-1}" > "$W/config/kwinrc"
echo "판: $BIN · $MODE"
"${E[@]}" timeout 100 dbus-run-session -- bash "$SELF" --inner "$MODE" "$W" 2> "$W/session.err"
