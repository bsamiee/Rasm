using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Tone;
using Wacton.Unicolour;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TracePlane {
    public static readonly TracePlane Red = new(0, Vector3.UnitX);
    public static readonly TracePlane Green = new(1, Vector3.UnitY);
    public static readonly TracePlane Blue = new(2, Vector3.UnitZ);
    public static readonly TracePlane Luma = new(3, Vector3.One);

    public int Channel { get; }
    public Vector3 Color { get; }

    public ReadOnlyMemory2D<float> Plane(ReadOnlyMemory2D<float> reading) =>
        (reading.Height / Items.Count) switch { var height => reading.Slice(Channel * height, 0, height, reading.Width) };
}

public sealed record LevelRange(float Low, float High);

public sealed record FrameComparison(double Psnr, Option<double> Nrmse, PixelFrame Difference);

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Scope {
    public sealed record Histogram(int BinsPerStop, int TopStop, Vector3 Luminance) : Scope {
        public int Bins => (BinsPerStop * (TopStop + 1)) + 1;

        public Seq<float> Ticks => toSeq(Range(1, 4)).Map(static quarter => quarter / 4f) + toSeq(Range(1, TopStop)).Map(static stop => float.Exp2(stop));

        public float LowerBound(int bin) => bin < BinsPerStop ? (float)bin / BinsPerStop : float.Exp2((float)(bin - BinsPerStop) / BinsPerStop);

        public static Option<double> Cumulative(ReadOnlySpan<float> plane, int bin) =>
            TensorPrimitives.Sum(plane) is > 0f and var covered ? Some((double)TensorPrimitives.Sum(plane[..(bin + 1)]) / covered) : None;
    }

    public sealed record Waveform(PixelExtent Plot, Vector3 Luminance) : Scope;

    public sealed record Vectorscope(PixelExtent Plot, Matrix4x4 ToYpbpr, float Magnification) : Scope {
        public float Reach => 0.5f / Magnification;
    }

    public sealed record Chromaticity(PixelExtent Plot, Matrix4x4 ToXyz, Transfer Encoding) : Scope;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Measurement {
    public sealed record Luminance(FrameStatistic Statistic, Vector3 Weights) : Measurement;
    public sealed record Percentiles(float Low, float High, Option<Vector3> Weights) : Measurement;
    public sealed record Metering(Tone.Metering Meter, Vector3 Weights) : Measurement;
    public sealed record Scope(Pixels.Scope Kind) : Measurement;
    public sealed record Clipping(LevelRange Levels) : Measurement;
    public sealed record Range(Vector3 Weights) : Measurement;
    public sealed record Palette(int Size, Option<Rectangle> Region) : Measurement;
    public sealed record Lighting(Gamut Gamut, PixelExtent Analysis, int PaletteSize) : Measurement;
    public sealed record Patches(ChartPlacement Placement, Gamut Gamut) : Measurement;
    public sealed record Comparison(PixelPass Reference) : Measurement;
    public sealed record Temperature(Gamut Gamut, Option<Rectangle> Region) : Measurement;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record MeasuredValue {
    public sealed record Statistic(Vector4 Value) : MeasuredValue;
    public sealed record Levels(float Low, float High) : MeasuredValue;
    public sealed record Stops(float Value) : MeasuredValue;
    public sealed record Counts(ReadOnlyMemory2D<float> Plane) : MeasuredValue;
    public sealed record Clipped(ImmutableArray<int> Below, ImmutableArray<int> Above) : MeasuredValue;
    public sealed record Palette(Seq<PaletteEntry> Entries) : MeasuredValue;

    public sealed record Lighting(
        Vector3 KeyColor, Vector3 FillColor, Vector3 AmbientColor, float Ratio, float Range, float MeteredExposure, float MeanLuminance,
        Vector2 Direction, float Hardness, float Split, bool Backlit, Seq<PaletteEntry> Palette) : MeasuredValue;

    public sealed record Patches(ChartSamples Samples) : MeasuredValue;
    public sealed record Comparison(FrameComparison Result) : MeasuredValue;
    public sealed record Cct(Temperature Value) : MeasuredValue;
}
