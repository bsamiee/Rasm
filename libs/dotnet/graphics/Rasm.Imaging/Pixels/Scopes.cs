using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Wacton.Unicolour;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LevelRange(float Low, float High);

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

public closed record Measurement {
    public sealed record Reach(
        PixelPass Reference, float Quantile, Option<ShortSideLength> Window = default,
        Option<PixelExtent> Analysis = default, Option<UnitRect> Interior = default) : Measurement;
    public sealed record ChromaticProfile(Gamut Working, Seq<ChromaticBand> Bands) : Measurement;
    public sealed record Tones(PixelExtent Grid, Gamut Working, float Low, float High) : Measurement;
    public sealed record Luminance(FrameStatistic Statistic, Gamut Working) : Measurement;
    public sealed record Percentiles(float Low, float High, Option<Gamut> Working) : Measurement;
    public sealed record Metering(Tone.Metering Meter, Gamut Working) : Measurement;
    public sealed record Scope(Pixels.Scope Kind) : Measurement;
    public sealed record ScopeCells(Pixels.Scope.Grid Kind) : Measurement;
    public sealed record Clipping(LevelRange Levels) : Measurement;
    public sealed record Palette(int Size, Option<Rectangle> Region, Gamut Working) : Measurement;
    public sealed record Lighting(Gamut Working, PixelExtent Analysis, int PaletteSize) : Measurement;
    public sealed record Patches(ChartPlacement Placement, Gamut Working) : Measurement;
    public sealed record Comparison(PixelPass Reference) : Measurement;
    public sealed record Temperature(Gamut Working, Option<Rectangle> Region) : Measurement;
}

public closed record MeasuredValue {
    public sealed record Reach(UnitPoint Place, float Quantile, float Peak, float Mean) : MeasuredValue;
    public sealed record ChromaticProfile(float MeanChroma, Seq<Vector3> Bands) : MeasuredValue;
    public sealed record Tones(ToneField.Grid Grid) : MeasuredValue;
    public sealed record Statistic(Vector4 Value) : MeasuredValue;
    public sealed record Levels(float Low, float High) : MeasuredValue;
    public sealed record Stops(float Value) : MeasuredValue;
    public sealed record Counts(Seq<ReadOnlyMemory2D<float>> Planes) : MeasuredValue;
    public sealed record ScopeCells(PixelExtent Plot, ReadOnlyMemory2D<Vector4> Cells) : MeasuredValue;
    public sealed record Histogram(Seq<ReadOnlyMemory<uint>> Planes) : MeasuredValue;
    public sealed record Clipped(ImmutableArray<int> Below, ImmutableArray<int> Above) : MeasuredValue {
        public int Eligible { get; init; }
        public int BelowAny { get; init; }
        public int AboveAny { get; init; }
    }
    public sealed record Palette(Seq<PaletteEntry> Entries) : MeasuredValue;

    public sealed record Lighting(
        Vector3 KeyColor, Vector3 FillColor, Vector3 AmbientColor, float Ratio, float Range, float MeteredExposure, float MeanLuminance,
        Vector2 Direction, float Hardness, float Split, bool Backlit, Seq<PaletteEntry> Clusters) : MeasuredValue;

    public sealed record Patches(ChartSamples Samples) : MeasuredValue;
    public sealed record Comparison(double Psnr, Option<double> Nrmse, PixelFrame Difference) : MeasuredValue;
    public sealed record Cct(Wacton.Unicolour.Temperature Value) : MeasuredValue;
}
