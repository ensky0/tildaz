#!/bin/bash
# #877 — 마지막 탭이 닫힐 때의 동작 (`on_last_tab_close`) 을 headless sway 안에서 합성 키로 재는 도구.
# macOS 판 (`tool/last-tab-check_macos.sh`) 의 짝이다. 쓰는 법과 함정은 AGENTS.md 의
# `# Linux — headless sway …` 절에 있다.
#
#   tool/key-tool-check_linux.sh up --no-ime     # headless sway + 가상 키보드 · 포인터 (한 번)
#   tool/last-tab-check_linux.sh sway            # sway 경로 — 창을 scratchpad 로 숨긴다 (#454)
#   tool/last-tab-check_linux.sh layer           # layer-shell 경로 — 창 표면을 없앴다 다시 만든다
#   tool/key-tool-check_linux.sh down
#   tool/last-tab-check_linux.sh kde             # 실제 KDE 세션 — 일반 창 (#932) 은 창을 없앴다 다시 만든다 (아래)
#   tool/last-tab-check_linux.sh gnome           # nested GNOME — 확장이 창을 맡아서 최소화로 숨긴다 (아래)
#   tool/last-tab-check_linux.sh gnome-real      # 실제 GNOME 세션 — 같은 길을 다른 창이 있는 채로 (아래)
#   tool/last-tab-check_linux.sh cinnamon-real   # 실제 Cinnamon 세션 — 위와 같고 창 자리도 본다 (아래)
#
# 준비 (격리 runtime dir · HOME · XDG) 와 키 · 포인터 · 로그 함수는 `tool/key-tool-check_linux.sh` 것을
# 그대로 쓴다. 환경변수도 같다 (TILDAZ · TZKT_WORK · TZKT_APP). 사용자 세션을 건드리지 않는다.
#
# 숨긴 창은 `tildaz --toggle 0` 으로 다시 띄운다 — 전역 hotkey 가 부르는 것과 같은 길이다.
# 판정은 셋이다 — 앱 로그 (`[tab] last tab closed …` · `[toggle] hide`), 프로세스가 살아 있는가,
# 셸의 PID (닫기 전과 다르고, 닫힌 셸은 죽어 있어야 새 셸이다).
#
# `layer` 는 앱에 `SWAYSOCK` · `XDG_CURRENT_DESKTOP` 을 주지 않아 layer-shell 로 띄운다. 실제 sway 의
# 동작이 아니라 wlroots 의 layer-shell 경로 (Hyprland 와 같은 길) 를 보는 회차다.
#
# `kde` 는 headless 가 아니라 **지금의 KDE 세션**에 dev instance 9 창을 띄운다 (실기 — 시작 전에 알린다).
# KDE 의 본 창은 일반 창이라 (#932) 숨길 때 창을 없애고 보일 때 새로 만든다. `always_on_top = true` 면
# layer-shell 에 남고 KWin 에서는 unmap 으로 숨긴다 (#205) — 맨 끝의 K7 이 그 길을 본다.
# 같은 칸을 화면에 띄우지 않고 보려면 `tool/kde-toplevel-check_linux.sh lasttab` 을 쓴다. 합성 키는 보내지 않는다 —
# 셸은 파일 신호로 끝나는 스크립트이고, hotkey 는 KDE 단축키 서비스에 D-Bus (`invokeShortcut`) 로 누른다.
# 그래서 단축키로 닫는 칸은 없다 (그 칸은 `sway` · `layer` 가 본다). config · state · lock 은 격리 경로이고,
# KDE 에 등록한 단축키 (`shift+f11`) 는 끝날 때 지운다.
#
# `gnome` 은 `gnome-shell --headless` 를 격리 dconf · 자기 세션 버스로 띄우고 그 판의 확장을 켠다
# (`tool/zero-monitor-check/` 와 같은 준비 — 가상 모니터 · 키는 그쪽 `vmon_linux.py`). 화면에는 안 뜬다.
# GNOME · Cinnamon 은 확장이 창을 최소화 · 복원으로 토글해서, 앱도 창을 없애지 않고 최소화로 숨긴다.
# hotkey 는 확장이 잡는 `F1` 을 가상 키로 누르고, 창 상태는 셸에 직접 묻는다 (`--unsafe-mode` 의 Eval).
# `XDG_RUNTIME_DIR` 만 실제 것이라 dev instance 9 가 떠 있으면 시작하지 않는다.
#
# `gnome-real` 은 **지금의 GNOME 세션**에 dev instance 9 를 띄운다 (실기 — 시작 전에 알린다). nested 에는 다른
# 창이 없어서, 다른 창이 포커스를 가진 채 복원되는 경우는 여기서만 본다. 그 판의 dev 확장이 ACTIVE 여야 한다.
# 실제 dev config 폴더에 `config_9.toml` (`shift+f11`) 을 잠깐 두고, hotkey 는 uinput (`ukbd_linux.py`) 으로
# 누른다 — 확장이 등록에 성공했다고 적은 뒤에만 보낸다. 창 상태는 셸에 물을 수 없어서 (Eval 이 막혀 있다)
# 앱 로그의 `wl_keyboard enter` · `leave` 로 본다. 숨은 채 5 초 안에 셸이 또 끝나면 앱이 종료하는 것이
# 사양이라 (곧바로 끝나는 셸) 칸의 간격을 그보다 길게 뒀다.
#
# `cinnamon-real` 은 같은 칸을 **지금의 Cinnamon 세션**에서 돈다 (`cinnamon-wayland` 세션). 여기에 #880 의 칸을
# 더한다 — 앱이 layer-shell 이 아니라 일반 창으로 뜨는가, 셸이 그 창을 보는가, 창 자리가 config 대로인가.
# Cinnamon 은 `org.Cinnamon.Eval` 이 열려 있어서 창 상태 · 자리를 셸에 직접 묻는다.
#
# 못 보는 것 — 탭바의 `×`. 탭바는 탭이 둘 이상일 때만 보여서 `×` 로는 마지막 탭을 닫을 수 없다.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TZKT_LIB=1
# shellcheck disable=SC1091
. "$ROOT/tool/key-tool-check_linux.sh"

alive() { kill -0 "$WPID" 2>/dev/null; }
wait_gone() { local i; for i in $(seq 40); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.25; done; return 1; }
KIND=${1:-}
case "$KIND" in sway | layer | kde | gnome | gnome-inner | gnome-real | cinnamon-real) ;; *) sed -n 2,13p "$0"; exit 2 ;; esac

# ── gnome-real: 지금의 GNOME 세션 ───────────────────────────────────────────────────────────────────
if [ $KIND = gnome-real ] || [ $KIND = cinnamon-real ]; then
    if [ $KIND = gnome-real ]; then
        case "${XDG_CURRENT_DESKTOP:-}" in *GNOME*) ;; *) die "GNOME 세션이 아니다 (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-})" ;; esac
        gnome-extensions info $APP@tildaz.dev 2>/dev/null | grep -q ACTIVE || die "확장 $APP@tildaz.dev 가 ACTIVE 가 아니다 — install.sh 뒤 다시 로그인"
        DESK=$(gnome-shell --version)
    else
        case "${XDG_CURRENT_DESKTOP:-}" in *Cinnamon*) ;; *) die "Cinnamon 세션이 아니다 (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-})" ;; esac
        gsettings get org.cinnamon enabled-extensions | grep -q "$APP@tildaz.dev" || die "확장 $APP@tildaz.dev 가 켜져 있지 않다"
        DESK=$(cinnamon --version)
    fi
    ceval() { gdbus call --session --dest org.Cinnamon --object-path /org/Cinnamon --method org.Cinnamon.Eval "$1" 2>/dev/null | sed -n "s/.*'\"\(.*\)\"'.*/\1/p"; }
    CFG=${XDG_CONFIG_HOME:-$HOME/.config}/$APP; RUN=$XDG_RUNTIME_DIR/$APP/run
    LOG=${XDG_STATE_HOME:-$HOME/.local/state}/$APP/tildaz_9.log; FIFO=$XDG_RUNTIME_DIR/ukbd877.fifo
    [ -e $RUN/instance9.lock ] && die "dev instance 9 가 떠 있다"
    [ -e $CFG/config_9.toml ] && die "config_9.toml 이 이미 있다 — 지우고 다시"
    SHELL_PID0=$(pgrep -x gnome-shell | head -1); [ $KIND = cinnamon-real ] && SHELL_PID0=$(pgrep -x cinnamon | head -1)
    T=$WORK/$KIND; rm -rf $T; mkdir -p $T; PASS=0; FAIL=0; WPID=; ALLW=
    # config 는 이 판이 만든 완전한 템플릿에서 만든다. 평소 쓰는 config_0 을 복사하면 옛 키 · 빠진 키 때문에 시작
    # 안내가 떠서 hotkey 가 다 막힌다 (2026-12-09 첫 회차 — `hide skipped — a dialog is open`).
    env -i PATH="$PATH" HOME=$T/tpl XDG_CONFIG_HOME=$T/tpl/config XDG_DATA_HOME=$T/tpl/data XDG_STATE_HOME=$T/tpl/state \
        XDG_RUNTIME_DIR=$T/tpl/run timeout 10 "$TILDAZ" --instance 9 >/dev/null 2>&1
    TPL=$T/tpl/config/$APP/config_9.toml; [ -s $TPL ] || die "템플릿 config_9.toml 을 못 만들었다"
    systemd-inhibit --what=idle:sleep --mode=block sleep 300 & INH=$!
    python3 "$ROOT/tool/ukbd_linux.py" --fifo $FIFO > $T/ukbd.log 2>&1 & KB=$!
    greal_cleanup() {
        for w in $ALLW; do kill -TERM $w 2>/dev/null; done
        echo quit > $FIFO 2>/dev/null; sleep 0.5; kill $KB $INH 2>/dev/null
        cp $LOG $T/app.log 2>/dev/null
        rm -f $CFG/config_9.toml $RUN/instance9.* $FIFO $LOG
    }
    trap greal_cleanup EXIT
    echo "판: $TILDAZ · 경로: $KIND ($DESK) · 작업 폴더: $T"
    printf '#!/bin/sh\necho $$ >> %s/shells\nwhile [ ! -e %s/exit.req ]; do sleep 0.2; done\nrm -f %s/exit.req\n' $T $T $T > $T/sh.sh; chmod +x $T/sh.sh
    mkcfg() { sed -e 's|^hotkey .*|hotkey           = "shift+f11"|' -e "s|^shell .*|shell            = \"$T/sh.sh\"|" -e 's|^auto_start .*|auto_start       = false|' $TPL > $CFG/config_9.toml
      if grep -q '^on_last_tab_close' $CFG/config_9.toml; then sed -i "s|^on_last_tab_close .*|on_last_tab_close = \"$1\"|" $CFG/config_9.toml; else sed -i "0,/^hotkey/s||on_last_tab_close = \"$1\"\n&|" $CFG/config_9.toml; fi; }
    mkcfg hide; grep -E '^(hotkey|shell|on_last)' $CFG/config_9.toml
    rm -f $LOG; touch $LOG
    sleep 6   # uinput SETTLE + 확장이 config_9 를 읽어 등록
    start() { TILDAZ_VERBOSE=1 "$TILDAZ" --instance 9 "$@" > $T/app.out 2>&1 < /dev/null & WPID=$!; ALLW="$ALLW $WPID"; for _ in $(seq 40); do grep -q 'terminal window mapped' $LOG && break; sleep 0.25; done; sleep 2; }
    start
    echo "hotkey file: $(cat $RUN/instance9.hotkey 2>&1)"
    grep -q '^v1 ok' $RUN/instance9.hotkey 2>/dev/null || { echo "확장이 hotkey 를 등록하지 못했다 — 키를 보내지 않고 멈춘다"; grep -E 'extension|hotkey|fatal' $LOG | tail; exit 1; }
    mark() { MARK=$(wc -l < $LOG); }
    since() { tail -n +$((MARK+1)) $LOG; }
    cnt() { since | grep -c -E "$1"; }
    key() { echo "key shift+F11" > $FIFO; sleep 1.5; }
    shells() { wc -l < $T/shells 2>/dev/null || echo 0; }
    ENTER='wl_keyboard enter'; LEAVE='wl_keyboard leave'; MIN='asked the compositor to minimize'
    st() { echo "   [enter=$(cnt "$ENTER") leave=$(cnt "$LEAVE") min=$(cnt "$MIN") shells=$(shells) alive=$(alive && echo y || echo n)]"; }

    if [ $KIND = cinnamon-real ]; then
        grep -q 'shell objects (xdg)' $LOG && ! grep -q 'shell objects (layer-shell)' $LOG && ok "C1 일반 창 (xdg-shell) 으로 떴다 — layer-shell 을 쓰지 않는다 (#880)" || no "C1 layer-shell 로 떴다"
        # 셸이 보는 창의 자리 — "x y w h | 작업 영역 x y w h" (창이 있는 모니터)
        RECT=$(ceval "(() => { const w = global.get_window_actors().map(a => a.meta_window).find(w => (w.get_title() || '').startsWith('TildaZ-dev-9') || (w.get_title() || '') === 'TildaZ-9'); if (!w) return 'none'; const r = w.get_frame_rect(); const a = w.get_work_area_current_monitor(); return [r.x, r.y, r.width, r.height, a.x, a.y, a.width, a.height, w.is_above(), w.is_on_all_workspaces(), w.is_skip_taskbar()].join(' '); })()")
        echo "   창: $RECT"
        if [ "$RECT" = none ] || [ -z "$RECT" ]; then no "C2 셸이 창을 못 찾았다"; else
            ok "C2 셸이 창을 본다"
            set -- $RECT
            WP=$(sed -n 's/^width_percent *= *\([0-9]*\).*/\1/p' $CFG/config_9.toml); HP=$(sed -n 's/^height_percent *= *\([0-9]*\).*/\1/p' $CFG/config_9.toml)
            EW=$(( $7 * WP / 100 )); EH=$(( $8 * HP / 100 ))
            [ $(( $3 - EW )) -ge -2 ] && [ $(( $3 - EW )) -le 2 ] && [ $(( $4 - EH )) -ge -2 ] && [ $(( $4 - EH )) -le 2 ] && ok "C3 창 크기가 config 대로 ($3x$4 · 기대 ${EW}x${EH})" || no "C3 창 크기 $3x$4 · 기대 ${EW}x${EH}"
            [ $2 = $6 ] && [ $1 -ge $5 ] && [ $(( $1 + $3 )) -le $(( $5 + $7 )) ] && ok "C4 작업 영역 위쪽 가장자리에 붙어 있다 (x=$1 y=$2)" || no "C4 자리 x=$1 y=$2 · 작업 영역 $5,$6 $7x$8"
            [ "$9" = true ] && ok "C5 항상 위" || no "C5 항상 위가 아니다"
        fi
    fi
    # Cinnamon 은 백그라운드에서 띄운 창에 포커스를 주지 않는다 (확장이 첫 표시 때 활성화하지 않는다 — GNOME 확장은
    # 한다). 그 상태로는 뒤 칸의 `leave` 를 볼 수 없어서, hotkey 로 한 번 숨겼다 띄워 포커스를 준 뒤 시작한다.
    if [ $(grep -c "$ENTER" $LOG) = 0 ] && [ $KIND = cinnamon-real ]; then
        echo "   처음 뜰 때 포커스 없음 — hotkey 로 숨겼다 띄워 맞춘다"; key; key
    fi
    echo "R1 처음 떴다"; [ $(grep -c "$ENTER" $LOG) -ge 1 ] && ok "R1 창이 뜨고 포커스를 받았다" || no "R1 포커스 없음"
    mark; key; st; [ $(cnt "$LEAVE") -ge 1 ] && ok "R2 대조: hotkey 로 숨김 (leave)" || no "R2 leave 없음"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R3 대조: hotkey 로 보임 (enter)" || no "R3 enter 없음"
    mark; touch $T/exit.req; sleep 3; st
    [ $(cnt "$MIN") = 1 ] && ok "R4 셸이 끝나자 앱이 최소화를 요청" || no "R4 최소화 요청 수 $(cnt "$MIN")"
    [ $(cnt "$LEAVE") -ge 1 ] && ok "R4 포커스가 떠났다 (숨음)" || no "R4 leave 없음"
    [ $(shells) = 2 ] && alive && ok "R4 새 셸이 떴고 앱이 살아 있다" || no "R4 shells=$(shells)"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R5 hotkey 로 다시 떴다 — 다른 창이 포커스를 가진 상태에서 (enter)" || no "R5 enter 없음"
    mark; key; st; [ $(cnt "$LEAVE") -ge 1 ] && ok "R6 hotkey 로 다시 숨는다" || no "R6 leave 없음"
    mark; touch $T/exit.req; sleep 3; st
    [ $(shells) = 3 ] && alive && ok "R7 숨은 채 셸이 끝나도 새 셸 · 앱 생존" || no "R7 shells=$(shells)"
    [ $(cnt "$ENTER") = 0 ] && ok "R7 숨은 채 그대로 (enter 없음)" || no "R7 창이 떴다"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R8 hotkey 로 떴다" || no "R8 enter 없음"
    mark; touch $T/exit.req; sleep 3; st
    mark; ( "$TILDAZ" --toggle 9 >/dev/null 2>&1 ); sleep 1.5; st
    [ $(cnt 'show skipped') = 1 ] && [ $(cnt "$ENTER") = 0 ] && ok "R9 최소화 중 --toggle 은 건너뛴다" || no "R9 skipped=$(cnt 'show skipped') enter=$(cnt "$ENTER")"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R10 그 뒤 hotkey 로 떴다" || no "R10 enter 없음"
    mark; ( "$TILDAZ" --toggle 9 >/dev/null 2>&1 ); sleep 1.5; st
    [ $(cnt "$MIN") = 1 ] && ok "R11 보이는 중 --toggle 은 최소화로 숨긴다" || no "R11 min=$(cnt "$MIN")"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R12 hotkey 로 떴다" || no "R12 enter 없음"
    # 숨은 채 넉넉한 간격으로 두 번 더
    mark; touch $T/exit.req; sleep 6.5; touch $T/exit.req; sleep 6.5; touch $T/exit.req; sleep 3; st
    alive && [ $(shells) = 7 ] && ok "R13 숨은 채 6.5 초 간격으로 세 번 끝나도 생존 · 셸 7" || no "R13 shells=$(shells)"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "R14 hotkey 로 떴다" || no "R14 enter 없음"
    # 곧바로 끝나는 셸 — 숨은 채 새 셸이 바로 끝나면 되풀이하지 않고 종료
    mark; touch $T/exit.req; sleep 3; touch $T/exit.req; sleep 2; st
    alive && no "R14b 살아 있다" || ok "R14b 곧바로 끝나는 셸 — 종료"
    [ $(cnt 'quitting instead of retrying') = 1 ] && ok "R14b 가드 로그" || no "R14b 가드 로그 없음"
    # quit
    mkcfg quit; rm -f $T/shells; sleep 2; start
    mark; touch $T/exit.req; sleep 3
    alive && no "R15 quit 인데 살아 있다" || ok "R15 quit — 마지막 탭이 닫히면 종료"
    [ $(cnt "$MIN") = 0 ] && ok "R15 최소화 요청 없음" || no "R15 min=$(cnt "$MIN")"
    SHELLBIN=gnome-shell; [ $KIND = cinnamon-real ] && SHELLBIN=cinnamon; SHELL_PID_NOW=$(pgrep -x $SHELLBIN | head -1)
    [ -n "$SHELL_PID_NOW" ] && [ "$SHELL_PID_NOW" = "$SHELL_PID0" ] && ok "R16 셸 ($SHELLBIN) 이 그대로 살아 있다" || no "R16 셸이 죽었거나 다시 떴다"
    # #900 — 로그인 때만 숨긴다. 확장이 표식 (instance9.autostart) 을 읽고 지운다. 실제 셸은 Eval 이 막혀 있어서
    # 창 상태는 포커스로 본다 — 보이면 enter 가 leave 보다 많고, 숨긴 채 뜨면 둘이 같다.
    if grep -q '^auto_start_hidden' $CFG/config_9.toml; then sed -i 's|^auto_start_hidden .*|auto_start_hidden = true|' $CFG/config_9.toml
    else sed -i '0,/^hotkey/s||auto_start_hidden = true\n&|' $CFG/config_9.toml; fi
    MK=$RUN/instance9.autostart
    touch $MK; rm -f $T/shells; mark; start; st
    [ $(( $(cnt "$ENTER") - $(cnt "$LEAVE") )) -ge 1 ] && ok "Q1 남은 표식이 있어도 사람이 띄운 창은 보인다" || no "Q1 창이 숨었다"
    [ -e $MK ] && no "Q1 사람이 띄운 worker 가 표식을 남겼다" || ok "Q1 사람이 띄운 worker 는 표식을 지운다"
    touch $T/exit.req; wait_gone $WPID && ok "Q2 quit — 셸이 끝나면 앱이 끝난다" || no "Q2 앱이 남아 있다"
    rm -f $T/shells; mark; start --autostart; sleep 1; st
    [ $(cnt 'told the Shell extension that instance 9 started at login') = 1 ] && ok "Q3 자동 실행 — worker 가 확장에 알렸다" || no "Q3 알림 로그가 없다"
    [ $(cnt "$ENTER") = $(cnt "$LEAVE") ] && ok "Q3 자동 실행 — 확장이 숨긴 채 시작한다 (포커스 없음)" || no "Q3 창이 보인다"
    [ -e $MK ] && no "Q3 표식이 남았다" || ok "Q3 확장이 표식을 읽고 지웠다"
    mark; key; st; [ $(cnt "$ENTER") -ge 1 ] && ok "Q4 hotkey 로 처음 뜬다" || no "Q4 enter 없음"
    touch $T/exit.req; wait_gone $WPID && ok "Q4 처음 뜬 창의 셸이 끝나면 앱이 끝난다 (quit)" || no "Q4 앱이 남아 있다"
    result lasttab-$KIND; exit $?
fi

# ── gnome: nested gnome-shell --headless ────────────────────────────────────────────────────────────
G=$WORK/gnome
gcfg() { sed -i -e "s|^shell .*|shell            = \"$1\"|" -e "s|^on_last_tab_close .*|on_last_tab_close = \"$2\"|" $G/config/$APP/config_9.toml; }
if [ $KIND = gnome-inner ]; then
    # dbus-run-session 안. 환경 (HOME · XDG · 세션 버스) 은 바깥이 정했다.
    GLOG=$G/state/$APP/tildaz_9.log; F1=0xffbe; PASS=0; FAIL=0
    vm() {
        local seq; seq=$(date +%s%N)
        echo "$seq $*" > $G/ctl/cmd.tmp && mv $G/ctl/cmd.tmp $G/ctl/cmd
        local i; for i in $(seq 300); do
            [ -f $G/ctl/ack ] && [ "$(cut -d' ' -f1 $G/ctl/ack)" = "$seq" ] && { cut -d' ' -f2- $G/ctl/ack; return 0; }
            sleep 0.1
        done; echo vmon-timeout
    }
    # 셸이 보는 창 — `min` (최소화) · `shown` · `none` (창이 없다).
    win() {
        gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.gnome.Shell.Eval \
            "(() => { const w = global.display.list_all_windows().find(w => (w.get_title() || '').startsWith('TildaZ')); return w ? (w.minimized ? 'min' : 'shown') : 'none'; })()" 2>/dev/null \
            | sed -n "s/.*'\"\(.*\)\"'.*/\1/p"
    }
    gmark() { MARK=$(wc -l < $GLOG 2>/dev/null || echo 0); }
    gsince() { tail -n +$((MARK + 1)) $GLOG 2>/dev/null; }
    gwait() { local i; for i in $(seq 32); do gsince | grep -q "$1" && return 0; sleep 0.25; done; return 1; }
    shells() { wc -l < $G/shells 2>/dev/null || echo 0; }
    gstart() {
        gmark
        env WAYLAND_DISPLAY=$XDG_RUNTIME_DIR/wayland-tzlt TILDAZ_VERBOSE=1 "$TILDAZ" --instance 9 "$@" >/dev/null 2>$G/worker.err </dev/null &
        WPID=$!
    }
    gstop() { kill -TERM "$WPID" 2>/dev/null; wait_gone "$WPID"; }
    hotkey() { vm key $F1 >/dev/null; sleep 1.2; }

    gsettings set org.gnome.shell enabled-extensions "['$APP@tildaz.dev']"
    gsettings set org.gnome.shell disable-user-extensions false
    gsettings set org.gnome.shell welcome-dialog-last-shown-version "999999"
    gnome-shell --headless --unsafe-mode --wayland --no-x11 --wayland-display=wayland-tzlt > $G/shell.log 2>&1 &
    SHELL_PID=$!
    for _ in $(seq 60); do [ -S $XDG_RUNTIME_DIR/wayland-tzlt ] && break; sleep 0.25; done
    python3 $ROOT/tool/zero-monitor-check/vmon_linux.py $G/ctl > $G/vmon.log 2>&1 &
    VPID=$!
    sleep 2
    echo "monitors: $(vm start 1600x900)"; vm pointer 0 100 100 >/dev/null

    gstart
    for _ in $(seq 50); do grep -q "placed 9 on monitor" $G/shell.log && break; sleep 0.1; done
    sleep 1.5
    check "G0 확장이 창을 잡았다" "$(win)" shown
    hotkey; check "G0 대조 — hotkey 로 숨긴다" "$(win)" min
    hotkey; check "G0 대조 — hotkey 로 보인다" "$(win)" shown
    gmark; touch $G/exit.req
    if gwait 'last tab closed — opened a new shell, window hidden'; then ok "G1 셸이 끝나면 새 셸을 띄우고 창을 숨긴다"; else no "G1 숨김 로그가 없다"; fi
    sleep 0.5
    check "G1 창을 없애지 않고 최소화한다" "$(win) $(gsince | grep -c 'hide — asked the compositor to minimize')" "min 1"
    sleep 2.5
    if alive; then ok "G1 3 초 뒤에도 앱이 살아 있다"; else no "G1 앱이 끝났다"; fi
    check "G1 새 셸이 떴다" "$(shells)" 2
    hotkey; check "G2 hotkey 로 다시 뜬다" "$(win)" shown
    hotkey; check "G2 hotkey 로 숨긴다" "$(win)" min
    hotkey; check "G2 hotkey 로 또 뜬다 · 같은 셸" "$(win) $(shells)" "shown 2"
    # 보이는 채로 한 번 더 — 5 초 안이어도 창이 보이는 동안 닫은 것은 세지 않는다.
    gmark; touch $G/exit.req
    if gwait 'opened a new shell, window hidden'; then ok "G3 보이는 창에서 곧바로 또 끝나도 이어 간다"; else no "G3 이어 가지 않았다"; fi
    sleep 3
    if alive; then ok "G3 3 초 뒤에도 앱이 살아 있다"; else no "G3 앱이 끝났다"; fi
    hotkey; check "G3 hotkey 로 다시 뜬다" "$(win) $(shells)" "shown 3"
    # 스스로 숨긴 채 (5 초가 지난 뒤) 끝나면 숨긴 채로 이어 간다.
    gmark; touch $G/exit.req; gwait 'opened a new shell, window hidden'; sleep 5.5
    gmark; touch $G/exit.req
    if gwait 'opened a new shell, window was already hidden'; then ok "G4 숨은 채 끝나면 숨긴 채로 이어 간다"; else no "G4 숨은 채 이어 가지 않았다"; fi
    check "G4 창은 그대로 최소화" "$(win)" min
    hotkey; check "G4 hotkey 로 다시 뜬다" "$(win) $(shells)" "shown 5"
    # 스스로 숨긴 창에는 앱의 토글 (`--toggle`) 이 아무 일도 하지 않는다 — 되살리는 것은 확장이다.
    gmark; touch $G/exit.req; gwait 'opened a new shell, window hidden'; sleep 1
    gmark; "$TILDAZ" --toggle 9 >/dev/null 2>&1; sleep 1
    check "G4b 스스로 숨긴 창에 앱 토글 — 건너뛴다" "$(win) $(gsince | grep -c 'show skipped — the window is minimized')" "min 1"
    hotkey; check "G4b 그 뒤 hotkey 로 뜬다" "$(win)" shown
    gstop

    gcfg $G/sh.sh quit
    gstart; gwait 'Wayland terminal window mapped'; sleep 1.5; touch $G/exit.req
    if wait_gone $WPID; then ok "G5 quit 설정 — 셸이 끝나면 앱이 끝난다"; else no "G5 quit 설정 — 앱이 남아 있다"; fi
    check "G5 quit 설정 — 새 셸을 띄우지 않는다" "$(gsince | grep -c 'opened a new shell')" 0
    gstop

    gcfg /usr/bin/false hide
    gstart
    if wait_gone $WPID; then ok "G6 곧바로 끝나는 셸 — 되풀이하지 않고 앱이 끝난다"; else no "G6 곧바로 끝나는 셸 — 앱이 남아 있다"; fi
    check "G6 곧바로 끝나는 셸 — 한 번만 이어 갔다" "$(gsince | grep -c 'opened a new shell')" 1
    check "G6 곧바로 끝나는 셸 — 그만둔 이유를 남긴다" "$(gsince | grep -c 'quitting instead of retrying')" 1
    gstop

    # #900 — 숨김은 자동 실행 표식 (`instance9.autostart`) 이 있을 때만. 사람이 띄운 worker 는 남은 표식을 지운다.
    MK=$XDG_RUNTIME_DIR/$APP/run/instance9.autostart
    gcfg $G/sh.sh quit
    echo v1 > $MK
    gstart; gwait 'Wayland terminal window mapped'; sleep 1.5
    check "Q1 남은 표식이 있어도 사람이 띄운 창은 보인다" "$(win)" shown
    check "Q1 사람이 띄운 worker 는 표식을 지운다" "$([ -e $MK ] && echo left || echo gone)" gone
    gstop
    gstart --autostart; gwait 'Wayland terminal window mapped'; sleep 1.5
    check "Q3 자동 실행 — worker 가 확장에 알렸다" "$(gsince | grep -c 'told the Shell extension that instance 9 started at login')" 1
    check "Q3 자동 실행 — 확장이 최소화로 숨긴 채 시작한다" "$(win)" min
    check "Q3 확장이 표식을 읽고 지웠다" "$([ -e $MK ] && echo left || echo gone)" gone
    hotkey; check "Q4 hotkey 로 처음 뜬다" "$(win)" shown
    gmark; touch $G/exit.req
    if wait_gone $WPID; then ok "Q2 기본값 quit — 셸이 끝나면 앱이 끝난다"; else no "Q2 기본값 quit — 앱이 남아 있다"; fi
    gstop
    if kill -0 $SHELL_PID 2>/dev/null; then ok "G7 셸 (gnome-shell) 이 끝까지 살아 있다"; else no "G7 gnome-shell 이 죽었다"; fi
    vm quit >/dev/null
    kill -TERM $SHELL_PID 2>/dev/null; sleep 2; kill -KILL $SHELL_PID 2>/dev/null; kill $VPID 2>/dev/null; wait 2>/dev/null
    result lasttab-gnome; exit $?
fi
if [ $KIND = gnome ]; then
    for t in gnome-shell gst-launch-1.0 pw-link gsettings dbus-run-session; do command -v $t >/dev/null || die "없다: $t"; done
    RUN=${XDG_RUNTIME_DIR:?}/$APP/run
    [ -e $RUN/instance9.lock ] && die "dev instance 9 가 떠 있다 ($RUN/instance9.lock) — 내리고 다시"
    rm -rf $G; mkdir -p $G/config $G/data/gnome-shell/extensions/$APP@tildaz.dev $G/state $G/ctl $G/home $G/run; chmod 700 $G/run
    gcleanup() {
        rm -f $RUN/instance9.*
        ss -xlp 2>/dev/null | grep -q "wayland-tzlt " || rm -f $XDG_RUNTIME_DIR/wayland-tzlt $XDG_RUNTIME_DIR/wayland-tzlt.lock
    }
    trap gcleanup EXIT
    # 앱을 화면 없이 한 번 띄워 그 판의 확장 파일과 config_9 를 만든다. 셸은 시작할 때만 확장을 읽는다.
    env -i PATH="$PATH" HOME=$G/home XDG_CONFIG_HOME=$G/config XDG_DATA_HOME=$G/data XDG_STATE_HOME=$G/state \
        XDG_RUNTIME_DIR=$G/run XDG_CURRENT_DESKTOP=GNOME timeout 10 "$TILDAZ" --instance 9 >/dev/null 2>&1
    [ -s $G/data/gnome-shell/extensions/$APP@tildaz.dev/extension.js ] || die "확장 파일을 못 만들었다"
    [ -s $G/config/$APP/config_9.toml ] || die "config_9.toml 을 못 만들었다"
    rm -f $G/state/$APP/tildaz_9.log
    # 키 없이 끝낼 수 있는 셸 — 시작할 때 PID 를 적고, exit.req 가 생기면 끝난다.
    printf '#!/bin/sh\necho $$ >> %s/shells\nwhile [ ! -e %s/exit.req ]; do sleep 0.2; done\nrm -f %s/exit.req\n' $G $G $G > $G/sh.sh; chmod +x $G/sh.sh
    gcfg $G/sh.sh hide
    echo "판: $TILDAZ · 경로: gnome (nested $(gnome-shell --version)) · 작업 폴더: $G"
    env -u WAYLAND_DISPLAY -u DISPLAY -u SWAYSOCK -u HYPRLAND_INSTANCE_SIGNATURE -u DBUS_SESSION_BUS_ADDRESS \
        HOME=$G/home XDG_CONFIG_HOME=$G/config XDG_DATA_HOME=$G/data XDG_STATE_HOME=$G/state \
        XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_DESKTOP=gnome GSETTINGS_BACKEND=dconf TILDAZ="$TILDAZ" TZKT_WORK="$WORK" \
        timeout 220 dbus-run-session -- bash "$0" gnome-inner 2> $G/session.err
    exit $?
fi

# ── kde: 실제 KDE 세션 ──────────────────────────────────────────────────────────────────────────────
if [ $KIND = kde ]; then
    case "${XDG_CURRENT_DESKTOP:-}" in *KDE*) ;; *) die "KDE 세션이 아니다 (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-})" ;; esac
    K=$WORK/kde; KR=/run/user/$(id -u)/tzlt; COMP=${APP}.instance9
    KLOG=$K/state/$APP/tildaz_9.log; KCFG=$K/config/$APP/config_9.toml
    WL=${WAYLAND_DISPLAY:?}; case "$WL" in /*) ;; *) WL=$XDG_RUNTIME_DIR/$WL ;; esac
    rm -rf $K $KR; mkdir -p $K/home $K/config $K/state $K/data $K/cache; mkdir -m 700 -p $KR
    kmark() { MARK=$(wc -l < $KLOG 2>/dev/null || echo 0); }
    ksince() { tail -n +$((MARK + 1)) $KLOG 2>/dev/null; }
    kwait() { local i; for i in $(seq 32); do ksince | grep -q "$1" && return 0; sleep 0.25; done; return 1; }
    # 함수 (`kenv`) 를 `&` 로 띄우면 `$!` 가 앱이 아니라 감싼 셸이다 — 그 셸만 죽고 창이 남는다.
    kstart() {
        [ -e $KR/$APP/run/instance9.lock ] && pgrep -f "^$TILDAZ --instance 9" >/dev/null && die "앞 회차의 창이 남아 있다"
        kmark
        env HOME=$K/home XDG_CONFIG_HOME=$K/config XDG_STATE_HOME=$K/state XDG_DATA_HOME=$K/data XDG_CACHE_HOME=$K/cache \
            XDG_RUNTIME_DIR=$KR WAYLAND_DISPLAY=$WL TILDAZ_VERBOSE=1 "$TILDAZ" --instance 9 "$@" >/dev/null 2>$K/worker.err </dev/null &
        WPID=$!
    }
    kstop() { kill -TERM "$WPID" 2>/dev/null; wait_gone "$WPID" || die "창이 내려가지 않았다 (pid $WPID)"; }
    hotkey() { gdbus call --session --dest org.kde.kglobalaccel --object-path "/component/$(echo $COMP | tr '.-' '__')" \
        --method org.kde.kglobalaccel.Component.invokeShortcut "toggle-9" >/dev/null 2>&1; }
    shells() { wc -l < $K/shells 2>/dev/null || echo 0; }
    kcleanup() {
        kill -TERM "${WPID:-0}" 2>/dev/null
        gdbus call --session --dest org.kde.kglobalaccel --object-path /kglobalaccel \
            --method org.kde.KGlobalAccel.unregister "$COMP" "toggle-9" >/dev/null 2>&1
        rm -rf $KR
    }
    trap kcleanup EXIT
    # config 는 Wayland 없이 한 번 띄워 그 판의 기본값으로 만든다 (창이 안 뜨고 데스크톱에도 등록하지 않는다).
    env -i PATH="$PATH" HOME=$K/home XDG_CONFIG_HOME=$K/config XDG_STATE_HOME=$K/state XDG_DATA_HOME=$K/data \
        XDG_CACHE_HOME=$K/cache XDG_RUNTIME_DIR=$KR timeout 10 "$TILDAZ" --instance 9 >/dev/null 2>&1
    [ -s $KCFG ] || die "config_9.toml 을 못 만들었다"
    rm -f $KLOG; mkdir -p "$(dirname $KLOG)"; touch $KLOG
    # 키 없이 끝낼 수 있는 셸 — 시작할 때 PID 를 적고, exit.req 가 생기면 끝난다.
    printf '#!/bin/sh\necho $$ >> %s/shells\nwhile [ ! -e %s/exit.req ]; do sleep 0.2; done\nrm -f %s/exit.req\n' $K $K $K > $K/sh.sh; chmod +x $K/sh.sh
    # 기본 hotkey (dev 9 = F1) 는 평소 쓰는 릴리즈 instance 0 과 겹친다.
    sed -i -e 's|^hotkey .*|hotkey           = "shift+f11"|' -e "s|^shell .*|shell            = \"$K/sh.sh\"|" $KCFG
    PASS=0; FAIL=0
    echo "판: $TILDAZ · 경로: kde (실제 세션) · 작업 폴더: $K"

    check "Q1 새 config 의 auto_start_hidden 기본값은 true" "$(grep -c '^auto_start_hidden *= *true' $KCFG)" 1
    check "L0 새 config 의 기본값은 quit (#900)" "$(grep -c '^on_last_tab_close *= *"quit"' $KCFG)" 1

    kstart
    kwait 'Wayland terminal window mapped' || die "창이 뜨지 않았다 — $KLOG · $K/worker.err"
    sleep 1.5
    # 본 창의 종류 — plasmashell 이 "패널을 뺀 화면" 을 답하면 일반 창 (#932), 아니면 그 한 번만 layer-shell 이다.
    # 숨김은 어느 쪽이든 창을 없앤다 (다음에 보일 때 일반 창으로 뜰 기회를 준다).
    if gdbus call --session --dest org.kde.plasmashell --object-path /StrutManager \
        --method org.kde.PlasmaShell.StrutManager.availableScreenRect "" >/dev/null 2>&1; then
        check "K0 일반 창으로 떴다 (#932)" "$(grep -c 'placed toplevel geometry' $KLOG | sed 's/^[1-9].*/yes/')" yes
    else
        check "K0 layer-shell 로 떴다 (plasmashell 이 답하지 않는다)" "$(grep -c 'layer-surface configure' $KLOG | sed 's/^[1-9].*/yes/')" yes
    fi
    HIDE_LINE='hide — destroyed shell objects'; SHOW_LINE='show — recreated shell objects'
    check "K0 전역 hotkey 를 KDE 에 등록했다" "$(gdbus call --session --dest org.kde.kglobalaccel --object-path /kglobalaccel \
        --method org.kde.KGlobalAccel.allComponents | grep -c "/component/$(echo $COMP | tr '.-' '__')'")" 1
    check "Q1 사람이 띄운 실행은 숨기지 않는다" "$(ksince | grep -c 'auto_start_hidden — started at login')" 0
    touch $K/exit.req
    if wait_gone $WPID; then ok "Q2 기본값 quit — 셸이 끝나면 앱이 끝난다"; else no "Q2 기본값 quit — 앱이 남아 있다"; fi
    check "Q2 기본값 quit — 새 셸을 띄우지 않는다" "$(ksince | grep -c 'opened a new shell')" 0
    kstop
    # #900 — 기본값이 quit 이 됐다. 아래 K1~K4 는 hide 를 재므로 적고 다시 띄운다.
    sed -i 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' $KCFG
    rm -f $K/shells
    kstart
    kwait 'Wayland terminal window mapped' || die "창이 다시 뜨지 않았다 — $KLOG · $K/worker.err"
    sleep 1.5
    kmark; touch $K/exit.req
    if kwait 'last tab closed — opened a new shell, window hidden'; then ok "K1 셸이 끝나면 새 셸을 띄우고 창을 숨긴다"; else no "K1 숨김 로그가 없다"; fi
    sleep 0.5
    check "K1 숨김 길 (창을 없앤다)" "$(ksince | grep -c "$HIDE_LINE")" 1
    sleep 2.5
    if alive; then ok "K1 3 초 뒤에도 앱이 살아 있다"; else no "K1 앱이 끝났다"; fi
    check "K1 새 셸이 떴다" "$(shells)" 2
    kmark; hotkey
    if kwait "$SHOW_LINE"; then ok "K2 hotkey 로 다시 뜬다"; else no "K2 hotkey 로 다시 뜨지 않는다"; fi
    sleep 1
    check "K2 다시 뜬 뒤 그대로 같은 셸" "$(shells)" 2
    # 보이는 채로 한 번 더 — 5 초 안이어도 창이 보이는 동안 닫은 것은 세지 않는다.
    kmark; touch $K/exit.req
    if kwait 'opened a new shell, window hidden'; then ok "K3 보이는 창에서 곧바로 또 끝나도 이어 간다"; else no "K3 이어 가지 않았다"; fi
    sleep 3
    if alive; then ok "K3 3 초 뒤에도 앱이 살아 있다"; else no "K3 앱이 끝났다"; fi
    kmark; hotkey
    if kwait "$SHOW_LINE"; then ok "K3 hotkey 로 다시 뜬다"; else no "K3 hotkey 로 다시 뜨지 않는다"; fi
    sleep 1; kmark; hotkey; sleep 1
    check "K4 hotkey 로 숨긴다 (평소 토글)" "$(ksince | grep -c '\[toggle\] hide$')" 1
    # 숨은 채 (5 초가 지난 뒤) 끝나면 숨긴 채로 이어 간다.
    sleep 5; kmark; touch $K/exit.req
    if kwait 'opened a new shell, window was already hidden'; then ok "K4 숨은 채 끝나면 숨긴 채로 이어 간다"; else no "K4 숨은 채 이어 가지 않았다"; fi
    kmark; hotkey
    if kwait "$SHOW_LINE"; then ok "K4 hotkey 로 다시 뜬다"; else no "K4 hotkey 로 다시 뜨지 않는다"; fi
    sleep 1; kstop

    sed -i 's|^on_last_tab_close .*|on_last_tab_close = "quit"|' $KCFG
    kstart; kwait 'Wayland terminal window mapped'; sleep 1.5; touch $K/exit.req
    if wait_gone $WPID; then ok "K5 quit 설정 — 셸이 끝나면 앱이 끝난다"; else no "K5 quit 설정 — 앱이 남아 있다"; fi
    check "K5 quit 설정 — 새 셸을 띄우지 않는다" "$(ksince | grep -c 'opened a new shell')" 0
    kstop

    sed -i -e 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' -e 's|^shell .*|shell            = "/usr/bin/false"|' $KCFG
    kstart
    if wait_gone $WPID; then ok "K6 곧바로 끝나는 셸 — 되풀이하지 않고 앱이 끝난다"; else no "K6 곧바로 끝나는 셸 — 앱이 남아 있다"; fi
    check "K6 곧바로 끝나는 셸 — 한 번만 이어 갔다" "$(ksince | grep -c 'opened a new shell')" 1
    check "K6 곧바로 끝나는 셸 — 그만둔 이유를 남긴다" "$(ksince | grep -c 'quitting instead of retrying')" 1
    kstop

    # #900 — 로그인 자동 실행. launcher 를 부르지 않고 worker 를 `--autostart` 로 띄운다 — launcher 는 KDE 세션이면
    # 실제 세션의 dev 단축키 목록을 격리 config 의 번호로 맞춰 (`kglobalaccel.syncNumberedIdentities`) 사용자의 다른
    # dev 단축키를 지울 수 있다. launcher 가 `--autostart` 를 넘기는지는 `sway` · `layer` 가 본다.
    sed -i -e 's|^on_last_tab_close .*|on_last_tab_close = "quit"|' -e "s|^shell .*|shell            = \"$K/sh.sh\"|" $KCFG
    kstart --autostart
    if kwait 'auto_start_hidden — started at login'; then ok "Q3 자동 실행은 숨긴 채 시작한다"; else no "Q3 숨김 로그가 없다"; fi
    sleep 2
    check "Q3 창을 만들지 않았다" "$(ksince | grep -c 'Wayland terminal window mapped')" 0
    kmark; hotkey
    if kwait 'show — first window (auto_start_hidden)'; then ok "Q4 hotkey 로 처음 뜬다"; else no "Q4 hotkey 로 뜨지 않는다"; fi
    sleep 1; touch $K/exit.req
    if wait_gone $WPID; then ok "Q4 처음 뜬 창의 셸이 끝나면 앱이 끝난다 (quit)"; else no "Q4 앱이 남아 있다"; fi
    kstop

    # 늘 위 설정 — layer-shell 에 남는다. KWin 은 그 창을 unmap 으로 숨긴다 (#205 — 창을 다시 만들면 느리다).
    sed -i 's|^always_on_top .*|always_on_top    = true|' $KCFG
    rm -f $K/exit.req
    kstart
    kwait 'Wayland terminal window mapped' || die "창이 뜨지 않았다 (always_on_top) — $KLOG · $K/worker.err"
    sleep 1.5
    check "K7 늘 위 설정 — layer-shell 로 뜬다" "$(ksince | grep -c 'layer-surface configure' | sed 's/^[1-9].*/yes/')" yes
    check "K7 늘 위 설정 — 일반 창이 아니다" "$(ksince | grep -c 'placed toplevel geometry')" 0
    kmark; hotkey; sleep 1
    check "K7 숨김 길 (unmap)" "$(ksince | grep -c 'hide — unmapped shell objects')" 1
    kmark; hotkey
    if kwait 'show — remapped shell objects'; then ok "K7 hotkey 로 다시 뜬다 (remap)"; else no "K7 hotkey 로 다시 뜨지 않는다"; fi
    sleep 1; kstop
    result lasttab-kde; exit $?
fi

# 앱을 띄우는 환경. layer 는 sway 를 알아보지 못하게 한다.
# `exec` 로 바꿔 탄다 — `app … &` 의 `$!` 가 앱의 PID 여야 한다. 기다리는 호출은 `( app … )` 로 감싼다.
app() {
    if [ $KIND = layer ]; then exec env -u SWAYSOCK -u XDG_CURRENT_DESKTOP TILDAZ_VERBOSE=1 "$TILDAZ" "$@"
    else exec env TILDAZ_VERBOSE=1 "$TILDAZ" "$@"; fi
}
# 창 안을 눌러 키보드 포커스를 잡는다. layer 창은 sway 트리에 없다 — 기본 배치 (위 · 폭 50 % · 오른쪽) 의 가운데.
focus_click() {
    if [ $KIND = sway ]; then win_rect || return 1; ptr "move $((WX + WW / 2)) $((WY + WH / 2))"
    else ptr "move $((OUTW * 3 / 4)) $((OUTH / 2))"; fi
    sleep 0.2; ptr "click left"; sleep 0.4
}
# 셸의 PID. 키가 셸에 닿지 않으면 빈 글자다.
shell_pid() {
    rm -f $R/q; snd "type echo \$\$>$R/q" "key Return"
    local i; for i in $(seq 24); do [ -s $R/q ] && break; sleep 0.25; done
    cat $R/q 2>/dev/null
}
# $1 `keep` 이면 있는 config 를 그대로 쓴다.
lt_start() {
    kill_tz
    [ "${1:-}" = keep ] || rm -f $CFGDIR/config_0.toml
    mkdir -p "$(dirname $LOG)"; touch $LOG; mark
    app --instance 0 >/dev/null 2>$OUT/worker.err </dev/null &
    WPID=$!
    wait_log 'Wayland terminal window mapped' || return 1
    sleep 1.5
    ptr "move 0 0" "move $((OUTW - 1)) $((OUTH - 1))"
    focus_click
}
show_again() {
    mark; ( app --toggle 0 ) >/dev/null 2>&1
    wait_log '\[toggle\] show' || return 1
    sleep 1; focus_click
}
# 창이 화면에 보이는가 — 캡처에 앱의 배경이 아닌 것이 있는지가 아니라 sway 트리 · 로그로 본다.
hidden_now() {
    if [ $KIND = sway ]; then
        swaymsg -t get_tree | python3 -c "
import json, sys
def walk(n, scratch):
    scratch = scratch or n.get('name') == '__i3_scratch'
    if str(n.get('app_id') or '').startswith('tildaz') and n.get('pid'):
        print('yes' if scratch else 'no'); sys.exit(0)
    for c in n.get('nodes', []) + n.get('floating_nodes', []): walk(c, scratch)
walk(json.load(sys.stdin), False); print('none')"
    else
        if since | grep -q 'hide — destroyed shell objects'; then echo yes; else echo no; fi
    fi
}
# $1 칸 이름 · $2 닫기 전 셸의 PID. 숨김 → 살아 있음 → 다시 띄우면 새 셸.
expect_hidden_then_new_shell() {
    if wait_log 'last tab closed — opened a new shell, window hidden'; then ok "$1 — 새 셸을 띄우고 창을 숨긴다"
    else no "$1 — 숨김 로그가 없다"; fi
    sleep 0.5
    check "$1 — 창을 한 번 숨겼다" "$(since | grep -c '\[toggle\] hide$')" 1
    check "$1 — 창이 화면에 없다" "$(hidden_now)" yes
    # 닫힌 셸의 종료 알림은 뒤늦게 온다. 그 뒤에도 새 셸과 앱이 남아야 한다 (알림이 탭 주소로 오던 결함).
    sleep 2.5
    if alive; then ok "$1 — 3 초 뒤에도 앱이 살아 있다"; else no "$1 — 앱이 끝났다"; return 1; fi
    check "$1 — 이어 간 뒤 종료로 가지 않았다" "$(since | grep -c 'last tab exited\|quitting instead')" 0
    if show_again; then ok "$1 — 토글로 다시 뜬다"; else no "$1 — 토글로 다시 뜨지 않는다"; return 1; fi
    local p; p=$(shell_pid)
    if [ -z "$p" ]; then no "$1 — 다시 뜬 창의 셸에 키가 닿지 않는다"
    elif [ "$p" = "$2" ]; then no "$1 — 새 셸이 아니다 (PID $p 그대로)"
    elif kill -0 "$2" 2>/dev/null; then no "$1 — 닫은 셸 (PID $2) 이 살아 있다"
    else ok "$1 — 새 셸이다 (PID $2 → $p)"; fi
}

env_sway; OUT=$WORK/lasttab-$KIND; rm -rf $OUT; mkdir -p $OUT; PASS=0; FAIL=0
echo "판: $TILDAZ · 경로: $KIND · 작업 폴더: $WORK"

lt_start || die "worker 가 뜨지 않았다 — $LOG · $OUT/worker.err"
P0=$(shell_pid); [ -n "$P0" ] || die "가상 키보드가 앱에 닿지 않는다 — $WORK/vkbd.log"
check "L0 새 config 의 기본값은 quit (#900)" "$(grep -c '^on_last_tab_close = "quit"' $CFGDIR/config_0.toml)" 1
check "L0 새 config 맨 위가 Key Identifier Tool 을 안내한다 (#879)" "$(head -3 $CFGDIR/config_0.toml | grep -c 'Key Identifier Tool')" 1
if [ $KIND = layer ]; then check "L0 layer-shell 로 떴다" "$(grep -c 'layer-surface configure' $LOG | sed 's/^[1-9].*/yes/')" yes
else check "L0 sway 경로로 떴다" "$(hidden_now)" no; fi
# #900 — 기본값이 quit 이 됐다. 아래 L1~L4 는 hide 를 재므로 적고 다시 띄운다.
sed -i 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' $CFGDIR/config_0.toml
lt_start keep || die "worker 가 다시 뜨지 않았다 — $LOG · $OUT/worker.err"
P0=$(shell_pid); [ -n "$P0" ] || die "다시 띄운 뒤 가상 키보드가 앱에 닿지 않는다 — $WORK/vkbd.log"

# 대조 — 탭이 둘이면 하나를 끝내도 숨기지 않는다.
snd "key ctrl+shift+t"; sleep 2.5; mark
snd "type exit" "key Return"; sleep 2
check "L1 탭이 둘일 때 exit — 숨기지 않는다" "$(since | grep -c 'last tab closed\|\[toggle\] hide$')" 0
check "L1 탭이 둘일 때 exit — 처음 셸로 돌아온다" "$(shell_pid)" "$P0"

mark; snd "type exit" "key Return"
expect_hidden_then_new_shell "L2 셸에서 exit" "$P0"
if alive; then
    P=$(shell_pid); mark; snd "key ctrl+shift+w"
    expect_hidden_then_new_shell "L3 탭 닫기 단축키 (Ctrl+Shift+W)" "$P"
fi
if alive; then
    P=$(shell_pid); mark; snd "key ctrl+shift+x"
    expect_hidden_then_new_shell "L4 pane 닫기 단축키 (Ctrl+Shift+X)" "$P"
fi
# 숨은 창을 띄웠다 숨겼다 해도 같은 셸이 남는다.
if alive; then
    P=$(shell_pid); mark; ( app --toggle 0 ) >/dev/null 2>&1; sleep 1
    check "L4b 토글로 숨긴다" "$(hidden_now)" yes
    if show_again; then check "L4b 다시 띄우면 같은 셸" "$(shell_pid)" "$P"; else no "L4b 다시 뜨지 않는다"; fi
fi
grim $OUT/after.png 2>/dev/null
kill_tz

# quit 설정 — 예전처럼 끝난다.
sed -i 's|^on_last_tab_close .*|on_last_tab_close = "quit"|' $CFGDIR/config_0.toml
if lt_start keep; then
    mark; snd "type exit" "key Return"
    if wait_gone $WPID; then ok "L5 quit 설정 — exit 로 앱이 끝난다"; else no "L5 quit 설정 — 앱이 남아 있다"; fi
    check "L5 quit 설정 — 새 셸을 띄우지 않는다" "$(since | grep -c 'opened a new shell')" 0
else no "L5 quit 설정 — worker 가 뜨지 않았다"; fi
kill_tz

# 셸이 뜨자마자 끝나는 경우 — 한 번 이어 간 뒤, 숨긴 채 또 끝나면 그만둔다.
sed -i -e 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' -e 's|^shell .*|shell            = "/usr/bin/false"|' $CFGDIR/config_0.toml
mark
app --instance 0 >/dev/null 2>$OUT/false.err </dev/null &
WPID=$!
if wait_gone $WPID; then ok "L6 곧바로 끝나는 셸 — 되풀이하지 않고 앱이 끝난다"; else no "L6 곧바로 끝나는 셸 — 앱이 남아 있다"; fi
check "L6 곧바로 끝나는 셸 — 한 번만 이어 갔다" "$(since | grep -c 'opened a new shell')" 1
check "L6 곧바로 끝나는 셸 — 그만둔 이유를 남긴다" "$(since | grep -c 'quitting instead of retrying')" 1
kill_tz

# `-e` 실행 — 설정과 무관하게 끝난다 (측정 · 검사 도구가 프로세스 종료를 기다린다).
printf '#!/bin/sh\nsleep 3\n' > $WORK/short.sh; chmod +x $WORK/short.sh
sed -i 's|^shell .*|shell            = "/bin/bash"|' $CFGDIR/config_0.toml
app --instance 0 -e $WORK/short.sh >/dev/null 2>$OUT/e.err </dev/null &
WPID=$!
sleep 1.5
if alive; then ok "L7 -e 실행 — 떴다"; else no "L7 -e 실행 — 뜨지 않았다"; fi
if wait_gone $WPID; then ok "L7 -e 실행 — 프로그램이 끝나면 앱도 끝난다"; else no "L7 -e 실행 — 앱이 남아 있다"; fi
kill_tz

# ── #900 — 새 기본값 · 자동 실행만 숨김 · 메뉴의 Quit TildaZ ──────────────────────────────────────────
# 새 config (사람이 띄운 실행) — 숨지 않고, 기본값 quit 이라 exit 로 끝난다.
if lt_start; then
    check "Q1 새 config 의 auto_start_hidden 기본값은 true" "$(grep -c '^auto_start_hidden *= *true' $CFGDIR/config_0.toml)" 1
    check "Q1 사람이 띄운 실행은 숨기지 않는다" "$(since | grep -c 'auto_start_hidden — started at login')" 0
    mark; snd "type exit" "key Return"
    if wait_gone $WPID; then ok "Q2 기본값 quit — exit 로 앱이 끝난다"; else no "Q2 기본값 quit — 앱이 남아 있다"; fi
    check "Q2 기본값 quit — 새 셸을 띄우지 않는다" "$(since | grep -c 'opened a new shell')" 0
else no "Q1 worker 가 뜨지 않았다"; fi
kill_tz

# 로그인 자동 실행 — launcher 를 `--autostart` 로 부른다. dev 판은 auto_start 기본이 false 라 켠다
# (launcher 는 auto_start 가 꺼진 config 를 자동 실행으로 띄우지 않는다).
sed -i 's|^auto_start .*|auto_start        = true|' $CFGDIR/config_0.toml
mark
( app --autostart ) >/dev/null 2>$OUT/launcher.err </dev/null
WPID=$(for p in $(mine "$(basename "$TILDAZ")"); do tr '\0' ' ' < /proc/$p/cmdline | grep -q -- '--instance 0' && echo $p; done | head -1)
if [ -n "$WPID" ]; then
    sleep 2
    check "Q3 launcher 가 worker 에 --autostart 를 넘긴다" "$(tr '\0' ' ' < /proc/$WPID/cmdline | grep -c -- '--autostart')" 1
    if [ $KIND = sway ]; then
        check "Q3 자동 실행은 숨긴 채 시작한다" "$(since | grep -c 'auto_start_hidden — started at login')" 1
        check "Q3 창을 만들지 않았다" "$(hidden_now)" none
        if show_again; then ok "Q4 토글로 처음 뜬다"; else no "Q4 토글로 뜨지 않는다"; fi
        check "Q4 처음 뜬 창이 화면에 있다" "$(hidden_now)" no
    else
        # layer 회차에는 hotkey 경로가 없다 — 숨기면 띄울 길이 없어서 보이게 시작한다.
        check "Q3 hotkey 경로가 없으면 숨기지 않는다" "$(since | grep -c 'auto_start_hidden ignored — no hotkey path')" 1
        check "Q3 창이 떴다" "$(since | grep -c 'Wayland terminal window mapped')" 1
        sleep 0.5; focus_click
    fi
    if [ -n "$(shell_pid)" ]; then ok "Q4 처음 뜬 창의 셸에 키가 닿는다"; else no "Q4 셸에 키가 닿지 않는다"; fi
    # 메뉴의 Quit TildaZ — 맨 아래 항목이다 (End). `⋯` 는 탭이 하나여도 떠 있다 (#329). 탭을 둘로 만드는 것은 종료 확인 창을 보려는 것이다 (#900).
    two_tabs
    if [ $KIND = sway ]; then win_rect; else WX=$((OUTW / 2)); WY=0; WW=$((OUTW / 2)); fi
    ptr "move $((WX + WW - 13)) $((WY + 14))"; sleep 0.3; ptr "click left"; sleep 0.8
    grim $OUT/menu.png 2>/dev/null
    mark; snd "key end" "key Return"; sleep 1
    if alive && since | grep -q '\[dialog\] open confirm'; then ok "Q5 메뉴 Quit — 종료 확인을 묻는다"; else no "Q5 메뉴 Quit — 확인 창이 없다 (alive=$(alive && echo y || echo n))"; fi
    grim $OUT/confirm.png 2>/dev/null
    snd "key Return"
    if wait_gone $WPID; then ok "Q5 메뉴 Quit — 확인하면 앱이 끝난다"; else no "Q5 메뉴 Quit — 앱이 남아 있다"; fi
    check "Q5 확인 결과가 OK" "$(since | grep -c 'confirm result=OK')" 1
else
    no "Q3 자동 실행 — worker 가 뜨지 않았다 ($OUT/launcher.err)"
fi
kill_tz
result "lasttab-$KIND"
