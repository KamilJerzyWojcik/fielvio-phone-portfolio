#include "captionvox_media.h"

int main() {
  void* media = cv_media_create(100, 0.8);
  cv_media_destroy(media);
  void* headless = cv_media_create_headless(100, 0.8, nullptr, nullptr);
  cv_media_destroy(headless);
  return cv_media_abi_version() == 1 ? 0 : 1;
}
