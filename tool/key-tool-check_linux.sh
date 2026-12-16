#!/bin/bash
# #869 · #870 — Key Identifier Tool 과 다이얼로그의 입력기를 headless sway 안에서 합성 키로 재는 도구.
# Windows 판 (`tool/key-tool-check_windows.ps1`) 의 짝이다. 쓰는 법과 함정은 AGENTS.md 의
# `# Linux — headless sway …` 절에 있다.
#
#   tool/key-tool-check_linux.sh up [--no-ime]   # headless sway + 가상 키보드 · 포인터 + 격리 fcitx5 (한 번)
#   tool/key-tool-check_linux.sh key             # `tildaz --key` — 창 하나 · stdout · 수식키 · 쓸 수 없는 키
#   tool/key-tool-check_linux.sh menu            # `⋯` 메뉴 → 도구 · 마우스 Copy · Close · 클립보드 · 전역 hotkey 가 멈추는지
#   tool/key-tool-check_linux.sh newinst         # 새 인스턴스 창이 예전과 같은지
#   tool/key-tool-check_linux.sh ime             # 한글 모드 — 도구 · 종료 확인 창 · 검색바 (#870)
#   tool/key-tool-check_linux.sh all             # 위 넷
#   tool/key-tool-check_linux.sh down            # 앱 · fcitx5 · 가상 장치 · sway 정리
#
# 환경변수: TILDAZ (기본 zig-out/bin/tildaz — 다른 판을 견줄 때 그 판의 바이너리) ·
#           TZKT_WORK (작업 폴더 · 기본 ${TMPDIR:-/tmp}/tildaz-keytool) ·
#           TZKT_APP (config · state 폴더 이름 · 기본 tildaz-dev — 릴리즈 판을 잴 때만 tildaz).
#
# **판정은 앱의 자세한 로그 한 줄로 한다.** Windows 는 캡처 창이 표준 컨트롤이라 밖에서 글자를 읽지만
# Linux 는 창을 직접 그린다. 앱이 `TILDAZ_VERBOSE` 에서 `[dialog] prompt state field="…" kind=… status="…"
# tone=… accept=…` 를 남기고 (`log.logPromptState`), 이 도구는 그 줄을 읽는다. 캡처 (`grim`) 는 눈으로 볼
# 증거로 `$TZKT_WORK/<모드>/` 에 남긴다.
#
# 사용자 세션을 건드리지 않는다: 격리 runtime dir · 격리 HOME · 격리 XDG (config · state · data · cache) ·
# 격리 D-Bus 의 fcitx5 (config 는 사본). 가상 키는 headless sway 로만 간다.
# 결과 줄은 `PASS <칸>` · `FAIL <칸>` 이고 끝에 `RESULT <모드>: 통과 N · 실패 M` 을 낸다.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TILDAZ=${TILDAZ:-$ROOT/zig-out/bin/tildaz}
WORK=${TZKT_WORK:-${TMPDIR:-/tmp}/tildaz-keytool}
# ⚠️ sway 의 IPC 소켓 경로는 sun_path (108 바이트) 를 넘으면 세그폴트 — runtime dir 은 짧게.
R=/run/user/$(id -u)/tzkt
FIFO=$R/vkbd.fifo
PFIFO=$R/vptr.fifo
HOMEDIR=$WORK/home
XDG=$WORK/xdg
APP=${TZKT_APP:-tildaz-dev}
LOG=$XDG/state/$APP/tildaz_0.log
CFGDIR=$XDG/config/$APP
OUTW=1600
OUTH=1000

PASS=0
FAIL=0

die() { echo "$*" >&2; exit 1; }
[ -x "$TILDAZ" ] || die "빌드가 없다: $TILDAZ  (zig build)"

env_sway() {
    # HOME 까지 돌린다 — XDG_CONFIG_HOME 만 돌리면 launcher 가 실제 홈의 자동 시작 · desktop 항목을 건드린다.
    export HOME=$HOMEDIR XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=wayland-1 XDG_CURRENT_DESKTOP=sway
    export XDG_CONFIG_HOME=$XDG/config XDG_STATE_HOME=$XDG/state XDG_DATA_HOME=$XDG/data XDG_CACHE_HOME=$XDG/cache
    SWAYSOCK=$(ls $R/sway-ipc.*.sock 2>/dev/null | head -1); export SWAYSOCK
    unset HYPRLAND_INSTANCE_SIGNATURE DBUS_SESSION_BUS_ADDRESS
    [ -S "$R/wayland-1" ] || die "headless sway 가 없다 — 먼저 'up'"
}
snd() { for a in "$@"; do printf '%s\n' "$a" > $FIFO; done; }
ptr() { for a in "$@"; do printf '%s\n' "$a" > $PFIFO; done; }
fx() { env DBUS_SESSION_BUS_ADDRESS="$(cat $WORK/fx/addr)" fcitx5-remote "$@"; }
have_ime() { [ -f $WORK/fx/addr ] && fx >/dev/null 2>&1; }
# 이 runtime dir 에서 뜬 것만 잡는다 — 사용자의 TildaZ · fcitx5 와 절대 겹치지 않는다.
mine() { for p in $(pgrep -x "$1"); do grep -qz "XDG_RUNTIME_DIR=$R" /proc/$p/environ 2>/dev/null && echo $p; done; }
kill_tz() { for p in $(mine "$(basename "$TILDAZ")"); do kill -TERM $p 2>/dev/null; done; sleep 1; }

ok() { PASS=$((PASS + 1)); echo "PASS $1"; }
no() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 — 기대 [$3] 실제 [$2]"; fi; }   # $1 칸 $2 실제 $3 기대
result() { echo "RESULT $1: 통과 $PASS · 실패 $FAIL"; [ $FAIL = 0 ]; }

# ── 로그 읽기 ───────────────────────────────────────────────────────────────────────────────────────
MARK=0
mark() { MARK=$(wc -l < $LOG 2>/dev/null || echo 0); }
since() { tail -n +$((MARK + 1)) $LOG 2>/dev/null; }
# 캡처 창의 마지막 상태 줄 (mark 뒤). 없으면 빈 글자.
state() { since | grep '\[dialog\] prompt state ' | tail -1 | sed 's/.*prompt state //'; }
states() { since | grep -c '\[dialog\] prompt state '; }
# `field="…" kind=… status="…" tone=… accept=…` 에서 한 칸을 뽑는다.
sfield() { state | sed -n 's/^field="\(.*\)" kind=.*/\1/p'; }
skind() { state | sed -n 's/.*" kind=\([a-z]*\) status=.*/\1/p'; }
sstatus() { state | sed -n 's/.* status="\(.*\)" tone=.*/\1/p'; }
stone() { state | sed -n 's/.*" tone=\([a-z]*\) accept=.*/\1/p'; }
saccept() { state | sed -n 's/.* accept=\([a-z]*\)$/\1/p'; }
# $1 칸  $2 field  $3 kind  $4 accept  $5 tone (- 는 안 봄)  $6 status 의 앞 글자 (없으면 빈 상태 줄)
want() {
    local got="field=[$(sfield)] kind=$(skind) accept=$(saccept)" exp="field=[$2] kind=$3 accept=$4"
    if [ "$5" != - ]; then got="$got tone=$(stone)"; exp="$exp tone=$5"; fi
    local st; st=$(sstatus)
    case "$st" in "${6:-}"*) [ -n "${6:-}" ] || [ -z "$st" ] || got="$got status=[$st]" ;; *) got="$got status=[$st]" ;; esac
    check "$1" "$got" "$exp"
}
shot() { grim "$OUT/$1.png" 2>/dev/null; }
# #919 — 기본 단축키는 쓰임 줄이 붙는다 (`TildaZ 0: new_tab`). 도구는 config 파일이 있는 인스턴스만 보므로
# config_0 이 없으면 줄이 없다. $1 칸 $2 이름 $3 config 이름 (액션 · hotkey).
wu() {
    if [ -f $CFGDIR/config_0.toml ]; then want "$1 · 쓰임 줄 (#919)" "$2" name true notice "TildaZ 0: $3"
    else want "$1" "$2" name true -; fi
}
wait_log() {   # $1 패턴 — mark 뒤에 그 줄이 나올 때까지 최대 8 초
    local i; for i in $(seq 32); do since | grep -q "$1" && return 0; sleep 0.25; done; return 1
}

MOD_HINT="Now press another key."
UNUSABLE="This key cannot be used as a shortcut."

# ── 준비 · 정리 ─────────────────────────────────────────────────────────────────────────────────────
cmd_up() {
    local ime=1; [ "${1:-}" = --no-ime ] && ime=0
    mkdir -m 700 -p $R; mkdir -p $WORK $HOMEDIR $CFGDIR $XDG/state $XDG/data $XDG/cache
    # config 는 복사하지 않는다 — 앱이 첫 실행에 기본값으로 만든다 (dev 판 hotkey `F10`. `--autostart` 없이 띄우니 `auto_start_hidden` 이 켜져 있어도 보인다 — #900).
    # 사용자 config 를 복사하면 그쪽의 창 크기 같은 값이 따라와 회차가 사용자 설정에 달라진다.
    if [ ! -S $R/wayland-1 ]; then
        printf 'output HEADLESS-1 resolution %dx%d\ndefault_border none\nfocus_follows_mouse no\n' $OUTW $OUTH > $WORK/sway.conf
        env -u XDG_CURRENT_DESKTOP -u HYPRLAND_INSTANCE_SIGNATURE -u SWAYSOCK -u DBUS_SESSION_BUS_ADDRESS \
            XDG_RUNTIME_DIR=$R WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 \
            setsid nohup timeout 7200 sway -c $WORK/sway.conf >$WORK/sway.log 2>&1 </dev/null &
        sleep 2; [ -S $R/wayland-1 ] || die "sway 가 뜨지 않았다 — $WORK/sway.log"
        echo "sway: headless ${OUTW}x${OUTH} · $R/wayland-1 (timeout 2 h)"
    fi
    env_sway
    if ! pgrep -f "vkbd_linux.py --fifo $FIFO" >/dev/null; then
        rm -f $FIFO $PFIFO
        # 포인터를 앱보다 먼저 꽂는다. 가상 장치는 한 번 꽂고 유지한다 (다시 꽂으면 enter 가 안 온다).
        setsid nohup python3 $ROOT/tool/vkbd_linux.py --fifo $FIFO >$WORK/vkbd.log 2>&1 </dev/null &
        setsid nohup python3 $ROOT/tool/vptr_linux.py --fifo $PFIFO >$WORK/vptr.log 2>&1 </dev/null &
        sleep 1.5; head -1 $WORK/vkbd.log; head -1 $WORK/vptr.log
    fi
    [ $ime = 1 ] || return 0
    have_ime && { echo "fcitx5: 이미 떠 있다"; return 0; }
    if ! command -v fcitx5 >/dev/null || [ ! -d "$REAL_HOME/.config/fcitx5" ]; then
        echo "fcitx5 없음 — ime 모드는 건너뛴다"; return 0
    fi
    # 격리 fcitx5 — D-Bus 도 config 도 따로. fcitx5 는 끝날 때 profile 을 덮어쓰니 (AGENTS.md) 사본을 쓴다.
    mkdir -p $WORK/fx/config $WORK/fx/data; rm -rf $WORK/fx/config/fcitx5; cp -r "$REAL_HOME/.config/fcitx5" $WORK/fx/config/
    dbus-daemon --session --fork --print-address=3 --print-pid=4 3>$WORK/fx/addr 4>$WORK/fx/pid
    env -u DISPLAY -u XDG_CURRENT_DESKTOP DBUS_SESSION_BUS_ADDRESS="$(cat $WORK/fx/addr)" \
        XDG_CONFIG_HOME=$WORK/fx/config XDG_DATA_HOME=$WORK/fx/data XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=wayland-1 \
        setsid nohup fcitx5 --disable=kimpanel,notificationitem,dbusfrontend,xim,ibusfrontend \
        >$WORK/fx/fcitx5.log 2>&1 </dev/null &
    sleep 3
    if have_ime && grep -q 'Loaded addon hangul' $WORK/fx/fcitx5.log; then echo "fcitx5: 격리 · hangul"
    else echo "fcitx5 가 hangul 로 안 떴다 — ime 모드는 건너뛴다 ($WORK/fx/fcitx5.log)"; fi
}

cmd_down() {
    [ -S $R/wayland-1 ] && env_sway
    kill_tz
    for p in $(mine fcitx5); do kill -TERM $p; done
    [ -f $WORK/fx/pid ] && kill -TERM "$(cat $WORK/fx/pid)" 2>/dev/null
    rm -f $WORK/fx/addr $WORK/fx/pid
    [ -p $FIFO ] && echo quit > $FIFO
    [ -p $PFIFO ] && echo quit > $PFIFO
    sleep 0.5
    [ -n "${SWAYSOCK:-}" ] && swaymsg exit >/dev/null 2>&1
    sleep 1; rm -rf $R
    echo "남은 tildaz: $(pgrep -a tildaz | tr '\n' ';')"
}

# ── 공통: worker 를 띄우고 도구를 여는 길 ───────────────────────────────────────────────────────────
start_worker() {
    kill_tz
    START_MARK=$(wc -l < $LOG 2>/dev/null || echo 0)
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 >/dev/null 2>$OUT/worker.err </dev/null &
    WPID=$!
    local i; for i in $(seq 40); do grep -q 'Wayland terminal window mapped' $LOG 2>/dev/null && break; sleep 0.25; done
    sleep 1.5
    kill -0 $WPID 2>/dev/null || die "worker 가 뜨지 않았다 — $LOG · $OUT/worker.err"
    # 시작 안내가 떠 있으면 닫는다. `newinst` 의 launcher 가 격리 sway config 에 자동 실행 줄을 넣으면,
    # 그다음 worker 가 "TildaZ Autostart" 안내를 한 번 띄운다 — 키보드를 독점해서 뒤의 키가 다 거기로 간다.
    if tail -n +$((START_MARK + 1)) $LOG | grep -q '\[dialog\] open info'; then
        MARK=$START_MARK; snd "key Return"; wait_log 'dismiss kind=info'; sleep 0.5
        echo "(시작 안내를 닫았다: $(tail -n +$((START_MARK + 1)) $LOG | sed -n 's/.*open info .*title=\(.*\) msg_len.*/\1/p' | head -1))"
    fi
    # 가상 장치가 창을 찾게 포인터를 크게 움직인다 (다시 꽂은 뒤에는 같은 좌표로 move 해도 enter 가 안 온다).
    ptr "move 0 0" "move $((OUTW - 1)) $((OUTH - 1))"
    win_rect || die "sway 트리에서 창을 못 찾았다"
    ptr "move $((WX + WW / 2)) $((WY + WH / 2))" "click left"; sleep 0.4
    # 포커스 확인 — 파일이 생겨야 시작한다. 경로는 짧게 (가상 키보드가 글자당 수십 ms 다).
    rm -f $R/p; snd "type touch $R/p" "key Return"
    for i in $(seq 24); do [ -f $R/p ] && break; sleep 0.25; done
    [ -f $R/p ] || die "가상 키보드가 앱에 닿지 않는다 — $WORK/vkbd.log"
}
# sway 트리에서 앱 창의 사각형 (출력 픽셀). app_id 가 tildaz 로 시작하는 것.
win_rect() {
    local r; r=$(swaymsg -t get_tree | python3 -c "
import json, sys
def walk(n):
    if str(n.get('app_id') or '').startswith('tildaz') and n.get('pid'):
        r = n['rect']; print(r['x'], r['y'], r['width'], r['height']); sys.exit(0)
    for c in n.get('nodes', []) + n.get('floating_nodes', []): walk(c)
walk(json.load(sys.stdin))")
    [ -n "$r" ] || return 1
    set -- $r; WX=$1; WY=$2; WW=$3; WH=$4
}
# 탭을 둘로 만들어 탭바가 있는 상태에서 잰다. `+ × ⋯` 는 탭이 하나여도 떠 있다 (#329).
two_tabs() { snd "key ctrl+shift+t"; sleep 2.5; }
# `⋯` 를 눌러 메뉴를 열고 키보드로 `Key Identifier Tool` 을 고른다 (End = 맨 아래 Quit, 그 위 About, Update, 그 위 — #900 · #926).
# Enter 로 연다 — 메뉴의 Enter 가 셸에 새지 않는지 (#871 은 Windows 결함이지만 같은 칸을 둔다) 도 여기서 본다.
open_tool_from_menu() {
    win_rect
    ptr "move $((WX + WW - 13)) $((WY + 14))"; sleep 0.3; ptr "click left"; sleep 0.8
    shot menu
    mark
    snd "key end" "key up" "key up" "key up" "key Return"
    wait_log 'open prompt .*title=Key Identifier Tool'
}
# 캡처에서 primary 버튼 (파란색) 의 가운데를 찾는다. 좌표를 밖에서 계산하지 않는다.
primary_center() {
    grim $OUT/_btn.png
    magick $OUT/_btn.png -resize 25% txt:- | python3 -c "
import sys
xs = []; ys = []
for line in sys.stdin:
    if line.startswith('#'): continue
    pos, rest = line.split(':', 1)
    x, y = map(int, pos.split(','))
    r, g, b = [int(float(v)) for v in rest.split('(')[1].split(')')[0].split(',')[:3]]
    if abs(r - 0x2d) < 16 and abs(g - 0x7d) < 16 and abs(b - 0xd2) < 16: xs.append(x); ys.append(y)
if xs: print((min(xs) + max(xs)) * 2, (min(ys) + max(ys)) * 2)"
}

# ── key: `tildaz --key` ─────────────────────────────────────────────────────────────────────────────
cmd_key() {
    env_sway; OUT=$WORK/key; rm -rf $OUT; mkdir -p $OUT; PASS=0; FAIL=0
    kill_tz; mkdir -p "$(dirname $LOG)"; mark
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --key >$OUT/stdout.txt 2>$OUT/stderr.txt </dev/null &
    local pid=$!
    wait_log '\[key-tool\] opened' && wait_log 'open prompt' && sleep 1
    if kill -0 $pid 2>/dev/null && since | grep -q 'open prompt .*title=Key Identifier Tool'; then ok "B1 창이 뜬다"; else no "B1 창이 뜬다"; fi
    # 터미널 창은 없어야 한다. sway 트리로는 못 가른다 — sway 에서는 다이얼로그도 toplevel 이라
    # (layer-shell 을 일부러 안 쓴다, #454) 트리에 창이 하나 보인다. 터미널을 만든 로그가 없는지로 본다.
    if since | grep -q 'terminal session created\|Wayland terminal window mapped'; then no "B1 터미널 창은 안 뜬다 — 세션을 만든 로그가 있다"
    else ok "B1 터미널 창은 안 뜬다"; fi
    shot 01_empty

    mark; snd "hold ctrl"; sleep 0.4
    want "A3 Ctrl 만 → 칸 ctrl · 안내" "ctrl" modifiers false notice "$MOD_HINT"; shot 02_modifier
    snd "hold shift"; sleep 0.4
    want "A4 Ctrl+Shift → 칸 ctrl+shift" "ctrl+shift" modifiers false notice "$MOD_HINT"
    snd "key t"; sleep 0.4
    wu "A5 그 상태에서 T → ctrl+shift+t" "ctrl+shift+t" new_tab; shot 03_name
    mark; snd "release shift" "release ctrl"; sleep 0.4
    check "A6 수식키를 떼도 이름이 남는다" "$(states)" 0
    mark; snd "key Return"; sleep 0.4
    want "A14 Enter → Copied. · 창이 남는다" "ctrl+shift+t" name true notice "Copied."; shot 04_copied
    kill -0 $pid 2>/dev/null && ok "A14 창이 닫히지 않는다" || no "A14 창이 닫히지 않는다"

    mark; snd "hold ctrl"; sleep 0.3; snd "release ctrl"; sleep 0.4
    want "A7 Ctrl 을 눌렀다 떼면 칸이 비워진다" "" empty false -
    mark; snd "hold ctrl" "hold shift"; sleep 0.3; snd "release shift"; sleep 0.4
    want "A8 Ctrl+Shift 에서 Shift 만 떼면 ctrl" "ctrl" modifiers false notice "$MOD_HINT"
    snd "release ctrl"; sleep 0.3

    mark; snd "key t"; sleep 0.4
    want "A9 수식키 없는 t → 이름 t (판정하지 않는다)" "t" name true -
    snd "key Return"; sleep 0.3
    mark; snd "key ctrl+slash"; sleep 0.4;        want "A10 Ctrl+/" "ctrl+/" name true -;            snd "key Return"; sleep 0.3
    mark; snd "key ctrl+shift+equal"; sleep 0.4;  wu "A10 Ctrl+Shift+=" "ctrl+shift+=" increase_font_size
    mark; snd "key ctrl+home"; sleep 0.4;         want "A11 Ctrl+Home → 낱말 (#873)" "ctrl+home" name true -; snd "key Return"; sleep 0.3
    mark; snd "key ctrl+delete"; sleep 0.4;       want "A11 Ctrl+Delete → 낱말" "ctrl+delete" name true -
    mark; snd "key ctrl+semicolon"; sleep 0.4;    want "A10 Ctrl+; → 글자 (#873)" "ctrl+;" name true -
    mark; snd "key ctrl+backslash"; sleep 0.4;    want "A10 Ctrl+\\ → 낱말 backslash (TOML 문자열이 깨지지 않게)" "ctrl+backslash" name true -
    mark; snd "key F13"; sleep 0.4;               want "A12 F13 → 낱말 (#873)" "f13" name true -
    # lock · 시스템 키도 낱말이다 (예전에는 위치 표기 `[Pause]` 였다 — #873).
    mark; snd "key ctrl+pause"; sleep 0.4;        want "A12 Ctrl+Pause → 낱말" "ctrl+pause" name true -
    mark; snd "key ctrl+menu"; sleep 0.4;         want "A12 Ctrl+메뉴 키 → menu" "ctrl+menu" name true -
    mark; snd "key ctrl+printscreen"; sleep 0.4;  want "A12 Ctrl+PrintScreen → 낱말" "ctrl+printscreen" name true -
    mark; snd "key scrolllock"; sleep 0.4;        want "A12 ScrollLock → 낱말 (수식키 없이)" "scrolllock" name true -
    # Pause 와 NumLock 이 서로 바뀌지 않는다. Windows 는 scan 값이 같고 확장 비트로만 갈려서 표가 뒤바뀌어
    # 있었다 (#869 2026-12-06 실제 키보드). Linux 는 evdev 값이 달라 그 결함이 없지만 같은 칸을 둔다.
    mark; snd "key pause"; sleep 0.4;             want "A12 Pause → pause (numlock 이 아니다)" "pause" name true -
    mark; snd "key shift+pause"; sleep 0.4;       want "A12 Shift+Pause → shift+pause" "shift+pause" name true -
    mark; snd "key numlock"; sleep 0.4;           want "A12 NumLock → numlock (pause 가 아니다)" "numlock" name true -
    snd "key numlock"; sleep 0.3                  # lock 상태를 되돌린다
    # 수식키와 함께 누른 Enter · Backspace · Esc 는 이름으로 잡힌다. 수식키 없이 누를 때만 창을 조작한다.
    mark; snd "key alt+Return"; sleep 0.4;        wu "Alt+Enter → alt+enter (Copy 가 아니다)" "alt+enter" fullscreen
    mark; snd "key shift+Return"; sleep 0.4;      want "Shift+Enter → shift+enter" "shift+enter" name true -
    mark; snd "key ctrl+shift+backspace"; sleep 0.4; wu "Ctrl+Shift+Backspace → 이름 (지우기가 아니다)" "ctrl+shift+backspace" reset_font_size
    mark; snd "key ctrl+esc"; sleep 0.4;          want "Ctrl+Esc → 이름 (닫기가 아니다)" "ctrl+escape" name true -
    kill -0 $pid 2>/dev/null && ok "Ctrl+Esc 뒤에도 창이 열려 있다" || no "Ctrl+Esc 뒤에도 창이 열려 있다"
    mark; snd "key F1"; sleep 0.4;                want "F1" "f1" name true -

    mark; snd "key mute"; sleep 0.4
    want "A13 음소거 키 → 이름 · 빨간 안내 · Copy 막힘" "VolumeMute" unusable false problem "$UNUSABLE"; shot 05_unusable
    # 쓸 수 없는 키에도 누른 수식키가 붙는다 (Windows · macOS 판의 A13d).
    mark; snd "key ctrl+mute"; sleep 0.4
    want "A13d Ctrl+음소거 → ctrl+VolumeMute · 빨간 안내 · Copy 막힘" "ctrl+VolumeMute" unusable false problem "$UNUSABLE"
    local lines; lines=$(wc -l < $OUT/stdout.txt)
    mark; snd "key Return"; sleep 0.4
    check "A16 쓸 수 없는 키에서 Enter 는 아무 일도 없다" "$(states) $(wc -l < $OUT/stdout.txt)" "0 $lines"
    mark; snd "key backspace"; sleep 0.4
    want "A15 Backspace → 칸과 상태 줄이 비워진다" "" empty false -

    check "B2 stdout 에 복사한 이름이 한 줄씩" "$(tr '\n' ' ' < $OUT/stdout.txt)" "ctrl+shift+t t ctrl+/ ctrl+home "
    snd "key esc"
    local i code=X; for i in $(seq 20); do kill -0 $pid 2>/dev/null || break; sleep 0.25; done
    if kill -0 $pid 2>/dev/null; then no "B3 Esc 로 닫히고 프로세스가 끝난다"; kill -TERM $pid
    else wait $pid; code=$?; check "B3 Esc 로 닫히고 종료 코드 0" "$code" 0; fi
    result key
}

# ── menu: `⋯` 메뉴 → 도구 ──────────────────────────────────────────────────────────────────────────
cmd_menu() {
    env_sway; OUT=$WORK/menu; rm -rf $OUT; mkdir -p $OUT; PASS=0; FAIL=0
    start_worker; two_tabs
    # 메뉴의 Enter 가 셸에 새는지 보려고 셸을 `cat` 으로 바꿔 둔다 — 새면 파일에 줄이 생긴다.
    rm -f $R/leak; snd "type cat > $R/leak" "key Return"; sleep 1
    if open_tool_from_menu; then ok "A2 메뉴 → Enter 로 도구가 뜬다"; else no "A2 메뉴 → Enter 로 도구가 뜬다"; fi
    sleep 0.8; shot 01_tool

    mark; snd "hold ctrl"; sleep 0.4
    want "A3 Ctrl 만 → 칸 ctrl · 안내" "ctrl" modifiers false notice "$MOD_HINT"
    snd "key t"; sleep 0.3; snd "release ctrl"; sleep 0.3
    want "A5 Ctrl+T" "ctrl+t" name true -

    # A18 — 도구가 뜬 동안 전역 hotkey 는 창을 숨기지 않고 칸에 잡힌다.
    local hk; hk=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' $CFGDIR/config_0.toml | head -1)
    mark; snd "key $hk"; sleep 0.6
    wu "A18 전역 hotkey ($hk) 가 칸에 잡힌다" "$(echo "$hk" | tr 'A-Z' 'a-z')" hotkey
    if since | grep -q '\[toggle\]'; then no "A18 터미널이 숨지 않는다 — toggle 로그가 있다"; else ok "A18 터미널이 숨지 않는다"; fi

    mark; snd "key ctrl+shift+equal"; sleep 0.4
    local xy; xy=$(primary_center)
    if [ -n "$xy" ]; then
        set -- $xy; ptr "move $1 $2"; sleep 0.3; ptr "click left"; sleep 0.6
        want "A14 Copy 를 마우스로 → Copied. · 창이 남는다" "ctrl+shift+=" name true notice "Copied."; shot 02_copied
        # Close 는 primary 왼쪽 버튼이다 (버튼 폭 100pt + 간격 — 배율 1.0).
        mark; ptr "move $(($1 - 124)) $2"; sleep 0.3; ptr "click left"
        if wait_log 'dismiss kind=prompt'; then ok "A17 Close 를 마우스로 → 닫힌다"; else no "A17 Close 를 마우스로 → 닫힌다"; snd "key esc"; fi
    else
        no "A14 Copy 버튼을 캡처에서 못 찾았다"; snd "key esc"
    fi
    sleep 0.8
    # 셸은 아직 `cat` 이다 — Ctrl+D 로 끝내고, 그동안 들어온 것이 없어야 한다.
    snd "key ctrl+d"; sleep 0.8
    check "메뉴의 Enter · 도구의 키가 셸에 새지 않는다 (#871 의 Linux 칸)" "$(wc -c < $R/leak 2>/dev/null)" 0
    # 클립보드 — 닫은 뒤 셸에 붙여넣는다 (이 기기에는 wl-paste 가 없을 수 있다).
    rm -f $R/paste; snd "type cat > $R/paste" "key Return"; sleep 1; snd "key ctrl+shift+v"; sleep 0.8; snd "key Return" "key ctrl+d"; sleep 0.8
    check "A17 닫은 뒤 붙여넣으면 복사한 이름" "$(head -1 $R/paste 2>/dev/null)" "ctrl+shift+="
    kill_tz
    result menu
}

# ── newinst: 새 인스턴스 창 ─────────────────────────────────────────────────────────────────────────
cmd_newinst() {
    env_sway; OUT=$WORK/newinst; rm -rf $OUT; mkdir -p $OUT; PASS=0; FAIL=0
    start_worker
    local hk; hk=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' $CFGDIR/config_0.toml | head -1)
    mark
    # worker 0 이 떠 있으면 launcher 가 새-instance 요청을 보낸다. 창이 닫혀야 launcher 가 끝난다.
    (timeout 60 "$TILDAZ" >$OUT/launcher.out 2>&1; echo "exit=$?" >> $OUT/launcher.out) &
    if wait_log 'open prompt .*title=Create TildaZ Instance'; then ok "C1 새 인스턴스 창이 뜬다"; else no "C1 새 인스턴스 창이 뜬다"; fi
    sleep 0.8; shot 01_empty

    mark; snd "hold ctrl"; sleep 0.3; snd "release ctrl"; sleep 0.3; snd "key t"; sleep 0.3; snd "key ctrl+slash"; sleep 0.3; snd "key mute"; sleep 0.4
    check "C2 Ctrl 만 · t · Ctrl+/ · 음소거에 반응하지 않는다" "$(states)" 0
    mark; snd "key $hk"; sleep 0.5
    want "C3 이미 쓰는 hotkey ($hk) → 빨간 안내 · Create 막힘" "$(echo "$hk" | tr 'A-Z' 'a-z')" name false problem "Already used by TildaZ 0."; shot 02_in_use
    mark; snd "key Return"; sleep 0.4
    since | grep -q 'dismiss kind=prompt' && no "C3 막힌 상태의 Enter 는 닫지 않는다" || ok "C3 막힌 상태의 Enter 는 닫지 않는다"
    mark; snd "hold ctrl" "hold alt"; sleep 0.2; snd "key bracketright"; sleep 0.3; snd "release alt" "release ctrl"; sleep 0.4
    want "C4 Ctrl+Alt+] → 이름 · Create 활성 · 상태 줄 비움" "ctrl+alt+]" name true -; shot 03_name
    mark; snd "key esc"
    if wait_log 'dismiss kind=prompt'; then ok "C5 Esc 로 닫힌다"; else no "C5 Esc 로 닫힌다"; fi
    sleep 1.5
    [ -f $CFGDIR/config_1.toml ] && no "C5 취소하면 config_1.toml 이 안 생긴다" || ok "C5 취소하면 config_1.toml 이 안 생긴다"
    kill_tz
    result newinst
}

# ── ime: 한글 모드 (#870) ───────────────────────────────────────────────────────────────────────────
ime_events() { since | grep -c 'text_input \(preedit\|commit\) '; }
cmd_ime() {
    env_sway; OUT=$WORK/ime; rm -rf $OUT; mkdir -p $OUT; PASS=0; FAIL=0
    have_ime || { echo "RESULT ime: 건너뜀 — 격리 fcitx5 가 없다 ('up' 을 --no-ime 없이)"; return 0; }
    start_worker; two_tabs
    rm -f $R/recv; snd "type cat > $R/recv" "key Return"; sleep 1
    fx -o; sleep 0.6
    check "준비 — 입력기가 한글이다" "$(fx -n)" hangul
    # 대조: 터미널에서는 한글이 조합된다 (ㅎ ㅏ ㄴ → 한). Enter 가 확정하고 줄을 넘긴다.
    mark; snd "type gks" "key Return"; sleep 0.8
    check "대조 — 터미널에서는 한글이 조합된다" "$(sed -n 1p $R/recv)" "한"
    [ "$(ime_events)" -gt 0 ] && ok "대조 — 그 입력은 입력기를 거쳤다" || no "대조 — 그 입력은 입력기를 거쳤다 (text_input 줄 0)"

    # D1 · D2 — 도구
    if open_tool_from_menu; then ok "도구가 뜬다"; else no "도구가 뜬다"; fi
    sleep 0.8; mark
    snd "type t"; sleep 0.5
    want "D1 한글 모드에서 ㅅ 자리 → t" "t" name true -; shot 01_tool_t
    snd "hold ctrl" "key t" "release ctrl"; sleep 0.5
    want "D2 Ctrl + ㅅ 자리 → ctrl+t" "ctrl+t" name true -
    snd "type gks"; sleep 0.6
    check "D1 도구가 뜬 동안 입력기 이벤트가 없다" "$(ime_events)" 0
    snd "key esc"; wait_log 'dismiss kind=prompt'; sleep 0.8
    check "D1 도구에서 친 글자가 터미널에 들어가지 않는다" "$(wc -l < $R/recv)" 1

    # D3 — 닫은 뒤 한/영 상태
    check "D3 닫은 뒤 입력기가 한글 그대로" "$(fx -n)" hangul
    snd "type gks" "key Return"; sleep 0.8
    check "D3 닫은 뒤 터미널에 여전히 한글이 들어간다" "$(sed -n 2p $R/recv)" "한"

    # D5 — 종료 확인 창
    mark; snd "key alt+F4"
    if wait_log 'open confirm'; then
        sleep 0.6; mark; snd "type gks"; sleep 0.6
        check "D5 종료 확인 창에서 입력기 이벤트가 없다" "$(ime_events)" 0; shot 02_confirm
        snd "key esc"; sleep 0.8
        check "D5 종료 확인 창에서 친 글자가 터미널에 들어가지 않는다" "$(wc -l < $R/recv)" 2
        kill -0 $WPID 2>/dev/null && ok "D5 Esc 로 취소 — 앱이 살아 있다" || no "D5 Esc 로 취소 — 앱이 살아 있다"
    else
        no "D5 종료 확인 창이 뜬다"
    fi

    # D6 — 검색바의 한글 조합은 그대로다 (검색바는 터미널 창 안에 있다).
    mark; snd "key ctrl+shift+f"; sleep 0.6; snd "type gks"; sleep 0.8; shot 03_search
    [ "$(ime_events)" -gt 0 ] && ok "D6 검색바에서는 한글이 조합된다" || no "D6 검색바에서는 한글이 조합된다 (text_input 줄 0)"
    snd "key esc" "key esc"; sleep 0.5
    check "D6 검색바의 글자가 터미널에 들어가지 않는다" "$(wc -l < $R/recv)" 2

    fx -c; sleep 0.3
    snd "key ctrl+d"; sleep 0.5
    kill_tz
    result ime
}

cmd_all() {
    local bad=0
    cmd_key || bad=1
    cmd_menu || bad=1
    cmd_newinst || bad=1
    cmd_ime || bad=1
    [ $bad = 0 ] && echo "RESULT all: 모두 통과" || echo "RESULT all: 실패 있음"
    return $bad
}

# fcitx5 config 는 실제 홈에서 사본을 뜬다 — env_sway 가 HOME 을 돌리기 전에 기억한다.
REAL_HOME=$HOME
# 다른 검사 도구가 위의 준비 · 함수만 빌려 쓴다 (`tool/last-tab-check_linux.sh`).
[ "${TZKT_LIB:-}" = 1 ] && return 0
case "${1:-}" in
    up) shift; cmd_up "$@" ;;
    down) cmd_down ;;
    key) cmd_key ;;
    menu) cmd_menu ;;
    newinst) cmd_newinst ;;
    ime) cmd_ime ;;
    all) cmd_all ;;
    *) sed -n 2,16p "$0"; exit 2 ;;
esac
