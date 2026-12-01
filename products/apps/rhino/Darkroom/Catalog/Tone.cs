using System.Numerics;
using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using TinyEXR;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class AgXLook {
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

    private static Seq<ColorTransform> Contrasted(float contrast, float saturation) =>
        [new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new Vector3(contrast), new Vector3(0.4f * (1f - contrast)), Vector3.One, saturation)];
}

[SmartEnum<string>]
internal sealed partial class FilmicLook {
    public static readonly FilmicLook VeryHighContrast = new("very-high-contrast", Some("filmic_to_1.20_1-00.spi1d"));
    public static readonly FilmicLook HighContrast = new("high-contrast", Some("filmic_to_0.99_1-0075.spi1d"));
    public static readonly FilmicLook MediumHighContrast = new("medium-high-contrast", Some("filmic_to_0-85_1-011.spi1d"));
    public static readonly FilmicLook MediumContrast = new("medium-contrast", Some("filmic_to_0-70_1-03.spi1d"));
    public static readonly FilmicLook MediumLowContrast = new("medium-low-contrast", Some("filmic_to_0-60_1-04.spi1d"));
    public static readonly FilmicLook LowContrast = new("low-contrast", Some("filmic_to_0-48_1-09.spi1d"));
    public static readonly FilmicLook VeryLowContrast = new("very-low-contrast", Some("filmic_to_0-35_1-30.spi1d"));
    public static readonly FilmicLook Log = new("log", None);

    private readonly Option<string> resource;

    public Option<Lut1D> Curve => resource.Map(FormationTables.Curve);
}

[SmartEnum]
internal sealed partial class AgXBase {
    private static readonly DynamicRange Rec2100HlgRange = new(DynamicRange.Standard.WhiteLuminance, DynamicRange.High.MaxLuminance, DynamicRange.High.MinLuminance);

    public static readonly AgXBase Rec1886 = new("AgX_Base_sRGB.cube", new ColorEncoding(Gamut.StandardRgb, Transfer.Gamma.Rec1886));
    public static readonly AgXBase DisplayP3 = new("AgX_Base_P3.cube", new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Rec1886));
    public static readonly AgXBase Rec2020 = new("AgX_Base_Rec2020.cube", new ColorEncoding(Gamut.Rec2020, Transfer.Gamma.Rec1886));
    public static readonly AgXBase Rec2100Hlg = new("AgX_Rec2100-HLG_p3_lim.cube", new ColorEncoding(Gamut.Rec2020, Transfer.Hlg.Of(Rec2100HlgRange).ThrowIfFail()));

    private readonly string resource;

    public ColorEncoding Signal { get; }

    public ColorTransform Table => new ColorTransform.Cube(FormationTables.Lattice(resource), LutInterpolation.Tetrahedral);
}

[SmartEnum<string>]
internal sealed partial class Display {
    public static readonly Display Srgb = new("srgb", DisplayDevice.Srgb, AgXBase.Rec1886);
    public static readonly Display DisplayP3 = new("display-p3", DisplayDevice.DisplayP3, AgXBase.DisplayP3);
    public static readonly Display Rec1886 = new("rec1886", DisplayDevice.Rec1886, AgXBase.Rec1886);
    public static readonly Display Rec2020 = new("rec2020", DisplayDevice.Rec2020, AgXBase.Rec2020);
    public static readonly Display Rec2100PqHdr = new("rec2100-pq-hdr", DisplayDevice.Rec2100PqHdr, AgXBase.Rec2100Hlg);
    public static readonly Display Rec2100PqSdr = new("rec2100-pq-sdr", DisplayDevice.Rec2100PqSdr, AgXBase.DisplayP3);
    public static readonly Display Rec2100HlgHdr = new("rec2100-hlg-hdr", DisplayDevice.Rec2100HlgHdr, AgXBase.Rec2100Hlg);
    public static readonly Display Rec2100HlgSdr = new("rec2100-hlg-sdr", DisplayDevice.Rec2100HlgSdr, AgXBase.DisplayP3);

    public DisplayDevice Device { get; }
    public AgXBase AgX { get; }
}

internal sealed record SceneExposure(float Stops) : IPixelStage<SceneExposure> {
    public static SceneExposure Default { get; } = new(0f);

    public static Fin<Option<PixelPass>> Pass(SceneExposure state, PixelPass input, PassContext context) =>
        state.Stops is 0f ? None : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(state.Stops)))));

    public static PassContext Continued(SceneExposure state, float mix, PassContext context) =>
        context with { Exposure = context.Exposure + double.Log2(double.Lerp(1d, double.Exp2(state.Stops), mix)) };
}

internal sealed record CurveControls(float PreserveHue, float Purity, Option<Gamut> Basis, Vector3 Inset, Vector3 Rotation) {
    public static CurveControls Default { get; } = new(1f, 0f, None, Vector3.Zero, Vector3.Zero);

    public Fin<ViewTransform> Applied(Gamut working, ToneCurveShape shape) => ViewTransform.Curve(Basis.IfNone(working), shape, PreserveHue, Purity, Inset, Rotation);
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(AgXView), nameof(AgXView))]
[JsonDerivedType(typeof(AgXFalseColor), nameof(AgXFalseColor))]
[JsonDerivedType(typeof(AcesOutput), nameof(AcesOutput))]
[JsonDerivedType(typeof(FilmicView), nameof(FilmicView))]
[JsonDerivedType(typeof(FilmPrint), nameof(FilmPrint))]
[JsonDerivedType(typeof(TonyMcMapface), nameof(TonyMcMapface))]
[JsonDerivedType(typeof(Sigmoid), nameof(Sigmoid))]
[JsonDerivedType(typeof(HablePiecewise), nameof(HablePiecewise))]
[JsonDerivedType(typeof(Logarithmic), nameof(Logarithmic))]
[JsonDerivedType(typeof(Photoreceptor), nameof(Photoreceptor))]
[JsonDerivedType(typeof(Reinhard), nameof(Reinhard))]
[JsonDerivedType(typeof(ReinhardExtended), nameof(ReinhardExtended))]
[JsonDerivedType(typeof(Hable), nameof(Hable))]
[JsonDerivedType(typeof(PbrNeutral), nameof(PbrNeutral))]
internal abstract partial record ToneMapping {
    public abstract Fin<ViewTransform> Transform(PassContext context, Display display);

    private static WhiteLevel Whitened(Option<float> stops, Gamut working) =>
        stops.Match<WhiteLevel>(Some: chosen => new WhiteLevel.Fixed(float.Exp2(chosen)), None: () => new WhiteLevel.Measured(FrameStatistic.White, working));

    public sealed record AgXView(Option<AgXLook> Look) : ToneMapping {
        public static AgXView Default { get; } = new(None);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ViewTransform.AgX(FormationTables.AgXLog, Look.ToSeq().Bind(static look => look.Steps), display.AgX.Table, display.AgX.Signal);
    }

    public sealed record AgXFalseColor(Option<AgXLook> Look) : ToneMapping {
        public static AgXFalseColor Default { get; } = new(None);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ViewTransform.FalseColor(FormationTables.AgXLog, Look.ToSeq().Bind(static look => look.Steps), AgXBase.Rec2020.Table, FormationTables.Curve("AgX_False_Color.spi1d"));
    }

    public sealed record AcesOutput : ToneMapping {
        public static AcesOutput Default { get; } = new();

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => ViewTransform.Aces(display.Device);
    }

    public sealed record FilmicView(FilmicLook Look) : ToneMapping {
        public static FilmicView Default { get; } = new(FilmicLook.MediumContrast);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => ViewTransform.Filmic(FormationTables.Lattice("filmic_desat_33.cube"), Look.Curve);
    }

    public sealed record FilmPrint(FilmStock Stock) : ToneMapping {
        public static FilmPrint Default { get; } = new(FilmStock.Default);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => Stock.Developed();
    }

    public sealed record TonyMcMapface : ToneMapping {
        public static TonyMcMapface Default { get; } = new();

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ViewTransform.Lattice(LutSpace.Rational(Gamut.StandardRgb), FormationTables.Table(("tony_mc_mapface.dds", LutFormat.DirectDrawSurface)), new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));
    }

    public sealed record Sigmoid(float Contrast, float Skew, float Black, CurveControls Controls) : ToneMapping {
        public static Sigmoid Default { get; } = new(1.5f, 0f, 0.000152f, CurveControls.Default);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ToneCurve.Sigmoid(Contrast, Skew, Black, display.Device.Peak).Bind(shape => Controls.Applied(context.Working, shape));
    }

    public sealed record HablePiecewise(float ToeStrength, float ToeLength, float ShoulderAngle, float Gamma, float ShoulderStrength, float ShoulderLength, CurveControls Controls) : ToneMapping {
        public static HablePiecewise Default { get; } = new(0.5f, 0.5f, 1f, 1f, 2f, 0.5f, CurveControls.Default);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            Controls.Applied(context.Working, ToneCurve.Piecewise(ToeStrength, ToeLength, ShoulderAngle, Gamma, ShoulderStrength, ShoulderLength));
    }

    public sealed record Logarithmic(float Bias, Option<float> White, CurveControls Controls) : ToneMapping {
        public static Logarithmic Default { get; } = new(0.85f, None, CurveControls.Default);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ToneCurve.Drago(Bias, Whitened(White, context.Working), display.Device.Peak).Bind(shape => Controls.Applied(context.Working, shape));
    }

    public sealed record Photoreceptor(float Intensity, Option<float> Contrast, float LightAdaptation, float ChromaticAdaptation) : ToneMapping {
        public static Photoreceptor Default { get; } = new(0f, None, 0f, 0f);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ViewTransform.Photoreceptor(context.Working, Intensity, Contrast, LightAdaptation, ChromaticAdaptation);
    }

    public sealed record Reinhard : ToneMapping {
        public static Reinhard Default { get; } = new();

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => ViewTransform.Curve(context.Working, new ToneCurveShape.Reinhard());
    }

    public sealed record ReinhardExtended(Option<float> White) : ToneMapping {
        public static ReinhardExtended Default { get; } = new(None);

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => ViewTransform.Curve(context.Working, new ToneCurveShape.ReinhardExtended(Whitened(White, context.Working)));
    }

    public sealed record Hable(float A, float B, float C, float D, float E, float F, Option<float> White) : ToneMapping {
        public static Hable Default { get; } = new(0.15f, 0.5f, 0.1f, 0.2f, 0.02f, 0.3f, float.Log2(11.2f));

        public override Fin<ViewTransform> Transform(PassContext context, Display display) =>
            ViewTransform.Curve(context.Working, new ToneCurveShape.Hable(A, B, C, D, E, F, Whitened(White, context.Working)));
    }

    public sealed record PbrNeutral : ToneMapping {
        public static PbrNeutral Default { get; } = new();

        public override Fin<ViewTransform> Transform(PassContext context, Display display) => ViewTransform.PbrNeutral;
    }
}

internal sealed record ImageFormation(ToneMapping View, Display Device) : IPixelStage<ImageFormation> {
    public static ImageFormation Default { get; } = new(ToneMapping.AgXView.Default, Display.Srgb);

    public static Seq<(string Name, Func<ImageFormation, ImageFormation> Look)> Looks { get; } =
        toSeq(AgXLook.Items).Map(static look => Viewed($"{nameof(ToneMapping.AgXView)} {look}", new ToneMapping.AgXView(look)))
        + toSeq(FilmicLook.Items).Map(static look => Viewed($"{nameof(ToneMapping.FilmicView)} {look}", new ToneMapping.FilmicView(look)))
        + Seq(Viewed($"{nameof(ToneMapping.FilmPrint)} {nameof(FilmStock.Nostalgia)}", new ToneMapping.FilmPrint(FilmStock.Nostalgia)),
            Viewed($"{nameof(ToneMapping.FilmPrint)} {nameof(FilmStock.Silver)}", new ToneMapping.FilmPrint(FilmStock.Silver)));

    public static Fin<Option<PixelPass>> Pass(ImageFormation state, PixelPass input, PassContext context) =>
        state.View.Transform(context, state.Device)
            .Map(view => Some<PixelPass>(new PixelPass.Point(input, view.Formed(new ColorEncoding(context.Working, context.Signal), state.Device.Device.Encoding))));

    public static PassContext Continued(ImageFormation state, float mix, PassContext context) =>
        context with { Display = state.Device.Device, Working = state.Device.Device.Encoding.Gamut, Signal = state.Device.Device.Encoding.Transfer };

    private static (string Name, Func<ImageFormation, ImageFormation> Look) Viewed(string name, ToneMapping view) => (name, formation => formation with { View = view });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FormationTables {
    public static Func<(string Resource, LutFormat Format), ColorTransform> Table { get; } = memoUnsafe(static ((string Resource, LutFormat Format) source) =>
        Embedded(source.Resource).Bind(stream => {
            using Stream owned = stream;
            using MemoryStream bytes = new();
            owned.CopyTo(bytes);
            return source.Format.Decode(bytes.ToArray());
        }).ThrowIfFail());

    public static Func<string, Lut3D> Lattice { get; } = memoUnsafe(static (string resource) =>
        Embedded(resource).Map(static stream => {
            using StreamReader reader = new(stream);
            return Lut3D.ParseCube(reader.ReadToEnd());
        }).ThrowIfFail());

    public static LutSpace AgXLog { get; } = LutSpace.AgX(Lattice("luminance_compensation_bt2020.cube"));

    public static Func<string, Lut1D> Curve { get; } = memoUnsafe(static (string resource) =>
        Embedded(resource).Bind(static stream => {
            using StreamReader reader = new(stream);
            return LutFormat.ParseSpi1d(reader.ReadToEnd());
        }).ThrowIfFail());

    private static Fin<Stream> Embedded(string resource) =>
        Optional(typeof(FormationTables).Assembly.GetManifestResourceStream(resource)).ToFin(Fault.Of(DarkroomReason.Missing, resource));
}
