#!/bin/bash
# #872 — Linux 다이얼로그를 같은 목록으로 찍어 그림으로 남기는 도구.
# macOS 판 (`dialog-shots_macos.sh`) 의 짝이다. 판정은 하지 않는다 — 그림만 남긴다.
# 쓰는 법과 함정은 AGENTS.md 의 `# Linux — headless sway …` 절에 있다.
#
#   tool/dialog-shots/dialog-shots_linux.sh              # 전부 (4 분쯤)
#   tool/dialog-shots/dialog-shots_linux.sh key          # Key Identifier Tool 다섯 장
#   tool/dialog-shots/dialog-shots_linux.sh worker       # About · 종료 확인 · 분할 · 탭 한도 · shell · 새 인스턴스
#   tool/dialog-shots/dialog-shots_linux.sh notice       # 시작 안내 여섯 장
#   tool/dialog-shots/dialog-shots_linux.sh down         # 중간에 멈췄을 때 정리
#
# 그림은 `$TZDS_WORK/shots/` 에 `NN_이름.png` 로 쓴다. 번호는 Windows 목록 (#872) 과 같다 (20 번 권한 안내는
# macOS 전용이라 없다). 저장소에 넣지 않는다 — 이슈에 올릴 그림은 `assets/dialog-shots-linux` 브랜치에 둔다.
# 환경변수: TILDAZ (기본 zig-out/bin/tildaz · dev 판) · TZDS_WORK (작업 폴더 · 기본 ${TMPDIR:-/tmp}/tildaz-dialog-shots).
#
# 찍는 법 —
#   - headless sway (3200x2000 · 배율 2) 를 격리 runtime dir 에 띄운다. 사용자 세션에 닿지 않는다.
#   - 앱은 `SWAYSOCK` 없이 띄운다. 그러면 layer-shell 경로라 다이얼로그가 화면 가운데에 그림자와 함께 뜬다
#     (KDE Plasma · COSMIC · Hyprland 의 모양). GNOME · Cinnamon · sway 는 같은 상자를 일반 창으로 띄운다.
#   - 뒤에 밝은 회색 foot 을 화면 가득 깔아 그림자가 보이게 한다.
#   - 다이얼로그 크기는 앱 로그의 `[dialog] configured logical=… physical=…` 에서 읽고, 화면 가운데를
#     그 크기 + 사방 70 px 로 자른다.
#   - layer-shell 은 다이얼로그를 닫아도 포커스가 터미널로 안 돌아온다. 닫을 때마다 터미널을 한 번 누른다.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TILDAZ=${TILDAZ:-$ROOT/zig-out/bin/tildaz}
WORK=${TZDS_WORK:-${TMPDIR:-/tmp}/tildaz-dialog-shots}
# ⚠️ sway 의 IPC 소켓 경로는 sun_path (108 바이트) 를 넘으면 세그폴트 — runtime dir 은 짧게.
R=/run/user/$(id -u)/tzds
FIFO=$R/vkbd.fifo
PFIFO=$R/vptr.fifo
XDG=$WORK/xdg
APP=tildaz-dev
CFG=$XDG/config/$APP
LOGS=$XDG/state/$APP
OUT=$WORK/shots
OUTW=3200
OUTH=2000

envs() {
    export HOME=$WORK/home XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=wayland-1
    export XDG_CONFIG_HOME=$XDG/config XDG_STATE_HOME=$XDG/state XDG_DATA_HOME=$XDG/data XDG_CACHE_HOME=$XDG/cache
    unset XDG_CURRENT_DESKTOP HYPRLAND_INSTANCE_SIGNATURE DBUS_SESSION_BUS_ADDRESS SWAYSOCK DISPLAY
}
sock() { ls $R/sway-ipc.*.sock 2>/dev/null | head -1; }
snd() { local a; for a in "$@"; do printf '%s\n' "$a" >$FIFO; done; }
ptr() { local a; for a in "$@"; do printf '%s\n' "$a" >$PFIFO; done; }
# 격리 runtime dir 로 고른다 — 사용자의 TildaZ 와 겹치지 않는다.
mine() {
    local p
    for p in $(pgrep -x "$1"); do
        grep -qz "XDG_RUNTIME_DIR=$R" /proc/$p/environ 2>/dev/null && echo $p
    done
}
kill_tz() {
    local p
    for p in $(mine tildaz); do kill -TERM $p 2>/dev/null; done
    sleep 1
    for p in $(mine tildaz); do kill -KILL $p 2>/dev/null; done
}

up() {
    [ -x "$TILDAZ" ] || { echo "바이너리 없음: $TILDAZ"; return 1; }
    mkdir -m 700 -p $R
    mkdir -p $WORK/home $CFG $LOGS $XDG/data $XDG/cache $OUT
    envs
    if [ ! -S $R/wayland-1 ]; then
        printf 'output HEADLESS-1 resolution %dx%d scale 2\ndefault_border none\nfocus_follows_mouse no\n' $OUTW $OUTH >$WORK/sway.conf
        WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 setsid nohup timeout 3600 sway -c $WORK/sway.conf >$WORK/sway.log 2>&1 </dev/null &
        sleep 2
        [ -S $R/wayland-1 ] || { echo "sway 가 뜨지 않았다 — $WORK/sway.log"; return 1; }
    fi
    if ! pgrep -f "vkbd_linux.py --fifo $FIFO" >/dev/null; then
        rm -f $FIFO $PFIFO
        setsid nohup python3 $ROOT/tool/vkbd_linux.py --fifo $FIFO >$WORK/vkbd.log 2>&1 </dev/null &
        setsid nohup python3 $ROOT/tool/vptr_linux.py --fifo $PFIFO >$WORK/vptr.log 2>&1 </dev/null &
        sleep 1.5
    fi
    if [ -z "$(mine foot)" ]; then
        SWAYSOCK=$(sock) setsid nohup foot -o colors-dark.background=ececec -o colors-dark.foreground=ececec \
            sh -c 'printf "\033[?25l"; exec sleep 100000' >$WORK/foot.log 2>&1 </dev/null &
        sleep 1
    fi
    # config 템플릿 — 앱이 첫 실행에 만드는 기본값을 쓴다 (사용자 config 를 복사하지 않는다).
    if [ ! -f $WORK/template.toml ]; then
        find $CFG $LOGS -maxdepth 1 -type f -delete
        nohup $TILDAZ --instance 0 >/dev/null 2>&1 </dev/null &
        local i
        for i in $(seq 20); do [ -f $CFG/config_0.toml ] && break; sleep 0.25; done
        sleep 0.5
        kill_tz
        cp $CFG/config_0.toml $WORK/template.toml || { echo "config 템플릿을 못 만들었다"; return 1; }
    fi
}

down() {
    envs
    kill_tz
    local p
    for p in $(mine foot); do kill $p 2>/dev/null; done
    [ -p $FIFO ] && echo quit >$FIFO
    [ -p $PFIFO ] && echo quit >$PFIFO
    sleep 0.5
    SWAYSOCK=$(sock) swaymsg exit >/dev/null 2>&1
    sleep 1
    rm -rf $R
}

evs() { cat $LOGS/*.log 2>/dev/null | grep '\[dialog\] \(open\|dismiss\)' | sort; }
is_open() { evs | tail -1 | grep -q '\] open '; }
wait_dlg() {
    local i
    for i in $(seq 40); do is_open && return 0; sleep 0.25; done
    return 1
}
wait_closed() {
    local i
    for i in $(seq 24); do is_open || return 0; sleep 0.25; done
    return 1
}
# 닫힌 뒤 터미널을 눌러 포커스를 되찾는다.
refocus() {
    wait_closed
    ptr "move 1500 60" "move 1600 60" "click left"
    sleep 0.5
}

shot() {
    wait_dlg || { echo "MISS $1"; return 1; }
    sleep 0.7
    local g
    g=$(cat $LOGS/*.log | grep 'dialog\] configured logical=' | sort | tail -1 |
        sed -n 's/.*logical=\([0-9x]*\) physical=\([0-9]*\)x\([0-9]*\).*/\1 \2 \3/p')
    # shellcheck disable=SC2086
    set -- "$1" $g
    local w=$(($3 + 140)) h=$(($4 + 140))
    grim $WORK/_full.png
    magick $WORK/_full.png -crop ${w}x${h}+$(((OUTW - w) / 2))+$(((OUTH - h) / 2)) +repage $OUT/$1.png
    echo "SHOT $1 logical=$2"
}

# 터미널 창은 화면 맨 위의 얇은 띠로 둔다 — 다이얼로그 뒤에 비치지 않게.
fresh() {
    mkdir -p $CFG $LOGS
    find $CFG $LOGS -maxdepth 1 -type f -delete
    sed -e 's/^width_percent .*/width_percent   = 100.0/' -e 's/^height_percent .*/height_percent  = 8.0/' \
        $WORK/template.toml >$CFG/config_0.toml
}
worker() {
    TILDAZ_VERBOSE=1 nohup $TILDAZ --instance "${1:-0}" >$WORK/w.out 2>$WORK/w.err </dev/null &
    sleep "${2:-3}"
}
# 키가 터미널에 닿는지 파일로 확인한다.
focus() {
    ptr "move 0 0" "move $((OUTW - 1)) $((OUTH - 1))" "move 1600 60" "click left"
    sleep 0.4
    rm -f $R/p1
    : >$R/p0
    snd "type mv $R/p0 $R/p1" "key Return"
    local i
    for i in $(seq 24); do [ -f $R/p1 ] && return 0; sleep 0.25; done
    echo "포커스 실패"
    return 1
}

m_key() {
    fresh
    TILDAZ_VERBOSE=1 nohup $TILDAZ --key >/dev/null 2>&1 </dev/null &
    shot 03_key-tool-empty
    snd "hold ctrl"; sleep 0.4; shot 04_key-tool-modifier; snd "release ctrl"; sleep 0.3
    snd "key ctrl+shift+t"; sleep 0.4; shot 05_key-tool-name
    snd "key Return"; sleep 0.4; shot 06_key-tool-copied
    snd "key mute"; sleep 0.4; shot 07_key-tool-unusable
    snd "key esc"; sleep 0.5
    kill_tz
}

m_worker() {
    local i
    fresh; worker; focus || return 1
    snd "key ctrl+shift+i"; shot 01_about; snd "key Return"; refocus
    snd "key ctrl+shift+t"; sleep 2
    snd "key alt+F4"; shot 02_quit-confirm; snd "key esc"; wait_closed
    kill_tz

    # shell 을 스크립트로 둔다 — 뒤에서 치워 "shell 을 찾을 수 없음" 을 만든다.
    fresh
    printf '#!/bin/sh\nexec /bin/bash "$@"\n' >$WORK/mysh
    chmod +x $WORK/mysh
    sed -i "s|^shell .*|shell            = \"$WORK/mysh\"|" $CFG/config_0.toml
    worker; focus || return 1
    for i in $(seq 12); do snd "key ctrl+shift+right"; sleep 0.8; is_open && break; done
    shot 17_pane-split-refused; snd "key Return"; refocus
    for i in $(seq 34); do snd "key ctrl+shift+t"; sleep 0.5; is_open && break; done
    shot 18_tab-limit; snd "key Return"; refocus
    snd "key ctrl+shift+w"; sleep 0.8
    mv $WORK/mysh $WORK/mysh.gone
    snd "key ctrl+shift+t"; shot 19_shell-not-found; snd "key Return"; refocus

    # 인자 없는 실행 (launcher) 이 떠 있는 worker 0 에 새 인스턴스를 청한다.
    (timeout 60 $TILDAZ >$WORK/launcher.out 2>&1 &)
    shot 08_new-instance-empty
    snd "key F10"; sleep 0.5; shot 09_new-instance-in-use
    snd "hold ctrl" "hold alt"; sleep 0.2; snd "key bracketright"; sleep 0.3
    snd "release alt" "release ctrl"; sleep 0.4; shot 10_new-instance-name
    snd "key esc"; wait_closed
    kill_tz
}

notice() {
    local name=$1 e
    shift
    fresh
    for e in "$@"; do sed -i -e "$e" $CFG/config_0.toml; done
    worker 0 1
    shot "$name"
    snd "key esc"; sleep 0.5
    kill_tz
}
m_notice() {
    notice 12_startup-notice-one '/^new_tab /d'
    notice 13_startup-notice-many '/^\[keys\]/,$ { /^\[keys\]/!d; }'
    notice 14_config-unknown-key '1i bogus_key = 1'
    notice 15_config-bad-value 's/^theme .*/theme            = "NoSuchTheme"/'
    notice 16_config-syntax-error '1i hotkey = = "broken'
    # 같은 hotkey 를 가진 두 번째 인스턴스.
    fresh; worker 0 3
    cp $CFG/config_0.toml $CFG/config_1.toml
    worker 1 1
    shot 11_startup-notice-hotkey-in-use
    snd "key esc"; sleep 0.5
    kill_tz
}

mode=${1:-all}
case "$mode" in
down) down; exit 0 ;;
key | worker | notice | all) ;;
*) echo "모드: key | worker | notice | all | down"; exit 2 ;;
esac

for t in sway foot grim magick python3; do
    command -v $t >/dev/null || { echo "필요한 도구 없음: $t"; exit 1; }
done
up || { down; exit 1; }
case "$mode" in
key) m_key ;;
worker) m_worker ;;
notice) m_notice ;;
all) m_key; m_worker; m_notice ;;
esac
down
echo "그림: $OUT ($(find $OUT -maxdepth 1 -name '*.png' | wc -l) 장)"
