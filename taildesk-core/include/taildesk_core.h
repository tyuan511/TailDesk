#ifndef TAILDESK_CORE_H
#define TAILDESK_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TDEngineHandle TDEngineHandle;

typedef struct TDCallbacks {
    void *ctx;
    void (*on_state)(void *ctx, const char *state, const char *message);
    void (*on_video_frame)(void *ctx, const uint8_t *data, size_t len, bool is_keyframe, uint64_t pts_us);
    void (*on_keyframe_req)(void *ctx);
    void (*on_bitrate_update)(void *ctx, const char *json);
    void (*on_control_json)(void *ctx, const char *json);
    void (*on_input_json)(void *ctx, const char *json);
    void (*on_file_event_json)(void *ctx, const char *json);
    void (*on_stats_json)(void *ctx, const char *json);
    void (*on_audio_frame)(void *ctx, const uint8_t *data, size_t len);
} TDCallbacks;

TDEngineHandle *td_engine_create(TDCallbacks cbs);
void td_engine_destroy(TDEngineHandle *handle);

char *td_host_start(TDEngineHandle *handle, const char *bind_addr, uint16_t port, const char *pin);
void td_host_stop(TDEngineHandle *handle);

char *td_client_connect(TDEngineHandle *handle, const char *host, uint16_t port, const char *pin);
void td_client_disconnect(TDEngineHandle *handle);

void td_send_hevc_frame(TDEngineHandle *handle, const uint8_t *data, size_t len, uint64_t pts_us, bool is_keyframe);
void td_send_audio(TDEngineHandle *handle, const uint8_t *data, size_t len);
void td_request_keyframe(TDEngineHandle *handle);

void td_set_displays_json(TDEngineHandle *handle, const char *json);
void td_set_quality_json(TDEngineHandle *handle, const char *json);
void td_set_device_id(TDEngineHandle *handle, const char *device_id);
void td_set_trusted_ids_json(TDEngineHandle *handle, const char *json);
void td_send_control_json(TDEngineHandle *handle, const char *json);
void td_send_input_json(TDEngineHandle *handle, const char *json);

void td_send_file(TDEngineHandle *handle, const char *path);
void td_cancel_file(TDEngineHandle *handle, uint64_t transfer_id);
void td_set_download_dir(TDEngineHandle *handle, const char *path);

char *td_list_tailscale_peers_json(void);
char *td_local_info_json(void);
char *td_load_machines_json(void);
bool td_save_machines_json(const char *json);
char *td_probe_host_json(const char *host, uint16_t port);
char *td_probe_host_for_client_json(const char *host, uint16_t port, const char *client_id);

void td_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif // TAILDESK_CORE_H
