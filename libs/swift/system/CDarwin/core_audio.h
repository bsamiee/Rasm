#pragma once

#include <CoreAudio/AudioHardwareBase.h>
#include <os/base.h>

// --- [VALUES] --------------------------------------------------------------------------

enum : AudioObjectPropertySelector {
    audio_device_property_listening_mode OS_SWIFT_NAME(kAudioDevicePropertyListeningMode) = 'lstm',
    audio_device_property_listening_mode_capabilities OS_SWIFT_NAME(kAudioDevicePropertyListeningModeCapabilities) = 'lsms',
    audio_device_property_in_ear_detection OS_SWIFT_NAME(kAudioDevicePropertyInEarDetection) = 'iede',
    audio_device_property_in_ear_status OS_SWIFT_NAME(kAudioDevicePropertyInEarStatus) = 'iesb',
    audio_device_property_primary_side OS_SWIFT_NAME(kAudioDevicePropertyPrimarySide) = 'pris'
};
