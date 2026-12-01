using System.Numerics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new("depth");
    public static readonly GuideRole Normal = new("normal");
    public static readonly GuideRole Albedo = new("albedo");
    public static readonly GuideRole ObjectId = new("object-id");
    public static readonly GuideRole MaterialId = new("material-id");
}

[SmartEnum<int>]
public sealed partial class ChannelSource {
    public static readonly ChannelSource InputRed = new(0);
    public static readonly ChannelSource InputGreen = new(1);
    public static readonly ChannelSource InputBlue = new(2);
    public static readonly ChannelSource InputAlpha = new(3);
    public static readonly ChannelSource SourceRed = new(4);
    public static readonly ChannelSource SourceGreen = new(5);
    public static readonly ChannelSource SourceBlue = new(6);
    public static readonly ChannelSource SourceAlpha = new(7);
    public static readonly ChannelSource Zero = new(8);
    public static readonly ChannelSource One = new(9);
}

public sealed record WarpSample(CoordinateMap Map, Vector4 Gains);

public sealed record Compositing(BlendingMode Mode, float Opacity, Seq<Mask> Masks, PixelAlphaCompositionMode Alpha);

public abstract record PixelKernel {
    public abstract string Entry { get; }
    public abstract Assembly Library { get; }
    public abstract ReadOnlyMemory<byte> Parameters { get; }
}

public sealed record PixelKernel<TParameters>(TParameters Values) : PixelKernel where TParameters : unmanaged {
    public override string Entry => JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(TParameters).Name);
    public override Assembly Library => typeof(TParameters).Assembly;
    public override ReadOnlyMemory<byte> Parameters {
        get {
            TParameters values = Values;
            return MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray();
        }
    }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;
    public sealed record File(string Path, Option<string> Layer) : ImageSource;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PullField {
    public sealed record Illumination(Projection.Rectilinear Lens) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PositionalOperation {
    public sealed record Pull(SignalLight Color, PullField Field) : PositionalOperation;
    public sealed record Matte(PixelPass Table) : PositionalOperation;
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record PhotonNoise(float Shot, float Read, Vector4 Mix, Vector3 Luma, HashSeed Seed) : PositionalOperation;
    public sealed record Grain(PixelPass Draws, Vector4 Mix, float Bias, Vector3 Luma, GrainBands Bands) : PositionalOperation;
    public sealed record Sharpen(PixelPass Laplacian, PixelPass Rise, float Amount, float Scale) : PositionalOperation;
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record Raster(int Lines, bool Interlaced, long Count, Vector2 Beam, PhosphorMask Mask, double Pitch, float Strength, double Depth) : PositionalOperation;
    public sealed record Snow(int Lines, double Length, float Amount, float Density, float Hum, double HumPhase, Vector3 Luma, HashSeed Seed) : PositionalOperation;
    public sealed record CrossColor(PixelPass Lowpass, TelevisionSystem Standard, int Lines, long Count, float Amount) : PositionalOperation;

    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation {
        public Vector128<int> Map => Vector128.Create(Red.Key, Green.Key, Blue.Key, Alpha.Key);
    }

    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(Camera Camera, double Cap) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PixelPass {
    public sealed record Frame : PixelPass;
    public sealed record Guide(GuideRole Role) : PixelPass;
    public sealed record Image(ImageSource Source) : PixelPass;
    public sealed record Point(PixelPass Input, ColorTransform Transform) : PixelPass;
    public sealed record Positional(PixelPass Input, PositionalOperation Operation) : PixelPass;
    public sealed record Filtered(PixelPass Input, ImageFilter Filter) : PixelPass;
    public sealed record Warped(PixelPass Input, Seq<WarpSample> Samples) : PixelPass;
    public sealed record Generated(PixelExtent Extent, ProceduralField Field) : PixelPass;
    public sealed record Convolved(PixelPass Input, PixelPass Spread, WrapMode Border) : PixelPass;
    public sealed record Composited(PixelPass Backdrop, PixelPass Layer, Compositing Compositing) : PixelPass;
    public sealed record Measured(PixelPass Input, Measurement Measurement) : PixelPass;
    public sealed record Quantized(PixelPass Input, QuantizationScheme Scheme) : PixelPass;
    public sealed record Sorted(PixelPass Input, SortOrder Order) : PixelPass;
    public sealed record Denoised(PixelPass Color, Option<DenoiseGuides> Guides, DenoiseFilter Filter, DenoiseQuality Quality) : PixelPass;
    public sealed record Kernel(PixelKernel Function, Seq<PixelPass> Inputs, PixelExtent Extent) : PixelPass;
}
