using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Kirsch;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    public EdgeRendering Rendering { get; init; } = new EdgeRendering.Lines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }

    public static EdgeDetect Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Rendering.Rendered(input, Operator.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Extent)), context);
}

public closed record EdgeRendering {
    public sealed record Magnitude : EdgeRendering;

    public sealed record Lines(float Threshold = 0.1f) : EdgeRendering {
        public Unicolour Line { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
        public Option<Unicolour> Fill { get; init; }
        public Option<ShortSideLength> Width { get; init; } = Some(ShortSideLength.Of(1d, PixelExtent.Reference));
        public BlendingMode Mode { get; init; } = BlendingMode.Normal;
    }

    public Option<PixelPass> Rendered(PixelPass input, PixelPass edges, EffectContext context)
        => this switch {
            Magnitude => Some(input.Recolored(edges)),
            Lines { Width.IsNone: true, Fill.IsNone: true } => Option<PixelPass>.None,
            Lines lines => Some(Contours.Lines(
                input, edges, lines.Threshold, (float)lines.Width.Pixels(context.Extent), context.Encoded(lines.Line), context.Encoded(lines.Fill.IfNone(lines.Line)),
                lines.Fill.Map(static _ => 1f).IfNone(0f), lines.Mode)),
        };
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
