#!/bin/bash
# #877 — 마지막 탭이 닫힐 때의 동작 (`on_last_tab_close`) 을 macOS 에서 합성 키로 재는 도구.
# 쓰는 법과 함정은 AGENTS.md 의 `# macOS — 합성 입력으로 …` 절에 있다.
#
#   tool/last-tab-check_macos.sh                              # /Applications/TildaZ-dev.app · 1 분쯤
#   tool/last-tab-check_macos.sh --app zig-out/TildaZ-dev.app
#
# 준비 (격리 config · 입력 소스 · 클립보드 · 포커스 가드) 와 키를 보내는 함수는
# `tool/key-tool-check_macos.sh` 것을 그대로 쓴다. 전제와 되돌리는 것도 그 도구와 같다 —
# dev 판만 재고, dev TildaZ 가 떠 있으면 시작하지 않고, 실기라서 시작 전에 알린다.
#
# 판정은 셋이다 — 앱 로그 (`[tab] last tab closed …` · `[toggle] show`), 프로세스가 살아 있는가,
# 셸의 현재 폴더 (닫기 전에 `/tmp` 로 옮겨 둔다 — 새 셸이면 거기가 아니다). `tty` 는 못 쓴다 —
# 닫힌 셸의 이름을 새 셸이 그대로 물려받는다.
#
# 못 보는 것 — 탭바의 `×`. 탭바는 탭이 둘 이상일 때만 보여서 `×` 로는 마지막 탭을 닫을 수 없다.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TZKT_LIB=1
# shellcheck disable=SC1091
. "$ROOT/tool/key-tool-check_macos.sh"

HK=""
alive() { kill -0 "$WPID" 2>/dev/null; }
# 숨긴 창을 전역 hotkey 로 다시 띄운다. 숨은 동안은 포커스가 없어서 포커스를 보지 않고 보낸다.
show_again() { mark; "$MI" send "$HK" --gap 60; wait_log '\[toggle\] show' && wait_front "$WPID"; }
pwd_now() {
    rm -f "$WORK/pwd"; type_text "pwd > $WORK/pwd"; snd return
    local i; for i in $(seq 24); do [ -s "$WORK/pwd" ] && break; sleep 0.25; done
    cat "$WORK/pwd" 2>/dev/null
}
# 닫을 셸에 표시를 남긴다 — 현재 폴더를 `/tmp` 로.
brand_shell() { type_text "cd /tmp"; snd return; sleep 0.3; }
# $1 칸 이름. 숨김 → 살아 있음 → 다시 띄우면 새 셸.
expect_hidden_then_new_shell() {
    if wait_log 'last tab closed — opened a new shell, window hidden'; then ok "$1 — 새 셸을 띄우고 창을 숨긴다"
    else no "$1 — 숨김 로그가 없다"; fi
    sleep 0.5
    if alive; then ok "$1 — 앱이 살아 있다"; else no "$1 — 앱이 끝났다"; return 1; fi
    check "$1 — 창을 숨겼다" "$(since | grep -c '\[toggle\] hide')" 1
    if show_again; then ok "$1 — hotkey 로 다시 뜬다"; else no "$1 — hotkey 로 다시 뜨지 않는다"; return 1; fi
    local d; d=$(pwd_now)
    case "$d" in
        "" | /tmp | /private/tmp) no "$1 — 새 셸이 아니다 — 현재 폴더 [$d]" ;;
        *) ok "$1 — 새 셸이다 (현재 폴더 $d)" ;;
    esac
}
wait_gone() { local i; for i in $(seq 32); do pgrep -f "$EXE --instance $1" >/dev/null || return 0; sleep 0.25; done; return 1; }

echo "앱: $APP · 원래 입력 소스: $ORIG_SRC · 작업 폴더: $WORK"
PASS=0; FAIL=0
start_worker
HK=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' "$CFGDIR/config_0.toml" | head -1 | tr 'A-Z' 'a-z')
check "L0 새 config 의 기본값은 quit (#900)" "$(grep -c '^on_last_tab_close = "quit"' "$CFGDIR/config_0.toml")" 1
check "L0 새 config 맨 위가 Key Identifier Tool 을 안내한다 (#879)" "$(head -3 "$CFGDIR/config_0.toml" | grep -c 'Key Identifier Tool')" 1
# #900 — 기본값이 quit 이 됐다. 아래 L1~L4 는 hide 를 재므로 적고 다시 띄운다.
sed -i '' -e 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' "$CFGDIR/config_0.toml"
KEEP_CFG=1 start_worker

T0=$(tty_now)
# 대조 — 탭이 둘이면 하나를 끝내도 숨기지 않는다.
snd cmd+t; sleep 1.5; mark
type_text "exit"; snd return; sleep 1.5
check "L1 탭이 둘일 때 exit — 숨기지 않는다" "$(since | grep -c 'last tab closed')" 0
check "L1 탭이 둘일 때 exit — 처음 셸로 돌아온다" "$(tty_now)" "$T0"

brand_shell; mark; type_text "exit"; snd return
expect_hidden_then_new_shell "L2 셸에서 exit"
if alive; then
    brand_shell; mark; snd cmd+w
    expect_hidden_then_new_shell "L3 탭 닫기 단축키 (⌘W)"
fi
if alive; then
    brand_shell; mark; snd shift+cmd+x
    expect_hidden_then_new_shell "L4 pane 닫기 단축키 (⇧⌘X)"
fi
# 숨긴 뒤 한참 지나 닫힌 셸의 종료 알림이 와도 새 셸은 남는다 (#877 — 알림이 탭 주소로 오던 결함).
if alive; then
    sleep 1.5
    check "L4 닫은 뒤에도 새 셸이 그대로다" "$(pwd_now | grep -c .)" 1
fi
kill_tz

# quit 설정 — 예전처럼 끝난다.
sed -i '' -e 's|^on_last_tab_close .*|on_last_tab_close = "quit"|' "$CFGDIR/config_0.toml"
KEEP_CFG=1 start_worker
mark; type_text "exit"; snd return
if wait_gone 0; then ok "L5 quit 설정 — exit 로 앱이 끝난다"; else no "L5 quit 설정 — 앱이 남아 있다"; fi
check "L5 quit 설정 — 새 셸을 띄우지 않는다" "$(since | grep -c 'opened a new shell')" 0
kill_tz

# 셸이 뜨자마자 끝나는 경우 — 한 번 이어 간 뒤, 숨긴 채 또 끝나면 그만둔다.
sed -i '' -e 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' -e 's|^shell .*|shell            = "/usr/bin/false"|' "$CFGDIR/config_0.toml"
mark
open -n -a "$APP" --env XDG_CONFIG_HOME="$CFG" --env TILDAZ_VERBOSE=1 --args --instance 0
if wait_gone 0; then ok "L6 곧바로 끝나는 셸 — 되풀이하지 않고 앱이 끝난다"; else no "L6 곧바로 끝나는 셸 — 앱이 남아 있다"; fi
check "L6 곧바로 끝나는 셸 — 한 번만 이어 갔다" "$(since | grep -c 'opened a new shell')" 1
check "L6 곧바로 끝나는 셸 — 그만둔 이유를 남긴다" "$(since | grep -c 'quitting instead of retrying')" 1
kill_tz

# `-e` 실행 — 설정과 무관하게 끝난다 (측정 · 검사 도구가 프로세스 종료를 기다린다).
printf '#!/bin/sh\nsleep 2\n' > "$WORK/short.sh"; chmod +x "$WORK/short.sh"
sed -i '' -e 's|^shell .*|shell            = "/bin/zsh"|' "$CFGDIR/config_0.toml"
open -n -a "$APP" --env XDG_CONFIG_HOME="$CFG" --args --instance 9 -e "$WORK/short.sh"
sleep 1.5
if pgrep -f "$EXE --instance 9" >/dev/null; then ok "L7 -e 실행 — 떴다"; else no "L7 -e 실행 — 뜨지 않았다"; fi
if wait_gone 9; then ok "L7 -e 실행 — 프로그램이 끝나면 앱도 끝난다"; else no "L7 -e 실행 — 앱이 남아 있다"; fi
kill_tz

# ── #900 — 새 기본값 · 자동 실행만 숨김 · 메뉴의 Quit TildaZ ──────────────────────────────────────────
# 새 config (사람이 띄운 실행) — 숨지 않고, 기본값 quit 이라 exit 로 끝난다.
start_worker
check "Q1 새 config 의 auto_start_hidden 기본값은 true" "$(grep -c '^auto_start_hidden = true' "$CFGDIR/config_0.toml")" 1
check "Q1 사람이 띄운 실행은 숨기지 않는다" "$(since | grep -c 'auto_start_hidden — started at login')" 0
mark; type_text "exit"; snd return
if wait_gone 0; then ok "Q2 기본값 quit — exit 로 앱이 끝난다"; else no "Q2 기본값 quit — 앱이 남아 있다"; fi
check "Q2 기본값 quit — 새 셸을 띄우지 않는다" "$(since | grep -c 'opened a new shell')" 0
kill_tz

# 로그인 자동 실행 — launcher 를 `--autostart` 로 부른다. dev 판은 auto_start 기본이 false 라 켠다
# (launcher 는 auto_start 가 꺼진 config 를 자동 실행으로 띄우지 않는다).
sed -i '' -e 's|^auto_start .*|auto_start        = true|' "$CFGDIR/config_0.toml"
mark
open -n -a "$APP" --env XDG_CONFIG_HOME="$CFG" --env TILDAZ_VERBOSE=1 --args --autostart
if wait_log 'enter NSApp run loop'; then
    sleep 1.5
    WPID=$(pgrep -f "$EXE --instance 0" | head -1); TPID=$WPID
    check "Q3 launcher 가 worker 에 --autostart 를 넘긴다" "$(ps -o args= -p "$WPID" | grep -c -- '--autostart')" 1
    check "Q3 자동 실행은 숨긴 채 시작한다" "$(since | grep -c 'auto_start_hidden — started at login')" 1
    check "Q3 창이 맨 앞에 오지 않는다" "$([ "$("$MI" front)" = "$WPID" ] && echo front || echo back)" back
    if show_again; then ok "Q4 hotkey 로 처음 뜬다"; else no "Q4 hotkey 로 뜨지 않는다"; fi
    # 메뉴의 Quit TildaZ — 맨 아래 항목이다 (End). `⋯` 는 탭이 하나여도 떠 있다 (#329). 탭을 둘로 만드는 것은 종료 확인 창을 보려는 것이다 (#900).
    two_tabs
    r=$("$MI" window "$WPID")
    # shellcheck disable=SC2086
    set -- $r
    "$MI" click $(($1 + $3 - 13)) $(($2 + 14)) --pid "$WPID" || no "Q5 ⋯ 를 누르지 못했다"
    sleep 0.6; mark
    snd end return; sleep 1
    if alive; then ok "Q5 메뉴 Quit — 종료 확인을 묻는다"; else no "Q5 메뉴 Quit — 확인 없이 끝났다"; fi
    wait_front "$WPID"; snd return
    if wait_gone 0; then ok "Q5 메뉴 Quit — 확인하면 앱이 끝난다"; else no "Q5 메뉴 Quit — 앱이 남아 있다"; fi
else
    no "Q3 자동 실행 — worker 가 뜨지 않았다"
fi
kill_tz
result lasttab
