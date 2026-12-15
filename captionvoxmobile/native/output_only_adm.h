#ifndef CAPTIONVOX_IOS_OUTPUT_ADM_H
#define CAPTIONVOX_IOS_OUTPUT_ADM_H
#include "api/audio/audio_device.h"
#include "api/scoped_refptr.h"
#include "captionvox_media.h"
namespace cv {
// Call only after Swift configures AVAudioSession for .playback/.mixWithOthers.
webrtc::scoped_refptr<webrtc::AudioDeviceModule> CreateOutputOnlyIOSADM();
// No AVAudioSession/AudioUnit side effects. The caller owns physical audio.
webrtc::scoped_refptr<webrtc::AudioDeviceModule> CreateHeadlessIOSADM(cv_media_pcm_callback callback, void* context);
}
#endif
