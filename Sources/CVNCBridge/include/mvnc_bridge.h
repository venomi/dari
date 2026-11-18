// Thin C facade over LibVNCClient so Swift can drive an embedded VNC session
// without touching rfbClient directly.
#ifndef MVNC_BRIDGE_H
#define MVNC_BRIDGE_H

#include <stdint.h>
#include <stddef.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurfaceRef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mvnc_session mvnc_session;

// RFB pointer button mask bits.
enum {
    MVNC_BUTTON_LEFT = 1,
    MVNC_BUTTON_MIDDLE = 2,
    MVNC_BUTTON_RIGHT = 4,
    MVNC_WHEEL_UP = 8,
    MVNC_WHEEL_DOWN = 16,
    MVNC_WHEEL_LEFT = 32,
    MVNC_WHEEL_RIGHT = 64
};

// All callbacks run on the session thread. on_authenticate may block (e.g.
// waiting for the user). Pointer arguments are only valid during the callback.
typedef struct {
    void* userdata;
    // apple_server: the server is macOS Screen Sharing (protocol 3.889).
    void (*on_connected)(void* userdata, uint32_t width, uint32_t height, int apple_server);
    // A new frame is ready; fetch it with mvnc_copy_frame_surface. Called once
    // per server update, after the update has been fully decoded.
    void (*on_invalidate)(void* userdata);
    void (*on_resize)(void* userdata, uint32_t width, uint32_t height);
    // message is NULL after a requested stop or a cancelled sign-in.
    void (*on_disconnected)(void* userdata, const char* message);
    // Fill the buffers (NUL-terminated) and return 1, or return 0 to cancel.
    // needs_username is 0 for classic VNC password authentication.
    int (*on_authenticate)(void* userdata, int needs_username, char* username,
                           size_t username_len, char* password, size_t password_len);
    // Remote pointer shape: BGRA32, straight alpha, tightly packed. width == 0
    // means the pointer is hidden.
    void (*on_cursor)(void* userdata, const uint8_t* bgra, uint32_t width, uint32_t height,
                      uint32_t hot_x, uint32_t hot_y);
    // The server's clipboard text; UTF-8 when utf8 != 0, otherwise Latin-1.
    void (*on_remote_clipboard)(void* userdata, const char* text, size_t length, int utf8);
} mvnc_callbacks;

typedef struct {
    const char* hostname;
    uint16_t port;
    int view_only;                 // never send input or clipboard
    const char* encodings;         // LibVNCClient names, preferred first; NULL = automatic
    int compress_level;            // 0-9, or -1 for the default
    int jpeg_quality;              // 0-9, for the Tight encoding
    int color_depth;               // 32 (true colour), 16 (65536 colours) or 8 (256 colours)
} mvnc_config;

mvnc_session* mvnc_session_new(const mvnc_config* config, const mvnc_callbacks* callbacks);
// Starts the connection on a background thread. Returns 0 on failure to start.
int mvnc_session_start(mvnc_session* session);
// Requests disconnect; on_disconnected fires when the thread winds down.
void mvnc_session_stop(mvnc_session* session);
// Stops (if needed), joins the thread and frees everything.
void mvnc_session_free(mvnc_session* session);

// The latest complete frame as a BGRA IOSurface (opaque, sRGB) the caller can
// hand to Core Animation, or NULL before the first frame. The session keeps two
// surfaces and decodes into the one not shown, so the returned surface is not
// written again until the caller has shown a newer one; calling this marks the
// returned surface as the one shown. The caller releases the result.
IOSurfaceRef mvnc_copy_frame_surface(mvnc_session* session) CF_RETURNS_RETAINED;

// Input (safe to call from any thread; sent by the session thread).
void mvnc_send_pointer(mvnc_session* session, uint16_t x, uint16_t y, uint8_t button_mask);
// keysym is an X11 keysym.
void mvnc_send_key(mvnc_session* session, uint32_t keysym, int down);

// Asks the server to make the remote desktop width x height, for servers that
// offer the ExtendedDesktopSize extension (they report it in their first
// update); with others nothing is sent and the desktop keeps its size. Can be
// called before that is known; the latest size is sent once it is. 0 x 0 stops
// asking. The server may refuse; the size it settles on arrives as on_resize.
void mvnc_request_desktop_size(mvnc_session* session, uint16_t width, uint16_t height);

// Puts text on the server's clipboard. UTF-8 is used when the server supports
// the extended clipboard, the Latin-1 form otherwise. Both NUL-terminated.
void mvnc_send_clipboard(mvnc_session* session, const char* utf8, const char* latin1);

#ifdef __cplusplus
}
#endif

#endif
