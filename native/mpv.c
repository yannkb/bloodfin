// The player: one mpv core and its two threads.
//
// mpv only renders through OpenGL (or on the CPU), macOS only composites Metal and Core Animation, and an
// IOSurface is the memory both can see. The render thread owns the GL context: it draws each frame mpv asks
// for into a free surface and hands that to the window's video layer, behind the UI. So a film costs the UI
// nothing: it redraws only when its own content changes. Without a window, in tests, there is no such layer,
// and the UI binds the newest surface to a texture slot instead.
//
// The events thread takes mpv's news. The position changes with every frame, so it is only kept where the UI
// can read it; anything else wakes the UI.
#include "native.h"

#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <CoreFoundation/CoreFoundation.h>
#include <Libmpv/mpv/client.h>
#else
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOSurface/IOSurface.h>
#include <OpenGL/CGLIOSurface.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <dlfcn.h>
#include <mpv/client.h>
#include <mpv/render_gl.h>
#endif
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// One on screen, one the GPU still reads, one published, one being drawn, one spare.
#define POOL 5
#define MAX_ARGS 15

// From Blood's `pkg/ui/mac/ui_abi.h`, which offers this to an app's own native code: points a texture
// slot of the window at an IOSurface and retains it until the next one.
#define UI_SOURCE_SURFACE 2
#define UI_EXT_PREMULTIPLIED 1
uint64_t blood_mac_set_external_texture(uint64_t host, uint64_t slot, uint64_t kind, uint64_t object, uint64_t flags);

typedef struct News {
    struct News *next;
    int32_t kind;
    double number;
    char name[32];
    char text[];
} News;

typedef struct {
    mpv_handle *mpv;
#if !TARGET_OS_IPHONE
    mpv_render_context *rc;
    CGLContextObj gl;
#endif
    pthread_t renderer, listener;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    // Guarded by `mu`.
    bool ready, failed, quit, update, redraw;
    void *layer; // where frames show, or NULL to only publish them
    News *first, *last; // for the UI, oldest first
    uint32_t want_w, want_h;
    int front; // the newest finished surface, -1 before the first
    uint64_t seq;
    // In seconds, NAN while unknown.
    _Atomic double position, cached;
    // The render thread's own (`surf` is also read under `mu`, and only replaced under it).
    uint32_t w, h;
#if !TARGET_OS_IPHONE
    IOSurfaceRef surf[POOL];
    GLuint tex[POOL], fbo[POOL];
#endif
} Player;

#if TARGET_OS_IPHONE
void *jf_film_layer(void); // ios/ios.m
#endif

static Player *in_window; // whose frames have a layer; the UI thread's own
static _Atomic bool unseen; // nobody can see the window

#if !TARGET_OS_IPHONE
static void *gl_symbol(void *ctx, const char *name) {
    (void)ctx;
    return dlsym(RTLD_DEFAULT, name);
}

static void on_update(void *ctx) {
    Player *v = ctx;
    pthread_mutex_lock(&v->mu);
    v->update = true;
    pthread_cond_signal(&v->cv);
    pthread_mutex_unlock(&v->mu);
}

static CGLContextObj create_gl(void) {
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, kCGLPFASupportsAutomaticGraphicsSwitching, 0,
    };
    CGLPixelFormatObj pf = NULL;
    GLint n = 0;
    CGLContextObj gl = NULL;
    if (CGLChoosePixelFormat(attrs, &pf, &n) != kCGLNoError || !pf) return NULL;
    CGLCreateContext(pf, NULL, &gl);
    CGLReleasePixelFormat(pf);
    return gl;
}

static IOSurfaceRef create_surface(uint32_t w, uint32_t h) {
    int32_t bpe = 4, fmt = 'BGRA';
    size_t row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)w * 4);
    const void *keys[] = { kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat };
    int64_t row64 = (int64_t)row;
    int32_t iw = (int32_t)w, ih = (int32_t)h;
    const void *vals[] = {
        CFNumberCreate(NULL, kCFNumberSInt32Type, &iw), CFNumberCreate(NULL, kCFNumberSInt32Type, &ih),
        CFNumberCreate(NULL, kCFNumberSInt32Type, &bpe), CFNumberCreate(NULL, kCFNumberSInt64Type, &row64),
        CFNumberCreate(NULL, kCFNumberSInt32Type, &fmt),
    };
    CFDictionaryRef d = CFDictionaryCreate(NULL, keys, vals, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOSurfaceRef s = IOSurfaceCreate(d);
    CFRelease(d);
    for (int i = 0; i < 5; i++) CFRelease(vals[i]);
    // Or Core Animation would take the values for the screen's own, and a wide-gamut one shows them too strong.
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CFTypeRef named = CGColorSpaceCopyPropertyList(srgb);
    if (s && named) IOSurfaceSetValue(s, kIOSurfaceColorSpace, named);
    if (named) CFRelease(named);
    CGColorSpaceRelease(srgb);
    return s;
}

// Surfaces the UI still shows stay alive: it holds its own reference to each one it bound.
static void drop_pool(Player *v) {
    pthread_mutex_lock(&v->mu);
    v->front = -1;
    IOSurfaceRef old[POOL];
    for (int i = 0; i < POOL; i++) { old[i] = v->surf[i]; v->surf[i] = NULL; }
    pthread_mutex_unlock(&v->mu);
    glDeleteFramebuffers(POOL, v->fbo);
    glDeleteTextures(POOL, v->tex);
    for (int i = 0; i < POOL; i++) {
        v->fbo[i] = v->tex[i] = 0;
        if (old[i]) CFRelease(old[i]);
    }
    v->w = v->h = 0;
}

static bool build_pool(Player *v, uint32_t w, uint32_t h) {
    drop_pool(v);
    IOSurfaceRef made[POOL] = { 0 };
    glGenTextures(POOL, v->tex);
    glGenFramebuffers(POOL, v->fbo);
    bool ok = true;
    for (int i = 0; i < POOL && ok; i++) {
        made[i] = create_surface(w, h);
        ok = made[i] != NULL;
        if (!ok) break;
        glBindTexture(GL_TEXTURE_RECTANGLE, v->tex[i]);
        ok = CGLTexImageIOSurface2D(v->gl, GL_TEXTURE_RECTANGLE, GL_RGBA8, (GLsizei)w, (GLsizei)h, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, made[i], 0) == kCGLNoError;
        glBindFramebuffer(GL_FRAMEBUFFER, v->fbo[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, v->tex[i], 0);
        ok = ok && glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glBindTexture(GL_TEXTURE_RECTANGLE, 0);
    pthread_mutex_lock(&v->mu);
    for (int i = 0; i < POOL; i++) v->surf[i] = made[i];
    pthread_mutex_unlock(&v->mu);
    if (!ok) { drop_pool(v); return false; }
    v->w = w;
    v->h = h;
    return true;
}

// A surface neither published nor held by the UI or its GPU work; -1 when all are busy.
static int free_surface(Player *v) {
    pthread_mutex_lock(&v->mu);
    int front = v->front;
    pthread_mutex_unlock(&v->mu);
    for (int k = 1; k <= POOL; k++) {
        int i = (front + k + POOL) % POOL;
        if (i != front && !IOSurfaceIsInUse(v->surf[i])) return i;
    }
    return -1;
}

static void draw(Player *v) {
    int i = v->w && !atomic_load(&unseen) ? free_surface(v) : -1;
    int skip = i < 0; // no target or no viewer: mpv still needs to be told the frame was handled
    int flip = 0;
    mpv_opengl_fbo fbo = { .fbo = skip ? 0 : (int)v->fbo[i], .w = (int)v->w, .h = (int)v->h, .internal_format = GL_RGBA8 };
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_OPENGL_FBO, &fbo },
        { MPV_RENDER_PARAM_FLIP_Y, &flip },
        { MPV_RENDER_PARAM_SKIP_RENDERING, &skip },
        { MPV_RENDER_PARAM_INVALID, NULL },
    };
    mpv_render_context_render(v->rc, params);
    glFlush(); // hands the surface over: Metal waits for GL work flushed before it
    mpv_render_context_report_swap(v->rc);
    if (skip) return;
    pthread_mutex_lock(&v->mu);
    v->front = i;
    v->seq++;
    // Under the lock, so that nothing shows once `jf_mpv_close` or `jf_mpv_layer` has taken the layer away.
    if (v->layer) jf_layer_show(v->layer, v->surf[i]);
    bool layered = v->layer != NULL;
    pthread_mutex_unlock(&v->mu);
    if (!layered) jf_wake();
}

static void *render_main(void *arg) {
    Player *v = arg;
    pthread_setname_np("jf-mpv");
    CGLSetCurrentContext(v->gl);
    mpv_opengl_init_params gl_init = { .get_proc_address = gl_symbol };
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL },
        { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init },
        { MPV_RENDER_PARAM_INVALID, NULL },
    };
    int err = mpv_render_context_create(&v->rc, v->mpv, params);
    if (err >= 0) mpv_render_context_set_update_callback(v->rc, on_update, v);
    else fprintf(stderr, "jf-mpv: %s\n", mpv_error_string(err));
    pthread_mutex_lock(&v->mu);
    v->ready = true;
    v->failed = err < 0;
    pthread_cond_broadcast(&v->cv);
    pthread_mutex_unlock(&v->mu);

    while (err >= 0) {
        pthread_mutex_lock(&v->mu);
        while (!v->quit && !v->update && !v->redraw && v->want_w == v->w && v->want_h == v->h) pthread_cond_wait(&v->cv, &v->mu);
        bool quit = v->quit, update = v->update, redraw = v->redraw;
        uint32_t w = v->want_w, h = v->want_h;
        v->update = v->redraw = false;
        pthread_mutex_unlock(&v->mu);
        if (quit) break;
        bool resized = w != v->w || h != v->h;
        if (resized && !build_pool(v, w, h)) {
            pthread_mutex_lock(&v->mu);
            v->want_w = v->want_h = 0; // wait for another size instead of spinning on this one
            pthread_mutex_unlock(&v->mu);
        }
        uint64_t flags = update ? mpv_render_context_update(v->rc) : 0;
        if (resized || redraw || (flags & MPV_RENDER_UPDATE_FRAME)) draw(v);
    }

    if (v->rc) mpv_render_context_free(v->rc);
    drop_pool(v);
    CGLSetCurrentContext(NULL);
    return NULL;
}

#endif

static void tell(Player *v, int32_t kind, const char *name, double number, const char *text) {
    size_t n = strlen(text);
    News *one = calloc(1, sizeof(News) + n + 1);
    one->kind = kind;
    one->number = number;
    strncpy(one->name, name, sizeof one->name - 1);
    memcpy(one->text, text, n);
    pthread_mutex_lock(&v->mu);
    if (v->last) v->last->next = one; else v->first = one;
    v->last = one;
    pthread_mutex_unlock(&v->mu);
    jf_wake();
}

static void tell_property(Player *v, mpv_event_property *p) {
    _Atomic double *quiet = !strcmp(p->name, "time-pos") ? &v->position : !strcmp(p->name, "demuxer-cache-time") ? &v->cached : NULL;
    // At the end of a file mpv forgets the position, but the app wants to know where that was.
    if (quiet == &v->position && !p->data) return;
    if (quiet) atomic_store(quiet, p->data ? *(double *)p->data : NAN);
    else if (!p->data) tell(v, JF_EV_UNSET, p->name, 0, "");
    else if (p->format == MPV_FORMAT_DOUBLE) tell(v, JF_EV_NUMBER, p->name, *(double *)p->data, "");
    else if (p->format == MPV_FORMAT_FLAG) tell(v, JF_EV_FLAG, p->name, *(int *)p->data, "");
    else if (p->format == MPV_FORMAT_STRING) tell(v, JF_EV_TEXT, p->name, 0, *(char **)p->data);
}

#if TARGET_OS_IPHONE
#define REFIT 0x4a46

// mpv's iOS output reads the size of its layer only when the video's shape changes, so after a turn of
// the device the shape changes by a hair, at most a pixel. By another hair each time, as two quick
// changes that cancel out would be none.
typedef struct Shape { double aspect; int hairs; bool missed; } Shape;

static void refit(Player *v, Shape *s) {
    if (!s->hairs) {
        double w, h, par;
        if (mpv_get_property(v->mpv, "video-params/w", MPV_FORMAT_DOUBLE, &w) < 0 || mpv_get_property(v->mpv, "video-params/h", MPV_FORMAT_DOUBLE, &h) < 0
            || mpv_get_property(v->mpv, "video-params/par", MPV_FORMAT_DOUBLE, &par) < 0 || w <= 0 || h <= 0 || par <= 0) { s->missed = true; return; } // nothing plays yet
        s->aspect = w * par / h;
    }
    s->missed = false;
    s->hairs = s->hairs % 8 + 1;
    char aspect[32];
    snprintf(aspect, sizeof aspect, "%.8f", s->aspect * (1 + s->hairs * 0.00005));
    mpv_set_property_string(v->mpv, "video-aspect-override", aspect);
}
#endif

static void *listen_main(void *arg) {
    Player *v = arg;
#if TARGET_OS_IPHONE
    Shape shape = { 0 };
#endif
    pthread_setname_np("jf-mpv-news");
    for (;;) {
        mpv_event *e = mpv_wait_event(v->mpv, -1);
        pthread_mutex_lock(&v->mu);
        bool quit = v->quit;
        pthread_mutex_unlock(&v->mu);
        if (quit || e->event_id == MPV_EVENT_SHUTDOWN) return NULL;
        switch (e->event_id) {
#if TARGET_OS_IPHONE
        case MPV_EVENT_GET_PROPERTY_REPLY:
            if (e->reply_userdata == REFIT) refit(v, &shape);
            break;
#endif
        case MPV_EVENT_START_FILE:
#if TARGET_OS_IPHONE
            if (shape.hairs) mpv_set_property_string(v->mpv, "video-aspect-override", "no"); // this video has a shape of its own
            shape.hairs = 0;
#endif
            // From here on the position is the new file's, or unknown.
            atomic_store(&v->position, NAN);
            atomic_store(&v->cached, NAN);
            tell(v, JF_EV_OPENING, "", 0, "");
            break;
        case MPV_EVENT_FILE_LOADED: tell(v, JF_EV_LOADED, "", 0, ""); break;
        case MPV_EVENT_PLAYBACK_RESTART:
#if TARGET_OS_IPHONE
            if (shape.missed) refit(v, &shape);
#endif
            tell(v, JF_EV_RESTARTED, "", 0, "");
            break;
        case MPV_EVENT_END_FILE: {
            mpv_event_end_file *end = e->data;
            char reason[8];
            snprintf(reason, sizeof reason, "%d", end->reason);
            tell(v, JF_EV_ENDED, reason, atomic_load(&v->position), end->reason == MPV_END_FILE_REASON_ERROR ? mpv_error_string(end->error) : "");
            break;
        }
        case MPV_EVENT_PROPERTY_CHANGE: tell_property(v, e->data); break;
        default: break; // nothing the app follows
        }
    }
}

static char *c_string(const uint8_t *s, size_t n) {
    char *out = malloc(n + 1);
    memcpy(out, s, n);
    out[n] = 0;
    return out;
}

static void destroy(Player *v) {
    if (v->mpv) mpv_terminate_destroy(v->mpv);
#if !TARGET_OS_IPHONE
    if (v->gl) CGLDestroyContext(v->gl);
#endif
    for (News *n = v->first; n;) { News *next = n->next; free(n); n = next; }
    pthread_cond_destroy(&v->cv);
    pthread_mutex_destroy(&v->mu);
    free(v);
}

uint64_t jf_mpv_open(const uint8_t *options, size_t len) {
    Player *v = calloc(1, sizeof(Player));
    pthread_mutex_init(&v->mu, NULL);
    pthread_cond_init(&v->cv, NULL);
    v->front = -1;
    v->position = v->cached = NAN;
    v->mpv = mpv_create();
#if TARGET_OS_IPHONE
    if (!v->mpv) { destroy(v); return 0; }
#else
    v->gl = create_gl();
    if (!v->mpv || !v->gl) { destroy(v); return 0; }
#endif
    char *all = c_string(options, len);
    for (char *o = all; o < all + len; o += strlen(o) + 1) {
        char *value = strchr(o, '=');
        if (!value) continue;
        *value++ = 0;
        int err = mpv_set_option_string(v->mpv, o, value);
        if (err < 0) fprintf(stderr, "jf-mpv: option %s=%s: %s\n", o, value, mpv_error_string(err));
        o = value;
    }
    free(all);
#if TARGET_OS_IPHONE
    int64_t layer = (int64_t)(uintptr_t)jf_film_layer();
    mpv_set_option(v->mpv, "wid", MPV_FORMAT_INT64, &layer);
    mpv_set_option_string(v->mpv, "vo", "gpu-next");
    mpv_set_option_string(v->mpv, "gpu-api", "vulkan");
    mpv_set_option_string(v->mpv, "gpu-context", "moltenvk");
    // iOS tells no app which authorities it trusts, and without a list every https address is refused.
    // This one is Mozilla's, from https://curl.se/docs/caextract.html.
    CFURLRef list = CFBundleCopyResourceURL(CFBundleGetMainBundle(), CFSTR("cacert"), CFSTR("pem"), NULL);
    char path[1024];
    if (list && CFURLGetFileSystemRepresentation(list, true, (UInt8 *)path, sizeof path)) mpv_set_option_string(v->mpv, "tls-ca-file", path);
    if (list) CFRelease(list);
    if (getenv("JF_MPV_LOG")) mpv_set_option_string(v->mpv, "log-file", getenv("JF_MPV_LOG"));
#endif
    if (mpv_initialize(v->mpv) < 0) { destroy(v); return 0; }
#if !TARGET_OS_IPHONE
    pthread_create(&v->renderer, NULL, render_main, v);
    pthread_mutex_lock(&v->mu);
    while (!v->ready) pthread_cond_wait(&v->cv, &v->mu);
    bool failed = v->failed;
    pthread_mutex_unlock(&v->mu);
    if (failed) { pthread_join(v->renderer, NULL); destroy(v); return 0; }
#endif
    pthread_create(&v->listener, NULL, listen_main, v);
    return (uint64_t)(uintptr_t)v;
}

static pthread_mutex_t closing_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t closed = PTHREAD_COND_INITIALIZER;
static int closing; // players still ending; guarded by `closing_mu`

static void *close_main(void *arg) {
    Player *v = arg;
    pthread_join(v->listener, NULL);
#if !TARGET_OS_IPHONE
    pthread_join(v->renderer, NULL); // the renderer goes before the core: mpv requires it
#endif
    destroy(v);
    pthread_mutex_lock(&closing_mu);
    closing--;
    pthread_cond_signal(&closed);
    pthread_mutex_unlock(&closing_mu);
    return NULL;
}

void jf_mpv_close(uint64_t player) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return;
    if (in_window == v) in_window = NULL;
    pthread_mutex_lock(&v->mu);
    v->quit = true;
    v->layer = NULL;
    pthread_cond_signal(&v->cv);
    pthread_mutex_unlock(&v->mu);
    mpv_wakeup(v->mpv);
    pthread_mutex_lock(&closing_mu);
    closing++;
    pthread_mutex_unlock(&closing_mu);
    pthread_t closer;
    if (pthread_create(&closer, NULL, close_main, v) == 0) pthread_detach(closer);
    else close_main(v);
}

void jf_mpv_finish(void) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += 2;
    pthread_mutex_lock(&closing_mu);
    while (closing > 0 && pthread_cond_timedwait(&closed, &closing_mu, &until) == 0) {}
    pthread_mutex_unlock(&closing_mu);
}

void jf_mpv_command(uint64_t player, const uint8_t *args, size_t len) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return;
    char *all = c_string(args, len);
    const char *argv[MAX_ARGS + 1] = { 0 };
    int n = 0;
    for (char *a = all; a < all + len && n < MAX_ARGS; a += strlen(a) + 1) argv[n++] = a;
    mpv_command_async(v->mpv, 0, argv);
    free(all);
}

void jf_mpv_set(uint64_t player, const uint8_t *name, size_t name_len, const uint8_t *value, size_t value_len) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return;
    char *n = c_string(name, name_len), *s = c_string(value, value_len);
    mpv_set_property_async(v->mpv, 0, n, MPV_FORMAT_STRING, &s);
    free(n);
    free(s);
}

void jf_mpv_observe(uint64_t player, uint64_t id, const uint8_t *name, size_t len, int32_t format) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return;
    char *n = c_string(name, len);
    mpv_observe_property(v->mpv, id, n, (mpv_format)format);
    free(n);
}

void jf_mpv_unobserve(uint64_t player, uint64_t id) {
    Player *v = (Player *)(uintptr_t)player;
    if (v) mpv_unobserve_property(v->mpv, id);
}

double jf_mpv_clock(uint64_t player, double *cached) {
    Player *v = (Player *)(uintptr_t)player;
    *cached = v ? atomic_load(&v->cached) : NAN;
    return v ? atomic_load(&v->position) : NAN;
}

void jf_mpv_layer(uint64_t player, uint64_t layer) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return;
    if (layer) in_window = v;
    else if (in_window == v) in_window = NULL;
    pthread_mutex_lock(&v->mu);
    v->layer = (void *)(uintptr_t)layer;
#if !TARGET_OS_IPHONE
    if (v->layer && v->front >= 0) jf_layer_show(v->layer, v->surf[v->front]);
#endif
    pthread_mutex_unlock(&v->mu);
}

void jf_mpv_seen(int32_t on) {
    atomic_store(&unseen, !on);
    if (!on || !in_window) return;
    pthread_mutex_lock(&in_window->mu);
    in_window->redraw = true; // while paused no new frame would come
    pthread_cond_signal(&in_window->cv);
    pthread_mutex_unlock(&in_window->mu);
}

void jf_mpv_resize(uint64_t player, uint32_t w, uint32_t h) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v || w > 16384 || h > 16384) return;
    pthread_mutex_lock(&v->mu);
    if (v->want_w != w || v->want_h != h) {
#if TARGET_OS_IPHONE
        if (v->want_w) mpv_get_property_async(v->mpv, REFIT, "pause", MPV_FORMAT_FLAG); // `listen_main` does the rest
#endif
        v->want_w = w;
        v->want_h = h;
        pthread_cond_signal(&v->cv);
    }
    pthread_mutex_unlock(&v->mu);
}

uint64_t jf_mpv_frame(uint64_t player) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return 0;
    pthread_mutex_lock(&v->mu);
    uint64_t seq = v->front < 0 ? 0 : v->seq;
    pthread_mutex_unlock(&v->mu);
    return seq;
}

#if TARGET_OS_IPHONE
int32_t jf_mpv_show(uint64_t player, uint64_t window, uint32_t slot) { return 0; }
#else
int32_t jf_mpv_show(uint64_t player, uint64_t window, uint32_t slot) {
    Player *v = (Player *)(uintptr_t)player;
    if (!v) return 0;
    pthread_mutex_lock(&v->mu);
    IOSurfaceRef s = v->front < 0 ? NULL : v->surf[v->front];
    if (s) CFRetain(s);
    pthread_mutex_unlock(&v->mu);
    if (!s) return 0;
    // Its texture keeps the surface in use, so the renderer stays off it until the UI has moved on.
    uint64_t ok = blood_mac_set_external_texture(window, slot, UI_SOURCE_SURFACE, (uint64_t)(uintptr_t)s, UI_EXT_PREMULTIPLIED);
    CFRelease(s);
    return ok == 1;
}
#endif

static News *current; // between `jf_mpv_next` calls

int32_t jf_mpv_next(uint64_t player, uint8_t *name, size_t name_cap, double *number, uint64_t *text_len) {
    Player *v = (Player *)(uintptr_t)player;
    free(current);
    current = NULL;
    *number = 0;
    *text_len = 0;
    memset(name, 0, name_cap);
    if (!v) return 0;
    pthread_mutex_lock(&v->mu);
    current = v->first;
    if (current) v->first = current->next;
    if (!v->first) v->last = NULL;
    pthread_mutex_unlock(&v->mu);
    if (!current) return 0;
    memcpy(name, current->name, strnlen(current->name, name_cap));
    *number = current->number;
    *text_len = strlen(current->text);
    return current->kind;
}

void jf_mpv_text(uint8_t *dst, size_t cap) {
    if (!current) return;
    size_t n = strlen(current->text);
    memcpy(dst, current->text, n < cap ? n : cap);
}
