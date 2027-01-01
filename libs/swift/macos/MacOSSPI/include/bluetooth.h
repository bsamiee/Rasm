#pragma once

#ifdef __OBJC__

#include <stdbool.h>
#include <stdint.h>

#include <CoreAudio/AudioHardwareBase.h>
#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObjCRuntime.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
@class IOBluetoothDevice;
#endif

typedef enum [[clang::enum_extensibility(closed)]] NS_SWIFT_NAME(BluetoothPairingRemoval) bluetooth_pairing_removal : uint8_t {
    bluetooth_pairing_removal_submitted NS_SWIFT_NAME(submitted),
        bluetooth_pairing_removal_unavailable NS_SWIFT_NAME(unavailable), bluetooth_pairing_removal_failed NS_SWIFT_NAME(failed) } bluetooth_pairing_removal;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] bluetooth_pairing_removal bluetooth_device_remove_pairing(IOBluetoothDevice* device) NS_SWIFT_NAME(IOBluetoothDevice.removePairing(self:));

#define SPI_BLUETOOTH_DEVICE_GETTERS \
    BLUETOOTH_GETTER(input_audio_device_id, AudioObjectID, input, getInput, AudioDeviceID) \
    BLUETOOTH_GETTER(output_audio_device_id, AudioObjectID, output, getOutput, AudioDeviceID) \
    BLUETOOTH_GETTER(br_paired, bool, is, get, BRPaired) \
    BLUETOOTH_GETTER(le_paired, bool, is, get, LEPaired) \
    BLUETOOTH_GETTER(vendor_id, uint16_t, vendor, getVendor, ID) \
    BLUETOOTH_GETTER(product_id, uint16_t, product, getProduct, ID) \
    BLUETOOTH_GETTER(pnp_vendor_id, uint16_t, PnP, getPnP, VendorID) \
    BLUETOOTH_GETTER(pnp_product_id, uint16_t, PnP, getPnP, ProductID) \
    BLUETOOTH_GETTER(pnp_vendor_id_source, uint16_t, PnP, getPnP, VendorIDSource) \
    BLUETOOTH_GETTER(pnp_version, uint16_t, PnP, getPnP, Version)

#define BLUETOOTH_GETTER(name, type, native, swift, suffix) \
    [[nodiscard, gnu::nothrow]] bool bluetooth_device_get_##name(IOBluetoothDevice* device, CF_NOESCAPE type* result) NS_SWIFT_NAME(IOBluetoothDevice.swift##suffix(self:_:));

SPI_BLUETOOTH_DEVICE_GETTERS
#undef BLUETOOTH_GETTER

[[nodiscard, gnu::nothrow]] IOBluetoothDevice* _Nullable bluetooth_device_for_audio_device_id(AudioObjectID identifier) NS_RETURNS_NOT_RETAINED NS_SWIFT_NAME(bluetoothDevice(forAudioDeviceID:));

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END

#endif
