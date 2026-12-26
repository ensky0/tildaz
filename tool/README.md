# tool/ — 검증 · 진단 · 측정 도구

이 디렉터리는 **색인일 뿐이에요.** 도구를 어떻게 쓰는지, 어떤 함정이 있는지는
[`AGENTS.md`](../AGENTS.md) 의 해당 절이 단일 출처예요 — 절차를 여기 옮겨 적지 않아요
(같은 내용을 두 군데 두면 한쪽만 갱신돼요).

배포물 (설치 · 패키징 · 서명 · 릴리즈 노트 · 아이콘 · 데스크톱 확장) 은 [`dist/`](../dist) 에 있어요.

## 이름 규칙 ([#644](https://github.com/ensky0/tildaz/issues/644))

1. **도구 이름이 먼저**예요. OS 로 먼저 나누지 않아요 — 같은 도구의 세 platform 판이
   흩어지면 하나를 고칠 때 나머지를 놓쳐요 ([#641](https://github.com/ensky0/tildaz/pull/641) 이
   실제로 그랬어요).
2. **파일이 하나뿐이면 디렉터리를 만들지 않아요.**
3. **OS 에 의존하면 `_linux` · `_macos` · `_windows` 를 붙여요.** 밑줄이 **없으면 OS 무관**이라는
   뜻이에요.
4. 여러 OS 를 지원하면 `Linux · macOS · Windows` 순서로 이어 붙여요 (`_linux_macos`).
   셋 다 되면 밑줄 없음이에요.
5. OS 접미사는 **항상 이름 끝**이에요 (`osc-title-probe-prompt_windows.md`).

## 여러 platform 판이 있는 도구

| 도구 | 판 | 무엇 | 자세한 곳 (AGENTS.md) |
|---|---|---|---|
| [`deadkey-check/`](deadkey-check) | linux · macos · windows | dead key 조합이 실제로 들어오는지 합성 입력으로 판정 | `# 전역 hotkey 의 위치 표기 검증` (fcitx5 함정) · `# macOS — 합성 입력으로 …` · `# Windows — 합성 입력으로 …` |
| [`layout-probe/`](layout-probe) | macos · windows | 활성 keyboard layout 이 어느 키에 어느 글자를 두는지 | `# macOS — 키보드 layout 조회 실측 방법` · `# Windows — 키보드 layout 조회 실측 방법` |
| [`osc-title-probe/`](osc-title-probe) | linux · windows | 자식 셸의 OSC 제목이 언제 도착하는지 (독립 zig 도구 · `zig build probe-check`). `osc-title-probe-prompt_windows.md` 는 #364 Windows 실측 지시문 기록 | — (도구 머리 주석) |
| [`selection-check/`](selection-check) | linux · macos · windows | 마우스 선택 · 오른쪽 · 가운데 클릭이 CLIPBOARD · PRIMARY · 앱에 무엇을 남기는지 자동 판정 (#656 · #657). Windows 판은 같은 칸을 Windows Terminal 에서도 돌린다 | `# Linux — headless sway …` · `# macOS — 합성 입력으로 …` · `# Windows — 합성 입력으로 …` |
| [`config-notice-check_linux_macos.sh`](config-notice-check_linux_macos.sh) · [`config-notice-check_windows.ps1`](config-notice-check_windows.ps1) | linux · macos (`.sh`) · windows | config 가 망가져도 앱이 뜨는지, 무엇을 고쳤다고 알리는지 자동 판정 ([#655](https://github.com/ensky0/tildaz/issues/655)). 두 판의 회차 이름과 판정이 같다 | `# 실행 환경` (`SESSION_GUARD`) · `# Windows — 합성 입력으로 …` |
| [`render-ab-shot/`](render-ab-shot) | linux · macos · windows | 두 앱 판을 같은 화면으로 찍어 최종 그림을 픽셀 수로 견줌 | `# macOS — 렌더 결과와 …` · `# Windows — 렌더 결과를 …` · `# Linux — 글리프 · cluster …` |

## 여러 파일로 된 도구

| 도구 | 무엇 | 자세한 곳 |
|---|---|---|
| [`mouse-probe/`](mouse-probe) | TUI mouse reporting 프로브 (`mouse-probe.sh` · OS 무관) 와 macOS 자동 판정 (`mouse-auto-check_macos.sh`) | [`mouse-probe/README.md`](mouse-probe/README.md) · AGENTS.md `# macOS — 합성 입력으로 …` |
| [`zero-monitor-check/`](zero-monitor-check) | Linux · 모니터가 바뀔 때 TildaZ 와 셸 ([#859](https://github.com/ensky0/tildaz/issues/859)). `zero-monitor-check_linux.sh` 는 nested headless GNOME 에서 사람 손 없이 (마우스 모니터 · 모니터 0 개 · 돌아온 모니터 · 닫힌 창), `zero-output-check_linux.sh` 는 **실제 세션**에서 모든 출력이 사라졌다 돌아올 때 | AGENTS.md `# Linux — GNOME 확장의 모니터 배치를 재는 법` |
| [`stress/`](stress) | 처리량 · 응답 지연 · 유휴 전력 측정 하네스 한 벌. `hygiene.sh` 를 공유해요 | [`stress/README.md`](stress/README.md) · AGENTS.md `# 실행 환경` |

`stress/` 안쪽도 같은 규칙이에요 — `check-input-loss_linux_macos.sh` (Windows 는 `-e` 에 러너를
넘길 수 없어요) · `measure-idle-cstates_linux.sh` (cpuidle sysfs) · `measure-idle-power_linux.sh`
(turbostat · RAPL) · `pane-runner_windows.ps1` · `split-panes_windows.ps1` 만 OS 에 매여 있고,
나머지 (`hygiene.sh` · `terminals.sh` · `compare-terminals.sh` · `measure-repeat.sh` · `measure-input-latency.sh` ·
`measure-idle-latency.sh`) 는 세 platform 다 돌아요. `compare-latency.sh` · `compare-memory.sh` ·
`compare-startup.sh` 는 세 platform 용으로 만들었지만 **지금은 macOS 만** 돼요 — Linux · Windows 의
측정기가 아직 없어요 ([#756](https://github.com/ensky0/tildaz/issues/756)).

## 파일 하나짜리 도구

| 도구 | OS | 무엇 | 자세한 곳 (AGENTS.md) |
|---|---|---|---|
| [`actions-check_windows.ps1`](actions-check_windows.ps1) | Windows | 공통 처리부로 모은 액션 ([#692](https://github.com/ensky0/tildaz/issues/692)) 을 합성 키 · 마우스로 눌러 판정 — 단축키 · `⋯` 메뉴 · `+` · 배치 직후 커서 · IME 조합 중 액션 · 전역 hotkey · `Alt+F4` (Linux `headless-check_linux.sh actions` 의 짝) | `# Windows — 합성 입력으로 …` |
| [`key-tool-check_windows.ps1`](key-tool-check_windows.ps1) | Windows | Key Identifier Tool ([#869](https://github.com/ensky0/tildaz/issues/869)) 과 캡처 창의 입력기 ([#870](https://github.com/ensky0/tildaz/issues/870)) 를 합성 키로 판정 — `--key` · 메뉴 · 새 인스턴스 창 · 한글 모드 | `# Windows — 합성 입력으로 …` |
| [`bands-check.py`](bands-check.py) | 무관 | 띠 화면 캡처의 세로 단면에서 리샘플 서명을 읽음 | `# Linux — headless sway …` |
| [`clusters.py`](clusters.py) | 무관 | atlas · cluster 검증 화면 생성기 (`many` · `stack2` · `overflow` · `mini` · `bands`) | `# macOS — 렌더 결과와 …` |
| [`color-capture_macos.m`](color-capture_macos.m) | macOS | 출력 색공간을 sRGB 로 지정해 창을 캡처 (`--list` 는 창 목록 · 위치) | `# macOS — 색 실측 방법` |
| [`conpty-check_windows.ps1`](conpty-check_windows.ps1) | Windows | 번들 ConPTY 를 바꾼 뒤 TildaZ 가 기대는 동작이 그대로인지 — 첫 출력 지연 · 셸에 새는 입력 · 셸 종료 → 앱 종료 · WSL ([#757](https://github.com/ensky0/tildaz/issues/757)) | [`vendor/conpty/README.md`](../vendor/conpty/README.md) 의 "업데이트 후 확인" |
| [`conpty-update_windows.ps1`](conpty-update_windows.ps1) | Windows | 번들 ConPTY 새 판 목록 · 그 사이 ConPTY 변경 (Terminal 릴리즈 노트) · 바이너리와 판 번호 교체 ([#757](https://github.com/ensky0/tildaz/issues/757)) | [`vendor/conpty/README.md`](../vendor/conpty/README.md) 의 "업데이트 방법" |
| [`cosmic-screen_linux.py`](cosmic-screen_linux.py) | Linux | COSMIC 의 지금 화면 물리 크기 (`cosmic-randr list --kdl`) — `gnome-screen_linux.py` 의 COSMIC 판 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`dmabuf-probe_linux.zig`](dmabuf-probe_linux.zig) | Linux | dma-buf 경로 독립 진단 (`zig build probe-check`) | — (도구 머리 주석) |
| [`emoji-presentation-probe_macos.m`](emoji-presentation-probe_macos.m) | macOS | CoreText 가 이모지 모양 (컬러 / 흑백) 을 어떻게 고르는지 앱 밖에서 잼 — `render-test` (M) 절 · VS16 · VS15 시퀀스 전부 · 이모지가 기본인 글자 전부 ([#771](https://github.com/ensky0/tildaz/issues/771)) | `# macOS — CoreText 가 이모지 모양을 …` |
| [`emoji-presentation-table.py`](emoji-presentation-table.py) | 무관 | 선택자 없는 글자의 기본 모양 (Unicode `Emoji_Presentation`) 표 `src/font/emoji_presentation_table.zig` 를 ghostty 의 uucode 판에서 만듦 · `--check` 는 지금 pin 과 맞는지만 ([#771](https://github.com/ensky0/tildaz/issues/771)) | `# 의존성 관리` |
| [`headless-check_linux.sh`](headless-check_linux.sh) | Linux | headless sway + 가상 키보드로 탭 · 다이얼로그 · 배율 · 첫 실행 · 키 바이트 (`key-bytes` · #684) · 공통 액션 (`actions` · #692) · seat 착탈 (`seat-replug`) · compositor 종료 (`compositor-exit`) · launcher 실패 (`launcher-fatal`) 를 자동 검증 | `# Linux — headless sway …` |
| [`input_macos.m`](input_macos.m) | macOS | 합성 키 입력 (`check` · `focus` · `send return` · `keycode` · `ime-get` · `ime-ascii` · `ime-set` · `mods` · `front` · `window` · `click` · `button` · `clip-save` · `clip-restore`) | `# macOS — 합성 입력으로 …` |
| [`key-bytes.py`](key-bytes.py) | 무관 | 키 하나가 PTY 로 보낸 **바이트를 그대로** 찍음. `legacy` · `kitty` · `mok2` 세 모드 ([#648](https://github.com/ensky0/tildaz/issues/648) · [#650](https://github.com/ensky0/tildaz/issues/650)) | — (도구 머리 주석) |
| [`key-bytes-cases.tsv`](key-bytes-cases.tsv) | 무관 | `Ctrl` + 기호 · 숫자 · Space 의 기대 바이트 표 — 아래 세 판정 도구가 함께 읽는다 ([#684](https://github.com/ensky0/tildaz/issues/684)) | — (표 머리 주석) |
| [`key-bytes-check_macos.sh`](key-bytes-check_macos.sh) | macOS | `key-bytes.py` 를 띄우고 `input_macos` 로 키를 쳐 위 표의 바이트를 자동 판정 (legacy · mok2). 켜진 시스템 단축키는 건너뜀 | `# macOS — 합성 입력으로 …` |
| [`key-tool-check_macos.sh`](key-tool-check_macos.sh) | macOS | Key Identifier Tool ([#869](https://github.com/ensky0/tildaz/issues/869)) 과 다이얼로그의 입력기 ([#870](https://github.com/ensky0/tildaz/issues/870)) 를 합성 키로 판정 — `--key` · 메뉴 · 새 인스턴스 창 · 한글 입력 소스 · `[keys]` 의 새 이름 | `# macOS — 합성 입력으로 …` |
| [`kwin-input_linux.py`](kwin-input_linux.py) | Linux | 가상 KWin (`kwin_wayland --virtual`) 안에 마우스 · 키를 넣음 (`org_kde_kwin_fake_input`) — KWin 은 `vkbd` · `vptr` 의 프로토콜을 내주지 않는다 ([#929](https://github.com/ensky0/tildaz/issues/929)) | `# Linux — headless sway …` |
| [`fake-panel_linux.py`](fake-panel_linux.py) | Linux | 가상 KWin 에 화면 가장자리를 예약하는 빈 layer-shell 창 (가짜 패널) 을 띄움 — KWin 의 배치 영역을 실제처럼 만든다. `fake-plasmashell_linux.py` 의 짝 ([#932](https://github.com/ensky0/tildaz/issues/932)) | AGENTS.md 의 `# Linux — headless sway · nested compositor …` |
| [`fake-plasmashell_linux.py`](fake-plasmashell_linux.py) | Linux | 가상 KWin 의 D-Bus 세션에서 plasmashell 대신 "패널을 뺀 화면" 을 답함 — 앱이 KDE Plasma 에서 본 창을 놓을 자리를 거기에 묻는다 ([#932](https://github.com/ensky0/tildaz/issues/932)) | `# Linux — headless sway …` |
| [`raise-check_linux.sh`](raise-check_linux.sh) | Linux | KDE Plasma · GNOME · Cinnamon · COSMIC 에서 다른 창 뒤로 물러나는지와 그때의 hotkey, `always_on_top` 과 타일링 (Hyprland · sway · COSMIC) 에서 늘 위에 남는지 ([#929](https://github.com/ensky0/tildaz/issues/929)). nested 셸이라 화면에 안 뜬다 | `# Linux — headless sway …` |
| [`kde-toplevel-check_linux.sh`](kde-toplevel-check_linux.sh) | Linux | KDE Plasma 에서 본 창이 일반 창으로 뜨는 경로 ([#932](https://github.com/ensky0/tildaz/issues/932)) — 자리 · 숨김과 보임 · 다른 창과의 순서 · 가상 데스크톱 · 포커스 뺏기 방지 단계 · 다이얼로그 · 마지막 탭 숨김 · 모니터 둘 · layer-shell 로 물러서는 경우. 가상 KWin 이라 화면에 안 뜬다. `real-*` 모드만 지금의 KDE 세션에 창을 띄운다 (실기) | `# Linux — headless sway …` |
| [`raise-check_macos.sh`](raise-check_macos.sh) | macOS | 다른 앱 뒤로 물러난 창에 hotkey 를 누르면 숨지 않고 앞으로 오는지, 다이얼로그 · 마지막 탭 숨김은 그대로인지, `always_on_top` 이면 늘 위에 남는지 ([#929](https://github.com/ensky0/tildaz/issues/929)) | `# macOS — 합성 입력으로 …` |
| [`raise-check_windows.ps1`](raise-check_windows.ps1) | Windows | 위의 Windows 판 — 클릭한 창이 실제로 TildaZ 앞에 오는지, 편집기에 비켜 준 뒤 `always_on_top` 이 돌아오는지도 본다. `key-tool-check_windows.ps1` 의 함수를 빌려 쓴다 (`-Lib`) | `# Windows — 합성 입력으로 …` |
| [`last-tab-check_macos.sh`](last-tab-check_macos.sh) | macOS | 마지막 탭이 닫힐 때 새 셸을 띄우고 숨기는지 (`on_last_tab_close` · [#877](https://github.com/ensky0/tildaz/issues/877)) | `# macOS — 합성 입력으로 …` |
| [`last-tab-check_linux.sh`](last-tab-check_linux.sh) | Linux | 위의 Linux 판 — headless sway 의 두 경로 (`sway` · `layer`) · nested GNOME (`gnome`) · 실제 GNOME 세션 (`gnome-real`) · 실제 Cinnamon 세션 (`cinnamon-real`) · 실제 KDE 세션 (`kde`) | `# Linux — headless sway …` |
| [`last-tab-check_windows.ps1`](last-tab-check_windows.ps1) | Windows | 위의 Windows 판 — 숨긴 채 셸이 끝나는 칸도 본다. `key-tool-check_windows.ps1` 의 함수를 빌려 쓴다 (`-Lib`) | `# Windows — 합성 입력으로 …` |
| [`dialog-shots/`](dialog-shots) | Linux · macOS | 다이얼로그를 같은 목록으로 찍어 그림으로 남김 ([#872](https://github.com/ensky0/tildaz/issues/872)) — `dialog-shots_linux.sh` (headless sway) · `dialog-shots_macos.sh` · 배경 창 `backdrop_macos.m` (그림은 저장소 밖에 씀) | `# Linux — headless sway …` · `# macOS — 합성 입력으로 …` |
| [`key-bytes-check_windows.ps1`](key-bytes-check_windows.ps1) | Windows | 위 도구를 합성 입력으로 돌려 `Ctrl+[` · `Ctrl+Shift+<글자>` 등과 위 표의 바이트를 기대값과 자동 판정 (legacy · kitty · mok2) | `# Windows — 합성 입력으로 …` |
| [`key-redraw-probe.patch`](key-redraw-probe.patch) | 무관 | 측정할 때만 얹는 진단 패치 — 키 입력 뒤 빈 프레임이 에코를 막는지 (Linux `wp_presentation` 화면 표시 시각 · macOS · Windows 출력 통보 계수) ([#763](https://github.com/ensky0/tildaz/issues/763)) | `# 키 입력 뒤 빈 프레임을 재는 법` |
| [`key-redraw-check_linux.sh`](key-redraw-check_linux.sh) | Linux | 키가 화면을 바꾸는 장면 (스크롤백 · 붙여넣기 · dead key · 탭 · 메뉴 · 한글 조합) 을 기준판과 수정판에 똑같이 보내 캡처를 견줌 ([#763](https://github.com/ensky0/tildaz/issues/763)) | `# Linux — headless sway …` |
| [`key-tool-check_linux.sh`](key-tool-check_linux.sh) | Linux | Key Identifier Tool ([#869](https://github.com/ensky0/tildaz/issues/869)) 과 다이얼로그의 입력기 ([#870](https://github.com/ensky0/tildaz/issues/870)) 를 headless sway 에서 합성 키로 판정 — `--key` · 메뉴 · 새 인스턴스 창 · 한글 모드 | `# Linux — headless sway …` |
| [`key-redraw-check_windows.ps1`](key-redraw-check_windows.ps1) | Windows | 키가 화면을 바꾸는 장면 (스크롤백 · 붙여넣기 · IME 조합 · 탭 전환 · 메뉴) 이 키 뒤 150 ms 에 이미 그려졌는지 판정 ([#763](https://github.com/ensky0/tildaz/issues/763)) | `# Windows — 합성 입력으로 …` |
| [`kitty-text-check_windows.ps1`](kitty-text-check_windows.ps1) | Windows | kitty keyboard protocol 의 글자 키 바이트 판정 | `# Windows — 합성 입력으로 …` |
| [`launcher-fatal-check_windows.ps1`](launcher-fatal-check_windows.ps1) | Windows | launcher 기동 실패가 화면에 뜨는지 | `# Windows — 합성 입력으로 …` |
| [`link-click-check_linux.sh`](link-click-check_linux.sh) | Linux | headless sway 안에서 터미널 링크의 밑줄 · 손 커서 · 클릭으로 열림을 합성 마우스 · 키로 자동 판정 ([#647](https://github.com/ensky0/tildaz/issues/647)) | `# Linux — headless sway …` |
| [`link-click-check_windows.ps1`](link-click-check_windows.ps1) | Windows | 터미널 링크의 밑줄 · 손 커서 · 클릭으로 열림을 합성 마우스 · 키로 자동 판정 ([#647](https://github.com/ensky0/tildaz/issues/647)) | `# Windows — 합성 입력으로 …` |
| [`link-shot_linux.py`](link-shot_linux.py) | Linux | 링크 회차의 캡처 판정 — 격자 찾기 · 밑줄 픽셀 · XCursor 테마와 맞댄 커서 모양 | `# Linux — headless sway …` |
| [`portal-screenshot_linux.py`](portal-screenshot_linux.py) | Linux | xdg-desktop-portal 로 화면 캡처 — Cinnamon (XApp 포털) 에서 돼요. 권한 창이 함께 찍혀요. GNOME 은 `response=2` 로 끝나 못 찍어요 | `# Linux — headless sway …` |
| [`position-hotkey-check_linux.sh`](position-hotkey-check_linux.sh) | Linux | 전역 hotkey 의 위치 표기가 이 데스크톱에 실제로 등록되는지 | `# 전역 hotkey 의 위치 표기 검증` |
| [`real-session-check_linux.sh`](real-session-check_linux.sh) | Linux | 실제 Hyprland · GNOME · Cinnamon 세션에 붙어 배율 · layer-shell 부재를 봄 | `# Linux — headless sway …` |
| [`search-bar-check_windows.ps1`](search-bar-check_windows.ps1) | Windows | 버퍼 검색바의 배치 · 키보드 · IME · 마우스 · 메뉴 · pane 분할을 합성 입력과 캡처로 자동 판정 ([#646](https://github.com/ensky0/tildaz/issues/646) · [#675](https://github.com/ensky0/tildaz/issues/675)) | `# Windows — 합성 입력으로 …` |
| [`render-process-check_macos.sh`](render-process-check_macos.sh) | macOS | 기동 직후부터 촘촘히 찍어 **그리는 과정**을 봄 | `# macOS — 렌더 결과와 …` |
| [`repeat-render-check_macos.sh`](repeat-render-check_macos.sh) | macOS | 같은 바이너리를 여러 번 띄워 **실행 간 비결정**을 봄 | `# macOS — 실행마다 화면이 흔들리는지 보는 법` |
| [`present-latency-probe_macos.patch`](present-latency-probe_macos.patch) | macOS | 측정할 때만 얹는 진단 패치 — `nextDrawable` 대기 · present → 화면 표시 지연 · 대조 실험 스위치 ([#476](https://github.com/ensky0/tildaz/issues/476)). **#732 이전 판에만 들어가요** | `# macOS — 표시 대기열을 재는 법` |
| [`key-to-screen_macos.m`](key-to-screen_macos.m) | macOS | 앱 밖에서 재는 키 → 화면 지연 — 합성 키 시각과 ScreenCaptureKit 프레임의 `displayTime` 차이 ([#732](https://github.com/ensky0/tildaz/issues/732)). `--focus` 로 창 가운데를 눌러 포커스를 줌 — `stress/compare-latency.sh` 가 부름 | `# macOS — 표시 대기열을 재는 법` |
| [`present-check_macos.sh`](present-check_macos.sh) | macOS | 여러 앱 판을 번갈아 띄워 표시 경로를 견줌 — 키 → 화면 (`latency` · `--flood`) · Metal HUD 의 Direct / Composited 와 전체화면 전환 영상 (`mode`) · 찢김 눈 시험 (`tearing`) ([#766](https://github.com/ensky0/tildaz/issues/766)) | `# macOS — 표시 대기열을 재는 법` |
| [`proc-usage_macos.c`](proc-usage_macos.c) | macOS | 터미널 하나의 프로세스 집합 (본체 · 자손 · 같은 번들, 셸 쪽 제외) 의 `phys_footprint` · CPU 시간 — `stress/compare-memory.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`key-to-screen_linux.c`](key-to-screen_linux.c) | Linux | 앱 밖에서 재는 키 → 화면 지연 — uinput 키 시각과 portal ScreenCast 프레임의 **도착** 시각 차이 (KDE Plasma). `stress/compare-latency.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`screencast-portal_linux.py`](screencast-portal_linux.py) | Linux | xdg-desktop-portal ScreenCast 를 열고 (화면 하나 · 커서 숨김 · 권한 토큰 재사용) PipeWire fd 를 넘겨 명령을 실행 | 〃 |
| [`startup-to-screen_linux.c`](startup-to-screen_linux.c) | Linux | 명령을 스스로 띄우고 portal 화면 스트림에 마젠타 표식이 처음 보인 프레임이 도착할 때까지 — `stress/compare-startup.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`proc-usage_linux.py`](proc-usage_linux.py) | Linux | 터미널 하나의 프로세스 집합 (창 주인 · 자손, 셸 쪽 제외) 의 PSS · CPU 시간 — `stress/compare-memory.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`key-to-screen_windows.c`](key-to-screen_windows.c) | Windows | 앱 밖에서 재는 키 → 화면 지연 — `SendInput` 시각과 DXGI Desktop Duplication 프레임의 `LastPresentTime` 차이. 창은 터미널 안 프로그램의 조상 사슬로 찾음 — `stress/compare-latency.sh` · `compare-memory.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | 〃 |
| [`proc-usage_windows.c`](proc-usage_windows.c) | Windows | 터미널 하나 (본체 · 자손, 셸 쪽 제외) 의 Private Working Set · CPU 시간, 회차 정리 (`kill`) — `stress/compare-memory.sh` · `compare-startup.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | 〃 |
| [`startup-to-screen_windows.c`](startup-to-screen_windows.c) | Windows | `ShellExecuteEx` 로 띄우고 화면에 마젠타 표식이 처음 보인 프레임의 `LastPresentTime` 까지 — `stress/compare-startup.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | 〃 |
| [`bench-child_windows.c`](bench-child_windows.c) | Windows | 지연 · 메모리 · 시작 시간 측정 때 터미널 안에서 도는 프로그램. 실행 파일 이름이 모드 ([#756](https://github.com/ensky0/tildaz/issues/756)) | 〃 |
| [`dxgi-dup_windows.h`](dxgi-dup_windows.h) · [`proc-tree_windows.h`](proc-tree_windows.h) | Windows | 위 측정기가 함께 쓰는 화면 캡처 · 프로세스 트리 도우미 | 〃 |
| [`gnome-screen_linux.py`](gnome-screen_linux.py) | Linux | GNOME 의 지금 화면 물리 크기 (`Mutter.DisplayConfig`) — GNOME 은 창 위치를 안 알려 줘서 측정기가 표식으로 창을 찾을 때 씀 ([#756](https://github.com/ensky0/tildaz/issues/756)) | [`stress/README.md`](stress/README.md) 의 "다른 터미널과 견주기" |
| [`kwin-window_linux.py`](kwin-window_linux.py) | Linux | KWin 스크립트로 프로세스의 창 위치를 찾고 (조상 pid) 활성화 · 클릭 — KDE Plasma 전용 | 〃 |
| [`startup-to-screen_macos.m`](startup-to-screen_macos.m) | macOS | 명령을 스스로 띄우고 화면에 마젠타 표식이 처음 보인 프레임까지 — `stress/compare-startup.sh` 가 부름 ([#756](https://github.com/ensky0/tildaz/issues/756)) | 〃 |
| [`send-keys_windows.ps1`](send-keys_windows.ps1) | Windows | `SendInput` 합성 키 — Windows 에서 `stress/measure-input-latency.sh` 가 부름. 다른 Windows 도구는 이 파일의 규칙 (키마다 포커스 확인 · scan code 채움) 을 따라 자기 안에 구현 | `# Windows — 합성 입력으로 …` · [`stress/README.md`](stress/README.md) |
| [`shift-hotkey-check_linux.sh`](shift-hotkey-check_linux.sh) | Linux | Shift 와 기호를 함께 적은 전역 hotkey (`ctrl+shift+]`) 가 이 데스크톱에서 실제 키로 토글되는지 (대조군 `ctrl+alt+]` 포함) | `# 전역 hotkey 의 위치 표기 검증` |
| [`surface-inuse-probe_macos.patch`](surface-inuse-probe_macos.patch) | macOS | 측정할 때만 얹는 진단 패치 — 그릴 표시 버퍼 (IOSurface) 를 고를 때 창 서버가 잡고 있던 횟수 ([#769](https://github.com/ensky0/tildaz/issues/769)) | `# macOS — 그릴 표시 버퍼가 창 서버에 잡혀 있는지 재는 법` |
| [`synthetic-style-probe_windows.zig`](synthetic-style-probe_windows.zig) | Windows | DirectWrite 가 글꼴에 없는 bold · italic 을 얼마나 합성하는지 (기울기 · 획 폭 · 글자 간격) 를 잼 ([#759](https://github.com/ensky0/tildaz/issues/759)). 독립 zig 도구 · `zig build probe-check` | `# Windows — DirectWrite 가 합성하는 bold · italic 의 양을 재는 법` |
| [`tab-churn-check_windows.ps1`](tab-churn-check_windows.ps1) | Windows | 탭을 빠르게 열고 닫아 ConPTY teardown 을 봄 | — (도구 머리 주석) |
| [`ukbd_linux.py`](ukbd_linux.py) | Linux | **실제 세션**의 전역 hotkey 를 사람 손 없이 누르는 uinput 가상 키보드 데몬 (`/dev/uinput` · FIFO 로 `key F10`) — GNOME 처럼 `zwp_virtual_keyboard_v1` 을 안 내주는 데스크톱용 | `# 전역 hotkey 의 위치 표기 검증 …` |
| [`vkbd_linux.py`](vkbd_linux.py) | Linux | headless sway 안의 가상 키보드 데몬 (`zwp_virtual_keyboard_v1`) | `# Linux — headless sway …` |
| [`vptr_linux.py`](vptr_linux.py) | Linux | headless sway 안의 가상 포인터 데몬 (`zwlr_virtual_pointer_v1`) — 절대좌표 hover · 클릭 · 드래그 | `# Linux — headless sway …` |
