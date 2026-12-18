using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayDevice(ColorEncoding Encoding, Luminance Peak, Gamut LimitingGamut) {
    private static readonly Luminance s_standard = Luminance.FromNits(DynamicRange.Standard.MaxLuminance);
    private static readonly Luminance s_high = Luminance.FromNits(DynamicRange.High.MaxLuminance);

    public static DisplayDevice Srgb { get; } = new(new(Gamut.StandardRgb, Transfer.Gamma.Srgb), s_standard, Gamut.StandardRgb);
    public static DisplayDevice DisplayP3 { get; } = new(new(Gamut.DisplayP3, Transfer.Gamma.Srgb), s_standard, Gamut.DisplayP3);
    public static DisplayDevice Rec1886 { get; } = new(new(Gamut.StandardRgb, Transfer.Gamma.Rec1886), s_standard, Gamut.StandardRgb);
    public static DisplayDevice Rec2020 { get; } = new(new(Gamut.Rec2020, Transfer.Gamma.Rec1886), s_standard, Gamut.DisplayP3);
    public static DisplayDevice Rec2100PqHdr { get; } = new(new(Gamut.Rec2020, Transfer.Pq.High), s_high, Gamut.Rec2020);
    public static DisplayDevice Rec2100PqSdr { get; } = new(new(Gamut.Rec2020, Transfer.Pq.Standard), s_standard, Gamut.StandardRgb);
    public static DisplayDevice Rec2100HlgHdr { get; } = new(new(Gamut.Rec2020, Transfer.Hlg.High), s_high, Gamut.Rec2020);
    public static DisplayDevice Rec2100HlgSdr { get; } = new(new(Gamut.Rec2020, Transfer.Hlg.Standard), s_standard, Gamut.StandardRgb);

    public static Seq<DisplayDevice> Items { get; } = [Srgb, DisplayP3, Rec1886, Rec2020, Rec2100PqHdr, Rec2100PqSdr, Rec2100HlgHdr, Rec2100HlgSdr];

    public Option<ColorTransform> Eetf(Luminance source, float black = 0f, float kneeOffset = 0.5f)
        => Encoding.Transfer is Transfer.Pq signal && (source > Peak || black is not 0f) ? new ColorTransform.Eetf(source, Peak, black, kneeOffset, signal) : None;
}

public sealed record AcesRendering {
    private static readonly ConditionalWeakTable<Gamut, Fin<Gamut>> s_cones = [];
    private static readonly Gamut s_reachCone = s_cones.GetOrAdd(Gamut.Acescg, Cone).ThrowIfFail();

    private AcesRendering(Luminance peak, Gamut limit, Gamut cone) => (Peak, LimitToCone, LimitFromCone) = (peak, limit.MatrixTo(cone), cone.MatrixTo(limit));

    public static Matrix4x4 ReachToCone { get; } = Gamut.Acescg.MatrixTo(s_reachCone);
    public static Matrix4x4 ReachFromCone { get; } = s_reachCone.MatrixTo(Gamut.Acescg);
    public Luminance Peak { get; }
    public Matrix4x4 LimitToCone { get; }
    public Matrix4x4 LimitFromCone { get; }

    internal static Fin<AcesRendering> Of(DisplayDevice device)
        => from _ in Fault.Unless(device.Peak.Nits.ToDouble() is >= 100d and <= 10_000d, ImagingReason.Range, device.Peak)
           from cone in s_cones.GetOrAdd(device.LimitingGamut, Cone)
           select new AcesRendering(device.Peak, device.LimitingGamut, cone);

    private static Fin<Gamut> Cone(Gamut gamut) => Gamut.Of(new(0.8336d, 0.1735d), new(2.3854d, -1.4659d), new(0.087d, -0.125d), gamut.Configuration.Rgb.WhitePoint);
}

public sealed record ViewTransform(ColorEncoding Scene, Seq<ColorTransform> Steps, Option<ColorEncoding> Signal) {

    // --- [FORMATION]

    public ColorTransform Formed(ColorEncoding source, ColorEncoding target) => ColorTransform.Of([source.To(Scene), .. Steps, .. Signal.Map(signal => signal.To(target)).ToSeq()]);

    // --- [LEGEND]

    public PixelPass Legend(ColorEncoding working, float low, float high, PixelExtent samples)
        => new PixelPass.Point(
            PixelPass.Of(new PixelFrame(default, samples, samples, new PixelContent.Values(), static block => {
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

    private static readonly ColorEncoding s_agXScene = new(Gamut.EGamut, new Transfer.Linear());

    public static ColorTransform AgXGreyscale { get; } =
        new ColorTransform.Affine(Gamut.Columns(static rgb => new Vector3(Vector3.Dot(new(0.2589235355689848f, 0.6104985346066525f, 0.13057792982436284f), rgb))));

    public static ViewTransform AgX(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, ColorEncoding signal)
        => new(s_agXScene, [.. looks.IsEmpty ? [] : Seq(space.Around(s_agXScene, ColorTransform.Of(looks))), LutSpace.Filmic.Into, table], Some(signal));

    public static ViewTransform FalseColor(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, Lut1D key) {
        ViewTransform view = AgX(space, looks, table, DisplayDevice.Rec1886.Encoding);
        return view with {
            Steps = [
                .. view.Steps, DisplayDevice.Rec1886.Encoding.Transfer.Decode, AgXGreyscale,
                new ColorTransform.Exponent(ExponentStyle.BasicRev, new Vector3(2.5f), Vector3.Zero), new ColorTransform.ChannelCurve(key),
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
            .Map(static table => Lattice(LutSpace.Rational(Gamut.StandardRgb), table, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())));

    // --- [CURVES]

    public static ViewTransform PbrNeutral { get; } = Of(new(Gamut.StandardRgb, new Transfer.Linear()), new ColorTransform.PbrNeutral());

    public static ViewTransform AcesFitted { get; } = Of(new(Gamut.StandardRgb, new Transfer.Linear()), new ColorTransform.AcesFitted());

    public static Fin<ViewTransform> Aces(DisplayDevice device)
        => AcesRendering.Of(device).Map(rendering => new ViewTransform(
            new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), [new ColorTransform.Aces(rendering)], Some(new ColorEncoding(device.LimitingGamut, new Transfer.Linear()))));

    public static Fin<ViewTransform> Curve(Gamut basis, ToneCurveShape shape, float preserveHue = 1f, float purity = 0f, Vector3 inset = default, Vector3 rotation = default)
        => from valid in shape.Validated()
           from controls in Fault.Unless(preserveHue is >= 0f and <= 1f && purity is >= 0f and <= 1f, ImagingReason.Range, (preserveHue, purity))
           from rendering in basis.Inset(inset, rotation)
           let restored = purity * inset
           from recovery in restored == inset ? rendering : basis.Inset(restored, rotation)
           let linear = new ColorEncoding(basis, new Transfer.Linear())
           select Of(linear, (linear with { Gamut = rendering }).To(linear), new ColorTransform.ToneCurve(shape, preserveHue), linear.To(linear with { Gamut = recovery }));

    public static ViewTransform Photoreceptor(Gamut working, float intensity, Option<float> contrast, float light, float chromatic)
        => Of(new(working, new Transfer.Linear()), new ColorTransform.Photoreceptor(intensity, contrast, light, chromatic, working));

    private static ViewTransform Of(ColorEncoding linear, params ReadOnlySpan<ColorTransform> steps) => new(linear, [new ColorTransform.NegativeDesaturation(), .. steps], Some(linear));
}
