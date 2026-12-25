#!/bin/bash
# #929 — macOS 의 z-order 양보와 hotkey (물러난 창은 앞으로, 위에 있는 창은 숨김) 를 합성 입력으로 잰다.
# Linux 판 (`tool/raise-check_linux.sh`) 의 짝이다. 쓰는 법과 함정은 AGENTS.md 의
# `# macOS — 합성 입력으로 …` 절에 있다.
#
#   tool/raise-check_macos.sh                                  # /Applications/TildaZ-dev.app · 1 분 반쯤
#   tool/raise-check_macos.sh --app <고치기 전 판>/zig-out/TildaZ-dev.app   # 대조군
#   RAISE_SKIP_AOT=1 tool/raise-check_macos.sh --app …         # `always_on_top` 칸을 뺀다 (그 키가 없는 판)
#   RAISE_ONLY_DIALOG=1 tool/raise-check_macos.sh …            # 다이얼로그 칸부터 (고치기 전 판은 R2 에서 토글이 어긋난다)
#
# 준비 (격리 config · 입력 소스 · 클립보드 · 포커스 가드) 와 키를 보내는 함수는
# `tool/key-tool-check_macos.sh` 것을 그대로 쓴다. 전제와 되돌리는 것도 그 도구와 같다 —
# dev 판만 재고, dev TildaZ 가 떠 있으면 시작하지 않고, 실기라서 시작 전에 알린다.
#
# 다른 앱은 이 도구가 띄우는 작은 흰 창 (peer) 이다. 사용자의 창을 누르지 않는다. 판정은 넷이다 —
# 앱의 자세한 로그 (`[toggle] raise` · `hide` · `show`), 키보드 포커스를 가진 앱 (`mac-input front`),
# 두 창이 겹친 자리에서 맨 위에 있는 창의 주인, 창이 화면에 있는가.
#
# 창을 작게 띄운다 (폭 40 % · 높이 60 %) — 기본 크기는 화면 높이를 다 써서 peer 를 걸칠 자리가 좁다.
#
# 못 보는 것 — 실제 키보드의 hotkey (합성 키는 키보드 드라이버를 안 거친다), 화면에 보이는 모양.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TZKT_LIB=1
# shellcheck disable=SC1091
. "$ROOT/tool/key-tool-check_macos.sh"

# ── peer: 다른 앱 노릇을 하는 창 + 창 순서를 묻는 명령 ──────────────────────────────────────────────
PEER=$WORK/raise-peer
cat > "$WORK/raise-peer.m" <<'OBJC'
#import <Cocoa/Cocoa.h>
// raise-check_macos.sh 의 도우미. 좌표는 모두 CoreGraphics 전역 좌표 (주 화면 왼쪽 위가 원점) 다.
//   raise-peer win <x> <y> <w> <h> <기록 파일>   창 하나를 띄운다 (활성화하지 않는다). 받은 키 · 클릭을 적는다
//   raise-peer top <x> <y>                       그 자리에서 맨 위에 있는 창의 "pid layer"
//   raise-peer wins <pid>                        그 pid 의 화면에 있는 창마다 "layer x y w h"
//   raise-peer screen <x> <y>                    그 자리를 담은 화면의 "x y w h"
static NSString *gLog;
static void note(NSString *line) {
    FILE *f = fopen(gLog.UTF8String, "a");
    if (f == NULL) return;
    fprintf(f, "%s\n", line.UTF8String);
    fclose(f);
}
@interface PeerView : NSView
@end
@implementation PeerView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)keyDown:(NSEvent *)e { note([NSString stringWithFormat:@"key %d", (int)e.keyCode]); }
- (void)mouseDown:(NSEvent *)e { note(@"click"); }
- (void)drawRect:(NSRect)r { [[NSColor whiteColor] setFill]; NSRectFill(r); }
@end

static NSArray *onScreen(void) {
    return CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc == 4 && strcmp(argv[1], "top") == 0) {
            CGPoint p = CGPointMake(atof(argv[2]), atof(argv[3]));
            for (NSDictionary *w in onScreen()) {   // 앞에서 뒤 순서다
                int layer = [w[(id)kCGWindowLayer] intValue];
                // 메뉴 막대 · 상태 항목 (24 · 25) 과 Dock (20) 은 화면 전체를 덮는 투명 창을 둔다 (input_macos.m).
                if (layer == 20 || layer == 24 || layer == 25) continue;
                CGRect r;
                if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
                if (!CGRectContainsPoint(r, p)) continue;
                printf("%d %d\n", [w[(id)kCGWindowOwnerPID] intValue], layer);
                return 0;
            }
            printf("-1 0\n");
            return 0;
        }
        if (argc == 3 && strcmp(argv[1], "wins") == 0) {
            int pid = atoi(argv[2]);
            for (NSDictionary *w in onScreen()) {
                if ([w[(id)kCGWindowOwnerPID] intValue] != pid) continue;
                CGRect r;
                if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
                printf("%d %.0f %.0f %.0f %.0f\n", [w[(id)kCGWindowLayer] intValue], r.origin.x, r.origin.y, r.size.width, r.size.height);
            }
            return 0;
        }
        if (argc == 4 && strcmp(argv[1], "screen") == 0) {
            CGDirectDisplayID ids[8];
            uint32_t n = 0;
            if (CGGetDisplaysWithPoint(CGPointMake(atof(argv[2]), atof(argv[3])), 8, ids, &n) != kCGErrorSuccess || n == 0) return 1;
            CGRect b = CGDisplayBounds(ids[0]);
            printf("%.0f %.0f %.0f %.0f\n", b.origin.x, b.origin.y, b.size.width, b.size.height);
            return 0;
        }
        if (argc == 7 && strcmp(argv[1], "win") == 0) {
            gLog = [NSString stringWithUTF8String:argv[6]];
            CGFloat x = atof(argv[2]), y = atof(argv[3]), w = atof(argv[4]), h = atof(argv[5]);
            NSApplication *app = [NSApplication sharedApplication];
            [app setActivationPolicy:NSApplicationActivationPolicyRegular];
            // Cocoa 는 주 화면 왼쪽 아래가 원점이다.
            CGFloat primary_h = NSScreen.screens[0].frame.size.height;
            NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                                                        styleMask:NSWindowStyleMaskTitled
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
            win.title = @"raise-check peer";
            win.contentView = [[PeerView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
            [win setFrame:NSMakeRect(x, primary_h - y - h, w, h) display:YES];
            [win makeFirstResponder:win.contentView];
            [win orderFrontRegardless];   // 활성화하지 않는다 — 클릭으로 앞에 오는 것을 잰다
            [app run];
            return 0;
        }
        fprintf(stderr, "raise-peer win|top|wins|screen …\n");
        return 2;
    }
}
OBJC
if [ ! -x "$PEER" ] || [ "$0" -nt "$PEER" ]; then
    clang -O2 -fobjc-arc -framework Cocoa -o "$PEER" "$WORK/raise-peer.m" || exit 2
fi

PEERPID=0
peer_stop() {
    [ "$PEERPID" = 0 ] && return 0
    kill "$PEERPID" 2>/dev/null; wait "$PEERPID" 2>/dev/null; PEERPID=0
}
peer_start() {   # $1 x  $2 y  $3 w  $4 h
    peer_stop; : > "$WORK/peer.log"
    "$PEER" win "$1" "$2" "$3" "$4" "$WORK/peer.log" &
    PEERPID=$!
    local i; for i in $(seq 20); do [ -n "$("$PEER" wins "$PEERPID")" ] && return 0; sleep 0.25; done
    die "peer 창이 뜨지 않았다"
}
trap 'peer_stop; cleanup' EXIT

# ── 묻는 함수 ───────────────────────────────────────────────────────────────────────────────────────
alive() { kill -0 "$WPID" 2>/dev/null; }
front_is() { local i; for i in $(seq 12); do [ "$("$MI" front)" = "$1" ] && return 0; sleep 0.25; done; return 1; }
top_pid() { "$PEER" top "$1" "$2" | cut -d' ' -f1; }
# 가장 큰 창 (터미널) 의 층. 숨었으면 빈 값.
tz_layer() { "$PEER" wins "$WPID" | awk '{a=$4*$5; if (a>m) {m=a; l=$1}} END {if (m) print l}'; }
tz_rect() { "$MI" window "$WPID" 2>/dev/null; }
tz_wins() { "$PEER" wins "$WPID" | wc -l | tr -d ' '; }
hidden() { local i; for i in $(seq 12); do [ -z "$(tz_rect)" ] && return 0; sleep 0.25; done; return 1; }
logn() { since | grep -c "$1"; }
hotkey() { "$MI" send "$HK" --gap 60; }
# 창을 누르지 않고 친다 — 포커스가 TildaZ 에 없으면 치지 않는다.
types() {   # $1 표식 파일 이름
    rm -f "$WORK/$1"
    [ "$("$MI" front)" = "$WPID" ] || return 1
    type_text "touch $WORK/$1"; snd return
    local i; for i in $(seq 24); do [ -f "$WORK/$1" ] && return 0; sleep 0.25; done
    return 1
}
click_peer() {   # peer 의 안 겹친 자리를 눌러 앞으로 가져온다. 다이얼로그가 덮은 자리는 피한다
    local y
    for y in "$FY" $((PY + PH - 30)) $((PY + 50)); do
        [ "$(top_pid "$FX" "$y")" = "$PEERPID" ] || continue
        "$MI" click "$FX" "$y" --pid "$PEERPID" || return 1
        front_is "$PEERPID"; return
    done
    return 1
}
# TildaZ 창을 읽고 peer 자리를 정한다. $1 = overlap | apart
place_peer() {
    local r; r=$(tz_rect) || die "TildaZ 창을 못 찾았다"
    # shellcheck disable=SC2086
    set -- $1 $r
    local mode=$1; TX=$2; TY=$3; TW=$4; TH=$5
    local s; s=$("$PEER" screen $((TX + TW / 2)) $((TY + TH / 2))) || die "화면을 못 찾았다"
    # shellcheck disable=SC2086
    set -- $s
    local sx=$1 sw=$3
    PW=300; PH=240; PY=$((TY + TH / 2 - PH / 2)); OY=$((PY + PH / 2)); FY=$OY
    # 창 오른쪽에 자리가 있으면 오른쪽에, 없으면 왼쪽에 둔다 (macOS 의 top dock 은 화면 오른쪽에 붙는다).
    # OX = 겹친 자리 (overlap 일 때) · FX = TildaZ 와 안 겹친 자리.
    if [ $((TX + TW + 30 + PW)) -le $((sx + sw)) ]; then
        if [ "$mode" = overlap ]; then PX=$((TX + TW - 100)); else PX=$((TX + TW + 30)); fi
        OX=$((PX + 50)); FX=$((PX + PW - 60))
    elif [ $((TX - 30 - PW)) -ge "$sx" ]; then
        if [ "$mode" = overlap ]; then PX=$((TX - PW + 100)); else PX=$((TX - PW - 30)); fi
        OX=$((PX + PW - 50)); FX=$((PX + 60))
    else die "peer 를 놓을 자리가 없다 (화면 $s · TildaZ $TX $TY $TW $TH)"; fi
    peer_start "$PX" "$PY" "$PW" "$PH"
    # 새로 뜬 peer 가 포커스를 가져갈 때가 있다 — TildaZ 로 되돌려 놓고 잰다.
    wait_front "$WPID" || die "peer 를 놓은 뒤 TildaZ 가 포커스를 못 얻었다"
    sleep 0.3
}

echo "앱: $APP · 원래 입력 소스: $ORIG_SRC · 작업 폴더: $WORK"
REL=$(pgrep -f '/Applications/TildaZ.app/Contents/MacOS/tildaz' | head -1)
PASS=0; FAIL=0
start_worker
HK=$(sed -n 's/^hotkey *= *"\(.*\)"/\1/p' "$CFGDIR/config_0.toml" | head -1 | tr 'A-Z' 'a-z')
[ -n "$HK" ] || die "config 에서 hotkey 를 못 읽었다"
if [ "${RAISE_SKIP_AOT:-}" != 1 ]; then
    check "R0 새 config 의 always_on_top 기본값은 false" "$(grep -c '^always_on_top *= false' "$CFGDIR/config_0.toml")" 1
fi
sed -i '' -e 's|^width_percent .*|width_percent   = 40.0|' -e 's|^height_percent .*|height_percent  = 60.0|' \
    -e 's|^on_last_tab_close .*|on_last_tab_close = "hide"|' "$CFGDIR/config_0.toml"
KEEP_CFG=1 start_worker
if [ -n "$REL" ] && [ -n "$("$PEER" wins "$REL")" ]; then die "릴리즈 TildaZ 창이 보인다 — 숨기고 다시 돌린다 (늘 위 층이라 판정을 가린다)"; fi

place_peer overlap
RECT0=$(tz_rect)
info "hotkey $HK · TildaZ $RECT0 (층 $(tz_layer)) · peer $PX $PY $PW $PH"
check "R0 처음에는 겹친 자리의 맨 위가 TildaZ 다" "$(top_pid "$OX" "$OY")" "$WPID"

if [ "${RAISE_ONLY_DIALOG:-}" != 1 ]; then
# 1 — 다른 앱 창을 클릭
mark
if click_peer; then ok "R1 다른 앱을 클릭 — 그 앱이 포커스를 받는다"; else no "R1 다른 앱을 클릭 — 포커스가 안 갔다 (맨 앞 $("$MI" front))"; fi
check "R1 그 창이 TildaZ 앞으로 온다" "$(top_pid "$OX" "$OY")" "$PEERPID"
check "R1 TildaZ 는 뒤에 남는다 (숨지 않는다)" "$(tz_rect)|$(logn '\[toggle\] hide$')" "$RECT0|0"
info "물러난 TildaZ 의 층 $(tz_layer)"

# 2 — hotkey → 앞으로
mark; hotkey
if wait_log '\[toggle\] raise'; then ok "R2 hotkey — 앞으로 가져온다 (로그 raise)"; else no "R2 hotkey — raise 로그가 없다 (hide $(logn '\[toggle\] hide$'))"; fi
if front_is "$WPID"; then ok "R2 포커스를 받는다"; else no "R2 포커스를 못 받았다 (맨 앞 $("$MI" front))"; fi
check "R2 맨 앞이다" "$(top_pid "$OX" "$OY")" "$WPID"
check "R2 같은 자리다" "$(tz_rect)" "$RECT0"
if types r2; then ok "R2 글자가 바로 들어간다"; else no "R2 글자가 안 들어간다"; fi
info "앞으로 온 TildaZ 의 층 $(tz_layer)"

# 3 — hotkey 한 번 더 → 숨김
mark; hotkey
if wait_log '\[toggle\] hide$'; then ok "R3 hotkey 한 번 더 — 숨긴다 (로그 hide)"; else no "R3 hide 로그가 없다"; fi
if hidden; then ok "R3 창이 화면에 없다"; else no "R3 창이 화면에 남았다"; fi
check "R3 앞으로 가져오지 않았다" "$(logn '\[toggle\] raise')" 0

# 4 — hotkey → 다시 뜨고 포커스
mark; hotkey
if wait_log '\[toggle\] show'; then ok "R4 hotkey — 다시 뜬다 (로그 show)"; else no "R4 show 로그가 없다"; fi
if front_is "$WPID"; then ok "R4 포커스를 받는다"; else no "R4 포커스를 못 받았다 (맨 앞 $("$MI" front))"; fi
if types r4; then ok "R4 글자가 바로 들어간다"; else no "R4 글자가 안 들어간다"; fi

# 5 — 안 겹치게 두고 다른 창 클릭 뒤 hotkey 두 번
place_peer apart
mark
if click_peer; then ok "R5 안 겹친 다른 앱을 클릭 — 그 앱이 포커스를 받는다"; else no "R5 포커스가 안 갔다"; fi
check "R5 TildaZ 는 그대로 보인다" "$(tz_rect)|$(logn '\[toggle\] hide$')" "$RECT0|0"
mark; hotkey
if wait_log '\[toggle\] raise' && front_is "$WPID"; then ok "R5 첫 hotkey — 숨기지 않고 포커스를 준다"
else no "R5 첫 hotkey — raise $(logn '\[toggle\] raise') · hide $(logn '\[toggle\] hide$') · 맨 앞 $("$MI" front)"; fi
if types r5; then ok "R5 글자가 바로 들어간다"; else no "R5 글자가 안 들어간다"; fi
mark; hotkey
if wait_log '\[toggle\] hide$' && hidden; then ok "R5 두 번째 hotkey — 숨긴다"; else no "R5 두 번째 hotkey — 숨기지 않았다"; fi
mark; hotkey; wait_log '\[toggle\] show'; front_is "$WPID" || die "R6 준비 — 창이 다시 뜨지 않았다"
fi

# 6 — 다이얼로그 (About) 를 연 채 hotkey. 고치기 전과 같아야 한다 — 숨기지 않고 다이얼로그를 앞에 둔다 (#801).
place_peer overlap
snd shift+cmd+i; sleep 1.2
check "R6 About 이 떴다" "$(tz_wins)" 2
mark; hotkey; sleep 0.8
check "R6 TildaZ 가 앞일 때 — 숨기지 않고 다이얼로그를 앞에 둔다" \
    "kept=$(logn 'hide skipped — a dialog is open') hide=$(logn '\[toggle\] hide$') raise=$(logn '\[toggle\] raise') wins=$(tz_wins)" \
    "kept=1 hide=0 raise=0 wins=2"
# About 은 넓고 늘 위 층이라 peer 를 덮는다 — peer 를 그 창 아래에 다시 둔다.
D=$("$PEER" wins "$WPID" | awk -v r="$RECT0" '{ if ($2 " " $3 " " $4 " " $5 != r) { print $2, $3, $4, $5; exit } }')
# shellcheck disable=SC2086
set -- $D
S=$("$PEER" screen $(($1 + $3 / 2)) $(($2 + $4 / 2)))
SB=$(echo "$S" | awk '{print $2 + $4}')
PW=300; PH=160; PX=$(($1 + $3 / 2 - PW / 2))
if [ $(($2 + $4 + 10 + PH + 90)) -le "$SB" ]; then PY=$(($2 + $4 + 10)); else die "R6 — About 창 ($D) 밖에 peer 를 놓을 자리가 없다 (화면 $S)"; fi
peer_start "$PX" "$PY" "$PW" "$PH"
FX=$((PX + PW / 2)); FY=$((PY + PH / 2))
mark
if "$MI" click "$FX" "$FY" --pid "$PEERPID" && front_is "$PEERPID"; then ok "R6 다이얼로그가 뜬 채 다른 앱을 클릭 — 그 앱이 포커스를 받는다"
else no "R6 다른 앱이 포커스를 못 받았다 (About $D · peer $PX $PY · 그 자리의 맨 위 $("$PEER" top "$FX" "$FY") · 맨 앞 $("$MI" front))"; fi
mark; hotkey; sleep 0.8
check "R6 다른 앱이 앞일 때 — 숨기지 않고 다이얼로그를 앞에 둔다" \
    "kept=$(logn 'hide skipped — a dialog is open') hide=$(logn '\[toggle\] hide$') raise=$(logn '\[toggle\] raise') wins=$(tz_wins)" \
    "kept=1 hide=0 raise=0 wins=2"
info "그 뒤 맨 앞 앱: $([ "$("$MI" front)" = "$WPID" ] && echo TildaZ || echo "다른 앱")"
"$MI" button "$WPID" OK >/dev/null 2>&1 || { wait_front "$WPID" && snd return; }
sleep 0.8
check "R6 About 을 닫았다" "$(tz_wins)" 1

# 7 — 다른 앱이 앞에 있는 동안 마지막 셸이 끝난다. 튀어나오지 않고 숨는다 (#877 의 숨김은 토글이 아니다).
place_peer overlap
mark
type_text "sleep 6"; snd return; type_text "exit"; snd return
if click_peer; then ok "R7 셸이 끝나기 전에 다른 앱을 클릭"; else no "R7 다른 앱이 포커스를 못 받았다"; fi
check "R7 그동안 TildaZ 는 뒤에 있다" "$(top_pid "$OX" "$OY")" "$PEERPID"
if wait_log 'last tab closed — opened a new shell, window hidden' || wait_log 'last tab closed — opened a new shell, window hidden'; then
    ok "R7 셸이 끝나면 새 셸을 띄우고 숨긴다"
else no "R7 숨김 로그가 없다"; fi
sleep 0.6
check "R7 튀어나오지 않는다" "raise=$(logn '\[toggle\] raise') show=$(logn '\[toggle\] show') front=$([ "$("$MI" front)" = "$PEERPID" ] && echo peer || echo other)" \
    "raise=0 show=0 front=peer"
if hidden; then ok "R7 창이 화면에 없다"; else no "R7 창이 화면에 남았다"; fi
if alive; then ok "R7 앱이 살아 있다"; else no "R7 앱이 끝났다"; fi
mark; hotkey
if wait_log '\[toggle\] show' && front_is "$WPID"; then ok "R7 hotkey 로 다시 뜨고 포커스를 받는다"; else no "R7 hotkey 로 다시 뜨지 않는다"; fi
if [ -s "$WORK/peer.log" ] && grep -q '^key' "$WORK/peer.log"; then no "hotkey 가 다른 앱에 샜다 — $(grep -c '^key' "$WORK/peer.log") 번"; else ok "hotkey 가 다른 앱에 새지 않았다"; fi

# ── always_on_top = true ────────────────────────────────────────────────────────────────────────────
if [ "${RAISE_SKIP_AOT:-}" != 1 ]; then
    peer_stop
    sed -i '' -e 's|^always_on_top .*|always_on_top     = true|' "$CFGDIR/config_0.toml"
    KEEP_CFG=1 start_worker
    check "A0 config 에 always_on_top = true 를 적었다" "$(grep -c '^always_on_top *= true' "$CFGDIR/config_0.toml")" 1
    place_peer overlap
    mark
    if click_peer; then ok "A1 다른 앱을 클릭 — 그 앱이 포커스를 받는다"; else no "A1 포커스가 안 갔다"; fi
    sleep 0.5
    check "A1 TildaZ 가 그 앱 위에 남는다" "$(top_pid "$OX" "$OY")" "$WPID"
    info "always_on_top 일 때 TildaZ 의 층 $(tz_layer)"
    mark; hotkey
    if wait_log '\[toggle\] hide$' && hidden; then ok "A2 hotkey — 숨긴다"; else no "A2 hotkey — 숨기지 않았다 (raise $(logn '\[toggle\] raise'))"; fi
    check "A2 앞으로 가져오지 않았다" "$(logn '\[toggle\] raise')" 0
    mark; hotkey
    if wait_log '\[toggle\] show' && front_is "$WPID"; then ok "A3 hotkey — 보이고 포커스를 받는다"; else no "A3 hotkey — 다시 뜨지 않는다"; fi
    if types a3; then ok "A3 글자가 바로 들어간다"; else no "A3 글자가 안 들어간다"; fi
fi

peer_stop
kill_tz
result raise
