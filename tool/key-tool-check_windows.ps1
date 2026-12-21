# Key Identifier Tool (#869) 과 캡처 창의 입력기 (#870) 를 Windows 에서 합성 키로 판정한다.
#
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1                 # 여섯 모드 전부 (창 여덟 번 남짓 · 6 분)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode key       # `tildaz --key` (B)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode menu      # 메뉴 경로 (A)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode newinst   # 새 인스턴스 창 (C)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode ime       # 한글 모드 (D)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode leak      # 메뉴의 Enter 가 셸에 새지 않는가 (#871)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode keys      # 새 키 이름을 `[keys]` 에 적으면 도는가 (#873)
# powershell.exe -NoProfile -File tool\key-tool-check_windows.ps1 -Mode newinst -Bin <main 판>\tildaz.exe   # 대조군
#
# ## 판정
#
# 캡처 창 (`TildaZPromptWindow`) 은 표준 컨트롤로 되어 있어서 밖에서 읽는다 — 칸 (id 100 의 STATIC) ·
# 상태 줄 (그 다음 STATIC) · 버튼 둘 (IDOK · IDCANCEL) 의 글자와 활성 여부. 상태 줄의 색은 그 자리의
# 화면 픽셀에서 빨강을 센다. 복사는 클립보드와 앱 로그의 `[key-tool] copied key name:` 줄로 본다.
#
# ## 격리
#
# `APPDATA` 를 임시 폴더로 돌려서 띄운다. config · 로그가 거기 생기고 사용자 것은 건드리지 않는다.
# 창 이름 · 전역 hotkey (dev 0 = F10) · 자동 시작 레지스트리 값은 격리되지 않는다. 그래서 TildaZ 가
# 하나라도 떠 있으면 시작하지 않고, 자동 시작 값은 끝에 되돌린다. 클립보드는 글자만 되돌린다 —
# 글자 말고 다른 형식이 있으면 시작하지 않는다.
#
# ## 함정 (AGENTS.md 의 Windows 합성 입력 절)
#
# - 이 파일은 UTF-8 BOM 으로 저장한다. `INPUT` 은 C# 안에서 만든다. chord 는 직접 대입한다.
# - `Start-Process -WindowStyle Hidden` 으로 띄우지 않는다 (다이얼로그까지 숨는다).
# - 한/영 · 한자 키는 scan code 를 직접 준다 (`MapVirtualKeyW` 가 0 을 준다).

param(
    [ValidateSet('all', 'key', 'menu', 'newinst', 'ime', 'leak', 'keys')][string]$Mode = 'all',
    [string]$Bin = '',
    # newinst 모드를 한글 모드에서 돌린다 — #870 수정 전 판 (main) 과 견줄 때 쓴다.
    [switch]$Hangul,
    # 함수만 들여오고 끝난다 — `last-tab-check_windows.ps1` 이 dot-source 로 빌려 쓴다 (macOS · Linux 의 `TZKT_LIB=1`).
    [switch]$Lib
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
if (-not $Bin) { $Bin = Join-Path $PSScriptRoot '..\zig-out\bin\tildaz.exe' }
if (-not (Test-Path $Bin)) { throw "바이너리 없음: $Bin" }
$Bin = (Resolve-Path $Bin).Path
if (-not (Test-Path (Join-Path (Split-Path $Bin) '_internal'))) { throw "_internal 폴더가 바이너리 옆에 없다: $Bin" }
if ([IntPtr]::Size -ne 8) { throw '32 비트 PowerShell 이다' }

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class KT {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int x, y; }
  [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Explicit, Size = 40)] public struct INPUT { [FieldOffset(0)] public uint type; [FieldOffset(8)] public KEYBDINPUT ki; [FieldOffset(8)] public MOUSEINPUT mi; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
  [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint n, INPUT[] p, int cb);
  [DllImport("user32.dll")] public static extern uint MapVirtualKeyW(uint c, uint t);
  [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
  [DllImport("user32.dll")] public static extern IntPtr GetKeyboardLayout(uint thread);
  [DllImport("imm32.dll")] public static extern IntPtr ImmGetDefaultIMEWnd(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeoutW(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, System.Text.StringBuilder s, int n);

  public static void MakeDpiAware() { try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch {} }
  public static string Title(IntPtr h) { var s = new System.Text.StringBuilder(600); GetWindowTextW(h, s, 600); return s.ToString(); }
  public static string ClassOf(IntPtr h) { var s = new System.Text.StringBuilder(128); GetClassNameW(h, s, 128); return s.ToString(); }
  public static uint PidOf(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return p; }
  public static uint TidOf(IntPtr h) { uint p; return GetWindowThreadProcessId(h, out p); }
  public static string Rect(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.L + "," + r.T + "," + r.R + "," + r.B; }
  public static string Size(IntPtr h) { RECT r; GetWindowRect(h, out r); return (r.R - r.L) + "x" + (r.B - r.T); }
  // 부모 창 왼쪽 위에서 잰 자리와 크기 — 두 판의 배치를 견줄 때 쓴다.
  public static string RelRect(IntPtr parent, IntPtr child) {
    RECT p, c; GetWindowRect(parent, out p); GetWindowRect(child, out c);
    return (c.L - p.L) + "," + (c.T - p.T) + " " + (c.R - c.L) + "x" + (c.B - c.T);
  }

  // 보이는 · 크기 있는 최상위 창. pid 가 0 이면 모든 프로세스, cls 가 비면 모든 클래스.
  public static IntPtr[] Tops(uint pid, string cls) {
    var list = new System.Collections.Generic.List<IntPtr>();
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      if (pid != 0 && PidOf(h) != pid) return true;
      if (cls != "" && ClassOf(h) != cls) return true;
      RECT r; if (!GetWindowRect(h, out r)) return true;
      if (r.R - r.L < 64 || r.B - r.T < 64) return true;
      list.Add(h); return true;
    }, IntPtr.Zero);
    return list.ToArray();
  }
  // 캡처 창의 컨트롤. 상태 줄은 id 가 없어서 칸 (id 100) 바로 다음 창으로 찾는다 — 만든 차례다.
  public static IntPtr Field(IntPtr d) { return GetDlgItem(d, 100); }
  public static IntPtr Status(IntPtr d) { return GetWindow(GetDlgItem(d, 100), 2); }
  public static IntPtr Ok(IntPtr d) { return GetDlgItem(d, 1); }
  public static IntPtr Cancel(IntPtr d) { return GetDlgItem(d, 2); }

  public static Bitmap CaptureWindow(IntPtr h) {
    RECT r; GetWindowRect(h, out r);
    var bmp = new Bitmap(r.R - r.L, r.B - r.T, PixelFormat.Format32bppArgb);
    using (var g = Graphics.FromImage(bmp)) { IntPtr hdc = g.GetHdc(); PrintWindow(h, hdc, 2); g.ReleaseHdc(hdc); }
    return bmp;
  }
  public static Bitmap CaptureScreen(IntPtr h) {
    RECT r; GetWindowRect(h, out r);
    var bmp = new Bitmap(r.R - r.L, r.B - r.T, PixelFormat.Format32bppArgb);
    using (var g = Graphics.FromImage(bmp)) g.CopyFromScreen(r.L, r.T, 0, 0, bmp.Size);
    return bmp;
  }
  // 그 창 자리의 화면에서 빨간 글자 픽셀 수. 상태 문구의 빨강은 (196,43,28) 이다.
  public static int RedPixels(IntPtr h) {
    using (var b = CaptureScreen(h)) {
      int n = 0;
      for (int y = 0; y < b.Height; y++) for (int x = 0; x < b.Width; x++) {
        var c = b.GetPixel(x, y);
        if (Math.Abs(c.R - 196) < 24 && Math.Abs(c.G - 43) < 24 && Math.Abs(c.B - 28) < 24) n++;
      }
      return n;
    }
  }
  public static long Diff(Bitmap A, Bitmap B) {
    if (A.Width != B.Width || A.Height != B.Height) return -1;
    long n = 0;
    for (int y = 0; y < A.Height; y++) for (int x = 0; x < A.Width; x++) if (A.GetPixel(x, y).ToArgb() != B.GetPixel(x, y).ToArgb()) n++;
    return n;
  }

  static INPUT Key(ushort vk, ushort scan, uint flags) {
    var i = new INPUT(); i.type = 1; i.ki.wVk = vk;
    i.ki.wScan = scan != 0 ? scan : (ushort)MapVirtualKeyW(vk, 0);
    // 방향 · Home · End · PgUp · PgDn · Delete 는 확장 키다.
    // 브라우저 · 볼륨 · 미디어 키 (0xA6 ~ 0xB7) 도 확장 키다 — 빼면 F13 ~ F24 자리로 읽힌다.
    if ((vk >= 0x21 && vk <= 0x28) || vk == 0x2E || (vk >= 0xA6 && vk <= 0xB7)) flags |= 1;
    i.ki.dwFlags = flags; return i;
  }
  static INPUT Mouse(int nx, int ny, uint flags) { var i = new INPUT(); i.type = 0; i.mi.dx = nx; i.mi.dy = ny; i.mi.dwFlags = flags; return i; }
  static void Norm(int x, int y, out int nx, out int ny) {
    int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
    nx = (int)(((long)(x - vx) * 65535) / (vw > 1 ? vw - 1 : 1)); ny = (int)(((long)(y - vy) * 65535) / (vh > 1 ? vh - 1 : 1));
  }
  const uint MOVE_ABS = 0x0001 | 0x8000 | 0x4000;
  public static void MoveTo(int x, int y) {
    int nx, ny;
    Norm(x + 1, y, out nx, out ny); SendInput(1, new INPUT[] { Mouse(nx, ny, MOVE_ABS) }, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(50);
    Norm(x, y, out nx, out ny); SendInput(1, new INPUT[] { Mouse(nx, ny, MOVE_ABS) }, Marshal.SizeOf(typeof(INPUT)));
  }
  public static void Click() {
    SendInput(1, new INPUT[] { Mouse(0, 0, 0x0002) }, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(80);
    SendInput(1, new INPUT[] { Mouse(0, 0, 0x0004) }, Marshal.SizeOf(typeof(INPUT)));
  }
  // scan 값으로 보낸다 (KEYEVENTF_SCANCODE) — 실제 키보드와 같은 길이라 Windows 가 VK 와 확장 비트를 정한다.
  public static uint ScanOne(ushort scan, bool ext, bool down) { return SendInput(1, new INPUT[] { Key(0, scan, 8u | (ext ? 1u : 0u) | (down ? 0u : 2u)) }, Marshal.SizeOf(typeof(INPUT))); }
  public static uint KeyOne(ushort vk, ushort scan, bool down) { return SendInput(1, new INPUT[] { Key(vk, scan, down ? 0u : 2u) }, Marshal.SizeOf(typeof(INPUT))); }
  public static void Topmost(IntPtr h, bool on) { SetWindowPos(h, new IntPtr(on ? -1 : -2), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }
  public static POINT ToScreen(IntPtr h, int x, int y) { var p = new POINT(); p.x = x; p.y = y; ClientToScreen(h, ref p); return p; }
  public static POINT Center(IntPtr h) { RECT r; GetWindowRect(h, out r); var p = new POINT(); p.x = (r.L + r.R) / 2; p.y = (r.T + r.B) / 2; return p; }
  public static int ImeMode(IntPtr h) {
    IntPtr ime = ImmGetDefaultIMEWnd(h); if (ime == IntPtr.Zero) return -1;
    IntPtr res; if (SendMessageTimeoutW(ime, 0x0283, new IntPtr(1), IntPtr.Zero, 2, 1000, out res) == IntPtr.Zero) return -1;
    return (int)res.ToInt64();
  }
}
'@
[KT]::MakeDpiAware()

$VK = @{
    T = 0x54; G = 0x47; K = 0x4B; A = 0x41
    Shift = 0x10; Ctrl = 0x11; Alt = 0x12; Enter = 0x0D; Esc = 0x1B; Back = 0x08
    F1 = 0x70; F2 = 0x71; F3 = 0x72; F4 = 0x73; F10 = 0x79; F13 = 0x7C
    Home = 0x24; End = 0x23; Delete = 0x2E; Up = 0x26; Down = 0x28
    Semicolon = 0xBA; Apostrophe = 0xDE; Comma = 0xBC; Period = 0xBE; Backslash = 0xDC
    Plus = 0xBB; Slash = 0xBF; RBracket = 0xDD
    Hangul = 0x15; Hanja = 0x19; BrowserRefresh = 0xA8
}
foreach ($k in @($VK.Keys)) { if ($null -eq $VK[$k]) { throw "VK 표에 빈 값: $k" } }
# 한/영 · 한자 키의 scan code (한국어 101 키 자판 종류 3). `MapVirtualKeyW` 는 이 둘에 0 을 준다.
$Scan = @{ 0x15 = 0x72; 0x19 = 0x71 }

$MainClass = 'TildaZ-devWindow'
$PromptClass = 'TildaZPromptWindow'
$Root = Join-Path $env:TEMP 'tildaz-key-tool-check'
$MsgModifiers = 'Now press another key. If nothing appears, your desktop or input method is using that combination.'
$MsgUnsupported = 'This key cannot be used as a shortcut.'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

# ---------- 공통 ----------

$script:results = @()
function Record([string]$id, [string]$what, [string]$expect, [string]$got, $ok) {
    $tag = if ($ok -is [string]) { $ok } elseif ($ok) { 'PASS' } else { 'FAIL' }
    $script:results += [pscustomobject]@{ mode = $script:mode; id = $id; what = $what; expect = $expect; got = $got; tag = $tag }
    Write-Host ("{0,-5} {1,-46} {2}  기대 [{3}] 받음 [{4}]" -f $id, $what, $tag, $expect, $got)
}

function Our-Procs { return @(Get-CimInstance Win32_Process -Filter "Name like 'tildaz%'") }
function Stop-Ours {
    Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 5000 -and @(Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin }).Count -gt 0) { Start-Sleep -Milliseconds 200 }
}

function Logs { return @(Get-ChildItem $script:AppDir -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Encoding UTF8 }) }
function Short([string]$line) { return ($line -replace '^\[[^\]]+\]\s*', '') }

function Shot([IntPtr]$w, [string]$tag, [bool]$screen = $true) {
    $script:shotN++
    $f = Join-Path $script:Out ("{0:d2}_{1}.png" -f $script:shotN, $tag)
    $bmp = if ($screen) { [KT]::CaptureScreen($w) } else { [KT]::CaptureWindow($w) }
    $bmp.Save($f, [Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    return $f
}

# 키를 보낼 창 — foreground 가 이 창일 때만 보낸다. 아니면 되찾고, 못 찾으면 회차를 멈춘다.
$script:target = [IntPtr]::Zero
function Guard {
    if ([KT]::GetForegroundWindow() -eq $script:target) { return }
    for ($k = 0; $k -lt 3 -and [KT]::GetForegroundWindow() -ne $script:target; $k++) { [void][KT]::SetForegroundWindow($script:target); Start-Sleep -Milliseconds 300 }
    if ([KT]::GetForegroundWindow() -eq $script:target) { return }
    # 창 위쪽 (제목 줄 높이) 을 누른다 — 버튼이 없는 자리다.
    $r = New-Object KT+RECT; [void][KT]::GetClientRect($script:target, [ref]$r)
    $p = [KT]::ToScreen($script:target, [int]($r.R / 2), 12)
    [KT]::MoveTo($p.x, $p.y); Start-Sleep -Milliseconds 150; [KT]::Click(); Start-Sleep -Milliseconds 400
    if ([KT]::GetForegroundWindow() -ne $script:target) { throw "포커스를 잃었고 되찾지 못했다 (foreground=$([KT]::Title([KT]::GetForegroundWindow())))" }
}
function Down([int]$vk) { Guard; $s = if ($Scan.ContainsKey($vk)) { $Scan[$vk] } else { 0 }; [void][KT]::KeyOne([uint16]$vk, [uint16]$s, $true); Start-Sleep -Milliseconds 180 }
function Up([int]$vk) { $s = if ($Scan.ContainsKey($vk)) { $Scan[$vk] } else { 0 }; [void][KT]::KeyOne([uint16]$vk, [uint16]$s, $false); Start-Sleep -Milliseconds 180 }
# 차례로 누르고 거꾸로 뗀다.
function Tap([int[]]$keys) { foreach ($k in $keys) { Down $k }; for ($i = $keys.Count - 1; $i -ge 0; $i--) { Up $keys[$i] }; Start-Sleep -Milliseconds 200 }
function ScanTap([int]$scan, [bool]$ext) { Guard; [void][KT]::ScanOne([uint16]$scan, $ext, $true); Start-Sleep -Milliseconds 150; [void][KT]::ScanOne([uint16]$scan, $ext, $false); Start-Sleep -Milliseconds 200 }
function ReleaseAll { foreach ($k in @($VK.Shift, $VK.Ctrl, $VK.Alt)) { [void][KT]::KeyOne([uint16]$k, 0, $false) } }

function Dlg([IntPtr]$d) {
    $ok = [KT]::Ok($d)
    return @{
        field = [KT]::Title([KT]::Field($d)); status = [KT]::Title([KT]::Status($d))
        ok = [KT]::Title($ok); cancel = [KT]::Title([KT]::Cancel($d)); okOn = [KT]::IsWindowEnabled($ok)
        red = [KT]::RedPixels([KT]::Status($d))
    }
}
function Say($s) { return "칸 '$($s.field)' · 상태 '$($s.status)' · $($s.ok) $(if ($s.okOn) { '활성' } else { '비활성' }) · 빨강 $($s.red)px" }
function Alive([IntPtr]$d) { return ([KT]::IsWindow($d) -and [KT]::IsWindowVisible($d)) }

function Wait-Prompt([uint32]$procId, [int]$ms = 8000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $d = @([KT]::Tops($procId, $PromptClass))
        if ($d.Count -gt 0) { Start-Sleep -Milliseconds 500; return $d[0] }
        Start-Sleep -Milliseconds 150
    }
    return [IntPtr]::Zero
}

function Clip { try { return [string](Get-Clipboard -Raw) } catch { return '' } }

# launcher 로 worker 0 을 띄우고 본 창을 찾는다.
function Start-Worker {
    Start-Process -FilePath $Bin | Out-Null
    $script:h = [IntPtr]::Zero
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($script:h -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 20000) {
        Start-Sleep -Milliseconds 200
        $w = @([KT]::Tops(0, $MainClass)); if ($w.Count -gt 0) { $script:h = $w[0] }
    }
    Start-Sleep -Seconds 4
    $fatal = @(Logs | Where-Object { $_ -match '\[fatal\]' })
    if ($fatal.Count -gt 0) { throw ("앱이 fatal 로 끝났다: " + (Short $fatal[0])) }
    if ($script:h -eq [IntPtr]::Zero) { throw "본 창을 못 찾음 (class $MainClass)" }
    $script:wpid = [KT]::PidOf($script:h)
    $script:S = 1.0
    $dpi = @(Logs | Where-Object { $_ -match 'window initialized: dpi=(\d+)' } | Select-Object -First 1)
    if ($dpi.Count -gt 0 -and $dpi[0] -match 'dpi=(\d+)') { $script:S = [int]$matches[1] / 96.0 }
    "본 창: '$([KT]::Title($script:h))' pid=$script:wpid rect=$([KT]::Rect($script:h)) scale=$script:S"
    [KT]::Topmost($script:h, $true)
    $script:target = $script:h; Guard
}
function ClickMain([int]$x, [int]$y) { $script:target = $script:h; Guard; $p = [KT]::ToScreen($script:h, $x, $y); [KT]::MoveTo($p.x, $p.y); Start-Sleep -Milliseconds 300; [KT]::Click(); Start-Sleep -Milliseconds 700 }
function MorePt { $r = New-Object KT+RECT; [void][KT]::GetClientRect($script:h, [ref]$r); return @([int]($r.R - 13 * $script:S), [int](13 * $script:S)) }

# ---------- 도구 창의 공통 칸 (A3 ~ A16) ----------

function Run-ToolCases([IntPtr]$d) {
    $script:target = $d
    $s = Dlg $d
    Record 'A2' '제목 · 버튼' "'Key Identifier Tool' · Close · Copy 비활성" "'$([KT]::Title($d))' · $($s.cancel) · $($s.ok) $(if ($s.okOn) { '활성' } else { '비활성' })" (([KT]::Title($d) -eq 'Key Identifier Tool') -and $s.cancel -eq 'Close' -and $s.ok -eq 'Copy' -and -not $s.okOn)
    "  창 크기 $([KT]::Size($d)) · 칸 $([KT]::RelRect($d, [KT]::Field($d))) · 상태 $([KT]::RelRect($d, [KT]::Status($d)))"

    Down $VK.Ctrl; $s = Dlg $d
    Record 'A3' 'Ctrl 만 누른다' "칸 ctrl · 안내 (본문 색) · Copy 비활성" (Say $s) ($s.field -eq 'ctrl' -and $s.status -eq $MsgModifiers -and $s.red -eq 0 -and -not $s.okOn)
    "  안내가 뜬 뒤 창 크기 $([KT]::Size($d)) · 상태 $([KT]::RelRect($d, [KT]::Status($d)))  $(Shot $d 'modifiers')"
    Down $VK.Shift; $s = Dlg $d
    Record 'A4' 'Ctrl 을 누른 채 Shift' '칸 ctrl+shift' (Say $s) ($s.field -eq 'ctrl+shift')
    Down $VK.T; Up $VK.T; $s = Dlg $d
    # #919 — 기본 단축키라 쓰임 줄이 붙는다. 도구는 config 파일이 있는 인스턴스만 본다.
    $usedA5 = if (Test-Path (Join-Path $script:AppDir 'config_0.toml')) { 'TildaZ 0: new_tab' } else { '' }
    Record 'A5' '그 상태에서 T' "칸 ctrl+shift+t · 상태 '$usedA5' (본문 색) · Copy 활성" (Say $s) ($s.field -eq 'ctrl+shift+t' -and $s.status -eq $usedA5 -and $s.red -eq 0 -and $s.okOn)
    Up $VK.Shift; Up $VK.Ctrl; $s = Dlg $d
    Record 'A6' '수식키를 뗀다' '칸 ctrl+shift+t 그대로' (Say $s) ($s.field -eq 'ctrl+shift+t' -and $s.okOn)

    Down $VK.Ctrl; $a = Dlg $d; Up $VK.Ctrl; $b = Dlg $d
    Record 'A7' 'Ctrl 을 눌렀다 뗀다' "칸 ctrl → 비움 · 상태 비움" "'$($a.field)' → '$($b.field)' · 상태 '$($b.status)'" ($a.field -eq 'ctrl' -and $b.field -eq '' -and $b.status -eq '')
    Down $VK.Ctrl; Down $VK.Shift; $a = Dlg $d; Up $VK.Shift; $b = Dlg $d; Up $VK.Ctrl; $c = Dlg $d
    Record 'A8' 'Ctrl+Shift 에서 Shift 만 뗀다' "ctrl+shift → ctrl → 비움" "'$($a.field)' → '$($b.field)' → '$($c.field)'" ($a.field -eq 'ctrl+shift' -and $b.field -eq 'ctrl' -and $c.field -eq '')

    Tap @($VK.T); $s = Dlg $d
    Record 'A9' 't (수식키 없이)' '칸 t · Copy 활성' (Say $s) ($s.field -eq 't' -and $s.okOn)
    Tap @($VK.Ctrl, $VK.Slash); $a = Dlg $d; Tap @($VK.Ctrl, $VK.Shift, $VK.Plus); $b = Dlg $d
    Record 'A10' 'Ctrl+/ · Ctrl+Shift+=' 'ctrl+/ · ctrl+shift+=' "$($a.field) · $($b.field)" ($a.field -eq 'ctrl+/' -and $b.field -eq 'ctrl+shift+=')
    Tap @($VK.Ctrl, $VK.Home); $s = Dlg $d
    Record 'A11' 'Ctrl+Home' 'ctrl+home' $s.field ($s.field -eq 'ctrl+home' -and $s.okOn)
    Tap @($VK.F13); $s = Dlg $d
    Record 'A12' 'F13' 'f13' $s.field ($s.field -eq 'f13' -and $s.okOn)

    # #873 — 새 낱말 (`end` · `delete`) 과 기호 다섯. `\` 는 낱말 `backslash` 로 보인다.
    Tap @($VK.Ctrl, $VK.End); $a = Dlg $d; Tap @($VK.Ctrl, $VK.Delete); $b = Dlg $d
    Record 'A20' 'Ctrl+End · Ctrl+Delete' 'ctrl+end · ctrl+delete' "$($a.field) · $($b.field)" ($a.field -eq 'ctrl+end' -and $b.field -eq 'ctrl+delete' -and $b.okOn)
    $got = @(); foreach ($k in @($VK.Semicolon, $VK.Apostrophe, $VK.Comma, $VK.Period, $VK.Backslash)) { Tap @($VK.Ctrl, $k); $got += (Dlg $d).field }
    Record 'A21' "Ctrl + ; ' , . \" "ctrl+; ctrl+' ctrl+, ctrl+. ctrl+backslash" ($got -join ' ') (($got -join ' ') -eq "ctrl+; ctrl+' ctrl+, ctrl+. ctrl+backslash")
    Tap @($VK.Semicolon); $s = Dlg $d
    Record 'A21b' '; (수식키 없이)' '칸 ; · Copy 활성' (Say $s) ($s.field -eq ';' -and $s.okOn)
    # 수식키와 함께 누른 Enter · Backspace · Esc 는 창 조작이 아니라 이름으로 잡힌다 (2026-12-06).
    # `Ctrl+Esc` 는 Windows 가 시작 메뉴로 가져가서 `Shift+Esc` 로 본다.
    Tap @($VK.Alt, $VK.Enter); $a = Dlg $d; Tap @($VK.Shift, $VK.Back); $b = Dlg $d; Tap @($VK.Shift, $VK.Esc); $c = if (Alive $d) { Dlg $d } else { @{ field = '(창 닫힘)' } }
    Record 'A22' 'Alt+Enter · Shift+Backspace · Shift+Esc' 'alt+enter · shift+backspace · shift+escape · 창이 남음' "$($a.field) · $($b.field) · $($c.field) · 창 $(if (Alive $d) { '남음' } else { '닫힘' })" ($a.field -eq 'alt+enter' -and $b.field -eq 'shift+backspace' -and $c.field -eq 'shift+escape' -and (Alive $d))
    if (-not (Alive $d)) { return }
    # #873 — lock · 시스템 키의 낱말. VK 만 보내면 Windows 가 scan 값을 안 채워 자리를 못 찾으니 scan 값으로
    # 보낸다. lock 키는 두 번 눌러 상태를 되돌린다. PrintScreen 은 Windows 가 화면을 찍어서 넣지 않았다.
    Down $VK.Ctrl; ScanTap 0x5D $true; $a = Dlg $d; Up $VK.Ctrl
    ScanTap 0x46 $false; $b = Dlg $d; ScanTap 0x46 $false
    Down $VK.Ctrl; ScanTap 0x3A $false; $c = Dlg $d; ScanTap 0x3A $false; Up $VK.Ctrl
    Record 'A23' 'Ctrl+메뉴 키 · ScrollLock · Ctrl+CapsLock (scan 값)' 'ctrl+menu · scrolllock · ctrl+capslock · Copy 활성' "$($a.field) · $($b.field) · $($c.field)" ($a.field -eq 'ctrl+menu' -and $b.field -eq 'scrolllock' -and $c.field -eq 'ctrl+capslock' -and $c.okOn)
    # #869 — Pause 와 NumLock 은 scan 값 0x45 를 같이 쓰고 확장 비트로만 갈린다. 실제 키보드는 Pause = 0x45 ·
    # NumLock = 0xE045 를 보낸다 (2026-12-06 — 표가 반대로 적혀 Pause 가 numlock 으로 보였다). Ctrl+Pause 는
    # Windows 가 Break (0xE046) 로 바꿔 보내고 앱이 pause 로 읽는다. 합성 scan 0x45 는 Windows 가 VK_NUMLOCK 으로
    # 풀어 NumLock 상태를 바꾸므로 두 번 보내 되돌린다 (Pause · Shift+Pause 두 번).
    ScanTap 0x45 $false; $a = Dlg $d
    Down $VK.Shift; ScanTap 0x45 $false; $b = Dlg $d; Up $VK.Shift
    ScanTap 0x45 $true; $c = Dlg $d
    Down $VK.Ctrl; ScanTap 0x46 $true; $e = Dlg $d; Up $VK.Ctrl
    Record 'A24' 'Pause · Shift+Pause · NumLock · Ctrl+Pause(Break) (scan 값)' 'pause · shift+pause · numlock · ctrl+pause · Copy 활성' "$($a.field) · $($b.field) · $($c.field) · $($e.field)" ($a.field -eq 'pause' -and $b.field -eq 'shift+pause' -and $c.field -eq 'numlock' -and $e.field -eq 'ctrl+pause' -and $e.okOn)

    # 쓸 수 없는 키 — 칸에 그 키의 이름, 빨간 안내, Copy 비활성. Enter 를 눌러도 그대로다.
    # 이름 표의 키 (한/영 · 한자 · 볼륨 · 미디어 — `config.windowsUnnamedKeyLabel`) 는 이름으로 보인다. 표에 없는
    # 키는 Windows 가 주는 이름, 합성 키처럼 그것도 없으면 키 코드다 (브라우저 새로 고침 `key code 168` —
    # 2026-12-06 에 표를 줄이며 브라우저 계열을 뺐다. 이 칸은 Windows 에서 다시 돌려 확인해야 한다).
    foreach ($u in @(@{ id = 'A13a'; what = '브라우저 새로 고침 키 (이름 표에 없는 키 — 키 코드로 보인다)'; vk = $VK.BrowserRefresh; name = 'key code 168' },
                     @{ id = 'A13b'; what = '한/영 키'; vk = $VK.Hangul; name = 'Hangul' }, @{ id = 'A13c'; what = '한자 키'; vk = $VK.Hanja; name = 'Hanja' })) {
        Tap @($u.vk); $s = Dlg $d
        Tap @($VK.Enter); $e = Dlg $d
        Record $u.id $u.what "칸 $($u.name) · 빨간 '$MsgUnsupported' · Copy 비활성 · Enter 무반응" "$(Say $s) · Enter 뒤 상태 '$($e.status)'" ($s.field -eq $u.name -and $s.status -eq $MsgUnsupported -and $s.red -gt 0 -and -not $s.okOn -and $e.status -eq $MsgUnsupported -and (Alive $d))
    }
    # 수식키와 함께 누른 쓸 수 없는 키 — 수식키가 앞에 붙는다 (`config.unusableKeyText`). 빼면 조합이 안 먹는
    # 것으로 읽힌다 (2026-12-06 실기 — 실제 키보드의 Ctrl + 음소거가 `VolumeMute` 로만 보였다).
    Down $VK.Ctrl; Tap @($VK.BrowserRefresh); $a = Dlg $d; Up $VK.Ctrl; $a2 = Dlg $d
    Down $VK.Ctrl; Down $VK.Shift; Tap @($VK.Hangul); $b = Dlg $d; Up $VK.Shift; Up $VK.Ctrl
    Record 'A13d' 'Ctrl + 브라우저 새로 고침 · Ctrl+Shift + 한/영' "ctrl+key code 168 (뗀 뒤에도) · ctrl+shift+Hangul · 빨간 안내 · Copy 비활성" "'$($a.field)' (뗀 뒤 '$($a2.field)') · '$($b.field)' · 상태 '$($b.status)' · $(if ($b.okOn) { '활성' } else { '비활성' })" ($a.field -eq 'ctrl+key code 168' -and $a2.field -eq 'ctrl+key code 168' -and $b.field -eq 'ctrl+shift+Hangul' -and $b.status -eq $MsgUnsupported -and $b.red -gt 0 -and -not $b.okOn)
    [void](Shot $d 'unsupported')

    Tap @($VK.Ctrl, $VK.Shift, $VK.T); Tap @($VK.Enter); $s = Dlg $d; $c1 = Clip
    Record 'A14' 'Enter (Copy)' "창이 남음 · 'Copied.' (본문 색) · 클립보드 ctrl+shift+t" "창 $(if (Alive $d) { '남음' } else { '닫힘' }) · $(Say $s) · 클립보드 '$c1'" ((Alive $d) -and $s.status -eq 'Copied.' -and $s.red -eq 0 -and $c1 -eq 'ctrl+shift+t')
    if (-not (Alive $d)) { return }
    Tap @($VK.F2)
    $p = [KT]::Center([KT]::Ok($d)); Guard; [KT]::MoveTo($p.x, $p.y); Start-Sleep -Milliseconds 300; [KT]::Click(); Start-Sleep -Milliseconds 500
    $s = Dlg $d; $c2 = Clip
    Record 'A14b' 'Copy 를 마우스로' "창이 남음 · 'Copied.' · 클립보드 f2" "창 $(if (Alive $d) { '남음' } else { '닫힘' }) · $(Say $s) · 클립보드 '$c2'" ((Alive $d) -and $s.status -eq 'Copied.' -and $c2 -eq 'f2')
    if (-not (Alive $d)) { return }
    Tap @($VK.Back); $s = Dlg $d
    Record 'A15' 'Backspace' '칸 · 상태 비움' (Say $s) ($s.field -eq '' -and $s.status -eq '' -and -not $s.okOn)
    Tap @($VK.Enter); $s = Dlg $d
    Record 'A16' '칸이 빈 채로 Enter' '아무 일도 없다' "창 $(if (Alive $d) { '남음' } else { '닫힘' }) · $(Say $s)" ((Alive $d) -and $s.field -eq '' -and $s.status -eq '')
}

# ---------- 모드: key (`tildaz --key`) ----------

function Run-Key {
    # B5 — TildaZ 가 하나도 없는 채로 띄운다. stdout 은 파이프로 받는다 (셸의 `> out.txt` 와 같은 길).
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Bin; $psi.Arguments = '--key'; $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
    $p = [Diagnostics.Process]::Start($psi)
    $d = Wait-Prompt ([uint32]$p.Id)
    if ($d -eq [IntPtr]::Zero) { Record 'B1' '--key 로 창이 뜬다' '도구 창' "창 없음 (exited=$($p.HasExited))" $false; if (-not $p.HasExited) { $p.Kill() }; return }
    [KT]::Topmost($d, $true)
    $tops = @([KT]::Tops([uint32]$p.Id, '')); $main = @([KT]::Tops(0, $MainClass))
    Record 'B1' '--key — 도구 창 하나만 (TildaZ 없이)' '창 1 · 터미널 창 0' "창 $($tops.Count) ($([KT]::ClassOf($d))) · 터미널 창 $($main.Count)" ($tops.Count -eq 1 -and $main.Count -eq 0)
    Run-ToolCases $d
    if (-not (Alive $d)) { return }
    foreach ($k in @($VK.F1, $VK.F3)) { Tap @($k); Tap @($VK.Enter) }
    Tap @($VK.Ctrl, $VK.RBracket); Tap @($VK.Enter)
    Tap @($VK.Esc)
    $exited = $p.WaitForExit(5000)
    $out = if ($exited) { $p.StandardOutput.ReadToEnd() } else { '' }
    $lines = @($out -split "`r?`n" | Where-Object { $_ -ne '' })
    Record 'B2' 'Copy 마다 stdout 에 한 줄' 'ctrl+shift+t f2 f1 f3 ctrl+]' ($lines -join ' ') (($lines -join ' ') -eq 'ctrl+shift+t f2 f1 f3 ctrl+]')
    Record 'B3' 'Esc — 닫히고 종료 코드 0' '끝남 · 0' "끝남 $exited · $(if ($exited) { $p.ExitCode } else { '-' })" ($exited -and $p.ExitCode -eq 0)
    if (-not $exited) { $p.Kill() }
    Start-Sleep -Milliseconds 300
    Record 'B4' '프로세스가 끝난 뒤 클립보드' 'ctrl+]' (Clip) ((Clip) -eq 'ctrl+]')
    $copied = @(Logs | Where-Object { $_ -match '\[key-tool\] copied key name' }).Count
    Record 'B6' '로그의 copied 줄 수' '5' "$copied" ($copied -eq 5)

    # 콘솔에서 띄운 경우 (리다이렉트 없음) — 부모 콘솔에 붙어 찍는다. 콘솔 창을 찍어 눈으로 본다.
    $before = @([KT]::Tops(0, 'ConsoleWindowClass'))
    $con = Start-Process -FilePath 'conhost.exe' -PassThru -ArgumentList "cmd.exe /k `"`"$Bin`" --key`""
    $kp = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($null -eq $kp -and $sw.ElapsedMilliseconds -lt 8000) { Start-Sleep -Milliseconds 200; $kp = Our-Procs | Where-Object { $_.ExecutablePath -eq $Bin -and $_.CommandLine -match '--key' } | Select-Object -First 1 }
    $d = if ($kp) { Wait-Prompt ([uint32]$kp.ProcessId) } else { [IntPtr]::Zero }
    if ($d -eq [IntPtr]::Zero) { Record 'B7' '콘솔에서 --key' '도구 창' '창 없음' $false }
    else {
        [KT]::Topmost($d, $true); $script:target = $d
        foreach ($k in @($VK.F1, $VK.F3)) { Tap @($k); Tap @($VK.Enter) }
        Tap @($VK.Esc); Start-Sleep -Milliseconds 800
        $cw = @([KT]::Tops(0, 'ConsoleWindowClass') | Where-Object { $before -notcontains $_ })
        $shot = if ($cw.Count -gt 0) { Shot $cw[0] 'console' $false } else { '(콘솔 창을 못 찾음)' }
        Record 'B7' '콘솔에서 --key — 줄이 콘솔에 찍힌다' 'f1 · f3 두 줄 (캡처)' $shot 'LOOK'
    }
    Get-CimInstance Win32_Process -Filter "Name = 'cmd.exe'" | Where-Object { $_.CommandLine -match [regex]::Escape($Bin) } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    if (-not $con.HasExited) { Stop-Process -Id $con.Id -Force -ErrorAction SilentlyContinue }
}

# ---------- 모드: keys (#873 — 새 이름을 `[keys]` 에 적으면 실제로 도는가) ----------

function Run-Keys {
    Start-Worker
    Stop-Ours
    $cfg = Join-Path $script:AppDir 'config_0.toml'
    $t = [IO.File]::ReadAllText($cfg)
    $t = ([regex]'(?m)^new_tab\s*=.*$').Replace($t, 'new_tab = ["ctrl+;", "ctrl+menu"]', 1)
    $t = ([regex]'(?m)^close_tab\s*=.*$').Replace($t, 'close_tab = ["ctrl+home"]', 1)
    [IO.File]::WriteAllText($cfg, $t, (New-Object Text.UTF8Encoding $false))
    Start-Worker
    $notice = @(Logs | Where-Object { $_ -match 'notice shown|replaced|invalid' })
    Record 'K0' '새 이름을 적은 config 를 읽는다' '시작 안내 없음' "안내 줄 $($notice.Count)$(if ($notice.Count) { ' — ' + (Short $notice[0]) })" ($notice.Count -eq 0)
    $s0 = [KT]::Size($script:h); $b0 = [KT]::CaptureWindow($script:h)
    $script:target = $script:h
    Tap @($VK.Ctrl, $VK.Semicolon); Start-Sleep -Milliseconds 1800
    $s1 = [KT]::Size($script:h); $b1 = [KT]::CaptureWindow($script:h); [void](Shot $script:h 'after-new-tab' $false)
    $d01 = if ($s0 -eq $s1) { [KT]::Diff($b0, $b1) } else { -1 }
    Record 'K1' 'Ctrl+; — 새 탭 (탭바가 생긴다)' '창 크기나 화면이 바뀐다' "창 $s0 → $s1 · 화면 차이 $d01 px" ($s0 -ne $s1 -or $d01 -gt 2000)
    Tap @($VK.Ctrl, $VK.Home); Start-Sleep -Milliseconds 1800
    $s2 = [KT]::Size($script:h); $b2 = [KT]::CaptureWindow($script:h); [void](Shot $script:h 'after-close-tab' $false)
    $d02 = if ($s0 -eq $s2) { [KT]::Diff($b0, $b2) } else { -1 }
    Record 'K2' 'Ctrl+Home — 탭 닫기 (탭바가 사라진다)' '처음 화면으로 돌아온다 · 앱이 살아 있다' "창 $s1 → $s2 · 처음 화면과의 차이 $d02 px · 앱 $(Alive $script:h)" ((Alive $script:h) -and $s2 -eq $s0 -and $d02 -ge 0 -and $d02 -lt 2000)
    # 낱말 `menu` (#873) — 메뉴 키를 scan 값으로 보낸다.
    Down $VK.Ctrl; ScanTap 0x5D $true; Up $VK.Ctrl; Start-Sleep -Milliseconds 1800
    $s3 = [KT]::Size($script:h); $b3 = [KT]::CaptureWindow($script:h)
    $d03 = if ($s0 -eq $s3) { [KT]::Diff($b0, $b3) } else { -1 }
    Record 'K3' 'Ctrl+메뉴 키 — 새 탭 (config 의 ctrl+menu)' '창 크기나 화면이 바뀐다' "창 $s0 → $s3 · 화면 차이 $d03 px" ($s0 -ne $s3 -or $d03 -gt 2000)
    $b0.Dispose(); $b1.Dispose(); $b2.Dispose(); $b3.Dispose()
}

# ---------- 모드: menu ----------

function Open-ToolFromMenu {
    $m = MorePt; ClickMain $m[0] $m[1]
    $shot = Shot $script:h 'menu' $false
    # 메뉴 차례의 끝이 Quit, 그 위가 About, Update, 그 위가 Key Identifier Tool 이다 (`command_menu.entries` · #900 · #926).
    foreach ($k in @($VK.End, $VK.Up, $VK.Up, $VK.Up)) { Tap @($k) }
    Tap @($VK.Enter)
    $d = Wait-Prompt $script:wpid
    return @{ d = $d; shot = $shot }
}

function Run-Menu {
    Start-Worker
    $o = Open-ToolFromMenu; $d = $o.d
    Record 'A1' '⋯ 메뉴의 Key Identifier Tool' 'Keyboard Shortcuts 다음 · 단축키 칸 빈칸 (캡처)' $o.shot 'LOOK'
    if ($d -eq [IntPtr]::Zero) { Record 'A2' '메뉴 → 도구 창' '창이 뜬다' '창 없음' $false; return }
    Run-ToolCases $d
    if (-not (Alive $d)) { return }
    # A18 — 떠 있는 TildaZ 의 전역 hotkey (dev 0 = F10) 가 캡처 동안 멈춘다.
    $script:target = $d; Tap @($VK.F10); Start-Sleep -Milliseconds 600; $s = Dlg $d
    $vis = [KT]::IsWindowVisible($script:h)
    Record 'A18' '도구가 떠 있는 동안 F10' '터미널이 안 숨음 · 칸 f10' "터미널 $(if ($vis) { '보임' } else { '숨음' }) · 칸 '$($s.field)'" ($vis -and $s.field -eq 'f10')
    if (-not $vis) { return }
    Tap @($VK.Enter); Tap @($VK.Esc); Start-Sleep -Milliseconds 600
    Record 'A17' 'Esc — 닫힘 · 클립보드' '닫힘 · f10' "창 $(if (Alive $d) { '남음' } else { '닫힘' }) · 클립보드 '$(Clip)'" ((-not (Alive $d)) -and (Clip) -eq 'f10')
    # 닫은 뒤 hotkey 가 다시 산다.
    $script:target = $script:h; Guard; Tap @($VK.F10); Start-Sleep -Milliseconds 900
    $v1 = [KT]::IsWindowVisible($script:h)
    if (-not $v1) { [void][KT]::KeyOne([uint16]$VK.F10, 0, $true); [void][KT]::KeyOne([uint16]$VK.F10, 0, $false); Start-Sleep -Milliseconds 1200 }
    Record 'A19' '닫은 뒤 F10 — hotkey 가 다시 돈다' '숨음 → 보임' "$(if ($v1) { '보임' } else { '숨음' }) → $(if ([KT]::IsWindowVisible($script:h)) { '보임' } else { '숨음' })" ((-not $v1) -and [KT]::IsWindowVisible($script:h))
    # `Close` 를 마우스로.
    [KT]::Topmost($script:h, $true); $o = Open-ToolFromMenu; $d = $o.d
    if ($d -ne [IntPtr]::Zero) {
        $script:target = $d; Guard
        $p = [KT]::Center([KT]::Cancel($d)); [KT]::MoveTo($p.x, $p.y); Start-Sleep -Milliseconds 300; [KT]::Click(); Start-Sleep -Milliseconds 700
        Record 'A17b' 'Close 를 마우스로' '닫힘' "$(if (Alive $d) { '남음' } else { '닫힘' })" (-not (Alive $d))
    } else { Record 'A17b' 'Close 를 마우스로' '창이 뜬다' '창 없음' $false }
}

# ---------- 모드: newinst ----------

# TildaZ 가 떠 있는 채로 한 번 더 실행하면 worker 0 이 새 인스턴스 창을 띄운다.
function Open-NewInstance {
    Start-Process -FilePath $Bin | Out-Null
    return (Wait-Prompt $script:wpid 10000)
}

function Run-NewInst {
    Start-Worker
    if ($Hangul) { $han = Set-Hangul; Record 'C0' '본 창을 한글 모드로' 'native 비트 켜짐' "mode=$([KT]::ImeMode($script:h))" $han; if (-not $han) { return } }
    $d = Open-NewInstance
    if ($d -eq [IntPtr]::Zero) { Record 'C1' '새 인스턴스 창' '창이 뜬다' '창 없음' $false; return }
    [KT]::Topmost($d, $true); $script:target = $d
    $s = Dlg $d
    $layout = "창 $([KT]::Size($d)) · 칸 $([KT]::RelRect($d, [KT]::Field($d))) · 상태 $([KT]::RelRect($d, [KT]::Status($d))) · $($s.cancel) $([KT]::RelRect($d, [KT]::Cancel($d))) · $($s.ok) $([KT]::RelRect($d, [KT]::Ok($d)))"
    Record 'C1' '새 인스턴스 창 — 제목 · 버튼' "'Create TildaZ Instance' · Cancel · Create 비활성" "'$([KT]::Title($d))' · $($s.cancel) · $($s.ok) $(if ($s.okOn) { '활성' } else { '비활성' })" (([KT]::Title($d) -eq 'Create TildaZ Instance') -and $s.cancel -eq 'Cancel' -and $s.ok -eq 'Create' -and -not $s.okOn)
    "  배치 (main 판과 견준다): $layout"
    "  캡처: $(Shot $d 'newinst')"
    Down $VK.Ctrl; $a = Dlg $d; Up $VK.Ctrl
    Tap @($VK.T); $b = Dlg $d
    Tap @($VK.Ctrl, $VK.Slash); $c = Dlg $d
    Record 'C2' 'Ctrl 만 · t · Ctrl+/' '아무 반응 없음' "'$($a.field)|$($a.status)' · '$($b.field)|$($b.status)' · '$($c.field)|$($c.status)'" (-not ($a.field + $a.status + $b.field + $b.status + $c.field + $c.status))
    Tap @($VK.F10); $s = Dlg $d
    Record 'C3' '이미 쓰는 hotkey (F10)' "빨간 'Already used by TildaZ 0.' · Create 비활성" (Say $s) ($s.status -eq 'Already used by TildaZ 0.' -and $s.red -gt 0 -and -not $s.okOn)
    Tap @($VK.Ctrl, $VK.Alt, $VK.RBracket); $s = Dlg $d
    Record 'C4' 'Ctrl+Alt+]' '칸 ctrl+alt+] · Create 활성' (Say $s) ($s.field -eq 'ctrl+alt+]' -and $s.okOn)
    Tap @($VK.Ctrl, $VK.Alt, $VK.T); $s = Dlg $d
    Record 'C4b' 'Ctrl+Alt+T' '칸 ctrl+alt+t · Create 활성' (Say $s) ($s.field -eq 'ctrl+alt+t' -and $s.okOn)
    Tap @($VK.Esc); Start-Sleep -Milliseconds 800
    $cfg1 = Test-Path (Join-Path $script:AppDir 'config_1.toml')
    Record 'C5' 'Esc' '닫힘 · config_1.toml 없음' "창 $(if (Alive $d) { '남음' } else { '닫힘' }) · config_1 $cfg1" ((-not (Alive $d)) -and -not $cfg1)
}

# ---------- 모드: ime ----------

# 본 창을 한글 모드로 만든다. 한/영 키를 누르고 conversion mode 의 native 비트로 확인한다.
function Set-Hangul {
    $script:target = $script:h; Guard
    for ($k = 0; $k -lt 2; $k++) {
        if (([KT]::ImeMode($script:h) -band 1) -eq 1) { return $true }
        Tap @($VK.Hangul); Start-Sleep -Milliseconds 500
    }
    return (([KT]::ImeMode($script:h) -band 1) -eq 1)
}

function Run-Ime {
    Start-Worker
    $hkl = [int64][KT]::GetKeyboardLayout([KT]::TidOf($script:h))
    "본 창 스레드의 자판: 0x$('{0:x8}' -f ($hkl -band 0xffffffff))"
    $han = Set-Hangul
    Record 'D0' '본 창을 한글 모드로' 'native 비트 켜짐' "mode=$([KT]::ImeMode($script:h))" $han
    if (-not $han) { return }
    # 단계마다 터미널을 찍는다 — 다이얼로그에서 터미널로 키가 새면 화면이 바뀐다.
    # 포인터를 먼저 `⋯` 위에 둔다. 메뉴를 누른 뒤 포인터가 거기 남아 버튼이 강조되므로, 처음 사진도
    # 같은 상태여야 차이가 0 이다.
    $mp = MorePt; $sp = [KT]::ToScreen($script:h, $mp[0], $mp[1]); [KT]::MoveTo($sp.x, $sp.y)
    Start-Sleep -Milliseconds 400; $t0 = [KT]::CaptureWindow($script:h); $t0.Save((Join-Path $script:Out 'term_0_start.png'))

    $o = Open-ToolFromMenu; $d = $o.d
    if ($d -eq [IntPtr]::Zero) { Record 'D1' '한글 모드에서 도구' '창이 뜬다' '창 없음' $false; return }
    $script:target = $d
    Tap @($VK.T); $a = Dlg $d
    Record 'D1' "한글 모드에서 'ㅅ' 자리" '칸 t' (Say $a) ($a.field -eq 't')
    Tap @($VK.Ctrl, $VK.T); $b = Dlg $d
    Record 'D2' "Ctrl + 'ㅅ' 자리" '칸 ctrl+t' (Say $b) ($b.field -eq 'ctrl+t')
    Tap @($VK.Hangul); $c = Dlg $d
    Record 'D2b' '도구에서 한/영 키' '입력기 전환이 아니라 키로 온다 (칸 Hangul · 쓸 수 없는 키)' (Say $c) ($c.field -eq 'Hangul' -and $c.status -eq $MsgUnsupported)
    Tap @($VK.Esc); Start-Sleep -Milliseconds 700
    $mode = [KT]::ImeMode($script:h)
    Record 'D3' '도구를 닫은 뒤 본 창의 입력기' '여전히 한글' "mode=$mode" (($mode -band 1) -eq 1)
    $t1 = [KT]::CaptureWindow($script:h); $t1.Save((Join-Path $script:Out 'term_1_after_tool.png'))
    $leak = [KT]::Diff($t0, $t1)
    # 메뉴의 Enter 가 셸에 빈 줄을 넣던 결함 (#871) 의 회귀 검사다.
    Record 'D3b' '도구를 쓰는 동안 터미널 화면 (#871)' '그대로' "차이 $leak px" ($leak -eq 0)

    # D4 — 새 인스턴스 창. 한글 모드에서 글자 키가 든 조합이 잡히는가.
    if (-not (Set-Hangul)) { Record 'D4' '새 인스턴스 창 (한글)' '한글 모드' '한글로 못 바꿈' $false; return }
    $d = Open-NewInstance
    if ($d -eq [IntPtr]::Zero) { Record 'D4' '새 인스턴스 창 (한글)' '창이 뜬다' '창 없음' $false }
    else {
        [KT]::Topmost($d, $true); $script:target = $d
        Tap @($VK.Ctrl, $VK.Alt, $VK.RBracket); $a = Dlg $d
        Tap @($VK.Ctrl, $VK.Alt, $VK.T); $b = Dlg $d
        Record 'D4' '새 인스턴스 창 — 한글 모드에서 Ctrl+Alt+] · Ctrl+Alt+T' 'ctrl+alt+] · ctrl+alt+t' "'$($a.field)' · '$($b.field)'" ($a.field -eq 'ctrl+alt+]' -and $b.field -eq 'ctrl+alt+t')
        Tap @($VK.Esc); Start-Sleep -Milliseconds 700
        $t2 = [KT]::CaptureWindow($script:h); $t2.Save((Join-Path $script:Out 'term_2_after_newinst.png'))
        $leak = [KT]::Diff($t1, $t2)
        Record 'D4b' '새 인스턴스 창을 쓰는 동안 터미널 화면' '그대로' "차이 $leak px" ($leak -ge 0 -and $leak -lt 2000)
    }

    # D5 — 종료 확인 창에서 한글로 친다. 터미널 화면이 그대로이고 Esc 로 취소된다.
    [KT]::Topmost($script:h, $true)
    if (-not (Set-Hangul)) { Record 'D5' '종료 확인 창 (한글)' '한글 모드' '한글로 못 바꿈' $false; return }
    Start-Sleep -Milliseconds 300
    $before = [KT]::CaptureWindow($script:h)
    $script:target = $script:h; Guard; Tap @($VK.Alt, $VK.F4)
    $q = [IntPtr]::Zero; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($q -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 4000) { $w = @([KT]::Tops($script:wpid, '') | Where-Object { $_ -ne $script:h }); if ($w.Count -gt 0) { $q = $w[0] }; Start-Sleep -Milliseconds 150 }
    if ($q -eq [IntPtr]::Zero) { Record 'D5' '종료 확인 창 (한글)' '창이 뜬다' '창 없음' $false }
    else {
        $script:target = $q; Tap @($VK.G); Tap @($VK.K); Tap @($VK.T)
        $shot = Shot $q 'quit'
        Tap @($VK.Esc); Start-Sleep -Milliseconds 800
        $after = [KT]::CaptureWindow($script:h)
        $diff = [KT]::Diff($before, $after); $after.Save((Join-Path $script:Out 'quit_after.png')); $before.Save((Join-Path $script:Out 'quit_before.png'))
        $aliveApp = @(Get-Process -Id $script:wpid -ErrorAction SilentlyContinue).Count -gt 0
        Record 'D5' '종료 확인 창에서 한글 타이핑 · Esc' '터미널 그대로 · 창 닫힘 · 앱 살아 있음' "'$([KT]::Title($q))' · 터미널 차이 $diff px · 창 $(if (Alive $q) { '남음' } else { '닫힘' }) · 앱 $aliveApp" ((-not (Alive $q)) -and $aliveApp -and $diff -ge 0 -and $diff -lt 2000)
    }
    $before.Dispose()
}

# ---------- 모드: leak ----------

# 메뉴 항목을 Enter 로 골라 다이얼로그가 뜰 때, 그 Enter 가 셸에 들어가는가. About 은 모든 판에 있다.
# #869 이전부터 있던 결함이라 `all` 에는 넣지 않는다 (main 판도 실패한다 — 2026-12-05 실측).
function Run-Leak {
    Start-Worker
    $mp = MorePt; $sp = [KT]::ToScreen($script:h, $mp[0], $mp[1]); [KT]::MoveTo($sp.x, $sp.y)
    Start-Sleep -Milliseconds 500
    $t0 = [KT]::CaptureWindow($script:h); $t0.Save((Join-Path $script:Out 'term_0.png'))
    $m = MorePt; ClickMain $m[0] $m[1]
    # 끝은 Quit 이다 (#900) — About 은 그 위.
    Tap @($VK.End); Tap @($VK.Up); Tap @($VK.Enter)
    $q = [IntPtr]::Zero; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($q -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 4000) { $w = @([KT]::Tops($script:wpid, '') | Where-Object { $_ -ne $script:h }); if ($w.Count -gt 0) { $q = $w[0] }; Start-Sleep -Milliseconds 150 }
    if ($q -eq [IntPtr]::Zero) { Record 'L1' '메뉴 → About (Enter)' '창이 뜬다' '창 없음' $false; return }
    Start-Sleep -Milliseconds 500; $script:target = $q; Tap @($VK.Esc); Start-Sleep -Milliseconds 800
    $t1 = [KT]::CaptureWindow($script:h); $t1.Save((Join-Path $script:Out 'term_1.png'))
    $d = [KT]::Diff($t0, $t1)
    Record 'L1' '메뉴에서 Enter 로 About 을 연 뒤 터미널 화면 (#871)' '그대로' "차이 $d px" ($d -eq 0)
}

# ---------- 실행 ----------

if ($Lib) { return }

if (@(Our-Procs).Count -gt 0) { throw "TildaZ 가 떠 있다 — 창 이름 · 전역 hotkey 가 겹친다. 내리고 다시 돌린다: $((Our-Procs | ForEach-Object { $_.ProcessId }) -join ', ')" }
$fmt = @([Windows.Forms.Clipboard]::GetDataObject().GetFormats())
$extra = @($fmt | Where-Object { $_ -notin @('Text', 'UnicodeText', 'System.String', 'OEMText', 'Locale') })
if ($extra.Count -gt 0) { throw "클립보드에 글자 말고 다른 형식이 있다 — 되돌릴 수 없어서 멈춘다: $($extra -join ', ')" }
$clipBefore = Clip
$runBefore = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
$appDataBefore = $env:APPDATA

$modes = if ($Mode -eq 'all') { @('key', 'menu', 'newinst', 'ime', 'leak', 'keys') } else { @($Mode) }
try {
    foreach ($m in $modes) {
        $script:mode = $m
        $script:Out = Join-Path $Root $m
        Remove-Item $script:Out -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force $script:Out | Out-Null
        $env:APPDATA = Join-Path $script:Out 'appdata'
        New-Item -ItemType Directory -Force $env:APPDATA | Out-Null
        $script:AppDir = Join-Path $env:APPDATA 'tildaz-dev'
        $script:shotN = 0
        "===== $m  (bin $Bin)"
        try {
            switch ($m) {
                'key'     { Run-Key }
                'menu'    { Run-Menu }
                'newinst' { Run-NewInst }
                'ime'     { Run-Ime }
                'leak'    { Run-Leak }
                'keys'    { Run-Keys }
            }
        } catch {
            Record 'ERR' '회차 중단' '끝까지' ($_.Exception.Message) $false
        } finally {
            ReleaseAll
            Stop-Ours
        }
    }
} finally {
    $env:APPDATA = $appDataBefore
    $runAfter = (Get-ItemProperty $RunKey -ErrorAction SilentlyContinue).'tildaz-dev'
    if ($null -eq $runBefore -and $null -ne $runAfter) { Remove-ItemProperty $RunKey -Name 'tildaz-dev' -ErrorAction SilentlyContinue }
    elseif ($null -ne $runBefore -and $runBefore -ne $runAfter) { Set-ItemProperty $RunKey -Name 'tildaz-dev' -Value $runBefore }
    if ($clipBefore) { Set-Clipboard -Value $clipBefore } else { [Windows.Forms.Clipboard]::Clear() }
    "정리: 자동 시작 값 전 '$runBefore' · 회차 뒤 '$runAfter' → 되돌림 · 클립보드 되돌림 · 남은 TildaZ $(@(Our-Procs).Count)"
}
""
$fails = @($script:results | Where-Object { $_.tag -eq 'FAIL' })
$pass = @($script:results | Where-Object { $_.tag -eq 'PASS' }).Count
$look = @($script:results | Where-Object { $_.tag -eq 'LOOK' }).Count
"결과: 통과 $pass · 실패 $($fails.Count) · 눈으로 볼 것 $look   (캡처 $Root)"
if ($fails.Count -gt 0) { exit 1 }
exit 0
