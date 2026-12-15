using System.Globalization;
using System.Runtime.Versioning;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Typography;
using Wacton.Unicolour;

namespace Rasm.UI.Eto.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EtoAppearance {

    // --- [STATE]

    private static readonly NodaTime.Duration s_unstatedRepeat = NodaTime.Duration.FromSeconds(1d / 30d);

    // --- [READING]

    [SupportedOSPlatformGuard("windows")]
    internal static bool Wpf(Widget widget) => widget.Platform.IsWpf;

    internal static IO<HostAppearance> Read(Control control, Shaping shaping)
        => IO.lift(() => {
            Font font = SystemFonts.Default();
            using TextBox probe = new();
            float height = probe.GetPreferredSize().Height;
            return new HostAppearance(
                new UI.Styling.Palette(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight)),
                new TextFace { Family = font.FamilyName },
                font.Size,
                height,
                UI.Styling.Rounding.Standard.Share,
                OperatingSystem.IsWindows() ? Repeated() : OperatingSystem.IsMacOS() ? AppKitAppearance.Repeat : s_unstatedRepeat,
                new QuantityFormat(CultureInfo.CurrentUICulture),
                shaping) {
                CodeFace = new TextFace { Family = FontFamilies.MonospaceFamilyName },
                Choices = Wpf(control) ? Chosen() : [],
            };
        });

    [SupportedOSPlatform("windows")]
    private static NodaTime.Duration Repeated() => NodaTime.Duration.FromSeconds(1d / (2.5d + System.Windows.SystemParameters.KeyboardSpeed * 27.5d / 31d));

    private static Unicolour Tone(Color color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    [SupportedOSPlatform("windows")]
    private static HashSet<DisplayChoice> Chosen()
        => toHashSet(Seq(
                (Holds: System.Windows.SystemParameters.HighContrast, Choice: DisplayChoice.MoreContrast),
                (Holds: System.Windows.SystemParameters.HighContrast, Choice: DisplayChoice.WithoutColor),
                (Holds: Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0, Choice: DisplayChoice.LessTransparency),
                (Holds: !System.Windows.SystemParameters.ClientAreaAnimation, Choice: DisplayChoice.LessMotion))
            .Filter(static row => row.Holds)
            .Map(static row => row.Choice));

    // --- [WATCHING]

    internal static IO<IDisposable> Watch(Control control, IO<Unit> changed)
        => (from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            from watched in IO.lift(() => Themed(control, changed).Bind(_ => Wpf(control) ? Preferred(changed) : IO.pure(unit)).Run(scope))
            select scope).Map(static IDisposable (scope) => scope);

    private static IO<Unit> Themed(Control control, IO<Unit> changed)
        => use(
            () => {
                EventHandler<EventArgs> themed = (_, _) => ignore(changed.RunSafe());
                control.ThemeChanged += themed;
                return themed;
            },
            held => control.ThemeChanged -= held).Map(static _ => unit);

    [SupportedOSPlatform("windows")]
    private static IO<Unit> Preferred(IO<Unit> changed)
        => use(
            () => {
                UserPreferenceChangedEventHandler preferred = (_, _) => ignore(changed.RunSafe());
                SystemEvents.UserPreferenceChanged += preferred;
                return preferred;
            },
            static held => SystemEvents.UserPreferenceChanged -= held)
        .Bind(_ => use(
            () => {
                EventHandler displayed = (_, _) => ignore(changed.RunSafe());
                SystemEvents.DisplaySettingsChanged += displayed;
                return displayed;
            },
            static held => SystemEvents.DisplaySettingsChanged -= held))
        .Map(static _ => unit);
}
