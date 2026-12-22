#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>

@interface AppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    NSLog(@"MINI didFinishLaunching");
    NSRect frame = NSMakeRect(0, 0, 800, 600);
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    win.title = @"Mini Mac Test";
    NSView *content = win.contentView;
    content.wantsLayer = YES;
    content.layer.backgroundColor = CGColorCreateSRGB(0.07, 0.42, 0.85, 1.0);
    [win makeKeyAndOrderFront:nil];
    NSLog(@"MINI window shown");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CATextLayer *t = [CATextLayer layer];
        t.string = @"macOS app -> iPad (built on Linux)";
        t.fontSize = 44;
        t.foregroundColor = CGColorCreateSRGB(1.0, 1.0, 1.0, 1.0);
        t.alignmentMode = kCAAlignmentCenter;
        t.contentsScale = 2.0;
        t.frame = CGRectMake(40, 260, 1500, 80);
        [content.layer addSublayer:t];
        NSLog(@"MINI text layer added");
    });
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *d = [AppDelegate new];
        [app setDelegate:d];
        [app run];
    }
}
