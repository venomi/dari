#include "mrdp_bridge.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/error.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <freerdp/scancode.h>
#include <freerdp/settings.h>
#include <winpr/input.h>
#include <winpr/synch.h>

// macOS virtual keycodes that winpr does not map (JIS/Korean language keys).
#define MAC_KEYCODE_LANG2 0x66 // Eisu  -> Hanja
#define MAC_KEYCODE_LANG1 0x68 // Kana  -> Hangul

typedef struct {
    rdpClientContext common;
    mrdp_session* session;
} mrdp_context;

struct mrdp_session {
    mrdp_callbacks cb;
    rdpContext* context;
    pthread_t thread;
    int thread_started;
    pthread_mutex_t frame_lock;
    volatile int connected;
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

// MARK: - Connection lifecycle

static BOOL mrdp_pre_connect(freerdp* instance) {
    rdpSettings* settings = instance->context->settings;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
        return FALSE;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_UNSPECIFIED))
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

    s->connected = 1;
    if (s->cb.on_connected)
        s->cb.on_connected(s->cb.userdata, context->gdi->width, context->gdi->height);
    return TRUE;
}

static void mrdp_post_disconnect(freerdp* instance) {
    mrdp_session* s = session_of(instance->context);
    s->connected = 0;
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

    ok &= freerdp_settings_set_bool(settings, FreeRDP_ConsoleSession, c->console_session != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, c->use_nla != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, c->ignore_certificate != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SmartSizing, c->smart_sizing != 0);

    // Static/dynamic virtual channels are not wired up yet, so keep the session
    // on the legacy bitmap path that gdi renders without extra plumbing.
    ok &= freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, FALSE);
    // Surface-bits codecs gdi decodes itself; RemoteFX needs a 32bpp session.
    ok &= freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec,
                                    freerdp_settings_get_uint32(settings, FreeRDP_ColorDepth) == 32);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, c->redirect_clipboard != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, c->audio_mode == 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, c->audio_mode == 1);

    ok &= freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, c->disable_wallpaper != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_DisableThemes, c->disable_themes != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, c->font_smoothing != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition,
                                    c->desktop_composition != 0);
    ok &= freerdp_settings_set_bool(settings, FreeRDP_BitmapCachePersistEnabled,
                                    c->bitmap_cache_persist != 0);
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
    pthread_mutex_destroy(&s->frame_lock);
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
    freerdp_disconnect(instance);
    s->connected = 0;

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
    pthread_mutex_destroy(&s->frame_lock);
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
        scancode = RDP_SCANCODE_HANGUL;
    } else if (mac_keycode == MAC_KEYCODE_LANG2) {
        scancode = RDP_SCANCODE_HANJA;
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
