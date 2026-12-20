// Shared contract for driver (C++), engine (C), and app (Swift).
// Keep pre-1.0 "discordaudiofix" IDs so existing apps keep their saved mic selection.
#ifndef DAF_PROTOCOL_H
#define DAF_PROTOCOL_H

#define DAF_DRIVER_BUNDLE_ID "local.discordaudiofix.driver"
#define DAF_FEEDER_UID "local.discordaudiofix.feeder"
#define DAF_MIC_UID_PREFIX "local.discordaudiofix.mic."
#define DAF_MIC_MODEL_UID "local.discordaudiofix.mic"
#define DAF_FEEDER_MODEL_UID "local.discordaudiofix.feeder"
#define DAF_MANUFACTURER "EasyVirtualAudio"
#define DAF_FEEDER_NAME "EasyVirtualAudio Feeder (internal)"
#define DAF_DEFAULT_MIC_NAME_PREFIX "Virtual Mic "
#define DAF_STORAGE_CONFIG_KEY "config"
#define DAF_INFO_BUILD_ID_KEY "DAFBuildID"

#define DAF_KEY_SCHEMA "v"
#define DAF_KEY_MICS "mics"
#define DAF_KEY_SLOT "slot"
#define DAF_KEY_NAME "name"
#define DAF_KEY_PROTOCOL "protocol"
#define DAF_KEY_VERSION "version"
#define DAF_KEY_BUILD "build"
#define DAF_KEY_TRANSPORT "transport"
#define DAF_KEY_SHM_NAME "shmName"
#define DAF_KEY_SHM_GENERATION "shmGeneration"
#define DAF_TRANSPORT_SHM "shm"
#define DAF_TRANSPORT_FEEDER "feeder"
#define DAF_KEY_FEEDER_RUNNING "feederRunning"
#define DAF_KEY_FRAMES_WRITTEN "framesWritten"
#define DAF_KEY_RUNNING "running"
#define DAF_KEY_CLIENTS "clients"
#define DAF_KEY_PID "pid"
#define DAF_KEY_BUNDLE_ID "bundleID"
#define DAF_KEY_READ_FRAMES "readFrames"
#define DAF_KEY_GAP_FRAMES "gapFrames"
#define DAF_KEY_GAP_FRAMES_WHILE_FEEDING "gapFramesWhileFeeding"

enum {
    DAF_PROTOCOL_VERSION = 2, DAF_CONFIG_SCHEMA = 1, DAF_MAX_SLOTS = 8,
    DAF_MIC_CHANNELS = 2, DAF_FEEDER_CHANNELS = 16, DAF_SAMPLE_RATE = 48000,
    DAF_VRING_FRAMES = 16384, DAF_ZERO_TIMESTAMP_PERIOD = 16384, DAF_MAX_NAME_BYTES = 63,
};
enum {
    DAF_PROP_CONFIG = 0x64616643, DAF_PROP_VERSION = 0x64616656,
    DAF_PROP_STATUS = 0x64616653, DAF_CLOCK_DOMAIN = 0x6461666B,
};
#endif
