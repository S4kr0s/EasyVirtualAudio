// Contract shared by the driver (C++), the realtime engine (C) and the app (Swift).
// The driver's bundle ID and the device UIDs keep their pre-1.0 "discordaudiofix" spelling on
// purpose and must never change: apps store the selected input by device UID (Discord would lose
// the user's mic), coreaudiod keys the driver's persisted config on the bundle ID, and the app
// finds the plug-in by it. None of them is shown to users. Everything visible is EasyVirtualAudio.
#ifndef DAF_PROTOCOL_H
#define DAF_PROTOCOL_H

#define DAF_DRIVER_BUNDLE_ID "local.discordaudiofix.driver"
#define DAF_FEEDER_UID "local.discordaudiofix.feeder"
#define DAF_MIC_UID_PREFIX "local.discordaudiofix.mic."
#define DAF_MIC_MODEL_UID "local.discordaudiofix.mic"
#define DAF_FEEDER_MODEL_UID "local.discordaudiofix.feeder"
#define DAF_MANUFACTURER "EasyVirtualAudio"
#define DAF_FEEDER_NAME "EasyVirtualAudio Feeder (internal)"
// The driver has no user locale: this English name is only used for the first mic of a fresh
// driver, and the app renames that mic to its localized default once (FirstMicLocalizer).
#define DAF_DEFAULT_MIC_NAME_PREFIX "Virtual Mic "

// Plist keys of the custom properties.
#define DAF_KEY_SCHEMA "v"
#define DAF_KEY_MICS "mics"
#define DAF_KEY_SLOT "slot"
#define DAF_KEY_NAME "name"
#define DAF_KEY_PROTOCOL "protocol"
#define DAF_KEY_VERSION "version"
#define DAF_KEY_BUILD "build"
#define DAF_KEY_TRANSPORT "transport" // "shm" or "feeder"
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

// Storage key used by the driver for the persisted config.
#define DAF_STORAGE_CONFIG_KEY "config"

// Info.plist key carrying a per-build identifier (driver and app).
#define DAF_INFO_BUILD_ID_KEY "DAFBuildID"

enum {
    DAF_PROTOCOL_VERSION = 2, // 2: shared-memory transport
    DAF_CONFIG_SCHEMA = 1,
    DAF_MAX_SLOTS = 8,
    DAF_MIC_CHANNELS = 2,
    DAF_FEEDER_CHANNELS = 16, // DAF_MAX_SLOTS * DAF_MIC_CHANNELS
    DAF_SAMPLE_RATE = 48000,
    DAF_VRING_FRAMES = 32768, // power of two, ~683 ms at 48 kHz
    DAF_ZERO_TIMESTAMP_PERIOD = 16384,
    DAF_MAX_NAME_BYTES = 63,
};

// Four-char codes as hex: Swift cannot import multi-character literals.
enum {
    DAF_PROP_CONFIG = 0x64616643,  // 'dafC' plist, read/write
    DAF_PROP_VERSION = 0x64616656, // 'dafV' plist, read-only
    DAF_PROP_STATUS = 0x64616653,  // 'dafS' plist, read-only
    DAF_CLOCK_DOMAIN = 0x6461666B, // 'dafk'
};

#endif
