using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaintingMedium {
    Watercolor,
    Oil,
    Charcoal,
    Pastel,
}

public enum PaintingTone {
    Off,
    Sepia,
    Newsprint,
    Vintage,
}

[Flags]
public enum PaintingFeatures {
    None = 0,
    Details = 1,
    Outlines = 1 << 1,
    Color = 1 << 2,
    Bands = 1 << 8,
    Grayscale = 1 << 9,
    Tinted = 1 << 10,
    Paint = 1 << 12,
    Ink = 1 << 13,
    Burn = 1 << 14,
    Comic = 1 << 15,
}

public enum PaintingColor {
    StylizeColor,
    WCSkyTop,
    WCSkyBottom,
    StylizeBurnFill,
}

public enum PaintingControl {
    StylizeThickness,
    StylizeWeight,
    StylizeLevels,
    StylizeIntensity,
    StylizeBleed,
    StylizeColorAdjust,
    StylizeColorMag,
    StylizeBurnStrength,
    StylizeBurnGlow,
    StylizeThreshold,
    StylizeToneStrength,
    StylizeContrast,
    StylizeSaturation,
    StylizeBrightness,
    StylizeComicHatching,
    StylizeComicGrit,
    StylizeComicSketch,
    StylizeComicShade,
    StylizeComicSky,
    WCPigment,
    WCWashSteps,
    WCBleed,
    WCTexture,
    WCPencilLines,
    WCLineStrength,
    WCPaper,
    WCSplatter,
    WCSplatterReach,
    WCDeckle,
    WCBackground,
    WCLooseness,
    OilBrush,
    OilImpasto,
    OilBristle,
    OilLooseness,
    OilRichness,
    OilDetail,
    OilCanvas,
    CharcoalHatching,
    CharcoalSmudge,
    CharcoalLines,
    CharcoalPaper,
    CharcoalTexture,
    PastelLooseness,
    PastelPaper,
    PastelTexture,
}

public sealed record ViewportPainting {
    private const string Section = "Objects";
    private static readonly Seq<PaintingControl> s_controls = toSeq(Enum.GetValues<PaintingControl>());
    private static readonly ModeField<PaintingMedium> s_medium = Choice<PaintingMedium>("PaintMedium");
    private static readonly ModeField<PaintingTone> s_tone = Choice<PaintingTone>("StylizeTone");
    private static readonly ModeField<bool> s_enabled = Flag("StylizeEnabled");
    private static readonly ModeKey s_styles = new(Section, "StylizeStyles");
    private static readonly Seq<PaintingColor> s_colors = toSeq(Enum.GetValues<PaintingColor>());
    private static readonly ModeField<bool> s_burnOnly = Flag("StylizeBurnOnly");
    private static readonly ModeField<bool> s_toneFirst = Flag("StylizeToneFirst");

    public Option<bool> Enabled { get; init; }
    public HashMap<PaintingFeatures, bool> Features { get; init; }
    public Option<bool> BurnOnly { get; init; }
    public HashMap<PaintingColor, Color> Colors { get; init; }
    public Option<PaintingMedium> Medium { get; init; }
    public Option<PaintingTone> Tone { get; init; }
    public Option<bool> ToneBeforePaint { get; init; }
    public HashMap<PaintingControl, float> Controls { get; init; }

    public ViewportPainting With(PaintingFeatures feature, bool active)
        => this with { Features = Features.AddOrUpdate(feature, active) };

    public ViewportPainting With(PaintingColor color, Color value)
        => this with { Colors = Colors.AddOrUpdate(color, value) };

    public ViewportPainting With(PaintingControl control, float value) => this with { Controls = Controls.AddOrUpdate(control, value) };

    public static ViewportPainting Read(ModeTable rows)
        => new() {
            Enabled = s_enabled.Read(rows), BurnOnly = s_burnOnly.Read(rows), Medium = s_medium.Read(rows), Tone = s_tone.Read(rows), ToneBeforePaint = s_toneFirst.Read(rows),
            Features = toHashMap(toSeq(Enum.GetValues<PaintingFeatures>()).Filter(static feature => feature is not PaintingFeatures.None)
                .Choose(feature => Flag(feature).Read(rows).Map(value => (feature, value)))),
            Colors = toHashMap(s_colors.Choose(color => Field(color).Read(rows).Map(value => (color, value)))),
            Controls = toHashMap(s_controls.Choose(control => Field(control).Read(rows).Map(value => (control, value)))),
        };

    public DisplayModeAppearance Appearance
        => Controls.AsIterable().Fold(Enabled.Match(s_enabled.Set, static () => DisplayModeAppearance.Empty)
            + BurnOnly.Match(s_burnOnly.Set, static () => DisplayModeAppearance.Empty)
            + (Medium.IsSome && !Features.ContainsKey(PaintingFeatures.Paint) ? Flag(PaintingFeatures.Paint).Set(value: true) : DisplayModeAppearance.Empty)
            + Medium.Match(s_medium.Set, static () => DisplayModeAppearance.Empty)
            + Tone.Match(s_tone.Set, static () => DisplayModeAppearance.Empty)
            + ToneBeforePaint.Match(s_toneFirst.Set, static () => DisplayModeAppearance.Empty),
            static (appearance, entry) => appearance + Field(entry.Key).Set(entry.Value))
            + Colors.AsIterable().Fold(DisplayModeAppearance.Empty, static (appearance, entry) => appearance + Field(entry.Key).Set(entry.Value))
            + Features.AsIterable().Fold(DisplayModeAppearance.Empty, static (appearance, entry) => appearance + Flag(entry.Key).Set(entry.Value));

    internal static DisplayModeAppearance Reset()
        => s_colors.Fold(
            s_controls.Fold(s_enabled.Reset() + s_burnOnly.Reset() + s_medium.Reset() + s_tone.Reset() + s_toneFirst.Reset()
                + Choice<PaintingFeatures>(s_styles.Entry).Reset(), static (appearance, control) => appearance + Field(control).Reset()),
            static (appearance, color) => appearance + Field(color).Reset());

    public static ModeField<bool> Flag(PaintingFeatures feature)
        => new(rows => rows.Rows.Find(s_styles).Bind(ModeValue.Number<int>).Map(flags => (flags & (int)feature) is not 0),
            (rows, active) => HashMap<ModeKey, ModeValue>((s_styles, new ModeValue.Whole(
                (rows.Rows.Find(s_styles).Bind(ModeValue.Number<int>).IfNone(0) & ~(int)feature) | (active ? (int)feature : 0)))));

    public static ModeField<Color> Field(PaintingColor color)
        => new(new ModeKey(Section, color.ToString()), ModeValue.ReadColor, static value => new ModeValue.Colour(value));

    private static ModeField<T> Choice<T>(string name) where T : struct, Enum
        => new(new ModeKey(Section, name), static text => ModeValue.Number<int>(text).Bind(static value =>
                Enum.IsDefined(typeof(T), value) ? Some((T)Enum.ToObject(typeof(T), value)) : None),
            static value => new ModeValue.Whole(Convert.ToInt32(value, System.Globalization.CultureInfo.InvariantCulture)));

    private static ModeField<bool> Flag(string name)
        => new(new ModeKey(Section, name), static text => text switch { "y" => Some(value: true), "n" => Some(value: false), _ => None },
            static value => new ModeValue.Flag(value));

    public static ModeField<float> Field(PaintingControl control)
        => new(new ModeKey(Section, control.ToString()), ModeValue.Number<float>, static value => new ModeValue.Real(value));
}

public sealed partial record ViewportStyle {
    public static StyleSlot<ViewportPainting> Painting { get; } = new(static value => value.Appearance, ViewportPainting.Reset);
}
