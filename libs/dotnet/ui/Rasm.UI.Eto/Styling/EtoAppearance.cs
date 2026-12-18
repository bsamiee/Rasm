using System.Globalization;
using System.Runtime.Versioning;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Eto.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoAppearance {

    // --- [READING]

    [SupportedOSPlatformGuard("windows")]
    internal static bool Wpf(Widget widget) => widget.Platform.IsWpf;

    public static IO<HostAppearance> Read(Control control, Shaping shaping)
        => IO.lift(() => {
            Font font = SystemFonts.Default();
            using TextBox probe = new();
            return new HostAppearance(
                new UI.Styling.Palette(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight)),
                Face(font),
                font.Size,
                probe.GetPreferredSize().Height,
                UI.Styling.Rounding.Standard.Share,
                OperatingSystem.IsWindows() ? Repeated() : OperatingSystem.IsMacOS() ? AppKitAppearance.Repeat : NodaTime.Duration.FromSeconds(1d / 30d),
                new QuantityFormat(CultureInfo.CurrentUICulture),
                shaping) {
                CodeFace = CodeFace(font.Size),
                Choices = Wpf(control) ? Chosen() : OperatingSystem.IsMacOS() ? AppKitAppearance.Choices : [],
            };
        });

    /// <summary>Projects an Eto font's resolved family and style into the text renderer.</summary>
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

    public static IO<IDisposable> Watch(Control control, IO<Unit> changed)
        => Observed(use(
            () => {
                EventHandler<EventArgs> themed = (_, _) => ignore(changed.RunSafe());
                control.ThemeChanged += themed;
                return themed;
            },
            held => control.ThemeChanged -= held).Bind(_ => Wpf(control) ? Preferred(control, changed)
            : OperatingSystem.IsMacOS() ? use(AppKitAppearance.Watch(changed)).Map(unit) : unitIO));

    internal static IO<IDisposable> Observed<T>(IO<T> observers)
        => IO.lift(env => {
            EnvIO scope = EnvIO.New(token: env.Token);
            return observers.RunSafe(scope).Map<IDisposable>(_ => scope)
                .MapFail(error => fun(scope.Dispose)().Return(error));
        });

    [SupportedOSPlatform("windows")]
    private static IO<Unit> Preferred(Control control, IO<Unit> changed) {
        void Posted() => Application.Instance.AsyncInvoke(() => ignore(when(!control.IsDisposed, changed).As().RunSafe()));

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
