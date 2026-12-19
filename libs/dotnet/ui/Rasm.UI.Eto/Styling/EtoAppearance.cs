using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Eto.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoAppearance {

    // --- [STATE]

    private sealed record MeasuredMetrics(
        string Family,
        float Size,
        bool Bold,
        bool Italic,
        string Culture,
        long Version,
        TextFace Face,
        TextFace Code,
        float ControlHeight,
        NodaTime.Duration Repeat);

    private sealed record CachedAppearance(string Culture, long Version, Palette Palette, HashSet<DisplayChoice> Choices, MeasuredMetrics Metrics, HostAppearance Value);

    private static readonly Atom<long> s_version = Atom(0L);
    private static readonly Atom<Option<MeasuredMetrics>> s_metrics = Atom(Option<MeasuredMetrics>.None);
    private static readonly ConditionalWeakTable<Control, Atom<Option<CachedAppearance>>> s_controls = [];

    // --- [READING]

    [SupportedOSPlatformGuard("windows")]
    internal static bool Wpf(Widget widget) => widget.Platform.IsWpf;

    internal static Unit Invalidate() {
        CultureInfo.CurrentCulture.ClearCachedData();
        CultureInfo.CurrentUICulture.ClearCachedData();
        _ = s_version.Swap(static version => version + 1L);
        _ = s_metrics.Swap(static _ => None);
        return unit;
    }

    public static IO<HostAppearance> Read(Control control, Shaping shaping)
        => IO.lift(() => PaneHost.OnUi(() => {
            CultureInfo culture = CultureInfo.CurrentUICulture;
            long version = s_version.Value;
            Palette palette = new(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight));
            HashSet<DisplayChoice> choices = Wpf(control) ? Chosen() : OperatingSystem.IsMacOS() ? AppKitAppearance.Choices : [];
            MeasuredMetrics metrics = Metrics(culture.Name, version);
            Atom<Option<CachedAppearance>> slot = s_controls.GetValue(control, static _ => Atom(Option<CachedAppearance>.None));
            return slot.Value
                .Filter(cached => string.Equals(cached.Culture, culture.Name, StringComparison.Ordinal)
                    && cached.Version == version
                    && cached.Palette == palette
                    && cached.Choices == choices
                    && cached.Metrics == metrics)
                .Map(cached => cached.Value with { Shaping = shaping })
                .IfNone(() => {
                    HostAppearance built = new(
                        palette,
                        metrics.Face,
                        metrics.Size,
                        metrics.ControlHeight,
                        Rounding.Standard.Share,
                        metrics.Repeat,
                        new QuantityFormat(culture),
                        shaping) {
                        CodeFace = metrics.Code,
                        Choices = choices,
                    };
                    _ = slot.Swap(_ => Some(new CachedAppearance(culture.Name, version, palette, choices, metrics, built)));
                    return built;
                });
        }));

    private static MeasuredMetrics Metrics(string culture, long version) {
        Font font = SystemFonts.Default();
        return s_metrics.Value
            .Filter(cached => string.Equals(cached.Family, font.FamilyName, StringComparison.Ordinal)
                && cached.Size == font.Size
                && cached.Bold == font.Bold
                && cached.Italic == font.Italic
                && string.Equals(cached.Culture, culture, StringComparison.Ordinal)
                && cached.Version == version)
            .IfNone(() => {
                using TextBox probe = new();
                MeasuredMetrics measured = new(
                    font.FamilyName,
                    font.Size,
                    font.Bold,
                    font.Italic,
                    culture,
                    version,
                    Face(font),
                    CodeFace(font.Size),
                    probe.GetPreferredSize().Height,
                    OperatingSystem.IsWindows() ? Repeated() : OperatingSystem.IsMacOS() ? AppKitAppearance.Repeat : NodaTime.Duration.FromSeconds(1d / 30d));
                _ = s_metrics.Swap(_ => Some(measured));
                return measured;
            });
    }

    public static TextFace Face(Font font)
        => new() {
            Family = font.FamilyName,
            Weight = font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal,
            Italic = font.Italic,
        };

    private static TextFace CodeFace(float size)
        => OperatingSystem.IsMacOS() ? AppKitAppearance.CodeFace(size) : FixedPitch(size);

    private static TextFace FixedPitch(float size) {
        using Font font = new(FontFamilies.MonospaceFamilyName, size);
        return Face(font);
    }

    [SupportedOSPlatform("windows")]
    private static NodaTime.Duration Repeated() => NodaTime.Duration.FromMilliseconds(new System.Windows.Controls.Primitives.RepeatButton().Interval);

    public static Unicolour Tone(Color color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    [SupportedOSPlatform("windows")]
    private static HashSet<DisplayChoice> Chosen() {
        bool contrast = System.Windows.SystemParameters.HighContrast;
        bool opaque = Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0;
        return toHashSet(Seq(
                (Holds: contrast, Choice: DisplayChoice.MoreContrast),
                (Holds: contrast, Choice: DisplayChoice.WithoutColor),
                (Holds: opaque, Choice: DisplayChoice.LessTransparency),
                (Holds: !System.Windows.SystemParameters.ClientAreaAnimation, Choice: DisplayChoice.LessMotion))
            .Filter(static row => row.Holds)
            .Map(static row => row.Choice));
    }

    // --- [WATCHING]

    public static IO<IDisposable> Watch(Control control, IO<Unit> changed) => Watch(control, changed, None);

    internal static IO<IDisposable> Watch(Control control, IO<Unit> changed, Option<Action<Error>> faulted)
        => Observed(use(
            () => {
                EventHandler<EventArgs> themed = (_, _) => {
                    _ = Invalidate();
                    _ = PaneHost.Observed(changed.RunSafe(), nameof(EtoAppearance), faulted);
                };
                control.ThemeChanged += themed;
                return themed;
            },
            held => control.ThemeChanged -= held).Bind(_ => Wpf(control) ? Preferred(control, changed, faulted)
            : OperatingSystem.IsMacOS() ? use(AppKitAppearance.Watch(changed, faulted)).Map(unit) : unitIO));

    internal static IO<IDisposable> Observed<T>(IO<T> observers)
        => IO.lift(env => {
            EnvIO scope = EnvIO.New(token: env.Token);
            return observers.RunSafe(scope).Map<IDisposable>(_ => scope)
                .MapFail(error => fun(scope.Dispose)().Return(error));
        });

    [SupportedOSPlatform("windows")]
    private static IO<Unit> Preferred(Control control, IO<Unit> changed, Option<Action<Error>> faulted) {
        void Posted() => Application.Instance.AsyncInvoke(() => {
            if (control.IsDisposed) return;
            _ = Invalidate();
            _ = PaneHost.Observed(changed.RunSafe(), nameof(EtoAppearance), faulted);
        });

        return use(
            () => {
                UserPreferenceChangedEventHandler preferred = (_, _) => Posted();
                SystemEvents.UserPreferenceChanged += preferred;
                return preferred;
            },
            static held => SystemEvents.UserPreferenceChanged -= held)
        .Bind(_ => use(
            () => {
                EventHandler displayed = (_, _) => Posted();
                SystemEvents.DisplaySettingsChanged += displayed;
                return displayed;
            },
            static held => SystemEvents.DisplaySettingsChanged -= held))
        .Map(static _ => unit);
    }
}
