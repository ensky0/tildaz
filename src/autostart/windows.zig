// Windows auto-start — 작업 스케줄러의 "로그온할 때" 작업 (#917), 막히면 `Run` 값.
//
// 왜 작업인가 (#917):
//   - `HKCU\...\Run` 은 Windows 가 앞 프로그램이 끝나기를 기다렸다가 하나씩 띄운다.
//     2026-12-11 노트북 (Ryzen AI 7 350 · Windows 11 26H2) 에서 TildaZ 는 OneDrive ·
//     Firefox 뒤에서 33 초를 기다렸다. 문서도 "언제 띄울지 보장하지 않고 늦출 수 있다"
//     고 적는다 (learn.microsoft.com "Run and RunOnce Registry Keys"). #86 은 이것을
//     "로그인 직후 ~0 초" 로 보고 `Run` 을 골랐는데 그 전제가 틀렸다.
//   - 로그온 트리거 작업은 줄을 서지 않는다. PowerToys 가 같은 방식이다
//     (`src/runner/auto_start_helper.cpp` — 시간 제한 없음 · 배터리 조건 없음 · 우선순위 4).
//
// #86 의 사고를 되풀이하지 않는다:
//   - 그때는 `schtasks /create` 가 "액세스 거부" 로 실패하며 그 뒤의 `Run` 정리를
//     건너뛰어, 옛 `Run` 값이 남아 옛 exe 가 떴다.
//   - 이제 늘 둘 중 하나만 남긴다 — 작업 등록 성공 → `Run` 값 삭제, 실패 → 작업 삭제
//     시도 + `Run` 값 쓰기. 끄기는 둘 다 지운다.
//   - 일반 사용자는 *자기 자신의* 로그온 트리거만 등록할 수 있다 (MS-TSCH 3.2.5.1.1).
//     그룹 (`Builtin\Administrators`) 이나 다른 사용자를 적으면 `E_ACCESSDENIED` 라,
//     트리거와 principal 을 모두 지금 사용자로 적는다.
//
// 등록은 `schtasks.exe` 대신 작업 스케줄러 COM API 로 한다 (`ITaskService` →
// `ITaskFolder::RegisterTask` 에 XML). 쓰는 COM 함수는 넷뿐이다. vtable 순서는 mingw 의
// `taskschd.h` 그대로다.

const std = @import("std");
const app_id = @import("../app_id.zig");
const log = @import("../log.zig");
const windows = std.os.windows;
const Runtime = @import("../runtime.zig").Runtime;

const HKEY = ?*anyopaque;
const DWORD = windows.DWORD;
const WCHAR = u16;
const BYTE = windows.BYTE;
const HANDLE = windows.HANDLE;
const HRESULT = i32;

// --- Registry Run (등록이 막힐 때의 자리) ---

const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
const KEY_SET_VALUE: DWORD = 0x0002;
const ERROR_SUCCESS: DWORD = 0;
const REG_SZ: DWORD = 1;

extern "advapi32" fn RegOpenKeyExW(HKEY, [*:0]const WCHAR, DWORD, DWORD, *HKEY) callconv(.c) DWORD;
extern "advapi32" fn RegSetValueExW(HKEY, [*:0]const WCHAR, DWORD, DWORD, ?[*]const BYTE, DWORD) callconv(.c) DWORD;
extern "advapi32" fn RegDeleteValueW(HKEY, [*:0]const WCHAR) callconv(.c) DWORD;
extern "advapi32" fn RegCloseKey(HKEY) callconv(.c) DWORD;

const RUN_KEY = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
/// 레지스트리 `Run` 값 이름. 예전에는 여기만 `TildaZ` (대문자) 라 다른 자리의
/// 소문자 표기와 어긋났다 (#654 ⓔ). 이제 `app_id.name` 하나를 탄다. 값 이름은 대소문자를
/// 가리지 않아서 예전 `TildaZ` 값도 같은 이름으로 지워진다.
const VALUE_NAME = std.unicode.utf8ToUtf16LeStringLiteral(app_id.name);

extern "kernel32" fn GetModuleFileNameW(?HANDLE, [*]WCHAR, DWORD) callconv(.c) DWORD;
extern "kernel32" fn GetEnvironmentVariableW([*:0]const WCHAR, ?[*]WCHAR, DWORD) callconv(.c) DWORD;

// --- COM ---

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };
const CLSID_TaskScheduler = GUID{ .d1 = 0x0f87369f, .d2 = 0xa4e5, .d3 = 0x4cfc, .d4 = .{ 0xbd, 0x3e, 0x73, 0xe6, 0x15, 0x45, 0x72, 0xdd } };
const IID_ITaskService = GUID{ .d1 = 0x2faba4c7, .d2 = 0x4da9, .d3 = 0x4013, .d4 = .{ 0x96, 0x97, 0x20, 0xcc, 0x3f, 0xd4, 0x0f, 0x85 } };

const COINIT_APARTMENTTHREADED: DWORD = 0x2;
const CLSCTX_INPROC_SERVER: DWORD = 0x1;
const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x80010106));
const TASK_CREATE_OR_UPDATE: i32 = 6;
const TASK_LOGON_INTERACTIVE_TOKEN: i32 = 3;
const VT_EMPTY: u16 = 0;
const VT_BSTR: u16 = 8;

/// `VARIANT` — 64 비트에서 24 바이트. 이 파일은 `VT_EMPTY` 와 `VT_BSTR` 만 쓴다.
const VARIANT = extern struct {
    vt: u16 = VT_EMPTY,
    reserved1: u16 = 0,
    reserved2: u16 = 0,
    reserved3: u16 = 0,
    data: [2]usize = .{ 0, 0 },
};

const BSTR = ?[*:0]WCHAR;

extern "ole32" fn CoInitializeEx(?*anyopaque, DWORD) callconv(.c) HRESULT;
extern "ole32" fn CoUninitialize() callconv(.c) void;
extern "ole32" fn CoCreateInstance(*const GUID, ?*anyopaque, DWORD, *const GUID, *?*anyopaque) callconv(.c) HRESULT;
extern "oleaut32" fn SysAllocStringLen(?[*]const WCHAR, u32) callconv(.c) BSTR;
extern "oleaut32" fn SysFreeString(BSTR) callconv(.c) void;

const Unused = *const anyopaque;

const ITaskService = extern struct {
    vtbl: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*ITaskService) callconv(.c) u32,
        GetTypeInfoCount: Unused,
        GetTypeInfo: Unused,
        GetIDsOfNames: Unused,
        Invoke: Unused,
        GetFolder: *const fn (*ITaskService, BSTR, *?*ITaskFolder) callconv(.c) HRESULT,
        GetRunningTasks: Unused,
        NewTask: Unused,
        Connect: *const fn (*ITaskService, VARIANT, VARIANT, VARIANT, VARIANT) callconv(.c) HRESULT,
        get_Connected: Unused,
        get_TargetServer: Unused,
        get_ConnectedUser: Unused,
        get_ConnectedDomain: Unused,
        get_HighestVersion: Unused,
    },
};

const ITaskFolder = extern struct {
    vtbl: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*ITaskFolder) callconv(.c) u32,
        GetTypeInfoCount: Unused,
        GetTypeInfo: Unused,
        GetIDsOfNames: Unused,
        Invoke: Unused,
        get_Name: Unused,
        get_Path: Unused,
        GetFolder: Unused,
        GetFolders: Unused,
        CreateFolder: Unused,
        DeleteFolder: Unused,
        GetTask: Unused,
        GetTasks: Unused,
        DeleteTask: *const fn (*ITaskFolder, BSTR, i32) callconv(.c) HRESULT,
        RegisterTask: *const fn (*ITaskFolder, BSTR, BSTR, i32, VARIANT, VARIANT, i32, VARIANT, ?*?*IUnknown) callconv(.c) HRESULT,
        RegisterTaskDefinition: Unused,
        GetSecurityDescriptor: Unused,
        SetSecurityDescriptor: Unused,
    },
};

const IUnknown = extern struct {
    vtbl: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*IUnknown) callconv(.c) u32,
    },
};

// --- 공개 함수 ---

/// 로그인 자동 시작을 켠다. 먼저 작업을 등록하고, 막히면 `Run` 값으로 물러선다.
/// 둘 다 실패할 때만 error 를 돌려준다. 어느 쪽이든 다른 쪽은 지운다.
/// `_rt` · `_alloc` 은 cross-platform 시그니처 통일용 (Windows 는 고정 버퍼만 쓴다).
pub fn enable(_rt: Runtime, _alloc: std.mem.Allocator) !void {
    _ = _rt;
    _ = _alloc;
    var exe_buf: [MAX_PATH_W]WCHAR = undefined;
    const exe = try exePath(&exe_buf);

    if (registerTask(exe)) {
        deleteRunValue();
        return;
    } else |err| {
        log.appendLine("autostart", "logon task registration failed ({s}) — using the Run registry value", .{@errorName(err)});
    }
    deleteTask() catch {};
    try writeRunValue(exe);
}

/// 로그인 자동 시작을 끈다 — 작업과 `Run` 값을 둘 다 지운다. 실패는 무시한다.
pub fn disable(_rt: Runtime, _alloc: std.mem.Allocator) void {
    _ = _rt;
    _ = _alloc;
    deleteTask() catch {};
    deleteRunValue();
}

// --- 작업 ---

const MAX_PATH_W = 1024;

fn exePath(buf: *[MAX_PATH_W]WCHAR) ![]const WCHAR {
    const len = GetModuleFileNameW(null, buf, buf.len);
    if (len == 0 or len >= buf.len) return error.GetModuleFileNameFailed;
    return buf[0..len];
}

/// 작업 이름 — 판 (`app_id.window_base`) 과 사용자를 담는다. 작업 저장소는 기기의 모든
/// 사용자가 같이 쓰고 일반 사용자는 남의 작업을 건드릴 수 없어서, 사용자마다 이름이 달라야
/// 한다 (PowerToys 의 `Autorun for <사용자>` 와 같은 이유).
fn taskName(buf: []WCHAR) ![]const WCHAR {
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral(app_id.window_base ++ " autostart (");
    const user_var = std.unicode.utf8ToUtf16LeStringLiteral("USERNAME");
    var user_buf: [257]WCHAR = undefined;
    const ulen = GetEnvironmentVariableW(user_var, &user_buf, user_buf.len);
    if (ulen == 0 or ulen >= user_buf.len) return error.UserNameUnavailable;
    var w = Utf16Writer{ .buf = buf };
    try w.lit(prefix);
    try w.raw(user_buf[0..ulen]);
    try w.lit(std.unicode.utf8ToUtf16LeStringLiteral(")"));
    return w.slice();
}

/// `DOMAIN\user` — 트리거와 principal 의 사용자. 지금 사용자 자신이어야 일반 권한으로
/// 등록된다 (MS-TSCH 3.2.5.1.1).
fn userId(buf: []WCHAR) ![]const WCHAR {
    var dom: [257]WCHAR = undefined;
    var usr: [257]WCHAR = undefined;
    const dlen = GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("USERDOMAIN"), &dom, dom.len);
    const ulen = GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("USERNAME"), &usr, usr.len);
    if (dlen == 0 or dlen >= dom.len or ulen == 0 or ulen >= usr.len) return error.UserNameUnavailable;
    var w = Utf16Writer{ .buf = buf };
    try w.raw(dom[0..dlen]);
    try w.raw(std.unicode.utf8ToUtf16LeStringLiteral("\\"));
    try w.raw(usr[0..ulen]);
    return w.slice();
}

/// 작업 XML. 설정은 PowerToys 와 같다 — 시간 제한 없음 (`PT0S`, 기본 72 시간이면 그때
/// 앱을 끈다), 배터리 조건 없음, 우선순위 4 (기본 7 은 프로세스 우선순위가 "낮음" 이다).
/// 지연은 두지 않는다 — 빨리 뜨는 것이 이 작업의 목적이다.
fn buildXml(buf: []WCHAR, user: []const WCHAR, exe: []const WCHAR) ![]const WCHAR {
    // 긴 XML 을 컴파일 때 UTF-16 으로 바꾼다 — 기본 한도 (1000) 로는 모자라다.
    @setEvalBranchQuota(20_000);
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var w = Utf16Writer{ .buf = buf };
    try w.lit(L(
        \\<?xml version="1.0" encoding="UTF-16"?>
        \\<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
        \\<RegistrationInfo><Description>Starts
    ));
    try w.lit(L(" " ++ app_id.display_name));
    try w.lit(L(
        \\ when you sign in.</Description></RegistrationInfo>
        \\<Triggers><LogonTrigger><Enabled>true</Enabled><UserId>
    ));
    try w.xml(user);
    try w.lit(L(
        \\</UserId></LogonTrigger></Triggers>
        \\<Principals><Principal id="Author"><UserId>
    ));
    try w.xml(user);
    try w.lit(L(
        \\</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
        \\<Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
        \\<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
        \\<StartWhenAvailable>false</StartWhenAvailable><RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
        \\<IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
        \\<AllowStartOnDemand>true</AllowStartOnDemand><Enabled>true</Enabled><Hidden>false</Hidden>
        \\<RunOnlyIfIdle>false</RunOnlyIfIdle><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><Priority>4</Priority></Settings>
        \\<Actions Context="Author"><Exec><Command>
    ));
    try w.xml(exe);
    try w.lit(L(
        \\</Command><Arguments>--autostart</Arguments></Exec></Actions>
        \\</Task>
    ));
    return w.slice();
}

/// 이 스레드에서 COM 을 쓸 수 있게 한다. `true` 면 끝에 `CoUninitialize` 를 불러야 한다.
fn comInit() !bool {
    const hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    if (hr == 0 or hr == 1) return true; // S_OK · S_FALSE
    if (hr == RPC_E_CHANGED_MODE) return false; // 이미 다른 모델로 초기화됨 — 그대로 쓴다
    return error.CoInitializeFailed;
}

fn rootFolder() !*ITaskFolder {
    var svc_raw: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_TaskScheduler, null, CLSCTX_INPROC_SERVER, &IID_ITaskService, &svc_raw) < 0) return error.TaskSchedulerUnavailable;
    const svc: *ITaskService = @ptrCast(@alignCast(svc_raw.?));
    defer _ = svc.vtbl.Release(svc);
    if (svc.vtbl.Connect(svc, .{}, .{}, .{}, .{}) < 0) return error.TaskSchedulerConnectFailed;
    const root = try Bstr.init(std.unicode.utf8ToUtf16LeStringLiteral("\\"));
    defer root.deinit();
    var folder: ?*ITaskFolder = null;
    if (svc.vtbl.GetFolder(svc, root.ptr, &folder) < 0 or folder == null) return error.TaskFolderUnavailable;
    return folder.?;
}

fn registerTask(exe: []const WCHAR) !void {
    var name_buf: [320]WCHAR = undefined;
    const name = try taskName(&name_buf);
    var user_buf: [520]WCHAR = undefined;
    const user = try userId(&user_buf);
    var xml_buf: [8192]WCHAR = undefined;
    const xml = try buildXml(&xml_buf, user, exe);

    const uninit = try comInit();
    defer if (uninit) CoUninitialize();
    const folder = try rootFolder();
    defer _ = folder.vtbl.Release(folder);

    const b_name = try Bstr.init(name);
    defer b_name.deinit();
    const b_xml = try Bstr.init(xml);
    defer b_xml.deinit();
    const b_user = try Bstr.init(user);
    defer b_user.deinit();
    var v_user = VARIANT{ .vt = VT_BSTR };
    v_user.data[0] = @intFromPtr(b_user.ptr);

    var task: ?*IUnknown = null;
    const hr = folder.vtbl.RegisterTask(folder, b_name.ptr, b_xml.ptr, TASK_CREATE_OR_UPDATE, v_user, .{}, TASK_LOGON_INTERACTIVE_TOKEN, .{}, &task);
    if (task) |t| _ = t.vtbl.Release(t);
    if (hr < 0) {
        log.appendLine("autostart", "RegisterTask hr=0x{x:0>8}", .{@as(u32, @bitCast(hr))});
        return error.RegisterTaskFailed;
    }
}

/// 이 사용자 · 이 판의 작업을 지운다. 없으면 그냥 지나간다.
fn deleteTask() !void {
    var name_buf: [320]WCHAR = undefined;
    const name = try taskName(&name_buf);
    const uninit = try comInit();
    defer if (uninit) CoUninitialize();
    const folder = try rootFolder();
    defer _ = folder.vtbl.Release(folder);
    const b_name = try Bstr.init(name);
    defer b_name.deinit();
    _ = folder.vtbl.DeleteTask(folder, b_name.ptr, 0);
}

// --- Registry Run ---

/// `"<exe>" --autostart` 를 `Run` 값으로 쓴다. 공백이 든 경로도 안전하게 따옴표로 감싼다.
fn writeRunValue(exe: []const WCHAR) !void {
    var hkey: HKEY = null;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, RUN_KEY, 0, KEY_SET_VALUE, &hkey) != ERROR_SUCCESS) {
        return error.RegOpenKeyFailed;
    }
    defer _ = RegCloseKey(hkey);

    var buf: [MAX_PATH_W + 32]WCHAR = undefined;
    var w = Utf16Writer{ .buf = &buf };
    try w.raw(std.unicode.utf8ToUtf16LeStringLiteral("\""));
    try w.raw(exe);
    try w.raw(std.unicode.utf8ToUtf16LeStringLiteral("\" --autostart"));
    const len = w.len;
    if (len >= buf.len) return error.PathTooLong;
    buf[len] = 0;
    const cb_data: DWORD = @intCast((len + 1) * @sizeOf(WCHAR));
    if (RegSetValueExW(hkey, VALUE_NAME, 0, REG_SZ, @ptrCast(&buf), cb_data) != ERROR_SUCCESS) {
        return error.RegSetValueFailed;
    }
}

fn deleteRunValue() void {
    var hkey: HKEY = null;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, RUN_KEY, 0, KEY_SET_VALUE, &hkey) == ERROR_SUCCESS) {
        defer _ = RegCloseKey(hkey);
        _ = RegDeleteValueW(hkey, VALUE_NAME);
    }
}

// --- 도우미 ---

const Bstr = struct {
    ptr: BSTR,
    fn init(s: []const WCHAR) !Bstr {
        const p = SysAllocStringLen(s.ptr, @intCast(s.len));
        if (p == null) return error.OutOfMemory;
        return .{ .ptr = p };
    }
    fn deinit(self: Bstr) void {
        SysFreeString(self.ptr);
    }
};

const Utf16Writer = struct {
    buf: []WCHAR,
    len: usize = 0,

    fn raw(self: *Utf16Writer, s: []const WCHAR) !void {
        if (self.len + s.len > self.buf.len) return error.BufferTooSmall;
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }
    fn lit(self: *Utf16Writer, s: []const WCHAR) !void {
        return self.raw(s);
    }
    /// XML 본문용 — `&` `<` `>` 를 바꿔 쓴다 (경로 · 사용자 이름에 `&` 가 올 수 있다).
    fn xml(self: *Utf16Writer, s: []const WCHAR) !void {
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        for (s) |c| switch (c) {
            '&' => try self.raw(L("&amp;")),
            '<' => try self.raw(L("&lt;")),
            '>' => try self.raw(L("&gt;")),
            else => try self.raw(&.{c}),
        };
    }
    fn slice(self: *const Utf16Writer) []const WCHAR {
        return self.buf[0..self.len];
    }
};

test "buildXml escapes the path and keeps the user in both places" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var buf: [8192]WCHAR = undefined;
    const out = try buildXml(&buf, L("PC\\me"), L("C:\\A&B <x>\\tildaz.exe"));
    var u8buf: [16384]u8 = undefined;
    const n = try std.unicode.utf16LeToUtf8(&u8buf, out);
    const s = u8buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, s, "<Command>C:\\A&amp;B &lt;x&gt;\\tildaz.exe</Command>") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "<UserId>PC\\me</UserId>"));
    try std.testing.expect(std.mem.indexOf(u8, s, "<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "<Arguments>--autostart</Arguments>") != null);
}
