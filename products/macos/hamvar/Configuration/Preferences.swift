internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated protocol PreferenceRecord: Equatable, Sendable {}

@DefaultedCodable struct Preferences: PreferenceRecord {
    @JSONDocument var app = AppSettings()
    @JSONDocument var profiles = Profiles()
    @JSONDocument var devices = DeviceSettings()
    @JSONDocument var indicators = IndicatorSettings()
    @JSONDocument var keyboard = KeyboardSettings()
    @JSONDocument var bindings = BindingSettings()
    @JSONDocument var macros = MacroSettings()
    @JSONDocument var windows = WindowSettings()
    @JSONDocument var audio = AudioSettings()
    @JSONDocument var input = InputSettings()
}
