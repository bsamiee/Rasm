using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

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
                return toSeq(Enumerable.Range(first, (int)float.Floor(Stops.High) - first + 1)).Map(static stop => Metering.Light(stop));
            }
        }

        public override float LowerBound(int bin) => Metering.Light(double.Lerp(Stops.Low, Stops.High, (double)bin / Bins));

        [MethodShape]
        public static Fin<Exposure> Validated(int bins, LevelRange stops, Gamut working)
            => PixelExtent.Validated(bins, 1).Bind(extent => Fault.Unless(
                    stops.Low < stops.High && float.IsNormal(Metering.Light(stops.Low)) && float.IsFinite(Metering.Light(stops.High)) && float.IsFinite(bins / (stops.High - stops.Low)),
                    ImagingReason.Range, stops)
                .Map(_ => new Exposure(extent.Width, stops, working)));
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

public closed record VideoScope {
    public sealed record Waveform(PixelExtent Plot, Gamut Working) : VideoScope(Plot, planes: 4);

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
