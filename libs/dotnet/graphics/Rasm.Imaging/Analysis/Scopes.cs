using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Bins of light even in stops, above even bins that run up from black to where the stops start")]
public sealed record HistogramScale {
    public const int Planes = 4;

    private readonly float _reference;

    public int Bins { get; }

    [Description("How many of the bins lie below the stops")]
    public int Below { get; }

    [Description("Stops the others cover, over middle gray or over white")]
    public LevelRange Stops { get; }

    public float BinsPerStop { get; }

    private HistogramScale(int bins, int below, LevelRange stops, float binsPerStop, float reference)
        => (Bins, Below, Stops, BinsPerStop, _reference) = (bins, below, stops, binsPerStop, reference);

    public Seq<float> Ticks {
        get {
            int first = (int)float.Ceiling(Stops.Low) + (Below > 0 ? 1 : 0);
            return toSeq(Range(1, Below > 0 ? 4 : 0)).Map(quarter => Light(Stops.Low) * quarter / 4f)
                + toSeq(Enumerable.Range(first, (int)float.Floor(Stops.High) - first + 1)).Map(stop => Light(stop));
        }
    }

    public float LowerBound(int bin)
        => bin < Below ? Light(Stops.Low) * bin / Below : Light(double.Lerp(Stops.Low, Stops.High, (double)(bin - Below) / (Bins - Below)));

    private float Light(double stops) => (float)(_reference * double.Exp2(stops));

    [Description("Even bins from black to white, then so many to each stop above it")]
    [MethodShape]
    public static Fin<HistogramScale> Highlights(int binsPerStop, int topStop)
        => Fault.Unless(binsPerStop >= 1 && topStop >= 0 && binsPerStop * ((long)topStop + 1) + 1 <= System.Array.MaxLength, ImagingReason.Range, (binsPerStop, topStop))
            .Map(_ => new HistogramScale(binsPerStop * (topStop + 1) + 1, binsPerStop, new LevelRange(0f, topStop + 1f / binsPerStop), binsPerStop, 1f));

    [Description("Bins between two stops over middle gray")]
    [MethodShape]
    public static Fin<HistogramScale> Exposure(int bins, LevelRange stops)
        => Fault.Unless(
                bins >= 1 && stops.Low < stops.High && float.IsNormal(Metering.Light(stops.Low)) && float.IsFinite(Metering.Light(stops.High)) && float.IsFinite(bins / (stops.High - stops.Low)),
                ImagingReason.Range, (bins, stops))
            .Map(_ => new HistogramScale(bins, 0, stops, bins / (stops.High - stops.Low), Metering.MiddleGray));

    [Description("Share of the counts in one bin and in those before it, none for a plane without a count")]
    public static Option<double> Cumulative(ReadOnlySpan<uint> plane, int bin) {
        using SpanOwner<double> bins = SpanOwner<double>.Allocate(plane.Length);
        TensorPrimitives.ConvertTruncating(plane, bins.Span);
        int end = int.Clamp(bin, -1, plane.Length - 1) + 1;
        double included = TensorPrimitives.Sum(bins.Span[..end]);
        double total = included + TensorPrimitives.Sum(bins.Span[end..]);
        return total > 0d ? Some(included / total) : None;
    }
}

public closed record VideoScope {
    [Description("Places across the picture and levels up, a plane each for red, green, blue and light")]
    public sealed record Waveform(PixelExtent Plot) : VideoScope(Plot, planes: 4);

    public sealed record Vectorscope : VideoScope {
        public YbrConfiguration Ybr { get; }
        public float Magnification { get; }

        public Matrix4x4 ToYpbpr { get; }

        private Vectorscope(PixelExtent plot, YbrConfiguration ybr, float magnification) : base(plot, planes: 1) {
            Configuration signal = new(ybrConfig: ybr);
            (Ybr, Magnification, ToYpbpr) = (ybr, magnification, Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr));
        }

        public float Reach => 0.5f / Magnification;

        [MethodShape]
        public static Fin<Vectorscope> Validated(PixelExtent plot, YbrConfiguration ybr, float magnification)
            => Fault.Unless(magnification is > 0f and <= float.MaxValue, ImagingReason.Range, magnification).Map(_ => new Vectorscope(plot, ybr, magnification));
    }

    public sealed record Chromaticity(PixelExtent Plot, ColorEncoding Signal) : VideoScope(Plot, planes: 1);

    public PixelExtent Plot { get; init; }
    public int Planes { get; }

    private VideoScope(PixelExtent plot, int planes) => (Plot, Planes) = (plot, planes);
}
