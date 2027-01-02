// The C side of `native.blood`. Handles cross as `uint64_t`; every call is made from the UI thread.
#pragma once
#include <stddef.h>
#include <stdint.h>

// --- Wake (mac.m): ends the UI loop's wait for events, from any thread.
void jf_wake(void);

// --- Player (mpv.c)
uint64_t jf_mpv_open(const uint8_t *options, size_t len); // "name=value" strings, each ending in NUL; 0 on failure
void jf_mpv_close(uint64_t player); // ends in the background
void jf_mpv_finish(void); // waits for the players still ending, two seconds at most
void jf_mpv_command(uint64_t player, const uint8_t *args, size_t len); // arguments, each ending in NUL
void jf_mpv_set(uint64_t player, const uint8_t *name, size_t name_len, const uint8_t *value, size_t value_len);
int32_t jf_mpv_length_news(double was, double now); // whether a length is worth telling after `was`, NAN for none
void jf_mpv_observe(uint64_t player, uint64_t id, const uint8_t *name, size_t len, int32_t format); // an mpv_format
void jf_mpv_unobserve(uint64_t player, uint64_t id); // everything observed with that id
double jf_mpv_clock(uint64_t player, double *cached, double *flow); // the position and the end of the cache in seconds, and the bytes a second that come in, NAN while unknown
void jf_mpv_resize(uint64_t player, uint32_t w, uint32_t h); // in pixels
void jf_mpv_layer(uint64_t player, uint64_t layer); // frames go there from now on, see `jf_video_open`; 0 for none
void jf_mpv_seen(int32_t on); // whether anyone can see the window; frames nobody sees aren't drawn
uint64_t jf_mpv_frame(uint64_t player); // grows with each finished frame, 0 before the first
int32_t jf_mpv_show(uint64_t player, uint64_t window, uint32_t slot); // binds the newest frame; 1 when bound
// The next event the app follows: a JF_EV_* kind, or 0 once the queue is empty. `name` gets the property's
// name padded with zeros; a text is fetched with `jf_mpv_text`. "time-pos" and "demuxer-cache-time" never come
// up here, only in `jf_mpv_clock`. So does the number "cache-speed", which also comes up once a film goes on again.
int32_t jf_mpv_next(uint64_t player, uint8_t *name, size_t name_cap, double *number, uint64_t *text_len);
void jf_mpv_text(uint8_t *dst, size_t cap);

#define JF_EV_LOADED 1
#define JF_EV_RESTARTED 2
#define JF_EV_ENDED 3  // name: the mpv_end_file_reason, number: the last position in seconds, NAN when there was none
#define JF_EV_NUMBER 4
#define JF_EV_FLAG 5   // number: 0 or 1
#define JF_EV_TEXT 6
#define JF_EV_UNSET 7
#define JF_EV_OPENING 8 // on to the next file

// --- HTTP (net.m): URLSession, so TLS and certificate checks are the system's. `headers` are "Name: value" lines.
// `seconds` is how long the server may be silent.
void jf_http_start(uint64_t id, const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
    const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len, uint32_t seconds);
// A picture, cached on disk and answered as RGBA: its middle in the shape of `w` by `h` and no larger, or all
// of it with `whole`. With `w` 0 the file as it is.
void jf_picture_start(uint64_t id, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, uint32_t w, uint32_t h, int32_t whole);
// A sheet of small pictures, unpacked for `jf_sheet_crop`, which copies a part as RGBA; 0 when it is gone.
// The last two stay unpacked. Up to 32 MB aren't fetched again until `jf_sheets_drop`.
void jf_sheet_start(uint64_t id, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len);
int32_t jf_sheet_crop(uint64_t id, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint8_t *dst, size_t cap);
void jf_sheets_drop(void);
// The app's own icon out of its bundle, answered like a picture; `side` is its width and height.
void jf_icon_start(uint64_t id, uint32_t side);
// Saves a reply as the file `path`, or beside it under the next free name. Its answer comes when it is done: the
// number of bytes, a line feed and the path. One that broke off goes on where it was when it is started again
// with the same id, unless it was forgotten.
void jf_download_start(uint64_t id, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, const uint8_t *path, size_t path_len);
int32_t jf_download_far(uint64_t id, double *done, double *all); // bytes so far and in all, below 0 when unknown; 0 when it isn't running
void jf_download_forget(uint64_t id);
void jf_http_cancel(uint64_t id);
// The oldest finished request, or 0. `status` is the HTTP status, a negative NSURLError code or one of
// these. `w` and `h` are a picture's size.
uint64_t jf_http_next(int32_t *status, uint64_t *len, uint32_t *w, uint32_t *h);
size_t jf_http_from(uint8_t *dst, size_t cap); // the address that answered it, when a redirect led to another one; else 0
void jf_http_take(uint8_t *dst, size_t cap); // copies that request's body and forgets it

#define JF_BAD_PICTURE 1 // no picture macOS can read
#define JF_DISK_ERROR 2  // the download couldn't be put in its place
#define JF_NO_ROOM 3     // there isn't enough room on the disk for it
#define JF_SPARE_ROOM 1e9 // so many bytes stay free

// The live connection (a web socket). There is one; opening it again replaces it. Its messages come through
// `jf_http_next` with the id JF_LINE and one of these as status.
void jf_line_open(const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len);
void jf_line_send(const uint8_t *message, size_t len);
void jf_line_close(void);
// Its answer is a JF_LINE_PONG.
void jf_line_ping(void);

#define JF_LINE UINT64_MAX
#define JF_LINE_CLOSED 0
#define JF_LINE_MESSAGE 1
#define JF_LINE_PONG 2

// --- macOS (mac.m)
void jf_app_setup(void);
int32_t jf_modifiers(void); // the keys held now: 1 for Command, 2 for Shift
// 1 while nothing should be got ready unasked: the window can't be seen, the line is expensive or constrained, or memory is short
int32_t jf_holds_back(uint64_t window);
int32_t jf_right_click(void); // 1 once for each right click in a window, or click with Ctrl held
uint64_t jf_video_open(uint64_t window); // a layer for `jf_mpv_layer` behind the window's UI, 0 without a window
void jf_video_close(void);
void jf_layer_show(void *layer, void *surface); // from any thread
// The film in a small window above those of all apps. `jf_small_open` gives a layer for `jf_mpv_layer`, 0 when macOS has none,
// and the window opens with the first frame of the wanted size in it. Its buttons come up as media keys.
int32_t jf_is_away(void); // whether the user went from this app to another one
int32_t jf_is_covered(uint64_t window); // whether part of the film is out of sight, though the user didn't hide or minimise the window
uint64_t jf_small_open(void);
int32_t jf_small_shows(uint32_t *w, uint32_t *h); // 2 while the film is there to see, 1 on the way there or back, 0 once it is gone; and the size in pixels it wants its frames in
void jf_small_tell(double position, double length, double pace, double shape); // in seconds, no `length` when it has no end; `shape` is width by height
void jf_small_end(void); // puts it away, which takes a moment
void jf_small_close(void); // at once. Frames must go to another layer by then
void jf_window_player(uint64_t window, int32_t on, int32_t controls); // hides the title bar buttons with the player's controls
int32_t jf_window_fullscreen(uint64_t window); // 0 in a window, 1 in full screen, 2 on the way in or out
void jf_keep_awake(int32_t on); // the display with 1, only the Mac with 2 or 3, neither with 0
int32_t jf_has_output(const uint8_t *id, size_t len); // whether the sound output that macOS knows as `id` is connected
double jf_free_space(const uint8_t *dir, size_t len); // in bytes, 0 when unknown
void jf_open_file(const uint8_t *path, size_t len); // in whatever app opens such files
// Asks for text of several lines in a panel of its own. The answer comes through `jf_edited`.
void jf_edit_text(uint64_t window, const uint8_t *title, size_t title_len, const uint8_t *text, size_t text_len);
int32_t jf_has_sheet(uint64_t window); // whether that panel, or another one, is still open
int32_t jf_edited(uint64_t *len); // 1 once when the text was accepted; fetch it with `jf_edited_text`
void jf_edited_text(uint8_t *dst, size_t cap);
void jf_copy_text(const uint8_t *text, size_t len); // to the clipboard
void jf_window_float(uint64_t window, int32_t on); // stays above other apps' windows
void jf_window_movable(uint64_t window, int32_t on); // off: a press in the title bar's zone doesn't move it, nor macOS when its display goes
void jf_hide_cursor(void); // until the mouse moves
size_t jf_host_name(uint8_t *dst, size_t cap);
void jf_keychain_remove(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len);
void jf_now_playing(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len, double duration, double position, double rate, int32_t video);
void jf_now_playing_art(const uint8_t *image, size_t len); // the picture beside it, none when empty
void jf_now_playing_clear(void);
int32_t jf_media_key(double *value);      // the next pressed media key (JF_KEY_*), or 0

#define JF_KEY_TOGGLE 1
#define JF_KEY_PLAY 2
#define JF_KEY_PAUSE 3
#define JF_KEY_NEXT 4
#define JF_KEY_PREVIOUS 5
#define JF_KEY_SEEK 6 // value: absolute seconds
#define JF_KEY_SKIP 7 // value: seconds on, or back below 0
