using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;

namespace Rasm.Imaging.Color.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ToneCurveShape {
    public sealed record Sigmoid(float White, float Offset, float Exponent, float Skew) : ToneCurveShape {
        [Description("Light middle gray is shown at")] public float ShownGray { get; init; } = Metering.MiddleGray;
    }

    public sealed record Segmented(Vector2 Toe, float Shoulder, float End, float Top, float Gamma, float White) : ToneCurveShape;

    public sealed record Drago(float Bias, WhiteLevel White, float Scale) : ToneCurveShape;

    public sealed record Reinhard(WhiteLevel White) : ToneCurveShape {
        [Description("Never reaches white")] public static Reinhard Unbounded { get; } = new(float.PositiveInfinity);
    }

    public sealed record Hable(float A, float B, float C, float D, float E, float F, WhiteLevel White) : ToneCurveShape;

    internal Seq<FrameStatistic> Statistics
        => this switch {
            Drago drago => drago.White.Statistics,
            Reinhard reinhard => reinhard.White.Statistics,
            Hable hable => hable.White.Statistics,
            Sigmoid or Segmented => [],
        };

    internal Fin<Unit> Validated()
        => Fault.Unless(this switch {
            Sigmoid curve => curve.White is > Metering.MiddleGray and < float.PositiveInfinity
                && curve.Offset is >= 0f and < float.PositiveInfinity && Positive(curve.Exponent) && Positive(curve.Skew) && curve.ShownGray is > 0f && curve.ShownGray < curve.White,
            Segmented curve => curve.Toe.X is >= 0f && curve.Toe.Y is >= 0f && curve.Toe.X < curve.Shoulder
                && curve.Shoulder < curve.End && Positive(curve.End) && Positive(curve.Gamma) && Positive(curve.White)
                && Positive(curve.Top) && curve.Top > curve.Toe.Y + curve.Shoulder - curve.Toe.X,
            Drago curve => curve.Bias is > 0f and <= 1f && Positive(curve.Scale) && ValidWhite(curve.White),
            Reinhard curve => curve.White is not float white || white > 0f,
            Hable curve => curve.A is >= 0f and < float.PositiveInfinity && curve.B is >= 0f and < float.PositiveInfinity
                && float.IsFinite(curve.C) && curve.D is >= 0f and < float.PositiveInfinity
                && float.IsFinite(curve.E / curve.F) && Positive(curve.F) && ValidWhite(curve.White),
        }, ImagingReason.Range, this);

    private static bool ValidWhite(WhiteLevel level) => level is not float white || Positive(white);

    private static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;
}

public sealed record CurveControls(
    [property: Range(0f, 1f)] float PreserveHue = 1f,
    [property: Range(0f, 1f)] float Purity = 0f,
    Option<Gamut> Basis = default,
    [property: Range(0d, 0.9d)] Vector3 Inset = default,
    [property: Range(-0.785d, 0.785d)] Vector3 Rotation = default) : IDomains<CurveControls> {
    public static Seq<DomainRule<CurveControls>> Domains { get; } = [DomainRule.Of(static (CurveControls state) => state.Basis, static _ => Gamut.Known)];
}

[Description("How scene light becomes a picture. A view that takes no settings stands here by its name")]
public closed record ToneMapping {
    [Display(Name = "ACES Output")]
    public static ToneMapping AcesOutput { get; } = new Fixed(nameof(AcesOutput), static (_, display) => ViewTransform.Aces(display));
    [Display(Name = "ACES Fitted")]
    public static ToneMapping AcesFitted { get; } = new Fixed(nameof(AcesFitted), static (_, _) => ViewTransform.AcesFitted);
    [Display(Name = "Tony McMapface")]
    public static ToneMapping TonyMcMapface { get; } = new Fixed(nameof(TonyMcMapface), static (_, _) => ViewTransform.TonyMcMapface());
    public static ToneMapping Reinhard { get; } = new Fixed(nameof(Reinhard), static (working, _) => ViewTransform.Curve(working, ToneCurveShape.Reinhard.Unbounded));
    [Display(Name = "PBR Neutral")]
    public static ToneMapping PbrNeutral { get; } = new Fixed(nameof(PbrNeutral), static (_, _) => ViewTransform.PbrNeutral);

    private sealed record Fixed(string Name, Func<Gamut, DisplayDevice, Fin<ViewTransform>> Formed) : ToneMapping;

    [Display(Name = "AgX")]
    public sealed record AgXView(Option<AgXLook> Look = default) : ToneMapping, IDomains<AgXView> {
        public static Seq<DomainRule<AgXView>> Domains { get; } = [DomainRule.Of(static (AgXView state) => state.Look, static _ => toSeq(AgXLook.Items))];
    }

    [Display(Name = "AgX False Color")]
    public sealed record AgXFalseColor(Option<AgXLook> Look = default) : ToneMapping, IDomains<AgXFalseColor> {
        public static Seq<DomainRule<AgXFalseColor>> Domains { get; } = [DomainRule.Of(static (AgXFalseColor state) => state.Look, static _ => toSeq(AgXLook.Items))];
    }

    [Display(Name = "Filmic")]
    public sealed record FilmicView(FilmicLook Look) : ToneMapping {
        public static FilmicView Default { get; } = new(FilmicLook.MediumContrast);
    }

    public sealed record FilmPrint(FilmProcess Process) : ToneMapping {
        public static FilmPrint Default { get; } = new(FilmProcess.Default);
    }

    public sealed record Sigmoid(
        [property: Range(0.1f, 4f)] float Contrast,
        [property: Range(-1f, 1f)] float Skew,
        [property: Description("Scene light that maps to black")][property: Range(0f, 0.01f)] float Black,
        CurveControls Controls) : ToneMapping {
        public static Sigmoid Default { get; } = new(1.5f, 0f, 0.000152f, new CurveControls());

        internal ToneCurveShape Shape(double headroom) {
            double paperPower = double.Pow(5d, -Skew);
            double grayResponse = double.Pow(Metering.MiddleGray / headroom, 1d / paperPower);
            double blackResponse = double.Pow(Black / headroom, 1d / paperPower);
            double slope = Contrast * (1d - Metering.MiddleGray) / (1d - grayResponse);
            double filmPower = slope / paperPower;
            double delta = Black is 0f ? 0d
                : double.Log(Metering.MiddleGray / Black) / slope + (SpecialFunctions.Log1p(-blackResponse) - SpecialFunctions.Log1p(-grayResponse)) / filmPower;
            double filmFog = Black is 0f ? 0d : Metering.MiddleGray / SpecialFunctions.Expm1(delta);
            return new ToneCurveShape.Sigmoid((float)headroom, (float)filmFog, (float)filmPower, (float)paperPower);
        }
    }

    [Display(Name = "Display Peak"), Description("Keeps middle gray and the contrast around it whatever the peak of the display")]
    public sealed record DisplayPeak(
        [property: Description("Stops shown for each stop of scene light at middle gray")][property: Range(0.1f, 4f)] float Contrast,
        CurveControls Controls) : ToneMapping {
        public static DisplayPeak Default { get; } = new(1.2f, new CurveControls(PreserveHue: 0.4f));

        [Description("Light middle gray is shown at")][Range(0.01f, 0.9f), Usual(0.1d, 0.3d)] public float ShownGray { get; init; } = Metering.MiddleGray;
    }

    public sealed record HablePiecewise(
        [property: Range(0f, 1f)] float ToeStrength,
        [property: Range(0f, 1f)] float ToeLength,
        [property: Range(0f, 1f)] float ShoulderAngle,
        [property: Range(0.1f, 4f)] float Gamma,
        [property: Description("Stops above white the shoulder reaches")][property: Range(0f, 10f)] float ShoulderStrength,
        [property: Range(0.00001f, 1f)] float ShoulderLength,
        CurveControls Controls) : ToneMapping {
        public static HablePiecewise Default { get; } = new(0.5f, 0.5f, 1f, 1f, 2f, 0.5f, new CurveControls());

        internal ToneCurveShape Shape() {
            double toeX = 0.5d * double.Pow(double.Clamp(ToeLength, 0d, 1d), 2.2d);
            double toeY = (1d - double.Clamp(ToeStrength, 0d, 1d)) * toeX;
            double shoulderX = toeX + (1d - double.Clamp(ShoulderLength, 1e-5d, 1d - 1e-5d)) * (1d - toeY);
            double stops = double.Max(ShoulderStrength, 0d);
            double white = toeX - toeY + double.Exp2(stops);
            double overshoot = double.Clamp(ShoulderAngle, 0d, 1d) * stops;
            return new ToneCurveShape.Segmented(new Vector2((float)toeX, (float)toeY), (float)shoulderX, (float)(white * (1d + 2d * overshoot)), (float)(1d + 0.5d * overshoot), Gamma, (float)white);
        }
    }

    public sealed record Logarithmic(
        [property: Range(0d, 1d, MinimumIsExclusive = true)] float Bias,
        [property: Range(0f, 16f)] Option<float> White,
        CurveControls Controls) : ToneMapping {
        public static Logarithmic Default { get; } = new(0.85f, None, new CurveControls());
    }

    public sealed record Photoreceptor(
        [property: Range(-8f, 8f)] float Intensity = 0f,
        [property: Range(0.3f, 1f)] Option<float> Contrast = default,
        [property: Range(0f, 1f)] float LightAdaptation = 0f,
        [property: Range(0f, 1f)] float ChromaticAdaptation = 0f) : ToneMapping;

    public sealed record ReinhardExtended([property: Range(0f, 16f)] Option<float> White = default) : ToneMapping;

    public sealed record Hable(
        [property: Range(0f, 1f)] float A,
        [property: Range(0f, 1f)] float B,
        [property: Range(0f, 1f)] float C,
        [property: Range(0f, 1f)] float D,
        [property: Range(0f, 1f)] float E,
        [property: Range(0f, 1f)] float F,
        [property: Range(0f, 16f)] Option<float> White) : ToneMapping {
        public static Hable Default { get; } = new(0.15f, 0.5f, 0.1f, 0.2f, 0.02f, 0.3f, float.Log2(11.2f));
    }

    public Fin<ViewTransform> Transform(Gamut working, DisplayDevice display)
        => this switch {
            AgXView { Look: var look } => ViewTransform.AgX(display, look),
            AgXFalseColor { Look: var look } => ViewTransform.AgXFalseColor(look),
            FilmicView { Look: var look } => look.View(),
            FilmPrint { Process: var process } => process.Developed(),
            Sigmoid curve => ViewTransform.Curve(working, curve.Shape(display.Headroom), curve.Controls),
            DisplayPeak curve => ViewTransform.Curve(working, new ToneCurveShape.Sigmoid(
                display.Headroom, 0f, curve.Contrast * display.Headroom / (display.Headroom - curve.ShownGray), 1f) { ShownGray = curve.ShownGray }, curve.Controls),
            HablePiecewise curve => ViewTransform.Curve(working, curve.Shape(), curve.Controls),
            Logarithmic curve => ViewTransform.Curve(working, new ToneCurveShape.Drago(curve.Bias, Whitened(curve.White), display.Headroom), curve.Controls),
            Photoreceptor eye => ViewTransform.Photoreceptor(working, eye.Intensity, eye.Contrast, eye.LightAdaptation, eye.ChromaticAdaptation),
            ReinhardExtended curve => ViewTransform.Curve(working, new ToneCurveShape.Reinhard(Whitened(curve.White))),
            Hable curve => ViewTransform.Curve(working, new ToneCurveShape.Hable(curve.A, curve.B, curve.C, curve.D, curve.E, curve.F, Whitened(curve.White))),
            Fixed view => view.Formed(working, display),
        };

    public AgXFalseColor FalseColored()
        => new(this switch {
            AgXView { Look: var look } => look,
            AgXFalseColor { Look: var look } => look,
            FilmicView or FilmPrint or Sigmoid or DisplayPeak or HablePiecewise or Logarithmic or Photoreceptor or ReinhardExtended or Hable or Fixed => Option<AgXLook>.None,
        });

    private static WhiteLevel Whitened(Option<float> stops) => stops.Map<WhiteLevel>(static chosen => float.Exp2(chosen)).IfNone(static () => FrameStatistic.White);
}

public sealed record ImageFormation(ToneMapping View, Option<DisplayDevice> Device = default) : IEffect<ImageFormation> {
    public static ImageFormation Default { get; } = new(new ToneMapping.AgXView());

    public static Seq<EffectLook<ImageFormation>> Looks { get; } = [
        .. AgXLook.Items.Select(static look => new EffectLook<ImageFormation>($"AgX {look.Key}", new ImageFormation(new ToneMapping.AgXView(look)))),
        .. FilmicLook.Items.Select(static look => new EffectLook<ImageFormation>($"Filmic {look.Key}", new ImageFormation(new ToneMapping.FilmicView(look)))),
        .. FilmProcess.Presets.Map(static preset => new EffectLook<ImageFormation>($"Film Print {preset.Title}", new ImageFormation(new ToneMapping.FilmPrint(preset.Value)))),
    ];

    public DisplayDevice Shown(DisplayDevice display) => Device.IfNone(display);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        DisplayDevice device = Shown(context.Display);
        return context.DisplayReferred
            ? EffectResult.Graded(input, device.From(context.Display with { Encoding = context.Encoding }))
            : View.Transform(context.Working, device).Map(view => EffectResult.Graded(input, view.Formed(context.Encoding, device.Encoding)));
    }

    public EffectContext After(float mix, EffectContext context) => context.Shown(Shown(context.Display));
}
