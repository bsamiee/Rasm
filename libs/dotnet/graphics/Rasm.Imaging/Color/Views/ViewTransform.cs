using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Views;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class AgXLook {
    public static readonly AgXLook Punchy = new("punchy", [
        .. (GradingTone.Neutral(GradingStyle.Log) with { Shadows = new GradingRgbmsw(0.2f, 0.2f, 0.2f, 0.35f, 0.4f, 0.3f) }).Graded(GradingStyle.Log).ToSeq(),
        new ColorTransform.Cdl(Vector3.One, Vector3.Zero, new Vector3(1.0912f), 1f)]);
    public static readonly AgXLook Greyscale = new("greyscale", [LutSpace.Filmic.Back, ViewTransform.AgXGreyscale, LutSpace.Filmic.Into]);
    public static readonly AgXLook VeryHighContrast = new("very-high-contrast", Contrasted(1.57f, 0.9f));
    public static readonly AgXLook HighContrast = new("high-contrast", Contrasted(1.4f, 0.95f));
    public static readonly AgXLook MediumHighContrast = new("medium-high-contrast", Contrasted(1.2f, 1f));
    public static readonly AgXLook BaseContrast = new("base-contrast", Contrasted(1f, 1f));
    public static readonly AgXLook MediumLowContrast = new("medium-low-contrast", Contrasted(0.9f, 1.05f));
    public static readonly AgXLook LowContrast = new("low-contrast", Contrasted(0.8f, 1.1f));
    public static readonly AgXLook VeryLowContrast = new("very-low-contrast", Contrasted(0.7f, 1.15f));

    public Seq<ColorTransform> Steps { get; }

    private static Seq<ColorTransform> Contrasted(float contrast, float saturation)
        => [new ColorTransform.Cdl(new Vector3(contrast), new Vector3(0.4f * (1f - contrast)), Vector3.One, saturation)];
}

[SmartEnum]
public sealed partial class AgXBase {
    public static readonly AgXBase Rec1886 = new("AgX_Base_sRGB.cube", new ColorEncoding(Gamut.StandardRgb, Transfer.Gamma.Rec1886));
    public static readonly AgXBase DisplayP3 = new("AgX_Base_P3.cube", new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Rec1886));
    public static readonly AgXBase Rec2020 = new("AgX_Base_Rec2020.cube", new ColorEncoding(Gamut.Rec2020, Transfer.Gamma.Rec1886));
    public static readonly AgXBase Rec2100Hlg = new("AgX_Rec2100-HLG_p3_lim.cube", new ColorEncoding(
        Gamut.Rec2020, Transfer.Hlg.Of(new(DynamicRange.Standard.WhiteLuminance, DynamicRange.High.MaxLuminance, DynamicRange.High.MinLuminance)).ThrowIfFail()));

    public static Fin<LutSpace> Log { get; } = ViewTables.Lattice("luminance_compensation_bt2020.cube").Map(LutSpace.AgX);

    private readonly string _table;

    public ColorEncoding Signal { get; }

    public static AgXBase Of(DisplayDevice device)
        => (device.Encoding, device.Peak > DisplayDevice.Srgb.Peak) switch {
            ( { Transfer: Transfer.Pq or Transfer.Hlg }, true) => Rec2100Hlg,
            ( { Transfer: Transfer.Pq or Transfer.Hlg }, false) => DisplayP3,
            var (encoding, _) when encoding.Gamut == Gamut.Rec2020 => Rec2020,
            var (encoding, _) when encoding.Gamut == Gamut.DisplayP3 => DisplayP3,
            _ => Rec1886,
        };

    public Fin<ViewTransform> View(Option<AgXLook> look = default)
        => (Log, ViewTables.Table((_table, LutFormat.Cube))).Apply((space, table) => ViewTransform.AgX(space, look.ToSeq().Bind(static held => held.Steps), table, Signal)).As();

    public static Fin<ViewTransform> FalseColor(Option<AgXLook> look = default)
        => (Log, ViewTables.Table((Rec2020._table, LutFormat.Cube)), ViewTables.Curve("AgX_False_Color.spi1d"))
            .Apply((space, table, key) => ViewTransform.FalseColor(space, look.ToSeq().Bind(static held => held.Steps), table, key)).As();
}

[SmartEnum<string>]
public sealed partial class FilmicLook {
    public static readonly FilmicLook VeryHighContrast = new("very-high-contrast", Some("filmic_to_1.20_1-00.spi1d"));
    public static readonly FilmicLook HighContrast = new("high-contrast", Some("filmic_to_0.99_1-0075.spi1d"));
    public static readonly FilmicLook MediumHighContrast = new("medium-high-contrast", Some("filmic_to_0-85_1-011.spi1d"));
    public static readonly FilmicLook MediumContrast = new("medium-contrast", Some("filmic_to_0-70_1-03.spi1d"));
    public static readonly FilmicLook MediumLowContrast = new("medium-low-contrast", Some("filmic_to_0-60_1-04.spi1d"));
    public static readonly FilmicLook LowContrast = new("low-contrast", Some("filmic_to_0-48_1-09.spi1d"));
    public static readonly FilmicLook VeryLowContrast = new("very-low-contrast", Some("filmic_to_0-35_1-30.spi1d"));
    public static readonly FilmicLook Log = new("log", None);

    private readonly Option<string> _table;

    public Fin<ViewTransform> View()
        => (ViewTables.Lattice("filmic_desat_33.cube"), _table.Traverse(ViewTables.Curve).As()).Apply(static (desaturation, curve) => ViewTransform.Filmic(desaturation, curve)).As();
}

public sealed record AcesRendering {
    private static readonly ConditionalWeakTable<Gamut, Fin<Gamut>> s_cones = [];
    private static readonly Gamut s_reachCone = s_cones.GetOrAdd(Gamut.Acescg, Cone).ThrowIfFail();

    public static Matrix4x4 ReachToCone { get; } = Gamut.Acescg.MatrixTo(s_reachCone);
    public static Matrix4x4 ReachFromCone { get; } = s_reachCone.MatrixTo(Gamut.Acescg);
    public Luminance Peak { get; }
    public Matrix4x4 LimitToCone { get; }
    public Matrix4x4 LimitFromCone { get; }

    private AcesRendering(Luminance peak, Gamut limit, Gamut cone) => (Peak, LimitToCone, LimitFromCone) = (peak, limit.MatrixTo(cone), cone.MatrixTo(limit));

    internal static Fin<AcesRendering> Of(DisplayDevice device)
        => from _ in Fault.Unless(device.Peak.Nits.ToDouble() is >= 100d and <= 10_000d, ImagingReason.Range, device.Peak)
           from cone in s_cones.GetOrAdd(device.LimitingGamut, Cone)
           select new AcesRendering(device.Peak, device.LimitingGamut, cone);

    private static Fin<Gamut> Cone(Gamut gamut) => Gamut.Of(new(0.8336d, 0.1735d), new(2.3854d, -1.4659d), new(0.087d, -0.125d), gamut.Configuration.Rgb.WhitePoint);
}

public sealed record ViewTransform(ColorEncoding Scene, Seq<ColorTransform> Steps, Option<ColorEncoding> Signal) {

    private static readonly ColorEncoding s_agXScene = ColorEncoding.Linear(Gamut.EGamut);

    // --- [FORMATION]

    public ColorTransform Formed(ColorEncoding source, ColorEncoding target) => ColorTransform.Of([source.To(Scene), .. Steps, .. Signal.Map(signal => signal.To(target)).ToSeq()]);

    public Picture Legend(ColorEncoding working, float low, float high, PixelExtent samples)
        => new Picture.Point(
            Picture.Of(new PixelFrame(default, samples, samples, new PixelContent.Values(), static block => {
                Span<Vector4> ramp = MemoryMarshal.Cast<float, Vector4>(block);
                float last = int.Max(ramp.Length - 1, 1);
                for (int index = 0; index < ramp.Length; index++)
                    ramp[index] = new(new Vector3(index / last), 1f);
            })),
            ColorTransform.Of([
                new ColorTransform.Log(LogCurve.Allocation(float.Log2(Metering.MiddleGray) + low, float.Log2(Metering.MiddleGray) + high, 0f), Inverted: true),
                Formed(working, Signal.IfNone(working)),
            ]));

    public static Seq<(Vector4 Color, float Low, float High)> Bands(ReadOnlySpan<Vector4> rendered, float low, float high) {
        Vector4[] colors = rendered.ToArray();
        float step = colors.Length > 1 ? (high - low) / (colors.Length - 1) : 0f;
        Seq<int> edges = toSeq(Enumerable.Range(0, colors.Length).Where(at => at is 0 || colors[at] != colors[at - 1])).Add(colors.Length);
        return edges.Zip(edges.Tail, (start, end) => (colors[start], low + start * step, low + (end - 1) * step)).Strict();
    }

    // --- [TABLES]

    public static ColorTransform AgXGreyscale { get; } =
        new ColorTransform.Affine(Gamut.Columns(static rgb => new Vector3(Vector3.Dot(new(0.2589235355689848f, 0.6104985346066525f, 0.13057792982436284f), rgb))));

    public static ViewTransform AgX(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, ColorEncoding signal)
        => new(s_agXScene, [.. looks.IsEmpty ? [] : Seq(space.Around(s_agXScene, ColorTransform.Of(looks))), LutSpace.Filmic.Into, table], Some(signal));

    public static ViewTransform FalseColor(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, Lut1D key) {
        ViewTransform view = AgX(space, looks, table, DisplayDevice.Rec1886.Encoding);
        return view with {
            Steps = [
                .. view.Steps, DisplayDevice.Rec1886.Encoding.Transfer.Decode, AgXGreyscale,
                new ColorTransform.Exponent(ExponentStyle.Basic, new Vector3(2.5f), Inverted: true), new ColorTransform.ChannelCurve(key),
            ],
        };
    }

    public static ViewTransform Filmic(Lut3D desaturation, Option<Lut1D> look)
        => new(LutSpace.Filmic.Encoding, [
            LutSpace.Filmic.Into,
            new ColorTransform.Cube(desaturation, LutInterpolation.Tetrahedral),
            new ColorTransform.Range(Some((0f, 0f)), Some((0.66f, 1f)), Clamps: false),
            .. look.Map<ColorTransform>(static curve => new ColorTransform.ChannelCurve(curve)).ToSeq(),
        ], look.Map(static _ => DisplayDevice.Srgb.Encoding));

    public static ViewTransform Lattice(LutSpace shaper, ColorTransform table, ColorEncoding signal) => new(shaper.Encoding, [shaper.Into, table], Some(signal));

    public static Fin<ViewTransform> TonyMcMapface()
        => ViewTables.Table(("tony_mc_mapface.dds", LutFormat.DirectDrawSurface))
            .Map(static table => Lattice(LutSpace.Rational(Gamut.StandardRgb), table, ColorEncoding.Linear(Gamut.StandardRgb)));

    // --- [CURVES]

    public static ViewTransform PbrNeutral { get; } = Of(ColorEncoding.Linear(Gamut.StandardRgb), new ColorTransform.FixedFunction(FixedFunctionStyle.PbrNeutral));

    public static ViewTransform AcesFitted { get; } = Of(ColorEncoding.Linear(Gamut.StandardRgb), new ColorTransform.FixedFunction(FixedFunctionStyle.AcesFitted));

    public static Fin<ViewTransform> Aces(DisplayDevice device)
        => AcesRendering.Of(device).Map(rendering => new ViewTransform(
            ColorEncoding.Linear(Gamut.Acescg), [new ColorTransform.Aces(rendering)], Some(ColorEncoding.Linear(device.LimitingGamut))));

    public static Fin<ViewTransform> Curve(Gamut basis, ToneCurveShape shape, float preserveHue = 1f, float purity = 0f, Vector3 inset = default, Vector3 rotation = default)
        => from valid in shape.Validated()
           from controls in Fault.Unless(preserveHue is >= 0f and <= 1f && purity is >= 0f and <= 1f, ImagingReason.Range, (preserveHue, purity))
           from rendering in basis.Inset(inset, rotation)
           let restored = purity * inset
           from recovery in restored == inset ? rendering : basis.Inset(restored, rotation)
           let linear = ColorEncoding.Linear(basis)
           select Of(linear, (linear with { Gamut = rendering }).To(linear), new ColorTransform.ToneCurve(shape, preserveHue, rendering), linear.To(linear with { Gamut = recovery }));

    public static ViewTransform Photoreceptor(Gamut working, float intensity, Option<float> contrast, float light, float chromatic)
        => Of(ColorEncoding.Linear(working), new ColorTransform.Photoreceptor(intensity, contrast, light, chromatic, working));

    private static ViewTransform Of(ColorEncoding linear, params ReadOnlySpan<ColorTransform> steps) => new(linear, [new ColorTransform.FixedFunction(FixedFunctionStyle.NegativeDesaturation), .. steps], Some(linear));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewTables {
    public static Func<(string Name, LutFormat Format), Fin<ColorTransform>> Table { get; } = memoUnsafe(static ((string Name, LutFormat Format) source) =>
        Try.lift(Fin<ColorTransform> () => {
            using Stream? stream = typeof(ViewTables).Assembly.GetManifestResourceStream(source.Name);
            if (stream is null)
                return Fault.Of(ImagingReason.Missing, source.Name);

            byte[] data = GC.AllocateUninitializedArray<byte>(checked((int)stream.Length));
            stream.ReadExactly(data);
            return source.Format.Decode(data);
        }).Run().MapFail(error => Fault.Wrap(error, ImagingReason.Unreadable, source.Name)));

    public static Fin<Lut3D> Lattice(string name)
        => Read(name, LutFormat.Cube, static (ColorTransform.Cube step) => step.Lattice);

    public static Fin<Lut1D> Curve(string name)
        => Read(name, LutFormat.Spi1d, static (ColorTransform.ChannelCurve step) => step.Table);

    private static Fin<TTable> Read<TStep, TTable>(string name, LutFormat format, Func<TStep, TTable> take) where TStep : ColorTransform
        => Table((name, format)).Bind(table => table.Steps is [TStep step] ? Fin.Succ(take(step)) : Fault.Of(ImagingReason.Malformed, name));
}
