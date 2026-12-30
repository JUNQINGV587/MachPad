// libcurl: a small libcurl surface on top of NSURLSession, for converted apps.
//
// The macOS libcurl is absent on iOS. Converted apps whose engine links libcurl (HTTP
// clients for telemetry, cloud sync, webhooks) get this shim instead. It implements the
// easy/multi/slist API subset the engine imports on top of NSURLSession, so requests are
// actually performed when the app is allowed to use the network. Whether the network is
// allowed is a packaging decision, not a shim decision: the converter writes
// SHIMBlockNetwork=not --allow-network into Info.plist (default: block). With the block on,
// the global ShimBlockProtocol (AppKit_RuntimeHooks.m) fails every NSURLSession load, and
// transfers here degrade to CURLE_COULDNT_CONNECT exactly like the old offline stub.
//
// Design notes:
// - One ephemeral NSURLSession per perform, with its own delegate queue, so handles are
//   safe to drive in parallel from several threads; only logging is globally locked.
// - curl_easy_perform blocks the caller on a semaphore while the completion handler runs
//   on the session queue. The caller is never a session thread, so this is deadlock-free
//   even when the caller is the main thread (the engine runs its work on fibers of the
//   main thread). A safety cap bounds the wait when the app sets no timeout, so a stalled
//   socket cannot pin the calling thread forever.
// - TLS: certificate and hostname verification are on by default (NSURLSession default).
//   CURLOPT_SSL_VERIFYPEER=0 accepts any server trust, like curl -k.
// - Callbacks: body and response headers go through WRITEFUNCTION/HEADERFUNCTION with curl
//   semantics (the write callback must consume every byte or the transfer fails with
//   CURLE_WRITE_ERROR).
// - Nothing sensitive is ever logged: no full URLs, no headers, no bodies, no credentials.
//   Debug logging prints host, status, byte counts and error codes only.
#import "shimlog.h"
#import <Foundation/Foundation.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>

// --- curl ABI constants (values from the public curl.h, kept as literals so this file
// --- does not depend on a header that may be absent on the build host) ---
enum {
  CURLE_OK = 0, CURLE_UNSUPPORTED_PROTOCOL = 1, CURLE_FAILED_INIT = 2,
  CURLE_URL_MALFORMAT = 3, CURLE_COULDNT_RESOLVE_PROXY = 5,
  CURLE_COULDNT_RESOLVE_HOST = 6, CURLE_COULDNT_CONNECT = 7,
  CURLE_WRITE_ERROR = 23, CURLE_OUT_OF_MEMORY = 27, CURLE_OPERATION_TIMEDOUT = 28,
  CURLE_SSL_CONNECT_ERROR = 35, CURLE_TOO_MANY_REDIRECTS = 47,
  CURLE_ABORTED_BY_CALLBACK = 42, CURLE_UNKNOWN_OPTION = 48,
};
enum { CURLMSG_DONE = 1 };
#define EXPORT __attribute__((visibility("default")))

// CURLOPT numbers (public curl.h).
enum {
  CURLOPT_PORT = 3, CURLOPT_TIMEOUT = 13, CURLOPT_INFILESIZE = 14,
  CURLOPT_VERBOSE = 41, CURLOPT_NOBODY = 44, CURLOPT_UPLOAD = 46,
  CURLOPT_POST = 47, CURLOPT_NETRC = 51, CURLOPT_FOLLOWLOCATION = 52,
  CURLOPT_MAXREDIRS = 68, CURLOPT_AUTOREFERER = 58, CURLOPT_SSL_VERIFYPEER = 64,
  CURLOPT_FRESH_CONNECT = 74, CURLOPT_FORBID_REUSE = 75, CURLOPT_CONNECTTIMEOUT = 78,
  CURLOPT_HTTPGET = 80, CURLOPT_SSL_VERIFYHOST = 81, CURLOPT_HTTP_VERSION = 84,
  CURLOPT_COOKIESESSION = 96, CURLOPT_NOSIGNAL = 99, CURLOPT_DNS_CACHE_TIMEOUT = 92,
  CURLOPT_PROXYTYPE = 101, CURLOPT_PROXYPORT = 59, CURLOPT_SSLVERSION = 32,
  CURLOPT_HTTPAUTH = 107, CURLOPT_USE_SSL = 119, CURLOPT_FTPSSLAUTH = 129,
  CURLOPT_SSH_AUTH_TYPES = 151, CURLOPT_TIMEOUT_MS = 155, CURLOPT_CONNECTTIMEOUT_MS = 156,
  CURLOPT_HTTP_TRANSFER_DECODING = 157, CURLOPT_HTTP_CONTENT_DECODING = 158,
  CURLOPT_ACCEPTTIMEOUT_MS = 212, CURLOPT_PIPEWAIT = 237, CURLOPT_SUPPRESS_CONNECT_HEADERS = 265,
  CURLOPT_CRLF = 27,
  CURLOPT_WRITEDATA = 10001, CURLOPT_URL = 10002, CURLOPT_PROXY = 10004,
  CURLOPT_PROXYUSERPWD = 10006, CURLOPT_READDATA = 10009, CURLOPT_ERRORBUFFER = 10010,
  CURLOPT_POSTFIELDS = 10015, CURLOPT_FTPPORT = 10017, CURLOPT_USERAGENT = 10018,
  CURLOPT_HEADERDATA = 10029,
  CURLOPT_HTTPHEADER = 10023, CURLOPT_KEYPASSWD = 10026, CURLOPT_COOKIEFILE = 10031,
  CURLOPT_CAINFO = 10065, CURLOPT_CAPATH = 10097, CURLOPT_COOKIELIST = 10135,
  CURLOPT_COPYPOSTFIELDS = 10165, CURLOPT_MAIL_FROM = 10186, CURLOPT_MAIL_RCPT = 10187,
  CURLOPT_POSTFIELDSIZE = 60, CURLOPT_POSTFIELDSIZE_LARGE = 30120, CURLOPT_INFILESIZE_LARGE = 30115,
  CURLOPT_WRITEFUNCTION = 20011, CURLOPT_READFUNCTION = 20012, CURLOPT_HEADERFUNCTION = 20079,
  CURLOPT_SSL_CTX_FUNCTION = 20108,
};
// CURLINFO numbers.
enum {
  CURLINFO_EFFECTIVE_URL = 0x100001, CURLINFO_CONTENT_TYPE = 0x100012,
  CURLINFO_REDIRECT_URL = 0x10001f, CURLINFO_PRIMARY_IP = 0x100020, CURLINFO_LOCAL_IP = 0x100029,
  CURLINFO_RESPONSE_CODE = 0x200002, CURLINFO_HEADER_SIZE = 0x20000b,
  CURLINFO_REQUEST_SIZE = 0x20000c, CURLINFO_SSL_VERIFYRESULT = 0x20000d,
  CURLINFO_FILETIME = 0x20000e, CURLINFO_REDIRECT_COUNT = 0x200014,
  CURLINFO_OS_ERRNO = 0x200019, CURLINFO_NUM_CONNECTS = 0x20001a,
  CURLINFO_PRIMARY_PORT = 0x200028, CURLINFO_LOCAL_PORT = 0x20002a, CURLINFO_CONDITION_UNMET = 0x200023,
  CURLINFO_TOTAL_TIME = 0x300003, CURLINFO_NAMELOOKUP_TIME = 0x300004,
  CURLINFO_CONNECT_TIME = 0x300005, CURLINFO_PRETRANSFER_TIME = 0x300006,
  CURLINFO_STARTTRANSFER_TIME = 0x300011, CURLINFO_REDIRECT_TIME = 0x300013,
  CURLINFO_APPCONNECT_TIME = 0x300021,
  CURLINFO_COOKIELIST = 0x40001c,
  CURLINFO_SIZE_UPLOAD_T = 0x600007, CURLINFO_SIZE_DOWNLOAD_T = 0x600008,
  CURLINFO_SPEED_DOWNLOAD_T = 0x600009, CURLINFO_SPEED_UPLOAD_T = 0x60000a,
  CURLINFO_CONTENT_LENGTH_DOWNLOAD_T = 0x60000f, CURLINFO_CONTENT_LENGTH_UPLOAD_T = 0x600010,
};
// Safety cap when the app sets no timeout of its own: a stalled connection must not pin
// the calling (possibly main) thread forever. Generous enough for any real app request.
static const NSTimeInterval kShimCurlDefaultTimeout = 120.0;

typedef size_t (*ShimWriteFn)(void *, size_t, size_t, void *);
typedef size_t (*ShimHeaderFn)(char *, size_t, size_t, void *);
// Layout identical to struct curl_slist.
typedef struct ShimSlist { char *data; struct ShimSlist *next; } ShimSlist;

typedef struct ShimCurl {
    NSString *url;
    NSString *method;                    // nil = derived (POST when post/body set)
    NSMutableArray<NSString *> *headers; // "Name: value" entries
    NSData *body;
    long long bodySize;                  // CURLOPT_POSTFIELDSIZE(_LARGE)/COPYPOSTFIELDS
    long long inFileSize;                // CURLOPT_INFILESIZE(_LARGE)
    BOOL post, httpget, nobody, upload, followLocation, autorefer;
    double timeout, connectTimeout;      // seconds; 0 = default/cap
    long maxRedirects, sslVerifyPeer, sslVerifyHost;
    char *errorBuffer;                   // CURLOPT_ERRORBUFFER (app-owned buffer)
    size_t errorBufferSize;
    ShimWriteFn writeFn; void *writeData;
    ShimHeaderFn headerFn; void *headerData;
    // results of the last perform/getinfo
    long responseCode; NSString *effectiveUrl; double totalTime;
    long long sizeDownload, sizeUpload, headerSize, contentLengthDownload;
    long redirectCount, osErrno, numConnects;
    NSString *primaryIp, *localIp, *contentType;
    int lastError;
} ShimCurl;

static NSLock *gLogLock;

static void ShimCurlLog(NSString *fmt, ...) {
    if (!ShimDebugLog()) return;
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!gLogLock) gLogLock = [NSLock new];
    [gLogLock lock]; NSLog(@"SHIM curl: %@", s); [gLogLock unlock];
}

static ShimCurl *ShimCurlNew(void) {
    ShimCurl *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->headers = [NSMutableArray new];
    h->sslVerifyPeer = 1;  // curl default: verify
    h->sslVerifyHost = 2;  // curl default: verify + match hostname
    h->maxRedirects = 20;  // curl default
    return h;
}

static void ShimSetError(ShimCurl *h, int code, NSString *msg) {
    if (!h) return;
    h->lastError = code;
    if (h->errorBuffer && h->errorBufferSize) {
        const char *m = msg.UTF8String ?: "";
        size_t n = strlen(m); if (n >= h->errorBufferSize) n = h->errorBufferSize - 1;
        memcpy(h->errorBuffer, m, n); h->errorBuffer[n] = 0;
    }
}

static int ShimMapNsError(NSError *e) {
    switch (e.code) {
        case NSURLErrorTimedOut: return CURLE_OPERATION_TIMEDOUT;
        case NSURLErrorCannotFindHost: return CURLE_COULDNT_RESOLVE_HOST;
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorNetworkConnectionLost: return CURLE_COULDNT_CONNECT;
        case NSURLErrorSecureConnectionFailed:
        case NSURLErrorServerCertificateUntrusted:
        case NSURLErrorServerCertificateHasBadDate:
        case NSURLErrorServerCertificateHasUnknownRoot:
        case NSURLErrorServerCertificateNotYetValid:
        case NSURLErrorClientCertificateRejected:
        case NSURLErrorClientCertificateRequired: return CURLE_SSL_CONNECT_ERROR;
        case NSURLErrorUnsupportedURL: return CURLE_UNSUPPORTED_PROTOCOL;
        case NSURLErrorBadURL: return CURLE_URL_MALFORMAT;
        default: return CURLE_COULDNT_CONNECT;  // unknown failures stay 'offline'
    }
}

static NSString *ShimReasonPhrase(long code) {
    switch (code) {
        case 200: return @"OK"; case 201: return @"Created"; case 202: return @"Accepted";
        case 204: return @"No Content"; case 206: return @"Partial Content";
        case 301: return @"Moved Permanently"; case 302: return @"Found";
        case 304: return @"Not Modified"; case 307: return @"Temporary Redirect";
        case 308: return @"Permanent Redirect";
        case 400: return @"Bad Request"; case 401: return @"Unauthorized";
        case 403: return @"Forbidden"; case 404: return @"Not Found";
        case 405: return @"Method Not Allowed"; case 408: return @"Request Timeout";
        case 409: return @"Conflict"; case 429: return @"Too Many Requests";
        case 500: return @"Internal Server Error"; case 501: return @"Not Implemented";
        case 502: return @"Bad Gateway"; case 503: return @"Service Unavailable";
        case 504: return @"Gateway Timeout";
        default: return @"Status";
    }
}

// MARK: session delegate (TLS policy only; completion arrives via the task handler)
@interface ShimCurlDelegate : NSObject <NSURLSessionDelegate>
@property (nonatomic, assign) BOOL allowInvalidTLS;
@end
@implementation ShimCurlDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
    completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completion {
    if (self.allowInvalidTLS &&
        [challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        // CURLOPT_SSL_VERIFYPEER=0: accept any trust, like curl -k. Never done by default.
        NSURLCredential *cred = [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        completion(NSURLSessionAuthChallengeUseCredential, cred);
        return;
    }
    completion(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}
@end

// MARK: perform
static int ShimCurlPerform(ShimCurl *h) {
    if (!h || !h->url.length) { ShimSetError(h, CURLE_URL_MALFORMAT, @"no url set"); return CURLE_URL_MALFORMAT; }
    NSURL *u = [NSURL URLWithString:h->url];
    if (!u || !u.scheme.length || !u.host.length) { ShimSetError(h, CURLE_URL_MALFORMAT, @"malformed url"); return CURLE_URL_MALFORMAT; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    NSString *method = h->method;
    if (!method) method = (h->post || h->body.length) ? @"POST" : @"GET";
    req.HTTPMethod = method;
    for (NSString *line in h->headers) {
        NSRange c = [line rangeOfString:@":"];
        if (c.location == NSNotFound) continue;
        NSString *name = [line substringToIndex:c.location];
        NSString *val = [[line substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:
                                             NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [req setValue:val forHTTPHeaderField:name];
    }
    if (h->body.length || (h->post && !h->body.length)) {
        req.HTTPBody = h->body ?: [NSData data];
        if ([req.HTTPMethod caseInsensitiveCompare:@"GET"] == NSOrderedSame) req.HTTPMethod = @"POST";
    }
    if (h->nobody && ![method caseInsensitiveCompare:@"HEAD"]) req.HTTPMethod = @"HEAD";

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSTimeInterval overall = h->timeout > 0 ? h->timeout : kShimCurlDefaultTimeout;
    cfg.timeoutIntervalForRequest = MIN(overall, 60.0);
    cfg.timeoutIntervalForResource = overall;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.HTTPShouldSetCookies = NO;  // the app owns cookies; do not persist them shim-side

    ShimCurlDelegate *del = [ShimCurlDelegate new];
    del.allowInvalidTLS = (h->sslVerifyPeer == 0);
    NSOperationQueue *q = [NSOperationQueue new];
    q.maxConcurrentOperationCount = 4;  // parallel handles each get their own queue
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg delegate:del delegateQueue:q];

    __block NSData *rxData = nil; __block NSHTTPURLResponse *rxResp = nil; __block NSError *rxErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        rxData = d; rxResp = [r isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)r : nil;
        rxErr = e;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];

    long wr = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ceil(overall) * NSEC_PER_SEC)));
    if (wr != 0) {  // our own deadline (app timeout, or the safety cap)
        [task cancel];
        [session finishTasksAndInvalidate];
        ShimSetError(h, CURLE_OPERATION_TIMEDOUT, @"Operation timedout");
        ShimCurlLog(@"timeout host=%@", u.host);
        return CURLE_OPERATION_TIMEDOUT;
    }
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - t0;

    if (rxErr) {
        int code = ShimMapNsError(rxErr);
        ShimSetError(h, code, rxErr.localizedDescription ?: @"transfer failed");
        [session finishTasksAndInvalidate];
        ShimCurlLog(@"fail host=%@ ns=%ld curle=%d", u.host, (long)rxErr.code, code);
        return code;
    }

    long httpCode = rxResp.statusCode;
    h->responseCode = httpCode;
    h->effectiveUrl = rxResp.URL.absoluteString ?: h->url;
    h->totalTime = elapsed;
    h->sizeDownload = rxData.length;
    h->contentLengthDownload = rxResp.expectedContentLength >= 0 ? rxResp.expectedContentLength : 0;
    h->numConnects = 1;
    h->contentType = [rxResp valueForHTTPHeaderField:@"Content-Type"] ?: @"";

    // header callback: status line + each header, one call per line (curl semantics)
    if (h->headerFn) {
        int abort = 0;
        NSString *status = [NSString stringWithFormat:@"HTTP/1.1 %ld %@\r\n", (long)httpCode, ShimReasonPhrase(httpCode)];
        char *buf = strdup(status.UTF8String);
        if (h->headerFn(buf, 1, strlen(buf), h->headerData) != strlen(buf)) abort = 1;
        h->headerSize += (long)strlen(buf);
        free(buf);
        if (!abort) {
            for (NSString *k in rxResp.allHeaderFields) {
                NSString *line = [NSString stringWithFormat:@"%@: %@\r\n", k, rxResp.allHeaderFields[k]];
                buf = strdup(line.UTF8String);
                if (h->headerFn(buf, 1, strlen(buf), h->headerData) != strlen(buf)) { abort = 1; free(buf); break; }
                h->headerSize += (long)strlen(buf);
                free(buf);
            }
        }
        if (abort) {
            [session finishTasksAndInvalidate];
            ShimSetError(h, CURLE_WRITE_ERROR, @"header callback aborted");
            return CURLE_WRITE_ERROR;
        }
    }

    // body callback: chunked; every byte must be consumed
    if (h->writeFn && rxData.length) {
        const size_t chunk = 16384;
        for (size_t off = 0; off < rxData.length; off += chunk) {
            size_t n = MIN(chunk, rxData.length - off);
            size_t got = h->writeFn((void *)(rxData.bytes + off), 1, n, h->writeData);
            if (got != n) {
                [session finishTasksAndInvalidate];
                ShimSetError(h, CURLE_WRITE_ERROR, @"write callback aborted");
                return CURLE_WRITE_ERROR;
            }
        }
    }
    [session finishTasksAndInvalidate];
    h->lastError = CURLE_OK;
    if (h->errorBuffer && h->errorBufferSize) h->errorBuffer[0] = 0;
    return CURLE_OK;
}

// MARK: public curl API
EXPORT int curl_global_init(long flags) { return CURLE_OK; }
EXPORT int curl_global_init_mem(long flags, void *m, void *f, void *r, void *s, void *c) { return CURLE_OK; }
EXPORT void curl_global_cleanup(void) {}
EXPORT void *curl_easy_init(void) { return ShimCurlNew(); }
EXPORT int curl_easy_setopt(void *hv, int opt, ...) {
    ShimCurl *h = hv;
    if (!h) return CURLE_FAILED_INIT;
    va_list ap; va_start(ap, opt);
    int unknown = 0;
    switch (opt) {
        // long options
        case CURLOPT_PORT: case CURLOPT_TIMEOUT: case CURLOPT_CONNECTTIMEOUT:
        case CURLOPT_VERBOSE: case CURLOPT_NOBODY: case CURLOPT_UPLOAD:
        case CURLOPT_POST: case CURLOPT_NETRC: case CURLOPT_FOLLOWLOCATION:
        case CURLOPT_MAXREDIRS: case CURLOPT_AUTOREFERER: case CURLOPT_SSL_VERIFYPEER:
        case CURLOPT_FRESH_CONNECT: case CURLOPT_FORBID_REUSE: case CURLOPT_HTTPGET:
        case CURLOPT_SSL_VERIFYHOST: case CURLOPT_HTTP_VERSION: case CURLOPT_COOKIESESSION:
        case CURLOPT_NOSIGNAL: case CURLOPT_DNS_CACHE_TIMEOUT: case CURLOPT_PROXYTYPE:
        case CURLOPT_PROXYPORT: case CURLOPT_SSLVERSION: case CURLOPT_HTTPAUTH:
        case CURLOPT_USE_SSL: case CURLOPT_FTPSSLAUTH: case CURLOPT_SSH_AUTH_TYPES:
        case CURLOPT_TIMEOUT_MS: case CURLOPT_CONNECTTIMEOUT_MS:
        case CURLOPT_HTTP_TRANSFER_DECODING: case CURLOPT_HTTP_CONTENT_DECODING:
        case CURLOPT_ACCEPTTIMEOUT_MS: case CURLOPT_PIPEWAIT:
        case CURLOPT_SUPPRESS_CONNECT_HEADERS: case CURLOPT_CRLF: case CURLOPT_INFILESIZE: {
        long v = va_arg(ap, long);
        switch (opt) {
            case CURLOPT_TIMEOUT: h->timeout = v > 0 ? (double)v : 0; break;
            case CURLOPT_TIMEOUT_MS: h->timeout = v > 0 ? v / 1000.0 : 0; break;
            case CURLOPT_CONNECTTIMEOUT: h->connectTimeout = v > 0 ? (double)v : 0; break;
            case CURLOPT_CONNECTTIMEOUT_MS: h->connectTimeout = v > 0 ? v / 1000.0 : 0; break;
            case CURLOPT_POST: h->post = v != 0; break;
            case CURLOPT_HTTPGET: h->httpget = v != 0; if (v) h->post = NO; break;
            case CURLOPT_NOBODY: h->nobody = v != 0; break;
            case CURLOPT_UPLOAD: h->upload = v != 0; break;
            case CURLOPT_FOLLOWLOCATION: h->followLocation = v != 0; break;
            case CURLOPT_MAXREDIRS: h->maxRedirects = v; break;
            case CURLOPT_AUTOREFERER: h->autorefer = v != 0; break;
            case CURLOPT_SSL_VERIFYPEER: h->sslVerifyPeer = v; break;
            case CURLOPT_SSL_VERIFYHOST: h->sslVerifyHost = v; break;
            case CURLOPT_INFILESIZE: h->inFileSize = v; break;
            default: break;  // accepted, no shim-side effect needed
        }
        break;
    }
        // string / pointer options
        case CURLOPT_URL: {
        const char *s = va_arg(ap, const char *);
        h->url = s ? [NSString stringWithUTF8String:s] : nil;
        break;
    }
        case CURLOPT_ERRORBUFFER: {
        h->errorBuffer = va_arg(ap, char *);
        h->errorBufferSize = 256;  // curl documents buffers as at least CURL_ERROR_SIZE
        break;
    }
        case CURLOPT_USERAGENT: {
        const char *s = va_arg(ap, const char *);
        if (s) [h->headers addObject:[NSString stringWithFormat:@"User-Agent: %s", s]];
        break;
    }
        case CURLOPT_COOKIELIST: {
        const char *s = va_arg(ap, const char *);
        if (s) [h->headers addObject:[NSString stringWithFormat:@"Cookie: %s", s]];
        break;
    }
        case CURLOPT_POSTFIELDS: case CURLOPT_COPYPOSTFIELDS: {
        const char *s = va_arg(ap, const char *);
        h->body = s ? [NSData dataWithBytes:s length:strlen(s)] : [NSData data];
        h->bodySize = (long long)h->body.length;
        h->post = YES;
        break;
    }
        case CURLOPT_POSTFIELDSIZE: case CURLOPT_POSTFIELDSIZE_LARGE: case CURLOPT_INFILESIZE_LARGE: {
        long long v = va_arg(ap, long long);
        if (opt == CURLOPT_INFILESIZE_LARGE) h->inFileSize = v;
        else h->bodySize = v;
        break;
    }
        case CURLOPT_HTTPHEADER: {
        ShimSlist *l = va_arg(ap, ShimSlist *);
        for (; l; l = l->next)
            if (l->data) [h->headers addObject:[NSString stringWithUTF8String:l->data]];
        break;
    }
        case CURLOPT_WRITEDATA: h->writeData = va_arg(ap, void *); break;
        case CURLOPT_HEADERDATA: h->headerData = va_arg(ap, void *); break;
        case CURLOPT_WRITEFUNCTION: h->writeFn = va_arg(ap, ShimWriteFn); break;
        case CURLOPT_HEADERFUNCTION: h->headerFn = va_arg(ap, ShimHeaderFn); break;
        case CURLOPT_READDATA: case CURLOPT_READFUNCTION: case CURLOPT_SSL_CTX_FUNCTION:
        case CURLOPT_PROXY: case CURLOPT_PROXYUSERPWD: case CURLOPT_KEYPASSWD:
        case CURLOPT_COOKIEFILE: case CURLOPT_CAINFO: case CURLOPT_CAPATH:
        case CURLOPT_FTPPORT: case CURLOPT_MAIL_FROM: case CURLOPT_MAIL_RCPT: {
        va_arg(ap, void *);  // consumed; no shim-side effect needed (or logged below)
        unknown = 1;
        break;
    }
        default:
            unknown = 1;
            break;
    }
    va_end(ap);
    if (unknown) ShimCurlLog(@"setopt ignored opt=%ld", opt);
    return CURLE_OK;
}
EXPORT int curl_easy_getinfo(void *hv, int info, ...) {
    ShimCurl *h = hv;
    if (!h) return CURLE_FAILED_INIT;
    va_list ap; va_start(ap, info);
    switch (info) {
        case CURLINFO_EFFECTIVE_URL: {
        const char **out = va_arg(ap, const char **);
        if (out) *out = strdup((h->effectiveUrl ?: h->url ?: @"").UTF8String);
        break;
    }
        case CURLINFO_CONTENT_TYPE: {
        const char **out = va_arg(ap, const char **);
        if (out) *out = strdup(h->contentType.UTF8String ?: "");
        break;
    }
        case CURLINFO_REDIRECT_URL: case CURLINFO_PRIMARY_IP: case CURLINFO_LOCAL_IP:
        case CURLINFO_COOKIELIST: {
        const char **out = va_arg(ap, const char **);
        if (out) *out = NULL;
        break;
    }
        case CURLINFO_RESPONSE_CODE: case CURLINFO_HEADER_SIZE:
        case CURLINFO_REQUEST_SIZE: case CURLINFO_SSL_VERIFYRESULT:
        case CURLINFO_FILETIME: case CURLINFO_REDIRECT_COUNT:
        case CURLINFO_OS_ERRNO: case CURLINFO_NUM_CONNECTS:
        case CURLINFO_PRIMARY_PORT: case CURLINFO_LOCAL_PORT:
        case CURLINFO_CONDITION_UNMET: {
        long *out = va_arg(ap, long *);
        if (!out) break;
        *out = 0;
        if (info == CURLINFO_RESPONSE_CODE) *out = h->responseCode;
        if (info == CURLINFO_HEADER_SIZE) *out = h->headerSize;
        if (info == CURLINFO_NUM_CONNECTS) *out = h->numConnects;
        if (info == CURLINFO_REDIRECT_COUNT) *out = h->redirectCount;
        break;
    }
        case CURLINFO_TOTAL_TIME: case CURLINFO_NAMELOOKUP_TIME:
        case CURLINFO_CONNECT_TIME: case CURLINFO_PRETRANSFER_TIME:
        case CURLINFO_STARTTRANSFER_TIME: case CURLINFO_REDIRECT_TIME:
        case CURLINFO_APPCONNECT_TIME: {
        double *out = va_arg(ap, double *);
        if (out) *out = (info == CURLINFO_TOTAL_TIME) ? h->totalTime : 0.0;
        break;
    }
        case CURLINFO_SIZE_UPLOAD_T: case CURLINFO_SIZE_DOWNLOAD_T:
        case CURLINFO_SPEED_DOWNLOAD_T: case CURLINFO_SPEED_UPLOAD_T:
        case CURLINFO_CONTENT_LENGTH_DOWNLOAD_T: case CURLINFO_CONTENT_LENGTH_UPLOAD_T: {
        long long *out = va_arg(ap, long long *);
        if (!out) break;
        *out = 0;
        if (info == CURLINFO_SIZE_DOWNLOAD_T) *out = h->sizeDownload;
        if (info == CURLINFO_SIZE_UPLOAD_T) *out = (long long)(h->body ? h->body.length : 0);
        if (info == CURLINFO_CONTENT_LENGTH_DOWNLOAD_T) *out = h->contentLengthDownload;
        break;
    }
        default: {
            // unknown info: zero the slot (old stub behavior), log once
            void *out = va_arg(ap, void *);
            if (out) memset(out, 0, sizeof(long));
            ShimCurlLog(@"getinfo unknown info=%#lx", info);
            break;
    }
    }
    va_end(ap);
    return CURLE_OK;
}
EXPORT int curl_easy_perform(void *hv) {
    ShimCurl *h = hv;
    int r = ShimCurlPerform(h);
    if (h && h->url.length)
        ShimCurlLog(@"perform host=%@ status=%ld bytes=%lld curle=%d",
                    [NSURL URLWithString:h->url].host, h->responseCode, h->sizeDownload, r);
    return r;
}
EXPORT void curl_easy_cleanup(void *hv) {
    ShimCurl *h = hv; if (!h) return;
    free(h);
}
EXPORT void curl_easy_reset(void *hv) {
    ShimCurl *h = hv; if (!h) return;
    h->url = nil; h->method = nil; h->body = nil;
    h->headers = [NSMutableArray new];
    h->post = h->httpget = h->nobody = h->upload = h->followLocation = h->autorefer = NO;
    h->timeout = h->connectTimeout = 0;
    h->sslVerifyPeer = 1; h->sslVerifyHost = 2; h->maxRedirects = 20;
    h->responseCode = 0; h->sizeDownload = h->sizeUpload = h->headerSize = 0;
    h->totalTime = 0; h->lastError = CURLE_OK;
}
EXPORT void *curl_easy_duphandle(void *hv) {
    ShimCurl *src = hv; if (!src) return NULL;
    ShimCurl *d = ShimCurlNew();
    d->url = src->url; d->method = src->method; d->body = src->body;
    d->headers = [src->headers mutableCopy];
    d->timeout = src->timeout; d->connectTimeout = src->connectTimeout;
    d->post = src->post; d->httpget = src->httpget; d->nobody = src->nobody;
    d->followLocation = src->followLocation; d->autorefer = src->autorefer;
    d->sslVerifyPeer = src->sslVerifyPeer; d->sslVerifyHost = src->sslVerifyHost;
    d->writeFn = src->writeFn; d->writeData = src->writeData;
    d->headerFn = src->headerFn; d->headerData = src->headerData;
    d->errorBuffer = src->errorBuffer; d->errorBufferSize = src->errorBufferSize;
    return d;
}
EXPORT const char *curl_easy_strerror(long code) {
    switch (code) {
        case CURLE_OK: return "No error";
        case CURLE_UNSUPPORTED_PROTOCOL: return "Unsupported protocol";
        case CURLE_FAILED_INIT: return "Init failed";
        case CURLE_URL_MALFORMAT: return "URL using bad/illegal format";
        case CURLE_COULDNT_RESOLVE_PROXY: return "Couldn't resolve proxy";
        case CURLE_COULDNT_RESOLVE_HOST: return "Couldn't resolve host";
        case CURLE_COULDNT_CONNECT: return "Couldn't connect to server";
        case CURLE_WRITE_ERROR: return "Failed writing received data";
        case CURLE_OUT_OF_MEMORY: return "Out of memory";
        case CURLE_OPERATION_TIMEDOUT: return "Operation timedout";
        case CURLE_SSL_CONNECT_ERROR: return "SSL peer certificate or SSH remote key was not OK";
        case CURLE_TOO_MANY_REDIRECTS: return "Maximum (configured) redirection height reached";
        case CURLE_ABORTED_BY_CALLBACK: return "User aborted transfer";
        default: return "Unknown error";
    }
}

// MARK: slist
EXPORT void *curl_slist_append(void *list, const char *s) {
    ShimSlist *n = calloc(1, sizeof *n); n->data = strdup(s ?: "");
    if (!list) return n;
    ShimSlist *l = list; while (l->next) l = l->next; l->next = n; return list;
}
EXPORT void curl_slist_free_all(void *list) {
    for (ShimSlist *l = list, *next; l; l = next) { next = l->next; free(l->data); free(l); }
}

// MARK: multi (synchronous bridge: performs pending handles, reports via info_read)
// CURLMsg layout on arm64: int msg; pad; void *easy_handle; union { void *p; long data; }.
typedef struct ShimCurlMsg { int msg; void *easy_handle; long data; } ShimCurlMsg;
static NSLock *gMultiLock;

typedef struct ShimCurlMulti {
    NSMutableArray<NSValue *> *pending;  // easy handles added, not yet performed
    NSMutableArray<NSValue *> *done;     // finished ShimCurlMsg boxes
} ShimCurlMulti;
EXPORT void *curl_multi_init(void) {
    if (!gMultiLock) gMultiLock = [NSLock new];
    ShimCurlMulti *m = calloc(1, sizeof *m);
    if (!m) return NULL;
    m->pending = [NSMutableArray new]; m->done = [NSMutableArray new];
    return m;
}
EXPORT int curl_multi_add_handle(void *mv, void *hv) {
    ShimCurlMulti *m = mv; if (!m || !hv) return 1;
    [gMultiLock lock]; [m->pending addObject:[NSValue valueWithPointer:hv]]; [gMultiLock unlock];
    return 0;
}
EXPORT int curl_multi_remove_handle(void *mv, void *hv) {
    ShimCurlMulti *m = mv; if (!m) return 1;
    [gMultiLock lock];
    for (NSValue *v in [m->pending copy])
        if (v.pointerValue == hv) { [m->pending removeObject:v]; break; }
    [gMultiLock unlock];
    return 0;
}
EXPORT int curl_multi_perform(void *mv, int *running) {
    ShimCurlMulti *m = mv; if (!m) return 1;
    NSArray<NSValue *> *batch;
    [gMultiLock lock]; batch = [m->pending copy]; [m->pending removeAllObjects]; [gMultiLock unlock];
    for (NSValue *v in batch) {
        void *hv = v.pointerValue;
        int r = ShimCurlPerform((ShimCurl *)hv);
        ShimCurlMsg *msg = calloc(1, sizeof *msg);
        msg->msg = CURLMSG_DONE; msg->easy_handle = hv; msg->data = r;
        [gMultiLock lock]; [m->done addObject:[NSValue valueWithPointer:msg]]; [gMultiLock unlock];
    }
    if (running) *running = 0;
    return 0;
}
EXPORT void *curl_multi_info_read(void *mv, int *left) {
    ShimCurlMulti *m = mv; if (!m) { if (left) *left = 0; return NULL; }
    [gMultiLock lock];
    if (m->done.count == 0) { [gMultiLock unlock]; if (left) *left = 0; return NULL; }
    ShimCurlMsg *msg = m->done.firstObject.pointerValue;
    [m->done removeObjectAtIndex:0];
    if (left) *left = (int)m->done.count;
    [gMultiLock unlock];
    return msg;
}
EXPORT int curl_multi_wait(void *mv, void *fdp, int nfds, int timeout_ms, int *numfds) {
    // No fd integration: sleep briefly up to the requested timeout, then report.
    if (timeout_ms > 0) usleep(MIN((long)timeout_ms, 100) * 1000);
    if (numfds) *numfds = 0;
    return 0;
}
EXPORT int curl_multi_cleanup(void *mv) {
    ShimCurlMulti *m = mv; if (!m) return 0;
    for (NSValue *v in m->done) free(v.pointerValue);
    free(m);
    return 0;
}

// MARK: debug channel (AppKit.m shim_input routes 'http'/'httppost' here via dlsym).
// Logs host/status/bytes/error only - never headers, bodies or credentials.
EXPORT void ShimCurlDebugOp(NSString *cmd, NSString *url, NSString *body) {
    void *h = curl_easy_init();
    if (!h) { ShimCurlLog(@"debug: init failed"); return; }
    curl_easy_setopt(h, CURLOPT_URL, url.UTF8String);
    curl_easy_setopt(h, CURLOPT_TIMEOUT, 15L);
    curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 1L);
    if (body.length) {
        curl_easy_setopt(h, CURLOPT_POST, 1L);
        curl_easy_setopt(h, CURLOPT_POSTFIELDS, body.UTF8String);
    }
    int r = curl_easy_perform(h);
    long status = 0; long long bytes = 0;
    curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(h, CURLINFO_SIZE_DOWNLOAD_T, &bytes);
    NSString *host = [NSURL URLWithString:url].host ?: @"?";
    if (r == CURLE_OK)
        ShimCurlLog(@"http debug: %@ host=%@ status=%ld bytes=%lld", cmd, host, status, bytes);
    else
        ShimCurlLog(@"http debug: %@ host=%@ FAILED curle=%d (%s)", cmd, host, r, curl_easy_strerror(r));
    curl_easy_cleanup(h);
}