using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using Foundation;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using Wacton.Unicolour;

namespace Rasm.Skia.AppKit;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitAppearance {
    private static readonly Configuration s_displayP3 = new(RgbConfiguration.DisplayP3);
    private static readonly Lazy<NSTextField> s_field = new(static () => new NSTextField());

    // --- [COLORS]

    public static Option<Unicolour> Tone(NSColor color)
        => Optional(color.UsingColorSpace(NSColorSpace.DisplayP3ColorSpace))
            .Map(static held => new Unicolour(s_displayP3, ColourSpace.Rgb, held.RedComponent, held.GreenComponent, held.BlueComponent, held.AlphaComponent));

    public static NSColor Tint(Unicolour colour) {
        Rgb held = colour.ConvertToConfiguration(s_displayP3).Rgb;
        return NSColor.FromDisplayP3((NFloat)held.R, (NFloat)held.G, (NFloat)held.B, (NFloat)colour.Alpha.A);
    }

    // --- [READING]

    public static IO<HostAppearance> Read(NSView view, FontCatalog fonts)
        => IO.lift(() => AppKitPaneHost.Main.Run(() => {
            NFloat size = NSFont.SystemFontSize;
            StrongBox<Option<ColorScheme>> scheme = new();
            view.EffectiveAppearance.PerformAsCurrentDrawingAppearance(() => scheme.Value = (Tone(NSColor.WindowBackground), Tone(NSColor.Label), Tone(NSColor.ControlAccent))
                .Apply(static (ground, ink, accent) => new ColorScheme(ground, ink, accent)).As());
            return scheme.Value.ToFin(Fault.Of(SkiaReason.Refused, view.EffectiveAppearance)).Map(colors => new HostAppearance(colors, Style(NSFont.SystemFontOfSize(size)), fonts) {
                CodeStyle = Style(NSFont.UserFixedPitchFontOfSize(size)),
                TextSize = (float)size,
                ControlHeight = (float)s_field.Value.FittingSize.Height,
                Repeat = NodaTime.Duration.FromSeconds(NSEvent.KeyRepeatInterval),
                Headroom = Optional(view.Window?.Screen).Map(static screen => (float)screen.MaximumExtendedDynamicRangeColorComponentValue)
                    .Filter(static value => value is > 1f and < float.PositiveInfinity).IfNone(1f),
                Choices = DisplayChoice.Current,
                Modifiers = ModifierConvention.Apple,
            });
        }));

    private static TextStyle Style(NSFont? font) => new() { Family = Optional(font?.FamilyName) };

    // --- [WATCHING]

    internal static IO<NSObject> Observing(NSString name, Action<NSNotification> observed, NSObject? sender = null)
        => use(() => NSNotificationCenter.DefaultCenter.AddObserver(name, observed, sender), static token => {
            NSNotificationCenter.DefaultCenter.RemoveObserver(token);
            token.Dispose();
        });

    public static IO<IDisposable> Watch(IO<Unit> changed) {
        return Seq(NSColor.SystemColorsChanged, NSLocale.CurrentLocaleDidChangeNotification, NSApplication.DidChangeScreenParametersNotification)
            .Traverse(name => Observing(name, _ => Updated())).As()
            .Bind(_ => use(() => {
                EventHandler chosen = (_, _) => Updated();
                DisplayChoice.Changed += chosen;
                return chosen;
            }, static chosen => DisplayChoice.Changed -= chosen)).Retained;

        void Updated() => ignore(AppKitPaneHost.Main.Run(() => {
            CultureInfo.CurrentCulture.ClearCachedData();
            return HostFaults.Observed(changed.RunSafe(), nameof(AppKitAppearance), None);
        }));
    }
}
