# #929 — 다른 창 뒤로 물러난 TildaZ 를 hotkey 로 앞으로 가져오는지, `always_on_top` 이 늘 위에 두는지
# Windows 에서 합성 클릭과 키로 잰다. Linux 판 (`raise-check_linux.sh`) 의 짝이다.
#
# powershell.exe -NoProfile -File tool\raise-check_windows.ps1                    # 창 세 번 · 2 분쯤
# powershell.exe -NoProfile -File tool\raise-check_windows.ps1 -Bin <고치기 전 판>\tildaz.exe -SkipOnTop
#
# 준비 (DPI · 창 찾기 · 포커스 가드) 와 키 함수는 `key-tool-check_windows.ps1` 것을 빌려 쓴다 (`-Lib`).
# `APPDATA` 를 임시 폴더로 돌려 사용자 config 를 안 건드린다. 창 이름과 hotkey 가 판마다 달라서 (#654)
# 설치된 릴리즈 TildaZ 는 떠 있어도 된다. dev 판이 떠 있으면 시작하지 않는다.
#
# ## 판정
#
# - 어느 창이 위인가 — 두 창이 겹친 자리의 `WindowFromPoint`. 화면에 실제로 보이는 창이다.
# - 포커스 — `GetForegroundWindow`. hotkey 뒤에는 포커스 가드를 부르지 않고 먼저 읽는다 (가드가 포커스를
#   되찾아 주면 결함이 가려진다).
# - 글자가 들어가는가 — 셸에 `md <이름>` 을 쳐서 폴더가 생기는지.
# - 다른 창은 이 도구가 띄우는 별도 프로세스의 창이다 (`WM_ACTIVATEAPP` 은 다른 프로세스일 때만 온다).

param([string]$Bin = '', [switch]$SkipOnTop)

if (-not $Bin) { $Bin = Join-Path $PSScriptRoot '..\zig-out\bin\tildaz.exe' }
. (Join-Path $PSScriptRoot 'key-tool-check_windows.ps1') -Lib -Bin $Bin

$Root = Join-Path $env:TEMP 'tildaz-raise-check'
$OtherTitle = 'TZ-RAISE-OTHER'

Add-Type @"
using System; using System.Runtime.InteropServices;
public static class RC {
  [StructLayout(LayoutKind.Sequential)] public struct P { public int x, y; }
  [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(P p);
  [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint f);
  [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetLong(IntPtr h, int i);
  [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
  public static IntPtr At(int x, int y) { var p = new P(); p.x = x; p.y = y; return GetAncestor(WindowFromPoint(p), 2); }
  public static bool IsTopmost(IntPtr h) { return (GetLong(h, -20).ToInt64() & 8) != 0; }
  public static void Place(IntPtr h, int x, int y, int w, int ht) { SetWindowPos(h, IntPtr.Zero, x, y, w, ht, 0x0004 | 0x0010); }
}
"@

function Cnt([string]$pat) { return @(Logs | Where-Object { $_ -match $pat }).Count }
function Wait-Until([scriptblock]$cond, [int]$ms = 2500) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 100 }
    return [bool](& $cond)
}
function Visible { return [KT]::IsWindowVisible($script:h) }
function Fg { return [KT]::GetForegroundWindow() }
function Name([IntPtr]$w) { if ($w -eq $script:h) { return 'TildaZ' }; if ($w -eq $script:o) { return '다른 창' }; return "'$([KT]::Title($w))'" }
# 전역 hotkey. 포커스를 보지 않고 보낸다. 창이 자리를 잡을 때까지 기다린다.
function Hotkey { [void][KT]::KeyOne([uint16]$script:hk, 0, $true); Start-Sleep -Milliseconds 80; [void][KT]::KeyOne([uint16]$script:hk, 0, $false); Start-Sleep -Milliseconds 900 }
function ClickAt([int]$x, [int]$y) { [KT]::MoveTo($x, $y); Start-Sleep -Milliseconds 150; [KT]::Click(); Start-Sleep -Milliseconds 700 }
function ClickOther {
    $r = New-Object KT+RECT; [void][KT]::GetWindowRect($script:o, [ref]$r)
    if ([RC]::At($r.L + 30, $r.T + 30) -ne $script:o) { throw "누를 자리에 다른 창이 있다: $(Name ([RC]::At($r.L + 30, $r.T + 30)))" }
    ClickAt ($r.L + 30) ($r.T + 30)
}
function OnTop { return [RC]::At($script:ox, $script:oy) }
# 가드 없이 지금 포커스를 확인하고 나서만 친다.
function Type-Md([string]$name) {
    if ((Fg) -ne $script:h) { return $false }
    $script:target = $script:h
    if (([KT]::ImeMode($script:h) -band 1) -eq 1) { Tap @($VK.Hangul); Start-Sleep -Milliseconds 400 }
    foreach ($c in "MD $name".ToUpper().ToCharArray()) { Tap @([int]$c) }
    Tap @($VK.Enter)
    return (Wait-Until { Test-Path (Join-Path $script:Cwd $name) } 3000)
}
function Shell-Pid {
    $all = @(Get-CimInstance Win32_Process); $kids = @($script:wpid)
    for ($d = 0; $d -lt 3; $d++) {
        $next = @($all | Where-Object { $kids -contains $_.ParentProcessId })
        $c = @($next | Where-Object { $_.Name -eq 'cmd.exe' }); if ($c.Count -gt 0) { return [int]$c[0].ProcessId }
        $kids = @($next | ForEach-Object { $_.ProcessId })
    }
    return 0
}
function Set-Key([string]$key, [string]$value) {
    $cfg = Join-Path $script:AppDir 'config_0.toml'; $t = [IO.File]::ReadAllText($cfg)
    $rx = [regex]"(?m)^$key\s*=.*$"
    if (-not $rx.IsMatch($t)) { throw "config 에 $key 가 없다" }
    [IO.File]::WriteAllText($cfg, $rx.Replace($t, "$key = $value", 1), (New-Object Text.UTF8Encoding $false))
}
function Start-Other {
    $f = Join-Path $script:Out 'other.ps1'
    $code = @'
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class O {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
}
"@
[void][O]::SetProcessDpiAwarenessContext([IntPtr](-4))
[void][O]::ShowWindow([O]::GetConsoleWindow(), 0)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$w = New-Object Windows.Forms.Form
$w.Text = 'TZ-RAISE-OTHER'; $w.FormBorderStyle = 'None'; $w.StartPosition = 'Manual'; $w.BackColor = 'SteelBlue'
$w.Bounds = New-Object Drawing.Rectangle 100, 200, 400, 300
[void]$w.ShowDialog()
'@
    [IO.File]::WriteAllText($f, $code, (New-Object Text.UTF8Encoding $true))
    $script:op = Start-Process powershell.exe -PassThru -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$f`""
    $script:o = [IntPtr]::Zero
    [void](Wait-Until { $w = @([KT]::Tops(0, '') | Where-Object { [KT]::Title($_) -eq $OtherTitle }); if ($w.Count -gt 0) { $script:o = $w[0] }; $script:o -ne [IntPtr]::Zero } 15000)
    if ($script:o -eq [IntPtr]::Zero) { throw '다른 창을 못 띄웠다' }
    Start-Sleep -Seconds 1
}
# 다른 창을 클릭할 때는 **안쪽** 을 누른다. 제목 줄을 누르면 Windows 가 단추를 뗄 때 그 창을 한 번 더 올려서,
# 순서를 잘못 양보한 결함이 가려진다 (#929 실기).
# 다른 창을 터미널 왼쪽 끝에 걸치게 / 안 겹치게 둔다. 겹친 자리의 한 점을 `ox` · `oy` 에 남긴다.
function Place-Other([bool]$overlap) {
    $r = New-Object KT+RECT; [void][KT]::GetWindowRect($script:h, [ref]$r)
    if ($r.L -lt 700) { throw "터미널 왼쪽에 자리가 없다 (rect $([KT]::Rect($script:h)))" }
    $script:ox = $r.L + 200; $script:oy = 900
    if ($overlap) { [RC]::Place($script:o, $r.L - 600, 500, 1000, 700) } else { [RC]::Place($script:o, 60, 500, 500, 500) }
    Start-Sleep -Milliseconds 400
}

function Run-Default {
    Place-Other $true
    $rect = [KT]::Rect($script:h)

    ClickOther
    Record 'R1' '다른 창을 클릭' '다른 창이 앞 · TildaZ 는 보임' "겹친 자리 $(Name (OnTop)) · 포커스 $(Name (Fg)) · TildaZ $(if (Visible) { '보임' } else { '숨음' })" ((OnTop) -eq $script:o -and (Fg) -eq $script:o -and (Visible))
    [void](Shot $script:h 'behind')

    $n0 = Cnt '\[toggle\] raise'
    Hotkey
    $okTop = (OnTop) -eq $script:h; $okFg = (Fg) -eq $script:h; $r2 = [KT]::Rect($script:h)
    Record 'R2' '뒤에 있을 때 hotkey' '맨 앞 · 포커스 · 같은 자리 · raise 로그' "겹친 자리 $(Name (OnTop)) · 포커스 $(Name (Fg)) · 자리 $rect → $r2 · 로그 $((Cnt '\[toggle\] raise') - $n0)" ($okTop -and $okFg -and (Visible) -and $r2 -eq $rect -and ((Cnt '\[toggle\] raise') - $n0) -eq 1)
    [void](Shot $script:h 'raised')
    $typed = Type-Md 'r2ok'
    Record 'R2b' '바로 글자를 친다' '셸이 받음' "$typed" $typed

    if (-not (Visible)) { Hotkey }
    if ((Fg) -ne $script:h) { $script:target = $script:h; Guard }
    Hotkey
    Record 'R3' '앞에 있을 때 hotkey' '숨음' "$(if (Visible) { '보임' } else { '숨음' })" (-not (Visible))
    if (Visible) { return }
    Hotkey
    Record 'R4' '숨은 채 hotkey' '보임 · 맨 앞 · 포커스' "$(if (Visible) { '보임' } else { '숨음' }) · 겹친 자리 $(Name (OnTop)) · 포커스 $(Name (Fg))" ((Visible) -and (OnTop) -eq $script:h -and (Fg) -eq $script:h)

    # Windows 의 포커스 뺏기 방지는 간헐적으로 막을 수 있다. 여러 번 되풀이한다.
    $ok = 0
    for ($i = 0; $i -lt 10; $i++) { ClickOther; $b = (OnTop) -eq $script:o; Hotkey; if ($b -and (Visible) -and (OnTop) -eq $script:h -and (Fg) -eq $script:h) { $ok++ } elseif (-not (Visible)) { Hotkey } }
    Record 'R4b' '클릭 → hotkey 를 열 번' '10/10 앞으로' "$ok/10" ($ok -eq 10)

    Place-Other $false
    ClickOther
    Hotkey; $v1 = Visible; $f1 = Name (Fg); Hotkey; $v2 = Visible
    Record 'R5' '안 겹친 창을 클릭하고 hotkey 두 번' '포커스 → 숨음' "첫 번째 $(if ($v1) { '보임' } else { '숨음' }) · 포커스 $f1 / 두 번째 $(if ($v2) { '보임' } else { '숨음' })" ($v1 -and $f1 -eq 'TildaZ' -and -not $v2)
    if (-not (Visible)) { Hotkey }

    # 다이얼로그 — #801 의 규칙이 먼저다. 고치기 전 판과 같아야 한다.
    Place-Other $true
    # About 은 화면 가운데에 떠서 다른 창을 덮는다. 누를 자리가 남게 왼쪽으로 넓힌다.
    $r = New-Object KT+RECT; [void][KT]::GetWindowRect($script:h, [ref]$r)
    [RC]::Place($script:o, 60, 500, $r.L + 340, 700)
    $script:target = $script:h; Guard
    Tap @($VK.Ctrl, $VK.Shift, 0x49); Start-Sleep -Seconds 1
    $d = @([KT]::Tops([uint32]$script:wpid, 'TildaZScrollableDialogWindow'))
    if ($d.Count -ne 1) { Record 'R6' 'About 열기' '다이얼로그 하나' "$($d.Count)" $false } else {
        Hotkey
        Record 'R6' 'About 을 연 채 hotkey' '둘 다 보임 · 다이얼로그 포커스' "TildaZ $(if (Visible) { '보임' } else { '숨음' }) · 다이얼로그 $(Alive $d[0]) · 포커스 $(Name (Fg))" ((Visible) -and (Alive $d[0]) -and (Fg) -eq $d[0])
        ClickOther
        Hotkey
        Record 'R6b' 'About 을 연 채 다른 창 클릭 → hotkey' '다이얼로그가 앞 · TildaZ 도 앞' "포커스 $(Name (Fg)) · TildaZ $(if (Visible) { '보임' } else { '숨음' }) · 겹친 자리 $(Name (OnTop))" ((Visible) -and (Alive $d[0]) -and (Fg) -eq $d[0] -and ((OnTop) -eq $script:h -or (OnTop) -eq $d[0]))
        [void](Shot $script:h 'dialog')
        $script:target = $d[0]; Guard; Tap @($VK.Enter); Start-Sleep -Milliseconds 500
        Record 'R6c' '다이얼로그를 닫는다' 'TildaZ 포커스' "다이얼로그 $(Alive $d[0]) · 포커스 $(Name (Fg))" (-not (Alive $d[0]) -and (Fg) -eq $script:h)
    }

    # 뒤에 있는 채 셸이 끝난다 (on_last_tab_close = "hide"). 셸에 `w8` 을 쳐 두고 다른 창으로 간다.
    [IO.File]::WriteAllText((Join-Path $script:Cwd 'w8.cmd'), "@ping -n 6 127.0.0.1 >nul`r`n@exit`r`n", (New-Object Text.ASCIIEncoding))
    $script:target = $script:h; Guard
    foreach ($k in @(0x57, 0x38)) { Tap @($k) }; Tap @($VK.Enter)
    $old = Shell-Pid; $n0 = Cnt 'opened a new shell, window hidden'; $r0 = Cnt '\[toggle\] raise'
    ClickOther
    $behind = (OnTop) -eq $script:o
    $logged = Wait-Until { (Cnt 'opened a new shell, window hidden') -gt $n0 } 12000
    Start-Sleep -Milliseconds 800
    if (-not $logged) { [void](Shot $script:h 'r7' $false) }
    Record 'R7' '뒤에 있는 채 셸이 끝남' '숨음 · 다른 창 포커스 · 새 셸 · raise 없음' "뒤 $behind · 로그 $logged · TildaZ $(if (Visible) { '보임' } else { '숨음' }) · 포커스 $(Name (Fg)) · 셸 $old → $(Shell-Pid) · raise $((Cnt '\[toggle\] raise') - $r0)" ($behind -and $logged -and -not (Visible) -and (Fg) -eq $script:o -and (Shell-Pid) -ne $old -and (Shell-Pid) -ne 0 -and (Cnt '\[toggle\] raise') -eq $r0)
    if (Visible) { return }
    Hotkey
    Record 'R7b' '그 뒤 hotkey' '보임 · 포커스' "$(if (Visible) { '보임' } else { '숨음' }) · 포커스 $(Name (Fg))" ((Visible) -and (Fg) -eq $script:h)
}

function Run-OnTop {
    $lines = @(Logs | Where-Object { $_ -match 'config loaded' }); $last = $lines[$lines.Count - 1]
    Record 'T0' 'config 를 읽었다' 'always_on_top=true' "$([regex]::Match($last, 'always_on_top=\w+').Value)" ($last -match 'always_on_top=true')
    Place-Other $true
    ClickOther
    Record 'T1' '다른 창을 클릭' 'TildaZ 가 위 · 포커스는 다른 창' "겹친 자리 $(Name (OnTop)) · 포커스 $(Name (Fg))" ((OnTop) -eq $script:h -and (Fg) -eq $script:o)
    $r0 = Cnt '\[toggle\] raise'
    Hotkey
    Record 'T2' '그 상태에서 hotkey' '숨음 · raise 없음' "$(if (Visible) { '보임' } else { '숨음' }) · raise $((Cnt '\[toggle\] raise') - $r0)" (-not (Visible) -and (Cnt '\[toggle\] raise') -eq $r0)
    if (Visible) { return }
    Hotkey
    Record 'T3' '다시 hotkey' '보임 · 위 · 포커스' "$(if (Visible) { '보임' } else { '숨음' }) · 겹친 자리 $(Name (OnTop)) · 포커스 $(Name (Fg))" ((Visible) -and (OnTop) -eq $script:h -and (Fg) -eq $script:h)
    $typed = Type-Md 't3ok'
    Record 'T3b' '바로 글자를 친다' '셸이 받음' "$typed" $typed
    ClickOther
    Record 'T4' '다시 뜬 뒤 다른 창 클릭' 'TildaZ 가 위' "겹친 자리 $(Name (OnTop))" ((OnTop) -eq $script:h)

    # Open Config 는 편집기가 보이게 위 고정을 한 번 푼다 (`yieldTopmostUntilNextShow`). 편집기를 띄우는 대신
    # 같은 호출 (HWND_NOTOPMOST) 을 밖에서 한다. 터미널을 다시 클릭하면 고정이 돌아와야 한다.
    $script:target = $script:h; Guard
    [KT]::Topmost($script:h, $false)
    ClickOther; $yield = (OnTop) -eq $script:o
    $r = New-Object KT+RECT; [void][KT]::GetWindowRect($script:h, [ref]$r)
    ClickAt ([int](($r.L + $r.R) / 2 + 300)) 900
    $back = [RC]::IsTopmost($script:h)
    ClickOther
    Record 'T5' '한 번 비켜 준 뒤 터미널 클릭 → 다른 창 클릭' '비켜 줌 → 고정이 돌아옴 → TildaZ 가 위' "비켜 줌 $yield · 고정 $back · 겹친 자리 $(Name (OnTop))" ($yield -and $back -and (OnTop) -eq $script:h)
}

# ---------- 실행 ----------

if (@([KT]::Tops(0, $MainClass)).Count -gt 0 -or @(Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin }).Count -gt 0) { throw 'dev 판 TildaZ 가 떠 있다 — 내리고 다시 돌린다' }
$launcher = [KT]::GetForegroundWindow()
$runBefore = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
$appDataBefore = $env:APPDATA; $verboseBefore = $env:TILDAZ_VERBOSE
$script:Out = $Root
Remove-Item $script:Out -Recurse -Force -ErrorAction SilentlyContinue
$script:Cwd = Join-Path $script:Out 'cwd'
New-Item -ItemType Directory -Force $script:Cwd | Out-Null
$env:APPDATA = Join-Path $script:Out 'appdata'; New-Item -ItemType Directory -Force $env:APPDATA | Out-Null
$env:TILDAZ_VERBOSE = '1'
# 현재 폴더의 명령을 안 찾는 환경 (`NoDefaultCurrentDirectoryInExePath`) 에서도 `w8` 이 돌게 한다.
$pathBefore = $env:PATH; $env:PATH = "$script:Cwd;$env:PATH"
$script:AppDir = Join-Path $env:APPDATA 'tildaz-dev'
$script:shotN = 0; $script:op = $null
"===== raise  (bin $Bin)"
try {
    Start-Worker; Stop-Ours      # config 를 만든다
    $cfg = [IO.File]::ReadAllText((Join-Path $script:AppDir 'config_0.toml'))
    if ($cfg -notmatch '(?m)^hotkey\s*=\s*"[fF](\d+)"') { throw 'config 의 hotkey 가 F 키가 아니다' }
    $script:hk = 0x6F + [int]$matches[1]
    Set-Key 'on_last_tab_close' '"hide"'
    Set-Key 'shell' ('"cmd.exe /k cd /d ' + $script:Cwd.Replace('\', '\\') + '"')
    Start-Other
    Start-Worker; Run-Default; Stop-Ours
    if (-not $SkipOnTop) { Set-Key 'always_on_top' 'true'; Start-Worker; Run-OnTop; Stop-Ours }
} catch {
    Record 'ERR' '회차 중단' '끝까지' ($_.Exception.Message) $false
} finally {
    ReleaseAll; Stop-Ours
    if ($script:op) { Stop-Process -Id $script:op.Id -Force -ErrorAction SilentlyContinue }
    $env:APPDATA = $appDataBefore; $env:TILDAZ_VERBOSE = $verboseBefore; $env:PATH = $pathBefore
    $runAfter = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
    if ($null -eq $runBefore -and $null -ne $runAfter) { Remove-ItemProperty $RunKey -Name 'tildaz-dev' -ErrorAction SilentlyContinue }
    elseif ($null -ne $runBefore -and $runBefore -ne $runAfter) { Set-ItemProperty $RunKey -Name 'tildaz-dev' -Value $runBefore }
    [void][KT]::SetForegroundWindow($launcher)      # 측정을 시킨 창을 다시 앞으로
}
$fails = @($script:results | Where-Object { $_.tag -eq 'FAIL' }).Count
"결과: 통과 $(@($script:results | Where-Object { $_.tag -eq 'PASS' }).Count) · 실패 $fails   (로그 · 사진 $script:Out)"
if ($fails -gt 0) { exit 1 }
exit 0
