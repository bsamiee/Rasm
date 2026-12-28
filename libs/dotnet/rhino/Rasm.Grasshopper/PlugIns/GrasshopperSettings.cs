using System.Globalization;
using System.Runtime.CompilerServices;
using Grasshopper2;
using Grasshopper2.Localisation;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasAppearanceMode {
    FollowRhino = 0,
    Light = 1,
    Dark = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperSettings {

    // --- [CHOICES]

    public static Preference<CanvasAppearanceMode> CanvasAppearance { get; } = Choice<CanvasAppearanceMode>(Settings.CanvasAppearance);

    public static Preference<Language> Language { get; } = Choice<Language>(Settings.PrimaryUiLang);

    private static Preference<T> Choice<T>(Settings.Setting<int> setting) where T : struct, Enum
        => Preference.Of(
            IO.lift(() => Unsafe.BitCast<int, T>(setting.Value) is var held && Enum.IsDefined(held) ? held : Enum.GetValues<T>()[0]),
            value => IO.lift(() => Conversions.Known(value).Map(known => ignore(setting.Value = Unsafe.BitCast<T, int>(known)))),
            Some(HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));

    // --- [LANGUAGE]

    extension(Language language) {
        public CultureInfo Culture => CultureInfo.GetCultureInfo(Translation.LanguageCode(language));
    }

    public static Option<Language> LanguageOf(CultureInfo culture)
        => toSeq(Translation.SupportedLanguages).Find(language =>
            string.Equals(Translation.LanguageCode(language), culture.TwoLetterISOLanguageName, StringComparison.OrdinalIgnoreCase));

    public static IO<Unit> FollowRhinoLanguage
        => IO.lift(static () => LanguageOf(LocalText.Culture).IfNone(Grasshopper2.Localisation.Language.English))
            .Bind(static wanted => Language.Read.Bind(held => unless(held == wanted, Language.Write(wanted)).As())).OnMainThread;

    // --- [EVENTS]

    public static HostEvent<bool> SandBoxChanged { get; } = HostEvent.Of<EventHandler, bool>(
        static handler => Settings.SandBoxChanged += handler, static handler => Settings.SandBoxChanged -= handler,
        static deliver => (_, _) => deliver(Settings.SandBox), nameof(Settings.SandBoxChanged));

    public static HostEvent<bool> DarkModeChanged { get; } = Followed(static () => Settings.DarkMode,
        static handler => Settings.DarkModeChanged += handler, static handler => Settings.DarkModeChanged -= handler, nameof(Settings.DarkModeChanged));

    public static HostEvent<bool> CanvasDarkModeChanged { get; } = Followed(static () => Settings.CanvasDarkMode,
        static handler => Settings.CanvasDarkModeChanged += handler, static handler => Settings.CanvasDarkModeChanged -= handler, nameof(Settings.CanvasDarkModeChanged));

    private static HostEvent<bool> Followed(Func<bool> read, Action<EventHandler> add, Action<EventHandler> remove, string label)
        => new(label, deliver => IO.lift(() => ignore(read())).OnMainThread
            >> HostEvent.Of<EventHandler, bool>(add, remove, react => (_, _) => react(read()), label).Subscribe(deliver));
}
