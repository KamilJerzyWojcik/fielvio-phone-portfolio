#include <fstream>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>
#include "api/audio/create_audio_device_module.h"
#include "api/audio_codecs/builtin_audio_decoder_factory.h"
#include "api/audio_codecs/builtin_audio_encoder_factory.h"
#include "api/create_modular_peer_connection_factory.h"
#include "api/enable_media.h"
#include "api/environment/environment_factory.h"
#include "api/make_ref_counted.h"
#include "api/peer_connection_interface.h"
#include "api/set_local_description_observer_interface.h"
#include "api/set_remote_description_observer_interface.h"
#include "api/stats/rtc_stats_collector_callback.h"
#include "api/stats/rtc_stats_report.h"
#include "rtc_base/logging.h"
#include "rtc_base/ssl_adapter.h"
#include "json/json.h"
#include "rtc_base/thread.h"
#include "application_adm.h"
#include "captionvox_media.h"
#include <deque>
#include <cstdlib>

struct Events {
  std::mutex mutex;
  std::deque<std::string> queue;
  void Emit(Json::Value value) {
    value["monotonicNs"]=Json::Int64(cv::MonoNs());
    Json::StreamWriterBuilder writer; writer["indentation"]="";
    std::lock_guard<std::mutex> lock(mutex);
    if (queue.size() >= 256) { queue.clear(); value=Json::Value(); value["type"]="error"; value["detail"]="Native event queue overflow"; }
    queue.push_back(Json::writeString(writer,value));
  }
  void Event(const std::string& type,const std::string& detail="") {
    Json::Value v;v["type"]=type;v["detail"]=detail;Emit(v);
  }
};
class SetLocal : public webrtc::SetLocalDescriptionObserverInterface {
 public:
  explicit SetLocal(std::shared_ptr<Events> events):events_(events) {}
  void OnSetLocalDescriptionComplete(webrtc::RTCError error) override {
    events_->Event(error.ok()?"local_set":"error",error.ok()?"":error.message());
  }
 private: std::shared_ptr<Events> events_;
};
class SetRemote : public webrtc::SetRemoteDescriptionObserverInterface {
 public:
  explicit SetRemote(std::shared_ptr<Events> events):events_(events) {}
  void OnSetRemoteDescriptionComplete(webrtc::RTCError error) override {
    events_->Event(error.ok()?"remote_set":"error",error.ok()?"":error.message());
  }
 private: std::shared_ptr<Events> events_;
};
class Stats : public webrtc::RTCStatsCollectorCallback {
 public:
  explicit Stats(std::shared_ptr<Events> events):events_(events) {}
  void OnStatsDelivered(const webrtc::scoped_refptr<const webrtc::RTCStatsReport>& report) override {
    Json::Value v;v["type"]="stats";v["report"]=report->ToJson();events_->Emit(v);
  }
 private: std::shared_ptr<Events> events_;
};
class Peer : public webrtc::PeerConnectionObserver, public webrtc::DataChannelObserver {
 public:
  explicit Peer(size_t capacity,double max_age,cv_media_pcm_callback callback=nullptr,void* context=nullptr) {
    signal_=webrtc::Thread::Create(); signal_->SetName("CaptionVox signaling",nullptr); signal_->Start();
    network_=webrtc::Thread::CreateWithSocketServer(); network_->SetName("CaptionVox network",nullptr); network_->Start();
    auto env=webrtc::CreateEnvironment();
    adm_=network_->BlockingCall([&] {
      auto native=webrtc::CreateAudioDeviceModule(env,webrtc::AudioDeviceModule::kPlatformDefaultAudio);
      return webrtc::make_ref_counted<cv::ApplicationADM>(native,capacity,max_age);
    });
    webrtc::PeerConnectionFactoryDependencies deps;
    deps.env=env; deps.signaling_thread=signal_.get(); deps.network_thread=network_.get();
    deps.adm=adm_;
    deps.audio_encoder_factory=webrtc::CreateBuiltinAudioEncoderFactory();
    deps.audio_decoder_factory=webrtc::CreateBuiltinAudioDecoderFactory();
    // No microphone APM: the source is already application audio.
    webrtc::EnableMedia(deps);
    factory_=webrtc::CreateModularPeerConnectionFactory(std::move(deps));
    if(!factory_) {Event("error","factory");return;}
    webrtc::PeerConnectionInterface::RTCConfiguration config;
    config.sdp_semantics=webrtc::SdpSemantics::kUnifiedPlan;
    auto result=factory_->CreatePeerConnectionOrError(config,webrtc::PeerConnectionDependencies(this));
    if(!result.ok()) {Event("error",result.error().message());return;}
    pc_=result.MoveValue();
    webrtc::AudioOptions options;
    options.echo_cancellation=false; options.auto_gain_control=false; options.noise_suppression=false;
    auto track=factory_->CreateAudioTrack("application_audio",factory_->CreateAudioSource(options).get());
    auto added=pc_->AddTrack(track,{"captionvox"});
    if(!added.ok()) {Event("error",added.error().message());return;}
    webrtc::DataChannelInit channel_init;
    auto channel=pc_->CreateDataChannelOrError("oai-events",&channel_init);
    if(!channel.ok()) {Event("error",channel.error().message());return;}
    channel_=channel.MoveValue(); channel_->RegisterObserver(this);
    pc_->SetLocalDescription(webrtc::make_ref_counted<SetLocal>(events_));
  }
  ~Peer() { Close(); }
  void Answer(const std::string& sdp) {
    if(!pc_)return;
    webrtc::SdpParseError error;
    auto description=webrtc::CreateSessionDescription(webrtc::SdpType::kAnswer,sdp,&error);
    if(!description) {Event("error","invalid SDP answer");return;}
    pc_->SetRemoteDescription(std::move(description),webrtc::make_ref_counted<SetRemote>(events_));
  }
  void Begin() { adm_->Begin();Event("input_started"); }
  void Mute() { adm_->MuteNow(); }
  void Gain(double value) { adm_->SetGain(value); }
  void Report() {
    if(pc_)pc_->GetStats(webrtc::make_ref_counted<Stats>(events_).get());
    auto value=adm_->Snapshot();value["type"]="media_counts";Emit(value);
  }
  bool Append(const float* pcm,size_t count) { return adm_->Append(pcm,count); }
  std::string Snapshot() { Json::StreamWriterBuilder w;w["indentation"]="";return Json::writeString(w,adm_->Snapshot()); }
  std::string Poll() {
    std::lock_guard<std::mutex> lock(events_->mutex);
    if(events_->queue.empty())return "";
    auto value=std::move(events_->queue.front());events_->queue.pop_front();return value;
  }

  void Close() {
    if(closed_)return;closed_=true;
    adm_->MuteNow();
    if(channel_) {channel_->UnregisterObserver();channel_=nullptr;}
    if(pc_) {Event("peer_closing");pc_->Close();pc_=nullptr;Event("peer_closed");}
    factory_=nullptr;Event("factory_closed");
    network_->BlockingCall([&]{adm_->Terminate();});Event("adm_closed");
    Event("media_closed");
  }
  void OnSignalingChange(webrtc::PeerConnectionInterface::SignalingState) override {}
  void OnDataChannel(webrtc::scoped_refptr<webrtc::DataChannelInterface>) override {}
  void OnIceCandidate(const webrtc::IceCandidate*) override { Event("local_candidate"); }
  void OnIceConnectionChange(webrtc::PeerConnectionInterface::IceConnectionState state) override { Event("ice",std::to_string(state)); }
  void OnIceCandidateError(const std::string&,int,const std::string&,int code,const std::string&) override { Event("ice_error",std::to_string(code)); }
  void OnIceGatheringChange(webrtc::PeerConnectionInterface::IceGatheringState state) override {
    if(state==webrtc::PeerConnectionInterface::kIceGatheringComplete && !offer_emitted_) {
      offer_emitted_=true;std::string sdp;pc_->local_description()->ToString(&sdp);
      Json::Value value;value["type"]="offer";value["sdp"]=sdp;Emit(value);
    }
  }
  void OnConnectionChange(webrtc::PeerConnectionInterface::PeerConnectionState state) override {
    Event("connection",std::string(webrtc::PeerConnectionInterface::AsString(state)));
  }
  void OnStateChange() override {
    auto state=channel_->state();Event("channel",state==webrtc::DataChannelInterface::kOpen?"open":std::to_string(state));
  }
  void OnMessage(const webrtc::DataBuffer& buffer) override {
    if(buffer.binary)return;
    Json::Value value;value["type"]="data";
    value["clock"]=adm_->Snapshot();
    value["event"]=std::string(reinterpret_cast<const char*>(buffer.data.data()),buffer.data.size());Emit(value);
  }
 private:
  std::shared_ptr<Events> events_=std::make_shared<Events>();
  void Event(const std::string& t,const std::string& d="") { events_->Event(t,d); }
  void Emit(Json::Value v) { events_->Emit(v); }
  std::unique_ptr<webrtc::Thread> signal_,network_;
  webrtc::scoped_refptr<cv::ApplicationADM> adm_;
  webrtc::scoped_refptr<webrtc::PeerConnectionFactoryInterface> factory_;
  webrtc::scoped_refptr<webrtc::PeerConnectionInterface> pc_;
  webrtc::scoped_refptr<webrtc::DataChannelInterface> channel_;
  bool closed_=false,offer_emitted_=false;
};

extern "C" {
int cv_media_abi_version() { return 1; }
void* cv_media_create(unsigned capacity,double max_age) {
  if(capacity<240 || capacity>24000 || max_age<=0 || max_age>5)return nullptr;
  static std::once_flag init;
  std::call_once(init,[]{webrtc::LogMessage::LogToDebug(webrtc::LS_ERROR);webrtc::InitializeSSL();});
  return new Peer(capacity,max_age);
}
void* cv_media_create_headless(unsigned capacity,double max_age,cv_media_pcm_callback callback,void* context) {
#if defined(CAPTIONVOX_IOS_MEDIA)
  if(!callback || capacity<240 || capacity>24000 || max_age<=0 || max_age>5)return nullptr;
  static std::once_flag init;
  std::call_once(init,[]{webrtc::LogMessage::LogToDebug(webrtc::LS_ERROR);webrtc::InitializeSSL();});
  return new Peer(capacity,max_age,callback,context);
#else
  return nullptr;
#endif
}
void cv_media_command(void* handle,const char* raw) {
  if(!handle || !raw)return;
  auto* peer=static_cast<Peer*>(handle);
  Json::Value v;Json::CharReaderBuilder reader;std::string error;std::istringstream stream(raw);
  if(!Json::parseFromStream(reader,stream,&v,&error))return;
  auto command=v["command"].asString();
  if(command=="answer")peer->Answer(v["sdp"].asString());
  else if(command=="start")peer->Begin();
  else if(command=="gain")peer->Gain(v["value"].asDouble());
  else if(command=="stats")peer->Report();
}
int cv_media_append(void* handle,const float* samples,unsigned count) {
  return handle && samples && static_cast<Peer*>(handle)->Append(samples,count)?1:0;
}
void cv_media_mute(void* handle) { if(handle)static_cast<Peer*>(handle)->Mute(); }
char* cv_media_poll(void* handle) { if(!handle)return nullptr;auto v=static_cast<Peer*>(handle)->Poll();return v.empty()?nullptr:strdup(v.c_str()); }
char* cv_media_snapshot(void* handle) { return handle?strdup(static_cast<Peer*>(handle)->Snapshot().c_str()):nullptr; }
void cv_media_free(char* value) { free(value); }
void cv_media_destroy(void* handle) { delete static_cast<Peer*>(handle); }
}
