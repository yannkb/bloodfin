// HTTP and the live connection over URLSession. Blood ships its own TLS, but its authors mark it unaudited
// and not for production, and this app sends a password and a token over the public internet.
//
// Everything arrives in one queue, oldest first, which the UI thread empties. Pictures are decoded before
// they get there, so that a page full of posters never holds up a frame.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "native.h"

@interface JfReply : NSObject
@property uint64_t ident;
@property int32_t status;
@property uint32_t w, h;
@property NSData *body;
@end
@implementation JfReply
@end

static NSURLSession *api, *pictures;
static NSMutableArray<JfReply *> *replies;                        // finished, oldest first
static NSMutableDictionary<NSNumber *, NSURLSessionTask *> *live; // by request id
static JfReply *current;                                          // between `next` and `take`

static void finish(uint64_t ident, int32_t status, NSData *body, uint32_t w, uint32_t h) {
    JfReply *r = [JfReply new];
    r.ident = ident;
    r.status = status;
    r.w = w;
    r.h = h;
    r.body = body ?: NSData.data;
    @synchronized(replies) {
        [live removeObjectForKey:@(ident)];
        [replies addObject:r];
    }
    jf_wake();
}

static void finish_error(uint64_t ident, NSError *err) { finish(ident, (int32_t)(err.code < 0 ? err.code : NSURLErrorUnknown), nil, 0, 0); }

// --- Downloads report how far they are while they run.

@interface JfDownload : NSObject <NSURLSessionDownloadDelegate>
@property NSMutableDictionary<NSNumber *, NSString *> *to;        // by request id
@property NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *far;
@end
@implementation JfDownload
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n totalBytesWritten:(int64_t)done totalBytesExpectedToWrite:(int64_t)all {
    @synchronized(replies) { self.far[@(t.taskDescription.longLongValue)] = @[ @(done), @(all) ]; }
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)at {
    uint64_t ident = (uint64_t)t.taskDescription.longLongValue;
    int32_t status = (int32_t)((NSHTTPURLResponse *)t.response).statusCode;
    NSString *to;
    @synchronized(replies) { to = self.to[@(ident)]; }
    NSString *size = [NSString stringWithFormat:@"%lld", t.countOfBytesReceived];
    // The file is gone when this returns, so it is moved here.
    if (status >= 200 && status < 300) {
        NSError *err;
        [NSFileManager.defaultManager removeItemAtPath:to error:nil];
        if (![NSFileManager.defaultManager moveItemAtURL:at toURL:[NSURL fileURLWithPath:to] error:&err]) status = JF_DISK_ERROR;
    }
    finish(ident, status, [size dataUsingEncoding:NSUTF8StringEncoding], 0, 0);
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)err {
    uint64_t ident = (uint64_t)t.taskDescription.longLongValue;
    @synchronized(replies) {
        [self.to removeObjectForKey:@(ident)];
        [self.far removeObjectForKey:@(ident)];
        [live removeObjectForKey:@(ident)];
    }
    if (err && err.code != NSURLErrorCancelled) finish_error(ident, err);
}
@end

static JfDownload *files;
static NSURLSession *downloads;

static NSURLSessionConfiguration *config(void) {
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 30;
    c.HTTPMaximumConnectionsPerHost = 8;
    c.HTTPShouldSetCookies = NO;
    c.URLCache = nil;
    return c;
}

static void setup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Pictures are kept on disk; API replies hold account data and carry no cache headers, so never.
        api = [NSURLSession sessionWithConfiguration:config()];
        NSURLSessionConfiguration *c = config();
        c.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:4 << 20 diskCapacity:256 << 20 directoryURL:nil];
        pictures = [NSURLSession sessionWithConfiguration:c];
        replies = [NSMutableArray array];
        live = [NSMutableDictionary dictionary];
        files = [JfDownload new];
        files.to = [NSMutableDictionary dictionary];
        files.far = [NSMutableDictionary dictionary];
        c = config();
        c.timeoutIntervalForResource = 24 * 3600;
        downloads = [NSURLSession sessionWithConfiguration:c delegate:files delegateQueue:nil];
    });
}

static NSString *text(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding];
}

/// A request with `headers`, or nil when the address is none.
static NSMutableURLRequest *request(const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, NSArray<NSString *> *schemes) {
    NSURL *u = [NSURL URLWithString:text(url, url_len) ?: @""];
    if (!u.scheme || ![schemes containsObject:u.scheme] || u.host.length == 0) return nil;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    for (NSString *line in [text(headers, headers_len) componentsSeparatedByString:@"\n"]) {
        NSRange at = [line rangeOfString:@": "];
        if (at.location != NSNotFound) [r setValue:[line substringFromIndex:NSMaxRange(at)] forHTTPHeaderField:[line substringToIndex:at.location]];
    }
    return r;
}

static void start(uint64_t ident, NSURLSessionTask *t) {
    @synchronized(replies) { live[@(ident)] = t; }
    [t resume];
}

void jf_http_start(uint64_t ident, const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
    const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len) {
    @autoreleasepool {
        setup();
        NSMutableURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        if (!r) { finish(ident, (int32_t)NSURLErrorBadURL, nil, 0, 0); return; }
        r.HTTPMethod = text(method, method_len);
        if (body_len) r.HTTPBody = [NSData dataWithBytes:body length:body_len];
        start(ident, [api dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err.code == NSURLErrorCancelled) {
                @synchronized(replies) { [live removeObjectForKey:@(ident)]; }
                return;
            }
            if (err) finish_error(ident, err);
            else finish(ident, (int32_t)((NSHTTPURLResponse *)resp).statusCode, data, 0, 0);
        }]);
    }
}

// --- Pictures

static CGImageRef open_image(NSData *data) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)@{ (__bridge id)kCGImageSourceShouldCache: @NO });
    CFRelease(src);
    return img;
}

static NSMutableData *drawn(CGImageRef img, size_t w, size_t h, CGRect at) {
    NSMutableData *out = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(out.mutableBytes, w, h, 8, w * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(srgb);
    if (!c) return nil;
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, at, img);
    CGContextRelease(c);
    return out;
}

// The window takes colours that aren't multiplied by their alpha yet.
static void unmultiply(NSMutableData *d) {
    uint8_t *p = d.mutableBytes, *end = p + d.length;
    for (; p < end; p += 4) {
        uint32_t a = p[3];
        if (a == 255 || a == 0) continue;
        for (int i = 0; i < 3; i++) p[i] = (uint8_t)MIN(255u, (p[i] * 255u + a / 2) / a);
    }
}

// As RGBA and no larger than `w` by `h`. With `whole` all of it, else the middle in exactly that shape: the
// server fits pictures around the shape asked for, and the window would squeeze them into it.
static NSData *decoded(NSData *data, bool whole, uint32_t *w, uint32_t *h) {
    CGImageRef img = open_image(data);
    if (!img) return nil;
    double iw = CGImageGetWidth(img), ih = CGImageGetHeight(img), bw = *w, bh = *h;
    double cw = whole ? iw : MIN(iw, ih * bw / bh), ch = whole ? ih : MIN(ih, iw * bh / bw);
    double k = MIN(1.0, MIN(bw / cw, bh / ch));
    size_t ow = MAX(1, (size_t)lround(cw * k)), oh = MAX(1, (size_t)lround(ch * k));
    NSMutableData *out = drawn(img, ow, oh, CGRectMake((cw - iw) * k / 2, (ch - ih) * k / 2, iw * k, ih * k));
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(img);
    CGImageRelease(img);
    if (alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast) unmultiply(out);
    *w = (uint32_t)ow;
    *h = (uint32_t)oh;
    return out;
}

static void fetch(uint64_t ident, NSURLRequest *r, void (^done)(NSData *)) {
    if (!r) { finish(ident, (int32_t)NSURLErrorBadURL, nil, 0, 0); return; }
    // The cache keeps a request's headers beside its picture, in clear.
    NSURLSession *by = [r valueForHTTPHeaderField:@"Authorization"] ? api : pictures;
    start(ident, [by dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err.code == NSURLErrorCancelled) {
            @synchronized(replies) { [live removeObjectForKey:@(ident)]; }
            return;
        }
        int32_t status = (int32_t)((NSHTTPURLResponse *)resp).statusCode;
        if (err) finish_error(ident, err);
        else if (status != 200) finish(ident, status, nil, 0, 0);
        else @autoreleasepool { done(data); }
    }]);
}

void jf_picture_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, uint32_t w, uint32_t h, int32_t whole) {
    @autoreleasepool {
        setup();
        fetch(ident, request(url, url_len, headers, headers_len, @[ @"https", @"http" ]), ^(NSData *data) {
            uint32_t ow = w, oh = h;
            NSData *px = w && h ? decoded(data, whole, &ow, &oh) : data;
            finish(ident, px ? 200 : JF_BAD_PICTURE, px, ow, oh);
        });
    }
}

// Sheets of timeline previews: many small pictures in one big one, of which the pointer wants one at a time.
// Kept unpacked, 23 MB each, so only the last two are.
@interface JfSheet : NSObject
@property uint64_t ident;
@property NSData *px;
@property size_t w, h;
@end
@implementation JfSheet
@end

static NSMutableArray<JfSheet *> *sheets;

void jf_sheet_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len) {
    @autoreleasepool {
        setup();
        fetch(ident, request(url, url_len, headers, headers_len, @[ @"https", @"http" ]), ^(NSData *data) {
            CGImageRef img = open_image(data);
            JfSheet *s = [JfSheet new];
            s.ident = ident;
            if (img) {
                s.w = CGImageGetWidth(img);
                s.h = CGImageGetHeight(img);
                s.px = drawn(img, s.w, s.h, CGRectMake(0, 0, s.w, s.h));
                CGImageRelease(img);
            }
            if (s.px) {
                @synchronized(replies) {
                    if (!sheets) sheets = [NSMutableArray array];
                    [sheets addObject:s];
                    if (sheets.count > 2) [sheets removeObjectAtIndex:0];
                }
            }
            finish(ident, s.px ? 200 : JF_BAD_PICTURE, nil, 0, 0);
        });
    }
}

int32_t jf_sheet_crop(uint64_t ident, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint8_t *dst, size_t cap) {
    JfSheet *s;
    @synchronized(replies) { for (JfSheet *one in sheets) if (one.ident == ident) s = one; }
    if (!s || (size_t)x + w > s.w || (size_t)y + h > s.h || (size_t)w * h * 4 > cap) return 0;
    const uint8_t *from = s.px.bytes;
    for (uint32_t row = 0; row < h; row++) memcpy(dst + (size_t)row * w * 4, from + ((y + row) * s.w + x) * 4, (size_t)w * 4);
    return 1;
}

void jf_sheets_drop(void) {
    setup();
    @synchronized(replies) { [sheets removeAllObjects]; }
}

// --- Downloads

void jf_download_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        setup();
        NSURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        if (!r) { finish(ident, (int32_t)NSURLErrorBadURL, nil, 0, 0); return; }
        NSURLSessionDownloadTask *t = [downloads downloadTaskWithRequest:r];
        t.taskDescription = [NSString stringWithFormat:@"%llu", ident];
        @synchronized(replies) { files.to[@(ident)] = text(path, path_len); }
        start(ident, t);
    }
}

int32_t jf_download_far(uint64_t ident, double *done, double *all) {
    setup();
    NSArray<NSNumber *> *far;
    @synchronized(replies) { far = files.far[@(ident)]; }
    *done = far ? far[0].doubleValue : 0;
    *all = far ? far[1].doubleValue : 0;
    return far != nil;
}

// --- The live connection

static NSURLSessionWebSocketTask *line;

static void listen(NSURLSessionWebSocketTask *t) {
    [t receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *err) {
        @synchronized(replies) { if (t != line) return; }
        if (err) {
            @synchronized(replies) { line = nil; }
            finish(JF_LINE, JF_LINE_CLOSED, nil, 0, 0);
            return;
        }
        NSData *body = m.type == NSURLSessionWebSocketMessageTypeString ? [m.string dataUsingEncoding:NSUTF8StringEncoding] : m.data;
        finish(JF_LINE, JF_LINE_MESSAGE, body, 0, 0);
        listen(t);
    }];
}

void jf_line_open(const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len) {
    @autoreleasepool {
        setup();
        jf_line_close();
        NSURLRequest *r = request(url, url_len, headers, headers_len, @[ @"wss", @"ws", @"https", @"http" ]);
        if (!r) return;
        NSURLSessionWebSocketTask *t = [api webSocketTaskWithRequest:r];
        t.maximumMessageSize = 16 << 20;
        @synchronized(replies) { line = t; }
        listen(t);
        [t resume];
    }
}

void jf_line_send(const uint8_t *message, size_t len) {
    @autoreleasepool {
        NSURLSessionWebSocketTask *t;
        @synchronized(replies) { t = line; }
        [t sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:text(message, len) ?: @""] completionHandler:^(NSError *err) {}];
    }
}

void jf_line_close(void) {
    setup();
    NSURLSessionWebSocketTask *t;
    @synchronized(replies) {
        t = line;
        line = nil;
    }
    [t cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
}

// --- The queue

void jf_http_cancel(uint64_t ident) {
    setup();
    NSURLSessionTask *t;
    @synchronized(replies) { t = live[@(ident)]; }
    [t cancel];
}

uint64_t jf_http_next(int32_t *status, uint64_t *len, uint32_t *w, uint32_t *h) {
    setup();
    @synchronized(replies) {
        current = replies.firstObject;
        if (!current) return 0;
        [replies removeObjectAtIndex:0];
    }
    *status = current.status;
    *len = current.body.length;
    *w = current.w;
    *h = current.h;
    return current.ident;
}

void jf_http_take(uint8_t *dst, size_t cap) {
    [current.body getBytes:dst length:MIN(cap, (size_t)current.body.length)];
    current = nil;
}
