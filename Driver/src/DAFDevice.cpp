#include "DAFDevice.hpp"

#include "daf_protocol.h"

#include <mach/mach_time.h>

#include <cmath>

namespace daf {

DAFDevice::DAFDevice(std::shared_ptr<const aspl::Context> context,
    const aspl::DeviceParameters& params,
    DeviceRole role,
    uint32_t slot,
    std::shared_ptr<SharedState> state)
    : aspl::Device(std::move(context), params)
    , role_(role)
    , slot_(slot)
    , state_(std::move(state))
    , name_(params.Name)
{
}

std::string DAFDevice::GetName() const
{
    std::lock_guard lock(nameMutex_);
    return name_;
}

void DAFDevice::SetNameAndNotify(const std::string& name)
{
    {
        std::lock_guard lock(nameMutex_);
        if (name_ == name) {
            return;
        }
        name_ = name;
    }
    NotifyPropertyChanged(kAudioObjectPropertyName);
}

std::set<UInt32> DAFDevice::GetRunningClientIDs() const
{
    std::lock_guard lock(runningMutex_);
    return runningClients_;
}

OSStatus DAFDevice::StartIOImpl(UInt32 clientID, UInt32 startCount)
{
    const OSStatus status = aspl::Device::StartIOImpl(clientID, startCount);
    if (status == kAudioHardwareNoError) {
        std::lock_guard lock(runningMutex_);
        runningClients_.insert(clientID);
    }
    if (status == kAudioHardwareNoError && startCount == 0 && role_ == DeviceRole::Feeder &&
        state_->vring) {
        daf_vring_set_feeder_running(state_->vring, 1);
    }
    return status;
}

OSStatus DAFDevice::StopIOImpl(UInt32 clientID, UInt32 startCount)
{
    const OSStatus status = aspl::Device::StopIOImpl(clientID, startCount);
    {
        std::lock_guard lock(runningMutex_);
        runningClients_.erase(clientID);
    }
    if (startCount == 0 && role_ == DeviceRole::Feeder && state_->vring) {
        daf_vring_set_feeder_running(state_->vring, 0);
    }
    return status;
}

OSStatus DAFDevice::GetZeroTimeStampImpl(UInt32 /*clientID*/,
    Float64* outSampleTime,
    UInt64* outHostTime,
    UInt64* outSeed)
{
    daf_clock_zero_timestamp(&state_->clock, mach_absolute_time(), outSampleTime, outHostTime);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

OSStatus DAFDevice::WillDoIOOperationImpl(UInt32 /*clientID*/,
    UInt32 operationID,
    Boolean* outWillDo,
    Boolean* outWillDoInPlace)
{
    const bool willDo =
        (role_ == DeviceRole::Mic && operationID == kAudioServerPlugInIOOperationReadInput) ||
        (role_ == DeviceRole::Feeder && operationID == kAudioServerPlugInIOOperationWriteMix);
    *outWillDo = willDo;
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

OSStatus DAFDevice::DoIOOperationImpl(AudioObjectID /*streamID*/,
    UInt32 /*clientID*/,
    UInt32 operationID,
    UInt32 ioBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* ioCycleInfo,
    void* ioMainBuffer,
    void* /*ioSecondaryBuffer*/)
{
    if (!ioMainBuffer || !ioCycleInfo || !state_->vring || ioBufferFrameSize == 0) {
        return kAudioHardwareNoError;
    }
    if (role_ == DeviceRole::Feeder && operationID == kAudioServerPlugInIOOperationWriteMix) {
        const double st = ioCycleInfo->mOutputTime.mSampleTime;
        if (std::isfinite(st)) {
            daf_vring_write(state_->vring, int64_t(std::llround(st)),
                static_cast<const float*>(ioMainBuffer), ioBufferFrameSize);
        }
    } else if (role_ == DeviceRole::Mic &&
               operationID == kAudioServerPlugInIOOperationReadInput) {
        const double st = ioCycleInfo->mInputTime.mSampleTime;
        if (std::isfinite(st)) {
            daf_vring_read(state_->vring, slot_, int64_t(std::llround(st)),
                static_cast<float*>(ioMainBuffer), ioBufferFrameSize);
        } else {
            memset(ioMainBuffer, 0, size_t(ioBufferFrameSize) * DAF_MIC_CHANNELS * sizeof(float));
        }
    }
    return kAudioHardwareNoError;
}

namespace {

aspl::DeviceParameters CommonParameters()
{
    aspl::DeviceParameters params;
    params.Manufacturer = DAF_MANUFACTURER;
    params.SampleRate = DAF_SAMPLE_RATE;
    params.Latency = 0;
    params.SafetyOffset = 0;
    params.ZeroTimeStampPeriod = DAF_ZERO_TIMESTAMP_PERIOD;
    params.ClockIsStable = true;
    params.ClockDomain = DAF_CLOCK_DOMAIN;
    params.EnableMixing = true;
    params.EnableRealtimeTracing = false;
    return params;
}

aspl::StreamParameters StreamParams(aspl::Direction direction, UInt32 channels)
{
    aspl::StreamParameters params;
    params.Direction = direction;
    params.StartingChannel = 1;
    params.Format = {
        .mSampleRate = DAF_SAMPLE_RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags =
            UInt32(kAudioFormatFlagIsFloat) | UInt32(kAudioFormatFlagsNativeEndian) |
            UInt32(kAudioFormatFlagIsPacked),
        .mBytesPerPacket = UInt32(sizeof(Float32)) * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = UInt32(sizeof(Float32)) * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
    params.Latency = 0;
    return params;
}

} // namespace

std::shared_ptr<DAFDevice> CreateFeederDevice(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<SharedState> state)
{
    auto params = CommonParameters();
    params.Name = DAF_FEEDER_NAME;
    params.DeviceUID = DAF_FEEDER_UID;
    params.ModelUID = DAF_FEEDER_MODEL_UID;
    params.ChannelCount = DAF_FEEDER_CHANNELS;
    params.CanBeDefault = false;
    params.CanBeDefaultForSystemSounds = false;

    auto device = std::make_shared<DAFDevice>(
        context, params, DeviceRole::Feeder, 0, std::move(state));
    device->AddStreamAsync(StreamParams(aspl::Direction::Output, DAF_FEEDER_CHANNELS));
    device->SetIsHidden(true);
    return device;
}

std::shared_ptr<DAFDevice> CreateMicDevice(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<SharedState> state,
    uint32_t slot,
    const std::string& name)
{
    auto params = CommonParameters();
    params.Name = name;
    params.DeviceUID = std::string(DAF_MIC_UID_PREFIX) + std::to_string(slot);
    params.ModelUID = DAF_MIC_MODEL_UID;
    params.ChannelCount = DAF_MIC_CHANNELS;
    params.CanBeDefault = true;
    params.CanBeDefaultForSystemSounds = false;

    auto device = std::make_shared<DAFDevice>(
        context, params, DeviceRole::Mic, slot, std::move(state));
    device->AddStreamAsync(StreamParams(aspl::Direction::Input, DAF_MIC_CHANNELS));
    return device;
}

} // namespace daf
