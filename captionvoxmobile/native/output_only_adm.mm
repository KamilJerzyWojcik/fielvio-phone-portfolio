#include "output_only_adm.h"
#include "api/make_ref_counted.h"
#include "headless_pcm_pump.h"
#include <AudioToolbox/AudioToolbox.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <span>

namespace cv {
class OutputOnlyIOSADM : public webrtc::AudioDeviceModule {
 public:
  explicit OutputOnlyIOSADM(cv_media_pcm_callback callback=nullptr,void* context=nullptr)
      : headless_(callback!=nullptr), pump_([this](int16_t* pcm,size_t frames) {
          size_t returned=0; int64_t elapsed=0,ntp=0;
          auto* transport=transport_.load(std::memory_order_acquire);
          if(transport && transport->NeedMorePlayData(frames,2,1,24000,pcm,returned,&elapsed,&ntp)==0) return returned;
          return size_t(0);
        },callback,context) {}
  ~OutputOnlyIOSADM() override { Terminate(); }
  int32_t ActiveAudioLayer(AudioLayer* layer) const override { *layer=kPlatformDefaultAudio; return 0; }
  int32_t RegisterAudioCallback(webrtc::AudioTransport* transport) override { transport_.store(transport); return 0; }
  int32_t Init() override { initialized_=true; return 0; }
  int32_t Terminate() override {
    StopPlayout();
    if (unit_) { AudioUnitUninitialize(unit_); AudioComponentInstanceDispose(unit_); unit_=nullptr; }
    initialized_=false; playout_initialized_=false; return 0;
  }
  bool Initialized() const override { return initialized_; }
  int16_t PlayoutDevices() override { return 1; }
  int16_t RecordingDevices() override { return 0; }
  int32_t PlayoutDeviceName(uint16_t index,char* name,char* guid) override {
    if(index) return -1;
    std::strcpy(name,"CaptionVox iOS output only"); if(guid) std::strcpy(guid,"captionvox-ios-output"); return 0;
  }
  int32_t RecordingDeviceName(uint16_t,char*,char*) override { return -1; }
  int32_t SetPlayoutDevice(uint16_t index) override { return index ? -1 : 0; }
  int32_t SetPlayoutDevice(WindowsDeviceType) override { return 0; }
  int32_t SetRecordingDevice(uint16_t) override { return -1; }
  int32_t SetRecordingDevice(WindowsDeviceType) override { return -1; }
  int32_t PlayoutIsAvailable(bool* value) override { *value=true; return 0; }
  int32_t InitPlayout() override {
    if(playout_initialized_) return 0;
    if(headless_) { playout_initialized_=true;return 0; }
    AudioComponentDescription description={kAudioUnitType_Output,kAudioUnitSubType_RemoteIO,kAudioUnitManufacturer_Apple,0,0};
    auto component=AudioComponentFindNext(nullptr,&description);
    if(!component || AudioComponentInstanceNew(component,&unit_)!=noErr) return -1;
    UInt32 disabled=0,enabled=1;
    // Input bus 1 is explicitly disabled. No input render callback or microphone tap exists.
    if(AudioUnitSetProperty(unit_,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,1,&disabled,sizeof(disabled))!=noErr ||
       AudioUnitSetProperty(unit_,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,0,&enabled,sizeof(enabled))!=noErr) return FailInitialization();
    AudioStreamBasicDescription format={};
    format.mSampleRate=48000;format.mFormatID=kAudioFormatLinearPCM;
    format.mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked;
    format.mBytesPerPacket=4;format.mFramesPerPacket=1;format.mBytesPerFrame=4;
    format.mChannelsPerFrame=2;format.mBitsPerChannel=16;
    if(AudioUnitSetProperty(unit_,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,sizeof(format))!=noErr) return FailInitialization();
    AURenderCallbackStruct callback={Render,this};
    if(AudioUnitSetProperty(unit_,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&callback,sizeof(callback))!=noErr || AudioUnitInitialize(unit_)!=noErr) return FailInitialization();
    buffered_frames_=0;offset_=0;playout_initialized_=true;return 0;
  }
  bool PlayoutIsInitialized() const override { return playout_initialized_; }
  int32_t RecordingIsAvailable(bool* value) override { *value=false;return 0; }
  int32_t InitRecording() override { return -1; }
  bool RecordingIsInitialized() const override { return false; }
  int32_t StartPlayout() override {
    if(!playout_initialized_) return -1;
    if(playing_.load()) return 0;
    playing_.store(true,std::memory_order_release);
    if(headless_) { if(pump_.Start()) return 0;playing_.store(false);return -1; }
    if(AudioOutputUnitStart(unit_)!=noErr) { playing_.store(false);return -1; }
    return 0;
  }
  int32_t StopPlayout() override {
    playing_.store(false,std::memory_order_release);
    if(headless_) pump_.Stop();
    if(unit_) AudioOutputUnitStop(unit_);
    return 0;
  }
  bool Playing() const override { return playing_.load(); }
  int32_t StartRecording() override { return -1; }
  int32_t StopRecording() override { return 0; }
  bool Recording() const override { return false; }
  int32_t InitSpeaker() override { return 0; }
  bool SpeakerIsInitialized() const override { return initialized_; }
  int32_t InitMicrophone() override { return -1; }
  bool MicrophoneIsInitialized() const override { return false; }
  int32_t SpeakerVolumeIsAvailable(bool* value) override { *value=false;return 0; }
  int32_t SetSpeakerVolume(uint32_t) override { return -1; }
  int32_t SpeakerVolume(uint32_t* value) const override { *value=255;return 0; }
  int32_t MaxSpeakerVolume(uint32_t* value) const override { *value=255;return 0; }
  int32_t MinSpeakerVolume(uint32_t* value) const override { *value=0;return 0; }
  int32_t MicrophoneVolumeIsAvailable(bool* value) override { *value=false;return 0; }
  int32_t SetMicrophoneVolume(uint32_t) override { return -1; }
  int32_t MicrophoneVolume(uint32_t* value) const override { *value=0;return 0; }
  int32_t MaxMicrophoneVolume(uint32_t* value) const override { *value=0;return 0; }
  int32_t MinMicrophoneVolume(uint32_t* value) const override { *value=0;return 0; }
  int32_t SpeakerMuteIsAvailable(bool* value) override { *value=false;return 0; }
  int32_t SetSpeakerMute(bool) override { return -1; }
  int32_t SpeakerMute(bool* value) const override { *value=!playing_.load();return 0; }
  int32_t MicrophoneMuteIsAvailable(bool* value) override { *value=false;return 0; }
  int32_t SetMicrophoneMute(bool) override { return -1; }
  int32_t MicrophoneMute(bool* value) const override { *value=true;return 0; }
  int32_t StereoPlayoutIsAvailable(bool* value) const override { *value=!headless_;return 0; }
  int32_t SetStereoPlayout(bool value) override { return value==!headless_ ? 0 : -1; }
  int32_t StereoPlayout(bool* value) const override { *value=!headless_;return 0; }
  int32_t StereoRecordingIsAvailable(bool* value) const override { *value=false;return 0; }
  int32_t SetStereoRecording(bool) override { return -1; }
  int32_t StereoRecording(bool* value) const override { *value=false;return 0; }
  int32_t PlayoutDelay(uint16_t* value) const override { *value=10;return 0; }
  bool BuiltInAECIsAvailable() const override { return false; }
  bool BuiltInAGCIsAvailable() const override { return false; }
  bool BuiltInNSIsAvailable() const override { return false; }
  int32_t EnableBuiltInAEC(bool value) override { return value ? -1 : 0; }
  int32_t EnableBuiltInAGC(bool value) override { return value ? -1 : 0; }
  int32_t EnableBuiltInNS(bool value) override { return value ? -1 : 0; }
  int GetPlayoutAudioParameters(webrtc::AudioParameters* value) const override { value->reset(headless_?24000:48000,headless_?1:2,size_t(headless_?240:480));return 0; }
  int GetRecordAudioParameters(webrtc::AudioParameters*) const override { return -1; }
 private:
  const bool headless_;
  HeadlessPCMPump pump_;
  int32_t FailInitialization() { AudioComponentInstanceDispose(unit_);unit_=nullptr;return -1; }
  static OSStatus Render(void* context,AudioUnitRenderActionFlags*,const AudioTimeStamp*,UInt32,UInt32 frames,AudioBufferList* buffers) {
    return static_cast<OutputOnlyIOSADM*>(context)->RenderFrames(frames,buffers);
  }
  OSStatus RenderFrames(UInt32 frames,AudioBufferList* buffers) {
    std::span<AudioBuffer> all(buffers->mBuffers,buffers->mNumberBuffers);
    for(auto& item:all) if(item.mData) std::memset(item.mData,0,item.mDataByteSize);
    if(!playing_.load(std::memory_order_acquire) || all.size()!=1) return noErr;
    auto& buffer=all.front();
    if(!buffer.mData || buffer.mNumberChannels!=2 || buffer.mDataByteSize<size_t(frames)*4) return kAudio_ParamError;
    std::span<int16_t> destination(static_cast<int16_t*>(buffer.mData),size_t(frames)*2);
    size_t copied=0;
    while(copied<frames) {
      if(offset_>=buffered_frames_) {
        scratch_.fill(0);size_t returned=0;int64_t elapsed=0,ntp=0;
        auto* transport=transport_.load(std::memory_order_acquire);
        if(transport) transport->NeedMorePlayData(480,4,2,48000,scratch_.data(),returned,&elapsed,&ntp);
        // ApplicationADM returns total interleaved samples. Reject malformed lengths.
        buffered_frames_=(returned<=scratch_.size() && returned%2==0) ? returned/2 : 0;
        offset_=0;
        if(!buffered_frames_) break;
      }
      const size_t take=std::min(size_t(frames)-copied,buffered_frames_-offset_);
      const auto source=std::span<int16_t>(scratch_).subspan(offset_*2,take*2);
      std::ranges::copy(source,destination.subspan(copied*2,take*2).begin());
      copied+=take;offset_+=take;
    }
    return noErr;
  }
  AudioUnit unit_=nullptr;
  std::atomic<webrtc::AudioTransport*> transport_{nullptr};
  std::atomic<bool> playing_{false};
  bool initialized_=false,playout_initialized_=false;
  std::array<int16_t,960> scratch_{};
  size_t buffered_frames_=0,offset_=0;
};
webrtc::scoped_refptr<webrtc::AudioDeviceModule> CreateOutputOnlyIOSADM() {
  return webrtc::make_ref_counted<OutputOnlyIOSADM>();
}
webrtc::scoped_refptr<webrtc::AudioDeviceModule> CreateHeadlessIOSADM(cv_media_pcm_callback callback,void* context) {
  return webrtc::make_ref_counted<OutputOnlyIOSADM>(callback,context);
}
}
