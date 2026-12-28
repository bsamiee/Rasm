using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing.Properties;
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
        .. (ToneZones.Neutral(GradingStyle.Log) with { Shadows = new() { Red = 0.2f, Green = 0.2f, Blue = 0.2f, Master = 0.35f, Start = 0.4f, Width = 0.3f } }).Graded(GradingStyle.Log).ToSeq(),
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

    internal Fin<ViewTransform> View()
        => (ViewTables.Lattice("filmic_desat_33.cube"), _table.Traverse(ViewTables.Curve).As()).Apply(static (desaturation, curve) => new ViewTransform(LutSpace.Filmic.Encoding, [
            LutSpace.Filmic.Into,
            new ColorTransform.Cube(desaturation),
            new ColorTransform.Range(Some((0f, 0f)), Some((0.66f, 1f)), Clamps: false),
            .. curve.Map<ColorTransform>(static table => new ColorTransform.ChannelCurve(table)).ToSeq(),
        ], curve.Map(static _ => DisplayDevice.Srgb.Encoding))).As();
}

[Description("What a picture is shown or was graded on. A display of its own peak, black or gamut starts from a named one")]
public sealed record DisplayDevice(ColorEncoding Encoding, Luminance Peak, Gamut LimitingGamut) : INamedValues<DisplayDevice> {
    public static DisplayDevice Srgb { get; } = Of(ColorEncoding.Srgb);
    public static DisplayDevice DisplayP3 { get; } = Of(new(Gamut.DisplayP3, Transfer.Gamma.Srgb));
    public static DisplayDevice Rec1886 { get; } = Of(new(Gamut.StandardRgb, Transfer.Gamma.Rec1886));
    public static DisplayDevice Rec2020 { get; } = Of(new(Gamut.Rec2020, Transfer.Gamma.Rec1886), Gamut.DisplayP3);
    public static DisplayDevice Rec2100PqHdr { get; } = Of(new(Gamut.Rec2020, Transfer.Pq.High));
    public static DisplayDevice Rec2100PqSdr { get; } = Of(new(Gamut.Rec2020, Transfer.Pq.Standard), Gamut.StandardRgb);
    public static DisplayDevice Rec2100HlgHdr { get; } = Of(new(Gamut.Rec2020, Transfer.Hlg.High));
    public static DisplayDevice Rec2100HlgSdr { get; } = Of(new(Gamut.Rec2020, Transfer.Hlg.Standard), Gamut.StandardRgb);
    public static DisplayDevice Default => Srgb;

    private readonly Option<Luminance> _black;

    [Description("Darkest it shows")]
    public Luminance Black { get => _black.IfNone(() => Luminance.FromNits(Encoding.Transfer.Range.MinLuminance)); init => _black = value; }

    [Description("Times brighter than white in a standard picture it goes")]
    public float Headroom => (float)(Peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance);

    public static Seq<(string Name, DisplayDevice Value)> NamedValues { get; } = [
        ("sRGB", Srgb), ("Display P3", DisplayP3), ("Rec. 1886", Rec1886), ("Rec. 2020", Rec2020),
        ("Rec. 2100 PQ", Rec2100PqHdr), ("Rec. 2100 PQ, SDR", Rec2100PqSdr), ("Rec. 2100 HLG", Rec2100HlgHdr), ("Rec. 2100 HLG, SDR", Rec2100HlgSdr),
    ];

    static Option<string> INamedValues<DisplayDevice>.Described(DisplayDevice value)
        => NamedValues.Exists(named => named.Value == value) ? None : Some(value.Encoding.Gamut.Configuration.Rgb.Name);

    public static DisplayDevice Of(ColorEncoding encoding, Option<Gamut> limitingGamut = default)
        => new(encoding, Luminance.FromNits(encoding.Transfer.Range.MaxLuminance), limitingGamut.IfNone(encoding.Gamut));

    [Description("The signal of a display a picture was graded on as this display's own, its light kept and what lies past this peak rolled off by BT.2390")]
    public ColorTransform From(DisplayDevice mastered, float black = 0f, float kneeOffset = 0.5f)
        => ColorTransform.Of([
            mastered.Encoding.To(Encoding),
            .. mastered.Peak > Peak || black is not 0f
                ? Seq(Encoding.Decode, new ColorTransform.Eetf(mastered.Peak, Peak, Luminance.FromNits(Encoding.Transfer.Range.WhiteLuminance), black, kneeOffset), Encoding.Encode) : [],
        ]);
}

[Description("A picture made from scene light, as the steps between two encodings. ToneMapping gives one for a display")]
public sealed record ViewTransform(ColorEncoding Scene, Seq<ColorTransform> Steps, Option<ColorEncoding> Signal) {
    // --- [FORMATION]

    public ColorTransform Formed(ColorEncoding source, ColorEncoding target) => ColorTransform.Of([source.To(Scene), .. Steps, .. Signal.Map(signal => signal.To(target)).ToSeq()]);

    public Picture Legend(ColorEncoding working, float low, float high, PixelExtent samples)
        => new Picture.Transformed(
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

    internal static ColorTransform AgXGreyscale { get; } =
        new ColorTransform.Affine(Gamut.Columns(static rgb => new Vector3(Vector3.Dot(new(0.2589235355689848f, 0.6104985346066525f, 0.13057792982436284f), rgb))));

    internal static Fin<LutSpace> AgXLog() => ViewTables.Lattice("luminance_compensation_bt2020.cube").Map(LutSpace.AgX);

    internal static Fin<ViewTransform> AgX(DisplayDevice device, Option<AgXLook> look) {
        Fin<(string Name, ColorEncoding Signal)> output = (device.Encoding.Transfer is Transfer.Pq or Transfer.Hlg, device.Encoding.Gamut) switch {
            (true, _) when device.Peak > DisplayDevice.Srgb.Peak => Transfer.Hlg.Of(new(DynamicRange.Standard.WhiteLuminance, DynamicRange.High.MaxLuminance, DynamicRange.High.MinLuminance))
                .Map(static transfer => (Name: "AgX_Rec2100-HLG_p3_lim.cube", Signal: new ColorEncoding(Gamut.Rec2020, transfer))),
            (false, var gamut) when gamut == Gamut.Rec2020 => ("AgX_Base_Rec2020.cube", DisplayDevice.Rec2020.Encoding),
            (var absolute, var gamut) when absolute || gamut == Gamut.DisplayP3 => ("AgX_Base_P3.cube", new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Rec1886)),
            _ => ("AgX_Base_sRGB.cube", DisplayDevice.Rec1886.Encoding),
        };
        ColorEncoding scene = ColorEncoding.Linear(Gamut.EGamut);
        return output.Bind(display => (AgXLog(), ViewTables.Table((display.Name, LutFormat.Cube))).Apply((space, table) => new ViewTransform(
            scene, [.. look.Map(held => space.Around(scene, ColorTransform.Of(held.Steps))).ToSeq(), LutSpace.Filmic.Into, table], Some(display.Signal))).As());
    }

    internal static Fin<ViewTransform> AgXFalseColor(Option<AgXLook> look)
        => (AgX(DisplayDevice.Rec2020, look), ViewTables.Curve("AgX_False_Color.spi1d")).Apply(static (view, key) => view with {
            Steps = [
                .. view.Steps, DisplayDevice.Rec1886.Encoding.Transfer.Decode, AgXGreyscale,
                new ColorTransform.Exponent(ExponentStyle.Basic, new Vector3(2.5f), Inverted: true), new ColorTransform.ChannelCurve(key),
            ],
            Signal = Some(DisplayDevice.Rec1886.Encoding),
        }).As();

    internal static Fin<ViewTransform> TonyMcMapface()
        => from table in ViewTables.Table(("tony_mc_mapface.dds", LutFormat.DirectDrawSurface))
           let shaper = LutSpace.Rational(Gamut.StandardRgb)
           select new ViewTransform(shaper.Encoding, [shaper.Into, table], Some(shaper.Encoding));

    // --- [CURVES]

    public static ViewTransform PbrNeutral { get; } = Of(ColorEncoding.Linear(Gamut.StandardRgb), new ColorTransform.FixedFunction(FixedFunctionStyle.PbrNeutral));

    public static ViewTransform AcesFitted { get; } = Of(ColorEncoding.Linear(Gamut.StandardRgb), new ColorTransform.FixedFunction(FixedFunctionStyle.AcesFitted));

    internal static Fin<ViewTransform> Aces(DisplayDevice device)
        => Fault.Unless(device.Peak.Nits.ToDouble() is >= 100d and <= 10_000d, ImagingReason.Range, device.Peak).Map(_ => new ViewTransform(
            ColorEncoding.Linear(Gamut.Acescg), [new ColorTransform.Aces(device.Peak, device.LimitingGamut)], Some(ColorEncoding.Linear(device.LimitingGamut))));

    public static Fin<ViewTransform> Curve(Gamut working, ToneCurveShape shape, Option<CurveControls> controls = default) {
        CurveControls held = controls.IfNone(new CurveControls());
        ColorEncoding linear = ColorEncoding.Linear(held.Basis.IfNone(working));
        return from valid in shape.Validated()
               from shares in Fault.Unless(held.PreserveHue is >= 0f and <= 1f && held.Purity is >= 0f and <= 1f, ImagingReason.Range, (held.PreserveHue, held.Purity))
               from rendering in linear.Gamut.Inset(held.Inset, held.Rotation)
               let restored = held.Purity * held.Inset
               from recovery in restored == held.Inset ? rendering : linear.Gamut.Inset(restored, held.Rotation)
               select Of(linear, (linear with { Gamut = rendering }).To(linear), new ColorTransform.ToneCurve(shape, held.PreserveHue, rendering), linear.To(linear with { Gamut = recovery }));
    }

    internal static ViewTransform Photoreceptor(Gamut working, float intensity, Option<float> contrast, float light, float chromatic)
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
