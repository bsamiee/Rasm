using System.Globalization;
using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Panels;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoAppearance {
    private static readonly Lazy<TextBox> s_field = new(static () => new TextBox());

    internal static float ControlHeight => s_field.Value.GetPreferredSize().Height;

    [SupportedOSPlatformGuard("windows")]
    internal static bool Wpf(Widget widget) => OperatingSystem.IsWindows() && widget.Platform.IsWpf;

    // --- [READING]

    public static IO<HostAppearance> Read(Control control, FontCatalog fonts)
        => IO.lift(() => EtoPaneHost.Main.Run(() => OperatingSystem.IsMacOS() ? ReadAppKit(control, fonts) : ReadEto(control, fonts)));

    [SupportedOSPlatform("macos")]
    private static Fin<HostAppearance> ReadAppKit(Control control, FontCatalog fonts)
        => (Optional(control.ControlObject as NSView) || Optional(control.ControlObject as NSWindow).Bind(static window => Optional(window.ContentView))).Match(
            Some: view => AppKitAppearance.Read(view, fonts).RunSafe(),
            None: () => ReadEto(control, fonts));

    private static Fin<HostAppearance> ReadEto(Control control, FontCatalog fonts) {
        Font font = SystemFonts.Default();
        using Font code = new(FontFamilies.MonospaceFamilyName, font.Size);
        HostAppearance read = new(new ColorScheme(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight)), Style(font), fonts) {
            CodeStyle = Style(code),
            TextSize = font.Size,
            ControlHeight = ControlHeight,
            Choices = DisplayChoice.Current,
            Modifiers = Application.Instance.CommonModifier is Keys.Application ? ModifierConvention.Apple : ModifierConvention.Standard,
        };
        return Wpf(control) ? read with { Repeat = Repeated() } : read;
    }

    public static TextStyle Style(Font font)
        => new() {
            Family = font.FamilyName,
            Weight = (int)(font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal),
            Slant = font.Italic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright,
        };

    public static Unicolour Tone(Color color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    [SupportedOSPlatform("windows")]
    private static NodaTime.Duration Repeated() => NodaTime.Duration.FromMilliseconds(new System.Windows.Controls.Primitives.RepeatButton().Interval);

    // --- [WATCHING]

    public static IO<IDisposable> Watch(Control control, IO<Unit> changed) {
        return use(() => {
            control.ThemeChanged += Themed;
            return control;
        }, watched => watched.ThemeChanged -= Themed)
            .Bind(_ => Wpf(control) ? Preferred(Posted) : OperatingSystem.IsMacOS() ? use(AppKitAppearance.Watch(changed)).Map(unit) : unitIO).Retained;

        void Themed(object? sender, EventArgs args) {
            CultureInfo.CurrentCulture.ClearCachedData();
            SystemFonts.ClearCache();
            _ = HostFaults.Observed(changed.RunSafe(), nameof(EtoAppearance), None);
        }

        void Posted(object? sender, EventArgs args) => EtoPaneHost.Main.Post(() => {
            if (!control.IsDisposed) Themed(sender, args);
        });
    }

    [SupportedOSPlatform("windows")]
    private static IO<Unit> Preferred(EventHandler changed) {
        UserPreferenceChangedEventHandler preferred = changed.Invoke;
        return use(() => {
            SystemEvents.UserPreferenceChanged += preferred;
            SystemEvents.DisplaySettingsChanged += changed;
            return (preferred, changed);
        }, static handlers => {
            SystemEvents.UserPreferenceChanged -= handlers.preferred;
            SystemEvents.DisplaySettingsChanged -= handlers.changed;
        }).Map(unit);
    }
}
