#pragma once
#import <Foundation/Foundation.h>

// SHIM debug logging is OFF by default. Create <app home>/Documents/shim_debug.txt to turn
// the verbose SHIM log lines on (re-checked at most once a second), delete it to silence them.
// Every shim override must log through SHIMLog (not NSLog) so the rule holds for every game.
static inline BOOL ShimDebugLog(void) {
    static CFAbsoluteTime last; static BOOL on;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last > 1.0) {
        last = now;
        on = [[NSFileManager defaultManager] fileExistsAtPath:
              [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_debug.txt"]];
    }
    return on;
}

#define SHIMLog(fmt, ...) do { if (ShimDebugLog()) NSLog(fmt, ##__VA_ARGS__); } while (0)
