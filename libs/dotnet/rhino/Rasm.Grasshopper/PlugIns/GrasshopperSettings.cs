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

    extension<T>(Settings.Setting<T> setting) where T : notnull {
        public Preference<T> Preference => setting.Stated(identity, static value => Fin.Succ(value));

        private Preference<TOut> Stated<TOut>(Func<T, TOut> to, Func<TOut, Fin<T>> from) where TOut : notnull
            => Preference.Of(
                IO.lift(() => to(setting.Value)),
                value => IO.lift(() => from(value).Map(held => ignore(setting.Value = held))),
                Some(HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));
    }

    public static Preference<CanvasAppearanceMode> CanvasAppearance { get; } = Choice<CanvasAppearanceMode>(Settings.CanvasAppearance);

    public static Preference<Language> Language { get; } = Choice<Language>(Settings.PrimaryUiLang);

    private static Preference<T> Choice<T>(Settings.Setting<int> setting) where T : struct, Enum
        => setting.Stated(
            static stored => Unsafe.BitCast<int, T>(stored) is var held && Enum.IsDefined(held) ? held : Enum.GetValues<T>()[0],
            static value => Conversions.Known(value).Map(static known => Unsafe.BitCast<T, int>(known)));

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

    public static HostEvent<bool> SandBoxChanged { get; } =
        HostEvent.Of(static handler => Settings.SandBoxChanged += handler, static handler => Settings.SandBoxChanged -= handler).Choose(static _ => Some(Settings.SandBox));

    public static HostEvent<bool> DarkModeChanged { get; } = Followed(static () => Settings.DarkMode,
        static handler => Settings.DarkModeChanged += handler, static handler => Settings.DarkModeChanged -= handler, nameof(Settings.DarkModeChanged));

    public static HostEvent<bool> CanvasDarkModeChanged { get; } = Followed(static () => Settings.CanvasDarkMode,
        static handler => Settings.CanvasDarkModeChanged += handler, static handler => Settings.CanvasDarkModeChanged -= handler, nameof(Settings.CanvasDarkModeChanged));

    private static HostEvent<bool> Followed(Func<bool> read, Action<EventHandler> add, Action<EventHandler> remove, string label)
        => new(label, deliver => IO.lift(() => ignore(read())).OnMainThread
            >> HostEvent.Of(add, remove, label).Choose(_ => Some(read())).Subscribe(deliver));
}
