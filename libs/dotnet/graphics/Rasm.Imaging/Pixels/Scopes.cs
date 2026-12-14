using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Tone;
using Wacton.Unicolour;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LevelRange(float Low, float High);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Scope {
    private Scope(int planes) => Planes = planes;

    public int Planes { get; }

    public sealed record Histogram : Scope {
        private Histogram(int binsPerStop, int topStop, Gamut working) : base(planes: 4) => (BinsPerStop, TopStop, Working) = (binsPerStop, topStop, working);

        public int BinsPerStop { get; }
        public int TopStop { get; }
        public Gamut Working { get; }

        public int Bins => (BinsPerStop * (TopStop + 1)) + 1;

        public static Fin<Histogram> Validated(int binsPerStop, int topStop, Gamut working)
            => Fault.Unless(binsPerStop >= 1 && topStop >= 0 && (binsPerStop * ((long)topStop + 1)) + 1 <= System.Array.MaxLength, ImagingReason.Range, (binsPerStop, topStop))
                .Map(_ => new Histogram(binsPerStop, topStop, working));

        public Seq<float> Ticks => toSeq(Range(1, 4)).Map(static quarter => quarter / 4f) + toSeq(Range(1, TopStop)).Map(static stop => float.Exp2(stop));

        public float LowerBound(int bin) => bin < BinsPerStop ? (float)bin / BinsPerStop : float.Exp2((float)(bin - BinsPerStop) / BinsPerStop);

        public static Option<double> Cumulative(ReadOnlySpan<float> plane, int bin) {
            using SpanOwner<double> bins = SpanOwner<double>.Allocate(plane.Length);
            TensorPrimitives.ConvertTruncating(plane, bins.Span);
            return TensorPrimitives.Sum<double>(bins.Span) is > 0d and var covered ? Some(TensorPrimitives.Sum<double>(bins.Span[..(bin + 1)]) / covered) : None;
        }
    }

    public sealed record Waveform(PixelExtent Plot, Gamut Working) : Scope(planes: 4);

    public sealed record Vectorscope : Scope {
        private Vectorscope(PixelExtent plot, YbrConfiguration ybr, float magnification) : base(planes: 1) => (Plot, Ybr, Magnification, ToYpbpr) = (
            plot, ybr, magnification, new Configuration(ybrConfig: ybr) switch { var signal => Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr) });

        public PixelExtent Plot { get; }
        public YbrConfiguration Ybr { get; }
        public float Magnification { get; }

        public Matrix4x4 ToYpbpr { get; }

        public float Reach => 0.5f / Magnification;

        public static Fin<Vectorscope> Validated(PixelExtent plot, YbrConfiguration ybr, float magnification)
            => Fault.Unless(magnification is > 0f and <= float.MaxValue, ImagingReason.Range, magnification).Map(_ => new Vectorscope(plot, ybr, magnification));
    }

    public sealed record Chromaticity(PixelExtent Plot, ColorEncoding Signal) : Scope(planes: 1);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Measurement {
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

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record MeasuredValue {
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
