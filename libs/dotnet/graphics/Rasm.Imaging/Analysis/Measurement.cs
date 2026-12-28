using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Layout;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Measurement {
    public sealed record Reach(
        Picture Reference, float Quantile, Option<ShortSideLength> Window = default,
        Option<PixelExtent> Analysis = default, Option<UnitRect> Interior = default) : Measurement;
    public sealed record ChromaticProfile(Gamut Working, Seq<ChromaticBand> Bands) : Measurement;
    public sealed record Tones(PixelExtent Grid, Gamut Working, float Low, float High) : Measurement;
    public sealed record Luminance(FrameStatistic Statistic, Gamut Working) : Measurement;
    public sealed record Percentiles(float Low, float High, Option<Gamut> Working) : Measurement;
    public sealed record Metering(Color.Metering Meter, Gamut Working) : Measurement;
    public sealed record Scope(Analysis.Scope Kind) : Measurement;
    public sealed record ScopeCells(Analysis.Scope.Grid Kind) : Measurement;
    public sealed record Clipping(LevelRange Levels) : Measurement;
    public sealed record Palette(int Size, Option<Rectangle> Region, Gamut Working) : Measurement;
    public sealed record Lighting(Gamut Working, PixelExtent Analysis, int PaletteSize) : Measurement;
    public sealed record Patches(ChartPlacement Placement, Gamut Working) : Measurement;
    public sealed record Comparison(Picture Reference) : Measurement;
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
