using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Scope {
    public closed record Histogram : Scope {
        public sealed record Highlights : Histogram {
            public int BinsPerStop { get; }
            public int TopStop { get; }

            internal Highlights(int binsPerStop, int topStop, Gamut working) : base(binsPerStop * (topStop + 1) + 1, working) => (BinsPerStop, TopStop) = (binsPerStop, topStop);

            public override Seq<float> Ticks => toSeq(Range(1, 4)).Map(static quarter => quarter / 4f) + toSeq(Range(1, TopStop)).Map(static stop => float.Exp2(stop));

            public override float LowerBound(int bin) => bin < BinsPerStop ? (float)bin / BinsPerStop : float.Exp2((float)(bin - BinsPerStop) / BinsPerStop);
        }

        public sealed record Exposure : Histogram {
            public LevelRange Stops { get; }

            internal Exposure(int bins, LevelRange stops, Gamut working) : base(bins, working) => Stops = stops;

            public override Seq<float> Ticks {
                get {
                    int first = (int)float.Ceiling(Stops.Low);
                    return toSeq(Enumerable.Range(first, (int)float.Floor(Stops.High) - first + 1)).Map(static stop => RelativeLight(stop));
                }
            }

            public override float LowerBound(int bin) => RelativeLight(double.Lerp(Stops.Low, Stops.High, (double)bin / Bins));
        }

        public int Bins { get; }
        public Gamut Working { get; }

        public abstract Seq<float> Ticks { get; }

        private Histogram(int bins, Gamut working) : base(planes: 4) => (Bins, Working) = (bins, working);

        [MethodShape]
        public static Fin<Histogram> Validated(int binsPerStop, int topStop, Gamut working)
            => Fault.Unless(binsPerStop >= 1 && topStop >= 0 && binsPerStop * ((long)topStop + 1) + 1 <= System.Array.MaxLength, ImagingReason.Range, (binsPerStop, topStop))
                .Map<Histogram>(_ => new Highlights(binsPerStop, topStop, working));

        public static Fin<Histogram> Validated(int bins, float low, float high, Gamut working)
            => PixelExtent.Validated(bins, 1).Bind(extent => Fault.Unless(
                    low < high && float.IsNormal(RelativeLight(low)) && float.IsFinite(RelativeLight(high)) && float.IsFinite(bins / (high - low)),
                    ImagingReason.Range, (low, high))
                .Map<Histogram>(_ => new Exposure(extent.Width, new LevelRange(low, high), working)));

        public abstract float LowerBound(int bin);

        private static float RelativeLight(double stops) => (float)(Metering.MiddleGray * double.Exp2(stops));

        public static Option<double> Cumulative(ReadOnlySpan<float> plane, int bin) {
            using SpanOwner<double> bins = SpanOwner<double>.Allocate(plane.Length);
            TensorPrimitives.ConvertTruncating(plane, bins.Span);
            int end = int.Clamp(bin, -1, plane.Length - 1) + 1;
            double included = TensorPrimitives.Sum(bins.Span[..end]);
            double total = included + TensorPrimitives.Sum(bins.Span[end..]);
            return total is > 0d and < double.PositiveInfinity ? Some(included / total) : None;
        }
    }

    public closed record Grid : Scope {
        public PixelExtent Plot { get; init; }

        private protected Grid(PixelExtent plot, int planes) : base(planes) => Plot = plot;
    }

    public sealed record Waveform(PixelExtent Plot, Gamut Working) : Grid(Plot, planes: 4);

    public sealed record Vectorscope : Grid {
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

    public sealed record Chromaticity(PixelExtent Plot, ColorEncoding Signal) : Grid(Plot, planes: 1);

    public int Planes { get; }

    private Scope(int planes) => Planes = planes;
}

public closed record ChromaticWeight {
    public sealed record Uniform : ChromaticWeight;
    public sealed record Powered(float LumaPower, float ChromaPower, float Floor = 0f) : ChromaticWeight;
    public sealed record LinearLuma(float Offset, float Slope) : ChromaticWeight;
}

public sealed record ChromaticBand(UnitRect Region, ChromaticWeight Weight);
