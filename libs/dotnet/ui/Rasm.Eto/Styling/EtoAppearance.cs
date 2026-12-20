using System.Globalization;
using System.Runtime.Versioning;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Eto.Styling;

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

    private static readonly Atom<long> s_version = Atom(0L);
    private static readonly Atom<Option<MeasuredMetrics>> s_metrics = Atom(Option<MeasuredMetrics>.None);

    // --- [READING]

    [SupportedOSPlatformGuard("windows")]
    internal static bool Wpf(Widget widget) => OperatingSystem.IsWindows() && widget.Platform.IsWpf;

    internal static Unit Invalidate() {
        CultureInfo.CurrentCulture.ClearCachedData();
        CultureInfo.CurrentUICulture.ClearCachedData();
        SystemFonts.ClearCache();
        _ = s_version.Swap(static version => version + 1L);
        _ = s_metrics.Swap(static _ => None);
        return unit;
    }

    public static IO<HostAppearance> Read(Control control, Shaping shaping)
        => IO.lift(() => PaneHost.OnUi(() => OperatingSystem.IsMacOS() && control.ControlObject is AppKit.NSView view
            ? AppKitAppearance.Read(view, shaping).RunSafe()
            : ReadEto(control, shaping)));

    private static Fin<HostAppearance> ReadEto(Control control, Shaping shaping) {
        CultureInfo culture = CultureInfo.CurrentUICulture;
        MeasuredMetrics metrics = Metrics(culture.Name, s_version.Value);
        Skia.Styling.Palette palette = new(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight));
        return new HostAppearance(palette, metrics.Face, metrics.Size, metrics.ControlHeight, Rounding.Standard.Share, metrics.Repeat, new QuantityFormat(culture), shaping) {
            CodeFace = metrics.Code,
            Choices = Wpf(control) ? Choices : OperatingSystem.IsMacOS() ? AppKitAppearance.Choices : [],
            Modifiers = Application.Instance.CommonModifier is Keys.Application ? ModifierConvention.Apple : ModifierConvention.Standard,
        };
    }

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
    internal static HashSet<DisplayChoice> Choices {
        get {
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
