using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Wacton.Unicolour;

namespace Rasm.UI.Eto.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class AppKitAppearance {

    // --- [COLORS]

    private static readonly Configuration s_displayP3 = new(RgbConfiguration.DisplayP3);

    internal static Option<Unicolour> Tone(NSColor color)
        => Optional(color.UsingColorSpace(NSColorSpace.DisplayP3ColorSpace))
            .Map(static held => new Unicolour(s_displayP3, ColourSpace.Rgb, held.RedComponent, held.GreenComponent, held.BlueComponent, held.AlphaComponent));

    internal static NSColor Tint(Unicolour colour) {
        Rgb held = colour.ConvertToConfiguration(s_displayP3).Rgb;
        return NSColor.FromDisplayP3((NFloat)held.R, (NFloat)held.G, (NFloat)held.B, (NFloat)colour.Alpha.A);
    }

    // --- [READING]

    internal static NodaTime.Duration Repeat => NodaTime.Duration.FromSeconds(NSEvent.KeyRepeatInterval);

    internal static TextFace CodeFace(NFloat size)
        => new() { Family = Optional(NSFont.UserFixedPitchFontOfSize(size)).Bind(static font => Optional(font.FamilyName)) };

    internal static HashSet<DisplayChoice> Choices {
        get {
            NSWorkspace workspace = NSWorkspace.SharedWorkspace;
            return toHashSet(Seq(
                (Holds: workspace.AccessibilityDisplayShouldIncreaseContrast, Choice: DisplayChoice.MoreContrast),
                (Holds: workspace.AccessibilityDisplayShouldReduceTransparency, Choice: DisplayChoice.LessTransparency),
                (Holds: workspace.AccessibilityDisplayShouldReduceMotion, Choice: DisplayChoice.LessMotion),
                (Holds: workspace.AccessibilityDisplayShouldDifferentiateWithoutColor, Choice: DisplayChoice.WithoutColor))
                .Filter(static row => row.Holds).Map(static row => row.Choice));
        }
    }

    internal static IO<HostAppearance> Read(NSView view, Shaping shaping)
        => IO.lift(() => {
            StrongBox<Option<Palette>> palette = new();
            NSAppearance appearance = view.EffectiveAppearance;
            appearance.PerformAsCurrentDrawingAppearance(() => palette.Value = (Tone(NSColor.WindowBackground), Tone(NSColor.Label), Tone(NSColor.ControlAccent))
                .Apply(static (ground, ink, accent) => new Palette(ground, ink, accent)).As());
            using NSTextField probe = new();
            NFloat size = NSFont.SystemFontSize;
            return palette.Value.ToFin(Fault.Of(UIReason.Refused, appearance.Name)).Map(colors => new HostAppearance(
                colors,
                new TextFace { Family = Optional(NSFont.SystemFontOfSize(size)).Bind(static font => Optional(font.FamilyName)) },
                (float)size,
                (float)probe.FittingSize.Height,
                Rounding.Standard.Share,
                Repeat,
                new QuantityFormat(CultureInfo.CurrentUICulture),
                shaping) {
                CodeFace = CodeFace(size),
                Headroom = Optional(view.Window).Bind(static window => Optional(window.Screen))
                    .Map(static screen => (float)screen.MaximumExtendedDynamicRangeColorComponentValue).IfNone(1f),
                Choices = Choices,
            });
        });

    // --- [WATCHING]

    internal static IO<NSObject> Observing(NSNotificationCenter center, NSString name, Action<NSNotification> observed, NSObject? sender = null)
        => use(() => center.AddObserver(name, observed, sender), token => {
            center.RemoveObserver(token);
            token.Dispose();
        });

    internal static IO<IDisposable> Watch(IO<Unit> changed)
        => EtoAppearance.Observed(Seq(
                (Center: NSNotificationCenter.DefaultCenter, Name: NSColor.SystemColorsChanged),
                (Center: NSNotificationCenter.DefaultCenter, Name: NSLocale.CurrentLocaleDidChangeNotification),
                (Center: NSNotificationCenter.DefaultCenter, Name: NSApplication.DidChangeScreenParametersNotification),
                (Center: NSWorkspace.SharedWorkspace.NotificationCenter, Name: NSWorkspace.DisplayOptionsDidChangeNotification))
            .Traverse(row => Observing(row.Center, row.Name, _ => ignore(changed.RunSafe()))).As());
}
