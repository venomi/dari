// Thin C facade over libfreerdp3 so Swift can drive an embedded RDP session
// without touching FreeRDP's struct layouts directly.
#ifndef MRDP_BRIDGE_H
#define MRDP_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mrdp_session mrdp_session;

// on_disconnected error code when the connection broke, e.g. because the server
// dropped it during the capability exchange (FreeRDP's CONNECT_TRANSPORT_FAILED).
#define MRDP_ERROR_TRANSPORT_FAILED 0x0002000Du

typedef enum {
    MRDP_CERT_REJECT = 0,
    MRDP_CERT_ACCEPT_PERMANENT = 1,
    MRDP_CERT_ACCEPT_ONCE = 2
} mrdp_cert_decision;

typedef enum {
    MRDP_GATEWAY_NEVER = 0,
    MRDP_GATEWAY_ALWAYS = 1,
    MRDP_GATEWAY_DETECT = 2
} mrdp_gateway_usage;

typedef enum {
    MRDP_MOUSE_LEFT = 1,
    MRDP_MOUSE_RIGHT = 2,
    MRDP_MOUSE_MIDDLE = 3,
    MRDP_MOUSE_BACK = 4,      // side buttons, sent as extended (X) buttons
    MRDP_MOUSE_FORWARD = 5
} mrdp_mouse_button;

typedef enum {
    MRDP_CURSOR_DEFAULT = 0,   // system arrow
    MRDP_CURSOR_HIDDEN = 1,
    MRDP_CURSOR_IMAGE = 2      // pixels are BGRA32, straight alpha, tightly packed
} mrdp_cursor_kind;

typedef enum {
    MRDP_CLIP_TEXT = 1,        // UTF-8, not NUL-terminated
    MRDP_CLIP_IMAGE_BMP = 2,   // complete .bmp file
    MRDP_CLIP_FILES = 3        // no data: list them with mrdp_remote_files_fetch
} mrdp_clip_kind;

// One entry of the server's copied files.
typedef struct {
    char* name;                // relative path, '/'-separated; NULL if unusable
    uint64_t size;
    int has_size;              // 0: ask with mrdp_remote_file_size
    int is_directory;
    int has_modified;
    int64_t modified;          // seconds since 1970
} mrdp_remote_file;

// All callbacks except the input functions run on the session's RDP or channel
// threads. Callbacks that return a value may block (e.g. waiting for the user).
// Pointer arguments are only valid for the duration of the callback.
typedef struct {
    void* userdata;
    void (*on_connected)(void* userdata, uint32_t width, uint32_t height);
    // Frame buffer is BGRX32 and only valid between mrdp_lock_frame/unlock.
    void (*on_invalidate)(void* userdata, int32_t x, int32_t y, int32_t w, int32_t h);
    void (*on_resize)(void* userdata, uint32_t width, uint32_t height);
    void (*on_disconnected)(void* userdata, uint32_t error_code, const char* message);
    mrdp_cert_decision (*on_verify_certificate)(void* userdata, const char* host, uint16_t port,
                                                const char* common_name, const char* subject,
                                                const char* issuer, const char* fingerprint,
                                                int changed);
    // Fill the buffers (NUL-terminated) and return 1, or return 0 to cancel.
    int (*on_authenticate)(void* userdata, int gateway, char* username, size_t username_len,
                           char* password, size_t password_len, char* domain, size_t domain_len);
    // Remote pointer shape changed. hot_x/hot_y are in cursor pixels.
    void (*on_cursor)(void* userdata, mrdp_cursor_kind kind, const uint8_t* bgra, uint32_t width,
                      uint32_t height, uint32_t hot_x, uint32_t hot_y);
    // The remote clipboard changed and its contents were fetched.
    void (*on_remote_clipboard)(void* userdata, mrdp_clip_kind kind, const uint8_t* data,
                                size_t length);
    // The server answered the clipboard offer numbered `serial` (see
    // mrdp_set_local_files); accepted is 0 when it refused it.
    void (*on_local_clipboard_answered)(void* userdata, uint32_t serial, int accepted);
} mrdp_callbacks;

typedef struct {
    const char* hostname;
    uint16_t port;
    const char* username;
    const char* password;
    const char* domain;
    uint32_t width;
    uint32_t height;
    uint32_t color_depth;          // 15, 16, 24 or 32
    uint32_t keyboard_layout;      // Windows KLID, 0 = server default
    int console_session;
    int use_nla;                   // CredSSP
    int ignore_certificate;
    int smart_sizing;

    int redirect_clipboard;
    int audio_mode;                // 0 local, 1 remote, 2 none
    int redirect_home_drive;       // share the Mac home folder as a drive

    int dynamic_resolution;        // follow the view size via the display control channel
    uint32_t desktop_scale;        // 100-500 (%), 0 = server default
    uint32_t device_scale;         // 100, 140 or 180, 0 = server default

    int disable_wallpaper;
    int disable_themes;
    int font_smoothing;
    int desktop_composition;
    int bitmap_cache_persist;      // ignored: the persistent cache aborts in FreeRDP 3.33

    mrdp_gateway_usage gateway_usage;
    const char* gateway_hostname;
    const char* gateway_username;
    const char* gateway_password;
    const char* gateway_domain;

    const char* load_balance_info;
    const char* remote_program;
} mrdp_config;

mrdp_session* mrdp_session_new(const mrdp_config* config, const mrdp_callbacks* callbacks);
// Starts the connection on a background thread. Returns 0 on failure to start.
int mrdp_session_start(mrdp_session* session);
// Requests disconnect; on_disconnected fires when the thread winds down.
void mrdp_session_stop(mrdp_session* session);
// Stops (if needed), joins the thread and frees everything.
void mrdp_session_free(mrdp_session* session);

// Frame access. Returns NULL when no frame buffer exists yet; always pair
// with mrdp_unlock_frame, even after a NULL return.
const uint8_t* mrdp_lock_frame(mrdp_session* session, uint32_t* width, uint32_t* height,
                               uint32_t* stride);
void mrdp_unlock_frame(mrdp_session* session);

// Input (safe to call from the main thread).
void mrdp_send_mouse_move(mrdp_session* session, uint16_t x, uint16_t y);
void mrdp_send_mouse_button(mrdp_session* session, mrdp_mouse_button button, int down,
                            uint16_t x, uint16_t y);
// delta > 0 scrolls up/right. Clamped to the protocol range.
void mrdp_send_mouse_wheel(mrdp_session* session, int horizontal, int32_t delta, uint16_t x,
                           uint16_t y);
// mac_keycode is NSEvent.keyCode.
void mrdp_send_key(mrdp_session* session, uint16_t mac_keycode, int down, int repeat);
void mrdp_send_unicode(mrdp_session* session, uint16_t code_unit, int down);
// Sends a raw RDP scancode (as built by MAKE_RDP_SCANCODE).
void mrdp_send_scancode(mrdp_session* session, uint32_t rdp_scancode, int down);

// Asks the server to change the desktop size (pixels) and scale. Safe to call
// any time: the latest request is kept and sent once the display control
// channel is up. Returns 0 if dynamic resolution is off for this session.
int mrdp_request_resize(mrdp_session* session, uint32_t width, uint32_t height,
                        uint32_t desktop_scale, uint32_t device_scale);

// Replaces the clipboard offered to the server. Pass text (UTF-8, NUL-terminated)
// or a .bmp image, or neither to offer nothing. Safe to call before connecting.
void mrdp_set_local_clipboard(mrdp_session* session, const char* utf8_text,
                              const uint8_t* bmp, size_t bmp_length);

// Offers files from the Mac clipboard to the server as a text/uri-list of
// file:// URLs (CRLF separated). The server reads them on paste.
// Returns the serial of the offer sent to the server, or 0 when the clipboard
// channel is not up yet (the files are then offered once it is).
uint32_t mrdp_set_local_files(mrdp_session* session, const char* uri_list);

// Lists the files the server copied, parents before their contents. Waits for
// the server (up to 15 s). Returns the count, or -1; free with mrdp_remote_files_free.
int mrdp_remote_files_fetch(mrdp_session* session, mrdp_remote_file** files);
void mrdp_remote_files_free(mrdp_remote_file* files, int count);

// Reads entry `index` of the last fetched list. Both block until the server
// answers, so call them off the main thread; reads are serialised.
// mrdp_remote_file_read returns the bytes read, or -1 on failure.
int64_t mrdp_remote_file_read(mrdp_session* session, uint32_t index, uint64_t offset,
                              uint8_t* buffer, uint32_t size);
int mrdp_remote_file_size(mrdp_session* session, uint32_t index, uint64_t* size);
// Makes a waiting read fail now.
void mrdp_remote_file_cancel(mrdp_session* session);

#ifdef __cplusplus
}
#endif

#endif
