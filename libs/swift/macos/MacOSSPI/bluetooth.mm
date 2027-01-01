#include "bluetooth.h"

#include <CoreAudio/AudioHardwareBase.h>
#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>
#import <objc/objc.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

@interface IOBluetoothDevice (MacOSSPI)
- (void)remove;

#define BLUETOOTH_GETTER(name, type, native, swift, suffix) -(type)native##suffix;
SPI_BLUETOOTH_DEVICE_GETTERS
#undef BLUETOOTH_GETTER

@end

__attribute__((objc_runtime_visible))
@interface IOBluetoothAudioManager : NSObject
+ (nullable IOBluetoothDevice*)bluetoothDevice:(AudioObjectID)identifier;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" bluetooth_pairing_removal bluetooth_device_remove_pairing(IOBluetoothDevice* const device) noexcept {
    return spi::contain(bluetooth_pairing_removal_failed, [device] {
        IOBluetoothDevice* const target = spi::matches<void>(spi::signature(device, @selector(remove))) ? device : nil;
        [target remove];
        return target != nil ? bluetooth_pairing_removal_submitted : bluetooth_pairing_removal_unavailable;
    });
}

#define BLUETOOTH_GETTER(name, type, native, swift, suffix) \
    extern "C" bool bluetooth_device_get_##name(IOBluetoothDevice* const device, CF_NOESCAPE type* const result) noexcept { \
        return spi::read_value(*result, device, @selector(native##suffix), [device] { return [device native##suffix]; }); \
    }

SPI_BLUETOOTH_DEVICE_GETTERS
#undef BLUETOOTH_GETTER
#undef SPI_BLUETOOTH_DEVICE_GETTERS

extern "C" IOBluetoothDevice* _Nullable bluetooth_device_for_audio_device_id(const AudioObjectID identifier) noexcept {
    return spi::contain(
        nil, [identifier]->IOBluetoothDevice* _Nullable {
            const bool available = identifier != kAudioObjectUnknown && spi::matches<IOBluetoothDevice*, AudioObjectID>(spi::signature(IOBluetoothAudioManager.class, @selector(bluetoothDevice:)));
            IOBluetoothDevice* const device = available ? [IOBluetoothAudioManager bluetoothDevice:identifier] : nil;
            return [device isKindOfClass:IOBluetoothDevice.class] ? device : nil;
        });
}

#pragma clang assume_nonnull end
