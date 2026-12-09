//! #902 — macOS launcher 가 worker 를 LaunchServices 로 띄운다.
//!
//! `posix_spawn` 으로 띄우면 macOS 는 worker 의 권한 (입력 모니터링 · 기기 제어) 을
//! **책임 프로세스 = launcher** 의 것으로 따진다. launcher 는 worker 가 lock 을 잡자마자
//! 끝나므로, worker 의 첫 권한 요청이 launcher 가 사라진 뒤에 닿으면 tccd 가 책임 프로세스를
//! 만들지 못해 실패한다 (`failed to construct a process for the responsible audit token`,
//! 또는 `Refusing … due to security policy`). 앱은 그 `false` 를 계속 보고 권한 안내를 띄운다.
//! 새로 설치한 직후에 잘 생기고 평소에도 가끔 생겼다 (#902 실측).
//!
//! `NSWorkspace openApplicationAtURL:configuration:completionHandler:` 로 띄우면 worker 는
//! 사용자가 `open` 으로 띄운 앱과 같이 자기 자신의 책임 프로세스가 된다. 자동 실행 plist 가
//! `open -a` 를 부르는 것 (#442) 과 같은 길이다.
//!
//! 결과는 기다리지 않는다 (`completionHandler` nil — 헤더가 nullable 로 적는다). 실패하면
//! launcher 의 `waitUntilRunning` 이 기동 실패로 잡는다.

const std = @import("std");
const objc = @import("macos_objc.zig");

extern fn objc_autoreleasePoolPush() ?*anyopaque;
extern fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

pub const Error = error{ NotInAppBundle, LaunchFailed };

/// 지금 실행 파일이 `.app` 번들 안에 있으면 그 번들을 새 instance 로 띄운다.
/// 번들 밖 (빌드 폴더의 맨 바이너리 등) 이면 `error.NotInAppBundle` — 호출자가 spawn 으로 띄운다.
/// `args` 는 실행 파일 경로를 뺀 인자다 (시스템이 첫 인자로 경로를 넣는다).
/// `environ` 은 `"KEY=VALUE"` 목록이다. 넘기지 않으면 launcher 가 받은 환경이 worker 에 닿지 않는다.
pub fn launch(args: []const []const u8, environ: []const [*:0]const u8) Error!void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);

    const send0 = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    const sendCls = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const sendBool = objc.objcSend(fn (objc.id, objc.SEL, bool) callconv(.c) void);
    const sendId = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) void);
    const sendId2 = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id) callconv(.c) void);
    const sendHas = objc.objcSend(fn (objc.id, objc.SEL, objc.id) callconv(.c) bool);

    const bundle = sendCls(objc.getClass("NSBundle"), objc.sel("mainBundle")) orelse return error.NotInAppBundle;
    if (send0(bundle, objc.sel("bundleIdentifier")) == null) return error.NotInAppBundle;
    const bundle_path = send0(bundle, objc.sel("bundlePath")) orelse return error.NotInAppBundle;
    if (!sendHas(bundle_path, objc.sel("hasSuffix:"), objc.nsString(".app"))) return error.NotInAppBundle;
    const url = send0(bundle, objc.sel("bundleURL")) orelse return error.NotInAppBundle;

    const arg_list = sendCls(objc.getClass("NSMutableArray"), objc.sel("array")) orelse return error.LaunchFailed;
    for (args) |arg| sendId(arg_list, objc.sel("addObject:"), nsStringFromSlice(arg) orelse return error.LaunchFailed);

    const env = sendCls(objc.getClass("NSMutableDictionary"), objc.sel("dictionary")) orelse return error.LaunchFailed;
    for (environ) |entry_z| {
        const entry = std.mem.sliceTo(entry_z, 0);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        const key = nsStringFromSlice(entry[0..eq]) orelse continue;
        const value = nsStringFromSlice(entry[eq + 1 ..]) orelse continue;
        sendId2(env, objc.sel("setObject:forKey:"), value, key);
    }

    const config = sendCls(objc.getClass("NSWorkspaceOpenConfiguration"), objc.sel("configuration")) orelse return error.LaunchFailed;
    sendBool(config, objc.sel("setCreatesNewApplicationInstance:"), true);
    // spawn 때와 같이 띄우기만 한다 — 창을 보일지 · 앞으로 올지는 worker 가 정한다
    // (`auto_start_hidden` 으로 숨긴 채 시작하는 경우가 있다).
    sendBool(config, objc.sel("setActivates:"), false);
    sendBool(config, objc.sel("setAddsToRecentItems:"), false);
    sendBool(config, objc.sel("setPromptsUserIfNeeded:"), false);
    sendId(config, objc.sel("setArguments:"), arg_list);
    sendId(config, objc.sel("setEnvironment:"), env);

    const workspace = sendCls(objc.getClass("NSWorkspace"), objc.sel("sharedWorkspace")) orelse return error.LaunchFailed;
    const open = objc.objcSend(fn (objc.id, objc.SEL, objc.id, objc.id, ?*anyopaque) callconv(.c) void);
    open(workspace, objc.sel("openApplicationAtURL:configuration:completionHandler:"), url, config, null);
}

/// `[]const u8` → autoreleased NSString (UTF-8). `dialog/macos.zig` 의 같은 이름 함수와 같다.
fn nsStringFromSlice(s: []const u8) objc.id {
    const alloc = objc.objcSend(fn (objc.Class, objc.SEL) callconv(.c) objc.id);
    const raw = alloc(objc.getClass("NSString"), objc.sel("alloc")) orelse return null;
    const initBytes = objc.objcSend(fn (objc.id, objc.SEL, [*]const u8, usize, usize) callconv(.c) objc.id);
    const value = initBytes(raw, objc.sel("initWithBytes:length:encoding:"), s.ptr, s.len, 4) orelse return null; // NSUTF8StringEncoding
    const autorelease = objc.objcSend(fn (objc.id, objc.SEL) callconv(.c) objc.id);
    return autorelease(value, objc.sel("autorelease"));
}
