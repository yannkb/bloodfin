// The few macOS services Blood has no package for: waking the UI loop from other threads, a video layer behind
// the UI, keeping the display on, hiding the cursor, full screen, quitting at logout, a panel for long texts,
// and media keys with the Now Playing panel.
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <stdatomic.h>

#include "native.h"

static atomic_bool wake_pending;

// The loop waits for the app's events, so one of those ends the wait. It carries no message, and so by itself
// causes no redraw. Blood wakes its own loop the same way.
void jf_wake(void) {
    if (atomic_exchange(&wake_pending, true)) return; // one in flight is enough
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&wake_pending, false);
        NSEvent *e = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                    windowNumber:0 context:nil subtype:0 data1:0 data2:0];
        if (e) [NSApp postEvent:e atStart:NO];
    });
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
    // The second is the toolkit's own, for when macOS gives up on the way in.
    for (NSNotificationName name in @[ NSWindowDidExitFullScreenNotification, @"BloodUiWindowDidFailToEnterFullScreenNotification" ])
        [c addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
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

// Blood's view, which lies in the window beside our video layer.
static NSView *ui_view(NSWindow *w) {
    for (NSView *v in w.contentView.subviews)
        if ([v.layer isKindOfClass:CAMetalLayer.class]) return v;
    return nil;
}

// Above the window's background and below the UI, which is see-through wherever it draws nothing.
static NSView *video;

// Covered by another window, minimised, hidden, on another space or a display that sleeps: a film goes on, but unseen.
static void look_if_seen(NSWindow *w) { jf_mpv_seen((w.occlusionState & NSWindowOcclusionStateVisible) != 0); }

static void follow_sight(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidChangeOcclusionStateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if (video && video.window == n.object) look_if_seen(n.object);
    }];
}

// What a click means can depend on them, so the loop looks when they change.
static void follow_modifiers(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *e) {
        jf_wake();
        return e;
    }];
}

static bool right_clicked;

// The toolkit passes on no right clicks, and one with Ctrl held is a plain click to it.
static void follow_right_clicks(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown | NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *e) {
        if (e.type == NSEventTypeLeftMouseDown && !(e.modifierFlags & NSEventModifierFlagControl)) return e;
        if (!ui_view(e.window)) return e;
        right_clicked = true;
        jf_wake();
        return nil;
    }];
}

// macOS moves a window by the zone of its title bar, and the toolkit hands it every press there. The release may then never
// come (see `performWindowDragWithEvent:`), and the app would believe the button down until the next click: what was pressed
// stays lit, its tooltip open. A mouse that goes on without a button down gives it away. The release made up for it is far
// outside, so it clicks nothing. It takes the pointer away too, so the move that gave it away comes again behind it. Only for
// presses in that zone: one made up for a slider would set it to its start.
static void follow_presses(void) {
    static __weak NSWindow *pressed;
    enum { made_up = -1 };
    NSEventMask all = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskMouseMoved | NSEventMaskMouseExited;
    [NSEvent addLocalMonitorForEventsMatchingMask:all handler:^NSEvent *(NSEvent *e) {
        if (e.type == NSEventTypeLeftMouseDown) {
            pressed = ui_view(e.window) && e.locationInWindow.y >= NSMaxY(e.window.contentLayoutRect) ? e.window : nil;
        } else if (e.type == NSEventTypeLeftMouseUp) {
            pressed = nil;
            if (e.eventNumber == made_up) return nil; // only the toolkit needs this one
        } else if (pressed && !(NSEvent.pressedMouseButtons & 1)) {
            if (e.type == NSEventTypeMouseMoved) [NSApp postEvent:e atStart:YES];
            [NSApp postEvent:[NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:NSMakePoint(-9999, -9999) modifierFlags:0
                                               timestamp:e.timestamp windowNumber:pressed.windowNumber context:nil
                                             eventNumber:made_up clickCount:1 pressure:0] atStart:YES];
            pressed = nil;
        }
        return e;
    }];
}

// In full screen the title bar is a window of macOS's own over the top of ours. Even while it is hidden, macOS sends it all moves
// once the mouse has touched its place, however far away the mouse goes, until it enters our window anew. The toolkit only hears of
// moves sent to its own windows, so the last tab stayed lit. They are sent again, to our window if that is what is really under
// the mouse.
static void follow_moves(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved handler:^NSEvent *(NSEvent *e) {
        if (!e.window || ui_view(e.window)) return e;
        NSPoint at = [e.window convertPointToScreen:e.locationInWindow];
        NSWindow *under = [NSApp windowWithWindowNumber:[NSWindow windowNumberAtPoint:at belowWindowWithWindowNumber:0]];
        if (ui_view(under))
            [NSApp postEvent:[NSEvent mouseEventWithType:e.type location:[under convertPointFromScreen:at] modifierFlags:e.modifierFlags
                                               timestamp:e.timestamp windowNumber:under.windowNumber context:nil
                                             eventNumber:e.eventNumber clickCount:0 pressure:0] atStart:YES];
        return e;
    }];
}

// The first sound of a process has macOS list the audio plug-ins. macOS ends the service that does so when it is idle and
// memory runs short, and its return took 0.5 to 3 seconds here, up to 10 when it had only just come back. The film's first
// picture waited for that. Asked at the start, a film waits for the rest at most, and the answer holds for as long as the app
// runs. This opens no sound device.
static void look_up_sound(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AudioComponentDescription output = { kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0 };
        AudioComponentFindNext(NULL, &output);
    });
}

int32_t jf_modifiers(void) {
    NSEventModifierFlags f = NSEvent.modifierFlags;
    return (f & NSEventModifierFlagCommand ? 1 : 0) | (f & NSEventModifierFlagShift ? 2 : 0);
}

int32_t jf_right_click(void) {
    bool was = right_clicked;
    right_clicked = false;
    return was;
}

void jf_app_setup(void) {
    if (media_keys) return;
    media_keys = [NSMutableArray array];
    follow_fullscreen();
    follow_right_clicks();
    follow_presses();
    follow_moves();
    follow_modifiers();
    follow_sight();
    look_up_sound();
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

void jf_now_playing(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len, double duration, double position, double rate, int32_t video) {
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = text(title, title_len);
    info[MPMediaItemPropertyArtist] = text(artist, artist_len);
    info[MPMediaItemPropertyPlaybackDuration] = @(duration);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(position);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(rate);
    info[MPNowPlayingInfoPropertyMediaType] = @(video ? MPNowPlayingInfoMediaTypeVideo : MPNowPlayingInfoMediaTypeAudio);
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

uint64_t jf_video_open(uint64_t window) {
    NSView *root = window_of(window).contentView, *ui = ui_view(window_of(window));
    if (!ui) return 0;
    jf_video_close();
    look_if_seen(window_of(window));
    CALayer *l = [CALayer layer];
    l.opaque = YES;
    l.backgroundColor = NSColor.blackColor.CGColor;
    l.contentsGravity = kCAGravityResizeAspect; // while the window is resized, until a frame of the new size is there
    video = [[NSView alloc] initWithFrame:root.bounds];
    video.layer = l;
    video.wantsLayer = YES;
    video.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [root addSubview:video positioned:NSWindowBelow relativeTo:ui];
    return (uint64_t)(uintptr_t)l;
}

void jf_video_close(void) {
    [video removeFromSuperview];
    video = nil;
    jf_mpv_seen(1); // the window isn't followed from here on, and a player without a layer needs its frames
}

void jf_layer_show(void *layer, void *surface) {
    @autoreleasepool {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        ((__bridge CALayer *)layer).contents = (__bridge id)surface;
        [CATransaction commit];
    }
}

void jf_keep_awake(int32_t on) {
    static IOPMAssertionID held = kIOPMNullAssertionID;
    static int32_t what;
    if (on == what) return;
    if (held != kIOPMNullAssertionID) IOPMAssertionRelease(held);
    held = kIOPMNullAssertionID;
    what = on;
    if (on) IOPMAssertionCreateWithName(on == 1 ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep,
                                        kIOPMAssertionLevelOn, on == 1 ? CFSTR("Playing video") : on == 2 ? CFSTR("Playing music") : CFSTR("Downloading"), &held);
}

void jf_window_movable(uint64_t window, int32_t on) { window_of(window).movable = on; }

void jf_window_float(uint64_t window, int32_t on) { window_of(window).level = on ? NSFloatingWindowLevel : NSNormalWindowLevel; }

double jf_free_space(const uint8_t *dir, size_t len) {
    NSURL *u = [NSURL fileURLWithPath:text(dir, len)];
    NSDictionary *v = [u resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey, NSURLVolumeAvailableCapacityKey ] error:nil];
    // The first also counts what macOS would clear away, but is 0 for every disk except the one macOS is on.
    return [v[NSURLVolumeAvailableCapacityForImportantUsageKey] doubleValue] ?: [v[NSURLVolumeAvailableCapacityKey] doubleValue];
}

void jf_open_file(const uint8_t *path, size_t len) { [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:text(path, len)]]; }

// --- Long texts, which the toolkit's one-line fields are no good for

static NSData *edited;

void jf_edit_text(uint64_t window, const uint8_t *title, size_t title_len, const uint8_t *was, size_t was_len) {
    NSWindow *w = window_of(window);
    if (!w) return;
    NSAlert *a = [NSAlert new];
    a.messageText = text(title, title_len);
    [a addButtonWithTitle:@"OK"].keyEquivalent = @""; // Enter starts a new line
    [a addButtonWithTitle:@"Cancel"];
    NSScrollView *box = [NSTextView scrollableTextView];
    box.frame = NSMakeRect(0, 0, 520, 300);
    box.borderType = NSBezelBorder;
    NSTextView *t = box.documentView;
    t.string = text(was, was_len);
    t.font = [NSFont systemFontOfSize:13];
    t.allowsUndo = YES;
    t.richText = t.automaticQuoteSubstitutionEnabled = t.automaticDashSubstitutionEnabled = NO;
    t.textContainerInset = NSMakeSize(4, 6);
    a.accessoryView = box;
    a.window.initialFirstResponder = t;
    [a beginSheetModalForWindow:w completionHandler:^(NSModalResponse r) {
        if (r != NSAlertFirstButtonReturn) return;
        edited = [t.string dataUsingEncoding:NSUTF8StringEncoding];
        jf_wake();
    }];
}

int32_t jf_edited(uint64_t *len) {
    *len = edited.length;
    return edited != nil;
}

void jf_edited_text(uint8_t *dst, size_t cap) {
    [edited getBytes:dst length:MIN(cap, (size_t)edited.length)];
    edited = nil;
}

void jf_hide_cursor(void) { [NSCursor setHiddenUntilMouseMoves:YES]; }

void jf_copy_text(const uint8_t *bytes, size_t len) {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:text(bytes, len) forType:NSPasteboardTypeString];
}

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
