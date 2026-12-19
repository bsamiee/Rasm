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

    // --- [STATE]

    private sealed record MeasuredMetrics(NFloat FontSize, string Culture, long Version, TextFace Face, TextFace Code, float ControlHeight);

    private sealed record CachedAppearance(string AppearanceName, NFloat FontSize, float Headroom, string Culture, long Version, HashSet<DisplayChoice> Choices, HostAppearance Value);

    private static readonly Configuration s_displayP3 = new(RgbConfiguration.DisplayP3);
    private static readonly Atom<long> s_version = Atom(0L);
    private static readonly Atom<Option<MeasuredMetrics>> s_metrics = Atom(Option<MeasuredMetrics>.None);
    private static readonly ConditionalWeakTable<NSView, Atom<Option<CachedAppearance>>> s_views = [];

    // --- [COLORS]

    internal static Option<Unicolour> Tone(NSColor color)
        => Optional(color.UsingColorSpace(NSColorSpace.DisplayP3ColorSpace))
            .Map(static held => new Unicolour(s_displayP3, ColourSpace.Rgb, held.RedComponent, held.GreenComponent, held.BlueComponent, held.AlphaComponent));

    internal static NSColor Tint(Unicolour colour) {
        Rgb held = colour.ConvertToConfiguration(s_displayP3).Rgb;
        return NSColor.FromDisplayP3((NFloat)held.R, (NFloat)held.G, (NFloat)held.B, (NFloat)colour.Alpha.A);
    }

    // --- [READING]

    internal static bool ReduceTransparency => NSWorkspace.SharedWorkspace.AccessibilityDisplayShouldReduceTransparency;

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

    internal static Unit Invalidate() {
        CultureInfo.CurrentCulture.ClearCachedData();
        CultureInfo.CurrentUICulture.ClearCachedData();
        _ = s_version.Swap(static version => version + 1L);
        _ = s_metrics.Swap(static _ => None);
        return unit;
    }

    internal static IO<HostAppearance> Read(NSView view, Shaping shaping)
        => IO.lift(() => PaneHost.OnMain(() => {
            NSAppearance appearance = view.EffectiveAppearance;
            string name = appearance.Name ?? "";
            NFloat size = NSFont.SystemFontSize;
            float headroom = Optional(view.Window).Bind(static window => Optional(window.Screen))
                .Map(static screen => (float)screen.MaximumExtendedDynamicRangeColorComponentValue).IfNone(1f);
            CultureInfo culture = CultureInfo.CurrentUICulture;
            long version = s_version.Value;
            HashSet<DisplayChoice> choices = Choices;
            Atom<Option<CachedAppearance>> slot = s_views.GetValue(view, static _ => Atom(Option<CachedAppearance>.None));
            return slot.Value
                .Filter(cached => string.Equals(cached.AppearanceName, name, StringComparison.Ordinal)
                    && cached.FontSize == size
                    && cached.Headroom == headroom
                    && string.Equals(cached.Culture, culture.Name, StringComparison.Ordinal)
                    && cached.Version == version
                    && cached.Choices == choices)
                .Map(cached => FinSucc(cached.Value with { Shaping = shaping }))
                .IfNone(() => Measured(appearance, name, size, headroom, culture, version, choices, shaping).Map(read => {
                    _ = slot.Swap(_ => Some(new CachedAppearance(name, size, headroom, culture.Name, version, choices, read)));
                    return read;
                }));
        }));

    private static Fin<HostAppearance> Measured(
        NSAppearance appearance, string name, NFloat size, float headroom, CultureInfo culture, long version, HashSet<DisplayChoice> choices, Shaping shaping) {
        StrongBox<Option<Palette>> palette = new();
        appearance.PerformAsCurrentDrawingAppearance(() => palette.Value = (Tone(NSColor.WindowBackground), Tone(NSColor.Label), Tone(NSColor.ControlAccent))
            .Apply(static (ground, ink, accent) => new Palette(ground, ink, accent)).As());
        MeasuredMetrics metrics = Metrics(size, culture.Name, version);
        return palette.Value.ToFin(Fault.Of(UIReason.Refused, name)).Map(colors => new HostAppearance(
            colors,
            metrics.Face,
            (float)size,
            metrics.ControlHeight,
            Rounding.Standard.Share,
            Repeat,
            new QuantityFormat(culture),
            shaping) {
            CodeFace = metrics.Code,
            Headroom = headroom,
            Choices = choices,
        });
    }

    private static MeasuredMetrics Metrics(NFloat size, string culture, long version)
        => s_metrics.Value
            .Filter(cached => cached.FontSize == size && string.Equals(cached.Culture, culture, StringComparison.Ordinal) && cached.Version == version)
            .IfNone(() => {
                using NSTextField probe = new();
                MeasuredMetrics measured = new(
                    size,
                    culture,
                    version,
                    new TextFace { Family = Optional(NSFont.SystemFontOfSize(size)).Bind(static font => Optional(font.FamilyName)) },
                    CodeFace(size),
                    (float)probe.FittingSize.Height);
                _ = s_metrics.Swap(_ => Some(measured));
                return measured;
            });

    // --- [WATCHING]

    internal static IO<NSObject> Observing(NSNotificationCenter center, NSString name, Action<NSNotification> observed, NSObject? sender = null)
        => use(() => center.AddObserver(name, observed, sender), token => {
            center.RemoveObserver(token);
            token.Dispose();
        });

    internal static IO<IDisposable> Watch(IO<Unit> changed, Option<Action<Error>> faulted = default)
        => EtoAppearance.Observed(Seq(
                (Center: NSNotificationCenter.DefaultCenter, Name: NSColor.SystemColorsChanged),
                (Center: NSNotificationCenter.DefaultCenter, Name: NSLocale.CurrentLocaleDidChangeNotification),
                (Center: NSNotificationCenter.DefaultCenter, Name: NSApplication.DidChangeScreenParametersNotification),
                (Center: NSWorkspace.SharedWorkspace.NotificationCenter, Name: NSWorkspace.DisplayOptionsDidChangeNotification))
            .Traverse(row => Observing(row.Center, row.Name, _ => {
                _ = Invalidate();
                _ = PaneHost.Observed(changed.RunSafe(), nameof(AppKitAppearance), faulted);
            })).As());
}
