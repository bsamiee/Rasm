using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HistogramScale {
    public const int Planes = 4;

    public sealed record Highlights : HistogramScale {
        public int BinsPerStop { get; }
        public int TopStop { get; }

        private Highlights(int binsPerStop, int topStop, Gamut working) : base(binsPerStop * (topStop + 1) + 1, working) => (BinsPerStop, TopStop) = (binsPerStop, topStop);

        public override Seq<float> Ticks => toSeq(Range(1, 4)).Map(static quarter => quarter / 4f) + toSeq(Range(1, TopStop)).Map(static stop => float.Exp2(stop));

        public override float LowerBound(int bin) => bin < BinsPerStop ? (float)bin / BinsPerStop : float.Exp2((float)(bin - BinsPerStop) / BinsPerStop);

        [MethodShape]
        public static Fin<Highlights> Validated(int binsPerStop, int topStop, Gamut working)
            => Fault.Unless(binsPerStop >= 1 && topStop >= 0 && binsPerStop * ((long)topStop + 1) + 1 <= System.Array.MaxLength, ImagingReason.Range, (binsPerStop, topStop))
                .Map(_ => new Highlights(binsPerStop, topStop, working));
    }

    public sealed record Exposure : HistogramScale {
        public LevelRange Stops { get; }

        private Exposure(int bins, LevelRange stops, Gamut working) : base(bins, working) => Stops = stops;

        public override Seq<float> Ticks {
            get {
                int first = (int)float.Ceiling(Stops.Low);
                return toSeq(Enumerable.Range(first, (int)float.Floor(Stops.High) - first + 1)).Map(static stop => RelativeLight(stop));
            }
        }

        public override float LowerBound(int bin) => RelativeLight(double.Lerp(Stops.Low, Stops.High, (double)bin / Bins));

        [MethodShape]
        public static Fin<Exposure> Validated(int bins, LevelRange stops, Gamut working)
            => PixelExtent.Validated(bins, 1).Bind(extent => Fault.Unless(
                    stops.Low < stops.High && float.IsNormal(RelativeLight(stops.Low)) && float.IsFinite(RelativeLight(stops.High)) && float.IsFinite(bins / (stops.High - stops.Low)),
                    ImagingReason.Range, stops)
                .Map(_ => new Exposure(extent.Width, stops, working)));

        private static float RelativeLight(double stops) => (float)(Metering.MiddleGray * double.Exp2(stops));
    }

    public int Bins { get; }
    public Gamut Working { get; }

    public abstract Seq<float> Ticks { get; }

    private HistogramScale(int bins, Gamut working) => (Bins, Working) = (bins, working);

    public abstract float LowerBound(int bin);

    public static Option<double> Cumulative(ReadOnlySpan<float> plane, int bin) {
        using SpanOwner<double> bins = SpanOwner<double>.Allocate(plane.Length);
        TensorPrimitives.ConvertTruncating(plane, bins.Span);
        int end = int.Clamp(bin, -1, plane.Length - 1) + 1;
        double included = TensorPrimitives.Sum(bins.Span[..end]);
        double total = included + TensorPrimitives.Sum(bins.Span[end..]);
        return total is > 0d and < double.PositiveInfinity ? Some(included / total) : None;
    }
}
