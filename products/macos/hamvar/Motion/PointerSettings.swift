internal import Containers
internal import Encoding
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct PointerSettings: Equatable, Sendable {
    var tracking = ResponseSettings()
    var wheel = ResponseSettings()
    var thumb = ResponseSettings()
    var padTracking = ResponseSettings()
    var padScroll = ResponseSettings()
    var trackpad = TrackpadSettings()
    var hardware = PointerHardware.Settings()
    var axes: PointerAxes?
    var conversion: ScrollSession.Conversion?
    var wheelTransform: WheelEvent.Transform?

    init() {}

    init(in profiles: ScopedSettings<Profile, Device.ID, String>, for device: Device.ID, application: String?) {
        let scopes: [ScopedSettings<Profile, Device.ID, String>.Scope?] = [
            application.map { bundle in .application(bundle) }, profiles.profile(for: device).map { profile in .profile(profile) }, .shared
        ]
        self = scopes.compactMap(\.self).reduce(PointerSettings()) { settings, scope in settings.merging(profiles.settings(in: scope)) }
    }

    func merging(_ base: Self) -> Self {
        var settings = self
        settings.tracking = tracking.merging(base.tracking)
        settings.wheel = wheel.merging(base.wheel)
        settings.thumb = thumb.merging(base.thumb)
        settings.padTracking = padTracking.merging(base.padTracking)
        settings.padScroll = padScroll.merging(base.padScroll)
        settings.trackpad = trackpad.merging(base.trackpad)
        settings.hardware = hardware.merging(base.hardware)
        settings.axes = axes ?? base.axes
        settings.conversion = conversion ?? base.conversion
        settings.wheelTransform = wheelTransform ?? base.wheelTransform
        return settings
    }

    func response(for subject: PointerFilter.Subject, isTrackpad: Bool) -> ResponseSettings {
        switch subject {
        case .tracking: isTrackpad ? padTracking : tracking
        case .scrolling: isTrackpad ? padScroll : wheel
        }
    }
}
