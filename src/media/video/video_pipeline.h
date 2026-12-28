#ifndef GREENOVERCAST_VIDEO_PIPELINE_H
#define GREENOVERCAST_VIDEO_PIPELINE_H

#include <SDL2/SDL.h>
#include <stddef.h>
#include <stdint.h>

#include "video_decoder.h"

#ifdef __cplusplus
extern "C" {
#endif

#define GO_VIDEO_PAYLOAD_TYPE 102

typedef struct GoVideoPipeline GoVideoPipeline;

typedef struct {
    SDL_Renderer* renderer;
    const char* bootstrap_path;
    int max_width;
    int max_height;
    GoVideoDecoderPreference decoder_preference;
} GoVideoPipelineConfig;

typedef struct {
    int rtp_packets;
    int payload_packets;
    int rejected_packets;
    int last_rejected_payload_type;
    int access_units;
    int decoded_frames;
    int rendered_frames;
    int source_width;
    int source_height;
    int frame_nals;
    int idr_nals;
    int parameter_nals;
    int auxiliary_nals;
    unsigned int last_timestamp;
    int synced;
    int discontinuities;
    int missing_packets;
    int late_packets;
    int decoder_send_errors;
    int decoder_receive_errors;
    int last_decoder_error;
    GoVideoDecoderBackend decoder_backend;
    int decoder_init_failures;
    int decoder_runtime_fallbacks;
    int decoder_backpressure_events;
    int decoder_corrupt_frames;
    int decoder_info_changes;
    int keyframe_requests;
    int pending_packets;
    int dropped_packets;
} GoVideoStats;

GoVideoPipeline* go_video_pipeline_create(const GoVideoPipelineConfig* config);
int go_video_pipeline_start(GoVideoPipeline* pipeline);
void go_video_pipeline_stop(GoVideoPipeline* pipeline);
int go_video_pipeline_set_payload_type(GoVideoPipeline* pipeline, int payload_type);
void go_video_pipeline_push_rtp(GoVideoPipeline* pipeline, const uint8_t* packet, size_t length);
int go_video_pipeline_render(GoVideoPipeline* pipeline);
/* Keep a second frame waiting so a burst of decoded frames is not dropped, at the
 * cost of up to one frame of extra latency. */
void go_video_pipeline_set_smooth(GoVideoPipeline* pipeline, int smooth);
int go_video_pipeline_needs_keyframe(const GoVideoPipeline* pipeline);
int go_video_pipeline_has_media(const GoVideoPipeline* pipeline);
int go_video_pipeline_failed(const GoVideoPipeline* pipeline);
void go_video_pipeline_note_keyframe_request(GoVideoPipeline* pipeline);
GoVideoStats go_video_pipeline_stats(GoVideoPipeline* pipeline);
int go_video_pipeline_destroy(GoVideoPipeline* pipeline);

#ifdef __cplusplus
}
#endif

#endif
