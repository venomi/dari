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

#include <rfb/rfbclient.h>

typedef enum { EVENT_POINTER, EVENT_KEY } event_kind;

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

    pthread_mutex_t frame_lock;    // guards frame, raw, width, height, dirty
    uint8_t* frame;                // BGRX32, what the view draws
    uint8_t* raw;                  // reduced-colour sessions decode here; expanded into frame
    // Region of raw not yet expanded into frame (x1 > x0 when there is one).
    uint32_t dirty_x0, dirty_y0, dirty_x1, dirty_y1;
    uint32_t width, height;

    pthread_mutex_t queue_lock;    // guards events and the pending clipboard
    input_event* events;
    size_t event_count, event_capacity;
    char* clip_utf8;
    char* clip_latin1;
};

static char client_tag;            // key for rfbClientSetClientData

// LibVNCClient only reports why something failed through its log callbacks, so
// the session thread keeps the last line to show the user.
static _Thread_local char last_log[256];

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
}

// Reduced-colour pixel → BGRX32 (as a little-endian word).
static uint32_t bgr233_table[256];     // 256 colours
static uint32_t rgb565_table[65536];   // 65536 colours

static void install_globals(void) {
    rfbClientLog = capture_log;
    rfbClientErr = capture_log;
    for (uint32_t v = 0; v < 256; v++) {
        uint32_t r = (v & 7) * 255 / 7;
        uint32_t g = ((v >> 3) & 7) * 255 / 7;
        uint32_t b = ((v >> 6) & 3) * 255 / 3;
        bgr233_table[v] = (r << 16) | (g << 8) | b;
    }
    for (uint32_t v = 0; v < 65536; v++) {
        uint32_t r = (v >> 11) * 255 / 31;
        uint32_t g = ((v >> 5) & 63) * 255 / 63;
        uint32_t b = (v & 31) * 255 / 31;
        rgb565_table[v] = (r << 16) | (g << 8) | b;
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

// Called for the first frame buffer and whenever the server resizes its desktop.
static rfbBool on_malloc_frame_buffer(rfbClient* client) {
    mvnc_session* s = session_of(client);
    size_t pixels = (size_t)client->width * (size_t)client->height;
    uint8_t* frame = pixels > 0 ? calloc(pixels, 4) : NULL;
    int reduced = s->raw_bytes != 4;
    uint8_t* raw = pixels > 0 && reduced ? calloc(pixels, (size_t)s->raw_bytes) : NULL;
    if (!frame || (reduced && !raw)) {
        free(frame);
        free(raw);
        frame = raw = NULL;
    }

    pthread_mutex_lock(&s->frame_lock);
    free(s->frame);
    free(s->raw);
    s->frame = frame;
    s->raw = raw;
    s->width = frame ? (uint32_t)client->width : 0;
    s->height = frame ? (uint32_t)client->height : 0;
    s->dirty_x0 = s->dirty_y0 = s->dirty_x1 = s->dirty_y1 = 0;
    client->frameBuffer = raw ? raw : frame;
    pthread_mutex_unlock(&s->frame_lock);

    if (!frame) return FALSE;
    if (atomic_load(&s->running) && s->cb.on_resize) {
        s->cb.on_resize(s->cb.userdata, s->width, s->height);
    }
    return TRUE;
}

static void on_frame_buffer_update(rfbClient* client, int x, int y, int w, int h) {
    mvnc_session* s = session_of(client);
    if (s->raw_bytes != 4 && w > 0 && h > 0) {
        pthread_mutex_lock(&s->frame_lock);
        uint32_t x0 = (uint32_t)(x < 0 ? 0 : x), y0 = (uint32_t)(y < 0 ? 0 : y);
        uint32_t x1 = (uint32_t)(x + w), y1 = (uint32_t)(y + h);
        if (x1 > s->width) x1 = s->width;
        if (y1 > s->height) y1 = s->height;
        if (x0 < x1 && y0 < y1) {
            if (s->dirty_x1 <= s->dirty_x0) {
                s->dirty_x0 = x0; s->dirty_y0 = y0; s->dirty_x1 = x1; s->dirty_y1 = y1;
            } else {
                if (x0 < s->dirty_x0) s->dirty_x0 = x0;
                if (y0 < s->dirty_y0) s->dirty_y0 = y0;
                if (x1 > s->dirty_x1) s->dirty_x1 = x1;
                if (y1 > s->dirty_y1) s->dirty_y1 = y1;
            }
        }
        pthread_mutex_unlock(&s->frame_lock);
    }
    if (s->cb.on_invalidate) s->cb.on_invalidate(s->cb.userdata);
}

static void on_finished_update(rfbClient* client) {
    mvnc_session* s = session_of(client);
    s->first_update_done = 1;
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

static void release_frame(mvnc_session* s) {
    pthread_mutex_lock(&s->frame_lock);
    free(s->frame);
    free(s->raw);
    s->frame = s->raw = NULL;
    s->width = s->height = 0;
    pthread_mutex_unlock(&s->frame_lock);
}

static void drain_wake_pipe(mvnc_session* s) {
    char buffer[64];
    while (read(s->wake[0], buffer, sizeof buffer) > 0) {}
}

static void* session_main(void* arg) {
    mvnc_session* s = arg;
    last_log[0] = '\0';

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
        int apple = client->major == 3 && client->minor == 889;
        s->cb.on_connected(s->cb.userdata, s->width, s->height, apple);
    }

    int failed = 0;
    while (!atomic_load(&s->stop)) {
        if (!flush_queue(s, client)) { failed = 1; break; }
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
    free(s->frame);
    free(s->raw);
    free(s->encodings);
    free(s->events);
    free(s->clip_utf8);
    free(s->clip_latin1);
    free(s->host);
    free(s);
}

const uint8_t* mvnc_lock_frame(mvnc_session* s, uint32_t* width, uint32_t* height,
                               uint32_t* stride) {
    pthread_mutex_lock(&s->frame_lock);
    if (width) *width = s->width;
    if (height) *height = s->height;
    if (stride) *stride = s->width * 4;
    if (s->raw && s->frame && s->dirty_x1 > s->dirty_x0) {
        // Expand what changed since the last call.
        for (uint32_t y = s->dirty_y0; y < s->dirty_y1; y++) {
            size_t row = (size_t)y * s->width;
            uint32_t* out = (uint32_t*)s->frame + row;
            if (s->raw_bytes == 2) {
                const uint16_t* in = (const uint16_t*)s->raw + row;
                for (uint32_t x = s->dirty_x0; x < s->dirty_x1; x++) out[x] = rgb565_table[in[x]];
            } else {
                const uint8_t* in = s->raw + row;
                for (uint32_t x = s->dirty_x0; x < s->dirty_x1; x++) out[x] = bgr233_table[in[x]];
            }
        }
        s->dirty_x0 = s->dirty_y0 = s->dirty_x1 = s->dirty_y1 = 0;
    }
    return s->frame;
}

void mvnc_unlock_frame(mvnc_session* s) {
    pthread_mutex_unlock(&s->frame_lock);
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
