#ifndef CAPTIONVOX_MOBILE_RUNTIME_H
#define CAPTIONVOX_MOBILE_RUNTIME_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* ABI v1. JSON controls only; audio never traverses this interface.
   One owner per handle. submit/poll may run concurrently; destroy must not race
   either operation. poll strings belong to the caller until string_free.
   Responses may contain OAuth credentials: never log or persist them except in
   the iOS Keychain. JSON size <= 256 KiB. All network requests are asynchronous. */
uint32_t cvx_runtime_abi_version(void);
void *cvx_runtime_create(void);
int32_t cvx_runtime_submit(void *handle, const char *request_json);
char *cvx_runtime_poll(void *handle);
void cvx_runtime_string_free(char *value);
void cvx_runtime_destroy(void *handle);
#ifdef __cplusplus
}
#endif
#endif
