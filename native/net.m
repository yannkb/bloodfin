// HTTP over URLSession. Blood ships its own TLS, but its authors mark it unaudited and not for
// production, and this app sends a password and a token over the public internet.
#import <Foundation/Foundation.h>

#include "native.h"

@interface JfReply : NSObject
@property uint64_t ident;
@property int32_t status;
@property NSData *body;
@end
@implementation JfReply
@end

static NSURLSession *api, *pictures;
static NSMutableArray<JfReply *> *replies;                        // finished, oldest first
static NSMutableDictionary<NSNumber *, NSURLSessionTask *> *live; // by request id
static JfReply *current;                                          // between `next` and `take`

static NSURLSession *session(NSURLCache *cache) {
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 30;
    c.HTTPMaximumConnectionsPerHost = 8;
    c.HTTPShouldSetCookies = NO;
    c.URLCache = cache;
    return [NSURLSession sessionWithConfiguration:c];
}

static void setup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Pictures are kept on disk; API replies hold account data and carry no cache headers, so never.
        api = session(nil);
        pictures = session([[NSURLCache alloc] initWithMemoryCapacity:16 << 20 diskCapacity:256 << 20 directoryURL:nil]);
        replies = [NSMutableArray array];
        live = [NSMutableDictionary dictionary];
    });
}

static NSString *text(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding];
}

static void finish(uint64_t ident, int32_t status, NSData *body) {
    JfReply *r = [JfReply new];
    r.ident = ident;
    r.status = status;
    r.body = body ?: NSData.data;
    @synchronized(replies) {
        [live removeObjectForKey:@(ident)];
        [replies addObject:r];
    }
    jf_wake();
}

void jf_http_start(uint64_t ident, int32_t picture, const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
    const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len) {
    @autoreleasepool {
        setup();
        NSURL *u = [NSURL URLWithString:text(url, url_len) ?: @""];
        BOOL web = [u.scheme isEqualToString:@"https"] || [u.scheme isEqualToString:@"http"];
        if (!web || u.host.length == 0) { finish(ident, (int32_t)NSURLErrorBadURL, nil); return; }
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
        r.HTTPMethod = text(method, method_len);
        if (body_len) r.HTTPBody = [NSData dataWithBytes:body length:body_len];
        for (NSString *line in [text(headers, headers_len) componentsSeparatedByString:@"\n"]) {
            NSRange at = [line rangeOfString:@": "];
            if (at.location != NSNotFound) [r setValue:[line substringFromIndex:NSMaxRange(at)] forHTTPHeaderField:[line substringToIndex:at.location]];
        }
        NSURLSessionDataTask *t = [(picture ? pictures : api) dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err.code == NSURLErrorCancelled) {
                @synchronized(replies) { [live removeObjectForKey:@(ident)]; }
                return;
            }
            if (err) finish(ident, (int32_t)(err.code < 0 ? err.code : NSURLErrorUnknown), nil);
            else finish(ident, (int32_t)((NSHTTPURLResponse *)resp).statusCode, data);
        }];
        @synchronized(replies) { live[@(ident)] = t; }
        [t resume];
    }
}

void jf_http_cancel(uint64_t ident) {
    setup();
    NSURLSessionTask *t;
    @synchronized(replies) { t = live[@(ident)]; }
    [t cancel];
}

uint64_t jf_http_next(int32_t *status, uint64_t *len) {
    setup();
    @synchronized(replies) {
        current = replies.firstObject;
        if (!current) return 0;
        [replies removeObjectAtIndex:0];
    }
    *status = current.status;
    *len = current.body.length;
    return current.ident;
}

void jf_http_take(uint8_t *dst, size_t cap) {
    [current.body getBytes:dst length:MIN(cap, (size_t)current.body.length)];
    current = nil;
}
