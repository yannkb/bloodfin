// The few macOS services Blood has no package for: waking the UI loop from other threads, keeping the
// display on, hiding the cursor, full screen, quitting at logout, and media keys with the Now Playing panel.
#import <AppKit/AppKit.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Security/Security.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <unistd.h>

#include "native.h"

static int wake_fds[2] = { -1, -1 };
static atomic_bool wake_pending;

int32_t jf_wake_fd(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (pipe(wake_fds) != 0) return;
        for (int i = 0; i < 2; i++) {
            fcntl(wake_fds[i], F_SETFL, O_NONBLOCK);
            fcntl(wake_fds[i], F_SETFD, FD_CLOEXEC);
        }
    });
    return wake_fds[0];
}

void jf_wake(void) {
    if (atomic_exchange(&wake_pending, true)) return; // one byte in flight is enough
    (void)jf_wake_fd();
    (void)write(wake_fds[1], "w", 1);
}

// Empty the pipe, then clear the flag, then let the caller look at its queues. The other way round,
// this read could swallow the byte of a wake that came in between and no later wake would write one.
void jf_wake_drain(void) {
    char buf[64];
    while (read(wake_fds[0], buf, sizeof buf) > 0) {}
    atomic_store(&wake_pending, false);
}

static NSString *text(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// --- Media keys: MediaPlayer calls back on the main thread, which is also the UI thread.

typedef struct { int32_t key; double value; } MediaKey;
static NSMutableArray<NSValue *> *media_keys;

static MPRemoteCommandHandlerStatus press(int32_t key, double value) {
    MediaKey k = { key, value };
    @synchronized(media_keys) { [media_keys addObject:[NSValue valueWithBytes:&k objCType:@encode(MediaKey)]]; }
    jf_wake();
    return MPRemoteCommandHandlerStatusSuccess;
}

static bool out_of_window; // from the start of entering full screen to the end of leaving it

// The window has an empty toolbar, for a title bar as tall as our own bar. macOS would keep it on screen
// in full screen, over our bar and the top of the film.
static void follow_fullscreen(void) {
    NSNotificationCenter *c = NSNotificationCenter.defaultCenter;
    [c addObserverForName:NSWindowWillEnterFullScreenNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        out_of_window = true;
        ((NSWindow *)n.object).toolbar.visible = NO;
    }];
    [c addObserverForName:NSWindowDidExitFullScreenNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        out_of_window = false;
        ((NSWindow *)n.object).toolbar.visible = YES; // any earlier, and macOS puts back what it was on entering
        jf_wake();
    }];
}

// Logging out or restarting asks every app to quit. The toolkit answers no and quits a moment later, but for
// a no macOS calls the restart off. So this answers yes, and quits the way the toolkit's own menu does.
@interface JfQuit : NSObject
@end
@implementation JfQuit
- (void)quit:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    if (![NSApp sendAction:@selector(cmdQuit:) to:NSApp.delegate from:nil]) [NSApp terminate:nil];
}
@end

static void answer_quit(void) {
    static JfQuit *handler; // the event manager doesn't keep it
    handler = [JfQuit new];
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:handler andSelector:@selector(quit:reply:)
                                                   forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
}

void jf_app_setup(void) {
    if (media_keys) return;
    media_keys = [NSMutableArray array];
    follow_fullscreen();
    answer_quit();
    MPRemoteCommandCenter *c = MPRemoteCommandCenter.sharedCommandCenter;
    [c.togglePlayPauseCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return press(JF_KEY_TOGGLE, 0); }];
    [c.playCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return press(JF_KEY_PLAY, 0); }];
    [c.pauseCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return press(JF_KEY_PAUSE, 0); }];
    [c.nextTrackCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return press(JF_KEY_NEXT, 0); }];
    [c.previousTrackCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return press(JF_KEY_PREVIOUS, 0); }];
    [c.changePlaybackPositionCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) {
        return press(JF_KEY_SEEK, ((MPChangePlaybackPositionCommandEvent *)e).positionTime);
    }];
}

int32_t jf_media_key(double *value) {
    MediaKey k = { 0, 0 };
    @synchronized(media_keys) {
        if (media_keys.count == 0) return 0;
        [media_keys.firstObject getValue:&k size:sizeof k];
        [media_keys removeObjectAtIndex:0];
    }
    *value = k.value;
    return k.key;
}

void jf_now_playing(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len, double duration, double position, double rate) {
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = text(title, title_len);
    info[MPMediaItemPropertyArtist] = text(artist, artist_len);
    info[MPMediaItemPropertyPlaybackDuration] = @(duration);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(position);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(rate);
    info[MPNowPlayingInfoPropertyMediaType] = @(MPNowPlayingInfoMediaTypeVideo);
    center.nowPlayingInfo = info;
    center.playbackState = rate > 0 ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}

void jf_now_playing_art(const uint8_t *image, size_t len) {
    NSImage *img = len ? [[NSImage alloc] initWithData:[NSData dataWithBytes:image length:len]] : nil;
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyArtwork] = img ? [[MPMediaItemArtwork alloc] initWithBoundsSize:img.size requestHandler:^NSImage *(CGSize size) { return img; }] : nil;
    center.nowPlayingInfo = info;
}

void jf_now_playing_clear(void) {
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil;
    MPNowPlayingInfoCenter.defaultCenter.playbackState = MPNowPlayingPlaybackStateStopped;
}

// --- Window, display and cursor

void *blood_mac_nswindow(uint64_t host); // from Blood's `pkg/ui/mac/ui_abi.h`

static NSWindow *window_of(uint64_t host) { return (__bridge NSWindow *)blood_mac_nswindow(host); }

void jf_window_player(uint64_t window, int32_t on, int32_t controls) {
    NSWindow *w = window_of(window);
    for (NSNumber *b in @[ @(NSWindowCloseButton), @(NSWindowMiniaturizeButton), @(NSWindowZoomButton) ])
        [w standardWindowButton:b.unsignedIntegerValue].hidden = on && !controls;
}

int32_t jf_window_fullscreen(uint64_t window) {
    if (window_of(window).styleMask & NSWindowStyleMaskFullScreen) return 1;
    return out_of_window ? 2 : 0;
}

void jf_keep_awake(int32_t on) {
    static IOPMAssertionID held = kIOPMNullAssertionID;
    if (on && held == kIOPMNullAssertionID) {
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("Playing video"), &held);
    } else if (!on && held != kIOPMNullAssertionID) {
        IOPMAssertionRelease(held);
        held = kIOPMNullAssertionID;
    }
}

void jf_hide_cursor(void) { [NSCursor setHiddenUntilMouseMoves:YES]; }

// `SecItemDelete`, which the toolkit uses, refuses an entry made by another build (-25244): signed only
// locally, each build is a different app to macOS. This older call has no such rule, and asks nothing.
void jf_keychain_remove(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: text(service, service_len),
        (__bridge id)kSecAttrAccount: text(account, account_len),
        (__bridge id)kSecReturnRef: @YES,
    };
    CFTypeRef item = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &item) != errSecSuccess) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecKeychainItemDelete((SecKeychainItemRef)item);
#pragma clang diagnostic pop
    CFRelease(item);
}

size_t jf_host_name(uint8_t *dst, size_t cap) {
    NSData *d = [(NSHost.currentHost.localizedName ?: @"Mac") dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = MIN((size_t)d.length, cap);
    memcpy(dst, d.bytes, n);
    return n;
}
