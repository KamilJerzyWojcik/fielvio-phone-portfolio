#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
#define CV_EXPORT __attribute__((visibility("default")))
CV_EXPORT int cv_media_abi_version(void);
CV_EXPORT void* cv_media_create(unsigned capacity, double max_age);
// Additive iOS capability; the existing ABI and output-only constructor remain
// unchanged. Callback PCM is borrowed, PCM16 native-endian mono 24 kHz. It runs
// on a paced worker, must return promptly, and must not destroy its own peer.
typedef void (*cv_media_pcm_callback)(void* context, const int16_t* mono24k, unsigned count);
CV_EXPORT void* cv_media_create_headless(unsigned capacity, double max_age,
                                       cv_media_pcm_callback callback, void* context);
CV_EXPORT void cv_media_command(void*,const char* json);
CV_EXPORT int cv_media_append(void*,const float* mono24k,unsigned count);
CV_EXPORT void cv_media_mute(void*);
CV_EXPORT char* cv_media_poll(void*);
CV_EXPORT char* cv_media_snapshot(void*);
CV_EXPORT void cv_media_free(char*);
CV_EXPORT void cv_media_destroy(void*);
#ifdef __cplusplus
}
#endif
