#include "bluetooth.h"

#include <cstdint>

#include <CoreAudio/AudioHardwareBase.h>
#import <CoreBluetooth/CBCentralManager.h>
#import <CoreBluetooth/CBPeripheral.h>
#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>
#include <objc/objc.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_non_runtime_protocol))
@protocol SPIBluetoothDevice<NSObject>
@optional
- (AudioObjectID)inputAudioDeviceID;
- (AudioObjectID)outputAudioDeviceID;
- (BOOL)isBRPaired;
- (BOOL)isLEPaired;
- (std::uint16_t)vendorID;
- (std::uint16_t)productID;
- (std::uint16_t)PnPVendorID;
- (std::uint16_t)PnPProductID;
- (std::uint16_t)PnPVendorIDSource;
- (std::uint16_t)PnPVersion;
- (nullable NSString*)accessoryFWVersion;
- (void)remove;
@end

__attribute__((objc_non_runtime_protocol))
@protocol SPICentralManager<NSObject>
@optional
- (nullable NSString*)retrieveAddressForPeripheral:(CBPeripheral*)peripheral;
@end

__attribute__((objc_non_runtime_protocol))
@protocol SPIBluetoothAudioManager<NSObject>
@optional
- (nullable IOBluetoothDevice*)bluetoothDevice:(AudioObjectID)identifier;
@end

__attribute__((objc_runtime_visible))
@interface IOBluetoothAudioManager : NSObject
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEVICES]

#define BLUETOOTH_DEVICE_GETTER(name, getter, ...) \
    extern "C" NSNumber* _Nullable bluetooth_device_##name(IOBluetoothDevice* const device) noexcept { \
        return spi::boxed(device, @selector(getter), [](const id<SPIBluetoothDevice> owner) { return [owner getter]; }); \
    }
BLUETOOTH_DEVICE_GETTERS(BLUETOOTH_DEVICE_GETTER)
#undef BLUETOOTH_DEVICE_GETTER
#undef BLUETOOTH_DEVICE_GETTERS

extern "C" NSString* _Nullable bluetooth_device_firmware_version(IOBluetoothDevice* const device) noexcept {
    return spi::contain(nil, [device] {
        return spi::reply(device, @selector(accessoryFWVersion), [](const id<SPIBluetoothDevice> owner) { return [owner accessoryFWVersion]; }).transform(spi::checked<NSString>).value_or(nil);
    });
}

extern "C" bluetooth_pairing_removal bluetooth_device_remove_pairing(IOBluetoothDevice* const device) noexcept {
    return spi::contain(bluetooth_pairing_removal_failed, [device] {
        const id<SPIBluetoothDevice> target = spi::answering<void>(device, @selector(remove));
        [target remove];
        return target != nil ? bluetooth_pairing_removal_submitted : bluetooth_pairing_removal_unavailable;
    });
}

extern "C" IOBluetoothDevice* _Nullable bluetooth_device_for_audio_device_id(const AudioObjectID identifier) noexcept {
    const auto find = [identifier](const id<SPIBluetoothAudioManager> manager) { return [manager bluetoothDevice:identifier]; };
    return spi::contain(nil, [&] {
        const Class manager = identifier != kAudioObjectUnknown ? IOBluetoothAudioManager.class : Nil;
        return spi::reply<AudioObjectID>(manager, @selector(bluetoothDevice:), find).transform(spi::checked<IOBluetoothDevice>).value_or(nil);
    });
}

// --- [PERIPHERALS]

extern "C" NSString* _Nullable bluetooth_peripheral_address(CBCentralManager* const central, CBPeripheral* const peripheral) noexcept {
    const auto find = [peripheral](const id<SPICentralManager> owner) { return [owner retrieveAddressForPeripheral:peripheral]; };
    return spi::contain(nil, [&] { return spi::reply<CBPeripheral*>(central, @selector(retrieveAddressForPeripheral:), find).transform(spi::checked<NSString>).value_or(nil); });
}

#pragma clang assume_nonnull end
