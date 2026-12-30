// AudioUnit/AudioToolbox shim for running Mac apps on iOS: route the macOS audio path
// (AudioObject HAL device enumeration + AUGraph output unit auou/def, auou/genr) to the
// iOS RemoteIO audio unit, and activate an AVAudioSession for playback. Keeps real
// AudioToolbox for AudioFile / AudioQueue and the rest via the shim's re-export.
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioToolbox/AudioUnit.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <string.h>
#include <stdarg.h>

static UInt32 ShimFCC(const char *s) {
    return ((UInt32)(unsigned char)s[0] << 24) | ((UInt32)(unsigned char)s[1] << 16)
         | ((UInt32)(unsigned char)s[2] << 8) | (UInt32)(unsigned char)s[3];
}
static void ShimALog(NSString *fmt, ...) {
    static int n;
    if (n++ > 40) return;
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"SHIM Audio %@", m);
}

// --- AVAudioSession activation without linking AVFoundation (dlopen + objc_msgSend).
static void ShimAudioSessionInit(void) {
    static dispatch_once_t once; static int ok;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        Class cls = NSClassFromString(@"AVAudioSession");
        if (!cls) { NSLog(@"SHIM Audio AVAudioSession class missing"); return; }
        id s = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("sharedInstance"));
        if (!s) return;
        NSError *err = nil;
        BOOL c = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(s, sel_registerName("setCategory:error:"),
                                                                    @"AVAudioSessionCategoryPlayback", &err);
        NSError *err2 = nil;
        BOOL a = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(s, sel_registerName("setActive:error:"), YES, &err2);
        ok = c && a;
        NSLog(@"SHIM Audio session category=%d active=%d (%@ / %@)", (int)c, (int)a, err ?: @"", err2 ?: @"");
    });
    (void)ok;
}

static const char *ShimSelName(UInt32 sel) {
    static char b[16][5]; static int i;
    char *p = b[i++ & 15];
    p[0] = sel >> 24; p[1] = sel >> 16; p[2] = sel >> 8; p[3] = sel; p[4] = 0;
    return p;
}

// --- AUGraph: rewrite the macOS output unit (auou/def, auou/genr) to iOS RemoteIO.
static OSStatus (*real_AUGraphAddNode)(AUGraph, const AudioComponentDescription *, AUNode *);
static OSStatus (*real_AUGraphOpen)(AUGraph);
static OSStatus (*real_AUGraphInitialize)(AUGraph);
static OSStatus (*real_AUGraphStart)(AUGraph);
static OSStatus (*real_AUGraphStop)(AUGraph);
static OSStatus (*real_AudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus (*real_AudioUnitSetParameter)(AudioUnit, AudioUnitParameterID, AudioUnitScope, AudioUnitElement, AudioUnitParameterValue, UInt32);

static void ShimLoadAudioProc(void **fp, const char *name) {
    if (*fp) return;
    void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
    *fp = dlsym(RTLD_NEXT, name);
    if (!*fp && h) *fp = dlsym(h, name);
    if (!*fp) NSLog(@"SHIM Audio real %s not found", name);
}

OSStatus AUGraphAddNode(AUGraph inGraph, const AudioComponentDescription *inDesc, AUNode *outNode) {
    ShimLoadAudioProc((void **)&real_AUGraphAddNode, "AUGraphAddNode");
    if (!real_AUGraphAddNode) return -50;
    AudioComponentDescription d = *inDesc;
    ShimALog(@"AUGraphAddNode type=%s sub=%s man=%s", ShimSelName(d.componentType),
             ShimSelName(d.componentSubType), ShimSelName(d.componentManufacturer));
    if (d.componentType == kAudioUnitType_Output && d.componentSubType != kAudioUnitSubType_RemoteIO) {
        ShimALog(@"mapping %s/%s -> auou/rioc", ShimSelName(d.componentType), ShimSelName(d.componentSubType));
        ShimAudioSessionInit();
        d.componentSubType = kAudioUnitSubType_RemoteIO;
        d.componentManufacturer = kAudioUnitManufacturer_Apple;
        d.componentFlags = 0; d.componentFlagsMask = 0;
    }
    return real_AUGraphAddNode(inGraph, &d, outNode);
}
static OSStatus (*real_AUGraphSetNodeInputCallback)(AUGraph, AUNode, UInt32, const AURenderCallbackStruct *);
static AURenderCallback gEngineRenderCB; static void *gEngineRenderRef;
static _Atomic long gRenderCalls; static _Atomic unsigned long gRenderFrames;
static OSStatus ShimRenderCallback(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                                   UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    long n = ++gRenderCalls; gRenderFrames += frames;
    if (n == 1) NSLog(@"SHIM Audio engine render callback first call bus=%u frames=%u", (unsigned)bus, (unsigned)frames);
    OSStatus r = gEngineRenderCB ? gEngineRenderCB(gEngineRenderRef, flags, ts, bus, frames, ioData) : -50;
    if (n == 200 || n == 1000 || n == 5000 || n == 20000) {
        float peak = 0; UInt32 bufs = 0, bytes = 0;
        if (ioData) { bufs = ioData->mNumberBuffers; for (UInt32 i = 0; i < bufs; i++) {
            const float *f = (const float *)ioData->mBuffers[i].mData; UInt32 cnt = ioData->mBuffers[i].mDataByteSize / 4;
            if (i == 0) bytes = ioData->mBuffers[i].mDataByteSize;
            for (UInt32 k = 0; k < cnt && k < 8192; k++) { float v = f[k] < 0 ? -f[k] : f[k]; if (v > peak) peak = v; } } }
        NSLog(@"SHIM Audio render cb #%ld frames=%u bufs=%u bytes=%u peak=%.4f status=%d", n, (unsigned)frames, (unsigned)bufs, (unsigned)bytes, peak, (int)r);
    }
    if (n >= 20000 && (n % 40000) == 0) NSLog(@"SHIM Audio render cb #%ld frames=%u peak-check ok", n, (unsigned)frames);
    if ((n % 256) == 0) {
        // Optional live stats: only when Documents/shim_audio_stats.txt already exists (test probe).
        NSString *sp = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_audio_stats.txt"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:sp]) {
            float pk = 0;
            if (ioData) for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
                const float *f = (const float *)ioData->mBuffers[i].mData; UInt32 cnt = ioData->mBuffers[i].mDataByteSize / 4;
                for (UInt32 k = 0; k < cnt && k < 8192; k++) { float v = f[k] < 0 ? -f[k] : f[k]; if (v > pk) pk = v; }
            }
            NSString *t = [NSString stringWithFormat:@"calls=%ld frames=%lu lastFrames=%u peak=%.5f", n, gRenderFrames, (unsigned)frames, pk];
            [t writeToFile:sp atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    return r;
}
OSStatus AUGraphSetNodeInputCallback(AUGraph g, AUNode node, UInt32 bus, const AURenderCallbackStruct *cb) {
    ShimLoadAudioProc((void **)&real_AUGraphSetNodeInputCallback, "AUGraphSetNodeInputCallback");
    if (!real_AUGraphSetNodeInputCallback) return -50;
    AURenderCallbackStruct w = *cb;
    gEngineRenderCB = cb->inputProc; gEngineRenderRef = cb->inputProcRefCon;
    w.inputProc = ShimRenderCallback; w.inputProcRefCon = NULL;
    OSStatus e = real_AUGraphSetNodeInputCallback(g, node, bus, &w);
    ShimALog(@"AUGraphSetNodeInputCallback bus=%u -> %d", (unsigned)bus, (int)e);
    return e;
}
OSStatus AUGraphOpen(AUGraph g) { ShimLoadAudioProc((void **)&real_AUGraphOpen, "AUGraphOpen"); OSStatus e = real_AUGraphOpen ? real_AUGraphOpen(g) : -50; ShimALog(@"AUGraphOpen -> %d", (int)e); return e; }
OSStatus AUGraphInitialize(AUGraph g) { ShimLoadAudioProc((void **)&real_AUGraphInitialize, "AUGraphInitialize"); ShimAudioSessionInit(); OSStatus e = real_AUGraphInitialize ? real_AUGraphInitialize(g) : -50; ShimALog(@"AUGraphInitialize -> %d", (int)e); return e; }
OSStatus AUGraphStart(AUGraph g) { ShimLoadAudioProc((void **)&real_AUGraphStart, "AUGraphStart"); ShimAudioSessionInit(); OSStatus e = real_AUGraphStart ? real_AUGraphStart(g) : -50; ShimALog(@"AUGraphStart -> %d", (int)e); return e; }
OSStatus AUGraphStop(AUGraph g) { ShimLoadAudioProc((void **)&real_AUGraphStop, "AUGraphStop"); OSStatus e = real_AUGraphStop ? real_AUGraphStop(g) : -50; ShimALog(@"AUGraphStop -> %d", (int)e); return e; }

OSStatus AudioUnitSetProperty(AudioUnit u, AudioUnitPropertyID prop, AudioUnitScope scope, AudioUnitElement elem,
                              const void *data, UInt32 size) {
    ShimLoadAudioProc((void **)&real_AudioUnitSetProperty, "AudioUnitSetProperty");
    if (prop == 2000 /* kAudioOutputUnitProperty_CurrentDevice */) {
        ShimALog(@"SetProperty CurrentDevice ignored (scope=%u elem=%u size=%u)", (unsigned)scope, (unsigned)elem, (unsigned)size);
        return noErr;
    }
    OSStatus e = real_AudioUnitSetProperty ? real_AudioUnitSetProperty(u, prop, scope, elem, data, size) : -50;
    if (prop == kAudioUnitProperty_StreamFormat) {
        const AudioStreamBasicDescription *a = (const AudioStreamBasicDescription *)data;
        ShimALog(@"SetProperty StreamFormat scope=%u elem=%u rate=%.0f ch=%u bytes/frame=%u flags=0x%x -> %d",
                 (unsigned)scope, (unsigned)elem, a ? a->mSampleRate : 0, a ? (unsigned)a->mChannelsPerFrame : 0,
                 a ? (unsigned)a->mBytesPerFrame : 0, a ? (unsigned)a->mFormatFlags : 0, (int)e);
    } else if (e) {
        ShimALog(@"SetProperty prop=%s(%u) scope=%u elem=%u size=%u -> %d", ShimSelName(prop), (unsigned)prop, (unsigned)scope, (unsigned)elem, (unsigned)size, (int)e);
    }
    return e;
}
OSStatus AudioUnitSetParameter(AudioUnit u, AudioUnitParameterID p, AudioUnitScope s, AudioUnitElement el,
                               AudioUnitParameterValue v, UInt32 frames) {
    ShimLoadAudioProc((void **)&real_AudioUnitSetParameter, "AudioUnitSetParameter");
    OSStatus e = real_AudioUnitSetParameter ? real_AudioUnitSetParameter(u, p, s, el, v, frames) : -50;
    static int n; if (n++ < 6) ShimALog(@"SetParameter %s val=%.2f -> %d", ShimSelName(p), v, (int)e);
    return e;
}

__attribute__((constructor)) static void ShimAudioInit(void) {
    NSLog(@"SHIM Audio shim loaded (HAL fake device + auou->RemoteIO)");
}
