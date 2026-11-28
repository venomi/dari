#include "mvnc_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <CoreGraphics/CoreGraphics.h>
#include <IOSurface/IOSurfaceRef.h>
#include <os/log.h>
#include <rfb/rfbclient.h>

typedef enum { EVENT_POINTER, EVENT_KEY } event_kind;

typedef struct {
    uint32_t x0, y0, x1, y1;       // empty when x1 <= x0
} region;

typedef struct {
    event_kind kind;
    uint16_t x, y;
    uint8_t buttons;
    uint32_t keysym;
    int down;
} input_event;

struct mvnc_session {
    mvnc_callbacks cb;
    char* host;
    int port;
    int view_only;
    char* encodings;
    int compress_level;
    int jpeg_quality;
    int raw_bytes;                 // bytes per pixel the server sends: 4, 2 or 1

    pthread_t thread;
    int thread_started;
    atomic_int stop;
    atomic_int running;            // connected and accepting input
    int auth_cancelled;            // session thread only
    int first_update_done;         // session thread only
    int wake[2];                   // pipe that interrupts the session thread's poll

    // LibVNCClient decodes into raw, in the server pixel format. When an update
    // is complete, the changed region is converted into one of two IOSurfaces,
    // which the view shows through Core Animation without any further copy.
    // The surface being written is never the one the view was last given.
    uint8_t* raw;                  // session thread only
    region update;                 // changed by the update being decoded; session thread only
    region stale[2];               // where each surface differs from raw; session thread only
    pthread_mutex_t frame_lock;    // guards surfaces, front, shown, width, height
    IOSurfaceRef surfaces[2];
    int front;                     // newest complete frame, or -1
    int shown;                     // last surface handed to the view, or -1
    uint32_t width, height;

    pthread_mutex_t queue_lock;    // guards events, the pending clipboard and want_*
    uint16_t want_width, want_height;  // desktop size the view asks for; 0 = none
    uint16_t sent_width, sent_height;  // last SetDesktopSize sent; session thread only
    int logged_no_resize;              // session thread only
    input_event* events;
    size_t event_count, event_capacity;
    char* clip_utf8;
    char* clip_latin1;
};

static char client_tag;            // key for rfbClientSetClientData

// LibVNCClient only reports why something failed through its log callbacks, so
// the session thread keeps the last line to show the user.
static _Thread_local char last_log[256];
// The version the server announced. LibVNCClient replaces anything above 3.8
// with 3.8 before storing it, so Apple's 3.889 is only seen in its log line.
static _Thread_local int server_major, server_minor;

static os_log_t vnc_log(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("io.github.venomi.dari", "vnc"); });
    return log;
}

static void capture_log(const char* format, ...) {
    char line[sizeof last_log];
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof line, format, args);
    va_end(args);
    size_t length = strlen(line);
    while (length > 0 && (line[length - 1] == '\n' || line[length - 1] == '\r')) {
        line[--length] = '\0';
    }
    if (length > 0) memcpy(last_log, line, length + 1);
    int major, minor;
    if (sscanf(line, "VNC server supports protocol version %d.%d", &major, &minor) == 2) {
        server_major = major;
        server_minor = minor;
    }
}

// Reduced-colour pixel → opaque BGRA32 (as a little-endian word).
static uint32_t bgr233_table[256];     // 256 colours
static uint32_t rgb565_table[65536];   // 65536 colours
static CFPropertyListRef srgb_plist;   // colour space attached to every surface

static void install_globals(void) {
    rfbClientLog = capture_log;
    rfbClientErr = capture_log;
    for (uint32_t v = 0; v < 256; v++) {
        uint32_t r = (v & 7) * 255 / 7;
        uint32_t g = ((v >> 3) & 7) * 255 / 7;
        uint32_t b = ((v >> 6) & 3) * 255 / 3;
        bgr233_table[v] = 0xFF000000u | (r << 16) | (g << 8) | b;
    }
    for (uint32_t v = 0; v < 65536; v++) {
        uint32_t r = (v >> 11) * 255 / 31;
        uint32_t g = ((v >> 5) & 63) * 255 / 63;
        uint32_t b = (v & 31) * 255 / 31;
        rgb565_table[v] = 0xFF000000u | (r << 16) | (g << 8) | b;
    }
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (srgb) {
        srgb_plist = CGColorSpaceCopyPropertyList(srgb);
        CGColorSpaceRelease(srgb);
    }
}

static mvnc_session* session_of(rfbClient* client) {
    return (mvnc_session*)rfbClientGetClientData(client, &client_tag);
}

static void wake_thread(mvnc_session* s) {
    char byte = 1;
    (void)write(s->wake[1], &byte, 1);   // a full pipe already means "wake up"
}

// MARK: - LibVNCClient callbacks (session thread)

static void region_add(region* r, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1) {
    if (x1 <= x0 || y1 <= y0) return;
    if (r->x1 <= r->x0) {
        *r = (region){ x0, y0, x1, y1 };
        return;
    }
    if (x0 < r->x0) r->x0 = x0;
    if (y0 < r->y0) r->y0 = y0;
    if (x1 > r->x1) r->x1 = x1;
    if (y1 > r->y1) r->y1 = y1;
}

static void set_number(CFMutableDictionaryRef dict, CFStringRef key, long value) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberLongType, &value);
    CFDictionarySetValue(dict, key, number);
    CFRelease(number);
}

static IOSurfaceRef create_surface(uint32_t width, uint32_t height) {
    long bytes_per_row = (long)IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)width * 4);
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(
        NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!props) return NULL;
    set_number(props, kIOSurfaceWidth, width);
    set_number(props, kIOSurfaceHeight, height);
    set_number(props, kIOSurfaceBytesPerElement, 4);
    set_number(props, kIOSurfaceBytesPerRow, bytes_per_row);
    set_number(props, kIOSurfaceAllocSize, bytes_per_row * (long)height);
    set_number(props, kIOSurfacePixelFormat, 'BGRA');
    IOSurfaceRef surface = IOSurfaceCreate(props);
    CFRelease(props);
    if (surface && srgb_plist) IOSurfaceSetValue(surface, kIOSurfaceColorSpace, srgb_plist);
    return surface;
}

// Called for the first frame buffer and whenever the server resizes its desktop.
static rfbBool on_malloc_frame_buffer(rfbClient* client) {
    mvnc_session* s = session_of(client);
    uint32_t width = client->width > 0 ? (uint32_t)client->width : 0;
    uint32_t height = client->height > 0 ? (uint32_t)client->height : 0;
    size_t pixels = (size_t)width * height;
    uint8_t* raw = pixels > 0 ? calloc(pixels, (size_t)s->raw_bytes) : NULL;
    IOSurfaceRef first = raw ? create_surface(width, height) : NULL;
    IOSurfaceRef second = first ? create_surface(width, height) : NULL;
    if (!second) {
        free(raw);
        if (first) CFRelease(first);
        client->frameBuffer = NULL;
        snprintf(last_log, sizeof last_log,
                 "Could not allocate a screen buffer for a %ux%u desktop", width, height);
        return FALSE;
    }

    free(s->raw);
    s->raw = raw;
    client->frameBuffer = raw;
    s->update = (region){ 0 };
    // New surfaces hold nothing yet; the first update fills them.
    s->stale[0] = s->stale[1] = (region){ 0, 0, width, height };

    // The view may still show an old surface; Core Animation keeps its own reference.
    pthread_mutex_lock(&s->frame_lock);
    for (int i = 0; i < 2; i++) {
        if (s->surfaces[i]) CFRelease(s->surfaces[i]);
    }
    s->surfaces[0] = first;
    s->surfaces[1] = second;
    s->front = s->shown = -1;
    s->width = width;
    s->height = height;
    pthread_mutex_unlock(&s->frame_lock);

    os_log(vnc_log(), "desktop buffer %ux%u", width, height);
    if (atomic_load(&s->running) && s->cb.on_resize) {
        s->cb.on_resize(s->cb.userdata, width, height);
    }
    return TRUE;
}

static void on_frame_buffer_update(rfbClient* client, int x, int y, int w, int h) {
    mvnc_session* s = session_of(client);
    if (w <= 0 || h <= 0) return;
    uint32_t x0 = (uint32_t)(x < 0 ? 0 : x), y0 = (uint32_t)(y < 0 ? 0 : y);
    uint32_t x1 = (uint32_t)x + (uint32_t)w, y1 = (uint32_t)y + (uint32_t)h;
    if (x1 > s->width) x1 = s->width;
    if (y1 > s->height) y1 = s->height;
    region_add(&s->update, x0, y0, x1, y1);
}

// Converts raw's pixels in r into the surface as opaque BGRA.
static void copy_region(mvnc_session* s, IOSurfaceRef surface, region r) {
    if (r.x1 <= r.x0 || r.y1 <= r.y0) return;
    IOSurfaceLock(surface, 0, NULL);
    uint8_t* base = IOSurfaceGetBaseAddress(surface);
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    for (uint32_t y = r.y0; y < r.y1; y++) {
        size_t row = (size_t)y * s->width;
        uint32_t* out = (uint32_t*)(base + (size_t)y * stride);
        if (s->raw_bytes == 4) {
            const uint32_t* in = (const uint32_t*)s->raw + row;
            for (uint32_t x = r.x0; x < r.x1; x++) out[x] = in[x] | 0xFF000000u;
        } else if (s->raw_bytes == 2) {
            const uint16_t* in = (const uint16_t*)s->raw + row;
            for (uint32_t x = r.x0; x < r.x1; x++) out[x] = rgb565_table[in[x]];
        } else {
            const uint8_t* in = s->raw + row;
            for (uint32_t x = r.x0; x < r.x1; x++) out[x] = bgr233_table[in[x]];
        }
    }
    IOSurfaceUnlock(surface, 0, NULL);
}

// End of a server update: bring a surface the view is not showing up to date
// and make it the newest frame.
static void on_finished_update(rfbClient* client) {
    mvnc_session* s = session_of(client);
    s->first_update_done = 1;
    region changed = s->update;
    s->update = (region){ 0 };
    if (changed.x1 <= changed.x0) return;
    for (int i = 0; i < 2; i++) region_add(&s->stale[i], changed.x0, changed.y0, changed.x1, changed.y1);

    pthread_mutex_lock(&s->frame_lock);
    int back;
    if (s->front >= 0 && s->front != s->shown) {
        // The newest frame was never fetched: take it back and add this update
        // to it, so the view keeps the surface it has meanwhile.
        back = s->front;
        s->front = -1;
    } else {
        back = s->shown == 0 ? 1 : 0;
    }
    IOSurfaceRef surface = s->surfaces[back];
    if (surface) CFRetain(surface);
    pthread_mutex_unlock(&s->frame_lock);
    if (!surface) return;

    copy_region(s, surface, s->stale[back]);
    s->stale[back] = (region){ 0 };

    pthread_mutex_lock(&s->frame_lock);
    if (s->surfaces[back] == surface) s->front = back;
    pthread_mutex_unlock(&s->frame_lock);
    CFRelease(surface);

    if (s->cb.on_invalidate) s->cb.on_invalidate(s->cb.userdata);
}

static int ask_credentials(mvnc_session* s, int needs_username, char* user, size_t user_len,
                           char* pass, size_t pass_len) {
    user[0] = '\0';
    pass[0] = '\0';
    if (!s->cb.on_authenticate ||
        !s->cb.on_authenticate(s->cb.userdata, needs_username, user, user_len, pass, pass_len)) {
        s->auth_cancelled = 1;
        return 0;
    }
    return 1;
}

// Classic VNC authentication. LibVNCClient frees the returned string.
static char* on_get_password(rfbClient* client) {
    char user[256], pass[256];
    if (!ask_credentials(session_of(client), 0, user, sizeof user, pass, sizeof pass)) return NULL;
    return strdup(pass);
}

// Apple Remote Desktop, VeNCrypt and MSLogon authentication. LibVNCClient frees
// the returned credential and its strings.
static rfbCredential* on_get_credential(rfbClient* client, int type) {
    rfbCredential* credential = calloc(1, sizeof *credential);
    if (!credential) return NULL;
    // No CA or client certificate is configured.
    if (type == rfbCredentialTypeX509) return credential;
    if (type != rfbCredentialTypeUser) {
        free(credential);
        return NULL;
    }
    char user[256], pass[256];
    if (!ask_credentials(session_of(client), 1, user, sizeof user, pass, sizeof pass)) {
        free(credential);
        return NULL;
    }
    credential->userCredential.username = strdup(user);
    credential->userCredential.password = strdup(pass);
    return credential;
}

static void on_cursor_shape(rfbClient* client, int hot_x, int hot_y, int width, int height,
                            int bytes_per_pixel) {
    mvnc_session* s = session_of(client);
    if (!s->cb.on_cursor) return;
    if (width <= 0 || height <= 0 || !client->rcSource || !client->rcMask ||
        (bytes_per_pixel != 4 && bytes_per_pixel != 2 && bytes_per_pixel != 1)) {
        s->cb.on_cursor(s->cb.userdata, NULL, 0, 0, 0, 0);
        return;
    }
    size_t count = (size_t)width * (size_t)height;
    uint8_t* bgra = malloc(count * 4);
    if (!bgra) return;
    int visible = 0;
    for (size_t i = 0; i < count; i++) {
        if (bytes_per_pixel == 4) {
            memcpy(bgra + i * 4, client->rcSource + i * 4, 3);
        } else if (bytes_per_pixel == 2) {
            uint16_t pixel;
            memcpy(&pixel, client->rcSource + i * 2, 2);
            memcpy(bgra + i * 4, &rgb565_table[pixel], 3);
        } else {
            memcpy(bgra + i * 4, &bgr233_table[client->rcSource[i]], 3);
        }
        bgra[i * 4 + 3] = client->rcMask[i] ? 0xFF : 0x00;
        visible |= client->rcMask[i];
    }
    os_log(vnc_log(), "cursor shape %dx%d hot %d,%d (%d bytes/pixel), desktop %ux%u",
           width, height, hot_x, hot_y, bytes_per_pixel, s->width, s->height);
    if (visible) {
        s->cb.on_cursor(s->cb.userdata, bgra, (uint32_t)width, (uint32_t)height,
                        (uint32_t)(hot_x < 0 ? 0 : hot_x), (uint32_t)(hot_y < 0 ? 0 : hot_y));
    } else {
        s->cb.on_cursor(s->cb.userdata, NULL, 0, 0, 0, 0);
    }
    free(bgra);
}

static void on_cut_text(rfbClient* client, const char* text, int length) {
    mvnc_session* s = session_of(client);
    if (s->view_only || !s->cb.on_remote_clipboard || !text || length <= 0) return;
    s->cb.on_remote_clipboard(s->cb.userdata, text, (size_t)length, 0);
}

static void on_cut_text_utf8(rfbClient* client, const char* text, int length) {
    mvnc_session* s = session_of(client);
    if (s->view_only || !s->cb.on_remote_clipboard || !text || length <= 0) return;
    s->cb.on_remote_clipboard(s->cb.userdata, text, (size_t)length, 1);
}

// MARK: - Session thread

// Sends everything the other threads queued. Returns 0 when the socket failed.
static int flush_queue(mvnc_session* s, rfbClient* client) {
    pthread_mutex_lock(&s->queue_lock);
    input_event* events = s->events;
    size_t count = s->event_count;
    s->events = NULL;
    s->event_count = s->event_capacity = 0;
    // The server announces its extended (UTF-8) clipboard before the first
    // frame; text sent earlier would go out as Latin-1.
    char* utf8 = NULL;
    char* latin1 = NULL;
    if (s->first_update_done) {
        utf8 = s->clip_utf8;
        latin1 = s->clip_latin1;
        s->clip_utf8 = s->clip_latin1 = NULL;
    }
    pthread_mutex_unlock(&s->queue_lock);

    int ok = 1;
    for (size_t i = 0; ok && i < count; i++) {
        const input_event* e = &events[i];
        if (e->kind == EVENT_POINTER) {
            ok = SendPointerEvent(client, e->x, e->y, e->buttons);
        } else {
            ok = SendKeyEvent(client, e->keysym, e->down ? TRUE : FALSE);
        }
    }
    if (ok && utf8 && latin1) {
        if (!SendClientCutTextUTF8(client, utf8, (int)strlen(utf8))) {
            ok = SendClientCutText(client, latin1, (int)strlen(latin1));
        }
    }
    free(events);
    free(utf8);
    free(latin1);
    return ok;
}

// Frees the decode buffer. The surfaces stay, so the last frame can still be
// shown behind the disconnected notice.
// Sends SetDesktopSize when the view wants a size the desktop does not have yet.
// Returns 0 when the socket failed.
static int sync_desktop_size(mvnc_session* s, rfbClient* client) {
    pthread_mutex_lock(&s->queue_lock);
    uint16_t width = s->want_width, height = s->want_height;
    pthread_mutex_unlock(&s->queue_lock);
    if (width == 0 || height == 0) return 1;
    if (width == s->sent_width && height == s->sent_height) return 1;
    // LibVNCClient keeps the layout from the server's ExtendedDesktopSize
    // report, in wire byte order; without one the server cannot be asked.
    if (client->screen.width == 0 || client->screen.height == 0) {
        if (s->first_update_done && !s->logged_no_resize) {
            s->logged_no_resize = 1;
            os_log(vnc_log(), "server did not offer ExtendedDesktopSize; the desktop is scaled");
        }
        return 1;
    }
    s->sent_width = width;
    s->sent_height = height;
    if ((int)width == client->width && (int)height == client->height) return 1;
    os_log(vnc_log(), "SetDesktopSize %ux%u (desktop is %dx%d)", width, height, client->width, client->height);

    // Built here rather than with SendExtDesktopSize, which sends an
    // uninitialised screen id and position and stops requesting updates until
    // the server answers.
    rfbSetDesktopSizeMsg message = { 0 };
    message.type = rfbSetDesktopSize;
    message.width = rfbClientSwap16IfLE(width);
    message.height = rfbClientSwap16IfLE(height);
    message.numberOfScreens = 1;
    rfbExtDesktopScreen screen = { 0 };
    screen.id = client->screen.id;          // already in wire order
    screen.width = rfbClientSwap16IfLE(width);
    screen.height = rfbClientSwap16IfLE(height);
    screen.flags = client->screen.flags;
    return WriteToRFBServer(client, (char*)&message, sz_rfbSetDesktopSizeMsg)
        && WriteToRFBServer(client, (char*)&screen, sz_rfbExtDesktopScreen);
}

static void release_frame(mvnc_session* s) {
    free(s->raw);
    s->raw = NULL;
}

static void drain_wake_pipe(mvnc_session* s) {
    char buffer[64];
    while (read(s->wake[0], buffer, sizeof buffer) > 0) {}
}

static void* session_main(void* arg) {
    mvnc_session* s = arg;
    last_log[0] = '\0';
    server_major = server_minor = 0;

    rfbClient* client = rfbGetClient(8, 3, 4);
    if (!client) {
        if (s->cb.on_disconnected) s->cb.on_disconnected(s->cb.userdata, "Out of memory");
        return NULL;
    }
    if (s->raw_bytes == 2) {
        // RGB565.
        client->format.bitsPerPixel = 16;
        client->format.depth = 16;
        client->format.redMax = 31;
        client->format.greenMax = 63;
        client->format.blueMax = 31;
        client->format.redShift = 11;
        client->format.greenShift = 5;
        client->format.blueShift = 0;
    } else if (s->raw_bytes == 1) {
        // BGR233, the usual 256-colour VNC format.
        client->format.bitsPerPixel = 8;
        client->format.depth = 8;
        client->format.redMax = 7;
        client->format.greenMax = 7;
        client->format.blueMax = 3;
        client->format.redShift = 0;
        client->format.greenShift = 3;
        client->format.blueShift = 6;
    } else {
        // BGRX in memory, the same layout the RDP sessions draw from.
        client->format.redShift = 16;
        client->format.greenShift = 8;
        client->format.blueShift = 0;
    }
    if (s->encodings) client->appData.encodingsString = s->encodings;
    if (s->compress_level >= 0 && s->compress_level <= 9) {
        client->appData.compressLevel = s->compress_level;
    }
    client->canHandleNewFBSize = TRUE;
    client->MallocFrameBuffer = on_malloc_frame_buffer;
    client->GotFrameBufferUpdate = on_frame_buffer_update;
    client->FinishedFrameBufferUpdate = on_finished_update;
    client->GetPassword = on_get_password;
    client->GetCredential = on_get_credential;
    client->GotCursorShape = on_cursor_shape;
    client->GotXCutText = on_cut_text;
    client->GotXCutTextUTF8 = on_cut_text_utf8;
    client->appData.useRemoteCursor = TRUE;
    client->appData.qualityLevel = s->jpeg_quality;
    client->connectTimeout = 15;
    client->serverHost = strdup(s->host);
    client->serverPort = s->port;
    rfbClientSetClientData(client, &client_tag, s);

    // On failure LibVNCClient has already freed the client.
    if (!rfbInitClient(client, NULL, NULL)) {
        const char* message = NULL;
        if (!s->auth_cancelled && !atomic_load(&s->stop)) {
            message = last_log[0] ? last_log : "Could not connect to the VNC server";
        }
        release_frame(s);
        if (s->cb.on_disconnected) s->cb.on_disconnected(s->cb.userdata, message);
        return NULL;
    }

    atomic_store(&s->running, 1);
    if (s->cb.on_connected) {
        int apple = server_major == 3 && server_minor == 889;
        os_log(vnc_log(), "connected: server RFB %d.%d (Apple %d), desktop %ux%u",
               server_major, server_minor, apple, s->width, s->height);
        s->cb.on_connected(s->cb.userdata, s->width, s->height, apple);
    }

    int failed = 0;
    while (!atomic_load(&s->stop)) {
        if (!flush_queue(s, client)) { failed = 1; break; }
        if (!sync_desktop_size(s, client)) { failed = 1; break; }
        // LibVNCClient reads ahead, so a whole message may already be buffered.
        if (client->buffered == 0) {
            struct pollfd fds[2] = {
                { .fd = client->sock, .events = POLLIN },
                { .fd = s->wake[0], .events = POLLIN },
            };
            int ready = poll(fds, 2, 500);
            if (ready < 0) {
                if (errno == EINTR) continue;
                failed = 1;
                break;
            }
            if (fds[1].revents & POLLIN) drain_wake_pipe(s);
            if (!(fds[0].revents & (POLLIN | POLLHUP | POLLERR))) continue;
        }
        if (!HandleRFBServerMessage(client)) { failed = 1; break; }
    }

    atomic_store(&s->running, 0);
    const char* message = NULL;
    if (failed && !atomic_load(&s->stop)) message = "The connection to the VNC server was lost";

    client->frameBuffer = NULL;
    release_frame(s);
    rfbClientCleanup(client);

    if (s->cb.on_disconnected) s->cb.on_disconnected(s->cb.userdata, message);
    return NULL;
}

// MARK: - Public API

mvnc_session* mvnc_session_new(const mvnc_config* config, const mvnc_callbacks* callbacks) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, install_globals);

    if (!config || !callbacks || !config->hostname || !config->hostname[0]) return NULL;
    mvnc_session* s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->cb = *callbacks;
    s->host = strdup(config->hostname);
    s->port = config->port ? config->port : 5900;
    s->view_only = config->view_only;
    s->encodings = config->encodings && config->encodings[0] ? strdup(config->encodings) : NULL;
    s->compress_level = config->compress_level;
    s->jpeg_quality = config->jpeg_quality >= 0 && config->jpeg_quality <= 9 ? config->jpeg_quality : 8;
    s->raw_bytes = config->color_depth == 16 ? 2 : (config->color_depth == 8 ? 1 : 4);
    if (!s->host || pipe(s->wake) != 0) {
        free(s->encodings);
        free(s->host);
        free(s);
        return NULL;
    }
    for (int i = 0; i < 2; i++) {
        fcntl(s->wake[i], F_SETFL, fcntl(s->wake[i], F_GETFL) | O_NONBLOCK);
        fcntl(s->wake[i], F_SETFD, FD_CLOEXEC);
    }
    s->front = s->shown = -1;
    pthread_mutex_init(&s->frame_lock, NULL);
    pthread_mutex_init(&s->queue_lock, NULL);
    return s;
}

int mvnc_session_start(mvnc_session* s) {
    if (!s || s->thread_started) return 0;
    if (pthread_create(&s->thread, NULL, session_main, s) != 0) return 0;
    s->thread_started = 1;
    return 1;
}

void mvnc_session_stop(mvnc_session* s) {
    if (!s) return;
    atomic_store(&s->stop, 1);
    wake_thread(s);
}

void mvnc_session_free(mvnc_session* s) {
    if (!s) return;
    mvnc_session_stop(s);
    if (s->thread_started) pthread_join(s->thread, NULL);
    close(s->wake[0]);
    close(s->wake[1]);
    pthread_mutex_destroy(&s->frame_lock);
    pthread_mutex_destroy(&s->queue_lock);
    free(s->raw);
    for (int i = 0; i < 2; i++) {
        if (s->surfaces[i]) CFRelease(s->surfaces[i]);
    }
    free(s->encodings);
    free(s->events);
    free(s->clip_utf8);
    free(s->clip_latin1);
    free(s->host);
    free(s);
}

IOSurfaceRef mvnc_copy_frame_surface(mvnc_session* s) {
    if (!s) return NULL;
    pthread_mutex_lock(&s->frame_lock);
    int index = s->front >= 0 ? s->front : s->shown;
    IOSurfaceRef surface = index >= 0 ? s->surfaces[index] : NULL;
    if (surface) {
        CFRetain(surface);
        s->shown = index;
    }
    pthread_mutex_unlock(&s->frame_lock);
    return surface;
}

static void enqueue(mvnc_session* s, input_event event) {
    if (!s || s->view_only || !atomic_load(&s->running)) return;
    pthread_mutex_lock(&s->queue_lock);
    if (s->event_count == s->event_capacity) {
        size_t capacity = s->event_capacity ? s->event_capacity * 2 : 64;
        input_event* grown = realloc(s->events, capacity * sizeof *grown);
        if (!grown) {
            pthread_mutex_unlock(&s->queue_lock);
            return;
        }
        s->events = grown;
        s->event_capacity = capacity;
    }
    s->events[s->event_count++] = event;
    pthread_mutex_unlock(&s->queue_lock);
    wake_thread(s);
}

void mvnc_send_pointer(mvnc_session* s, uint16_t x, uint16_t y, uint8_t button_mask) {
    enqueue(s, (input_event){ .kind = EVENT_POINTER, .x = x, .y = y, .buttons = button_mask });
}

void mvnc_send_key(mvnc_session* s, uint32_t keysym, int down) {
    enqueue(s, (input_event){ .kind = EVENT_KEY, .keysym = keysym, .down = down });
}

void mvnc_request_desktop_size(mvnc_session* s, uint16_t width, uint16_t height) {
    if (!s || s->view_only) return;
    pthread_mutex_lock(&s->queue_lock);
    s->want_width = width;
    s->want_height = height;
    pthread_mutex_unlock(&s->queue_lock);
    wake_thread(s);
}

void mvnc_send_clipboard(mvnc_session* s, const char* utf8, const char* latin1) {
    if (!s || s->view_only || !utf8 || !latin1) return;
    char* utf8_copy = strdup(utf8);
    char* latin1_copy = strdup(latin1);
    if (!utf8_copy || !latin1_copy) {
        free(utf8_copy);
        free(latin1_copy);
        return;
    }
    // Kept until the session is connected; only the latest text matters.
    pthread_mutex_lock(&s->queue_lock);
    free(s->clip_utf8);
    free(s->clip_latin1);
    s->clip_utf8 = utf8_copy;
    s->clip_latin1 = latin1_copy;
    pthread_mutex_unlock(&s->queue_lock);
    wake_thread(s);
}
