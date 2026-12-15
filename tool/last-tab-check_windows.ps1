# #877 — 마지막 탭이 닫힐 때의 동작 (`on_last_tab_close`) 을 Windows 에서 합성 키로 잰다.
# macOS · Linux 판 (`last-tab-check_macos.sh` · `last-tab-check_linux.sh`) 의 짝이다.
#
# #900 칸 (Q1~Q5) — 새 기본값 (`auto_start_hidden = true` · `quit`), `--autostart` 실행만 숨기는지, 메뉴의 Quit TildaZ.
#
# powershell.exe -NoProfile -File tool\last-tab-check_windows.ps1                 # 창 일곱 번 · 3 분쯤
# powershell.exe -NoProfile -File tool\last-tab-check_windows.ps1 -Bin <다른 판>\tildaz.exe
#
# 준비 (DPI · 창 찾기 · 포커스 가드) 와 키를 보내는 함수는 `key-tool-check_windows.ps1` 것을 빌려 쓴다 (`-Lib`).
# 격리도 그 도구와 같다 — `APPDATA` 를 임시 폴더로 돌리고, TildaZ 가 떠 있으면 시작하지 않고, 자동 시작
# 레지스트리 값은 끝에 되돌린다. 클립보드는 쓰지 않는다.
#
# ## 판정
#
# - 창이 숨었는가 — `IsWindowVisible`.
# - 새 셸인가 — worker 의 자손인 셸 프로세스의 PID. 글자를 쳐서 묻지 않는다.
# - 앱 로그 — `[tab] last tab closed — opened a new shell, window hidden` 등.
# - 숨긴 채 셸이 끝나는 칸은 키를 보낼 수 없어서 셸 프로세스를 직접 끝낸다.
#
# ## 못 보는 것
#
# 탭바의 `×`. 탭바는 탭이 둘 이상일 때만 보여서 `×` 로는 마지막 탭을 닫을 수 없다.

param([string]$Bin = '')

if (-not $Bin) { $Bin = Join-Path $PSScriptRoot '..\zig-out\bin\tildaz.exe' }
. (Join-Path $PSScriptRoot 'key-tool-check_windows.ps1') -Lib -Bin $Bin

$Root = Join-Path $env:TEMP 'tildaz-last-tab-check'
$VKE = 0x45; $VKX = 0x58; $VKI = 0x49; $VKT = 0x54; $VKW = 0x57
$script:spawned = @()

# 그 조합을 다른 프로그램이 전역 단축키로 잡고 있는가. 잡혀 있으면 키가 TildaZ 에 오지 않는다.
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class LTHK {
  [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
  [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr h, int id);
  public static bool Taken(uint mods, uint vk) { if (!RegisterHotKey(IntPtr.Zero, 77, mods | 0x4000, vk)) return true; UnregisterHotKey(IntPtr.Zero, 77); return false; }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowW(string cls, string title);
  // 숨은 창까지 찾는다 (KT.Tops 는 보이는 창만 센다).
  public static IntPtr Find(string cls) { return FindWindowW(cls, null); }
}
"@

function AppAlive { return @(Get-Process -Id $script:wpid -ErrorAction SilentlyContinue).Count -gt 0 }
function Cnt([string]$pat) { return @(Logs | Where-Object { $_ -match $pat }).Count }
function Wait-Until([scriptblock]$cond, [int]$ms = 6000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 150 }
    return [bool](& $cond)
}
# worker 의 자손인 셸 (cmd.exe) 의 PID. ConPTY 호스트 (OpenConsole.exe) 는 뺀다.
function Shells {
    $all = @(Get-CimInstance Win32_Process)
    $kids = @($script:wpid); $found = @()
    for ($depth = 0; $depth -lt 3; $depth++) {
        $next = @($all | Where-Object { $kids -contains $_.ParentProcessId })
        $found += @($next | Where-Object { $_.Name -eq 'cmd.exe' } | ForEach-Object { [int]$_.ProcessId })
        $kids = @($next | ForEach-Object { $_.ProcessId })
        if ($kids.Count -eq 0) { break }
    }
    $found = @($found | Sort-Object -Unique)
    $script:spawned = @($script:spawned + $found | Sort-Object -Unique)
    return $found
}
function HotkeyVk {
    $t = [IO.File]::ReadAllText((Join-Path $script:AppDir 'config_0.toml'))
    if ($t -match '(?m)^hotkey\s*=\s*"[fF](\d+)"') { return 0x6F + [int]$matches[1] }
    throw 'config 의 hotkey 가 F 키가 아니다'
}
# 전역 hotkey. 숨은 동안은 우리 창에 포커스가 없어서 포커스를 보지 않고 보낸다.
function Hotkey { [void][KT]::KeyOne([uint16]$script:hk, 0, $true); Start-Sleep -Milliseconds 80; [void][KT]::KeyOne([uint16]$script:hk, 0, $false) }
function Visible { return [KT]::IsWindowVisible($script:h) }
function Show-Again {
    Hotkey
    if (-not (Wait-Until { Visible } 4000)) { return $false }
    Start-Sleep -Milliseconds 1500
    $script:target = $script:h; Guard
    return $true
}
function Type-Exit {
    $script:target = $script:h; Guard
    # 한글 모드면 영문으로.
    if (([KT]::ImeMode($script:h) -band 1) -eq 1) { Tap @($VK.Hangul); Start-Sleep -Milliseconds 400 }
    foreach ($k in @($VKE, $VKX, $VKI, $VKT)) { Tap @($k) }
    Tap @($VK.Enter)
}
function Set-Config([string]$policy, [string]$shell) {
    $cfg = Join-Path $script:AppDir 'config_0.toml'
    $t = [IO.File]::ReadAllText($cfg)
    $t = ([regex]'(?m)^on_last_tab_close\s*=.*$').Replace($t, "on_last_tab_close = `"$policy`"", 1)
    if ($shell) { $t = ([regex]'(?m)^shell\s*=.*$').Replace($t, "shell            = `"$shell`"", 1) }
    [IO.File]::WriteAllText($cfg, $t, (New-Object Text.UTF8Encoding $false))
}
function Wait-AppGone([int]$ms = 10000) {
    return (Wait-Until { @(Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin }).Count -eq 0 } $ms)
}

# $id 칸 이름, $old 닫기 전의 셸 PID, $n0 닫기 전의 숨김 로그 수. 숨김 → 살아 있음 → 새 셸 → 다시 띄움.
function Expect-HiddenThenNewShell([string]$id, [string]$what, [int[]]$old, [int]$n0) {
    $logged = Wait-Until { (Cnt 'last tab closed — opened a new shell, window hidden') -gt $n0 } 6000
    Start-Sleep -Milliseconds 700
    $alive = AppAlive
    $hidden = -not (Visible)
    $now = @(Shells)
    $fresh = ($now.Count -eq 1) -and ($old -notcontains $now[0])
    Record $id "$what — 숨기고 새 셸" '로그 · 창 숨음 · 앱 생존 · 새 셸 하나' "로그 $logged · 창 $(if ($hidden) { '숨음' } else { '보임' }) · 앱 $alive · 셸 [$($old -join ',')] → [$($now -join ',')]" ($logged -and $alive -and $hidden -and $fresh)
    if (-not $alive) { return $false }
    $shown = Show-Again
    Record "${id}b" "$what — hotkey 로 다시 뜬다" '보임 · 포커스' "$(if ($shown) { '보임' } else { '숨음' })" $shown
    return $shown
}

function Run-LastTab {
    $env:TILDAZ_VERBOSE = '1'
    Start-Worker
    $script:hk = HotkeyVk
    $cfg = [IO.File]::ReadAllText((Join-Path $script:AppDir 'config_0.toml'))
    Record 'L0' '새 config 의 기본값 (#900)' 'on_last_tab_close = "quit"' "$([regex]::Match($cfg, '(?m)^on_last_tab_close.*$').Value)" ($cfg -match '(?m)^on_last_tab_close = "quit"')
    $head = (($cfg -split "`n") | Select-Object -First 3) -join ' '
    Record 'L0b' '새 config 맨 위의 Key Identifier Tool 안내 (#879)' '있음' "$($head.Trim())" ($head -match 'Key Identifier Tool')
    # #900 — 기본값이 quit 이 됐다. 아래 칸들은 hide 를 재므로 적고 다시 띄운다.
    Stop-Ours
    Set-Config 'hide' ''
    Start-Worker

    # pane 닫기의 기본 키 (Ctrl+Shift+X) 를 다른 프로그램이 잡고 있으면 그 칸만 다른 키로 잰다.
    $paneKeys = @($VK.Ctrl, $VK.Shift, $VKX); $paneName = 'Ctrl+Shift+X'
    if ([LTHK]::Taken(6, $VKX)) {
        Stop-Ours
        $cfgPath = Join-Path $script:AppDir 'config_0.toml'
        $c2 = ([regex]'(?m)^close_pane\s*=.*$').Replace([IO.File]::ReadAllText($cfgPath), 'close_pane = ["ctrl+shift+f8"]', 1)
        [IO.File]::WriteAllText($cfgPath, $c2, (New-Object Text.UTF8Encoding $false))
        Start-Worker
        $paneKeys = @($VK.Ctrl, $VK.Shift, 0x77); $paneName = 'Ctrl+Shift+F8'
        "주의: Ctrl+Shift+X 를 다른 프로그램이 전역 단축키로 잡고 있다 — pane 닫기를 $paneName 로 바꿔 잰다"
    }

    $first = @(Shells)
    "처음 셸: [$($first -join ',')] · hotkey vk=0x$('{0:x}' -f $script:hk)"
    if ($first.Count -ne 1) { Record 'L1' '처음 셸 찾기' '셸 하나' "[$($first -join ',')]" $false; return }

    # L1 대조 — 탭이 둘이면 하나를 끝내도 숨기지 않는다.
    $n0 = Cnt 'last tab closed'
    Tap @($VK.Ctrl, $VK.Shift, $VKT); Start-Sleep -Seconds 2
    $two = @(Shells)
    Type-Exit; Start-Sleep -Seconds 2
    $one = @(Shells)
    Record 'L1' '탭 둘에서 exit' '숨기지 않는다 · 처음 셸이 남는다' "셸 $($two.Count) → [$($one -join ',')] · 창 $(if (Visible) { '보임' } else { '숨음' }) · 로그 $((Cnt 'last tab closed') - $n0)" ($two.Count -eq 2 -and $one.Count -eq 1 -and $one[0] -eq $first[0] -and (Visible) -and (Cnt 'last tab closed') -eq $n0)

    # L2 exit · L3 탭 닫기 · L4 pane 닫기.
    $old = @(Shells); $n0 = Cnt 'opened a new shell, window hidden'
    Type-Exit
    if (-not (Expect-HiddenThenNewShell 'L2' '셸에서 exit' $old $n0)) { return }

    $old = @(Shells); $n0 = Cnt 'opened a new shell, window hidden'
    Tap @($VK.Ctrl, $VK.Shift, $VKW)
    if (-not (Expect-HiddenThenNewShell 'L3' '탭 닫기 (Ctrl+Shift+W)' $old $n0)) { return }

    $old = @(Shells); $n0 = Cnt 'opened a new shell, window hidden'
    Tap $paneKeys
    if (-not (Expect-HiddenThenNewShell 'L4' "pane 닫기 ($paneName)" $old $n0)) { return }

    # 닫힌 셸의 종료 알림이 뒤늦게 와도 새 셸은 남는다 (#877 — 알림이 탭 주소로 오던 결함).
    $keep = @(Shells); Start-Sleep -Seconds 3; $still = @(Shells)
    Record 'L4c' '닫은 뒤 3 초' '앱 · 새 셸 그대로' "앱 $(AppAlive) · 셸 [$($keep -join ',')] → [$($still -join ',')] · 창 $(if (Visible) { '보임' } else { '숨음' })" ((AppAlive) -and $keep.Count -eq 1 -and $still.Count -eq 1 -and $keep[0] -eq $still[0] -and (Visible))

    # L5 새 셸에 키가 닿는다 — 다시 뜬 창에서 exit 를 친다.
    $old = @(Shells); $n0 = Cnt 'opened a new shell, window hidden'
    Type-Exit
    if (-not (Expect-HiddenThenNewShell 'L5' '다시 뜬 새 셸에서 exit' $old $n0)) { return }

    # W1 hotkey 로 숨긴 채 셸이 끝난다 — 숨은 그대로 새 셸. 앞 칸에서 5 초 넘게 지난 뒤에.
    $script:target = $script:h; Guard; Hotkey
    $hid = Wait-Until { -not (Visible) } 3000
    Start-Sleep -Milliseconds 6500
    $old = @(Shells); $n0 = Cnt 'opened a new shell, window was already hidden'
    Stop-Process -Id $old[0] -Force -ErrorAction SilentlyContinue
    $logged = Wait-Until { (Cnt 'opened a new shell, window was already hidden') -gt $n0 } 6000
    Start-Sleep -Milliseconds 700; $now = @(Shells)
    Record 'W1' '숨긴 채 셸이 끝남' '숨은 그대로 · 새 셸 · 앱 생존' "hotkey 숨김 $hid · 로그 $logged · 창 $(if (Visible) { '보임' } else { '숨음' }) · 앱 $(AppAlive) · 셸 [$($old -join ',')] → [$($now -join ',')]" ($hid -and $logged -and -not (Visible) -and (AppAlive) -and $now.Count -eq 1 -and $old -notcontains $now[0])
    if (-not (AppAlive)) { return }

    # W2 6.5 초 뒤에 또 끝나도 산다 (5 초 가드 밖).
    Start-Sleep -Milliseconds 6500
    $old = @(Shells); $n0 = Cnt 'opened a new shell, window was already hidden'
    Stop-Process -Id $old[0] -Force -ErrorAction SilentlyContinue
    $logged = Wait-Until { (Cnt 'opened a new shell, window was already hidden') -gt $n0 } 6000
    Start-Sleep -Milliseconds 700; $now = @(Shells)
    Record 'W2' '숨긴 채 6.5 초 뒤 또 끝남' '앱 생존 · 새 셸' "로그 $logged · 앱 $(AppAlive) · 셸 [$($old -join ',')] → [$($now -join ',')]" ($logged -and (AppAlive) -and $now.Count -eq 1 -and $old -notcontains $now[0])
    if (-not (AppAlive)) { return }
    $shown = Show-Again
    Record 'W2b' '그 뒤 hotkey' '보임' "$(if ($shown) { '보임' } else { '숨음' })" $shown

    # W3 숨긴 채 띄운 셸이 5 초 안에 또 끝나면 그만둔다.
    $script:target = $script:h; Guard; Hotkey
    [void](Wait-Until { -not (Visible) } 3000)
    Start-Sleep -Milliseconds 6500
    $old = @(Shells); $n0 = Cnt 'opened a new shell, window was already hidden'; $q0 = Cnt 'quitting instead of retrying'
    Stop-Process -Id $old[0] -Force -ErrorAction SilentlyContinue
    [void](Wait-Until { (Cnt 'opened a new shell, window was already hidden') -gt $n0 } 6000)
    Start-Sleep -Milliseconds 1200
    $now = @(Shells)
    if ($now.Count -eq 1) { Stop-Process -Id $now[0] -Force -ErrorAction SilentlyContinue }
    $gone = Wait-AppGone 8000
    Record 'W3' '숨긴 채 띄운 셸이 2 초 만에 또 끝남' '앱이 끝난다 · 이유 로그' "앱 종료 $gone · 이유 로그 $((Cnt 'quitting instead of retrying') - $q0)" ($gone -and ((Cnt 'quitting instead of retrying') - $q0) -eq 1)
    Stop-Ours

    # L6 quit 설정 — 예전처럼 끝난다.
    Set-Config 'quit' ''
    Start-Worker
    $n0 = Cnt 'opened a new shell'
    Type-Exit
    $gone = Wait-AppGone 8000
    $dlg = @([KT]::Tops(0, '') | Where-Object { [KT]::ClassOf($_) -like 'TildaZ*' })
    Record 'L6' 'quit 설정에서 exit' '앱이 끝난다 · 새 셸 없음' "앱 종료 $gone · 새 셸 로그 $((Cnt 'opened a new shell') - $n0) · 남은 TildaZ 창 $($dlg.Count)" ($gone -and (Cnt 'opened a new shell') -eq $n0)
    Stop-Ours

    # L7 곧바로 끝나는 셸 — 한 번 이어 간 뒤 그만둔다.
    Set-Config 'hide' 'cmd.exe /c exit'
    $n0 = Cnt 'opened a new shell'; $q0 = Cnt 'quitting instead of retrying'
    Start-Process -FilePath $Bin | Out-Null
    Start-Sleep -Seconds 2
    $gone = Wait-AppGone 15000
    $fatal = @(Logs | Where-Object { $_ -match '\[fatal\]' })
    Record 'L7' '곧바로 끝나는 셸' '한 번 이어 가고 끝난다 · 이유 로그' "앱 종료 $gone · 새 셸 로그 $((Cnt 'opened a new shell') - $n0) · 이유 로그 $((Cnt 'quitting instead of retrying') - $q0) · fatal $($fatal.Count)" ($gone -and ((Cnt 'opened a new shell') - $n0) -eq 1 -and ((Cnt 'quitting instead of retrying') - $q0) -eq 1 -and $fatal.Count -eq 0)
    Stop-Ours

    # L8 `-e` 실행 — 설정과 무관하게 끝난다.
    Set-Config 'hide' 'cmd.exe'
    $short = Join-Path $script:Out 'short.cmd'
    [IO.File]::WriteAllText($short, "@ping -n 4 127.0.0.1 >nul`r`n", (New-Object Text.ASCIIEncoding))
    Start-Process -FilePath $Bin -ArgumentList '--instance', '9', '-e', "`"$short`"" | Out-Null
    Start-Sleep -Milliseconds 1800
    $up = @(Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin }).Count
    $gone = Wait-AppGone 12000
    Record 'L8' '-e 로 띄운 프로그램이 끝남' '떴다가 앱도 끝난다' "뜬 프로세스 $up · 앱 종료 $gone · 새 셸 로그 $(Cnt 'instance 9.*opened a new shell')" ($up -ge 1 -and $gone)
    Stop-Ours

    Run-Issue900
}

# #900 — 새 기본값 · 자동 실행만 숨김 · 메뉴의 Quit TildaZ. macOS · Linux 판의 Q1~Q5 와 같은 칸이다.
function Run-Issue900 {
    # 새 config (사람이 띄운 실행) — 숨지 않고, 기본값 quit 이라 exit 로 끝난다.
    Remove-Item (Join-Path $script:AppDir 'config_*.toml') -Force -ErrorAction SilentlyContinue
    $h0 = Cnt 'auto_start_hidden — started at login'
    Start-Worker
    $cfgPath = Join-Path $script:AppDir 'config_0.toml'
    $cfg = [IO.File]::ReadAllText($cfgPath)
    Record 'Q1' '새 config 의 auto_start_hidden 기본값' 'auto_start_hidden = true' "$([regex]::Match($cfg, '(?m)^auto_start_hidden.*$').Value)" ($cfg -match '(?m)^auto_start_hidden\s*=\s*true')
    Record 'Q1b' '사람이 띄운 실행은 숨기지 않는다' '보임 · 숨김 로그 0' "창 $(if (Visible) { '보임' } else { '숨음' }) · 숨김 로그 $((Cnt 'auto_start_hidden — started at login') - $h0)" ((Visible) -and (Cnt 'auto_start_hidden — started at login') -eq $h0)
    $n0 = Cnt 'opened a new shell'
    Type-Exit
    $gone = Wait-AppGone 8000
    Record 'Q2' '기본값 quit — exit' '앱이 끝난다 · 새 셸 없음' "앱 종료 $gone · 새 셸 로그 $((Cnt 'opened a new shell') - $n0)" ($gone -and (Cnt 'opened a new shell') -eq $n0)
    Stop-Ours

    # 로그인 자동 실행 — launcher 를 `--autostart` 로 부른다. dev 판은 auto_start 기본이 false 라 켠다
    # (launcher 는 auto_start 가 꺼진 config 를 자동 실행으로 띄우지 않는다).
    $t = ([regex]'(?m)^auto_start\s*=.*$').Replace([IO.File]::ReadAllText($cfgPath), 'auto_start        = true', 1)
    [IO.File]::WriteAllText($cfgPath, $t, (New-Object Text.UTF8Encoding $false))
    $h0 = Cnt 'auto_start_hidden — started at login'
    Start-Process -FilePath $Bin -ArgumentList '--autostart' | Out-Null
    $w = $null
    [void](Wait-Until { $script:w = @(Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin -and $_.CommandLine -match '--instance 0' }); $script:w.Count -gt 0 } 15000)
    $w = $script:w
    [void](Wait-Until { (Cnt 'auto_start_hidden — started at login') -gt $h0 } 8000)
    Start-Sleep -Seconds 2
    if ($w.Count -eq 0) { Record 'Q3' '자동 실행 — worker' '뜬다' '안 뜸' $false; return }
    $script:wpid = [int]$w[0].ProcessId
    $script:h = [LTHK]::Find($MainClass)
    Record 'Q3' 'launcher 가 worker 에 --autostart 를 넘긴다' '명령줄에 --autostart' "$($w[0].CommandLine)" ($w[0].CommandLine -match '--autostart')
    Record 'Q3b' '자동 실행은 숨긴 채 시작한다' '숨김 로그 · 창 있음 · 숨음' "숨김 로그 $((Cnt 'auto_start_hidden — started at login') - $h0) · 창 $(if ($script:h -eq [IntPtr]::Zero) { '없음' } elseif (Visible) { '보임' } else { '숨음' })" (((Cnt 'auto_start_hidden — started at login') - $h0) -eq 1 -and $script:h -ne [IntPtr]::Zero -and -not (Visible))
    $fg = [KT]::GetForegroundWindow()
    Record 'Q3c' '창이 맨 앞에 오지 않는다' '맨 앞이 아님' "맨 앞 '$([KT]::Title($fg))'" ($fg -ne $script:h)
    if ($script:h -eq [IntPtr]::Zero) { return }
    $script:hk = HotkeyVk
    $shown = Show-Again
    Record 'Q4' 'hotkey 로 처음 뜬다' '보임 · 포커스' "$(if ($shown) { '보임' } else { '숨음' })" $shown
    if (-not $shown) { return }

    # 메뉴의 Quit TildaZ — 맨 아래 항목이다 (End). `⋯` 는 탭이 하나여도 떠 있다 (#329). 탭을 둘로 만드는 것은 종료 확인 창을 보려는 것이다 (#900).
    [KT]::Topmost($script:h, $true)
    Tap @($VK.Ctrl, $VK.Shift, $VKT); Start-Sleep -Seconds 2
    $m = MorePt; ClickMain $m[0] $m[1]
    $menuShot = Shot $script:h 'q5_menu' $false
    Tap @($VK.End); Tap @($VK.Enter); Start-Sleep -Seconds 1
    $dlg = @([KT]::Tops([uint32]$script:wpid, 'TildaZScrollableDialogWindow'))
    Record 'Q5' '메뉴 Quit — 종료 확인을 묻는다' '앱 생존 · 확인 창' "앱 $(AppAlive) · 확인 창 $($dlg.Count) · 메뉴 사진 $menuShot" ((AppAlive) -and $dlg.Count -eq 1)
    if ($dlg.Count -ne 1) { return }
    $dlgShot = Shot $dlg[0] 'q5_confirm' $true
    $script:target = $dlg[0]; Guard; Tap @($VK.Enter)
    $gone = Wait-AppGone 8000
    # Windows 는 확인 결과를 로그에 남기지 않는다 (Linux 만 `confirm result=`). 앱이 끝났는지로 본다.
    Record 'Q5b' '메뉴 Quit — 확인 (Enter) 하면 앱이 끝난다' '앱 종료' "앱 종료 $gone · 사진 $dlgShot" $gone
}

# ---------- 실행 ----------

if (@(Our-Procs).Count -gt 0) { throw "TildaZ 가 떠 있다 — 창 이름 · 전역 hotkey 가 겹친다. 내리고 다시 돌린다: $((Our-Procs | ForEach-Object { $_.ProcessId }) -join ', ')" }
$runBefore = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
$appDataBefore = $env:APPDATA
$verboseBefore = $env:TILDAZ_VERBOSE
$script:Out = $Root
Remove-Item $script:Out -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $script:Out | Out-Null
$env:APPDATA = Join-Path $script:Out 'appdata'
New-Item -ItemType Directory -Force $env:APPDATA | Out-Null
$script:AppDir = Join-Path $env:APPDATA 'tildaz-dev'
$script:shotN = 0
"===== lasttab  (bin $Bin)"
try {
    Run-LastTab
} catch {
    Record 'ERR' '회차 중단' '끝까지' ($_.Exception.Message) $false
} finally {
    ReleaseAll
    Stop-Ours
    foreach ($p in $script:spawned) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
    $env:APPDATA = $appDataBefore
    $env:TILDAZ_VERBOSE = $verboseBefore
    $runAfter = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
    if ($null -eq $runBefore -and $null -ne $runAfter) { Remove-ItemProperty $RunKey -Name 'tildaz-dev' -ErrorAction SilentlyContinue }
    elseif ($null -ne $runBefore -and $runBefore -ne $runAfter) { Set-ItemProperty $RunKey -Name 'tildaz-dev' -Value $runBefore }
    "정리: 자동 시작 값 전 '$runBefore' · 회차 뒤 '$runAfter' → 되돌림 · 남은 TildaZ $(@(Our-Procs).Count)"
}
""
$fails = @($script:results | Where-Object { $_.tag -eq 'FAIL' })
$pass = @($script:results | Where-Object { $_.tag -eq 'PASS' }).Count
"결과: 통과 $pass · 실패 $($fails.Count)   (로그 $script:AppDir)"
if ($fails.Count -gt 0) { exit 1 }
exit 0
