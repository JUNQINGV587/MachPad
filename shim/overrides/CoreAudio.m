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

// --- AudioObject (CoreAudio HAL) state: one fake built-in output device. macOS-only API
// surface (not declared in the iOS SDK headers), so declare the ABI locally.
typedef struct { UInt32 mSelector; UInt32 mScope; UInt32 mElement; } ShimAOAddress;
typedef UInt32 ShimAudioObjectID;
typedef UInt32 ShimAudioDeviceID;
typedef UInt32 ShimAudioStreamID;
typedef void (*ShimAOListenerProc)(ShimAudioObjectID, UInt32, const ShimAOAddress *, void *);

#define SHIM_OBJ_SYSTEM   1
#define SHIM_FAKE_DEVICE  0x100
#define SHIM_FAKE_STREAM  0x200
#define SHIM_ERR_UNKNOWN  ((OSStatus)0x77686F3F)   // 'who?'
#define SHIM_ERR_BADOBJ   ((OSStatus)0x216F626A)   // '!obj'

static const char *ShimSelName(UInt32 sel) {
    static char b[8][5]; static int i;
    char *p = b[i++ & 7];
    p[0] = sel >> 24; p[1] = sel >> 16; p[2] = sel >> 8; p[3] = sel; p[4] = 0;
    return p;
}

static void ShimFillASBD(AudioStreamBasicDescription *a, UInt32 channels) {
    memset(a, 0, sizeof *a);
    a->mSampleRate = 48000;
    a->mFormatID = kAudioFormatLinearPCM;
    a->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    a->mBytesPerPacket = channels * 4; a->mFramesPerPacket = 1;
    a->mBytesPerFrame = channels * 4; a->mChannelsPerFrame = channels; a->mBitsPerChannel = 32;
}

static OSStatus ShimHALGetDataSize(ShimAudioObjectID obj, const ShimAOAddress *addr,
                                   UInt32 *outSize) {
    if (!addr || !outSize) return SHIM_ERR_UNKNOWN;
    UInt32 sel = addr->mSelector;
    if (obj == SHIM_OBJ_SYSTEM) {
        if (sel == ShimFCC("dev#") || sel == ShimFCC("dOut") || sel == ShimFCC("sOut")
            || sel == ShimFCC("dIn ") || sel == ShimFCC("uidd")) { *outSize = sizeof(ShimAudioDeviceID); return noErr; }
        *outSize = 0; return SHIM_ERR_UNKNOWN;
    }
    if (obj == SHIM_FAKE_DEVICE) {
        if (sel == ShimFCC("stm#")) { *outSize = (addr->mScope == ShimFCC("inp")) ? 0 : sizeof(ShimAudioStreamID); return noErr; }
        if (sel == ShimFCC("slay")) { *outSize = sizeof(AudioBufferList) + sizeof(AudioBuffer); return noErr; }
        if (sel == ShimFCC("lnam") || sel == ShimFCC("uid ") || sel == ShimFCC("manu")
            || sel == ShimFCC("muid")) { *outSize = sizeof(CFStringRef); return noErr; }
        if (sel == ShimFCC("name") || sel == ShimFCC("makr")) { *outSize = 64; return noErr; }
        if (sel == ShimFCC("nsrt")) { *outSize = sizeof(Float64); return noErr; }
        if (sel == ShimFCC("nsr#") || sel == ShimFCC("bsz#")) { *outSize = sizeof(AudioValueRange); return noErr; }
        if (sel == ShimFCC("bsiz") || sel == ShimFCC("tran") || sel == ShimFCC("livn")
            || sel == ShimFCC("goin") || sel == ShimFCC("gone") || sel == ShimFCC("dflt") || sel == ShimFCC("sflt")
            || sel == ShimFCC("saft") || sel == ShimFCC("ltnc") || sel == ShimFCC("ztsm")
            || sel == ShimFCC("clkd") || sel == ShimFCC("cstb")) { *outSize = sizeof(UInt32); return noErr; }
        if (sel == ShimFCC("srnd")) { *outSize = sizeof(AudioChannelLayout); return noErr; }
        if (sel == ShimFCC("dch2")) { *outSize = 2 * sizeof(UInt32); return noErr; }
        *outSize = 0; return SHIM_ERR_UNKNOWN;
    }
    if (obj == SHIM_FAKE_STREAM) {
        if (sel == ShimFCC("sfmt") || sel == ShimFCC("pftm")) { *outSize = sizeof(AudioStreamBasicDescription); return noErr; }
        *outSize = sizeof(UInt32); return noErr;
    }
    return SHIM_ERR_BADOBJ;
}

static OSStatus ShimHALGetData(ShimAudioObjectID obj, const ShimAOAddress *addr,
                               UInt32 *ioSize, void *out) {
    if (!addr || !ioSize || !out) return SHIM_ERR_UNKNOWN;
    UInt32 sel = addr->mSelector;
    UInt32 want = 0;
    OSStatus e = ShimHALGetDataSize(obj, addr, &want);
    if (e) { *ioSize = 0; return e; }
    if (*ioSize < want) { *ioSize = want; return ShimFCC("!siz"); }  // kAudioHardwareBadPropertySizeError
    *ioSize = want;
    memset(out, 0, want);
    if (obj == SHIM_OBJ_SYSTEM) {
        if (sel == ShimFCC("dev#")) { *(ShimAudioDeviceID *)out = SHIM_FAKE_DEVICE; return noErr; }
        if (sel == ShimFCC("dOut") || sel == ShimFCC("sOut") || sel == ShimFCC("dIn ")) { *(ShimAudioDeviceID *)out = (sel == ShimFCC("dIn ")) ? 0 : SHIM_FAKE_DEVICE; return noErr; }
        if (sel == ShimFCC("uidd")) { *(ShimAudioDeviceID *)out = SHIM_FAKE_DEVICE; return noErr; }
    }
    if (obj == SHIM_FAKE_DEVICE) {
        BOOL outScope = (addr->mScope != ShimFCC("inp"));
        if (sel == ShimFCC("stm#")) { if (outScope) *(ShimAudioStreamID *)out = SHIM_FAKE_STREAM; return noErr; }
        if (sel == ShimFCC("slay")) {
            AudioBufferList *bl = (AudioBufferList *)out;
            bl->mNumberBuffers = 1;
            bl->mBuffers[0].mNumberChannels = outScope ? 2 : 0;
            bl->mBuffers[0].mDataByteSize = 0; bl->mBuffers[0].mData = NULL;
            return noErr;
        }
        if (sel == ShimFCC("lnam") || sel == ShimFCC("uid ") || sel == ShimFCC("manu") || sel == ShimFCC("muid")) {
            NSString *v = (sel == ShimFCC("lnam")) ? @"iPad Speaker"
                        : (sel == ShimFCC("uid ")) ? @"shim-ipad-speaker"
                        : (sel == ShimFCC("manu")) ? @"Apple Inc." : @"shim-ipad-speaker";
            *(CFStringRef *)out = (CFStringRef)CFBridgingRetain(v);
            return noErr;
        }
        if (sel == ShimFCC("name")) { strlcpy((char *)out, "iPad Speaker", want); return noErr; }
        if (sel == ShimFCC("makr")) { strlcpy((char *)out, "Apple Inc.", want); return noErr; }
        if (sel == ShimFCC("nsrt")) { *(Float64 *)out = 48000.0; return noErr; }
        if (sel == ShimFCC("nsr#")) { AudioValueRange *r = out; r->mMinimum = 48000.0; r->mMaximum = 48000.0; return noErr; }
        if (sel == ShimFCC("bsiz")) { *(UInt32 *)out = 512; return noErr; }
        if (sel == ShimFCC("bsz#")) { AudioValueRange *r = out; r->mMinimum = 64; r->mMaximum = 4096; return noErr; }
        if (sel == ShimFCC("tran")) { *(UInt32 *)out = ShimFCC("bltn"); return noErr; }
        if (sel == ShimFCC("livn") || sel == ShimFCC("goin") || sel == ShimFCC("dflt") || sel == ShimFCC("sflt") || sel == ShimFCC("cstb")) { *(UInt32 *)out = 1; return noErr; }
        if (sel == ShimFCC("gone") || sel == ShimFCC("saft") || sel == ShimFCC("ltnc") || sel == ShimFCC("clkd")) { *(UInt32 *)out = 0; return noErr; }
        if (sel == ShimFCC("ztsm")) { *(UInt32 *)out = 512; return noErr; }
        if (sel == ShimFCC("srnd")) { AudioChannelLayout *l = (AudioChannelLayout *)out; l->mChannelLayoutTag = kAudioChannelLayoutTag_Stereo; l->mChannelBitmap = 0; l->mNumberChannelDescriptions = 0; return noErr; }
        if (sel == ShimFCC("dch2")) { UInt32 *c = (UInt32 *)out; c[0] = 1; c[1] = 2; return noErr; }
    }
    if (obj == SHIM_FAKE_STREAM) {
        if (sel == ShimFCC("sfmt") || sel == ShimFCC("pftm")) { ShimFillASBD((AudioStreamBasicDescription *)out, 2); return noErr; }
        if (sel == ShimFCC("sdir")) { *(UInt32 *)out = 1; return noErr; }
        if (sel == ShimFCC("sact")) { *(UInt32 *)out = 1; return noErr; }
        if (sel == ShimFCC("schn")) { *(UInt32 *)out = 1; return noErr; }
        if (sel == ShimFCC("term")) { *(UInt32 *)out = ShimFCC("spkr"); return noErr; }
    }
    return noErr;
}

OSStatus AudioObjectGetPropertyDataSize(ShimAudioObjectID inObjectID, const ShimAOAddress *inAddress,
                                        UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    OSStatus e = ShimHALGetDataSize(inObjectID, inAddress, outDataSize);
    if (e) ShimALog(@"HAL size obj=%u sel=%s scope=%s -> %d", (unsigned)inObjectID,
                    inAddress ? ShimSelName(inAddress->mSelector) : "?", inAddress ? ShimSelName(inAddress->mScope) : "?", (int)e);
    return e;
}

OSStatus AudioObjectGetPropertyData(ShimAudioObjectID inObjectID, const ShimAOAddress *inAddress,
                                    UInt32 inQualifierDataSize, const void *inQualifierData,
                                    UInt32 *ioDataSize, void *outData) {
    (void)inQualifierDataSize; (void)inQualifierData;
    OSStatus e = ShimHALGetData(inObjectID, inAddress, ioDataSize, outData);
    if (e) ShimALog(@"HAL get obj=%u sel=%s scope=%s -> %d", (unsigned)inObjectID,
                    inAddress ? ShimSelName(inAddress->mSelector) : "?", inAddress ? ShimSelName(inAddress->mScope) : "?", (int)e);
    return e;
}

OSStatus AudioObjectSetPropertyData(ShimAudioObjectID inObjectID, const ShimAOAddress *inAddress,
                                    UInt32 inQualifierDataSize, const void *inQualifierData,
                                    UInt32 inDataSize, const void *inData) {
    (void)inObjectID; (void)inQualifierDataSize; (void)inQualifierData; (void)inDataSize; (void)inData;
    ShimALog(@"HAL set sel=%s scope=%s (ignored)", inAddress ? ShimSelName(inAddress->mSelector) : "?",
             inAddress ? ShimSelName(inAddress->mScope) : "?");
    return noErr;
}
OSStatus AudioObjectAddPropertyListener(ShimAudioObjectID inObjectID, const ShimAOAddress *inAddress,
                                        ShimAOListenerProc inListener, void *inClientData) {
    (void)inObjectID; (void)inListener; (void)inClientData;
    ShimALog(@"HAL addListener sel=%s (ignored)", inAddress ? ShimSelName(inAddress->mSelector) : "?");
    return noErr;
}
OSStatus AudioObjectRemovePropertyListener(ShimAudioObjectID inObjectID, const ShimAOAddress *inAddress,
                                           ShimAOListenerProc inListener, void *inClientData) {
    (void)inObjectID; (void)inAddress; (void)inListener; (void)inClientData;
    return noErr;
}


__attribute__((constructor)) static void ShimCoreAudioInit(void) {
    NSLog(@"SHIM Audio CoreAudio HAL shim loaded (fake device)");
}
