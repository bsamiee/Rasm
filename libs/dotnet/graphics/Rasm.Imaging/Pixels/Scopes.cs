using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Tone;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Wacton.Unicolour;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LevelRange(float Low, float High);

public closed record Scope {
    private Scope(int planes) => Planes = planes;

    public int Planes { get; }

    public sealed record Histogram : Scope {
        private Histogram(int binsPerStop, int topStop, Gamut working) : base(planes: 4) => (BinsPerStop, TopStop, Working) = (binsPerStop, topStop, working);

        public int BinsPerStop { get; }
        public int TopStop { get; }
        public Gamut Working { get; }

        public int Bins => BinsPerStop * (TopStop + 1) + 1;

        [MethodShape]
        public static Fin<Histogram> Validated(int binsPerStop, int topStop, Gamut working)
            => Fault.Unless(binsPerStop >= 1 && topStop >= 0 && binsPerStop * ((long)topStop + 1) + 1 <= System.Array.MaxLength, ImagingReason.Range, (binsPerStop, topStop))
                .Map(_ => new Histogram(binsPerStop, topStop, working));

        public Seq<float> Ticks => toSeq(Range(1, 4)).Map(static quarter => quarter / 4f) + toSeq(Range(1, TopStop)).Map(static stop => float.Exp2(stop));

        public float LowerBound(int bin) => bin < BinsPerStop ? (float)bin / BinsPerStop : float.Exp2((float)(bin - BinsPerStop) / BinsPerStop);

        public static Option<double> Cumulative(ReadOnlySpan<float> plane, int bin) {
            using SpanOwner<double> bins = SpanOwner<double>.Allocate(plane.Length);
            TensorPrimitives.ConvertTruncating(plane, bins.Span);
            int end = int.Clamp(bin, -1, plane.Length - 1) + 1;
            double included = TensorPrimitives.Sum(bins.Span[..end]);
            double total = included + TensorPrimitives.Sum(bins.Span[end..]);
            return total is > 0d and < double.PositiveInfinity ? Some(included / total) : None;
        }
    }

    public sealed record Waveform(PixelExtent Plot, Gamut Working) : Scope(planes: 4);

    public sealed record Vectorscope : Scope {
        private Vectorscope(PixelExtent plot, YbrConfiguration ybr, float magnification) : base(planes: 1) {
            Configuration signal = new(ybrConfig: ybr);
            (Plot, Ybr, Magnification, ToYpbpr) = (plot, ybr, magnification, Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr));
        }

        public PixelExtent Plot { get; }
        public YbrConfiguration Ybr { get; }
        public float Magnification { get; }

        public Matrix4x4 ToYpbpr { get; }

        public float Reach => 0.5f / Magnification;

        [MethodShape]
        public static Fin<Vectorscope> Validated(PixelExtent plot, YbrConfiguration ybr, float magnification)
            => Fault.Unless(magnification is > 0f and <= float.MaxValue, ImagingReason.Range, magnification).Map(_ => new Vectorscope(plot, ybr, magnification));
    }

    public sealed record Chromaticity(PixelExtent Plot, ColorEncoding Signal) : Scope(planes: 1);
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
    public sealed record Clipped(ImmutableArray<int> Below, ImmutableArray<int> Above) : MeasuredValue;
    public sealed record Palette(Seq<PaletteEntry> Entries) : MeasuredValue;

    public sealed record Lighting(
        Vector3 KeyColor, Vector3 FillColor, Vector3 AmbientColor, float Ratio, float Range, float MeteredExposure, float MeanLuminance,
        Vector2 Direction, float Hardness, float Split, bool Backlit, Seq<PaletteEntry> Clusters) : MeasuredValue;

    public sealed record Patches(ChartSamples Samples) : MeasuredValue;
    public sealed record Comparison(double Psnr, Option<double> Nrmse, PixelFrame Difference) : MeasuredValue;
    public sealed record Cct(Wacton.Unicolour.Temperature Value) : MeasuredValue;
}
