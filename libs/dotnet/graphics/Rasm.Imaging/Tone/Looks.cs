using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Grade;
using TinyEXR;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class AgXLook {
    public static readonly AgXLook Punchy = new("punchy", [
        .. (GradingTone.Neutral(GradingStyle.Log) with { Shadows = new GradingRgbmsw(0.2f, 0.2f, 0.2f, 0.35f, 0.4f, 0.3f) }).Graded(GradingStyle.Log).ToSeq(),
        new ColorTransform.Cdl(CdlStyle.FwdNoClamp, Vector3.One, Vector3.Zero, new Vector3(1.0912f), 1f)]);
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
        => [new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new Vector3(contrast), new Vector3(0.4f * (1f - contrast)), Vector3.One, saturation)];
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
