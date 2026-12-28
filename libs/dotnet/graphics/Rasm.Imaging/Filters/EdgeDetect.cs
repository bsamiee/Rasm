using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Canny;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    public EdgeRendering Rendering { get; init; } = new EdgeRendering.Lines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }
    [Range(0d, 1d)]
    public float LowThreshold { get; init; } = new ImageFilter.Canny().Low;
    [Range(0d, 1d)]
    public float HighThreshold { get; init; } = new ImageFilter.Canny().High;
    [Range(0, ImageFilter.Canny.MostHysteresisPasses)]
    public Option<int> HysteresisPasses { get; init; }
    public bool Perceptual { get; init; }

    public static EdgeDetect Default { get; } = new();

    public EffectNeeds Needs
        => Rendering is EdgeRendering.Lines lines
            ? lines.Width.Filter(static width => (float)width.Value > 0f).Map(static width => width.Needs).IfNone(EffectNeeds.None)
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Rendering switch {
            EdgeRendering.Magnitude => Some<EffectResult>(input.Recolored(Detected(input, context))),
            EdgeRendering.Lines lines when lines.Fill.IsNone && lines.Width.ForAll(static width => (float)width.Value is 0f) => Option<EffectResult>.None,
            EdgeRendering.Lines lines =>
                from width in lines.Width.Traverse(value => context.Varied(input, value)).As()
                let ink = context.Encoded(lines.Line)
                let fill = lines.Fill.Map(context.Encoded)
                from tone in lines.Toned(input, context, fill, ink, Softening)
                let strength = Operator == EdgeOperator.Canny && lines.WidthByStrength > 0f
                    ? Some(EdgeOperator.Sobel.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Canvas)))
                    : None
                select Some<EffectResult>(new EffectResult.Layer(new Picture.Filtered(
                    Detected(input, context),
                    new ImageFilter.Lines(lines.Threshold, width.IfNone(static () => new VaryingNumber(0f)), ink, fill.IfNone(ink),
                        fill.IsSome ? 1f : 0f, lines.WidthByStrength, strength) { Underlay = tone }))),
        };

    private Picture Detected(Picture input, EffectContext context)
        => Operator.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Canvas),
            new ImageFilter.Canny(LowThreshold, HighThreshold, Softening.Map(size => (float)size.Pixels(context.Canvas)), HysteresisPasses, Perceptual));
}

public closed record EdgeRendering {
    public sealed record Magnitude : EdgeRendering;

    public sealed record Lines(float Threshold = 0.1f) : EdgeRendering, IDomains<Lines> {
        public static Seq<DomainRule<Lines>> Domains { get; } = [
            DomainRule.Of(static (Lines state) => state.Threshold, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
        ];

        public Unicolour Line { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
        public Option<Unicolour> Fill { get; init; }
        [Description("How far image luminance blends the fill toward the line color")]
        [Range(0d, 1d)]
        public float ToneStrength { get; init; }
        [Description("Gaussian sigma for the fill tone. Leave unset to follow edge softening")]
        public Option<ShortSideLength> ToneSoftening { get; init; }
        [Range(0d, 1d)]
        public float WidthByStrength { get; init; }
        public Option<Varying<ShortSideLength>> Width { get; init; } = Some<Varying<ShortSideLength>>(ShortSideLength.Create(PixelExtent.Reference.Share(1d)));

        internal Fin<Option<Picture>> Toned(Picture input, EffectContext context, Option<SignalLight> fill, SignalLight ink, Option<ShortSideLength> softening)
            => ToneStrength is 0f || fill.IsNone ? Option<Picture>.None
                : Fault.Unless(ToneStrength is >= 0f and <= 1f, ImagingReason.Range, ToneStrength).Map(_ => fill.Map<Picture>(paper => {
                    Picture luminance = new Picture.Positional(new Picture.Point(input.Straight, context.Signal.Decode),
                        new PositionalOperation.EdgeSource(new EdgeSource.Luma(context.Working)));
                    Picture bounded = new Picture.Point(luminance, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
                    double sigma = (ToneSoftening || softening).Pixels(context.Canvas);
                    Picture field = sigma is 0d ? bounded : new Picture.Filtered(bounded, new ImageFilter.Gaussian(sigma, WrapMode.Mirror));
                    Vector3 start = paper.Linear.AsVector3();
                    Vector3 span = ToneStrength * (ink.Linear.AsVector3() - start);
                    return new Picture.Point(field, ColorTransform.Of([
                        new ColorTransform.Affine(Gamut.Columns(rgb => rgb.X * span) with { Translation = start }), paper.Encoding,
                    ]));
                }));
    }
}

[SmartEnum<string>]
public sealed partial class EdgeChannel {
    public static readonly EdgeChannel Luma = new("luma", static gamut => new EdgeSource.Luma(gamut));
    public static readonly EdgeChannel Color = new("color", static _ => new EdgeSource.Color());
    public static readonly EdgeChannel Hue = new("hue", static _ => new EdgeSource.Hue());
    public static readonly EdgeChannel Saturation = new("saturation", static _ => new EdgeSource.Saturation());
    public static readonly EdgeChannel Value = new("value", static _ => new EdgeSource.Value());
    public static readonly EdgeChannel Alpha = new("alpha", static _ => new EdgeSource.Alpha());

    [UseDelegateFromConstructor]
    public partial EdgeSource Plane(Gamut gamut);
}
