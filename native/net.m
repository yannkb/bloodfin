// HTTP and the live connection over URLSession. Blood ships its own TLS, but its authors mark it unaudited
// and not for production, and this app sends a password and a token over the public internet.
//
// Everything arrives in one queue, oldest first, which the UI thread empties. Pictures are decoded before
// they get there, so that a page full of posters never holds up a frame.
#import <CoreGraphics/CoreGraphics.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "native.h"

@interface JfReply : NSObject
@property uint64_t ident;
@property int32_t status;
@property uint32_t w, h;
@property NSData *body;
@property NSString *from; // the address that answered, when that isn't the one asked
@end
@implementation JfReply
@end

static NSURLSession *api, *pictures;
static NSCache<NSURL *, NSData *> *kept;                          // sheets of previews, as they came
static NSMutableArray<JfReply *> *replies;                        // finished, oldest first
static NSMutableDictionary<NSNumber *, NSURLSessionTask *> *live; // by request id
static JfReply *current;                                          // between `next` and `take`

static void put(JfReply *r) {
    @synchronized(replies) {
        [live removeObjectForKey:@(r.ident)];
        [replies addObject:r];
    }
    jf_wake();
}

static JfReply *reply(uint64_t ident, int32_t status, NSData *body) {
    JfReply *r = [JfReply new];
    r.ident = ident;
    r.status = status;
    r.body = body ?: NSData.data;
    return r;
}

static void finish(uint64_t ident, int32_t status, NSData *body, uint32_t w, uint32_t h) {
    JfReply *r = reply(ident, status, body);
    r.w = w;
    r.h = h;
    put(r);
}

static void finish_error(uint64_t ident, NSError *err) { finish(ident, (int32_t)(err.code < 0 ? err.code : NSURLErrorUnknown), nil, 0, 0); }

// --- Downloads report how far they are while they run.

@interface JfDownload : NSObject <NSURLSessionDownloadDelegate>
@property NSMutableDictionary<NSNumber *, NSString *> *to;        // by request id
@property NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *far;
@property NSMutableDictionary<NSNumber *, NSData *> *rest;        // how to go on with one that broke off
@end

/// Moves a file into the folder of `to`, to that name or else the next one that is free. Its path then, or nil.
static NSString *settle(NSURL *at, NSString *to) {
    NSError *err;
    // Whatever opens it should know that it came from outside.
    [at setResourceValue:@{ (__bridge NSString *)kLSQuarantineTypeKey: (__bridge NSString *)kLSQuarantineTypeOtherDownload, (__bridge NSString *)kLSQuarantineAgentNameKey: @"Bloodfin" }
                  forKey:NSURLQuarantinePropertiesKey error:nil];
    NSString *end = to.pathExtension.length ? [@"." stringByAppendingString:to.pathExtension] : @"", *head = [to substringToIndex:to.length - end.length];
    for (int n = 1; n < 1000; n++) {
        NSString *path = n == 1 ? to : [NSString stringWithFormat:@"%@ %d%@", head, n, end];
        if ([NSFileManager.defaultManager moveItemAtURL:at toURL:[NSURL fileURLWithPath:path] error:&err]) return path;
        if (err.code != NSFileWriteFileExistsError) return nil;
    }
    return nil;
}

@implementation JfDownload
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n totalBytesWritten:(int64_t)done totalBytesExpectedToWrite:(int64_t)all {
    uint64_t ident = (uint64_t)t.taskDescription.longLongValue;
    NSString *to;
    BOOL first;
    @synchronized(replies) {
        first = !self.far[@(ident)];
        self.far[@(ident)] = @[ @(done), @(all) ];
        to = self.to[@(ident)];
    }
    if (!first || all <= 0) return;
    // Now that its size is known: a full disk harms more than this app.
    NSData *dir = [to.stringByDeletingLastPathComponent dataUsingEncoding:NSUTF8StringEncoding];
    double room = jf_free_space(dir.bytes, dir.length);
    if (room == 0 || (double)(all - done) + JF_SPARE_ROOM < room) return;
    [t cancelByProducingResumeData:^(NSData *rest) { @synchronized(replies) { self.rest[@(ident)] = rest; } }];
    finish(ident, JF_NO_ROOM, nil, 0, 0);
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)at {
    uint64_t ident = (uint64_t)t.taskDescription.longLongValue;
    int32_t status = (int32_t)((NSHTTPURLResponse *)t.response).statusCode;
    if (status < 200 || status >= 300) { finish(ident, status, nil, 0, 0); return; }
    NSString *to;
    @synchronized(replies) { to = self.to[@(ident)]; }
    NSNumber *size;
    [at getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    // The file is gone when this returns, so it is moved here.
    NSString *path = settle(at, to);
    if (!path) { finish(ident, JF_DISK_ERROR, nil, 0, 0); return; }
    finish(ident, status, [[NSString stringWithFormat:@"%@\n%@", size, path] dataUsingEncoding:NSUTF8StringEncoding], 0, 0);
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)err {
    uint64_t ident = (uint64_t)t.taskDescription.longLongValue;
    @synchronized(replies) {
        [self.to removeObjectForKey:@(ident)];
        [self.far removeObjectForKey:@(ident)];
        [live removeObjectForKey:@(ident)];
        if (err.code != NSURLErrorCancelled) self.rest[@(ident)] = err.userInfo[NSURLSessionDownloadTaskResumeData];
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
        kept = [NSCache new];
        // A film of three hours has about 20 MB of them.
        kept.totalCostLimit = 32 << 20;
        files = [JfDownload new];
        files.to = [NSMutableDictionary dictionary];
        files.far = [NSMutableDictionary dictionary];
        files.rest = [NSMutableDictionary dictionary];
        c = config();
        // The server's disk may be busy with something else.
        c.timeoutIntervalForRequest = 120;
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
    const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len, uint32_t seconds) {
    @autoreleasepool {
        setup();
        NSMutableURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        if (!r) { finish(ident, (int32_t)NSURLErrorBadURL, nil, 0, 0); return; }
        r.HTTPMethod = text(method, method_len);
        r.timeoutInterval = seconds;
        if (body_len) r.HTTPBody = [NSData dataWithBytes:body length:body_len];
        start(ident, [api dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err.code == NSURLErrorCancelled) {
                @synchronized(replies) { [live removeObjectForKey:@(ident)]; }
                return;
            }
            if (err) { finish_error(ident, err); return; }
            JfReply *one = reply(ident, (int32_t)((NSHTTPURLResponse *)resp).statusCode, data);
            if (![resp.URL isEqual:r.URL]) one.from = resp.URL.absoluteString;
            put(one);
        }]);
    }
}

// --- Pictures

// Unpacked a picture takes four bytes for each point. No poster or photo has more points than this.
static const double MOST_POINTS = 100e6;

static CGImageRef open_image(NSData *data) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NULL;
    NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    if ([about[(__bridge id)kCGImagePropertyPixelWidth] doubleValue] * [about[(__bridge id)kCGImagePropertyPixelHeight] doubleValue] > MOST_POINTS) { CFRelease(src); return NULL; }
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

// An answer that can't be shown mustn't stay where nothing asks about it again.
static void forget(uint64_t ident) {
    NSURLSessionTask *t;
    @synchronized(replies) { t = live[@(ident)]; }
    if (t.originalRequest.cachePolicy != NSURLRequestReturnCacheDataElseLoad) return;
    [pictures.configuration.URLCache removeCachedResponseForRequest:t.originalRequest];
    [pictures.configuration.URLCache removeCachedResponseForRequest:t.currentRequest]; // after a redirect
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
        if (err) { forget(ident); finish_error(ident, err); } // nothing was kept, or a redirect that leads nowhere
        else if (status < 200 || status >= 300) { forget(ident); finish(ident, status, nil, 0, 0); }
        else @autoreleasepool { done(data); }
    }]);
}

void jf_picture_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, uint32_t w, uint32_t h, int32_t whole) {
    @autoreleasepool {
        setup();
        NSMutableURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        // A tagged picture never changes. A stable Jellyfin calls it stale once its file is a year old.
        // Only what is unpacked here is checked, so only that is kept for good.
        if (w && h && [r.URL.query containsString:@"tag="]) r.cachePolicy = NSURLRequestReturnCacheDataElseLoad;
        fetch(ident, r, ^(NSData *data) {
            uint32_t ow = w, oh = h;
            // Cancelled after its data had come: nobody waits for it, so it isn't unpacked.
            @synchronized(replies) { if (!live[@(ident)]) return; }
            NSData *px = w && h ? decoded(data, whole, &ow, &oh) : data;
            if (!px) forget(ident);
            finish(ident, px ? 200 : JF_BAD_PICTURE, px, ow, oh);
        });
    }
}

void jf_icon_start(uint64_t ident, uint32_t side) {
    setup();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *at = [NSBundle.mainBundle pathForResource:@"icon" ofType:@"icns"];
        NSData *data = at ? [NSData dataWithContentsOfFile:at] : nil;
        uint32_t w = side, h = side;
        NSData *px = data ? decoded(data, true, &w, &h) : nil;
        finish(ident, px ? 200 : JF_BAD_PICTURE, px, w, h);
    });
}

// Sheets of timeline previews: many small pictures in one big one, of which the pointer wants one at a time.
// Unpacked they take 23 MB each, so only the last two stay that way. The others are kept as they came, in
// memory only, and unpacked again instead of fetched again.
@interface JfSheet : NSObject
@property uint64_t ident;
@property NSData *px;
@property size_t w, h;
@end
@implementation JfSheet
@end

static NSMutableArray<JfSheet *> *sheets;
static uint64_t drops; // one that was on its way through a drop isn't kept

static void unpack(uint64_t ident, NSData *data, NSURL *url, uint64_t asked) {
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
            if (asked == drops) {
                [kept setObject:data forKey:url cost:data.length];
                if (!sheets) sheets = [NSMutableArray array];
                [sheets addObject:s];
                if (sheets.count > 2) [sheets removeObjectAtIndex:0];
            }
        }
    }
    finish(ident, s.px ? 200 : JF_BAD_PICTURE, nil, 0, 0);
}

void jf_sheet_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len) {
    @autoreleasepool {
        setup();
        NSURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        NSURL *u = r.URL;
        uint64_t asked = drops;
        NSData *had = u ? [kept objectForKey:u] : nil;
        // On the session's queue, as for one that was fetched: they stay in the order they are told in.
        if (had) [api.delegateQueue addOperationWithBlock:^{ @autoreleasepool { unpack(ident, had, u, asked); } }];
        // Kept as a copy in one piece: what the session gives, once it was read, takes twice its size.
        else fetch(ident, r, ^(NSData *data) { unpack(ident, [NSData dataWithBytes:data.bytes length:data.length], u, asked); });
    }
}

int32_t jf_sheet_crop(uint64_t ident, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint8_t *dst, size_t cap) {
    // The caller has no pool of its own: without this one, each sheet that was cut from stayed for good.
    @autoreleasepool {
        JfSheet *s;
        @synchronized(replies) { for (JfSheet *one in sheets) if (one.ident == ident) s = one; }
        if (!s || (size_t)x + w > s.w || (size_t)y + h > s.h || (size_t)w * h * 4 > cap) return 0;
        const uint8_t *from = s.px.bytes;
        for (uint32_t row = 0; row < h; row++) memcpy(dst + (size_t)row * w * 4, from + ((y + row) * s.w + x) * 4, (size_t)w * 4);
        return 1;
    }
}

void jf_sheets_drop(void) {
    setup();
    @synchronized(replies) {
        drops++;
        [sheets removeAllObjects];
        [kept removeAllObjects];
    }
}

// --- Downloads

static void go_on(uint64_t ident, NSURLSessionDownloadTask *t) {
    t.taskDescription = [NSString stringWithFormat:@"%llu", ident];
    start(ident, t);
}

void jf_download_start(uint64_t ident, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        setup();
        NSMutableURLRequest *r = request(url, url_len, headers, headers_len, @[ @"https", @"http" ]);
        if (!r) { finish(ident, (int32_t)NSURLErrorBadURL, nil, 0, 0); return; }
        NSString *to = text(path, path_len);
        // Better said now than when all of it is there.
        if (![NSFileManager.defaultManager createDirectoryAtPath:to.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]) { finish(ident, JF_DISK_ERROR, nil, 0, 0); return; }
        BOOL some;
        @synchronized(replies) {
            files.to[@(ident)] = to;
            some = files.rest[@(ident)] != nil;
        }
        if (!some) { go_on(ident, [downloads downloadTaskWithRequest:r]); return; }
        // An answer such as "busy" would cost what is there of it, so one byte is asked for first.
        [r setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
        r.timeoutInterval = downloads.configuration.timeoutIntervalForRequest;
        fetch(ident, r, ^(NSData *data) {
            @synchronized(replies) {
                NSData *rest = files.rest[@(ident)];
                [files.rest removeObjectForKey:@(ident)];
                // Or it was forgotten meanwhile, which waits for this lock as well.
                if (rest) go_on(ident, [downloads downloadTaskWithResumeData:rest]);
            }
        });
    }
}

void jf_download_forget(uint64_t ident) {
    setup();
    NSData *rest;
    @synchronized(replies) {
        jf_http_cancel(ident);
        rest = files.rest[@(ident)];
        [files.rest removeObjectForKey:@(ident)];
    }
    // What is there of it lies in a file of the system's, which goes with its task.
    if (rest) [[downloads downloadTaskWithResumeData:rest] cancel];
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
        NSData *body = m.type == NSURLSessionWebSocketMessageTypeString ? [m.string dataUsingEncoding:NSUTF8StringEncoding] : m.data;
        @synchronized(replies) {
            if (t != line) return;
            if (err) line = nil;
            finish(JF_LINE, err ? JF_LINE_CLOSED : JF_LINE_MESSAGE, err ? nil : body, 0, 0);
        }
        if (!err) listen(t);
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

void jf_line_ping(void) {
    NSURLSessionWebSocketTask *t;
    @synchronized(replies) { t = line; }
    [t sendPingWithPongReceiveHandler:^(NSError *err) {
        @synchronized(replies) {
            if (!err && t == line) finish(JF_LINE, JF_LINE_PONG, nil, 0, 0);
        }
    }];
}

void jf_line_close(void) {
    setup();
    NSURLSessionWebSocketTask *t;
    @synchronized(replies) {
        t = line;
        line = nil;
        // What it said before isn't for whoever comes next.
        [replies filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(JfReply *r, NSDictionary *_) { return r.ident != JF_LINE; }]];
    }
    [t cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
}

// --- The queue

void jf_http_cancel(uint64_t ident) {
    setup();
    NSURLSessionTask *t;
    @synchronized(replies) { t = live[@(ident)]; [live removeObjectForKey:@(ident)]; }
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

size_t jf_http_from(uint8_t *dst, size_t cap) {
    NSData *from = [current.from dataUsingEncoding:NSUTF8StringEncoding];
    if (from.length > cap) return 0;
    [from getBytes:dst length:cap];
    return from.length;
}

void jf_http_take(uint8_t *dst, size_t cap) {
    [current.body getBytes:dst length:MIN(cap, (size_t)current.body.length)];
    current = nil;
}
