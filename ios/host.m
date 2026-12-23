// Blood's window host for iOS: what `pkg/ui/mac/shell_mac.m` is on macOS, for one window. Blood ships an iOS host too, but that
// one drives an app through callbacks. Bloodfin runs its own loop, as on the Mac, so here `blood_ui_poll` runs UIKit's run loop
// until there is something to do.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <stdatomic.h>

#include "mac/ui_abi.h"
#include "desktop_abi.h"
#include "ios.h"

enum { Tick = 1, Resize, Move, Down, Up, Scroll, Key, Text };
#define HOST 1uLL
#define INBOX 512
// How many of Bloodfin's points a point of the screen is. Its text is meant for a Mac, a little small for a phone.
#define PHONE_ZOOM 0.9

static HostEvent inbox[INBOX];
static uint32_t inbox_len;
static atomic_bool woken;
static BloodView *view;

void jf_wake(void) {
    atomic_store(&woken, true);
    CFRunLoopStop(CFRunLoopGetMain());
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void push(uint32_t kind, uint32_t mods, int32_t a, int32_t b) {
    if (inbox_len < INBOX) inbox[inbox_len++] = (HostEvent){ .kind = kind, .mods = mods, .a = a, .b = b, .t_ns = now() };
    CFRunLoopStop(CFRunLoopGetMain());
}

@interface BloodView ()
- (void)send:(uint32_t)kind at:(CGPoint)p;
- (void)leave;
- (void)showKeyboard;
@end

@implementation BloodView {
    UiMetal *_metal;
    CGFloat _zoom; // logical points per point
    CGSize _laid;
    CADisplayLink *_link;
    __weak UITouch *_finger;
    CGPoint _origin, _last;
    NSTimeInterval _began, _moved;
    CGPoint _speed; // logical points per second
    enum { Pressed, Held, Dragging, Scrolling } _doing;
    BOOL _types, _wantsTypes, _active, _coasts, _held;
    UIGestureRecognizer *_edge;
    CGPoint _tapped;
    NSTimeInterval _tappedAt;
}

+ (Class)layerClass { return CAMetalLayer.class; }

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    _zoom = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? PHONE_ZOOM : 1;
    UIScreenEdgePanGestureRecognizer *edge = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(goBack:)];
    edge.edges = UIRectEdgeLeft;
    _edge = edge;
    self.opaque = NO;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    _link.paused = YES;
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        [self tellSize];
    }];
    return self;
}

// The screen's edge is beside this view where there is a notch.
- (void)didMoveToSuperview { [super didMoveToSuperview]; [self.superview addGestureRecognizer:_edge]; }

- (UiMetal *)metal { return _metal; }
- (CGFloat)pixelsPerPoint { return self.window.screen.scale / _zoom; }
- (void)tellSize { push(Resize, 0, (int32_t)lround(_laid.width * 16), (int32_t)lround(_laid.height * 16)); }

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize s = self.bounds.size;
    if (!self.window || s.width < 1 || s.height < 1) return;
    CGSize laid = CGSizeMake(floor(s.width * _zoom), floor(s.height * _zoom));
    if (_metal && CGSizeEqualToSize(laid, _laid)) return;
    _laid = laid;
    float scale = (float)self.pixelsPerPoint;
    if (_metal) ui_metal_resize(_metal, laid.width, laid.height, scale);
    else _metal = ui_metal_create((__bridge void *)self.layer, laid.width, laid.height, scale, false);
    [self tellSize];
}

- (void)setActive:(BOOL)on { _active = on; _link.paused = !on && !_coasts; }

- (void)tick:(CADisplayLink *)link {
    if (_coasts) {
        double dt = link.targetTimestamp - link.timestamp;
        push(Scroll, UI_WHEEL_PRECISE, (int32_t)lround(_speed.x * dt * 16), (int32_t)lround(_speed.y * dt * 16));
        double keep = pow(0.135, dt * 2); // as slow as UIKit's normal deceleration
        _speed = CGPointMake(_speed.x * keep, _speed.y * keep);
        if (hypot(_speed.x, _speed.y) < 20) { _coasts = NO; [self leave]; [self setActive:_active]; }
    }
    if (_active) push(Tick, 0, 0, 0);
}

// --- Touches. A tap is a click and a drag scrolls, or moves the slider under the finger.

- (CGPoint)at:(UITouch *)t { CGPoint p = [t locationInView:self]; return CGPointMake(p.x * _zoom, p.y * _zoom); }
- (void)send:(uint32_t)kind at:(CGPoint)p { push(kind, 0, (int32_t)lround(p.x * 16), (int32_t)lround(p.y * 16)); }
- (void)leave { push(Move, 0, -16, -16); }

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_finger) return;
    _finger = touches.anyObject;
    _origin = _last = [self at:_finger];
    _began = _moved = _finger.timestamp;
    // Two taps of a finger land further apart than Blood allows for a double click.
    if (_films && _began - _tappedAt < 0.35 && hypot(_origin.x - _tapped.x, _origin.y - _tapped.y) < 30) _origin = _last = _tapped;
    _slides = NO;
    _speed = CGPointZero;
    _coasts = NO;
    _doing = Pressed;
    [self send:Move at:_origin];
    [self send:Down at:_origin];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hold) object:nil];
    if (!_films) [self performSelector:@selector(hold) withObject:nil afterDelay:0.45];
}

// A finger that rests on a title for a while asks for its menu.
- (void)hold {
    if (!_finger || _doing != Pressed) return;
    _held = YES;
    jf_wake();
}
- (void)opened {
    if (!_finger || _doing != Pressed) return;
    _doing = Held; // so letting go is no click
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
}
- (BOOL)takePress {
    BOOL held = _held && _finger && _doing == Pressed;
    _held = NO;
    return held;
}

- (void)goBack:(UIScreenEdgePanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateEnded && [g translationInView:self].x > 60) push(Key, 0, UI_KEY_ESCAPE, 0);
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    CGPoint p = [self at:_finger];
    if ((_doing == Pressed || _doing == Held) && hypot(p.x - _origin.x, p.y - _origin.y) > 8 * _zoom) {
        _doing = _slides ? Dragging : Scrolling;
        if (_doing == Scrolling) push(UI_EV_BLUR, 0, 0, 0); // takes the press back
    }
    if (_doing == Dragging) [self send:Move at:p];
    if (_doing != Scrolling) return;
    double dx = p.x - _last.x, dy = p.y - _last.y, dt = MAX(_finger.timestamp - _moved, 0.001);
    push(Scroll, UI_WHEEL_PRECISE, (int32_t)lround(dx * 16), (int32_t)lround(dy * 16));
    _speed = CGPointMake(_speed.x * 0.4 + dx / dt * 0.6, _speed.y * 0.4 + dy / dt * 0.6);
    _last = p;
    _moved = _finger.timestamp;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    if (_doing == Scrolling) {
        _coasts = _finger.timestamp - _moved < 0.05 && hypot(_speed.x, _speed.y) > 60;
        if (_coasts) _link.paused = NO; else [self leave];
    } else if (_doing == Held) {
        push(UI_EV_BLUR, 0, 0, 0); // it was no click
        [self leave];
    } else {
        BOOL tap = _doing == Pressed;
        [self send:Up at:tap ? _origin : [self at:_finger]];
        [self leave];
        if (tap) { _tapped = _origin; _tappedAt = _finger.timestamp; }
        if (_types && !self.isFirstResponder) [self showKeyboard]; // it went away while the field kept the focus
    }
    _finger = nil;
    [self settleTypes];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    push(UI_EV_BLUR, 0, 0, 0);
    [self leave];
    _finger = nil;
    [self settleTypes];
}

// --- The keyboard, up while a field of the app has the focus.

- (void)setTypes:(BOOL)on {
    _wantsTypes = on;
    if (on || !_finger) [self settleTypes]; // a button must not move away from under the finger
}
- (void)settleTypes {
    if (_wantsTypes == _types) return;
    _types = _wantsTypes;
    [self showKeyboard];
}
- (void)showKeyboard {
    // Not from within the app's own frame: the keyboard changes the layout.
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL on = self->_types;
        (on ? self.whole : self.aboveKeyboard).active = NO;
        (on ? self.aboveKeyboard : self.whole).active = YES;
        if (on) [self becomeFirstResponder]; else [self resignFirstResponder];
    });
}
- (BOOL)canBecomeFirstResponder { return _types; }
- (BOOL)hasText { return YES; }
- (void)deleteBackward { push(Key, 0, UI_KEY_BACKSPACE, 0); }
- (void)insertText:(NSString *)text {
    NSData *d = [text dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
    const uint32_t *c = d.bytes;
    for (NSUInteger i = 0; i < d.length / 4; i++) {
        if (c[i] == '\n') push(Key, 0, UI_KEY_ENTER, 0);
        else if (c[i] == '\t') push(Key, 0, UI_KEY_TAB, 0);
        else push(Text, 0, 0, (int32_t)c[i]);
    }
}
- (UIKeyboardAppearance)keyboardAppearance { return UIKeyboardAppearanceDark; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextSpellCheckingType)spellCheckingType { return UITextSpellCheckingTypeNo; }
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
@end

#if TARGET_OS_SIMULATOR
// A finger for tests, at a place in the view.
@interface Finger : UITouch
@property(nonatomic) CGPoint place;
@end
@implementation Finger
- (CGPoint)locationInView:(UIView *)v { return self.place; }
- (NSTimeInterval)timestamp { return CACurrentMediaTime(); }
@end

// Tests: the simulator has no way to tap from the command line. Reads lines from the file in JF_DRIVE and empties it:
// `down X Y`, `drag X Y`, `up`, `tap X Y`, `scroll X Y DX DY` in Blood's points, `type TEXT`, `enter`, `turn up`, `turn side`.
static void drive(void) {
    NSString *path = NSProcessInfo.processInfo.environment[@"JF_DRIVE"];
    if (!path) return;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!all.length) return;
        [@"" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
            float x, y, dx, dy;
            static Finger *finger;
            NSSet *all = finger ? [NSSet setWithObject:finger] : nil;
            if (sscanf(line.UTF8String, "down %f %f", &x, &y) == 2) {
                finger = [Finger new];
                finger.place = CGPointMake(x / PHONE_ZOOM, y / PHONE_ZOOM);
                [view touchesBegan:[NSSet setWithObject:finger] withEvent:nil];
            } else if (finger && sscanf(line.UTF8String, "drag %f %f", &x, &y) == 2) {
                finger.place = CGPointMake(x / PHONE_ZOOM, y / PHONE_ZOOM);
                [view touchesMoved:all withEvent:nil];
            } else if (finger && [line isEqual:@"up"]) [view touchesEnded:all withEvent:nil];
            if (sscanf(line.UTF8String, "tap %f %f", &x, &y) == 2) {
                [view send:Move at:CGPointMake(x, y)]; [view send:Down at:CGPointMake(x, y)]; [view send:Up at:CGPointMake(x, y)]; [view leave];
            } else if (sscanf(line.UTF8String, "scroll %f %f %f %f", &x, &y, &dx, &dy) == 4) {
                [view send:Move at:CGPointMake(x, y)]; push(Scroll, UI_WHEEL_PRECISE, dx * 16, dy * 16);
            } else if ([line hasPrefix:@"type "]) [view insertText:[line substringFromIndex:5]];
            else if ([line isEqual:@"enter"]) [view insertText:@"\n"];
            else if ([line hasPrefix:@"turn "]) [view.window.windowScene requestGeometryUpdateWithPreferences:[[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:[line hasSuffix:@"up"] ? UIInterfaceOrientationMaskPortrait : UIInterfaceOrientationMaskLandscapeRight] errorHandler:nil];
        }
    }];
}
#endif

void blood_host_use(BloodView *v) {
    view = v;
#if TARGET_OS_SIMULATOR
    drive();
#endif
}
BloodView *blood_host_view(void) { return view; }
static UiMetal *metal(uint64_t h) { return h == HOST ? view.metal : NULL; }
static bool in_front(void) { return UIApplication.sharedApplication.applicationState != UIApplicationStateBackground; }

// --- Window

uint64_t blood_ui_capabilities(void) { return UI_CAP_TRIS | UI_CAP_ICONS | UI_CAP_EXTERNAL_TEX | UI_CAP_IME; } // without IME, Blood never tells when a field has the focus
uint64_t blood_ui_now_ns(void) { return now(); }
uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t n, uint64_t kind) {
    [view.window layoutIfNeeded];
    if (!view.metal) return 0;
    push(UI_EV_FOCUS, 0, 0, 0);
    [view tellSize];
    return HOST;
}
uint64_t blood_ui_close(uint64_t h) { return 0; }
uint64_t blood_ui_set_visible(uint64_t h, uint64_t on) { return 1; }
uint64_t blood_ui_set_title(uint64_t h, const uint8_t *t, uint64_t n) { return 1; }
uint64_t blood_ui_set_theme(uint64_t h, uint64_t light) { return 1; }
uint64_t blood_ui_set_window_level(uint64_t h, uint64_t level) { return 0; }
void blood_ui_set_logical_size(uint64_t h, uint32_t w, uint32_t hh) { [view tellSize]; } // the screen decides
uint64_t blood_ui_set_min_size(uint64_t h, float w, float hh) { return 1; }
uint64_t blood_ui_set_overlay_hits(uint64_t h, const ClipRect *r, uint64_t n, uint64_t blocking) { return 1; }
uint64_t blood_ui_set_panel_origin(uint64_t h, float x, float y) { return 0; }
uint64_t blood_ui_set_screen_share_private(uint64_t h, uint64_t on) { return 0; }
uint64_t blood_ui_toggle_fullscreen(uint64_t h) { return 0; }
uint64_t blood_ui_window_display(uint64_t h, DisplayMetrics *out, uint64_t n) {
    if (h != HOST || !out || !n) return 0;
    CGSize s = view.bounds.size;
    memset(out, 0, sizeof *out);
    out->frame = out->visible = (blood_f32x4){ 0, 0, (float)s.width, (float)s.height };
    out->scale = (float)view.pixelsPerPoint;
    out->flags = UI_DISPLAY_IS_PRIMARY;
    return 1;
}

// --- The loop

static uint64_t drain(HostEvent *ev, uint64_t cap) {
    uint32_t n = (uint32_t)MIN(cap, (uint64_t)inbox_len);
    memcpy(ev, inbox, n * sizeof *ev);
    inbox_len -= n;
    memmove(inbox, inbox + n, inbox_len * sizeof *ev);
    return n;
}

static void turn(uint64_t wait_ms) {
    double until = CACurrentMediaTime() + MIN(wait_ms, 60000uLL) / 1000.0;
    @autoreleasepool {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false); // what UIKit has waiting, even when nothing waits for the app
        for (;;) {
            double left = until - CACurrentMediaTime();
            if (inbox_len || atomic_exchange(&woken, false) || left <= 0) return;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, left, true);
        }
    }
}

uint64_t blood_ui_poll(uint64_t h, uint64_t wait_ms, HostEvent *ev, uint64_t cap) {
    turn(wait_ms);
    return drain(ev, cap);
}
uint64_t blood_ui_poll_live(uint64_t h, uint64_t wait_ms, HostEvent *ev, uint64_t cap, UiLiveEventFn live, uint64_t ctx) { return blood_ui_poll(h, wait_ms, ev, cap); }
void blood_ui_wait(uint64_t wait_ms) { turn(MIN(wait_ms, 2000uLL)); }
uint64_t blood_ui_watch_fd(uint64_t h, int32_t fd, uint32_t kind) { return 0; }
uint64_t blood_ui_rearm_fd(uint64_t w) { return 0; }
uint64_t blood_ui_unwatch_fd(uint64_t w) { return 0; }

// --- Drawing

uint64_t blood_ui_present_frame(uint64_t h, const QuadInst *q, uint64_t nq, const TriInst *t, uint64_t nt, const IconRun *ic, uint64_t ni,
    const TextRun *r, uint64_t nr, const uint8_t *text, uint64_t len, const StrokeInst *s, uint64_t ns, const ImageInst *im, uint64_t nm,
    const ClipRect *c, uint64_t nc, uint64_t flags, uint64_t sidebar) {
    UiMetal *m = metal(h);
    if (!m) return 0;
    view.active = (flags & 1) != 0;
    if (!in_front()) return 0; // iOS ends an app that draws from the background; becoming active asks for a new frame
    @autoreleasepool {
        return ui_metal_render_frame(m, q, (uint32_t)nq, t, (uint32_t)nt, ic, (uint32_t)ni, r, (uint32_t)nr, text, len, s, (uint32_t)ns,
                                     im, (uint32_t)nm, c, (uint32_t)nc, 0, flags & UI_PRESENT_OFFSCREEN ? UI_METAL_FRAME_OFFSCREEN : 0u);
    }
}
uint64_t blood_ui_gpu_fence(uint64_t h, uint64_t token) { UiMetal *m = metal(h); return m ? ui_metal_gpu_fence(m, token) : 0; }
uint64_t blood_ui_font(uint64_t h, uint64_t face, const uint8_t *spec, uint64_t n, uint64_t weight) {
    UiMetal *m = metal(h);
    return m && face <= 255 && ui_metal_register_face(m, (uint32_t)face, spec, n, (uint32_t)MIN(weight, 3uLL));
}
float blood_ui_measure_text(uint64_t h, const uint8_t *t, uint64_t n, float pt, uint64_t weight, const uint8_t *family, uint64_t fn) {
    UiMetal *m = metal(h);
    @autoreleasepool { return m ? ui_metal_measure_text(m, t, n, pt, (uint32_t)weight, family, fn) : 0; }
}
uint64_t blood_ui_font_metrics(uint64_t h, float pt, uint64_t face, float *out, uint64_t cap) {
    UiMetal *m = metal(h);
    float got[4];
    if (!m || cap < 4 || !ui_metal_font_metrics(m, pt, (uint32_t)face, got)) return 0;
    memcpy(out, got, sizeof got);
    return 4;
}
uint64_t blood_ui_image(uint64_t h, uint64_t id, const uint8_t *px, uint64_t n, uint64_t w, uint64_t hh) {
    UiMetal *m = metal(h);
    @autoreleasepool { return m ? ui_metal_upload_image(m, (uint32_t)id, px, n, (uint32_t)w, (uint32_t)hh) : 0; }
}
uint64_t blood_ui_image_release(uint64_t h, uint64_t id) {
    UiMetal *m = metal(h);
    if (!m || !id) return 0;
    ui_metal_release_image(m, (uint32_t)id);
    return 1;
}
uint64_t blood_ui_upload_external_pixels(uint64_t h, uint64_t slot, const uint8_t *px, uint64_t n, uint64_t w, uint64_t hh, uint64_t row, uint64_t order) {
    UiMetal *m = metal(h);
    return m && slot && slot <= UI_MAX_EXTERNAL && ui_metal_upload_external(m, (uint32_t)slot, px, n, (uint32_t)w, (uint32_t)hh, row, (uint32_t)order);
}
uint64_t blood_ui_clear_external_texture(uint64_t h, uint64_t slot) {
    UiMetal *m = metal(h);
    return m && slot && slot <= UI_MAX_EXTERNAL && ui_metal_clear_external(m, (uint32_t)slot);
}

// --- Text and the clipboard. TODO: VoiceOver, and marked text (Japanese, Chinese).

uint64_t blood_ui_a11y_update(uint64_t h, const A11yNode *n, uint64_t c, const uint64_t *gone, uint64_t gc, const uint8_t *t, uint64_t tn, uint64_t focus, uint64_t changed) { return 1; }
uint64_t blood_ui_set_ime_cursor(uint64_t h, const ImeCursor *c, uint64_t n) {
    if (h != HOST || !c || !n) return 0;
    view.types = c->active != 0;
    return 1;
}
uint64_t blood_ui_ime_preedit(uint64_t h, uint8_t *out, uint64_t cap) { return 0; }
uint64_t blood_ui_ime_commit(uint64_t h, uint8_t *out, uint64_t cap) { return 0; }
uint64_t blood_ui_clipboard_read(uint64_t h, uint8_t *out, uint64_t cap) {
    NSData *d = [UIPasteboard.generalPasteboard.string dataUsingEncoding:NSUTF8StringEncoding];
    if (!out || !cap) return d.length;
    if (!d.length || d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return d.length;
}
uint64_t blood_ui_clipboard_write(uint64_t h, const uint8_t *t, uint64_t n) {
    UIPasteboard.generalPasteboard.string = [[NSString alloc] initWithBytes:t length:n encoding:NSUTF8StringEncoding] ?: @"";
    return 1;
}

// --- `ui.desktop`; the Keychain part is Blood's own `keychain_darwin.m`. TODO: choosing files.

int32_t blood_ui_desktop_open_files(const uint8_t *t, uint64_t tn, const uint8_t *p, uint64_t pn, const uint8_t *d, uint64_t dn, const uint8_t *e, uint64_t en,
    uint32_t flags, uint64_t *token, uint64_t *len) { *token = *len = 0; return BLOOD_DESKTOP_ERR_UNSUPPORTED; }
uint64_t blood_ui_desktop_result_copy(uint64_t token, uint8_t *out, uint64_t cap) { return 0; }
void blood_ui_desktop_result_free(uint64_t token) {}
int32_t blood_ui_desktop_reveal_file(const uint8_t *p, uint64_t n) { return BLOOD_DESKTOP_ERR_UNSUPPORTED; }
int32_t blood_ui_desktop_open_url(const uint8_t *u, uint64_t n) {
    NSURL *url = [NSURL URLWithString:[[NSString alloc] initWithBytes:u length:n encoding:NSUTF8StringEncoding] ?: @""];
    if (!url) return BLOOD_DESKTOP_ERR_INVALID_URL;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    return BLOOD_DESKTOP_OK;
}
