// What `native/mac.m` does, for iOS, and the app's start. The things only a Mac has (cursor, right click, full screen,
// floating windows) do nothing here.
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>

#include "ios.h"
#include "native.h"

uint8_t jf_main(void); // src/ios.blood

static NSString *text(const uint8_t *s, size_t n) { return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @""; }
static UIViewController *root(void) { return blood_host_view().window.rootViewController; }

// --- Media keys: the lock screen, the Control Centre and headphones

typedef struct { int32_t key; double value; } MediaKey;
static NSMutableArray<NSValue *> *media_keys;

static MPRemoteCommandHandlerStatus press(int32_t key, double value) {
    MediaKey k = { key, value };
    @synchronized(media_keys) { [media_keys addObject:[NSValue valueWithBytes:&k objCType:@encode(MediaKey)]]; }
    jf_wake();
    return MPRemoteCommandHandlerStatusSuccess;
}

void jf_app_setup(void) {
    if (media_keys) return;
    media_keys = [NSMutableArray array];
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
}

void jf_now_playing_art(const uint8_t *image, size_t len) {
    UIImage *img = len ? [UIImage imageWithData:[NSData dataWithBytes:image length:len]] : nil;
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyArtwork] = img ? [[MPMediaItemArtwork alloc] initWithBoundsSize:img.size requestHandler:^UIImage *(CGSize size) { return img; }] : nil;
    center.nowPlayingInfo = info;
}

void jf_now_playing_clear(void) { MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil; }

// --- The film, behind the UI

@interface FilmView : UIView
@end
@implementation FilmView
+ (Class)layerClass { return CAMetalLayer.class; }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat s = self.window.screen.scale ?: self.traitCollection.displayScale;
    self.layer.contentsScale = s;
    ((CAMetalLayer *)self.layer).drawableSize = CGSizeMake(self.bounds.size.width * s, self.bounds.size.height * s); // mpv follows it
}
@end

static FilmView *film;

CAMetalLayer *jf_film_layer(void) {
    if (!film) {
        UIView *all = root().view;
        film = [[FilmView alloc] initWithFrame:all.bounds];
        film.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        film.backgroundColor = UIColor.blackColor;
        film.userInteractionEnabled = NO;
        film.hidden = YES;
        ((CAMetalLayer *)film.layer).framebufferOnly = YES;
        [all insertSubview:film atIndex:0];
        [film layoutIfNeeded];
    }
    return (CAMetalLayer *)film.layer;
}

uint64_t jf_video_open(uint64_t window) {
    CALayer *l = jf_film_layer();
    film.hidden = NO;
    return (uint64_t)(uintptr_t)l;
}
void jf_video_close(void) { film.hidden = YES; }
void jf_layer_show(void *layer, void *surface) {} // mpv draws into the layer itself

void jf_keep_awake(int32_t on) { UIApplication.sharedApplication.idleTimerDisabled = on == 1; }

// --- Texts and files

static NSData *edited;

@interface Editor : UIViewController
@property(nonatomic) UITextView *box;
@end
@implementation Editor
- (void)loadView { self.view = self.box; }
- (void)done { edited = [self.box.text dataUsingEncoding:NSUTF8StringEncoding]; [self cancel]; jf_wake(); }
- (void)cancel { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

void jf_edit_text(uint64_t window, const uint8_t *title, size_t title_len, const uint8_t *was, size_t was_len) {
    Editor *e = [Editor new];
    e.box = [UITextView new];
    e.box.text = text(was, was_len);
    e.box.font = [UIFont systemFontOfSize:16];
    e.title = text(title, title_len);
    e.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:e action:@selector(cancel)];
    e.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:e action:@selector(done)];
    [root() presentViewController:[[UINavigationController alloc] initWithRootViewController:e] animated:YES completion:nil];
}
int32_t jf_edited(uint64_t *len) { *len = edited.length; return edited != nil; }
void jf_edited_text(uint8_t *dst, size_t cap) { [edited getBytes:dst length:MIN(cap, (size_t)edited.length)]; edited = nil; }

void jf_copy_text(const uint8_t *bytes, size_t len) { UIPasteboard.generalPasteboard.string = text(bytes, len); }

double jf_free_space(const uint8_t *dir, size_t len) {
    NSDictionary *v = [[NSURL fileURLWithPath:text(dir, len)] resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey ] error:nil];
    return [v[NSURLVolumeAvailableCapacityForImportantUsageKey] doubleValue];
}

void jf_open_file(const uint8_t *path, size_t len) {
    UIActivityViewController *a = [[UIActivityViewController alloc] initWithActivityItems:@[ [NSURL fileURLWithPath:text(path, len)] ] applicationActivities:nil];
    a.popoverPresentationController.sourceView = root().view;
    [root() presentViewController:a animated:YES completion:nil];
}

void jf_keychain_remove(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len) {
    SecItemDelete((__bridge CFDictionaryRef)@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: text(service, service_len),
        (__bridge id)kSecAttrAccount: text(account, account_len),
    });
}

size_t jf_host_name(uint8_t *dst, size_t cap) {
    NSData *d = [UIDevice.currentDevice.name dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = MIN((size_t)d.length, cap);
    memcpy(dst, d.bytes, n);
    return n;
}

// --- Only on a Mac

int32_t jf_modifiers(void) { return 0; }
// The background of Bloodfin's pages, `BG` in `src/ui/look.blood`.
static UIColor *page_color(void) { return [UIColor colorWithRed:0x10 / 255.0 green:0x11 / 255.0 blue:0x14 / 255.0 alpha:1]; }

int32_t jf_right_click(void) { return blood_host_view().takePress; } // holding a title opens its menu
void jf_hide_cursor(void) {}

// Darkens the picture's top and bottom behind the controls, up to the screen's edges.
@interface ShadeView : UIView
@end
@implementation ShadeView
+ (Class)layerClass { return CAGradientLayer.class; }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat h = MAX(self.bounds.size.height, 1);
    ((CAGradientLayer *)self.layer).locations = @[@0, @(MIN(130 / h, 0.4)), @(MAX(1 - 190 / h, 0.5)), @1];
}
@end

static void show_shade(BOOL on) {
    static ShadeView *shade;
    if (!shade) {
        if (!on) return;
        BloodView *v = blood_host_view();
        shade = [[ShadeView alloc] initWithFrame:v.superview.bounds];
        shade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        shade.userInteractionEnabled = NO;
        shade.alpha = 0;
        ((CAGradientLayer *)shade.layer).colors = @[(id)[UIColor colorWithWhite:0 alpha:0.7].CGColor, (id)UIColor.clearColor.CGColor, (id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:0.8].CGColor];
        [v.superview insertSubview:shade belowSubview:v];
    }
    [UIView animateWithDuration:0.2 animations:^{ shade.alpha = on; }];
}

void jf_window_player(uint64_t window, int32_t on, int32_t controls) {
    show_shade(on && controls);
    BloodView *v = blood_host_view();
    v.films = on != 0;
    v.superview.backgroundColor = on ? UIColor.blackColor : page_color(); // beside the notch and under the clock
}
int32_t jf_is_touched(void) { return 1; }
void jf_touch(int32_t slides, int32_t opened) {
    blood_host_view().slides = slides != 0;
    if (opened) [blood_host_view() opened];
}
int32_t jf_window_fullscreen(uint64_t window) { return 1; } // always: so no room is kept for a title bar
void jf_window_movable(uint64_t window, int32_t on) {}
void jf_window_float(uint64_t window, int32_t on) {}

// --- The app

@interface Root : UIViewController
@end
@implementation Root
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = page_color();
    BloodView *v = [[BloodView alloc] initWithFrame:self.view.bounds];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:v];
    self.view.keyboardLayoutGuide.usesBottomSafeArea = NO; // down to the screen's edge without a keyboard
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [v.topAnchor constraintEqualToAnchor:safe.topAnchor], [v.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [v.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];
    v.whole = [v.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor];
    v.aboveKeyboard = [v.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor];
    v.whole.active = YES;
    blood_host_use(v);
}
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
@end

@interface Scene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic) UIWindow *window;
@end
@implementation Scene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [Root new];
    [self.window makeKeyAndVisible];
    // Bloodfin's loop never returns and runs UIKit's from within. A timer starts it: from a block of the main queue, that queue
    // would stand still for as long as the loop runs.
    [self performSelector:@selector(run) withObject:nil afterDelay:0];
}
- (void)run { exit(jf_main()); }
@end

@interface App : UIResponder <UIApplicationDelegate>
@end
@implementation App
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"App"); }
}
