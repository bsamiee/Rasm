#pragma once

#include <stdint.h>

#include <CoreAudio/AudioHardwareBase.h>
#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>

#ifdef __OBJC__
#import <CoreBluetooth/CBCentralManager.h>
#import <CoreBluetooth/CBPeripheral.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_CLOSED_ENUM(uint8_t, bluetooth_pairing_removal) {
    bluetooth_pairing_removal_submitted,
    bluetooth_pairing_removal_unavailable,
    bluetooth_pairing_removal_failed
} CF_SWIFT_NAME(BluetoothPairingRemoval);

#ifdef __OBJC__

#ifdef __swift__
@class CBCentralManager;
@class IOBluetoothDevice;
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEVICES]

#define BLUETOOTH_DEVICE_GETTERS(X) \
    X(input_audio_device_id, inputAudioDeviceID, NS_SWIFT_NAME(getter:IOBluetoothDevice.inputAudioDeviceID(self:))) \
    X(output_audio_device_id, outputAudioDeviceID, NS_SWIFT_NAME(getter:IOBluetoothDevice.outputAudioDeviceID(self:))) \
    X(is_br_paired, isBRPaired, NS_SWIFT_NAME(getter:IOBluetoothDevice.isBRPaired(self:))) \
    X(is_le_paired, isLEPaired, NS_SWIFT_NAME(getter:IOBluetoothDevice.isLEPaired(self:))) \
    X(vendor_id, vendorID, NS_SWIFT_NAME(getter:IOBluetoothDevice.vendorID(self:))) \
    X(product_id, productID, NS_SWIFT_NAME(getter:IOBluetoothDevice.productID(self:))) \
    X(pnp_vendor_id, PnPVendorID, NS_SWIFT_NAME(getter:IOBluetoothDevice.pnpVendorID(self:))) \
    X(pnp_product_id, PnPProductID, NS_SWIFT_NAME(getter:IOBluetoothDevice.pnpProductID(self:))) \
    X(pnp_vendor_id_source, PnPVendorIDSource, NS_SWIFT_NAME(getter:IOBluetoothDevice.pnpVendorIDSource(self:))) \
    X(pnp_version, PnPVersion, NS_SWIFT_NAME(getter:IOBluetoothDevice.pnpVersion(self:)))

#define BLUETOOTH_DEVICE_GETTER(name, getter, ...) [[nodiscard, gnu::nothrow]] NSNumber* _Nullable bluetooth_device_##name(IOBluetoothDevice* device) __VA_ARGS__;
BLUETOOTH_DEVICE_GETTERS(BLUETOOTH_DEVICE_GETTER)
#undef BLUETOOTH_DEVICE_GETTER

[[nodiscard, gnu::nothrow]] NSString* _Nullable bluetooth_device_firmware_version(IOBluetoothDevice* device) NS_SWIFT_NAME(getter:IOBluetoothDevice.firmwareVersion(self:));

[[nodiscard, gnu::nothrow]] bluetooth_pairing_removal bluetooth_device_remove_pairing(IOBluetoothDevice* device) NS_SWIFT_NAME(IOBluetoothDevice.removePairing(self:));

[[nodiscard, gnu::nothrow]] IOBluetoothDevice* _Nullable bluetooth_device_for_audio_device_id(AudioObjectID identifier) NS_RETURNS_NOT_RETAINED NS_SWIFT_NAME(IOBluetoothDevice.forAudioDeviceID(_:));

// --- [PERIPHERALS]

[[nodiscard, gnu::nothrow]] NSString* _Nullable bluetooth_peripheral_address(CBCentralManager* central, CBPeripheral* peripheral) NS_SWIFT_NAME(CBCentralManager.address(self:for:));

#endif

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
