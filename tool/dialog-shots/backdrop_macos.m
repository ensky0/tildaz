// #872 — 다이얼로그 캡처용 중립 배경. 화면 전체를 덮는 밝은 회색 창이다.
// 클릭은 통과시키고 포커스를 받지 않는다. 떠 있는 창 (`NSFloatingWindowLevel`) 높이라 보통 창은 가리고
// 다이얼로그 (modal panel) 는 그 위에 뜬다. `dialog-shots_macos.sh` 가 찍는 순간에만 띄운다.
#import <Cocoa/Cocoa.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSRect f = [[NSScreen mainScreen] frame];
        NSWindow *w = [[NSWindow alloc] initWithContentRect:f styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        w.backgroundColor = [NSColor colorWithSRGBRed:0.93 green:0.93 blue:0.93 alpha:1];
        w.level = argc > 1 ? atoi(argv[1]) : NSFloatingWindowLevel;
        w.ignoresMouseEvents = YES;
        w.collectionBehavior = NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        [w orderFrontRegardless];
        [NSApp run];
    }
    return 0;
}
