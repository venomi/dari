#include "mrdp_bridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <pthread.h>
#include <sys/time.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/client_cliprdr_file.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/codec/color.h>
#include <freerdp/error.h>
#include <freerdp/event.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/scancode.h>
#include <freerdp/settings.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <winpr/clipboard.h>
#include <winpr/input.h>
#include <winpr/synch.h>
#include <winpr/user.h>

// macOS virtual keycodes that winpr does not map (JIS/Korean language keys).
#define MAC_KEYCODE_LANG2 0x66 // Eisu  -> Hanja
#define MAC_KEYCODE_LANG1 0x68 // Kana  -> Hangul

static const char MIME_UTF8[] = "text/plain;charset=utf-8";
static const char MIME_BMP[] = "image/bmp";
static const char MIME_URI_LIST[] = "text/uri-list";
static const char FORMAT_FILE_LIST[] = "FileGroupDescriptorW";

// How long a paste on the Mac waits for one reply from the server.
#define MRDP_FETCH_TIMEOUT_SEC 15

typedef struct {
    rdpClientContext common;
    mrdp_session* session;
} mrdp_context;

typedef struct {
    rdpPointer pointer;
    uint8_t* bgra;
} mrdp_pointer;

typedef struct {
    uint32_t width, height, desktop_scale, device_scale;
} mrdp_layout;

struct mrdp_session {
    mrdp_callbacks cb;
    rdpContext* context;
    pthread_t thread;
    int thread_started;
    pthread_mutex_t frame_lock;
    volatile int connected;

    // Channel interfaces are set and cleared on channel threads and used from
    // the main thread, so they are only touched under chan_lock.
    pthread_mutex_t chan_lock;

    int korean_keyboard;            // Korean layout: Han/Eng is right Alt, Hanja right Ctrl

    int dynamic_resolution;
    DispClientContext* disp;
    int disp_ready;
    int has_pending_layout;
    mrdp_layout pending_layout;
    mrdp_layout sent_layout;

    wClipboard* clipboard;          // what we offer the server (guarded by ClipboardLock)
    CliprdrClientContext* cliprdr;
    int clip_ready;                 // monitor ready received
    uint32_t clip_lists_sent;       // format lists sent (under chan_lock)
    uint32_t clip_lists_answered;   // format list responses received (under chan_lock)
    UINT32 requested_format;        // remote format we asked for eagerly
    int eager_pending;              // eager requests whose reply has not arrived

    // File copy. The file context serves our files to the server; the server's
    // files are listed and read through mrdp_remote_files_fetch/_read.
    CliprdrFileContext* file;
    UINT32 server_file_format;      // server id of FileGroupDescriptorW, 0 if none

    // Synchronous format data fetch for a paste on the Mac (main thread).
    pthread_mutex_t fetch_lock;
    pthread_cond_t fetch_cond;
    int fetch_waiting;
    int fetch_done;
    BYTE* fetch_data;
    UINT32 fetch_len;

    // File contents reads, one at a time (contents_lock). The rest is guarded
    // by fetch_lock and signalled on fetch_cond.
    pthread_mutex_t contents_lock;
    UINT32 contents_stream;
    int contents_waiting;
    int contents_done;
    int contents_ok;
    uint8_t* contents_buffer;
    UINT32 contents_capacity;
    UINT32 contents_len;
    unsigned clip_generation;       // bumped to abandon waiting reads
    unsigned format_serial;         // bumped on every server format list
    unsigned files_serial;          // format_serial when the file list was fetched
};

static mrdp_session* session_of(rdpContext* context) {
    return ((mrdp_context*)context)->session;
}

// MARK: - Paint

static BOOL mrdp_begin_paint(rdpContext* context) {
    rdpGdi* gdi = context->gdi;
    if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd) return TRUE;
    HGDI_WND hwnd = gdi->primary->hdc->hwnd;
    hwnd->invalid->null = TRUE;
    hwnd->ninvalid = 0;
    return TRUE;
}

static BOOL mrdp_end_paint(rdpContext* context) {
    rdpGdi* gdi = context->gdi;
    if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd) return TRUE;
    HGDI_RGN invalid = gdi->primary->hdc->hwnd->invalid;
    if (invalid->null) return TRUE;

    mrdp_session* s = session_of(context);
    if (s->cb.on_invalidate)
        s->cb.on_invalidate(s->cb.userdata, invalid->x, invalid->y, invalid->w, invalid->h);
    return TRUE;
}

static BOOL mrdp_desktop_resize(rdpContext* context) {
    mrdp_session* s = session_of(context);
    rdpSettings* settings = context->settings;
    UINT32 w = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

    pthread_mutex_lock(&s->frame_lock);
    BOOL ok = gdi_resize(context->gdi, w, h);
    pthread_mutex_unlock(&s->frame_lock);

    if (ok && s->cb.on_resize) s->cb.on_resize(s->cb.userdata, w, h);
    return ok;
}

// MARK: - Pointer

static BOOL mrdp_pointer_new(rdpContext* context, rdpPointer* pointer) {
    mrdp_pointer* p = (mrdp_pointer*)pointer;
    size_t size = 4ull * pointer->width * pointer->height;
    p->bgra = calloc(1, size ? size : 4);
    if (!p->bgra) return FALSE;
    if (size == 0) return TRUE;
    return freerdp_image_copy_from_pointer_data(
        p->bgra, PIXEL_FORMAT_BGRA32, 0, 0, 0, pointer->width, pointer->height,
        pointer->xorMaskData, pointer->lengthXorMask, pointer->andMaskData,
        pointer->lengthAndMask, pointer->xorBpp, context->gdi ? &context->gdi->palette : NULL);
}

static void mrdp_pointer_free(rdpContext* context, rdpPointer* pointer) {
    WINPR_UNUSED(context);
    mrdp_pointer* p = (mrdp_pointer*)pointer;
    free(p->bgra);
    p->bgra = NULL;
}

static void notify_cursor(rdpContext* context, mrdp_cursor_kind kind, const mrdp_pointer* p) {
    mrdp_session* s = session_of(context);
    if (!s->cb.on_cursor) return;
    if (kind == MRDP_CURSOR_IMAGE && p && p->bgra && p->pointer.width && p->pointer.height) {
        s->cb.on_cursor(s->cb.userdata, kind, p->bgra, p->pointer.width, p->pointer.height,
                        p->pointer.xPos, p->pointer.yPos);
    } else {
        s->cb.on_cursor(s->cb.userdata, kind == MRDP_CURSOR_IMAGE ? MRDP_CURSOR_HIDDEN : kind,
                        NULL, 0, 0, 0, 0);
    }
}

static BOOL mrdp_pointer_set(rdpContext* context, rdpPointer* pointer) {
    notify_cursor(context, MRDP_CURSOR_IMAGE, (const mrdp_pointer*)pointer);
    return TRUE;
}

static BOOL mrdp_pointer_set_null(rdpContext* context) {
    notify_cursor(context, MRDP_CURSOR_HIDDEN, NULL);
    return TRUE;
}

static BOOL mrdp_pointer_set_default(rdpContext* context) {
    notify_cursor(context, MRDP_CURSOR_DEFAULT, NULL);
    return TRUE;
}

static BOOL mrdp_pointer_set_position(rdpContext* context, UINT32 x, UINT32 y) {
    // Warping the local pointer would fight the user; ignore server moves.
    WINPR_UNUSED(context);
    WINPR_UNUSED(x);
    WINPR_UNUSED(y);
    return TRUE;
}

static void mrdp_register_pointer(rdpContext* context) {
    rdpPointer pointer = { 0 };
    pointer.size = sizeof(mrdp_pointer);
    pointer.New = mrdp_pointer_new;
    pointer.Free = mrdp_pointer_free;
    pointer.Set = mrdp_pointer_set;
    pointer.SetNull = mrdp_pointer_set_null;
    pointer.SetDefault = mrdp_pointer_set_default;
    pointer.SetPosition = mrdp_pointer_set_position;
    graphics_register_pointer(context->graphics, &pointer);
}

// MARK: - Display control (dynamic resolution)

static int layout_equal(const mrdp_layout* a, const mrdp_layout* b) {
    return a->width == b->width && a->height == b->height &&
           a->desktop_scale == b->desktop_scale && a->device_scale == b->device_scale;
}

// Caller holds chan_lock.
static void send_pending_layout(mrdp_session* s) {
    if (!s->disp || !s->disp_ready || !s->has_pending_layout || !s->connected) return;
    if (layout_equal(&s->pending_layout, &s->sent_layout)) return;

    const mrdp_layout* l = &s->pending_layout;
    DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Width = l->width;
    layout.Height = l->height;
    layout.Orientation = ORIENTATION_LANDSCAPE;
    layout.DesktopScaleFactor = l->desktop_scale ? l->desktop_scale : 100;
    layout.DeviceScaleFactor = l->device_scale ? l->device_scale : 100;
    // Physical size in mm at ~96 DPI * scale; servers only use it for DPI hints.
    layout.PhysicalWidth = (UINT32)((double)l->width * 25.4 / 96.0 * 100.0 / layout.DesktopScaleFactor);
    layout.PhysicalHeight = (UINT32)((double)l->height * 25.4 / 96.0 * 100.0 / layout.DesktopScaleFactor);

    if (s->disp->SendMonitorLayout(s->disp, 1, &layout) == CHANNEL_RC_OK)
        s->sent_layout = *l;
}

static UINT mrdp_disp_caps(DispClientContext* disp, UINT32 max_monitors, UINT32 factor_a,
                           UINT32 factor_b) {
    WINPR_UNUSED(max_monitors);
    WINPR_UNUSED(factor_a);
    WINPR_UNUSED(factor_b);
    mrdp_session* s = disp->custom;
    if (!s) return CHANNEL_RC_OK;
    pthread_mutex_lock(&s->chan_lock);
    s->disp_ready = 1;
    send_pending_layout(s);
    pthread_mutex_unlock(&s->chan_lock);
    return CHANNEL_RC_OK;
}

int mrdp_request_resize(mrdp_session* s, uint32_t width, uint32_t height, uint32_t desktop_scale,
                        uint32_t device_scale) {
    if (!s || !s->dynamic_resolution) return 0;
    if (width < DISPLAY_CONTROL_MIN_MONITOR_WIDTH) width = DISPLAY_CONTROL_MIN_MONITOR_WIDTH;
    if (height < DISPLAY_CONTROL_MIN_MONITOR_HEIGHT) height = DISPLAY_CONTROL_MIN_MONITOR_HEIGHT;
    if (width > DISPLAY_CONTROL_MAX_MONITOR_WIDTH) width = DISPLAY_CONTROL_MAX_MONITOR_WIDTH;
    if (height > DISPLAY_CONTROL_MAX_MONITOR_HEIGHT) height = DISPLAY_CONTROL_MAX_MONITOR_HEIGHT;
    width &= ~1u; // the protocol requires an even width

    pthread_mutex_lock(&s->chan_lock);
    s->pending_layout = (mrdp_layout){ width, height, desktop_scale, device_scale };
    s->has_pending_layout = 1;
    send_pending_layout(s);
    pthread_mutex_unlock(&s->chan_lock);
    return 1;
}

// MARK: - Clipboard

static mrdp_session* clip_session(CliprdrClientContext* cliprdr) {
    // The file context owns cliprdr->custom and keeps the session for us.
    CliprdrFileContext* file = cliprdr ? cliprdr->custom : NULL;
    return file ? cliprdr_file_context_get_context(file) : NULL;
}

static UINT clip_send_format_list(mrdp_session* s) {
    // Caller holds chan_lock.
    CliprdrClientContext* cliprdr = s->cliprdr;
    if (!cliprdr || !s->clip_ready) return CHANNEL_RC_OK;

    UINT32* ids = NULL;
    ClipboardLock(s->clipboard);
    UINT32 count = ClipboardGetFormatIds(s->clipboard, &ids);
    UINT32 file_id = ClipboardGetFormatId(s->clipboard, FORMAT_FILE_LIST);
    ClipboardUnlock(s->clipboard);

    // Offer the standard formats winpr synthesises (text, DIB) and the file
    // list; the MIME names it uses internally mean nothing to Windows.
    CLIPRDR_FORMAT* formats = calloc(count ? count : 1, sizeof(CLIPRDR_FORMAT));
    UINT32 n = 0;
    for (UINT32 i = 0; formats && i < count; i++) {
        if (ids[i] != 0 && ids[i] <= CF_MAX) {
            formats[n++].formatId = ids[i];
        } else if (ids[i] == file_id && file_id != 0 &&
                   cliprdr_file_context_current_flags(s->file) != 0) {
            formats[n].formatId = ids[i];
            formats[n++].formatName = (char*)FORMAT_FILE_LIST;
        }
    }
    free(ids);
    if (!formats) return CHANNEL_RC_NO_MEMORY;

    UINT rc = cliprdr_file_context_notify_new_client_format_list(s->file);
    if (rc == CHANNEL_RC_OK) {
        CLIPRDR_FORMAT_LIST list = { 0 };
        list.common.msgType = CB_FORMAT_LIST;
        list.numFormats = n;
        list.formats = formats;
        rc = cliprdr->ClientFormatList(cliprdr, &list);
        if (rc == CHANNEL_RC_OK) s->clip_lists_sent++;
    }
    free(formats);
    return rc;
}

// Returns the serial of the format list sent, or 0 if none was sent.
static uint32_t clip_offer(mrdp_session* s) {
    pthread_mutex_lock(&s->chan_lock);
    uint32_t before = s->clip_lists_sent;
    (void)clip_send_format_list(s);
    uint32_t serial = s->clip_lists_sent != before ? s->clip_lists_sent : 0;
    pthread_mutex_unlock(&s->chan_lock);
    return serial;
}

void mrdp_set_local_clipboard(mrdp_session* s, const char* utf8_text, const uint8_t* bmp,
                              size_t bmp_length) {
    if (!s || !s->clipboard) return;
    ClipboardLock(s->clipboard);
    (void)ClipboardEmpty(s->clipboard);
    // wClipboard holds one source format and synthesises the rest, so text wins.
    if (utf8_text && *utf8_text) {
        UINT32 id = ClipboardRegisterFormat(s->clipboard, MIME_UTF8);
        (void)ClipboardSetData(s->clipboard, id, utf8_text, (UINT32)strlen(utf8_text) + 1);
    } else if (bmp && bmp_length > 0 && bmp_length < UINT32_MAX) {
        UINT32 id = ClipboardRegisterFormat(s->clipboard, MIME_BMP);
        (void)ClipboardSetData(s->clipboard, id, bmp, (UINT32)bmp_length);
    }
    ClipboardUnlock(s->clipboard);
    clip_offer(s);
}

uint32_t mrdp_set_local_files(mrdp_session* s, const char* uri_list) {
    if (!s || !s->clipboard) return 0;
    size_t len = uri_list ? strlen(uri_list) : 0;
    if (len == 0 || len >= UINT32_MAX) {
        mrdp_set_local_clipboard(s, NULL, NULL, 0);
        return 0;
    }
    ClipboardLock(s->clipboard);
    (void)ClipboardEmpty(s->clipboard);
    UINT32 id = ClipboardRegisterFormat(s->clipboard, MIME_URI_LIST);
    (void)ClipboardSetData(s->clipboard, id, uri_list, (UINT32)len);
    ClipboardUnlock(s->clipboard);
    // Lets the file context answer the server's file contents requests.
    (void)cliprdr_file_context_update_client_data(s->file, uri_list, len);
    return clip_offer(s);
}

static UINT clip_monitor_ready(CliprdrClientContext* cliprdr, const CLIPRDR_MONITOR_READY* ready) {
    WINPR_UNUSED(ready);
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;

    CLIPRDR_GENERAL_CAPABILITY_SET general = { 0 };
    general.capabilitySetType = CB_CAPSTYPE_GENERAL;
    general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    general.version = CB_CAPS_VERSION_2;
    general.generalFlags = CB_USE_LONG_FORMAT_NAMES | cliprdr_file_context_current_flags(s->file);
    CLIPRDR_CAPABILITIES caps = { 0 };
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&general;
    UINT rc = cliprdr->ClientCapabilities(cliprdr, &caps);
    if (rc != CHANNEL_RC_OK) return rc;

    pthread_mutex_lock(&s->chan_lock);
    s->clip_ready = 1;
    // A new channel: count lists and responses afresh so they stay paired.
    s->clip_lists_sent = s->clip_lists_answered = 0;
    rc = clip_send_format_list(s);
    pthread_mutex_unlock(&s->chan_lock);
    return rc;
}

static UINT clip_server_capabilities(CliprdrClientContext* cliprdr,
                                     const CLIPRDR_CAPABILITIES* caps) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;
    // File copy is only used when the server's general flags allow streams.
    (void)cliprdr_file_context_remote_set_flags(s->file, 0);
    const BYTE* p = (const BYTE*)caps->capabilitySets;
    for (UINT32 i = 0; p && i < caps->cCapabilitiesSets; i++) {
        const CLIPRDR_CAPABILITY_SET* set = (const CLIPRDR_CAPABILITY_SET*)p;
        if (set->capabilitySetType == CB_CAPSTYPE_GENERAL) {
            const CLIPRDR_GENERAL_CAPABILITY_SET* general = (const CLIPRDR_GENERAL_CAPABILITY_SET*)set;
            (void)cliprdr_file_context_remote_set_flags(s->file, general->generalFlags);
            break;
        }
        if (set->capabilitySetLength == 0) break;
        p += set->capabilitySetLength;
    }
    return CHANNEL_RC_OK;
}

static UINT clip_request(CliprdrClientContext* cliprdr, UINT32 format) {
    CLIPRDR_FORMAT_DATA_REQUEST request = { 0 };
    request.common.msgType = CB_FORMAT_DATA_REQUEST;
    request.requestedFormatId = format;
    return cliprdr->ClientFormatDataRequest(cliprdr, &request);
}

static UINT clip_server_format_list(CliprdrClientContext* cliprdr,
                                    const CLIPRDR_FORMAT_LIST* list) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;

    CLIPRDR_FORMAT_LIST_RESPONSE response = { 0 };
    response.common.msgType = CB_FORMAT_LIST_RESPONSE;
    response.common.msgFlags = CB_RESPONSE_OK;
    UINT rc = cliprdr->ClientFormatListResponse(cliprdr, &response);
    if (rc != CHANNEL_RC_OK) return rc;

    UINT32 file_format = 0, wanted = 0;
    for (UINT32 i = 0; i < list->numFormats; i++) {
        const CLIPRDR_FORMAT* f = &list->formats[i];
        if (f->formatName && strcmp(f->formatName, FORMAT_FILE_LIST) == 0) file_format = f->formatId;
        if (f->formatId == CF_UNICODETEXT) wanted = f->formatId;
        else if (wanted != CF_UNICODETEXT &&
                 (f->formatId == CF_DIB || (f->formatId == CF_DIBV5 && wanted != CF_DIB)))
            wanted = f->formatId;
    }
    if (cliprdr_file_context_current_flags(s->file) == 0) file_format = 0;

    pthread_mutex_lock(&s->fetch_lock);
    s->server_file_format = file_format;
    s->format_serial++;
    pthread_mutex_unlock(&s->fetch_lock);

    if (file_format) {
        // Files are offered on the Mac and fetched only when pasted.
        rc = cliprdr_file_context_notify_new_server_format_list(s->file);
        if (rc != CHANNEL_RC_OK) return rc;
        if (s->cb.on_remote_clipboard)
            s->cb.on_remote_clipboard(s->cb.userdata, MRDP_CLIP_FILES, NULL, 0);
        return CHANNEL_RC_OK;
    }

    // Fetch eagerly: macOS has no cheap way to render on demand from a
    // background network round trip. Text beats images.
    if (!wanted) return CHANNEL_RC_OK;
    pthread_mutex_lock(&s->fetch_lock);
    s->requested_format = wanted;
    s->eager_pending++;
    pthread_mutex_unlock(&s->fetch_lock);
    rc = clip_request(cliprdr, wanted);
    if (rc != CHANNEL_RC_OK) {
        pthread_mutex_lock(&s->fetch_lock);
        s->eager_pending--;
        pthread_mutex_unlock(&s->fetch_lock);
    }
    return rc;
}

static UINT clip_server_format_list_response(CliprdrClientContext* cliprdr,
                                             const CLIPRDR_FORMAT_LIST_RESPONSE* response) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s || !response) return CHANNEL_RC_OK;
    // Responses come back in the order the lists were sent.
    pthread_mutex_lock(&s->chan_lock);
    uint32_t serial = ++s->clip_lists_answered;
    pthread_mutex_unlock(&s->chan_lock);
    if (s->cb.on_local_clipboard_answered) {
        int accepted = (response->common.msgFlags & CB_RESPONSE_OK) != 0;
        s->cb.on_local_clipboard_answered(s->cb.userdata, serial, accepted);
    }
    return CHANNEL_RC_OK;
}

// macOS file names are usually decomposed (NFD); Windows shows decomposed
// Hangul as separate jamo, so send composed (NFC) names.
static void clip_compose_name(WCHAR* name, size_t capacity) {
    CFIndex len = 0;
    while ((size_t)len < capacity && name[len]) len++;
    CFMutableStringRef str = CFStringCreateMutable(kCFAllocatorDefault, 0);
    if (!str) return;
    CFStringAppendCharacters(str, (const UniChar*)name, len);
    CFStringNormalize(str, kCFStringNormalizationFormC);
    CFIndex composed = CFStringGetLength(str);
    if ((size_t)composed < capacity) {
        CFStringGetCharacters(str, CFRangeMake(0, composed), (UniChar*)name);
        name[composed] = 0;
    }
    CFRelease(str);
}

static UINT clip_server_format_data_request(CliprdrClientContext* cliprdr,
                                            const CLIPRDR_FORMAT_DATA_REQUEST* request) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;
    UINT32 size = 0;
    ClipboardLock(s->clipboard);
    UINT32 file_id = ClipboardGetFormatId(s->clipboard, FORMAT_FILE_LIST);
    BYTE* data = ClipboardGetData(s->clipboard, request->requestedFormatId, &size);
    ClipboardUnlock(s->clipboard);

    // winpr returns FILEDESCRIPTORW structs; the wire format is a packed list.
    if (data && file_id != 0 && request->requestedFormatId == file_id) {
        FILEDESCRIPTORW* descriptors = (FILEDESCRIPTORW*)data;
        for (UINT32 i = 0; i < size / sizeof(FILEDESCRIPTORW); i++)
            clip_compose_name(descriptors[i].cFileName, ARRAYSIZE(descriptors[i].cFileName));
        BYTE* packed = NULL;
        UINT32 packed_size = 0;
        UINT err = cliprdr_serialize_file_list_ex(
            cliprdr_file_context_remote_get_flags(s->file), (const FILEDESCRIPTORW*)data,
            size / sizeof(FILEDESCRIPTORW), &packed, &packed_size);
        free(data);
        data = err ? NULL : packed;
        size = err ? 0 : packed_size;
        if (err) free(packed);
    }

    CLIPRDR_FORMAT_DATA_RESPONSE response = { 0 };
    response.common.msgType = CB_FORMAT_DATA_RESPONSE;
    if (data) {
        response.common.msgFlags = CB_RESPONSE_OK;
        response.common.dataLen = size;
        response.requestedFormatData = data;
    } else {
        response.common.msgFlags = CB_RESPONSE_FAIL;
    }
    UINT rc = cliprdr->ClientFormatDataResponse(cliprdr, &response);
    free(data);
    return rc;
}

static void clip_deliver_eager(mrdp_session* s, UINT32 format,
                               const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
    if (!format || (response->common.msgFlags & CB_RESPONSE_FAIL) || !s->cb.on_remote_clipboard)
        return;

    // Convert with a scratch wClipboard so the one we offer stays intact.
    wClipboard* scratch = ClipboardCreate();
    if (!scratch) return;

    int text = format == CF_UNICODETEXT;
    UINT32 target = ClipboardRegisterFormat(scratch, text ? MIME_UTF8 : MIME_BMP);
    UINT32 size = 0;
    BYTE* data = NULL;
    if (ClipboardSetData(scratch, format, response->requestedFormatData, response->common.dataLen))
        data = ClipboardGetData(scratch, target, &size);

    if (data && size > 0) {
        if (text) size = (UINT32)strnlen((const char*)data, size);
        s->cb.on_remote_clipboard(s->cb.userdata, text ? MRDP_CLIP_TEXT : MRDP_CLIP_IMAGE_BMP,
                                  data, size);
    }
    free(data);
    ClipboardDestroy(scratch);
}

static UINT clip_server_format_data_response(CliprdrClientContext* cliprdr,
                                             const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;

    // Replies come in request order: eager requests were sent first.
    pthread_mutex_lock(&s->fetch_lock);
    if (s->eager_pending > 0) {
        s->eager_pending--;
        UINT32 format = s->eager_pending == 0 ? s->requested_format : 0;
        pthread_mutex_unlock(&s->fetch_lock);
        clip_deliver_eager(s, format, response);
        return CHANNEL_RC_OK;
    }
    if (s->fetch_waiting && !s->fetch_done) {
        int ok = !(response->common.msgFlags & CB_RESPONSE_FAIL) && response->requestedFormatData &&
                 response->common.dataLen > 0;
        if (ok && (s->fetch_data = malloc(response->common.dataLen))) {
            memcpy(s->fetch_data, response->requestedFormatData, response->common.dataLen);
            s->fetch_len = response->common.dataLen;
        }
        s->fetch_done = 1;
        pthread_cond_broadcast(&s->fetch_cond);
    }
    pthread_mutex_unlock(&s->fetch_lock);
    return CHANNEL_RC_OK;
}

// Fetches one server format while the main thread waits (a paste on the Mac).
// Returns malloc'd data or NULL.
static BYTE* clip_fetch(mrdp_session* s, UINT32 format, UINT32* len) {
    *len = 0;
    pthread_mutex_lock(&s->fetch_lock);
    if (s->fetch_waiting) {           // a paste is already waiting
        pthread_mutex_unlock(&s->fetch_lock);
        return NULL;
    }
    s->fetch_waiting = 1;
    s->fetch_done = 0;
    s->fetch_data = NULL;
    s->fetch_len = 0;
    pthread_mutex_unlock(&s->fetch_lock);

    pthread_mutex_lock(&s->chan_lock);
    UINT rc = s->cliprdr && s->clip_ready ? clip_request(s->cliprdr, format) : ERROR_INVALID_STATE;
    pthread_mutex_unlock(&s->chan_lock);

    pthread_mutex_lock(&s->fetch_lock);
    if (rc == CHANNEL_RC_OK) {
        struct timeval now;
        gettimeofday(&now, NULL);
        struct timespec deadline = { now.tv_sec + MRDP_FETCH_TIMEOUT_SEC, now.tv_usec * 1000 };
        while (!s->fetch_done && s->connected) {
            if (pthread_cond_timedwait(&s->fetch_cond, &s->fetch_lock, &deadline) == ETIMEDOUT)
                break;
        }
    }
    BYTE* data = s->fetch_done ? s->fetch_data : NULL;
    *len = data ? s->fetch_len : 0;
    if (!s->fetch_done) free(s->fetch_data);   // never set, but keep it symmetric
    s->fetch_data = NULL;
    s->fetch_len = 0;
    s->fetch_waiting = 0;
    pthread_mutex_unlock(&s->fetch_lock);
    return data;
}

// MARK: - Server files

// Windows names use '\'; only plain relative paths are accepted.
static char* clip_local_path(const WCHAR* name, size_t capacity) {
    char* path = ConvertWCharNToUtf8Alloc(name, capacity, NULL);
    if (!path) return NULL;
    for (char* p = path; *p; p++)
        if (*p == '\\') *p = '/';
    const char* component = path;
    for (;;) {
        const char* slash = strchr(component, '/');
        size_t len = slash ? (size_t)(slash - component) : strlen(component);
        if (len == 0 || (len == 1 && component[0] == '.') ||
            (len == 2 && component[0] == '.' && component[1] == '.')) {
            free(path);
            return NULL;
        }
        if (!slash) break;
        component = slash + 1;
    }
    return path;
}

int mrdp_remote_files_fetch(mrdp_session* s, mrdp_remote_file** out) {
    if (out) *out = NULL;
    if (!s || !out) return -1;
    pthread_mutex_lock(&s->fetch_lock);
    UINT32 format = s->server_file_format;
    unsigned serial = s->format_serial;
    pthread_mutex_unlock(&s->fetch_lock);
    if (!format) return -1;

    UINT32 len = 0;
    BYTE* data = clip_fetch(s, format, &len);
    if (!data) return -1;
    FILEDESCRIPTORW* descriptors = NULL;
    UINT32 count = 0;
    UINT err = cliprdr_parse_file_list(data, len, &descriptors, &count);
    free(data);
    if (err) return -1;

    mrdp_remote_file* files = calloc(count ? count : 1, sizeof(*files));
    if (!files) {
        free(descriptors);
        return -1;
    }
    for (UINT32 i = 0; i < count; i++) {
        const FILEDESCRIPTORW* d = &descriptors[i];
        mrdp_remote_file* f = &files[i];
        f->name = clip_local_path(d->cFileName, ARRAYSIZE(d->cFileName));
        f->is_directory = (d->dwFlags & FD_ATTRIBUTES) &&
                          (d->dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY);
        f->has_size = (d->dwFlags & FD_FILESIZE) != 0;
        f->size = ((uint64_t)d->nFileSizeHigh << 32) | d->nFileSizeLow;
        if (d->dwFlags & FD_WRITESTIME) {
            // FILETIME counts 100 ns ticks since 1601.
            uint64_t ticks = ((uint64_t)d->ftLastWriteTime.dwHighDateTime << 32) |
                             d->ftLastWriteTime.dwLowDateTime;
            if (ticks > 116444736000000000ULL) {
                f->has_modified = 1;
                f->modified = (int64_t)((ticks - 116444736000000000ULL) / 10000000ULL);
            }
        }
    }
    free(descriptors);
    pthread_mutex_lock(&s->fetch_lock);
    s->files_serial = serial;
    pthread_mutex_unlock(&s->fetch_lock);
    *out = files;
    return (int)count;
}

void mrdp_remote_files_free(mrdp_remote_file* files, int count) {
    if (!files) return;
    for (int i = 0; i < count; i++) free(files[i].name);
    free(files);
}

static UINT clip_server_file_contents_response(CliprdrClientContext* cliprdr,
                                               const CLIPRDR_FILE_CONTENTS_RESPONSE* response) {
    mrdp_session* s = clip_session(cliprdr);
    if (!s) return CHANNEL_RC_OK;
    pthread_mutex_lock(&s->fetch_lock);
    if (s->contents_waiting && !s->contents_done && response->streamId == s->contents_stream) {
        int ok = (response->common.msgFlags & CB_RESPONSE_OK) &&
                 !(response->common.msgFlags & CB_RESPONSE_FAIL);
        UINT32 n = ok && response->requestedData ? response->cbRequested : 0;
        if (n > s->contents_capacity) ok = 0;
        else if (n > 0) memcpy(s->contents_buffer, response->requestedData, n);
        s->contents_ok = ok;
        s->contents_len = ok ? n : 0;
        s->contents_done = 1;
        pthread_cond_broadcast(&s->fetch_cond);
    }
    pthread_mutex_unlock(&s->fetch_lock);
    return CHANNEL_RC_OK;
}

// Sends one file contents request and waits for its reply. Returns 1 on success.
static int clip_read_contents(mrdp_session* s, uint32_t index, UINT32 flags, uint64_t offset,
                              uint32_t size, uint8_t* buffer, uint32_t* got) {
    *got = 0;
    pthread_mutex_lock(&s->contents_lock);
    pthread_mutex_lock(&s->fetch_lock);
    if (s->files_serial != s->format_serial) {
        // The server copied something else; list indexes no longer match.
        pthread_mutex_unlock(&s->fetch_lock);
        pthread_mutex_unlock(&s->contents_lock);
        return 0;
    }
    unsigned generation = s->clip_generation;
    UINT32 stream = ++s->contents_stream;
    s->contents_waiting = 1;
    s->contents_done = 0;
    s->contents_ok = 0;
    s->contents_len = 0;
    s->contents_buffer = buffer;
    s->contents_capacity = size;
    pthread_mutex_unlock(&s->fetch_lock);

    CLIPRDR_FILE_CONTENTS_REQUEST request = { 0 };
    request.common.msgType = CB_FILECONTENTS_REQUEST;
    request.streamId = stream;
    request.listIndex = index;
    request.dwFlags = flags;
    request.nPositionLow = (UINT32)(offset & 0xFFFFFFFF);
    request.nPositionHigh = (UINT32)(offset >> 32);
    request.cbRequested = size;

    pthread_mutex_lock(&s->chan_lock);
    CliprdrClientContext* cliprdr = s->clip_ready ? s->cliprdr : NULL;
    UINT rc = cliprdr && cliprdr->ClientFileContentsRequest
                  ? cliprdr->ClientFileContentsRequest(cliprdr, &request)
                  : ERROR_INVALID_STATE;
    pthread_mutex_unlock(&s->chan_lock);

    pthread_mutex_lock(&s->fetch_lock);
    if (rc == CHANNEL_RC_OK) {
        struct timeval now;
        gettimeofday(&now, NULL);
        struct timespec deadline = { now.tv_sec + MRDP_FETCH_TIMEOUT_SEC, now.tv_usec * 1000 };
        while (!s->contents_done && s->connected && generation == s->clip_generation) {
            if (pthread_cond_timedwait(&s->fetch_cond, &s->fetch_lock, &deadline) == ETIMEDOUT)
                break;
        }
    }
    int ok = s->contents_done && s->contents_ok;
    *got = ok ? s->contents_len : 0;
    s->contents_waiting = 0;
    s->contents_buffer = NULL;
    s->contents_capacity = 0;
    pthread_mutex_unlock(&s->fetch_lock);
    pthread_mutex_unlock(&s->contents_lock);
    return ok;
}

int64_t mrdp_remote_file_read(mrdp_session* s, uint32_t index, uint64_t offset, uint8_t* buffer,
                              uint32_t size) {
    if (!s || !buffer || size == 0) return -1;
    uint32_t got = 0;
    if (!clip_read_contents(s, index, FILECONTENTS_RANGE, offset, size, buffer, &got)) return -1;
    return got;
}

int mrdp_remote_file_size(mrdp_session* s, uint32_t index, uint64_t* size) {
    if (!s || !size) return 0;
    uint8_t buffer[8] = { 0 };
    uint32_t got = 0;
    if (!clip_read_contents(s, index, FILECONTENTS_SIZE, 0, sizeof(buffer), buffer, &got) ||
        got < sizeof(buffer))
        return 0;
    memcpy(size, buffer, sizeof(*size));
    return 1;
}

void mrdp_remote_file_cancel(mrdp_session* s) {
    if (!s) return;
    pthread_mutex_lock(&s->fetch_lock);
    s->clip_generation++;
    pthread_cond_broadcast(&s->fetch_cond);
    pthread_mutex_unlock(&s->fetch_lock);
}

static void clip_init(mrdp_session* s, CliprdrClientContext* cliprdr) {
    cliprdr->MonitorReady = clip_monitor_ready;
    cliprdr->ServerCapabilities = clip_server_capabilities;
    cliprdr->ServerFormatList = clip_server_format_list;
    cliprdr->ServerFormatListResponse = clip_server_format_list_response;
    cliprdr->ServerFormatDataRequest = clip_server_format_data_request;
    cliprdr->ServerFormatDataResponse = clip_server_format_data_response;
    // Sets cliprdr->custom and the file contents / lock handlers. Server file
    // contents come to us: we download them ourselves, with progress.
    (void)cliprdr_file_context_init(s->file, cliprdr);
    cliprdr->ServerFileContentsResponse = clip_server_file_contents_response;
    pthread_mutex_lock(&s->chan_lock);
    s->cliprdr = cliprdr;
    s->clip_ready = 0;
    pthread_mutex_unlock(&s->chan_lock);
}

static void clip_wake_fetch(mrdp_session* s) {
    pthread_mutex_lock(&s->fetch_lock);
    s->server_file_format = 0;
    s->eager_pending = 0;
    s->clip_generation++;
    pthread_cond_broadcast(&s->fetch_cond);
    pthread_mutex_unlock(&s->fetch_lock);
}

// MARK: - Channels

static void mrdp_on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e) {
    rdpContext* context = ctx;
    mrdp_session* s = session_of(context);

    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        clip_init(s, (CliprdrClientContext*)e->pInterface);
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        DispClientContext* disp = (DispClientContext*)e->pInterface;
        disp->custom = s;
        disp->DisplayControlCaps = mrdp_disp_caps;
        pthread_mutex_lock(&s->chan_lock);
        s->disp = disp;
        s->disp_ready = 0;
        pthread_mutex_unlock(&s->chan_lock);
    } else {
        // Graphics pipeline, video, etc. are wired to gdi by the common handler.
        freerdp_client_OnChannelConnectedEventHandler(ctx, e);
    }
}

static void mrdp_on_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e) {
    rdpContext* context = ctx;
    mrdp_session* s = session_of(context);

    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        pthread_mutex_lock(&s->chan_lock);
        s->cliprdr = NULL;
        s->clip_ready = 0;
        pthread_mutex_unlock(&s->chan_lock);
        clip_wake_fetch(s);
        CliprdrClientContext* cliprdr = (CliprdrClientContext*)e->pInterface;
        if (cliprdr) {
            (void)cliprdr_file_context_uninit(s->file, cliprdr);
            cliprdr->custom = NULL;
        }
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        pthread_mutex_lock(&s->chan_lock);
        s->disp = NULL;
        s->disp_ready = 0;
        pthread_mutex_unlock(&s->chan_lock);
        if (e->pInterface) ((DispClientContext*)e->pInterface)->custom = NULL;
    } else {
        freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
    }
}

// MARK: - Connection lifecycle

static BOOL mrdp_pre_connect(freerdp* instance) {
    rdpContext* context = instance->context;
    rdpSettings* settings = context->settings;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
        return FALSE;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_UNSPECIFIED))
        return FALSE;
    if (PubSub_SubscribeChannelConnected(context->pubSub, mrdp_on_channel_connected) < 0)
        return FALSE;
    if (PubSub_SubscribeChannelDisconnected(context->pubSub, mrdp_on_channel_disconnected) < 0)
        return FALSE;
    return TRUE;
}

static BOOL mrdp_post_connect(freerdp* instance) {
    rdpContext* context = instance->context;
    mrdp_session* s = session_of(context);

    pthread_mutex_lock(&s->frame_lock);
    BOOL ok = gdi_init(instance, PIXEL_FORMAT_BGRX32);
    pthread_mutex_unlock(&s->frame_lock);
    if (!ok) return FALSE;

    context->update->BeginPaint = mrdp_begin_paint;
    context->update->EndPaint = mrdp_end_paint;
    context->update->DesktopResize = mrdp_desktop_resize;
    mrdp_register_pointer(context);

    s->connected = 1;
    if (s->cb.on_connected)
        s->cb.on_connected(s->cb.userdata, context->gdi->width, context->gdi->height);
    return TRUE;
}

static void mrdp_post_disconnect(freerdp* instance) {
    rdpContext* context = instance->context;
    mrdp_session* s = session_of(context);
    s->connected = 0;
    PubSub_UnsubscribeChannelConnected(context->pubSub, mrdp_on_channel_connected);
    PubSub_UnsubscribeChannelDisconnected(context->pubSub, mrdp_on_channel_disconnected);
    pthread_mutex_lock(&s->frame_lock);
    gdi_free(instance);
    pthread_mutex_unlock(&s->frame_lock);
}

// MARK: - Certificates and credentials

static DWORD mrdp_verify_certificate(freerdp* instance, const char* host, UINT16 port,
                                     const char* common_name, const char* subject,
                                     const char* issuer, const char* fingerprint, DWORD flags) {
    WINPR_UNUSED(flags);
    mrdp_session* s = session_of(instance->context);
    if (!s->cb.on_verify_certificate) return MRDP_CERT_REJECT;
    return (DWORD)s->cb.on_verify_certificate(s->cb.userdata, host, port, common_name, subject,
                                              issuer, fingerprint, 0);
}

static DWORD mrdp_verify_changed_certificate(freerdp* instance, const char* host, UINT16 port,
                                             const char* common_name, const char* subject,
                                             const char* issuer, const char* new_fingerprint,
                                             const char* old_subject, const char* old_issuer,
                                             const char* old_fingerprint, DWORD flags) {
    WINPR_UNUSED(old_subject);
    WINPR_UNUSED(old_issuer);
    WINPR_UNUSED(old_fingerprint);
    WINPR_UNUSED(flags);
    mrdp_session* s = session_of(instance->context);
    if (!s->cb.on_verify_certificate) return MRDP_CERT_REJECT;
    return (DWORD)s->cb.on_verify_certificate(s->cb.userdata, host, port, common_name, subject,
                                              issuer, new_fingerprint, 1);
}

static void copy_into(char* dst, size_t len, const char* src) {
    if (src) strncpy(dst, src, len - 1);
    dst[len - 1] = '\0';
}

static void replace_string(char** target, const char* value) {
    free(*target);
    *target = value && *value ? _strdup(value) : NULL;
}

static BOOL mrdp_authenticate(freerdp* instance, char** username, char** password, char** domain,
                              rdp_auth_reason reason) {
    mrdp_session* s = session_of(instance->context);
    if (!s->cb.on_authenticate) return FALSE;

    int gateway = 0;
    switch (reason) {
        case AUTH_NLA:
        case AUTH_TLS:
        case AUTH_RDP:
        case AUTH_RDSTLS:
            break;
        case GW_AUTH_HTTP:
        case GW_AUTH_RDG:
        case GW_AUTH_RPC:
            gateway = 1;
            break;
        default:
            return FALSE; // smartcard / FIDO PINs are not supported yet
    }

    char user[256], pass[256], dom[256];
    copy_into(user, sizeof(user), *username);
    copy_into(pass, sizeof(pass), *password);
    copy_into(dom, sizeof(dom), *domain);

    int ok = s->cb.on_authenticate(s->cb.userdata, gateway, user, sizeof(user), pass, sizeof(pass),
                                   dom, sizeof(dom));
    if (ok) {
        replace_string(username, user);
        replace_string(password, pass);
        replace_string(domain, dom);
    }
    memset(pass, 0, sizeof(pass));
    return ok ? TRUE : FALSE;
}

static BOOL mrdp_client_new(freerdp* instance, rdpContext* context) {
    WINPR_UNUSED(context);
    instance->PreConnect = mrdp_pre_connect;
    instance->PostConnect = mrdp_post_connect;
    instance->PostDisconnect = mrdp_post_disconnect;
    instance->VerifyCertificateEx = mrdp_verify_certificate;
    instance->VerifyChangedCertificateEx = mrdp_verify_changed_certificate;
    instance->AuthenticateEx = mrdp_authenticate;
    return TRUE;
}

// MARK: - Settings

static BOOL set_string(rdpSettings* settings, FreeRDP_Settings_Keys_String key, const char* value) {
    if (!value || !*value) return TRUE;
    return freerdp_settings_set_string(settings, key, value);
}

static BOOL apply_config(rdpSettings* settings, const mrdp_config* c) {
    BOOL ok = TRUE;
    ok &= set_string(settings, FreeRDP_ServerHostname, c->hostname);
    ok &= freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, c->port ? c->port : 3389);
    ok &= set_string(settings, FreeRDP_Username, c->username);
    ok &= set_string(settings, FreeRDP_Password, c->password);
    ok &= set_string(settings, FreeRDP_Domain, c->domain);

    ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, c->width ? c->width : 1280);
    ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, c->height ? c->height : 800);
    ok &= freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth,
                                      c->color_depth ? c->color_depth : 32);
    if (c->keyboard_layout)
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_KeyboardLayout, c->keyboard_layout);
    // Korean layouts: report a Korean 101-key Type 3 keyboard (type 8, subtype 3),
    // where right Alt (E0 38) is Han/Eng and right Ctrl (E0 1D) is Hanja. The
    // dedicated 103-key scancodes (0x72/0x71) map to nothing in kbdkor.
    // FreeRDP only does the equivalent for Japanese.
    if ((c->keyboard_layout & 0xFFFF) == 0x0412) {
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_KeyboardType, WINPR_KBD_TYPE_KOREAN);
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_KeyboardSubType, 3);
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_KeyboardFunctionKey, 12);
    }

    ok &= freerdp_settings_set_bool(settings, FreeRDP_ConsoleSession, c->console_session != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, c->use_nla != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, c->ignore_certificate != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SmartSizing, c->smart_sizing != 0);

    // Graphics pipeline (RDP 8+) with H.264/AVC444 and progressive RemoteFX;
    // it needs a 32bpp session. Older servers fall back to the bitmap codecs.
    const BOOL truecolor = freerdp_settings_get_uint32(settings, FreeRDP_ColorDepth) == 32;
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_GfxH264, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, truecolor);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_FrameMarkerCommandEnabled, TRUE);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SurfaceFrameMarkerEnabled, TRUE);

    // Large (up to 384x384) remote pointer shapes.
    ok &= freerdp_settings_set_uint32(settings, FreeRDP_LargePointerFlag,
                                      LARGE_POINTER_FLAG_96x96 | LARGE_POINTER_FLAG_384x384);

    // Dynamic resolution and high-DPI scaling.
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl,
                                    c->dynamic_resolution != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate,
                                    c->dynamic_resolution != 0);
    if (c->desktop_scale >= 100 && c->desktop_scale <= 500)
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, c->desktop_scale);
    if (c->device_scale == 100 || c->device_scale == 140 || c->device_scale == 180)
        ok &= freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, c->device_scale);

    // Channels below are loaded by freerdp_client_load_channels from these flags.
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, c->redirect_clipboard != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, c->audio_mode == 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, c->audio_mode == 1);
    if (c->redirect_home_drive) {
        const char* const params[] = { "drive", "Mac", "%" };
        ok &= freerdp_client_add_device_channel(settings, ARRAYSIZE(params), params);
        ok &= freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, TRUE);
    }

    ok &= freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, c->disable_wallpaper != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_DisableThemes, c->disable_themes != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, c->font_smoothing != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition,
                                    c->desktop_composition != 0);
    // mRemoteNG's "Cache Bitmaps" is not honoured: FreeRDP 3.33's persistent bitmap
    // cache trips an assertion during activation and aborts the whole app.
    ok &= freerdp_settings_set_bool(settings, FreeRDP_BitmapCachePersistEnabled, FALSE);
    freerdp_performance_flags_make(settings);

    if (c->gateway_usage != MRDP_GATEWAY_NEVER && c->gateway_hostname && *c->gateway_hostname) {
        ok &= set_string(settings, FreeRDP_GatewayHostname, c->gateway_hostname);
        ok &= set_string(settings, FreeRDP_GatewayUsername, c->gateway_username);
        ok &= set_string(settings, FreeRDP_GatewayPassword, c->gateway_password);
        ok &= set_string(settings, FreeRDP_GatewayDomain, c->gateway_domain);
        ok &= freerdp_set_gateway_usage_method(settings, c->gateway_usage == MRDP_GATEWAY_ALWAYS
                                                             ? TSC_PROXY_MODE_DIRECT
                                                             : TSC_PROXY_MODE_DETECT);
    }

    if (c->load_balance_info && *c->load_balance_info) {
        size_t len = strlen(c->load_balance_info);
        ok &= freerdp_settings_set_pointer_len(settings, FreeRDP_LoadBalanceInfo,
                                               c->load_balance_info, len);
    }

    if (c->remote_program && *c->remote_program) {
        ok &= freerdp_settings_set_bool(settings, FreeRDP_RemoteApplicationMode, TRUE);
        ok &= set_string(settings, FreeRDP_RemoteApplicationProgram, c->remote_program);
    }
    return ok;
}

// MARK: - Session

mrdp_session* mrdp_session_new(const mrdp_config* config, const mrdp_callbacks* callbacks) {
    mrdp_session* s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->cb = *callbacks;
    pthread_mutex_init(&s->frame_lock, NULL);
    pthread_mutex_init(&s->chan_lock, NULL);
    s->dynamic_resolution = config->dynamic_resolution != 0;
    s->korean_keyboard = (config->keyboard_layout & 0xFFFF) == 0x0412;
    s->sent_layout = (mrdp_layout){ config->width, config->height, config->desktop_scale,
                                    config->device_scale };
    pthread_mutex_init(&s->fetch_lock, NULL);
    pthread_cond_init(&s->fetch_cond, NULL);
    pthread_mutex_init(&s->contents_lock, NULL);
    s->clipboard = ClipboardCreate();
    if (!s->clipboard) goto fail;
    s->file = cliprdr_file_context_new(s);
    if (!s->file) goto fail;
    (void)cliprdr_file_context_set_locally_available(s->file, TRUE);

    RDP_CLIENT_ENTRY_POINTS ep = { 0 };
    ep.Version = RDP_CLIENT_INTERFACE_VERSION;
    ep.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
    ep.ContextSize = sizeof(mrdp_context);
    ep.ClientNew = mrdp_client_new;

    s->context = freerdp_client_context_new(&ep);
    if (!s->context) goto fail;
    ((mrdp_context*)s->context)->session = s;

    if (!apply_config(s->context->settings, config)) goto fail;
    return s;

fail:
    if (s->context) freerdp_client_context_free(s->context);
    if (s->file) cliprdr_file_context_free(s->file);
    if (s->clipboard) ClipboardDestroy(s->clipboard);
    pthread_mutex_destroy(&s->frame_lock);
    pthread_mutex_destroy(&s->chan_lock);
    pthread_mutex_destroy(&s->fetch_lock);
    pthread_cond_destroy(&s->fetch_cond);
    pthread_mutex_destroy(&s->contents_lock);
    free(s);
    return NULL;
}

// Errors that mean "the session ended" rather than "something went wrong".
static UINT32 mrdp_reportable_error(UINT32 error) {
    switch (error) {
        case FREERDP_ERROR_CONNECT_CANCELLED:
        case MAKE_FREERDP_ERROR(ERRINFO, ERRINFO_RPC_INITIATED_DISCONNECT):
        case MAKE_FREERDP_ERROR(ERRINFO, ERRINFO_RPC_INITIATED_LOGOFF):
        case MAKE_FREERDP_ERROR(ERRINFO, ERRINFO_LOGOFF_BY_USER):
            return 0;
        default:
            return error;
    }
}

static void* mrdp_run(void* arg) {
    mrdp_session* s = arg;
    rdpContext* context = s->context;
    freerdp* instance = context->instance;

    if (freerdp_connect(instance)) {
        while (!freerdp_shall_disconnect_context(context)) {
            HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
            DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
            if (count == 0) break;
            if (WaitForMultipleObjects(count, handles, FALSE, 100) == WAIT_FAILED) break;
            if (!freerdp_check_event_handles(context)) break;
        }
    }

    UINT32 error = mrdp_reportable_error(freerdp_get_last_error(context));

    // Stop main-thread calls from reaching channels that are about to go away.
    pthread_mutex_lock(&s->chan_lock);
    s->connected = 0;
    s->disp = NULL;
    s->disp_ready = 0;
    s->cliprdr = NULL;
    s->clip_ready = 0;
    pthread_mutex_unlock(&s->chan_lock);
    clip_wake_fetch(s);

    freerdp_disconnect(instance);

    if (s->cb.on_disconnected) {
        const char* message = error ? freerdp_get_last_error_string(error) : NULL;
        s->cb.on_disconnected(s->cb.userdata, error, message);
    }
    return NULL;
}

int mrdp_session_start(mrdp_session* s) {
    if (!s || s->thread_started) return 0;
    if (pthread_create(&s->thread, NULL, mrdp_run, s) != 0) return 0;
    s->thread_started = 1;
    return 1;
}

void mrdp_session_stop(mrdp_session* s) {
    if (s && s->context) freerdp_abort_connect_context(s->context);
}

void mrdp_session_free(mrdp_session* s) {
    if (!s) return;
    mrdp_session_stop(s);
    if (s->thread_started) pthread_join(s->thread, NULL);
    freerdp_client_context_free(s->context);
    cliprdr_file_context_free(s->file);
    ClipboardDestroy(s->clipboard);
    pthread_mutex_destroy(&s->frame_lock);
    pthread_mutex_destroy(&s->chan_lock);
    pthread_mutex_destroy(&s->fetch_lock);
    pthread_cond_destroy(&s->fetch_cond);
    pthread_mutex_destroy(&s->contents_lock);
    free(s);
}

// MARK: - Frame access

const uint8_t* mrdp_lock_frame(mrdp_session* s, uint32_t* width, uint32_t* height,
                               uint32_t* stride) {
    pthread_mutex_lock(&s->frame_lock);
    rdpGdi* gdi = s->context->gdi;
    if (!gdi || !gdi->primary_buffer) return NULL;
    *width = gdi->width;
    *height = gdi->height;
    *stride = gdi->stride;
    return gdi->primary_buffer;
}

void mrdp_unlock_frame(mrdp_session* s) {
    pthread_mutex_unlock(&s->frame_lock);
}

// MARK: - Input

void mrdp_send_mouse_move(mrdp_session* s, uint16_t x, uint16_t y) {
    if (!s->connected) return;
    freerdp_input_send_mouse_event(s->context->input, PTR_FLAGS_MOVE, x, y);
}

void mrdp_send_mouse_button(mrdp_session* s, mrdp_mouse_button button, int down, uint16_t x,
                            uint16_t y) {
    if (!s->connected) return;
    if (button == MRDP_MOUSE_BACK || button == MRDP_MOUSE_FORWARD) {
        // Servers that do not take extended mouse events never see side buttons.
        if (!freerdp_settings_get_bool(s->context->settings, FreeRDP_HasExtendedMouseEvent)) return;
        UINT16 xflags = button == MRDP_MOUSE_BACK ? PTR_XFLAGS_BUTTON1 : PTR_XFLAGS_BUTTON2;
        if (down) xflags |= PTR_XFLAGS_DOWN;
        freerdp_input_send_extended_mouse_event(s->context->input, xflags, x, y);
        return;
    }
    UINT16 flags;
    switch (button) {
        case MRDP_MOUSE_RIGHT: flags = PTR_FLAGS_BUTTON2; break;
        case MRDP_MOUSE_MIDDLE: flags = PTR_FLAGS_BUTTON3; break;
        default: flags = PTR_FLAGS_BUTTON1; break;
    }
    if (down) flags |= PTR_FLAGS_DOWN;
    freerdp_input_send_mouse_event(s->context->input, flags, x, y);
}

void mrdp_send_mouse_wheel(mrdp_session* s, int horizontal, int32_t delta, uint16_t x,
                           uint16_t y) {
    if (!s->connected || delta == 0) return;
    if (delta > 255) delta = 255;
    if (delta < -255) delta = -255;
    // 9-bit two's complement rotation; the sign bit is PTR_FLAGS_WHEEL_NEGATIVE.
    UINT16 flags = (horizontal ? PTR_FLAGS_HWHEEL : PTR_FLAGS_WHEEL) |
                   ((UINT16)delta & (WheelRotationMask | PTR_FLAGS_WHEEL_NEGATIVE));
    freerdp_input_send_mouse_event(s->context->input, flags, x, y);
}

void mrdp_send_scancode(mrdp_session* s, uint32_t rdp_scancode, int down) {
    if (!s->connected || rdp_scancode == RDP_SCANCODE_UNKNOWN) return;
    freerdp_input_send_keyboard_event_ex(s->context->input, down != 0, FALSE, rdp_scancode);
}

void mrdp_send_key(mrdp_session* s, uint16_t mac_keycode, int down, int repeat) {
    if (!s->connected) return;
    DWORD scancode;
    if (mac_keycode == MAC_KEYCODE_LANG1) {
        scancode = s->korean_keyboard ? RDP_SCANCODE_RMENU : RDP_SCANCODE_HANGUL;
    } else if (mac_keycode == MAC_KEYCODE_LANG2) {
        scancode = s->korean_keyboard ? RDP_SCANCODE_RCONTROL : RDP_SCANCODE_HANJA;
    } else {
        DWORD vk = GetVirtualKeyCodeFromKeycode(mac_keycode, WINPR_KEYCODE_TYPE_APPLE);
        scancode = GetVirtualScanCodeFromVirtualKeyCode(vk, WINPR_KBD_TYPE_IBM_ENHANCED);
    }
    if (scancode == RDP_SCANCODE_UNKNOWN) return;
    freerdp_input_send_keyboard_event_ex(s->context->input, down != 0, repeat != 0, scancode);
}

void mrdp_send_unicode(mrdp_session* s, uint16_t code_unit, int down) {
    if (!s->connected) return;
    freerdp_input_send_unicode_keyboard_event(s->context->input, down ? 0 : KBD_FLAGS_RELEASE,
                                              code_unit);
}
