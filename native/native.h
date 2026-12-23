// The C side of `native.blood`. Handles cross as `uint64_t`; every call is made from the UI thread.
#pragma once
#include <stddef.h>
#include <stdint.h>

// --- Wake (mac.m): any native thread calls `jf_wake`, the UI loop watches the read end.
void jf_wake(void);
int32_t jf_wake_fd(void);
void jf_wake_drain(void);

// --- Player (mpv.c)
uint64_t jf_mpv_open(const uint8_t *options, size_t len); // "name=value" strings, each ending in NUL; 0 on failure
void jf_mpv_close(uint64_t player); // ends in the background
void jf_mpv_finish(void); // waits for the players still ending, two seconds at most
void jf_mpv_command(uint64_t player, const uint8_t *args, size_t len); // arguments, each ending in NUL
void jf_mpv_set(uint64_t player, const uint8_t *name, size_t name_len, const uint8_t *value, size_t value_len);
void jf_mpv_observe(uint64_t player, const uint8_t *name, size_t len, int32_t format); // an mpv_format
void jf_mpv_resize(uint64_t player, uint32_t w, uint32_t h); // in pixels
uint64_t jf_mpv_frame(uint64_t player); // grows with each finished frame, 0 before the first
int32_t jf_mpv_show(uint64_t player, uint64_t window, uint32_t slot); // binds the newest frame; 1 when bound
// The next event the app follows, copied out of mpv's own memory: a JF_EV_* kind, or 0 once the queue
// is empty. `name` gets the property's name padded with zeros; a text is fetched with `jf_mpv_text`.
int32_t jf_mpv_next(uint64_t player, uint8_t *name, size_t name_cap, double *number, uint64_t *text_len);
void jf_mpv_text(uint8_t *dst, size_t cap);

#define JF_EV_LOADED 1
#define JF_EV_RESTARTED 2
#define JF_EV_ENDED 3  // number: the mpv_end_file_reason
#define JF_EV_NUMBER 4
#define JF_EV_FLAG 5   // number: 0 or 1
#define JF_EV_TEXT 6
#define JF_EV_UNSET 7

// --- HTTP (net.m): URLSession, so TLS and certificate checks are the system's.
// `picture` replies may be cached on disk, others never are. `headers` are "Name: value" lines.
void jf_http_start(uint64_t id, int32_t picture, const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
    const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len);
void jf_http_cancel(uint64_t id);
// The oldest finished request, or 0. `status` is the HTTP status, or a negative NSURLError code.
uint64_t jf_http_next(int32_t *status, uint64_t *len);
void jf_http_take(uint8_t *dst, size_t cap); // copies that request's body and forgets it

// --- macOS (mac.m)
void jf_app_setup(void);
void jf_window_player(uint64_t window, int32_t on, int32_t controls); // hides the title bar buttons with the player's controls
int32_t jf_window_fullscreen(uint64_t window); // 0 in a window, 1 in full screen, 2 on the way in or out
void jf_keep_awake(int32_t on);
void jf_hide_cursor(void); // until the mouse moves
size_t jf_host_name(uint8_t *dst, size_t cap);
void jf_keychain_remove(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len);
void jf_now_playing(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len, double duration, double position, double rate);
void jf_now_playing_art(const uint8_t *image, size_t len); // the picture beside it, none when empty
void jf_now_playing_clear(void);
int32_t jf_media_key(double *value);      // the next pressed media key (JF_KEY_*), or 0

#define JF_KEY_TOGGLE 1
#define JF_KEY_PLAY 2
#define JF_KEY_PAUSE 3
#define JF_KEY_NEXT 4
#define JF_KEY_PREVIOUS 5
#define JF_KEY_SEEK 6 // value: absolute seconds
