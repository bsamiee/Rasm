internal import libkern.OSThermalNotification

// --- [TYPES] ---------------------------------------------------------------------------

public enum ThermalPressure: UInt64, CaseIterable, DarwinNotification.State {
    case nominal
    case moderate
    case heavy
    case trapping
    case sleeping

    public static let notification = DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName))
}
