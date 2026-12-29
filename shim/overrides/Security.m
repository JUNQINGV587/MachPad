// Security on iOS: log code-signing queries Mac games make about themselves and their
// libraries, then forward to the real iOS Security framework (results unchanged).
#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <Security/Security.h>

typedef struct __SecCode *SecStaticCodeRef, *SecCodeRef;
typedef struct __SecRequirement *SecRequirementRef;

static void *Real(const char *name) {
    static void *h;
    if (!h) h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    return dlsym(h, name);
}

__attribute__((visibility("default")))
OSStatus SecStaticCodeCreateWithPath(CFURLRef path, uint32_t flags, SecStaticCodeRef *code) {
    OSStatus r = ((OSStatus (*)(CFURLRef, uint32_t, SecStaticCodeRef *))Real("SecStaticCodeCreateWithPath"))(path, flags, code);
    SHIMLog(@"SHIM Sec StaticCodeCreateWithPath %@ -> %d", ((__bridge NSURL *)path).path, (int)r);
    return r;
}

__attribute__((visibility("default")))
OSStatus SecStaticCodeCheckValidity(SecStaticCodeRef code, uint32_t flags, SecRequirementRef req) {
    OSStatus r = ((OSStatus (*)(SecStaticCodeRef, uint32_t, SecRequirementRef))Real("SecStaticCodeCheckValidity"))(code, flags, req);
    SHIMLog(@"SHIM Sec StaticCodeCheckValidity flags=%u -> %d", flags, (int)r);
    return r;
}

__attribute__((visibility("default")))
OSStatus SecCodeCopySelf(uint32_t flags, SecCodeRef *self) {
    OSStatus r = ((OSStatus (*)(uint32_t, SecCodeRef *))Real("SecCodeCopySelf"))(flags, self);
    SHIMLog(@"SHIM Sec CodeCopySelf -> %d", (int)r);
    return r;
}

__attribute__((visibility("default")))
OSStatus SecCodeCopySigningInformation(SecStaticCodeRef code, uint32_t flags, CFDictionaryRef *info) {
    OSStatus r = ((OSStatus (*)(SecStaticCodeRef, uint32_t, CFDictionaryRef *))Real("SecCodeCopySigningInformation"))(code, flags, info);
    NSDictionary *d = info ? (__bridge NSDictionary *)*info : nil;
    SHIMLog(@"SHIM Sec CodeCopySigningInformation flags=%u -> %d team=%@ id=%@", flags, (int)r, d[@"teamid"], d[@"identifier"]);
    return r;
}

// Coherent's LicenseVerifier imports its embedded DER public key with SecItemImport,
// which exists only on macOS. On iOS, create the SecKey directly (SecKeyCreateWithData
// accepts x509 SubjectPublicKeyInfo for RSA public keys) and return it in a CFArray.
typedef uint32_t ShimSecExternalFormat;
typedef uint32_t ShimSecExternalItemType;
typedef uint32_t ShimSecItemImportExportFlags;
typedef struct __SecKeychain *ShimSecKeychainRef;

__attribute__((visibility("default")))
OSStatus SecItemImport(CFDataRef importedData,
                       CFStringRef fileNameOrExtension,
                       ShimSecExternalFormat *inputFormat,
                       ShimSecExternalItemType *itemType,
                       ShimSecItemImportExportFlags flags,
                       const void *keyParams,
                       ShimSecKeychainRef importKeychain,
                       CFArrayRef *outItems) {
    (void)fileNameOrExtension; (void)inputFormat; (void)itemType;
    (void)flags; (void)keyParams; (void)importKeychain;
    if (outItems) *outItems = NULL;
    if (!importedData || !outItems) return errSecParam;

    CFErrorRef err = NULL;
    SecKeyRef key = SecKeyCreateWithData(importedData,
        (__bridge CFDictionaryRef)@{
            (id)kSecAttrKeyType: (id)kSecAttrKeyTypeRSA,
            (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
        }, &err);
    if (err) {
        SHIMLog(@"SHIM Sec SecItemImport create key failed: %@", CFBridgingRelease(err));
    }
    if (!key) return errSecDecode;
    *outItems = CFArrayCreate(kCFAllocatorDefault, (const void **)&key, 1, &kCFTypeArrayCallBacks);
    CFRelease(key);
    SHIMLog(@"SHIM Sec SecItemImport -> key imported");
    return errSecSuccess;
}

// The macOS Security transform API was removed from iOS. Coherent's LicenseVerifier
// verifies an RSA/PKCS#1/SHA-256 signature through SecVerifyTransformCreate +
// SecTransformSetAttribute + SecTransformExecute; implement that small subset.
const CFStringRef kSecPaddingKey = CFSTR("Padding");
const CFStringRef kSecPaddingPKCS1Key = CFSTR("PKCS1");
const CFStringRef kSecInputIsAttributeName = CFSTR("InputIs");
const CFStringRef kSecInputIsDigest = CFSTR("Digest");
const CFStringRef kSecTransformInputAttributeName = CFSTR("TransformInput");
const CFStringRef kSecDigestTypeAttribute = CFSTR("DigestType");
const CFStringRef kSecDigestSHA2 = CFSTR("SHA2");
const CFStringRef kSecDigestLengthAttribute = CFSTR("DigestLength");

typedef struct __SecTransform *ShimSecTransformRef;

__attribute__((visibility("default")))
ShimSecTransformRef SecVerifyTransformCreate(SecKeyRef key, CFDataRef signature, CFErrorRef *error) {
    if (error) *error = NULL;
    if (!key || !signature) return NULL;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"key"] = (__bridge id)key;
    d[@"signature"] = (__bridge id)signature;
    SHIMLog(@"SHIM Sec SecVerifyTransformCreate");
    return (ShimSecTransformRef)CFBridgingRetain(d);
}

__attribute__((visibility("default")))
Boolean SecTransformSetAttribute(ShimSecTransformRef transform, CFStringRef key, CFTypeRef value, CFErrorRef *error) {
    if (error) *error = NULL;
    if (!transform || !key) return false;
    NSMutableDictionary *d = (__bridge NSMutableDictionary *)transform;
    if (key == kSecTransformInputAttributeName) {
        d[@"input"] = (__bridge id)value;
    } else if (key == kSecPaddingKey) {
        d[@"padding"] = (__bridge id)value;
    } else if (key == kSecInputIsAttributeName) {
        d[@"inputIs"] = (__bridge id)value;
    } else if (key == kSecDigestTypeAttribute) {
        d[@"digestType"] = (__bridge id)value;
    } else if (key == kSecDigestLengthAttribute) {
        d[@"digestLength"] = (__bridge id)value;
    }
    return true;
}

__attribute__((visibility("default")))
CFTypeRef SecTransformExecute(ShimSecTransformRef transform, CFErrorRef *error) {
    if (error) *error = NULL;
    if (!transform) return (CFTypeRef)kCFBooleanFalse;
    NSMutableDictionary *d = (__bridge NSMutableDictionary *)transform;
    SecKeyRef key = (__bridge SecKeyRef)d[@"key"];
    CFDataRef signature = (__bridge CFDataRef)d[@"signature"];
    CFDataRef input = (__bridge CFDataRef)d[@"input"];
    if (!key || !signature || !input) {
        SHIMLog(@"SHIM Sec SecTransformExecute missing key/signature/input");
        return (CFTypeRef)kCFBooleanFalse;
    }
    CFErrorRef err = NULL;
    Boolean ok = SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256,
                                       input, signature, &err);
    if (err) {
        SHIMLog(@"SHIM Sec SecTransformExecute verify error: %@", err);
        if (error) *error = err; else CFRelease(err);
    }
    SHIMLog(@"SHIM Sec SecTransformExecute -> %d", ok);
    return ok ? (CFTypeRef)kCFBooleanTrue : (CFTypeRef)kCFBooleanFalse;
}
