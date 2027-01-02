#pragma once

#include <IOBluetooth/Bluetooth.h>
#include <IOBluetooth/IOBluetoothTypes.h>
#include <IOKit/IOReturn.h>
#include <os/base.h>
#include <sys/cdefs.h>

__BEGIN_DECLS

// --- [VALUES] --------------------------------------------------------------------------

enum : IOReturn {
    io_bluetooth_device_reset_error OS_SWIFT_NAME(kIOBluetoothDeviceResetError) = kIOBluetoothDeviceResetError,
    io_bluetooth_connection_already_exists OS_SWIFT_NAME(kIOBluetoothConnectionAlreadyExists) = kIOBluetoothConnectionAlreadyExists,
    io_bluetooth_no_hci_controller OS_SWIFT_NAME(kIOBluetoothNoHCIController) = kIOBluetoothNoHCIController,
    io_bluetooth_hci_power_states_not_supported OS_SWIFT_NAME(kIOBluetoothHCIPowerStatesNotSupported) = kIOBluetoothHCIPowerStatesNotSupported
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] OS_SWIFT_NAME(BluetoothGetSecondsFromSlots(_:)) static inline double io_bluetooth_seconds_from_slots(double slots) { return BluetoothGetSecondsFromSlots(slots); }

__END_DECLS
