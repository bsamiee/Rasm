using System.Globalization;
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

    internal static Unicolour Tone(NSColor color) {
        color.UsingColorSpace(NSColorSpace.DisplayP3ColorSpace).GetComponents(out NFloat[] components);
        return new(s_displayP3, ColourSpace.Rgb, components[0], components[1], components[2], components[3]);
    }

    internal static NSColor Tint(Unicolour colour) {
        Rgb held = colour.ConvertToConfiguration(s_displayP3).Rgb;
        return NSColor.FromDisplayP3((NFloat)held.R, (NFloat)held.G, (NFloat)held.B, (NFloat)colour.Alpha.A);
    }

    // --- [READING]

    internal static IO<HostAppearance> Read(NSView view)
        => IO.lift(() => {
            Option<Palette> palette = None;
            view.EffectiveAppearance.PerformAsCurrentDrawingAppearance(() => palette = new Palette(Tone(NSColor.WindowBackground), Tone(NSColor.Label), Tone(NSColor.ControlAccent)));
            using NSTextField probe = new();
            float height = (float)probe.FittingSize.Height;
            NSWorkspace workspace = NSWorkspace.SharedWorkspace;
            return palette.ToFin(Fault.Of(UIReason.Refused, view.EffectiveAppearance.Name)).Map(colors => Optional(view.Window).Bind(static window => Optional(window.Screen)).Fold(
                new HostAppearance(
                    colors,
                    new TextFace { Family = Optional(NSFont.SystemFontOfSize(NSFont.SystemFontSize)).Map(static font => font.FamilyName) },
                    (float)NSFont.SystemFontSize,
                    height,
                    height * EtoAppearance.CornerShare,
                    new QuantityFormat(CultureInfo.CurrentUICulture)) {
                    CodeFace = new TextFace { Family = Optional(NSFont.MonospacedSystemFont(NSFont.SystemFontSize, NSFontWeight.Regular)).Map(static font => font.FamilyName) },
                    Choices = toHashSet(Seq(
                            (Holds: workspace.AccessibilityDisplayShouldIncreaseContrast, Choice: DisplayChoice.MoreContrast),
                            (Holds: workspace.AccessibilityDisplayShouldReduceTransparency, Choice: DisplayChoice.LessTransparency),
                            (Holds: workspace.AccessibilityDisplayShouldReduceMotion, Choice: DisplayChoice.LessMotion),
                            (Holds: workspace.AccessibilityDisplayShouldDifferentiateWithoutColor, Choice: DisplayChoice.WithoutColor))
                        .Filter(static row => row.Holds)
                        .Map(static row => row.Choice)),
                },
                static (read, screen) => read with { Headroom = (float)screen.MaximumExtendedDynamicRangeColorComponentValue }));
        });

    // --- [WATCHING]

    internal static IO<IDisposable> Watch(IO<Unit> changed)
        => (from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            from watched in IO.lift(() => Seq(
                    (Center: NSNotificationCenter.DefaultCenter, Name: NSColor.SystemColorsChanged),
                    (Center: NSNotificationCenter.DefaultCenter, Name: NSApplication.DidChangeScreenParametersNotification),
                    (Center: NSWorkspace.SharedWorkspace.NotificationCenter, Name: NSWorkspace.DisplayOptionsDidChangeNotification))
                .Traverse(row => use(() => row.Center.AddObserver(row.Name, _ => ignore(changed.RunSafe())))).As().Run(scope))
            select scope).Map(static IDisposable (scope) => scope);
}
