using System.Numerics;
using Rasm.Imaging.Color;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayDevice(ColorEncoding Encoding, Luminance Peak, Gamut LimitingGamut) {
    public const float Bt2390KneeOffset = 0.5f;

    private static readonly Luminance Standard = Luminance.FromNits(DynamicRange.Standard.MaxLuminance);
    private static readonly Luminance High = Luminance.FromNits(DynamicRange.High.MaxLuminance);

    public static DisplayDevice Srgb { get; } = new(new(Gamut.StandardRgb, Transfer.Gamma.Srgb), Standard, Gamut.StandardRgb);
    public static DisplayDevice DisplayP3 { get; } = new(new(Gamut.DisplayP3, Transfer.Gamma.Srgb), Standard, Gamut.DisplayP3);
    public static DisplayDevice Rec1886 { get; } = new(new(Gamut.StandardRgb, Transfer.Gamma.Rec1886), Standard, Gamut.StandardRgb);
    public static DisplayDevice Rec2020 { get; } = new(new(Gamut.Rec2020, Transfer.Gamma.Rec1886), Standard, Gamut.DisplayP3);
    public static DisplayDevice Rec2100PqHdr { get; } = new(new(Gamut.Rec2020, Transfer.Pq.High), High, Gamut.Rec2020);
    public static DisplayDevice Rec2100PqSdr { get; } = new(new(Gamut.Rec2020, Transfer.Pq.High), Standard, Gamut.StandardRgb);
    public static DisplayDevice Rec2100HlgHdr { get; } = new(new(Gamut.Rec2020, Transfer.Hlg.High), High, Gamut.Rec2020);
    public static DisplayDevice Rec2100HlgSdr { get; } = new(new(Gamut.Rec2020, Transfer.Hlg.High), Standard, Gamut.StandardRgb);

    public static Seq<DisplayDevice> Known { get; } = [Srgb, DisplayP3, Rec1886, Rec2020, Rec2100PqHdr, Rec2100PqSdr, Rec2100HlgHdr, Rec2100HlgSdr];

    public Option<ColorTransform> Eetf(Luminance source, float black = 0f, float kneeOffset = Bt2390KneeOffset) =>
        Encoding.Transfer is Transfer.Pq signal && (source > Peak || black is not 0f) ? Some<ColorTransform>(new ColorTransform.Eetf(source, Peak, black, kneeOffset, signal)) : None;
}

public sealed partial record ViewTransform(ColorEncoding Scene, Seq<ColorTransform> Steps, Option<ColorEncoding> Signal) {
    private static readonly Vector3 AgXWeights = new(0.2589235355689848f, 0.6104985346066525f, 0.13057792982436284f);
    private static readonly ColorEncoding FalseColorSignal = new(Gamut.StandardRgb, Transfer.Gamma.Rec1886);
    private static readonly ColorEncoding AgXScene = new(Gamut.EGamut, new Transfer.Linear());

    public static ColorTransform AgXGreyscale { get; } = new ColorTransform.Affine(Gamut.Columns(static rgb => new Vector3(Vector3.Dot(AgXWeights, rgb))));
    public static ViewTransform PbrNeutral { get; } = Shaped(Gamut.StandardRgb, new ColorTransform.PbrNeutral());

    public ColorTransform Formed(ColorEncoding source, ColorEncoding target) =>
        ColorTransform.Of([source.To(Scene), .. Steps, .. Signal.Map(signal => signal.To(target)).ToSeq()]);

    public static ViewTransform AgX(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, ColorEncoding signal) =>
        new(AgXScene, [.. Looked(space, looks), LutSpace.Filmic.Into, table], Some(signal));

    public static ViewTransform FalseColor(LutSpace space, Seq<ColorTransform> looks, ColorTransform table, Lut1D key) =>
        new(AgXScene, [.. Positioned(space, looks, table), new ColorTransform.ChannelCurve(key)], Some(FalseColorSignal));

    public static ViewTransform Filmic(Lut3D desaturation, Option<Lut1D> look) =>
        new(LutSpace.Filmic.Encoding, [
            LutSpace.Filmic.Into,
            new ColorTransform.Cube(desaturation, LutInterpolation.Tetrahedral),
            new ColorTransform.Range(Some((0f, 0f)), Some((0.66f, 1f)), Clamps: false),
            .. look.Map<ColorTransform>(static curve => new ColorTransform.ChannelCurve(curve)).ToSeq(),
        ], look.Map(static _ => DisplayDevice.Srgb.Encoding));

    public static ViewTransform Lattice(LutSpace shaper, ColorTransform table, ColorEncoding signal) => new(shaper.Encoding, [shaper.Into, table], Some(signal));

    public static ViewTransform Curve(Gamut basis, ToneCurveShape shape, float preserveHue = 1f, float purity = 0f, Vector3 inset = default, Vector3 rotation = default) =>
        Shaped(
            basis,
            new ColorTransform.Affine(basis.Inset(inset, rotation).MatrixTo(basis)),
            new ColorTransform.ToneCurve(shape, preserveHue),
            new ColorTransform.Affine(basis.MatrixTo(basis.Inset(purity * inset, rotation))));

    public static ViewTransform Photoreceptor(Gamut working, float intensity, Option<float> contrast, float light, float chromatic) =>
        Shaped(working, new ColorTransform.Photoreceptor(intensity, contrast, light, chromatic, working.Luminance));

    private static ViewTransform Shaped(Gamut basis, params ReadOnlySpan<ColorTransform> steps) =>
        new ColorEncoding(basis, new Transfer.Linear()) switch { var linear => new(linear, [new ColorTransform.NegativeDesaturation(), .. steps], Some(linear)) };

    private static Seq<ColorTransform> Looked(LutSpace space, Seq<ColorTransform> looks) =>
        looks.IsEmpty ? [] : [AgXScene.To(space.Encoding), space.Into, .. looks, space.Back, space.Encoding.To(AgXScene)];

    private static Seq<ColorTransform> Positioned(LutSpace space, Seq<ColorTransform> looks, ColorTransform table) =>
        [.. Looked(space, looks), LutSpace.Filmic.Into, table, FalseColorSignal.Transfer.Decode, AgXGreyscale, new ColorTransform.Exponent(ExponentStyle.BasicRev, new Vector3(2.5f), Vector3.Zero)];
}

public sealed record FilmStock(
    float PreExposure, Vector3 PreFilter, Vector3 Scale, Vector3 Rotation, Vector3 Multiplier, Vector2 LogRange, Vector2 Toe, Vector2 Shoulder,
    float NegativeExposure, float NegativeDensity, Vector3 Backlight, float PrintExposure, float PrintDensity, Option<float> BlackPoint,
    Vector3 PostFilter, Vector3 Weights, float MidtoneSaturation, Vector2 MidtoneWindow) {
    public static FilmStock Default { get; } = new(
        4.3f, Vector3.One, new(1.05f, 1.12f, 1.045f), Vector3.DegreesToRadians(new(0.5f, 2f, 0.1f)), Vector3.One, new(-10f, 22f), new(0.44f, 0.28f), new(0.591f, 0.779f),
        6f, 5f, Vector3.One, 6f, 27.5f, None, Vector3.One, new(0.3f, 0.5f, 0.2f), 1.02f, new(0.5f, 0.45f));
    public static FilmStock Nostalgia { get; } =
        Default with { PreExposure = 5.563035f, Multiplier = new(1.1f, 1f, 1.2f), LogRange = new(-10f, 23f), NegativeExposure = 5.8f, Backlight = new(0.99f, 1.1f, 1.035989f), PrintDensity = 40f, BlackPoint = -5f, MidtoneSaturation = 1.1f };
    public static FilmStock Silver { get; } =
        Default with { PreExposure = 3.9f, PreFilter = new(0.95f, 0.975f, 1f), Multiplier = new(1f, 1f, 1.06f), NegativeExposure = 4.7f, NegativeDensity = 7f, Backlight = new(0.9992f, 0.99f, 1f) }
            with { PrintExposure = 4.7f, PrintDensity = 30f, BlackPoint = 0.5f, PostFilter = new(1f, 1f, 0.96f), MidtoneSaturation = 1f, };

    public Fin<ViewTransform> Developed() {
        Vector3 Primary(int channel) =>
            new Unicolour(Configuration.Default, ColourSpace.Hsb, (120d * channel) + double.RadiansToDegrees(Rotation[channel]), 1d / Scale[channel], 1d).Rgb switch {
                var rgb => new Vector3((float)rgb.R, (float)rgb.G, (float)rgb.B) switch { var row => row * (Multiplier[channel] / Vector3.Sum(row)) },
            };
        (Vector3 red, Vector3 green, Vector3 blue) = (Primary(0), Primary(1), Primary(2));
        Matrix4x4 extension = Matrix4x4.Transpose(new(red.X, red.Y, red.Z, 0f, green.X, green.Y, green.Z, 0f, blue.X, blue.Y, blue.Z, 0f, 0f, 0f, 0f, 1f));
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        return Matrix4x4.Invert(extension, out Matrix4x4 back)
            ? new ViewTransform(linear, [new ColorTransform.Film(this, extension, back)], Some(linear))
            : Fault.Of(ImagingReason.Degenerate, extension);
    }
}
