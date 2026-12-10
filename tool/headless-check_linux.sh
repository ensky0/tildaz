#!/bin/bash
# #583 — headless sway · nested compositor 로 Linux 몫을 자동 검증하는 회차 모음 (AGENTS.md `# Linux — headless sway …` 절).
# 사용자 세션 (KWin) 을 건드리지 않는다: 격리 runtime dir · 격리 XDG config/state · 가상 키보드는 headless sway 로만 간다.
#
#   tool/headless-check_linux.sh up                  # headless sway 1600x1000 + vkbd 데몬 (한 번)
#   tool/headless-check_linux.sh tabs                # A8  — Alt+1~9 탭 전환 (탭마다 cat > tab_N.txt · 파일로 판정)
#   tool/headless-check_linux.sh confirm             # A7  — Alt+F4 확인 다이얼로그 펌프 중 SIGTERM (#521)
#   tool/headless-check_linux.sh prompt              # A7  — 새 instance 핫키 캡처 다이얼로그 펌프 중 SIGTERM (#521)
#   tool/headless-check_linux.sh first-run           # #620 — config 없는 첫 실행에서 창 안 단축키가 먹는지
#   tool/headless-check_linux.sh scale               # A5  — 배율 1.25 · 1.5 · 2.0 · 1.7 의 띠 화면 전이 행 (#539)
#   tool/headless-check_linux.sh seat-replug         # #347 — 가상 키보드를 뽑았다 꽂은 뒤에도 키가 닿는지 (wl_keyboard 재생성)
#   tool/headless-check_linux.sh compositor-exit     # #613 — compositor 가 먼저 끝나면 정상 종료 (exit 0 · failed to start 없음). sway 를 내리니 마지막에
#   tool/headless-check_linux.sh launcher-fatal gnome|cinnamon   # A2 — nested GNOME / Cinnamon 의 xdg_toplevel fatal 다이얼로그 (#577)
#   tool/headless-check_linux.sh actions             # #692 — 공통 처리부 (app_actions.zig) 로 옮긴 액션을 단축키로 눌러 로그 · 셸로 판정
#   tool/headless-check_linux.sh key-bytes [legacy|mok2]   # #684 — Ctrl + 기호 · 숫자 · Space 의 PTY 바이트 (표: tool/key-bytes-cases.tsv)
#   tool/headless-check_linux.sh down                # 앱 · vkbd · sway 정리
#
# 환경변수: TILDAZ (기본 zig-out/bin/tildaz) · TZHL_WORK (작업 디렉터리 · 기본 ${TMPDIR:-/tmp}/tildaz-headless)
#           · TZHL_APP (config · state 디렉터리 이름 · 기본 tildaz-dev — 릴리즈 판 (`-Drelease=true`) 을 잴 때만 tildaz).
# 결과는 stdout + $TZHL_WORK/<회차>/ (캡처 · 파일 · 로그). 판정 줄은 `RESULT <회차>: …` 로 시작한다.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TILDAZ=${TILDAZ:-$ROOT/zig-out/bin/tildaz}
WORK=${TZHL_WORK:-${TMPDIR:-/tmp}/tildaz-headless}
# ⚠️ sway 의 IPC 소켓 경로는 sun_path (108 바이트) 를 넘으면 세그폴트 — runtime dir 은 짧게.
R=/run/user/$(id -u)/tzhl
FIFO=$R/vkbd.fifo
XDG=$WORK/xdg
# #654 — dev 판과 릴리즈 판은 config · state 디렉터리가 갈린다. 기본 빌드는 dev 다.
APP=${TZHL_APP:-tildaz-dev}
LOG=$XDG/state/$APP/tildaz_0.log
SLOG=$XDG/state/$APP/tildaz_stress.log
CFG=$XDG/config/$APP/config_0.toml

die() { echo "$*" >&2; exit 1; }
[ -x "$TILDAZ" ] || die "빌드가 없다: $TILDAZ  (zig build -Doptimize=fast -Dsimd=true)"

env_sway() {
    export XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=wayland-1 XDG_CURRENT_DESKTOP=sway
    export XDG_CONFIG_HOME=$XDG/config XDG_STATE_HOME=$XDG/state
    SWAYSOCK=$(ls $R/sway-ipc.*.sock 2>/dev/null | head -1); export SWAYSOCK
    unset HYPRLAND_INSTANCE_SIGNATURE
    [ -S "$R/wayland-1" ] || die "headless sway 가 없다 — 먼저 'up'"
}
snd() { printf '%s\n' "$@" > $FIFO; }
# 격리 앱만 잡는다 — 사용자의 /usr/bin/tildaz instance 0 은 cmdline 이 다르다. `pkill -f` 는 자기 명령줄을 매치하니 쓰지 않는다.
tz_pids() { for p in $(pgrep -x "$(basename "$TILDAZ")" 2>/dev/null); do tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q -- "$TILDAZ" && echo $p; done; }
kill_tz() { for p in $(tz_pids); do kill -TERM $p 2>/dev/null; done; sleep 1; }
wait_exit() {   # $1 pid — 3 초 안에 끝나면 ms 를 찍는다
    for i in 1 2 3 4 5 6; do sleep 0.5; kill -0 $1 2>/dev/null || { echo "exited after ~$((i*500)) ms"; return 0; }; done
    echo "STILL ALIVE after 3 s"; return 1
}
start_worker() {   # 격리 instance 0 · 로그 verbose
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 >/dev/null 2>&1 </dev/null &
    WPID=$!; sleep 4
    kill -0 $WPID 2>/dev/null || die "worker 가 뜨지 않았다 — $LOG"
    echo "worker pid=$WPID"
}
focus_probe() {   # 가상 키보드가 앱에 닿는지 — 파일이 생겨야 회차를 시작한다
    # vkbd 는 글자당 ~25 ms 라 긴 경로는 2 초를 넘긴다 — 파일이 생길 때까지 최대 8 초 기다린다 (2 초로 잡아 거짓 실패한 적 있다).
    rm -f $WORK/probe; snd "type touch $WORK/probe" "key Return"
    for i in $(seq 16); do sleep 0.5; [ -f $WORK/probe ] && return 0; done
    die "가상 키보드가 앱에 닿지 않는다 (probe 파일 없음) — $WORK/vkbd.log · 포커스를 확인"
}

cmd_up() {
    mkdir -m 700 -p $R; mkdir -p $WORK $XDG/config/$APP $XDG/state
    [ -f "$CFG" ] || {
        # 같은 판의 사용자 config 를 먼저, 없으면 릴리즈 config 를 복사한다.
        src=${XDG_CONFIG_HOME:-$HOME/.config}/$APP/config_0.toml
        [ -f "$src" ] || src=${XDG_CONFIG_HOME:-$HOME/.config}/tildaz/config_0.toml
        if [ -f "$src" ]; then
            sed 's|^auto_start  *= .*|auto_start       = false|' "$src" > "$CFG"
            echo "config: $CFG (auto_start=false · 나머지는 사용자 config_0 그대로)"
        else
            # 설치를 지운 기기 — 복사할 것이 없으면 앱이 첫 실행에 기본 config 를 만든다 (#620 이후 단축키도 기본값).
            echo "config: 복사할 사용자 config_0.toml 이 없다 ($src) — 앱이 첫 실행에 기본값으로 만든다"
        fi
    }
    if [ ! -S $R/wayland-1 ]; then
        printf 'output HEADLESS-1 resolution 1600x1000\ndefault_border none\nfocus_follows_mouse no\n' > $WORK/sway.conf
        env -u XDG_CURRENT_DESKTOP -u HYPRLAND_INSTANCE_SIGNATURE -u SWAYSOCK XDG_RUNTIME_DIR=$R \
            WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 setsid nohup timeout 14400 sway -c $WORK/sway.conf >$WORK/sway.log 2>&1 </dev/null &
        sleep 2
        [ -S $R/wayland-1 ] || die "sway 가 뜨지 않았다 — $WORK/sway.log"
        echo "sway: headless 1600x1000 · $R/wayland-1 (timeout 4 h)"
    fi
    env_sway
    if ! pgrep -f "vkbd_linux.py --fifo $FIFO" >/dev/null; then
        rm -f $FIFO
        setsid nohup python3 "$ROOT/tool/vkbd_linux.py" --fifo $FIFO >$WORK/vkbd.log 2>&1 </dev/null &
        sleep 1.5; head -1 $WORK/vkbd.log
    fi
    echo "환경: XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=wayland-1 XDG_CONFIG_HOME=$XDG/config"
}

cmd_down() {
    env_sway 2>/dev/null || true
    kill_tz
    [ -p $FIFO ] && echo quit > $FIFO
    pkill -f "vkbd_linux.py --fifo $FIFO" 2>/dev/null
    [ -p $R/vptr.fifo ] && echo quit > $R/vptr.fifo
    pkill -f "vptr_linux.py --fifo $R/vptr.fifo" 2>/dev/null
    [ -n "${SWAYSOCK:-}" ] && swaymsg exit >/dev/null 2>&1
    sleep 1; rm -rf $R
    echo "남은 tildaz: $(pgrep -a tildaz | tr '\n' ';')"
}

cmd_tabs() {
    env_sway; OUT=$WORK/tabs; rm -rf $OUT; mkdir -p $OUT
    kill_tz; start_worker; focus_probe
    snd "type cat > $OUT/tab_1.txt" "key Return"; sleep 2
    for n in 2 3 4 5 6 7 8 9; do
        snd "key ctrl+shift+t"; sleep 2.5
        snd "type cat > $OUT/tab_$n.txt" "key Return"; sleep 2
    done
    grim $OUT/tabs9.png
    for n in 1 5 9 3 7 2 8 4 6; do
        snd "key alt+$n"; sleep 1
        snd "type T$n" "key Return"; sleep 1
    done
    ok=0; bad=0
    for n in 1 2 3 4 5 6 7 8 9; do
        got=$(tr '\n' '|' < $OUT/tab_$n.txt 2>/dev/null)
        if [ "$got" = "T$n|" ]; then ok=$((ok+1)); else echo "tab $n: FAIL (got '$got')"; bad=$((bad+1)); fi
    done
    echo "RESULT tabs: ok=$ok bad=$bad (Alt+1~9 → 각 탭의 cat 에 T<n> 이 들어갔는지)"
    kill -TERM $WPID; wait_exit $WPID >/dev/null
}

cmd_confirm() {
    env_sway; OUT=$WORK/confirm; rm -rf $OUT; mkdir -p $OUT
    kill_tz; start_worker; focus_probe
    mark=$(wc -l < $LOG)
    snd "key alt+F4"; sleep 2
    grim $OUT/confirm.png
    tail -n +$((mark+1)) $LOG | grep -E '\[dialog\] open confirm' || echo "confirm 다이얼로그 로그 없음"
    kill -TERM $WPID; r=$(wait_exit $WPID)
    if tail -n +$((mark+1)) $LOG | grep -q 'SIGTERM received while a dialog pump was running'; then
        echo "RESULT confirm: OK — 펌프에서 SIGTERM 으로 빠짐 · $r"
    else
        echo "RESULT confirm: FAIL — 'leaving the pump' 로그 없음 · $r"; tail -n +$((mark+1)) $LOG | tail -6
    fi
}

cmd_prompt() {
    env_sway; OUT=$WORK/prompt; rm -rf $OUT; mkdir -p $OUT
    kill_tz; start_worker
    mark=$(wc -l < $LOG)
    "$TILDAZ" >$OUT/launcher.out 2>&1; echo "launcher exit=$?"     # worker 0 이 떠 있으면 new-instance 요청이 간다
    sleep 3; grim $OUT/prompt.png
    tail -n +$((mark+1)) $LOG | grep -E '\[dialog\] open prompt' || echo "prompt 다이얼로그 로그 없음"
    kill -TERM $WPID; r=$(wait_exit $WPID)
    if tail -n +$((mark+1)) $LOG | grep -q 'SIGTERM received while a dialog pump was running'; then
        echo "RESULT prompt: OK — 펌프에서 SIGTERM 으로 빠짐 · $r"
    else
        echo "RESULT prompt: FAIL — 'leaving the pump' 로그 없음 · $r"; tail -n +$((mark+1)) $LOG | tail -6
    fi
}

scale_case() {   # $1 scale  $2 출력 WxH (scale 로 나눠지는 값)  $3 논리 높이 H  $4 tag — 창은 floating 800xH (논리)
    local s=$1 res=$2 H=$3 tag=$4
    # ⚠️ 출력 물리 해상도는 scale 로 정확히 나눠져야 한다 — 아니면 sway 가 출력 논리 크기를 내림하고 프레임 전체를 늘려
    # 그려 **모든 client** 가 리샘플된다 (foot 도 같았다 · 2026-09-03). 1.5 → 1500x999 · 1.7 → 1700x1020.
    swaymsg output HEADLESS-1 resolution ${res%x*} ${res#*x} scale $s >/dev/null; sleep 1
    : > $SLOG
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 -e $WORK/bands.sh >/dev/null 2>&1 </dev/null &
    local pid=$! i
    for i in $(seq 20); do swaymsg -t get_tree | grep -q '"app_id": "tildaz' && break; sleep 0.3; done
    sleep 0.5    # 앱 자신의 `move position 50 ppt` IPC 뒤에 우리 배치가 와야 한다
    # ⚠️ tiling 컨테이너는 논리 높이가 소수 (1000/1.5 = 666.67) 라 sway 가 창을 그 크기에 맞춰 **늘린다** — 우리 buffer 가
    # 스펙대로여도 리샘플이 난다. floating 으로 정수 논리 크기를 주면 목적지 = round(H × scale) 이라 검증이 성립한다.
    # `-e` 측정 인스턴스의 app_id 는 `tildaz.instance0` 이 아니다 (역할별 이름) — 접두어로 잡는다.
    swaymsg "[app_id=\"^tildaz\"] floating enable, resize set width 800 px height $H px, move position 0 px 0 px" > $OUT/$tag.sway 2>&1
    sleep 4
    grim $OUT/$tag.png
    local rect; rect=$(swaymsg -t get_tree | python3 -c '
import json,sys
def walk(n):
    if str(n.get("app_id") or "").startswith("tildaz"): print(n["rect"]["x"], n["rect"]["y"], n["rect"]["width"], n["rect"]["height"]); return True
    return any(walk(c) for c in n.get("nodes",[])+n.get("floating_nodes",[]))
walk(json.load(sys.stdin))')
    kill -TERM $pid 2>/dev/null
    [ -n "$rect" ] || { echo "--- [$tag] scale=$s output=$res H=$H · 앱 창이 없다 ($SLOG)"; sleep 1; return; }
    local scl; scl=$(grep -E 'scale preferred' $SLOG | tail -1 | sed -E 's/.*preferred=([0-9]+)\/120.*/\1/')
    read rx ry rw rh <<<"$rect"
    [ "$rh" = "$H" ] || echo "    ⚠️ floating 크기가 요청과 다르다 (rect ${rw}x${rh}) — $(tr -d '\n ' < $OUT/$tag.sway | head -c 120)"
    local info px
    info=$(python3 -c "
import math; s=$scl/120; h=$rh
v=h*s; ra=math.floor(v+0.5)
print(f'logical {$rw}x{h} × {s:.4f} = {v:.2f} → buffer 반올림 {ra} / 내림 {int(v)} · 소수부 {round(v%1,3)}')")
    px=$(python3 -c "print(round(($rx + $rw/2) * $scl/120) - 50)")
    echo "--- [$tag] scale=$s output=$res H=$H · $info"
    python3 "$ROOT/tool/bands-check.py" $OUT/$tag.png --x $px --w 100 | sed 's/^/    /'
    sleep 1
}

cmd_first_run() {   # #620 — config 파일이 없는 **첫 실행**에서 창 안 단축키가 먹는지
    env_sway; OUT=$WORK/first-run; rm -rf $OUT; mkdir -p $OUT/xdg/config $OUT/xdg/state
    kill_tz
    # 빈 config 홈 — 앱이 이 회차에 config_0.toml 을 만들지만, 그 회차의 **메모리 config** 는 기본값 경로다.
    export XDG_CONFIG_HOME=$OUT/xdg/config XDG_STATE_HOME=$OUT/xdg/state
    local LOG0=$OUT/xdg/state/$APP/tildaz_0.log
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 >/dev/null 2>&1 </dev/null & WPID=$!; sleep 4
    kill -0 $WPID 2>/dev/null || die "worker 가 뜨지 않았다 — $LOG0"
    focus_probe
    # 판정 — 첫 탭에서 `cat > t1` 을 띄우고 Ctrl+Shift+T 뒤 `cat > t2` 를 친다.
    #   새 탭이 열렸으면 새 셸이 그 줄을 **실행**해 t2 가 생긴다.
    #   안 열렸으면 우리는 아직 첫 `cat` 안이라 그 줄이 t1 의 **내용**으로 들어가고 t2 는 없다.
    # ⚠️ 마커 경로는 **짧게** — vkbd 가 글자당 ~25 ms 라 긴 경로 (90 자면 2.3 초) 를 타이핑하는 중에 판정하면
    # 새 탭이 열렸는데도 파일이 아직 없다 (첫 회차에 그렇게 거짓 FAIL 이 났다). 판정도 고정 sleep 이 아니라 대기 루프다.
    local M1=/tmp/tzfr-$$-1 M2=/tmp/tzfr-$$-2; rm -f $M1 $M2
    snd "type cat > $M1" "key Return"; sleep 2
    snd "key ctrl+shift+t"; sleep 2.5
    snd "type cat > $M2" "key Return"
    wait_file $M2 || true
    grim $OUT/screen.png
    local bindings; bindings=$(grep -oE 'key bindings=[0-9]+' $LOG0 | tail -1)
    echo "   config: $(ls $OUT/xdg/config/$APP/ | tr '\n' ' ') · $bindings"
    # 로그의 `shell exited` 수 = 종료 시점의 탭 수 (보조 증거).
    if [ -f $M2 ]; then
        echo "RESULT first-run: OK — 첫 실행에서 Ctrl+Shift+T 가 새 탭을 열었다"
    else
        echo "RESULT first-run: FAIL — 새 탭이 안 열렸다 (#620)"
    fi
    rm -f $M1 $M2
    kill -TERM $WPID; wait_exit $WPID >/dev/null
    export XDG_CONFIG_HOME=$XDG/config XDG_STATE_HOME=$XDG/state
}

cmd_scale() {
    env_sway; OUT=$WORK/scale; rm -rf $OUT; mkdir -p $OUT $XDG/state/$APP
    kill_tz
    python3 "$ROOT/tool/clusters.py" bands > $WORK/bands.sh && chmod +x $WORK/bands.sh
    # 논리 높이 H 를 골라 H × scale 의 소수부가 .5 이상인 회차 (내림과 반올림이 갈리는 곳) 와 0 인 대조 회차를 나란히 둔다.
    scale_case 1.25 1600x1000 800 a-125-h800    # 1000.0 · 대조
    scale_case 1.25 1600x1000 798 b-125-h798    # 997.5  → 반올림 998 / 내림 997
    scale_case 1.25 1600x1000 799 c-125-h799    # 998.75 → 999 / 998
    scale_case 1.5  1500x999  666 d-150-h666    # 999.0  · 대조
    scale_case 1.5  1500x999  665 e-150-h665    # 997.5  → 998 / 997
    scale_case 2.0  1600x1000 500 f-200-h500    # 1000 · 정수 배율
    scale_case 1.7  1700x1020 600 g-170-h600    # 1020.0 · 대조
    scale_case 1.7  1700x1020 588 h-170-h588    # 999.6  → 1000 / 999
    scale_case 1.7  1700x1020 585 i-170-h585    # 994.5  → 995 / 994 (#539 의 .5 꼴)
    scale_case 1.7  1700x1020 587 j-170-h587    # 997.9  → 998 / 997
    swaymsg output HEADLESS-1 resolution 1600 1000 scale 1 >/dev/null
    echo "RESULT scale: 위 회차의 '판정:' 줄이 전부 '리샘플 없음' 이어야 한다 (⚠️ 줄이 있으면 그 회차는 무효)"
}

vk_up() { setsid nohup python3 "$ROOT/tool/vkbd_linux.py" --fifo $FIFO >>$WORK/vkbd.log 2>&1 </dev/null & sleep 1.5; }
vk_down() { [ -p $FIFO ] && echo quit > $FIFO; sleep 1; }
wait_file() { local f=$1 i; for i in $(seq 16); do sleep 0.5; [ -f "$f" ] && return 0; done; return 1; }

cmd_seat_replug() {   # #347 — seat 의 keyboard capability 가 빠졌다 붙어도 새 wl_keyboard 가 만들어지는지
    env_sway; OUT=$WORK/seat-replug; rm -rf $OUT; mkdir -p $OUT
    # 앱을 keyboard 없는 seat 에서 먼저 띄운다 — vkbd 가 떠 있으면 내린다.
    pgrep -f "vkbd_linux.py --fifo $FIFO" >/dev/null && vk_down
    kill_tz
    mark=$(wc -l < $LOG 2>/dev/null || echo 0)
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 >/dev/null 2>&1 </dev/null & WPID=$!; sleep 3
    echo "① 꽂음"; vk_up; rm -f $OUT/p1; snd "type touch $OUT/p1" "key Return"; wait_file $OUT/p1 && echo "   키 도착" || echo "   키 없음"
    echo "② 뽑음"; vk_down
    echo "③ 다시 꽂음"; vk_up; rm -f $OUT/p2; snd "type touch $OUT/p2" "key Return"; wait_file $OUT/p2 && echo "   키 도착" || echo "   키 없음"
    tail -n +$((mark+1)) $LOG | grep -E 'wl_seat capabilities|wl_keyboard id=' | sed -E 's/^\[[^]]+\] /   /'
    if [ -f $OUT/p1 ] && [ -f $OUT/p2 ]; then echo "RESULT seat-replug: OK — 뽑았다 꽂은 뒤에도 키가 닿는다"; else echo "RESULT seat-replug: FAIL (p1=$([ -f $OUT/p1 ] && echo 1 || echo 0) p2=$([ -f $OUT/p2 ] && echo 1 || echo 0)) — 수정 전 판은 p2 가 0 이다 (#347)"; fi
    kill -TERM $WPID; wait_exit $WPID >/dev/null
}

cmd_compositor_exit() {   # #613 — compositor 가 먼저 끝나면 시작 실패가 아니라 정상 종료. sway 를 내리므로 마지막에 돌린다.
    env_sway; OUT=$WORK/compositor-exit; rm -rf $OUT; mkdir -p $OUT
    kill_tz
    local mark; mark=$(wc -l < $LOG 2>/dev/null || echo 0)     # 같은 로그 파일에 앞 회차 줄이 남아 있다 — 이 회차 줄만 본다
    TILDAZ_VERBOSE=1 "$TILDAZ" --instance 0 >$OUT/stderr.txt 2>&1 </dev/null & WPID=$!; sleep 4
    kill -0 $WPID 2>/dev/null || die "앱이 뜨지 않았다 — $LOG"
    local child; child=$(pgrep -P $WPID | tr '\n' ' ')
    echo "swaymsg exit ($(date +%T.%N))"; swaymsg exit >/dev/null 2>&1
    local r; r=$(wait_exit $WPID); wait $WPID; local rc=$?
    local alive=0 c; for c in $child; do kill -0 $c 2>/dev/null && alive=1; done
    echo "   $r · exit code $rc · 자식 셸 $([ $alive = 0 ] && echo 정리됨 || echo 남음)"
    tail -4 $LOG | sed -E 's/^\[[^]]+\] /   /'
    if [ $rc -eq 0 ] && tail -n +$((mark+1)) $LOG | grep -q 'compositor closed the connection' && ! tail -n +$((mark+1)) $LOG | grep -q 'failed to start' && ! grep -q 'failed to start' $OUT/stderr.txt; then
        echo "RESULT compositor-exit: OK"
    else
        echo "RESULT compositor-exit: FAIL — exit $rc · stderr: $(head -c 120 $OUT/stderr.txt)"
    fi
    pkill -f "vkbd_linux.py --fifo $FIFO" 2>/dev/null; rm -rf $R
    echo "   (sway 를 내렸으니 다음 회차 전에 'up')"
}

cmd_launcher_fatal() {   # $1 gnome|cinnamon — 실제 runtime dir (mutter devkit 은 pipewire 가 필요해 격리 불가) · 자기 세션 버스
    local de=$1 XCD COMP WD=wayland-77
    case $de in
        gnome)    XCD=GNOME
                  # GNOME 51 은 `--devkit` 이 없다 (`알 수 없는 옵션` — AGENTS.md). 그때는 화면 없이 띄운다.
                  # 판정은 로그 (`[dialog] configured`) 라 화면이 없어도 되고, 캡처만 빈다 (#758 · 51.1 실측).
                  if gnome-shell --help 2>&1 | grep -q -- '--devkit'; then
                      COMP=(gnome-shell --devkit --wayland --wayland-display=$WD)
                  else
                      COMP=(gnome-shell --headless --wayland --no-x11 --virtual-monitor 1024x700 --wayland-display=$WD)
                  fi ;;
        cinnamon) XCD=X-Cinnamon; COMP=(cinnamon --nested --wayland) ;;
        *) die "launcher-fatal gnome|cinnamon" ;;
    esac
    OUT=$WORK/launcher-fatal-$de; rm -rf $OUT; mkdir -p $OUT $WORK/xdg-$de/config/$APP $WORK/xdg-$de/state
    # launcher 단독 실패 (#577) — **config 폴더의 목록을 막는다** (`chmod 300` · 읽기만 뺀다). launcher 는 spawn 전에
    # `instances.listConfigIndices` 로 그 폴더를 열어 훑고, 여는 오류는 그대로 전파돼 fatal 다이얼로그로 간다.
    # #758 부터 깨진 config 와 열지 못하는 config (예전 방식의 `chmod 000` config_9) 는 그 번호의 기본값이라 launcher 가
    # 실패하지 않는다 (`ed9a08a`) — 이력은 tool/launcher-fatal-check_windows.ps1 머리 주석. 로그는 XDG_STATE_HOME 이라
    # config 폴더를 막아도 남는다 (Windows 는 같은 폴더라 안 남는다).
    chmod 700 $WORK/xdg-$de/config/$APP                # 앞 회차가 막은 채 남겼을 수 있다
    rm -f $WORK/xdg-$de/config/$APP/config_9.toml      # 예전 방식이 남긴 000 파일
    chmod 300 $WORK/xdg-$de/config/$APP
    # spectacle 은 사용자 세션 버스로 KWin 과 말하므로 dbus-run-session 안에서는 실패 — 바깥에서 타이머로 찍는다.
    # (전체 화면이라 사용자의 다른 창이 담긴다 — 이슈에는 nested 창만 crop. mutter devkit 뷰어는 검게 나올 수 있다 — 2026-09-03 실측.)
    ( sleep 14; spectacle -b -n -f -o $OUT/full.png >/dev/null 2>&1 && echo "spectacle: $OUT/full.png" ) &
    env -u SWAYSOCK -u HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY=wayland-0 XDG_CURRENT_DESKTOP=$XCD \
        TZ_BIN="$TILDAZ" TZ_APP=$APP TZ_CFG=$WORK/xdg-$de/config TZ_STATE=$WORK/xdg-$de/state \
        dbus-run-session -- bash -c '
        set -u
        OUT=$1; WD=$2; DE=$3; shift 3
        "$@" >$OUT/comp.log 2>&1 &
        CPID=$!; sleep 9
        kill -0 $CPID 2>/dev/null || { echo "compositor died:"; tail -5 $OUT/comp.log; exit 1; }
        if [ "$DE" = cinnamon ]; then
            # muffin 은 어느 wayland-N 을 잡았는지 로그에 안 남기고 (AGENTS.md), 기존 소켓 파일을 재사용하기도 해서 목록
            # 비교로는 못 찾는다 — LISTEN 소켓의 소유 pid 로 찾는다.
            WD=$(ss -xlp 2>/dev/null | grep "pid=$CPID," | grep -oE "wayland-[0-9]+" | head -1)
            [ -n "$WD" ] || { echo "RESULT launcher-fatal $DE: FAIL — cinnamon 의 wayland 소켓을 찾지 못했다"; kill $CPID; exit 1; }
        fi
        echo "compositor pid=$CPID · WAYLAND_DISPLAY=$WD"
        WAYLAND_DISPLAY=$WD XDG_CONFIG_HOME=$TZ_CFG XDG_STATE_HOME=$TZ_STATE TILDAZ_VERBOSE=1 "$TZ_BIN" >$OUT/launcher.out 2>&1 &
        LPID=$!; sleep 6
        LOG=$TZ_STATE/$TZ_APP/tildaz_0.log
        if kill -0 $LPID 2>/dev/null && grep -q "\[dialog\] configured logical=" $LOG; then
            echo "RESULT launcher-fatal $DE: OK — $(grep -E "layer_shell=(true|false)" $LOG | sed -E "s/.*(layer_shell=[a-z]+).*/\1/" | tail -1) · $(grep "\[dialog\] configured" $LOG | tail -1 | sed -E "s/.*(logical=[0-9x]+ physical=[0-9x]+).*/\1/")"
        else
            echo "RESULT launcher-fatal $DE: FAIL — 다이얼로그 configure 로그 없음 (launcher alive=$(kill -0 $LPID 2>/dev/null && echo yes || echo no))"; tail -4 $LOG
        fi
        kill -TERM $LPID 2>/dev/null
        for i in 1 2 3 4 5 6; do sleep 0.5; kill -0 $LPID 2>/dev/null || { echo "launcher exited after ~$((i*500)) ms (fatal 펌프의 SIGTERM · #521)"; break; }; done
        grep -q "leaving the pump" $LOG && echo "  leaving the pump: yes"
        kill -TERM $CPID; sleep 2; kill -0 $CPID 2>/dev/null && kill -KILL $CPID
    ' _ $OUT $WD $de "${COMP[@]}"
    wait
    chmod 700 $WORK/xdg-$de/config/$APP                # 막은 것을 푼다
}

cmd_key_bytes() {   # #684 — Ctrl + 기호 · 숫자 · Space 의 PTY 바이트. 칠 키 · 기대값은 세 OS 공용 표 tool/key-bytes-cases.tsv
    env_sway; OUT=$WORK/key-bytes; rm -rf $OUT; mkdir -p $OUT
    local modes=${1:-legacy mok2} mode enable recv wrap pid m name expect key before got want mark fail=0
    # 키마다 그 뒤에 새로 생긴 줄만 읽는다 — 순서로 맞추면 한 키가 0 바이트일 때 뒤가 전부 밀린다.
    hex_since() { tail -n +$(($2 + 1)) "$1" 2>/dev/null | tr -d '\r' | grep -oE '^[0-9a-f]{2}( [0-9a-f]{2})*' | tr '\n' ' ' | sed 's/ *$//'; }
    for mode in $modes; do
        case $mode in legacy) enable='' ;; mok2) enable='\033[>4;2m' ;; *) die "모르는 모드: $mode" ;; esac
        echo "===== $mode"
        recv=$OUT/received_$mode.txt; wrap=$OUT/child_$mode.sh
        # `-e` 는 인자를 못 넘긴다 — 수신자를 스크립트로. enable 은 터미널에 먼저 쓰고 python 은 legacy 로 돌려 stdout 을 파일로.
        printf '#!/bin/sh\nprintf '\''%s'\''\nexec python3 "%s" legacy > "%s" 2>&1\n' "$enable" "$ROOT/tool/key-bytes.py" "$recv" > $wrap
        chmod +x $wrap
        kill_tz
        # sway 에서는 `-size` 를 못 쓴다 (AGENTS.md — scratchpad 경로라 부팅을 멈춘다). 창은 타일링으로 출력 전체다.
        nohup "$TILDAZ" --instance 9 -e $wrap >/dev/null 2>&1 </dev/null & pid=$!
        for _ in $(seq 40); do sleep 0.25; grep -q '^\[legacy\]' $recv 2>/dev/null && break; done
        if ! kill -0 $pid 2>/dev/null || ! grep -q '^\[legacy\]' $recv 2>/dev/null; then
            echo "❌ 앱이 뜨지 않았거나 수신자가 준비되지 않았다 — $SLOG"; fail=1; kill_tz; continue
        fi
        while IFS=$'\t' read -r m name expect key; do
            case $m in ''|\#*) continue ;; esac
            [ "$m" = "$mode" ] || continue
            before=$(wc -l < $recv)
            snd "key $key"; sleep 0.7
            got=$(hex_since $recv $before)
            want=$expect; [ "$want" = "-" ] && want=""
            if [ "$got" = "$want" ]; then mark="OK  "; else mark="FAIL"; fail=1; fi
            printf '%s %-14s 기대 [%s]  받음 [%s]\n' "$mark" "$name" "${want:-(없음)}" "${got:-(없음)}"
        done < "$ROOT/tool/key-bytes-cases.tsv"
        kill -0 $pid 2>/dev/null || echo "⚠️ 앱이 회차 중에 끝났다 — 뒤 칸은 무효"
        kill_tz
    done
    echo "RESULT key-bytes: $([ $fail = 0 ] && echo '전부 OK' || echo '기대와 다른 칸 있음') (수신 원본: $OUT/received_*.txt)"
}

cmd_actions() {   # #692 — 공통 처리부 (`app_actions.zig`) 로 옮긴 액션을 단축키로 누른다. 판정은 앱 로그 줄과 셸의 `stty size`
    env_sway; OUT=$WORK/actions; rm -rf $OUT; mkdir -p $OUT/xdg/config $OUT/xdg/state
    kill_tz
    # 빈 config 홈 — 기본 바인딩 (Linux 표) 으로 돈다. 사용자 config 의 `[keys]` 가 회차를 바꾸지 않게.
    export XDG_CONFIG_HOME=$OUT/xdg/config XDG_STATE_HOME=$OUT/xdg/state
    local L=$OUT/xdg/state/$APP/tildaz_0.log fail=0 base
    # 메뉴 · `+` 칸을 위한 가상 포인터 — 앱보다 먼저 꽂는다 (seat 에 pointer 가 처음부터 있게).
    local PF=$R/vptr.fifo
    if ! pgrep -f "vptr_linux.py --fifo $PF" >/dev/null; then
        rm -f $PF
        setsid nohup python3 "$ROOT/tool/vptr_linux.py" --fifo $PF >$WORK/vptr.log 2>&1 </dev/null &
        sleep 1.5
    fi
    ptr() { printf '%s\n' "$@" > $PF; }
    TILDAZ_VERBOSE=1 nohup "$TILDAZ" --instance 0 >/dev/null 2>&1 </dev/null & WPID=$!; sleep 4
    kill -0 $WPID 2>/dev/null || die "worker 가 뜨지 않았다 — $L"
    focus_probe
    base=$(wc -l < $L)
    # $1 이름 · $2 키 · $3 기다릴 로그 (ERE). 앞 칸 뒤에 새로 생긴 줄만 본다 — 순서로 맞추면 한 칸이 빠질 때 뒤가 밀린다.
    step() {
        snd "key $2"
        local i; for i in $(seq 10); do sleep 0.3; tail -n +$((base+1)) $L | grep -qE "$3" && break; done
        if tail -n +$((base+1)) $L | grep -qE "$3"; then echo "OK   $1"; else echo "FAIL $1 — 로그에 /$3/ 없음"; fail=1; fi
        base=$(wc -l < $L)
    }
    # 활성 pane 의 셸에서 `stty size` 를 파일로 — 격자가 실제로 바뀌었는지 (크기 조절은 로그를 남기지 않는다).
    size_of() { rm -f $1; snd "type stty size > $1" "key Return"; wait_file $1 >/dev/null || true; cat $1 2>/dev/null; }
    step "split right"   ctrl+shift+right 'split right — tab [0-9]+ has 2 panes'
    step "split down"    ctrl+shift+down  'split down — tab [0-9]+ has 3 panes'
    step "focus up"      alt+up           'focus up — active pane'
    local A=/tmp/tzac-$$-a B=/tmp/tzac-$$-b sa sb
    sa=$(size_of $A)
    snd "key shift+alt+left"; sleep 1
    sb=$(size_of $B)
    # 오른쪽 위 pane 에서 왼쪽 분할선을 한 칸 왼쪽으로 → 열이 하나 는다.
    if [ -n "$sa" ] && [ "${sa% *}" = "${sb% *}" ] && [ $(( ${sb#* } - ${sa#* } )) = 1 ]; then
        echo "OK   resize left — stty $sa → $sb"
    else echo "FAIL resize left — stty '$sa' → '$sb' (열 +1 기대)"; fail=1; fi
    base=$(wc -l < $L)
    step "equalize"      shift+alt+0      'equalize — 3 panes'
    step "zoom on"       ctrl+shift+z     'zoom on — active pane'
    step "zoom off"      ctrl+shift+z     'zoom off — active pane'
    # pane 닫기는 따로 로그가 없다 — 닫힌 pane 의 셸이 끝난 줄로 본다.
    step "close pane"    ctrl+shift+x     'shell exited'
    # 남은 오른쪽 pane (창 절반 · 40 열 남짓) 을 좌우로 가르면 반쪽이 20 열보다 좁다 → 거부 + 다이얼로그.
    step "split rejected (too small)" ctrl+shift+right 'split right rejected: pane would be under 20x5'
    snd "key Return"; sleep 1   # 다이얼로그 OK
    # 닫기가 pane 하나만 닫았다면 지금 2 개 → 위아래로 가르면 3 개다.
    step "split after close" ctrl+shift+down 'split down — tab [0-9]+ has 3 panes'

    # 검색바가 열려 있으면 글자는 검색 입력칸으로 간다 — 셸에 친 `touch` 가 실행되지 않아야 한다.
    local M=/tmp/tzac-$$-m C=/tmp/tzac-$$-c; rm -f $M $C
    snd "key ctrl+shift+f"; sleep 0.8
    snd "type touch $M" "key Return"; sleep 2
    if [ ! -e $M ]; then echo "OK   find — 글자가 검색 입력칸으로 갔다"; else echo "FAIL find — 셸이 touch 를 실행했다"; fail=1; fi
    snd "key escape"; sleep 0.5
    snd "type touch $M" "key Return"; wait_file $M >/dev/null || true
    if [ -e $M ]; then echo "OK   find 닫기 — Esc 뒤 셸로"; else echo "FAIL find 닫기 — Esc 뒤에도 셸에 안 닿는다"; fail=1; fi
    rm -f $M; base=$(wc -l < $L)
    step "font increase"  ctrl+shift+equal     'terminal font size increase — '
    step "font decrease"  ctrl+shift+minus     'terminal font size decrease — '
    snd "key ctrl+shift+equal"; sleep 1; base=$(wc -l < $L)
    step "font reset"     ctrl+shift+backspace 'terminal font size reset — '
    step "fullscreen"     alt+return           'fullscreen → cover'
    step "fullscreen off" alt+return           'fullscreen → none'
    step "workarea"       shift+alt+return     'fullscreen → avoid'
    step "workarea off"   shift+alt+return     'fullscreen → none'
    step "about"          ctrl+shift+i         '\[dialog\] open '
    snd "key Return"; sleep 1   # About 닫기
    # 새 탭에서 `cat` 을 띄워 두고 Alt+1 → 첫 탭의 셸이면 `touch` 가 실행된다 (아니면 cat 의 입력이 된다).
    step "new tab"        ctrl+shift+t         'new tab cwd='
    sleep 1.5
    snd "type cat > $C" "key Return"; sleep 1
    snd "key alt+1"; sleep 0.8
    snd "type touch $M" "key Return"; wait_file $M >/dev/null || true
    if [ -e $M ]; then echo "OK   switch tab — Alt+1 뒤 첫 탭의 셸"; else echo "FAIL switch tab — touch 가 첫 탭에 안 닿았다"; fail=1; fi
    # 첫 탭 (pane 3 개) 을 통째로 닫는다 → 셸 셋이 끝난다.
    base=$(wc -l < $L); snd "key ctrl+shift+w"; sleep 2
    local ended; ended=$(tail -n +$((base+1)) $L | grep -c 'shell exited')
    if [ "$ended" = 3 ]; then echo "OK   close tab — pane 3 개의 셸이 끝났다"; else echo "FAIL close tab — shell exited $ended 줄 (3 기대)"; fail=1; fi
    rm -f $M $C

    # 마우스 경로 — 컨트롤 스트립은 창 오른쪽 위 `+ × ⋯` (sway 에서 창은 출력의 오른쪽 절반 · 배율 1).
    # 포인터를 처음 꽂은 뒤에는 같은 자리로 움직여도 진입 (enter) 이 안 와서 구석까지 크게 움직인다.
    local PLUS="1540 14" MORE="1588 14"
    ptr "move 0 0" "move 1599 999" "move 1200 500"; sleep 0.5
    # `⋯` → Home → ↓ 여덟 번 = *Fullscreen*. 아래에서 세면 메뉴 끝에 항목이 늘 때마다 어긋난다
    # (#869 · #900). 메뉴의 전체화면은 상태 기준 토글이라 두 번 눌러 켜고 끈다
    # (`fullscreenKind` 훅).
    base=$(wc -l < $L)
    menu_fullscreen() {
        ptr "move $MORE"; sleep 0.3; ptr "click left"; sleep 0.8
        snd "key home" "key down" "key down" "key down" "key down" "key down" "key down" "key down" "key down"; sleep 0.3
    }
    menu_fullscreen; step "menu → Fullscreen"     Return 'fullscreen → cover'
    sleep 0.5; ptr "move 1200 500"; sleep 0.3
    menu_fullscreen; step "menu → Fullscreen off" Return 'fullscreen → none'
    # #712 — `⋯` → Home → ↓ 세 번 = *Split Right*. 화면 차례는 Show/Hide · New Tab · Close Tab ·
    # Split Right 다. 키 이동이 enum 차례였을 때는 여기서 *Split Down* 이 실행됐다.
    sleep 0.5; ptr "move 1200 500"; sleep 0.3
    ptr "move $MORE"; sleep 0.3; ptr "click left"; sleep 0.8
    snd "key home" "key down" "key down" "key down"; sleep 0.3
    step "menu → Split Right (#712)" Return 'split right — tab [0-9]+ has 2 panes'
    # `+` = 새 탭. 분할이 아니어야 한다.
    ptr "move $PLUS"; sleep 0.3; ptr "click left"
    local i; for i in $(seq 10); do sleep 0.3; tail -n +$((base+1)) $L | grep -q 'new tab cwd=' && break; done
    if tail -n +$((base+1)) $L | grep -q 'new tab cwd=' && ! tail -n +$((base+1)) $L | grep -q '\] split '; then
        echo "OK   + click → new tab"; else echo "FAIL + click — 새 탭 줄이 없거나 분할이 됐다"; fail=1; fi
    base=$(wc -l < $L)
    # Alt 를 누른 채 `+` = 활성 pane 분할 (새 탭의 pane 하나 → 2 개).
    sleep 1; ptr "move 1200 500" "move $PLUS"; sleep 0.3
    snd "hold alt"; sleep 0.2; ptr "click left"; sleep 0.2; snd "release alt"
    for i in $(seq 10); do sleep 0.3; tail -n +$((base+1)) $L | grep -qE 'split (right|down) — tab [0-9]+ has 2 panes' && break; done
    if tail -n +$((base+1)) $L | grep -qE 'split (right|down) — tab [0-9]+ has 2 panes'; then
        echo "OK   alt + click → split"; else echo "FAIL alt + click — 분할 줄 없음"; fail=1; fi
    grim $OUT/screen.png
    kill -0 $WPID 2>/dev/null || { echo "FAIL 앱이 회차 중에 끝났다"; fail=1; }
    grep -E '\[(fatal|panic)\]' $L && fail=1
    echo "RESULT actions: $([ $fail = 0 ] && echo '전부 OK' || echo '실패 칸 있음') (로그: $L · 캡처: $OUT/screen.png)"
    rm -f $A $B
    kill -TERM $WPID; wait_exit $WPID >/dev/null
    export XDG_CONFIG_HOME=$XDG/config XDG_STATE_HOME=$XDG/state
}

case ${1:-} in
    up) cmd_up ;;
    key-bytes) cmd_key_bytes "${2:-}" ;;
    down) cmd_down ;;
    tabs) cmd_tabs ;;
    confirm) cmd_confirm ;;
    prompt) cmd_prompt ;;
    scale) cmd_scale ;;
    first-run) cmd_first_run ;;
    actions) cmd_actions ;;
    seat-replug) cmd_seat_replug ;;
    compositor-exit) cmd_compositor_exit ;;
    launcher-fatal) cmd_launcher_fatal "${2:-}" ;;
    *) sed -n '2,17p' "$0"; exit 2 ;;
esac
