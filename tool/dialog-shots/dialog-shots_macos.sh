#!/bin/bash
# #872 — macOS 다이얼로그를 같은 목록으로 찍어 그림으로 남기는 도구.
# 세 OS 의 다이얼로그 모양을 견주려고 만들었다. 판정은 하지 않는다 — 그림만 남긴다.
# 쓰는 법과 함정은 AGENTS.md 의 `# macOS — 합성 입력으로 …` 절에 있다.
#
#   tool/dialog-shots/dialog-shots_macos.sh                  # 전부 (2 분쯤 · 창이 열 번 남짓 뜬다)
#   tool/dialog-shots/dialog-shots_macos.sh key              # Key Identifier Tool 다섯 장
#   tool/dialog-shots/dialog-shots_macos.sh worker           # About · 종료 확인 · 분할 · 탭 한도 · shell · 새 인스턴스
#   tool/dialog-shots/dialog-shots_macos.sh notice           # 시작 안내 여섯 장
#   tool/dialog-shots/dialog-shots_macos.sh perm             # 권한 안내 (macOS 전용)
#   tool/dialog-shots/dialog-shots_macos.sh --app zig-out/TildaZ-dev.app --out /tmp/shots key
#
# 그림은 `--out` (기본 작업 폴더의 shots/) 에 `NN_이름.png` 로 쓴다. 번호는 Windows 목록 (#872) 과 같다.
# 저장소에 넣지 않는다 — 이슈에 올릴 그림은 `assets/dialog-shots-macos` 브랜치에 둔다.
# 환경변수: TZDS_WORK (작업 폴더 · 기본 $TMPDIR/tildaz-dialog-shots).
#
# 찍는 법 —
#   - **화면 영역으로 찍는다** (`screencapture -R`). 창만 찍으면 (`-l`) 유리 재질이 회색으로 나온다.
#   - 찍는 순간에만 밝은 회색 배경 창을 깐다 (`backdrop_macos.m`). 뒤의 다른 창이 그림에 비치지 않는다.
#   - 창 자리는 `color-capture --list` 에서 읽는다. 그 사각형은 그림자까지 담아 창보다 사방 75pt 크다.
#   - 화면 맨 위에 닿는 긴 창은 메뉴 막대가 함께 찍혀서 그 띠를 잘라 낸다.
#   - About 은 실행 파일 · 로그 경로를 보여 준다. 홈 폴더 이름이 그림에 남지 않게 앱 사본과 임시 HOME 으로 띄운다.
#
# 건드리는 것과 되돌리는 것 — `key-tool-check_macos.sh` 와 같다.
#   - config 는 `XDG_CONFIG_HOME` 을 작업 폴더로 돌려 격리한다. dev 판만 띄운다.
#   - 입력 소스를 ASCII 배열로 바꿨다가 끝에 되돌린다. 클립보드는 모든 형식째 저장했다가 되돌린다
#     (Key Identifier Tool 의 Copy 가 클립보드를 쓴다).
#
# 전제 — 터미널 앱에 손쉬운 사용 · 화면 기록 권한, dev 앱에 입력 모니터링 권한. 화면이 잠겨 있지 않을 것.
# dev TildaZ 가 떠 있지 않을 것. 실기라서 시작 전에 알리고 동의를 받는다.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
APP=/Applications/TildaZ-dev.app
OUT=
MODE=all
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        key|worker|notice|perm|all) MODE=$1; shift ;;
        *) sed -n 2,13p "$0"; exit 2 ;;
    esac
done
APP="$(cd "$(dirname "$APP")" 2>/dev/null && pwd)/$(basename "$APP")"
die() { echo "$*" >&2; exit 2; }
[ -x "$APP/Contents/MacOS/tildaz" ] || die "앱 없음: $APP  (dist/macos/build_and_install.sh)"
[ "$(basename "$APP")" = TildaZ-dev.app ] || die "dev 판 (TildaZ-dev.app) 만 띄운다"
NAME=tildaz-dev

TMP=${TMPDIR:-/tmp}
WORK=${TZDS_WORK:-${TMP%/}/tildaz-dialog-shots}
OUT=${OUT:-$WORK/shots}
CFG=$WORK/config
CFGDIR=$CFG/$NAME
mkdir -p "$WORK" "$OUT"
MI=$WORK/mac-input; CC=$WORK/color-capture; BD=$WORK/backdrop
newer() { [ ! -x "$2" ] || [ "$1" -nt "$2" ]; }
if newer "$ROOT/tool/input_macos.m" "$MI"; then
    clang -O2 -Wno-deprecated-declarations -framework ApplicationServices -framework Carbon \
          -o "$MI" "$ROOT/tool/input_macos.m" || exit 2
fi
if newer "$ROOT/tool/color-capture_macos.m" "$CC"; then
    clang -fobjc-arc -framework Cocoa -framework ScreenCaptureKit -framework ImageIO \
          -framework UniformTypeIdentifiers -o "$CC" "$ROOT/tool/color-capture_macos.m" || exit 2
fi
if newer "$ROOT/tool/dialog-shots/backdrop_macos.m" "$BD"; then
    clang -fobjc-arc -framework Cocoa -o "$BD" "$ROOT/tool/dialog-shots/backdrop_macos.m" || exit 2
fi
# About 용 앱 사본 · 임시 HOME.
APP2=$WORK/app/TildaZ-dev.app; HOME2=$WORK/home
rm -rf "$WORK/app"; mkdir -p "$WORK/app" "$HOME2"; ditto "$APP" "$APP2"

if [ "$(ioreg -n Root -d1 -r 2>/dev/null | grep -c CGSSessionScreenIsLocked)" != "0" ]; then
    die "화면이 잠겨 있다"
fi
"$MI" check || exit 2
pgrep -f "TildaZ-dev.app/Contents/MacOS/tildaz" >/dev/null && die "dev TildaZ 가 떠 있다 — 먼저 내린다"

TPID=0; WPID=0
ORIG_SRC=$("$MI" ime-get)
"$MI" clip-save "$WORK/clipboard.plist" >/dev/null || die "클립보드를 저장하지 못했다"
kill_tz() { pkill -f "TildaZ-dev.app/Contents/MacOS/tildaz" 2>/dev/null; sleep 0.8; }
cleanup() {
    "$MI" mods none
    pkill -f "$BD" 2>/dev/null
    kill_tz
    [ -n "$ORIG_SRC" ] && "$MI" ime-set "$ORIG_SRC" 2>/dev/null
    "$MI" clip-restore "$WORK/clipboard.plist"
    # 끝나면 이 도구를 시킨 창을 다시 앞으로 (AGENTS.md `# 실행 환경`).
    HYG_FRONT=${HYG_FRONT:-}
    . "$ROOT/tool/stress/hygiene.sh"
    hygiene_raise_launcher
}
trap cleanup EXIT
trap 'exit 130' INT TERM
"$MI" ime-ascii || die "영문 입력 소스로 못 바꿨다"

# 다이얼로그 창 = dev 판의 창 중 터미널 창이 아닌 것. "w h x y" (pt) 를 낸다.
# 터미널 창의 크기 ("WxH") — 다이얼로그와 가르는 데 쓴다. 기본 config 를 만들 때 한 번 잰다. 시작 안내는
# 터미널 창과 함께 떠서, 이것이 없으면 터미널 창을 다이얼로그로 잡는다.
TERM_SIZE=
dlg_row() {
    "$CC" --list 2>/dev/null | grep 'me\.ensky0\.tildaz\.dev ' | { [ -n "$TERM_SIZE" ] && grep -v " $TERM_SIZE " || cat; } |
        sed -n 's/.* \([0-9]*\)x\([0-9]*\)  *\(-\{0,1\}[0-9]*\),\(-\{0,1\}[0-9]*\).*/\1 \2 \3 \4/p' | head -1
}
wait_dlg() { local i r; for i in $(seq 40); do r=$(dlg_row); [ -n "$r" ] && { echo "$r"; return 0; }; sleep 0.25; done; return 1; }
wait_nodlg() { local i; for i in $(seq 20); do [ -z "$(dlg_row)" ] && return 0; sleep 0.25; done; return 1; }
MENUBAR_PX=66     # 메뉴 막대 높이 (2x 화면의 px). 화면 맨 위에 닿은 그림에서 잘라 낸다
shot() {
    local name=$1 r b
    r=$(wait_dlg) || { echo "MISS $name — 다이얼로그 창이 없다"; return 1; }
    sleep 0.5; r=$(dlg_row)
    # shellcheck disable=SC2086
    set -- $r
    "$BD" & b=$!
    sleep 0.6
    screencapture -x -R "$3,$4,$1,$2" "$OUT/$name.png"
    kill $b 2>/dev/null; wait $b 2>/dev/null
    if [ "$4" -le 0 ]; then
        if command -v magick >/dev/null; then magick "$OUT/$name.png" -gravity North -chop "0x$MENUBAR_PX" "$OUT/$name.png" 2>/dev/null
        else echo "INFO $name — 메뉴 막대가 함께 찍혔다 (ImageMagick 이 없어 자르지 않았다)"; fi
    fi
    echo "SHOT $name 창 $(( $1 - 150 ))x$(( $2 - 150 ))pt"
}
snd() { "$MI" send "$@" --gap 80 --pid "$TPID" || die "키를 보내지 못했다 ($*) — 포커스가 대상 창에 없다"; }
mods() {
    if [ "$1" != none ] && [ "$("$MI" front)" != "$TPID" ]; then die "수식키를 보내지 않았다 ($1) — 포커스가 대상 창에 없다"; fi
    "$MI" mods "$1"
}
wait_front() {
    local pid=$1 i r
    for i in $(seq 12); do [ "$("$MI" front)" = "$pid" ] && return 0; sleep 0.25; done
    r=$("$MI" window "$pid") || return 1
    # shellcheck disable=SC2086
    set -- $r
    "$MI" click $(($1 + $3 / 2)) $(($2 + $4 / 2)) --pid "$pid" || return 1
    for i in $(seq 8); do [ "$("$MI" front)" = "$pid" ] && return 0; sleep 0.25; done
    return 1
}
# $1 = instance, $2 = 앱 (기본 $APP), $3 = HOME (기본 그대로)
start_worker() {
    local inst=${1:-0} app=${2:-$APP} home=${3:-} i
    open -n -a "$app" ${home:+--env HOME="$home"} --env XDG_CONFIG_HOME="$CFG" --args --instance "$inst"
    WPID=
    for i in $(seq 40); do
        WPID=$(pgrep -f "$app/Contents/MacOS/tildaz --instance $inst" | head -1); [ -n "$WPID" ] && break; sleep 0.25
    done
    [ -n "$WPID" ] || die "worker 가 뜨지 않았다"
    TPID=$WPID
}
# 터미널 창이 뜨고 포커스를 받을 때까지. 시작 안내가 떠 있으면 멈춘다.
ready_worker() {
    sleep 2.5
    "$MI" window "$WPID" >/dev/null || die "worker 창이 없다 (shell 이 바로 끝났을 수 있다)"
    [ -n "$(dlg_row)" ] && die "시작할 때 다이얼로그가 떴다 — 기본 config 가 깨끗하지 않다"
    wait_front "$WPID" || die "worker 창이 포커스를 못 얻었다"
    snd right
}
# 이번 판의 기본 config 를 한 벌 만든다 (worker 를 잠깐 띄워서).
TEMPLATE=$WORK/template.toml
make_template() {
    rm -rf "$CFG"; start_worker 0; sleep 3
    TERM_SIZE=$("$MI" window "$WPID" | awk '{print $3"x"$4}')
    kill_tz
    [ -n "$TERM_SIZE" ] || die "터미널 창 크기를 못 읽었다"
    [ -f "$CFGDIR/config_0.toml" ] || die "기본 config 가 생기지 않았다"
    cp "$CFGDIR/config_0.toml" "$TEMPLATE"
}
fresh_cfg() { rm -rf "$CFG"; mkdir -p "$CFGDIR"; cp "$TEMPLATE" "$CFGDIR/config_0.toml"; }

cmd_key() {
    fresh_cfg
    XDG_CONFIG_HOME="$CFG" "$APP/Contents/MacOS/tildaz" --key >/dev/null 2>&1 & TPID=$!
    wait_dlg >/dev/null; wait_front "$TPID" || die "도구 창이 포커스를 못 얻었다"
    shot 03_key-tool-empty
    mods ctrl; sleep 0.3; shot 04_key-tool-modifier; mods none; sleep 0.2
    snd ctrl+shift+t; shot 05_key-tool-name
    snd return; shot 06_key-tool-copied
    snd code:74; shot 07_key-tool-unusable       # 음량 키 — 쓸 수 없는 키 (VolumeMute)
    snd escape; kill_tz
}
cmd_worker() {
    local i
    # About — 경로에 홈 폴더 이름이 안 나오게 앱 사본 · 임시 HOME 으로.
    fresh_cfg; start_worker 0 "$APP2" "$HOME2"; ready_worker
    snd shift+cmd+i; shot 01_about; snd return; wait_nodlg; kill_tz

    fresh_cfg
    # shell 을 지울 수 있는 경로로 둔다. `/bin/zsh` 를 복사한 것은 뜨자마자 죽어서 래퍼를 쓴다.
    printf '#!/bin/sh\nexec /bin/zsh "$@"\n' > "$CFG/mysh"; chmod +x "$CFG/mysh"
    sed -i '' "s|^shell .*|shell            = \"$CFG/mysh\"|" "$CFGDIR/config_0.toml"
    start_worker; ready_worker
    snd cmd+t; sleep 1.5
    snd cmd+q; shot 02_quit-confirm; snd escape; wait_nodlg
    for i in 1 2 3 4 5 6 7 8 9 10; do snd opt+cmd+right; sleep 0.7; [ -n "$(dlg_row)" ] && break; done
    shot 17_pane-split-refused; snd return; wait_nodlg
    for i in $(seq 34); do snd cmd+t; sleep 0.45; [ -n "$(dlg_row)" ] && break; done
    shot 18_tab-limit; snd return; wait_nodlg
    snd cmd+w; sleep 0.8; rm -f "$CFG/mysh"
    snd cmd+t; shot 19_shell-not-found; snd return; wait_nodlg
    # 새 인스턴스 — worker 0 이 떠 있을 때 launcher 를 한 번 더.
    XDG_CONFIG_HOME="$CFG" "$APP/Contents/MacOS/tildaz" >/dev/null 2>&1 &
    shot 08_new-instance-empty
    wait_front "$WPID" || die "새 인스턴스 창이 포커스를 못 얻었다"
    snd f10; shot 09_new-instance-in-use
    mods ctrl+opt; snd ctrl+opt+bracketright; mods none; shot 10_new-instance-name
    snd escape; wait_nodlg; kill_tz
}
# $1 = 그림 이름, 나머지 = config 를 고치는 sed 식
notice() {
    local name=$1 e; shift
    fresh_cfg
    for e in "$@"; do sed -i '' -e "$e" "$CFGDIR/config_0.toml"; done
    start_worker; shot "$name"; kill_tz
}
cmd_notice() {
    notice 12_startup-notice-one '/^new_tab /d'
    notice 13_startup-notice-many '/^\[keys\]/,$ { /^\[keys\]/!d; }'
    notice 14_config-unknown-key '1i\
bogus_key = 1
'
    notice 15_config-bad-value 's/^theme .*/theme            = "NoSuchTheme"/'
    notice 16_config-syntax-error '1i\
hotkey = = "broken
'
    # hotkey 가 다른 인스턴스와 겹침 — 0 번이 떠 있을 때 같은 hotkey 의 1 번을 띄운다.
    fresh_cfg; start_worker 0; sleep 2.5
    cp "$CFGDIR/config_0.toml" "$CFGDIR/config_1.toml"
    start_worker 1; shot 11_startup-notice-hotkey-in-use; kill_tz
}
# 바이너리를 직접 띄우면 앱의 입력 모니터링 권한을 못 써서 권한 안내가 뜬다.
cmd_perm() {
    fresh_cfg
    XDG_CONFIG_HOME="$CFG" "$APP/Contents/MacOS/tildaz" --instance 0 >/dev/null 2>&1 &
    shot 22_permission-required; kill_tz
}

echo "앱: $APP · 그림: $OUT · 작업 폴더: $WORK"
make_template
case $MODE in
    key) cmd_key ;;
    worker) cmd_worker ;;
    notice) cmd_notice ;;
    perm) cmd_perm ;;
    all) cmd_key; cmd_worker; cmd_notice; cmd_perm ;;
esac
echo "끝 — $(ls "$OUT"/*.png 2>/dev/null | wc -l | tr -d ' ') 장"
