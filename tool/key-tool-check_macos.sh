#!/bin/bash
# #869 · #870 — Key Identifier Tool 과 캡처 창의 입력기를 macOS 에서 합성 키로 재는 도구.
# Linux 판 (`tool/key-tool-check_linux.sh`) · Windows 판 (`tool/key-tool-check_windows.ps1`) 의 짝이다.
# 쓰는 법과 함정은 AGENTS.md 의 `# macOS — 합성 입력으로 …` 절에 있다.
#
#   tool/key-tool-check_macos.sh                 # 다섯 모드 전부 (3 분쯤)
#   tool/key-tool-check_macos.sh key             # `tildaz --key` — 창 하나 · stdout · 클립보드 · 수식키 · 쓸 수 없는 키
#   tool/key-tool-check_macos.sh menu            # `⋯` 메뉴 → 도구 · Copy · Close 클릭 · 전역 hotkey 가 멈추는지
#   tool/key-tool-check_macos.sh newinst         # 새 인스턴스 창이 예전과 같은지
#   tool/key-tool-check_macos.sh ime             # 한글 입력 소스 — 도구 · 종료 확인 창 (#870)
#   tool/key-tool-check_macos.sh keys            # `[keys]` 에 새 이름을 적으면 도는지 · macOS 에 없는 키는 거부되는지 (#873)
#   tool/key-tool-check_macos.sh --app zig-out/TildaZ-dev.app key
#
# 환경변수: TZKT_WORK (작업 폴더 · 기본 $TMPDIR/tildaz-keytool).
#
# **판정은 앱의 자세한 로그 한 줄로 한다** (Linux 판과 같다). 캡처 창은 직접 그려서 밖에서 글자를 읽을 수
# 없다. 앱이 `TILDAZ_VERBOSE` 에서 `[dialog] prompt state field="…" kind=… status="…" tone=… accept=…` 를
# 남기고 (`log.logPromptState`), 이 도구는 그 줄을 읽는다. 복사한 이름은 `--key` 의 stdout 과 클립보드
# (`pbpaste`) 로 본다.
#
# 건드리는 것과 되돌리는 것 —
#   - config 는 `XDG_CONFIG_HOME` 을 작업 폴더로 돌려 격리한다. 로그는 dev 판의 `~/Library/Logs/tildaz-dev/`.
#   - 입력 소스를 ASCII 배열로 바꿨다가 (ime 모드는 2벌식으로도) 끝에 원래 것으로 되돌린다.
#   - 클립보드는 **모든 형식째** 저장했다가 되돌린다 (`mac-input clip-save` — `pbpaste` 는 글자만 되돌린다).
#   - dev 판만 잰다. 릴리즈 판은 평소 쓰는 instance 0 과 config · 프로세스가 겹친다.
#
# 전제 —
#   - 이 스크립트를 띄운 터미널 앱에 손쉬운 사용 권한 (`mac-input check`), dev 앱에 입력 모니터링 권한.
#   - 화면이 잠겨 있지 않을 것. dev TildaZ 가 떠 있지 않을 것 (떠 있으면 멈춘다).
#   - 에이전트 셸이면 **샌드박스 밖에서** 돌린다 (AGENTS.md 의 macOS `open` 절).
#   - 실기라서 시작 전에 알리고 동의를 받는다 — 창이 여러 번 뜨고 합성 키 · 클릭이 나간다.
#
# **키와 클릭은 대상 앱이 받을 때만 보낸다** (`mac-input … --pid`). 시스템 확인 창이 포커스를 가져가거나
# 창이 안 뜬 채 보내면 사용자의 다른 앱에 타이핑된다. 그때는 한 글자도 보내지 않고 멈춘다.
#
# 못 보는 것 — 실제 음량 · 밝기 · Caps Lock (한/영) 키. 합성 키는 키보드 드라이버를 안 거친다. 화면에
# 보이는 모양 (문구가 접히는지 · 색) 도 안 본다 — `screencapture` 는 macOS 의 화면 캡처 확인 창을 띄울 수
# 있어서 이 도구는 찍지 않는다.
# 결과 줄은 `PASS <칸>` · `FAIL <칸>` · `INFO <관찰>` 이고 끝에 `RESULT <모드>: 통과 N · 실패 M` 을 낸다.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP=/Applications/TildaZ-dev.app
MODE=all
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        key|menu|newinst|ime|keys|all) MODE=$1; shift ;;
        *) sed -n 2,13p "$0"; exit 2 ;;
    esac
done
# `open -a` 는 상대 경로를 앱 *이름*으로 해석한다 — 절대 경로로 바꾼다.
APP="$(cd "$(dirname "$APP")" 2>/dev/null && pwd)/$(basename "$APP")"
EXE=$APP/Contents/MacOS/tildaz
die() { echo "$*" >&2; exit 2; }
[ -x "$EXE" ] || die "앱 없음: $APP  (dist/macos/build_and_install.sh)"
[ "$(basename "$APP")" = TildaZ-dev.app ] || die "dev 판 (TildaZ-dev.app) 만 잰다 — 릴리즈 판은 평소 쓰는 instance 0 과 겹친다"
NAME=tildaz-dev

TMP=${TMPDIR:-/tmp}
WORK=${TZKT_WORK:-${TMP%/}/tildaz-keytool}
CFG=$WORK/config
CFGDIR=$CFG/$NAME
LOG=$HOME/Library/Logs/$NAME/tildaz_0.log
KOREAN=com.apple.inputmethod.Korean.2SetKorean
mkdir -p "$WORK"
MI=$WORK/mac-input
if [ ! -x "$MI" ] || [ "$ROOT/tool/input_macos.m" -nt "$MI" ]; then
    clang -O2 -Wno-deprecated-declarations -framework ApplicationServices -framework Carbon \
          -o "$MI" "$ROOT/tool/input_macos.m" || exit 2
fi

if [ "$(ioreg -n Root -d1 -r 2>/dev/null | grep -c CGSSessionScreenIsLocked)" != "0" ]; then
    die "화면이 잠겨 있다 — 키가 잠금 화면으로 간다"
fi
"$MI" check || exit 2
pgrep -f "$EXE" >/dev/null && die "dev TildaZ 가 떠 있다 — 먼저 내린다: $(pgrep -f "$EXE" | tr '\n' ' ')"

PASS=0
FAIL=0
TPID=0          # 지금 키를 받을 프로세스 (도구 창 · worker)
WPID=0
ORIG_SRC=$("$MI" ime-get)
"$MI" clip-save "$WORK/clipboard.plist" >/dev/null || die "클립보드를 저장하지 못했다"

kill_tz() { pkill -f "$EXE" 2>/dev/null; sleep 0.7; }
cleanup() {
    "$MI" mods none
    kill_tz
    [ -n "$ORIG_SRC" ] && "$MI" ime-set "$ORIG_SRC" 2>/dev/null
    "$MI" clip-restore "$WORK/clipboard.plist"
    # 끝나면 측정을 시킨 창을 다시 앞으로 (AGENTS.md `# 실행 환경`).
    HYG_FRONT=${HYG_FRONT:-}
    . "$ROOT/tool/stress/hygiene.sh"
    hygiene_raise_launcher
}
trap cleanup EXIT
trap 'exit 130' INT TERM

"$MI" ime-ascii || die "영문 입력 소스로 못 바꿨다"
case "$("$MI" ime-get)" in
    com.apple.keylayout.*) ;;
    *) die "입력 소스가 ASCII 배열이 아니다: $("$MI" ime-get)" ;;
esac

ok() { PASS=$((PASS + 1)); echo "PASS $1"; }
no() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
info() { echo "INFO $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 — 기대 [$3] 실제 [$2]"; fi; }   # $1 칸 $2 실제 $3 기대
result() { echo "RESULT $1: 통과 $PASS · 실패 $FAIL"; [ $FAIL = 0 ]; }

# ── 키 · 클릭 ───────────────────────────────────────────────────────────────────────────────────────
# 포커스가 대상에 없으면 `mac-input` 이 보내지 않고 실패한다. 그러면 회차를 멈춘다 — 뒤의 키가 다른 앱으로 간다.
# `--gap 0` 은 키가 가끔 안 닿는다 (AGENTS.md) — 60 ms 를 둔다.
snd() { "$MI" send "$@" --gap 60 --pid "$TPID" || die "키를 보내지 못했다 ($*) — 포커스가 대상 창에 없다"; }
hid() { "$MI" send "$@" --gap 80 --hid --pid "$TPID" || die "키를 보내지 못했다 ($*) — 포커스가 대상 창에 없다"; }
# 수식키는 포커스를 따로 확인하고 보낸다 — `mac-input mods` 에는 `--pid` 가 없다 (그 파일의 주석).
# 떼는 것 (`none`) 은 포커스와 상관없이 보낸다 — 눌린 채 남기지 않는다.
mods() {
    if [ "$1" != none ] && [ "$("$MI" front)" != "$TPID" ]; then die "수식키를 보내지 않았다 ($1) — 포커스가 대상 창에 없다"; fi
    "$MI" mods "$1"
}
# 글자를 키 이름으로 바꿔 친다. `mac-input` 은 한 번에 64 키까지라 나눠 보낸다.
type_text() {
    local text=$1 i ch k keys=()
    for ((i = 0; i < ${#text}; i++)); do
        ch=${text:i:1}
        case "$ch" in
            [a-z0-9]) k=$ch ;;
            [A-Z]) k="shift+$(printf %s "$ch" | tr 'A-Z' 'a-z')" ;;
            ' ') k=space ;; /) k=slash ;; .) k=period ;; -) k=minus ;; _) k=shift+minus ;; '>') k=shift+period ;;
            *) die "type_text 가 모르는 글자: [$ch]" ;;
        esac
        keys+=("$k")
        if [ ${#keys[@]} = 48 ]; then snd "${keys[@]}"; keys=(); fi
    done
    [ ${#keys[@]} -gt 0 ] && snd "${keys[@]}"
}
# 대상 프로세스가 맨 앞이 될 때까지 기다린다. 안 되면 창 가운데를 눌러 본다.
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

# ── 로그 읽기 (Linux 판과 같다) ─────────────────────────────────────────────────────────────────────
MARK=0
mark() { MARK=$(wc -l < "$LOG" 2>/dev/null || echo 0); MARK=${MARK// /}; }
since() { tail -n +$((MARK + 1)) "$LOG" 2>/dev/null; }
state() { since | grep '\[dialog\] prompt state ' | tail -1 | sed 's/.*prompt state //'; }
states() { since | grep -c '\[dialog\] prompt state '; }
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
wait_log() {   # $1 패턴 — mark 뒤에 그 줄이 나올 때까지 최대 8 초
    local i; for i in $(seq 32); do since | grep -q "$1" && return 0; sleep 0.25; done; return 1
}
lines() { local n; n=$(wc -l < "$1" 2>/dev/null || echo 0); echo "${n// /}"; }

MOD_HINT="Now press another key."
UNUSABLE="This key cannot be used as a shortcut."

# ── 공통: worker 를 띄우고 도구를 여는 길 ───────────────────────────────────────────────────────────
start_worker() {   # KEEP_CFG=1 이면 있는 config 를 그대로 쓴다
    kill_tz
    [ "${KEEP_CFG:-}" = 1 ] || { rm -rf "$CFG"; mkdir -p "$CFG"; }
    mark
    # `open` 으로 띄운다 — 바이너리를 직접 띄우면 앱의 입력 모니터링 권한을 못 써서 전역 hotkey 가 안 먹는다.
    open -n -a "$APP" --env XDG_CONFIG_HOME="$CFG" --env TILDAZ_VERBOSE=1 --args --instance 0
    wait_log 'enter NSApp run loop' || die "worker 가 뜨지 않았다 — $LOG"
    sleep 1
    WPID=$(pgrep -f "$EXE --instance 0" | head -1)
    [ -n "$WPID" ] || die "worker 프로세스를 못 찾았다"
    since | grep -q '\[perm\] missing' && die "dev 앱에 권한이 없다 — $(since | grep '\[perm\]' | head -1)"
    TPID=$WPID
    wait_front "$WPID" || die "worker 창이 포커스를 못 얻었다 (다른 창이 덮고 있거나 시스템 확인 창이 떠 있다)"
    snd right; sleep 0.3      # 첫 키는 창을 깨우는 데 쓰일 수 있다
    # 포커스 확인 — 파일이 생겨야 시작한다.
    rm -f "$WORK/p"; type_text "touch $WORK/p"; snd return
    local i; for i in $(seq 24); do [ -f "$WORK/p" ] && break; sleep 0.25; done
    [ -f "$WORK/p" ] || die "합성 키가 셸에 닿지 않는다"
}
# 탭을 둘로 만들어 탭바가 있는 상태에서 잰다. `+ × ⋯` 는 탭이 하나여도 떠 있다 (#329).
two_tabs() { snd cmd+t; sleep 1.5; }
# 셸을 `cat` 으로 바꿔 둔다 — 그 뒤 터미널에 들어온 글자가 줄 단위로 파일에 쌓인다.
start_cat() { rm -f "$1"; type_text "cat > $1"; snd return; sleep 0.8; }
# `⋯` 를 눌러 메뉴를 열고 키보드로 `Key Identifier Tool` 을 고른다 (End = 맨 아래 Quit, 그 위 About, Update, 그 위 — #900 · #926).
open_tool_from_menu() {
    local r; r=$("$MI" window "$WPID") || return 1
    # shellcheck disable=SC2086
    set -- $r
    "$MI" click $(($1 + $3 - 13)) $(($2 + 14)) --pid "$WPID" || return 1
    sleep 0.6
    mark
    snd end up up up return
    wait_log 'open prompt title=Key Identifier Tool' || return 1
    sleep 0.6
    wait_front "$WPID"
}

# ── key: `tildaz --key` ─────────────────────────────────────────────────────────────────────────────
cmd_key() {
    OUT=$WORK/key; rm -rf "$OUT"; mkdir -p "$OUT" "$CFG"; PASS=0; FAIL=0
    kill_tz; mark
    XDG_CONFIG_HOME="$CFG" TILDAZ_VERBOSE=1 "$EXE" --key >"$OUT/stdout.txt" 2>"$OUT/stderr.txt" &
    local pid=$!
    TPID=$pid
    wait_log 'open prompt title=Key Identifier Tool'; sleep 0.6
    if kill -0 $pid 2>/dev/null && since | grep -q 'open prompt title=Key Identifier Tool'; then ok "B1 · B5 TildaZ 가 안 떠 있어도 창이 뜬다"; else no "B1 창이 뜬다"; fi
    if since | grep -q 'initial tab created\|enter NSApp run loop'; then no "B1 터미널 창은 안 뜬다 — 터미널을 만든 로그가 있다"
    else ok "B1 터미널 창은 안 뜬다"; fi
    if wait_front $pid; then ok "B1 창이 키보드 포커스를 받는다"; else no "B1 창이 키보드 포커스를 받는다"; kill $pid 2>/dev/null; result key; return 1; fi

    mark; mods ctrl; sleep 0.3
    want "A3 Ctrl 만 → 칸 ctrl · 안내" "ctrl" modifiers false notice "$MOD_HINT"
    mods ctrl+shift; sleep 0.3
    want "A4 Ctrl+Shift → 칸 ctrl+shift" "ctrl+shift" modifiers false notice "$MOD_HINT"
    snd ctrl+shift+t; sleep 0.3
    want "A5 그 상태에서 T → ctrl+shift+t" "ctrl+shift+t" name true -
    mark; mods ctrl; mods none; sleep 0.3
    check "A6 수식키를 떼도 이름이 남는다" "$(states)" 0
    mark; snd return; sleep 0.3
    want "A14 Return → Copied. · 창이 남는다" "ctrl+shift+t" name true notice "Copied."
    kill -0 $pid 2>/dev/null && ok "A14 창이 닫히지 않는다" || no "A14 창이 닫히지 않는다"
    check "A14 클립보드에 그 이름" "$(pbpaste)" "ctrl+shift+t"

    mark; mods ctrl; sleep 0.3; mods none; sleep 0.3
    want "A7 Ctrl 을 눌렀다 떼면 칸이 비워진다" "" empty false -
    mark; mods ctrl; mods ctrl+shift; sleep 0.3; mods ctrl; sleep 0.3
    want "A8 Ctrl+Shift 에서 Shift 만 떼면 ctrl" "ctrl" modifiers false notice "$MOD_HINT"
    mods none; sleep 0.3
    mark; mods opt+cmd; sleep 0.3
    want "macOS 수식키 이름은 opt · cmd" "opt+cmd" modifiers false notice "$MOD_HINT"
    mods none; sleep 0.3

    one() { mark; snd "$2"; sleep 0.3; want "$1" "$3" name true -; }   # $1 칸 $2 키 $3 기대 이름
    one "A9 수식키 없는 t → 이름 t (판정하지 않는다)" t t
    snd return; sleep 0.2
    one "A10 Ctrl+/" ctrl+slash "ctrl+/"
    snd return; sleep 0.2
    one "A10 Ctrl+Shift+=" ctrl+shift+equal "ctrl+shift+="
    one "⌘T → cmd+t" cmd+t "cmd+t"
    one "A11 Ctrl+Home → 낱말 (#873)" ctrl+home "ctrl+home"
    snd return; sleep 0.2
    one "A11 End → 낱말" end "end"
    one "A11 Ctrl+⌦ (fn+⌫) → 낱말 delete" ctrl+forwarddelete "ctrl+delete"
    one "A10 Ctrl+; → 글자 (#873)" ctrl+semicolon "ctrl+;"
    one "A10 ' → 글자" apostrophe "'"
    one "A10 , → 글자" comma ","
    one "A10 . → 글자" period "."
    one "A10 Ctrl+\\ → 낱말 backslash (TOML 문자열이 깨지지 않게)" ctrl+backslash "ctrl+backslash"
    one "A12 F13 → 낱말 (#873)" f13 "f13"
    one "숫자 패드 1 → 위치 표기" kp1 "[Numpad1]"
    # 메뉴 키는 Mac 자판에 없고 외장 PC 자판에서 keyCode 110 으로 온다 (`physical_key.zig`).
    one "메뉴 키 (keyCode 110) → 낱말 menu (#873)" code:110 "menu"
    mark; mods ctrl; snd ctrl+code:110; mods none; sleep 0.3
    want "Ctrl + 메뉴 키 → ctrl+menu" "ctrl+menu" name true -
    # 수식키와 함께 누른 Return · ⌫ · Esc 는 이름으로 잡힌다. 수식키 없이 누를 때만 창을 조작한다.
    one "⌥↵ → opt+enter (Copy 가 아니다)" opt+return "opt+enter"
    one "⇧↵ → shift+enter" shift+return "shift+enter"
    one "⌃⇧⌫ → 이름 (지우기가 아니다)" ctrl+shift+delete "ctrl+shift+backspace"
    one "⌃⎋ → 이름 (닫기가 아니다)" ctrl+esc "ctrl+escape"
    kill -0 $pid 2>/dev/null && ok "⌃⎋ 뒤에도 창이 열려 있다" || no "⌃⎋ 뒤에도 창이 열려 있다"
    # F 키 칸은 여기 없다 — 평소 쓰는 릴리즈 판의 전역 hotkey (`F1` …) 가 그 키를 먼저 가져가 창을 띄운다.
    # 도구는 같은 판의 hotkey 만 멈춘다. dev 판의 hotkey 는 `menu` 모드의 A18 이 본다.

    # 쓸 수 없는 키. 실제 음량 키는 키 이벤트가 아니라 시스템 이벤트로 와서 합성할 수 없다 — 그 키의
    # keyCode (`kVK_Mute` 74 등) 를 keyDown 으로 보낸다. keyDown 만으로는 소리가 바뀌지 않는다.
    local kc nm
    for kc in 74:VolumeMute 73:VolumeDown 72:VolumeUp; do
        nm=${kc#*:}; kc=${kc%:*}
        mark; snd "code:$kc"; sleep 0.3
        want "A13 음량 키 (keyCode $kc) → $nm · 빨간 안내 · Copy 막힘" "$nm" unusable false problem "$UNUSABLE"
    done
    # 누르고 있는 수식키는 칸에 남는다 (Windows 판의 A13d).
    mark; mods ctrl; snd ctrl+code:74; mods none; sleep 0.3
    want "A13d Ctrl + 음소거 → ctrl+VolumeMute · Copy 막힘" "ctrl+VolumeMute" unusable false problem "$UNUSABLE"
    # 표에 없는 키는 키 코드로 보인다 (일본어 숫자 패드의 `,` — keyCode 95).
    mark; snd code:95; sleep 0.3
    want "A13 이름표에 없는 키 (keyCode 95) → key code 95" "key code 95" unusable false problem "$UNUSABLE"
    local n; n=$(lines "$OUT/stdout.txt")
    mark; snd return; sleep 0.3
    check "A16 쓸 수 없는 키에서 Return 은 아무 일도 없다" "$(states) $(lines "$OUT/stdout.txt")" "0 $n"
    mark; snd delete; sleep 0.3
    want "A15 ⌫ → 칸과 상태 줄이 비워진다" "" empty false -
    mark; snd return; sleep 0.3
    check "A16 칸이 빈 채로 Return 은 아무 일도 없다" "$(lines "$OUT/stdout.txt")" "$n"

    # 관찰 — 판정하지 않고 적는다 (이슈의 "확인할 것").
    local k
    for k in code:104 code:102 code:57 code:63; do
        mark; snd "$k"; sleep 0.3
        if [ "$(states)" = 0 ]; then info "keyCode ${k#code:} → 반응 없음"; else info "keyCode ${k#code:} → 칸 [$(sfield)] kind=$(skind)"; fi
    done
    snd delete; sleep 0.2

    check "B2 stdout 에 복사한 이름이 한 줄씩" "$(tr '\n' ' ' < "$OUT/stdout.txt")" "ctrl+shift+t t ctrl+/ ctrl+home "
    snd esc
    local i code=X; for i in $(seq 20); do kill -0 $pid 2>/dev/null || break; sleep 0.25; done
    if kill -0 $pid 2>/dev/null; then no "B3 Esc 로 닫히고 프로세스가 끝난다"; kill -TERM $pid
    else wait $pid; code=$?; check "B3 Esc 로 닫히고 종료 코드 0" "$code" 0; fi
    check "B4 닫은 뒤 클립보드는 마지막으로 복사한 이름" "$(pbpaste)" "ctrl+home"
    result key
}

# ── menu: `⋯` 메뉴 → 도구 ──────────────────────────────────────────────────────────────────────────
cmd_menu() {
    OUT=$WORK/menu; rm -rf "$OUT"; mkdir -p "$OUT"; PASS=0; FAIL=0
    start_worker; two_tabs
    # 메뉴의 Return 과 도구의 키가 셸에 새는지 본다 (#871 은 Windows 결함이지만 같은 칸을 둔다).
    start_cat "$WORK/leak"
    if open_tool_from_menu; then ok "A2 메뉴 → Return 으로 도구가 뜬다 (Update 바로 위 항목)"; else no "A2 메뉴 → Return 으로 도구가 뜬다"; kill_tz; result menu; return 1; fi

    mark; mods ctrl; sleep 0.3
    want "A3 Ctrl 만 → 칸 ctrl · 안내" "ctrl" modifiers false notice "$MOD_HINT"
    snd ctrl+t; mods none; sleep 0.3
    want "A5 Ctrl+T" "ctrl+t" name true -

    # A18 — 도구가 뜬 동안 전역 hotkey 는 창을 숨기지 않고 칸에 잡힌다.
    local hk; hk=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' "$CFGDIR/config_0.toml" | head -1 | tr 'A-Z' 'a-z')
    mark; snd "$hk"; sleep 0.5
    # #919 — 쓰이는 키에는 그 쓰임이 붙는다 (본문 색 · Copy 는 그대로 된다). 줄바꿈은 로그에서 ` / ` 다.
    want "A18 전역 hotkey ($hk) 가 칸에 잡힌다 · 쓰임 줄 (#919)" "$hk" name true notice "TildaZ 0: hotkey"
    if since | grep -q '\[toggle\]'; then no "A18 터미널이 숨지 않는다 — toggle 로그가 있다"; else ok "A18 터미널이 숨지 않는다"; fi
    mark; snd cmd+t; sleep 0.3
    want "U1 [keys] 의 키 (⌘T) → 쓰임 줄 (#919)" "cmd+t" name true notice "TildaZ 0: new_tab"

    mark; snd ctrl+shift+equal; sleep 0.3
    if "$MI" button "$WPID" Copy >/dev/null; then
        sleep 0.5
        want "A14 Copy 를 마우스로 → Copied. · 창이 남는다" "ctrl+shift+=" name true notice "Copied."
        check "A14 클립보드에 그 이름" "$(pbpaste)" "ctrl+shift+="
    else no "A14 Copy 버튼을 못 찾았다"; fi
    mark
    if "$MI" button "$WPID" Close >/dev/null && wait_log 'dismiss kind=prompt'; then ok "A17 Close 를 마우스로 → 닫힌다"
    else no "A17 Close 를 마우스로 → 닫힌다"; wait_front "$WPID" && snd esc; fi
    sleep 0.6

    # 닫은 뒤에는 전역 hotkey 가 다시 창을 숨긴다 (대조). 숨기면 포커스가 떠나므로 다시 보이게 할 때는
    # 포커스를 보지 않고 보낸다 — 전역 hotkey 는 앱이 먼저 삼킨다.
    mark
    if wait_front "$WPID"; then
        snd "$hk"; sleep 0.6
        if since | grep -q '\[toggle\] hide'; then ok "A18 닫은 뒤에는 전역 hotkey 가 다시 창을 숨긴다"
        else no "A18 닫은 뒤에는 전역 hotkey 가 다시 창을 숨긴다 — toggle 로그가 없다"; fi
        since | grep -q '\[toggle\] hide' && { "$MI" send "$hk" --gap 60; sleep 0.8; }
    else no "A18 닫은 뒤 worker 창이 포커스를 되찾는다"; fi

    # 셸은 아직 `cat` 이다 — Ctrl+D 로 끝내고, 그동안 들어온 것이 없어야 한다.
    if wait_front "$WPID"; then
        snd ctrl+d; sleep 0.6
        check "메뉴의 Return · 도구의 키가 셸에 새지 않는다" "$(wc -c < "$WORK/leak" 2>/dev/null | tr -d ' ')" 0
    else no "worker 창이 포커스를 되찾지 못해 셸을 확인하지 못했다"; fi
    kill_tz
    result menu
}

# ── newinst: 새 인스턴스 창 ─────────────────────────────────────────────────────────────────────────
cmd_newinst() {
    OUT=$WORK/newinst; rm -rf "$OUT"; mkdir -p "$OUT"; PASS=0; FAIL=0
    start_worker
    local hk; hk=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' "$CFGDIR/config_0.toml" | head -1 | tr 'A-Z' 'a-z')
    mark
    # worker 0 이 떠 있으면 launcher 가 새-instance 요청을 보낸다. 창이 닫혀야 launcher 가 끝난다.
    XDG_CONFIG_HOME="$CFG" "$EXE" >"$OUT/launcher.out" 2>&1 &
    local lpid=$!
    if wait_log 'open prompt title=Create TildaZ Instance'; then ok "C1 새 인스턴스 창이 뜬다"; else no "C1 새 인스턴스 창이 뜬다"; kill $lpid 2>/dev/null; kill_tz; result newinst; return 1; fi
    sleep 0.6
    wait_front "$WPID" || { no "C1 새 인스턴스 창이 키보드 포커스를 받는다"; kill $lpid 2>/dev/null; kill_tz; result newinst; return 1; }

    mark; mods ctrl; sleep 0.2; mods none; sleep 0.2; snd t; snd ctrl+slash; snd code:74; sleep 0.3
    check "C2 Ctrl 만 · t · Ctrl+/ · 이름 없는 키에 반응하지 않는다" "$(states)" 0
    mark; snd "$hk"; sleep 0.4
    want "C3 이미 쓰는 hotkey ($hk) → 빨간 안내 · Create 막힘" "$hk" name false problem "Already used by TildaZ 0."
    mark; snd return; sleep 0.4
    since | grep -q 'dismiss kind=prompt' && no "C3 막힌 상태의 Return 은 닫지 않는다" || ok "C3 막힌 상태의 Return 은 닫지 않는다"
    mark; mods ctrl+opt; snd ctrl+opt+bracketright; mods none; sleep 0.3
    want "C4 Ctrl+Opt+] → 이름 · Create 활성 · 상태 줄 비움" "ctrl+opt+]" name true -
    mark; snd esc
    if wait_log 'dismiss kind=prompt'; then ok "C5 Esc 로 닫힌다"; else no "C5 Esc 로 닫힌다"; fi
    sleep 1.2
    [ -f "$CFGDIR/config_1.toml" ] && no "C5 취소하면 config_1.toml 이 안 생긴다" || ok "C5 취소하면 config_1.toml 이 안 생긴다"
    kill $lpid 2>/dev/null
    kill_tz
    result newinst
}

# ── ime: 한글 입력 소스 (#870) ──────────────────────────────────────────────────────────────────────
# macOS 는 #870 에서 고친 것이 없다 — "문제가 없다" 는 판정이 맞는지 보는 회차다.
# 한글 조합은 HID 소스로 보낸다 (`hid`). 기본 소스의 키는 2벌식에서 조합되지 않는다 (AGENTS.md).
cmd_ime() {
    OUT=$WORK/ime; rm -rf "$OUT"; mkdir -p "$OUT"; PASS=0; FAIL=0
    start_worker; two_tabs
    local recv=$WORK/recv
    start_cat "$recv"
    if ! "$MI" ime-set "$KOREAN" 2>/dev/null; then
        kill_tz; echo "RESULT ime: 건너뜀 — 한국어 2벌식 입력 소스가 켜져 있지 않다"; return 0
    fi
    sleep 0.6
    check "준비 — 입력 소스가 2벌식이다" "$("$MI" ime-get)" "$KOREAN"
    # 도구가 입력 소스를 직접 바꾼 직후의 첫 조합은 풀려 들어간다 (`ㅎㅏㄴ` — 2026-12-06 실측). 사람이
    # 단축키로 바꿀 때의 일이 아니라서 (AGENTS.md 의 #715 주의) 첫 줄은 버리는 줄로 쓴다.
    hid g k s; hid return; sleep 0.6
    # 대조: 터미널에서는 한글이 조합된다 (ㅎ ㅏ ㄴ → 한). Return 이 확정하고 줄을 넘긴다.
    hid g k s; hid return; sleep 0.6
    check "대조 — 터미널에서는 한글이 조합된다" "$(sed -n 2p "$recv")" "한"

    # D1 · D2 — 도구
    if open_tool_from_menu; then ok "한글 입력 소스에서 메뉴 → 도구가 뜬다"; else no "한글 입력 소스에서 메뉴 → 도구가 뜬다"; "$MI" ime-ascii; kill_tz; result ime; return 1; fi
    mark; snd t; sleep 0.3
    want "D1 한글 입력 소스에서 ㅅ 자리 → t" "t" name true -
    mods ctrl; snd ctrl+t; mods none; sleep 0.3
    want "D2 Ctrl + ㅅ 자리 → ctrl+t" "ctrl+t" name true -
    hid g k s; sleep 0.4
    want "D1 조합되는 키 (ㅎㅏㄴ) 도 도구가 받는다 — 마지막 키 s" "s" name true -
    snd esc; wait_log 'dismiss kind=prompt'; sleep 0.6
    check "D1 도구에서 친 글자가 터미널 줄을 만들지 않는다" "$(lines "$recv")" 2

    # D3 — 닫은 뒤 한/영 상태. 도구에서 친 글자가 터미널에 샜다면 이 줄이 "한" 이 아니다.
    check "D3 닫은 뒤 입력 소스가 2벌식 그대로" "$("$MI" ime-get)" "$KOREAN"
    if wait_front "$WPID"; then
        hid g k s; hid return; sleep 0.6
        check "D3 닫은 뒤 터미널에 여전히 한글이 들어간다 (도구의 글자가 새지 않았다)" "$(sed -n 3p "$recv")" "한"
    else no "D3 닫은 뒤 worker 창이 포커스를 되찾는다"; fi

    # D5 — 종료 확인 창 (`⌘Q`). 떠 있는 동안 친 글자가 터미널에 안 들어가고 Esc 로 취소된다.
    if wait_front "$WPID"; then
        snd cmd+q; sleep 1
        if kill -0 "$WPID" 2>/dev/null && wait_front "$WPID"; then
            hid g k s; sleep 0.4; snd esc; sleep 0.8
            kill -0 "$WPID" 2>/dev/null && ok "D5 Esc 로 취소 — 앱이 살아 있다" || no "D5 Esc 로 취소 — 앱이 살아 있다"
            if kill -0 "$WPID" 2>/dev/null && wait_front "$WPID"; then
                hid return; sleep 0.6
                check "D5 종료 확인 창에서 친 글자가 터미널에 들어가지 않는다 (다음 줄이 빈 줄)" "$(lines "$recv")|$(sed -n 4p "$recv")" "4|"
            fi
        else no "D5 ⌘Q 뒤 앱이 살아 있다 (종료 확인 창이 떠야 한다)"; fi
    fi

    "$MI" ime-ascii; sleep 0.3
    kill -0 "$WPID" 2>/dev/null && wait_front "$WPID" && { snd ctrl+d; sleep 0.4; }
    kill_tz
    result ime
}

# ── keys: `[keys]` 에 새 이름을 적으면 도는가 (#873) ───────────────────────────────────────────────
# Windows 판 `-Mode keys` 의 짝이다. 탭이 생기고 닫혔는지는 셸의 `tty` 로 본다 — 탭마다 셸이 달라서
# 새 탭이면 다른 값이 나오고, 닫으면 처음 값으로 돌아온다.
tty_now() {
    rm -f "$WORK/tty"; type_text "tty > $WORK/tty"; snd return
    local i; for i in $(seq 24); do [ -s "$WORK/tty" ] && break; sleep 0.25; done
    cat "$WORK/tty" 2>/dev/null
}
set_keys() { local e; for e in "$@"; do sed -i '' -e "$e" "$CFGDIR/config_0.toml"; done; }
cmd_keys() {
    OUT=$WORK/keys; rm -rf "$OUT"; mkdir -p "$OUT"; PASS=0; FAIL=0
    start_worker; kill_tz        # 앱이 기본 config 를 만들게 한 번 띄웠다 내린다
    set_keys 's|^new_tab .*|new_tab = ["cmd+;", "ctrl+menu"]|' 's|^close_tab .*|close_tab = ["cmd+home"]|'
    KEEP_CFG=1 start_worker
    check "K0 새 이름을 적은 config 를 읽는다 — 시작 안내 없음" "$(since | grep -c 'notice shown')" 0
    local t0 t1 t2 t3
    t0=$(tty_now)
    snd cmd+semicolon; sleep 1.5; t1=$(tty_now)
    if [ -n "$t1" ] && [ "$t1" != "$t0" ]; then ok "K1 ⌘; — 새 탭 ($t0 → $t1)"; else no "K1 ⌘; — 새 탭 — tty [$t0] → [$t1]"; fi
    snd cmd+home; sleep 1.2; t2=$(tty_now)
    check "K2 ⌘Home — 탭 닫기 (처음 셸로 돌아온다)" "$t2" "$t0"
    mods ctrl; snd ctrl+code:110; mods none; sleep 1.5; t3=$(tty_now)
    if [ -n "$t3" ] && [ "$t3" != "$t0" ]; then ok "K3 Ctrl+메뉴 키 — 새 탭 ($t0 → $t3)"; else no "K3 Ctrl+메뉴 키 — 새 탭 — tty [$t0] → [$t3]"; fi
    kill_tz

    # macOS 에는 PrintScreen · ScrollLock · Pause 자리가 없다 (F13 · F14 · F15 로 온다). 적으면 시작
    # 안내가 거부한 줄을 알린다. 안내 창이 키보드를 받으므로 셸 확인 없이 로그만 본다.
    set_keys 's|^new_tab .*|new_tab = ["ctrl+printscreen"]|' 's|^close_tab .*|close_tab = ["ctrl+scrolllock"]|' \
             's|^copy .*|copy = ["ctrl+pause"]|' 's|^open_log .*|open_log = ["ctrl+[F21]"]|'
    mark
    open -n -a "$APP" --env XDG_CONFIG_HOME="$CFG" --env TILDAZ_VERBOSE=1 --args --instance 0
    if wait_log 'notice shown'; then ok "K4 macOS 에 없는 키를 적으면 시작 안내가 뜬다"; else no "K4 macOS 에 없는 키를 적으면 시작 안내가 뜬다"; fi
    local w
    for w in printscreen scrolllock pause; do
        check "K4 ctrl+$w — F13~F15 로 온다는 이유 (#875)" \
            "$(since | grep '\[config\]' | grep -i "\"ctrl+$w\"" | sed 's/.*(\(.*\))$/\1/')" "macOS sends this key as F13, F14 or F15"
    done
    check "K4 ctrl+[F21] — macOS 에 없는 키라는 이유 (#875)" \
        "$(since | grep '\[config\]' | grep -F '"ctrl+[F21]"' | sed 's/.*(\(.*\))$/\1/')" "macOS has no such key"
    since | grep '\[config\]' | cut -c1-220 > "$OUT/notice.txt"
    WPID=$(pgrep -f "$EXE --instance 0" | head -1); TPID=$WPID
    [ -n "$WPID" ] && wait_front "$WPID" && snd return
    kill_tz
    result keys
}

cmd_all() {
    local bad=0
    cmd_key || bad=1
    cmd_menu || bad=1
    cmd_newinst || bad=1
    cmd_ime || bad=1
    cmd_keys || bad=1
    [ $bad = 0 ] && echo "RESULT all: 모두 통과" || echo "RESULT all: 실패 있음"
    return $bad
}

# 다른 검사 도구가 위의 준비 · 함수만 빌려 쓴다 (`tool/last-tab-check_macos.sh`).
[ "${TZKT_LIB:-}" = 1 ] && return 0

echo "앱: $APP · 원래 입력 소스: $ORIG_SRC · 작업 폴더: $WORK"
case "$MODE" in
    key) cmd_key ;;
    menu) cmd_menu ;;
    newinst) cmd_newinst ;;
    ime) cmd_ime ;;
    keys) cmd_keys ;;
    all) cmd_all ;;
esac
