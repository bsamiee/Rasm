using System.Numerics;
using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class Display {
    public static readonly Display Srgb = new("srgb", DisplayDevice.Srgb);
    public static readonly Display DisplayP3 = new("display-p3", DisplayDevice.DisplayP3);
    public static readonly Display Rec1886 = new("rec1886", DisplayDevice.Rec1886);
    public static readonly Display Rec2020 = new("rec2020", DisplayDevice.Rec2020);
    public static readonly Display Rec2100PqHdr = new("rec2100-pq-hdr", DisplayDevice.Rec2100PqHdr);
    public static readonly Display Rec2100PqSdr = new("rec2100-pq-sdr", DisplayDevice.Rec2100PqSdr);
    public static readonly Display Rec2100HlgHdr = new("rec2100-hlg-hdr", DisplayDevice.Rec2100HlgHdr);
    public static readonly Display Rec2100HlgSdr = new("rec2100-hlg-sdr", DisplayDevice.Rec2100HlgSdr);

    public DisplayDevice Device { get; }
}

internal sealed record SceneExposure(float Stops) : IPixelStage<SceneExposure> {
    public static SceneExposure Default { get; } = new(0f);

    public static Fin<Option<PixelPass>> Pass(SceneExposure state, PixelPass input, PassContext context)
        => state.Stops is 0f ? None : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(state.Stops)))));

    public static PassContext Continued(SceneExposure state, float mix, PassContext context)
        => context with { Exposure = context.Exposure + double.Log2(double.Lerp(1d, double.Exp2(state.Stops), mix)) };
}

internal sealed record CurveControls(float PreserveHue, float Purity, Option<Gamut> Basis, Vector3 Inset, Vector3 Rotation) {
    public static CurveControls Default { get; } = new(1f, 0f, None, Vector3.Zero, Vector3.Zero);

    public Fin<ViewTransform> Applied(Gamut working, ToneCurveShape shape) => ViewTransform.Curve(Basis.IfNone(working), shape, PreserveHue, Purity, Inset, Rotation);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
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
    public Fin<ViewTransform> Transform(PassContext context, Display display)
        => Switch<(Gamut Working, DisplayDevice Display), Fin<ViewTransform>>(
            (context.Working, display.Device),
            agXView: static (state, view) => AgXBase.Of(state.Display).View(view.Look),
            agXFalseColor: static (_, view) => AgXBase.FalseColor(view.Look),
            acesOutput: static (state, _) => ViewTransform.Aces(state.Display),
            filmicView: static (_, view) => view.Look.View(),
            filmPrint: static (_, print) => print.Stock.Developed(),
            tonyMcMapface: static (_, _) => ViewTransform.TonyMcMapface(),
            sigmoid: static (state, curve) =>
                ToneCurve.Sigmoid(curve.Contrast, curve.Skew, curve.Black, state.Display.Peak).Bind(shape => curve.Controls.Applied(state.Working, shape)),
            hablePiecewise: static (state, curve) => curve.Controls.Applied(
                state.Working, ToneCurve.Piecewise(curve.ToeStrength, curve.ToeLength, curve.ShoulderAngle, curve.Gamma, curve.ShoulderStrength, curve.ShoulderLength)),
            logarithmic: static (state, curve) =>
                ToneCurve.Drago(curve.Bias, Whitened(curve.White, state.Working), state.Display.Peak).Bind(shape => curve.Controls.Applied(state.Working, shape)),
            photoreceptor: static (state, eye) => ViewTransform.Photoreceptor(state.Working, eye.Intensity, eye.Contrast, eye.LightAdaptation, eye.ChromaticAdaptation),
            reinhard: static (state, _) => ViewTransform.Curve(state.Working, new ToneCurveShape.Reinhard()),
            reinhardExtended: static (state, curve) => ViewTransform.Curve(state.Working, new ToneCurveShape.ReinhardExtended(Whitened(curve.White, state.Working))),
            hable: static (state, curve) => ViewTransform.Curve(
                state.Working, new ToneCurveShape.Hable(curve.A, curve.B, curve.C, curve.D, curve.E, curve.F, Whitened(curve.White, state.Working))),
            pbrNeutral: static (_, _) => ViewTransform.PbrNeutral);

    private static WhiteLevel Whitened(Option<float> stops, Gamut working)
        => stops.Match<WhiteLevel>(Some: static chosen => new WhiteLevel.Fixed(float.Exp2(chosen)), None: () => new WhiteLevel.Measured(FrameStatistic.White, working));

    public sealed record AgXView(Option<AgXLook> Look) : ToneMapping {
        public static AgXView Default { get; } = new(None);
    }

    public sealed record AgXFalseColor(Option<AgXLook> Look) : ToneMapping {
        public static AgXFalseColor Default { get; } = new(None);
    }

    public sealed record AcesOutput : ToneMapping;

    public sealed record FilmicView(FilmicLook Look) : ToneMapping {
        public static FilmicView Default { get; } = new(FilmicLook.MediumContrast);
    }

    public sealed record FilmPrint(FilmStock Stock) : ToneMapping {
        public static FilmPrint Default { get; } = new(FilmStock.Default);
    }

    public sealed record TonyMcMapface : ToneMapping;

    public sealed record Sigmoid(float Contrast, float Skew, float Black, CurveControls Controls) : ToneMapping {
        public static Sigmoid Default { get; } = new(1.5f, 0f, 0.000152f, CurveControls.Default);
    }

    public sealed record HablePiecewise(float ToeStrength, float ToeLength, float ShoulderAngle, float Gamma, float ShoulderStrength, float ShoulderLength, CurveControls Controls) : ToneMapping {
        public static HablePiecewise Default { get; } = new(0.5f, 0.5f, 1f, 1f, 2f, 0.5f, CurveControls.Default);
    }

    public sealed record Logarithmic(float Bias, Option<float> White, CurveControls Controls) : ToneMapping {
        public static Logarithmic Default { get; } = new(0.85f, None, CurveControls.Default);
    }

    public sealed record Photoreceptor(float Intensity, Option<float> Contrast, float LightAdaptation, float ChromaticAdaptation) : ToneMapping {
        public static Photoreceptor Default { get; } = new(0f, None, 0f, 0f);
    }

    public sealed record Reinhard : ToneMapping;

    public sealed record ReinhardExtended(Option<float> White) : ToneMapping {
        public static ReinhardExtended Default { get; } = new(None);
    }

    public sealed record Hable(float A, float B, float C, float D, float E, float F, Option<float> White) : ToneMapping {
        public static Hable Default { get; } = new(0.15f, 0.5f, 0.1f, 0.2f, 0.02f, 0.3f, float.Log2(11.2f));
    }

    public sealed record PbrNeutral : ToneMapping;
}

internal sealed record ImageFormation(ToneMapping View, Display Device) : IPixelStage<ImageFormation> {
    public static ImageFormation Default { get; } = new(ToneMapping.AgXView.Default, Display.Srgb);

    public static Seq<(string Name, Func<ImageFormation, ImageFormation> Look)> Looks { get; } =
        ((Seq<(string Name, ToneMapping View)>)[
            .. AgXLook.Items.Select(static look => (look.Key, new ToneMapping.AgXView(look))),
            .. FilmicLook.Items.Select(static look => (look.Key, new ToneMapping.FilmicView(look))),
            (nameof(FilmStock.Nostalgia), new ToneMapping.FilmPrint(FilmStock.Nostalgia)),
            (nameof(FilmStock.Silver), new ToneMapping.FilmPrint(FilmStock.Silver)),
        ]).Map(static row => ($"{row.View.GetType().Name} {row.Name}", fun((ImageFormation formation) => formation with { View = row.View })));

    public static Fin<Option<PixelPass>> Pass(ImageFormation state, PixelPass input, PassContext context)
        => state.View.Transform(context, state.Device)
            .Map(view => Some<PixelPass>(new PixelPass.Point(input, view.Formed(context.Encoding, state.Device.Device.Encoding))));

    public static PassContext Continued(ImageFormation state, float mix, PassContext context)
        => context with { Display = state.Device.Device, Working = state.Device.Device.Encoding.Gamut, Signal = state.Device.Device.Encoding.Transfer };
}
