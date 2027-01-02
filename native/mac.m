// The few macOS services Blood has no package for: waking the UI loop from other threads, a video layer behind
// the UI, picture in picture, keeping the display on, hiding the cursor, full screen, quitting at logout, a panel
// for long texts, and media keys with the Now Playing panel.
#import <AVKit/AVKit.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <IOSurface/IOSurface.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Network/Network.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <stdatomic.h>
#include <sys/sysctl.h>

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

// The toolkit takes the window's empty toolbar away in full screen by itself.
static void follow_fullscreen(void) {
    NSNotificationCenter *c = NSNotificationCenter.defaultCenter;
    [c addObserverForName:NSWindowWillEnterFullScreenNotification object:nil queue:nil usingBlock:^(NSNotification *n) { out_of_window = true; }];
    // The second is the toolkit's own, for when macOS gives up on the way in.
    for (NSNotificationName name in @[ NSWindowDidExitFullScreenNotification, @"BloodUiWindowDidFailToEnterFullScreenNotification" ])
        [c addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            out_of_window = false;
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
static AVPictureInPictureController *small; // see `jf_small_open`

// Covered by another window, minimised, hidden, on another space or a display that sleeps: a film goes on, but unseen.
static bool in_sight(NSWindow *w) { return (w.occlusionState & NSWindowOcclusionStateVisible) != 0; }

static void look_if_seen(NSWindow *w) { jf_mpv_seen(small || in_sight(w)); }

static bool away; // the user went from this app to another one

static void follow_sight(void) {
    NSNotificationCenter *c = NSNotificationCenter.defaultCenter;
    [c addObserverForName:NSWindowDidChangeOcclusionStateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        // Without a film too: what was got ready goes when the window can't be seen.
        if (video && video.window == n.object) look_if_seen(n.object);
        jf_wake();
    }];
    [c addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) { away = true; jf_wake(); }];
    [c addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) { away = false; jf_wake(); }];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { jf_wake(); }];
}

static bool costly; // the line is expensive, as a phone's, or in Low Data Mode

// What `jf_holds_back` goes by changes on its own, so the loop looks when it does.
static void follow_means(void) {
    static nw_path_monitor_t line;
    line = nw_path_monitor_create();
    nw_path_monitor_set_queue(line, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(line, ^(nw_path_t path) {
        costly = nw_path_is_expensive(path) || nw_path_is_constrained(path);
        jf_wake();
    });
    nw_path_monitor_start(line);
    static dispatch_source_t memory;
    memory = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
    dispatch_source_set_event_handler(memory, ^{ jf_wake(); });
    dispatch_resume(memory);
}

static bool memory_short(void) {
    int level = 0;
    size_t size = sizeof level;
    return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, NULL, 0) == 0 && level > 1; // 1 is normal
}

// What a click means can depend on them, so the loop looks when they change.
static void follow_modifiers(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *e) {
        jf_wake();
        return e;
    }];
}

static bool right_clicked;

// To the toolkit a click with Ctrl held is a plain one. So both kinds of right click are taken from it here.
static void follow_right_clicks(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown | NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *e) {
        if (e.type == NSEventTypeLeftMouseDown && !(e.modifierFlags & NSEventModifierFlagControl)) return e;
        if (!ui_view(e.window)) return e;
        right_clicked = true;
        jf_wake();
        return nil;
    }];
}

// In full screen the title bar is a window of macOS's own over the top of ours. Even while it is hidden, macOS sends it all moves
// once the mouse has touched its place, however far away the mouse goes, until it enters our window anew. The toolkit only hears of
// moves sent to its own windows, so the last tab stayed lit. After full screen macOS may go on naming the window that was under the
// mouse on the way out, often one of another app: such moves come without a window, until the next click. All of these are sent
// again, to our window if that is what is really under the mouse.
static void follow_moves(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved handler:^NSEvent *(NSEvent *e) {
        if (ui_view(e.window)) return e;
        NSPoint at = e.window ? [e.window convertPointToScreen:e.locationInWindow] : NSEvent.mouseLocation;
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

int32_t jf_has_output(const uint8_t *id, size_t len) {
    @autoreleasepool {
        CFStringRef name = (__bridge CFStringRef)text(id, len);
        AudioObjectPropertyAddress what = { kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID found = kAudioObjectUnknown;
        UInt32 size = sizeof found;
        // Without an answer mpv may as well try.
        return AudioObjectGetPropertyData(kAudioObjectSystemObject, &what, sizeof name, &name, &size, &found) != noErr || found != kAudioObjectUnknown;
    }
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
    follow_moves();
    follow_modifiers();
    follow_sight();
    follow_means();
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

// The interface's thread has no pool of its own: without these, a cover stayed for each title it played.
void jf_now_playing(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len, double duration, double position, double rate, int32_t video) {
    @autoreleasepool {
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
}

void jf_now_playing_art(const uint8_t *image, size_t len) {
    @autoreleasepool {
        NSImage *img = len ? [[NSImage alloc] initWithData:[NSData dataWithBytes:image length:len]] : nil;
        MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
        NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy] ?: [NSMutableDictionary dictionary];
        info[MPMediaItemPropertyArtwork] = img ? [[MPMediaItemArtwork alloc] initWithBoundsSize:img.size requestHandler:^NSImage *(CGSize size) { return img; }] : nil;
        center.nowPlayingInfo = info;
    }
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

// --- Picture in picture: the film in a small window of macOS's own, above those of all apps and on every space. macOS
// takes frames for it only through a layer of its own kind, which lies over the film's usual one for as long.

static AVSampleBufferDisplayLayer *small_layer;
static __weak CALayer *small_film; // the part of it with the picture, which macOS moves to the small window
static CALayer *small_old; // the one before: it stays until the usual layer has a frame, as that still shows the picture from before
static atomic_bool small_lingers;
static CMVideoDimensions small_size; // of its frames: as wide as macOS lets it become, half a screen
static atomic_bool small_waits; // for the first frame of that size, to open with it
static bool small_there; // from `jf_small_open` until macOS has put it away
static bool small_out; // the user sees it
static bool small_ends; // the app puts it away, and not the user
static double small_length, small_pace, small_shape; // what `jf_small_tell` said
static bool small_paused, small_asked; // as its buttons have it, and as the app was asked last

// While the film is small, macOS has it in a window of this app that nobody sees, and copies that into its own. It (27.3) leaves the film there as
// large as it was here, and cuts off what lies beyond the edge, subtitles too. To be called when one of the sizes may have changed.
static void small_fit(void) {
    CALayer *l = small_film;
    while (l && ![l.delegate isKindOfClass:NSView.class]) l = l.superlayer;
    NSWindow *w = ((NSView *)l.delegate).window;
    if (!w || w == video.window) return; // it isn't there yet, or not any more
    // An ordinary window would keep the user on its space when they come back to the app, and away from the one where the film is full screen.
    w.collectionBehavior = NSWindowCollectionBehaviorTransient;
    CALayer *all = w.contentView.layer;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [small_layer setNeedsLayout]; // puts the film in the middle of `small_film` again
    [small_layer layoutIfNeeded];
    all.backgroundColor = NSColor.blackColor.CGColor;
    all.sublayerTransform = CATransform3DIdentity;
    CGRect film = AVMakeRectWithAspectRatioInsideRect(CGSizeMake(small_size.width, small_size.height), small_film.bounds), room = all.bounds;
    film = [small_film convertRect:film toLayer:all];
    CGFloat x = room.size.width / film.size.width, y = room.size.height / film.size.height;
    if (fabs(x / y - 1) > 0.01) x = y = MIN(x, y); // less than that is only macOS rounding the size of its window: fill it
    CATransform3D t = CATransform3DMakeTranslation(CGRectGetMidX(room), CGRectGetMidY(room), 0);
    all.sublayerTransform = CATransform3DTranslate(CATransform3DScale(t, x, y, 1), -CGRectGetMidX(film), -CGRectGetMidY(film), 0);
    [CATransaction commit];
}

static void small_gone(void) {
    atomic_store(&small_waits, false);
    small_there = small_out = false;
    jf_wake();
}

@interface JfSmall : NSObject <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate>
@end
@implementation JfSmall
- (void)windowDidResize:(NSNotification *)n { small_fit(); } // of the small one, or of the app's own, which the film goes by there
// Its buttons work as media keys do. To skip, macOS pauses and plays on at once, which comes to nothing here.
- (void)pictureInPictureController:(AVPictureInPictureController *)c setPlaying:(BOOL)on {
    small_paused = !on;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (small_paused == small_asked) return;
        small_asked = small_paused;
        press(small_paused ? JF_KEY_PAUSE : JF_KEY_PLAY, 0);
    });
}
- (void)pictureInPictureController:(AVPictureInPictureController *)c skipByInterval:(CMTime)by completionHandler:(void (^)(void))done {
    press(JF_KEY_SKIP, CMTimeGetSeconds(by));
    done();
}
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)c { return small_paused; }
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)c {
    // One without an end is live to macOS, with nothing to skip.
    return small_length > 0 ? CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(small_length, 600)) : CMTimeRangeMake(kCMTimeNegativeInfinity, kCMTimePositiveInfinity);
}
// It comes once and goes by the size of the app's own window, so it says nothing of the small one's.
- (void)pictureInPictureController:(AVPictureInPictureController *)c didTransitionToRenderSize:(CMVideoDimensions)size {}
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)c {
    if (small_ends) { [c stopPictureInPicture]; return; }
    small_out = true;
    jf_mpv_seen(1); // a paused film sends no other frame, and the one from before may not show
    jf_wake();
}
- (void)pictureInPictureController:(AVPictureInPictureController *)c failedToStartPictureInPictureWithError:(NSError *)e {
    fprintf(stderr, "jf-small: %s\n", e.localizedDescription.UTF8String);
    small_gone();
}
- (void)pictureInPictureController:(AVPictureInPictureController *)c restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))done {
    // Comes for each `stopPictureInPicture` as well, as at the end of a film, when nobody asked for this app.
    if (!small_ends) {
        small_ends = true;
        jf_wake();
        [NSApp activateIgnoringOtherApps:YES];
        [video.window makeKeyAndOrderFront:nil];
    }
    done(YES);
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)c {
    if (!small_ends) press(JF_KEY_PAUSE, 0); // the user closed it
    small_gone();
}
@end

int32_t jf_is_away(void) { return away; }

int32_t jf_holds_back(uint64_t window) {
    NSWindow *w = window_of(window);
    return NSApp.hidden || w.miniaturized || (w && !in_sight(w)) || costly || memory_short();
}

int32_t jf_is_covered(uint64_t window) {
    NSWindow *w = window_of(window);
    if (NSApp.hidden || w.miniaturized) return 0;
    if (!in_sight(w) || !w.onActiveSpace) return 1;
    // From the front to the back, this window last.
    NSArray<NSDictionary *> *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow | kCGWindowListOptionIncludingWindow, (CGWindowID)w.windowNumber));
    CGRect film = CGRectNull, other;
    for (NSDictionary *o in all.reverseObjectEnumerator) {
        NSDictionary *place = o[(__bridge id)kCGWindowBounds];
        if (!place || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)place, &other)) continue;
        if ([o[(__bridge id)kCGWindowNumber] integerValue] == w.windowNumber) film = CGRectInset(other, other.size.width / 10, other.size.height / 10);
        // The Dock, the menu bar, notices and the like come and go above all windows.
        else if ([o[(__bridge id)kCGWindowLayer] intValue] < CGWindowLevelForKey(kCGDockWindowLevelKey) && [o[(__bridge id)kCGWindowAlpha] doubleValue] > 0
            && [o[(__bridge id)kCGWindowOwnerPID] intValue] != getpid() && CGRectIntersectsRect(film, other)) return 1;
    }
    return 0;
}

uint64_t jf_small_open(void) {
    jf_small_close();
    if (!video || !AVPictureInPictureController.isPictureInPictureSupported) return 0;
    static JfSmall *listener; // the controller doesn't keep it
    if (!listener) {
        listener = [JfSmall new];
        [NSNotificationCenter.defaultCenter addObserver:listener selector:@selector(windowDidResize:) name:NSWindowDidResizeNotification object:nil];
    }
    small_layer = [AVSampleBufferDisplayLayer layer];
    small_film = small_layer.sublayers.firstObject;
    small_film.zPosition = 1; // or a black layer of macOS's covers the top of it there
    small_layer.frame = video.bounds;
    small_layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    small_layer.backgroundColor = NSColor.blackColor.CGColor;
    CMTimebaseRef clock = NULL;
    CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &clock);
    small_layer.controlTimebase = clock;
    if (clock) CFRelease(clock);
    [video.layer addSublayer:small_layer];
    small = [[AVPictureInPictureController alloc] initWithContentSource:[[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:small_layer playbackDelegate:listener]];
    small.delegate = listener;
    small_there = true;
    small_ends = small_out = false;
    small_length = small_pace = small_shape = 0;
    small_paused = small_asked = true; // as it is at a pace of 0
    int32_t side = (int32_t)(video.window.screen.frame.size.width * video.window.backingScaleFactor / 2) ?: 960;
    small_size = (CMVideoDimensions){ side, side * 9 / 16 };
    atomic_store(&small_waits, true);
    jf_mpv_seen(1);
    return (uint64_t)(uintptr_t)small_layer;
}

int32_t jf_small_shows(uint32_t *w, uint32_t *h) {
    if (!small_there) return 0;
    *w = (uint32_t)small_size.width;
    *h = (uint32_t)small_size.height;
    return small_out && !small_ends ? 2 : 1;
}

void jf_small_tell(double position, double length, double pace, double shape) {
    CMTimebaseRef clock = small_layer.controlTimebase;
    if (!clock) return;
    // Between two of these calls macOS counts on by itself.
    if (pace != small_pace || fabs(CMTimeGetSeconds(CMTimebaseGetTime(clock)) - position) > 0.5)
        CMTimebaseSetRateAndAnchorTime(clock, pace, CMTimeMakeWithSeconds(position, 600), CMClockGetTime(CMClockGetHostTimeClock()));
    bool news = (pace == 0) != (small_pace == 0) || length != small_length;
    small_length = length;
    small_pace = pace;
    if (news) small_paused = small_asked = pace == 0;
    if (shape != small_shape && shape > 0 && isfinite(shape)) {
        small_shape = shape;
        double side = MAX(small_size.width, small_size.height);
        small_size = (CMVideoDimensions){ MAX((int32_t)(shape < 1 ? side * shape : side), 2), MAX((int32_t)(shape < 1 ? side : side / shape), 2) };
    }
    if (news) [small invalidatePlaybackState];
}

void jf_small_end(void) {
    if (small_ends) return;
    small_ends = true;
    if (atomic_load(&small_waits)) small_gone();
    else if (small.pictureInPictureActive) [small stopPictureInPicture]; // else once it has opened
}

void jf_small_close(void) {
    if (!small) return;
    small_ends = true;
    if (small.pictureInPictureActive) {
        // It flies to where its layer is: into a corner, and not as large as the film was over what the user looks at now.
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        small_layer.frame = CGRectMake(video.bounds.size.width - 1, video.bounds.size.height - 1, 1, 1);
        [CATransaction commit];
        [small stopPictureInPicture];
    }
    small.delegate = nil;
    AVPictureInPictureController *going = small; // macOS forgets its window when the controller is gone too soon
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ (void)going; });
    small = nil;
    [small_old removeFromSuperlayer];
    small_old = small_layer;
    small_layer = nil;
    small_film = nil;
    atomic_store(&small_lingers, true);
    small_gone();
    if (video) look_if_seen(video.window);
}

// From the render thread, as is all of `jf_layer_show`.
static void show_small(AVSampleBufferDisplayLayer *l, IOSurfaceRef surface) {
    CVPixelBufferRef frame = NULL;
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    AVSampleBufferVideoRenderer *r = l.sampleBufferRenderer;
    if (CVPixelBufferCreateWithIOSurface(NULL, surface, NULL, &frame) != kCVReturnSuccess) return;
    CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    CMSampleTimingInfo now = { kCMTimeInvalid, CMTimebaseGetTime(r.timebase), kCMTimeInvalid };
    if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, frame, &format) == noErr && CMSampleBufferCreateReadyWithImageBuffer(NULL, frame, format, &now, &sample) == noErr) {
        CFMutableDictionaryRef how = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(CMSampleBufferGetSampleAttachmentsArray(sample, true), 0);
        CFDictionarySetValue(how, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue); // mpv has kept the time already
        if (r.status == AVQueuedSampleBufferRenderingStatusFailed) [r flush];
        [r enqueueSampleBuffer:sample];
    }
    if (sample) CFRelease(sample);
    if (format) CFRelease(format);
    CFRelease(frame);
    int32_t w = (int32_t)IOSurfaceGetWidth(surface), h = (int32_t)IOSurfaceGetHeight(surface);
    dispatch_async(dispatch_get_main_queue(), ^{
        // macOS changes the size of the film just after it has moved it, and whenever that of its frames changes.
        if (!CGSizeEqualToSize(small_film.bounds.size, small_layer.bounds.size)) small_fit();
        // Its shape is that of the first frame.
        if (w == small_size.width && h == small_size.height && atomic_exchange(&small_waits, false)) [small startPictureInPicture];
    });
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
    jf_small_close();
    // The layer outlives its view here, and the window server's copy of it too: every film would leave its last frame in
    // memory. The server only hears of a change while the layer is still in the window.
    video.layer.contents = nil;
    [CATransaction flush];
    [video removeFromSuperview];
    video = nil;
    small_old = nil;
    jf_mpv_seen(1); // the window isn't followed from here on, and a player without a layer needs its frames
}

void jf_layer_show(void *layer, void *surface) {
    @autoreleasepool {
        if ([(__bridge id)layer isKindOfClass:AVSampleBufferDisplayLayer.class]) { show_small((__bridge id)layer, surface); return; }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        ((__bridge CALayer *)layer).contents = (__bridge id)surface;
        [CATransaction commit];
        if (atomic_exchange(&small_lingers, false)) dispatch_async(dispatch_get_main_queue(), ^{ [small_old removeFromSuperlayer]; small_old = nil; });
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
        if (r == NSAlertFirstButtonReturn) edited = [t.string dataUsingEncoding:NSUTF8StringEncoding];
        jf_wake();
    }];
}

int32_t jf_has_sheet(uint64_t window) { return window_of(window).attachedSheet != nil; }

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
