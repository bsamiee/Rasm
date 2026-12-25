using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveControls(
    [property: Range(0f, 1f)] float PreserveHue = 1f,
    [property: Range(0f, 1f)] float Purity = 0f,
    Option<Gamut> Basis = default,
    Vector3 Inset = default,
    Vector3 Rotation = default) : IDomains<CurveControls> {
    public static Seq<DomainRule<CurveControls>> Domains { get; } = [
        DomainRule.Of((CurveControls state) => state.Basis, static _ => Gamut.Known),
        .. Seq<(Expression<Func<CurveControls, Vector3>> Member, Scale Limit)>(
                (state => state.Inset, Scale.Free.Within(0d, 0.9d)),
                (state => state.Rotation, Scale.Free.Within(-0.785d, 0.785d)))
            .Bind(static row => DomainRule.Each(row.Member, _ => row.Limit, channel => channel.X, channel => channel.Y, channel => channel.Z)),
    ];

    public Fin<ViewTransform> Applied(Gamut working, ToneCurveShape shape) => ViewTransform.Curve(Basis.IfNone(working), shape, PreserveHue, Purity, Inset, Rotation);
}

public closed record ToneMapping {
    [Display(Name = "AgX")]
    public sealed record AgXView(Option<AgXLook> Look = default) : ToneMapping, IDomains<AgXView> {
        public static Seq<DomainRule<AgXView>> Domains { get; } = [DomainRule.Of(static (AgXView state) => state.Look, static _ => toSeq(AgXLook.Items))];
    }

    [Display(Name = "AgX False Color")]
    public sealed record AgXFalseColor(Option<AgXLook> Look = default) : ToneMapping, IDomains<AgXFalseColor> {
        public static Seq<DomainRule<AgXFalseColor>> Domains { get; } = [DomainRule.Of(static (AgXFalseColor state) => state.Look, static _ => toSeq(AgXLook.Items))];
    }

    [Display(Name = "ACES Output")]
    public sealed record AcesOutput : ToneMapping;

    [Display(Name = "ACES Fitted")]
    public sealed record AcesFitted : ToneMapping;

    [Display(Name = "Filmic")]
    public sealed record FilmicView(FilmicLook Look) : ToneMapping {
        public static FilmicView Default { get; } = new(FilmicLook.MediumContrast);
    }

    public sealed record FilmPrint(FilmProcess Process) : ToneMapping, IDomains<FilmPrint> {
        public static Seq<DomainRule<FilmPrint>> Domains { get; } = [
            DomainRule.Of(static (FilmPrint state) => state.Process, static state => Seq(FilmProcess.Default, FilmProcess.Nostalgia, FilmProcess.Silver, FilmProcess.Slide,
                FilmProcess.Tungsten, FilmProcess.RemovedBacking, FilmProcess.BleachBypass, state.Process).Distinct()),
        ];

        public static FilmPrint Default { get; } = new(FilmProcess.Default);
    }

    [Display(Name = "Tony McMapface")]
    public sealed record TonyMcMapface : ToneMapping;

    public sealed record Sigmoid(
        [property: Range(0.1f, 4f)] float Contrast,
        [property: Range(-1f, 1f)] float Skew,
        [property: Description("Scene light that maps to black")][property: Range(0f, 0.01f)] float Black,
        CurveControls Controls) : ToneMapping {
        public static Sigmoid Default { get; } = new(1.5f, 0f, 0.000152f, new CurveControls());
    }

    [Display(Name = "Display Peak")]
    public sealed record DisplayPeak(
        [property: Description("Stops shown for each stop of scene light at middle gray")][property: Range(0.1f, 4f)] float Contrast,
        CurveControls Controls) : ToneMapping {
        public static DisplayPeak Default { get; } = new(1.2f, new CurveControls(PreserveHue: 0.4f));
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

    public sealed record Reinhard : ToneMapping;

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

    [Display(Name = "PBR Neutral")]
    public sealed record PbrNeutral : ToneMapping;

    public Fin<ViewTransform> Transform(Gamut working, DisplayDevice display)
        => this switch {
            AgXView { Look: var look } => AgXBase.Of(display).View(look),
            AgXFalseColor { Look: var look } => AgXBase.FalseColor(look),
            AcesOutput => ViewTransform.Aces(display),
            AcesFitted => ViewTransform.AcesFitted,
            FilmicView { Look: var look } => look.View(),
            FilmPrint { Process: var process } => process.Developed(),
            TonyMcMapface => ViewTransform.TonyMcMapface(),
            Sigmoid curve => ToneCurveShape.Fitted(curve.Contrast, curve.Skew, curve.Black, display.Peak).Bind(shape => curve.Controls.Applied(working, shape)),
            DisplayPeak curve => curve.Controls.Applied(working, new ToneCurveShape.Peak(curve.Contrast, Metering.MiddleGray,
                (float)(display.Peak.Nits.ToDouble() / DisplayDevice.Srgb.Peak.Nits.ToDouble()))),
            HablePiecewise curve => curve.Controls.Applied(
                working, ToneCurveShape.Piecewise(curve.ToeStrength, curve.ToeLength, curve.ShoulderAngle, curve.Gamma, curve.ShoulderStrength, curve.ShoulderLength)),
            Logarithmic curve => ToneCurveShape.Biased(curve.Bias, Whitened(curve.White, working), display.Peak).Bind(shape => curve.Controls.Applied(working, shape)),
            Photoreceptor eye => ViewTransform.Photoreceptor(working, eye.Intensity, eye.Contrast, eye.LightAdaptation, eye.ChromaticAdaptation),
            Reinhard => ViewTransform.Curve(working, new ToneCurveShape.Reinhard()),
            ReinhardExtended curve => ViewTransform.Curve(working, new ToneCurveShape.ReinhardExtended(Whitened(curve.White, working))),
            Hable curve => ViewTransform.Curve(working, new ToneCurveShape.Hable(curve.A, curve.B, curve.C, curve.D, curve.E, curve.F, Whitened(curve.White, working))),
            PbrNeutral => ViewTransform.PbrNeutral,
        };

    public AgXFalseColor FalseColored()
        => new(this switch {
            AgXView { Look: var look } => look,
            AgXFalseColor { Look: var look } => look,
            AcesOutput or AcesFitted or FilmicView or FilmPrint or TonyMcMapface or Sigmoid or DisplayPeak or HablePiecewise
                or Logarithmic or Photoreceptor or Reinhard or ReinhardExtended or Hable or PbrNeutral
                => Option<AgXLook>.None,
        });

    private static WhiteLevel Whitened(Option<float> stops, Gamut working)
        => stops.Map<WhiteLevel>(static chosen => new WhiteLevel.Fixed(float.Exp2(chosen))).IfNone(() => new WhiteLevel.Measured(FrameStatistic.White, working));
}

public sealed record ImageFormation(ToneMapping View, Option<DisplayDevice> Device = default) : IEffect<ImageFormation>, IDomains<ImageFormation> {
    public static ImageFormation Default { get; } = new(new ToneMapping.AgXView());

    public static Seq<DomainRule<ImageFormation>> Domains { get; } =
        [DomainRule.Of(static (ImageFormation state) => state.Device, static _ => DisplayDevice.Items)];

    public static Seq<EffectLook<ImageFormation>> Looks { get; } = [
        .. AgXLook.Items.Select(static look => new EffectLook<ImageFormation>($"AgX {look.Key}", new ImageFormation(new ToneMapping.AgXView(look)))),
        .. FilmicLook.Items.Select(static look => new EffectLook<ImageFormation>($"Filmic {look.Key}", new ImageFormation(new ToneMapping.FilmicView(look)))),
        new("Film Print Nostalgia", new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Nostalgia))),
        new("Film Slide", new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Slide))),
        new("Film Bleach Bypass", new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.BleachBypass))),
        new("Film Print Silver", new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Silver))),
    ];

    public DisplayDevice Shown(DisplayDevice display) => Device.IfNone(display);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        DisplayDevice device = Shown(context.Display);
        return context.Formed
            ? EffectResult.Graded(input, context.Encoding.To(device.Encoding))
            : View.Transform(context.Working, device).Map(view => EffectResult.Graded(input, view.Formed(context.Encoding, device.Encoding)));
    }

    public EffectContext After(float mix, EffectContext context) => context.Shown(Shown(context.Display));
}

public sealed record OutputDither(Dither Method, [property: Range(0f, 2f)] float Amount = 1f) : IEffect<OutputDither>, IDomains<OutputDither> {
    public static Seq<DomainRule<OutputDither>> Domains { get; } = [
        DomainRule.Of(static (OutputDither state) => state.Amount, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0d, 2d)) }),
    ];

    public static OutputDither Default { get; } = new(Dither.BlueNoise);

    [Description("0 keeps the mean light of every level, 1 gives every level noise of equal strength")]
    public float Evenness { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Refreshed => Amount is not 0f && Method.Pattern.Match(Left: static map => map is not ThresholdMap.Rounding, Right: static _ => false);

    public EffectNeeds Needs => Refreshed ? Clock.Reseeding : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Map(EffectResult (levels) => new PixelPass.Quantized(input, new QuantizationScheme.Uniform(
            levels, Method, Amount, Refreshed ? Clock.At(context).Period : 0u) { Encoding = context.Signal, Evenness = Evenness }));
}
