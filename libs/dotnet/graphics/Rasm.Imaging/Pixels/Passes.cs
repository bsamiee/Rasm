using System.Diagnostics.CodeAnalysis;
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

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new("depth");
    public static readonly GuideRole Normal = new("normal");
    public static readonly GuideRole Albedo = new("albedo");
    public static readonly GuideRole ObjectId = new("object-id");
    public static readonly GuideRole MaterialId = new("material-id");

    public PixelPass Measured(PixelPass plane, PixelExtent extent, Option<float> meters) =>
        Switch(
            (Plane: plane, Extent: extent, Meters: meters),
            depth: static held => held.Meters.Map(PixelPass (scale) => new PixelPass.Generated(held.Extent, new ProceduralField.DepthMeters(held.Plane, scale))).IfNone(held.Plane),
            normal: static held => new PixelPass.Generated(held.Extent, new ProceduralField.UnitNormals(held.Plane)),
            albedo: static held => held.Plane,
            objectId: static held => held.Plane,
            materialId: static held => held.Plane);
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
}

public sealed record WarpSample(CoordinateMap Map, Vector4 Gains);

public sealed record Compositing(BlendingMode Mode, float Opacity, Seq<Mask> Masks, AlphaComposition Alpha);

public sealed record PixelTable {
    private PixelTable(ImmutableArray<Vector4> texels, int width) {
        Texels = texels;
        Width = width;
    }

    public ImmutableArray<Vector4> Texels { get; }
    public int Width { get; }

    public static PixelTable Row(ReadOnlySpan<Vector4> texels) => new([.. texels], texels.Length);

    public static Fin<PixelTable> Validated(ImmutableArray<Vector4> texels, int width) =>
        Fault.Unless(width > 0 && texels.Length > 0 && texels.Length % width is 0, ImagingReason.Miscounted, (width, texels.Length))
            .Map(_ => new PixelTable(texels, width));

    public bool Equals([NotNullWhen(true)] PixelTable? other) => other is not null && Width == other.Width && Texels.AsSpan().SequenceEqual(other.Texels.AsSpan());

    public override int GetHashCode() {
        HashCode hash = new();
        hash.Add(Width);
        hash.AddBytes(MemoryMarshal.AsBytes(Texels.AsSpan()));
        return hash.ToHashCode();
    }
}

public abstract record PixelKernel {
    public abstract string Entry { get; }
    public abstract Assembly Library { get; }
    public abstract ReadOnlyMemory<byte> Parameters { get; }
    public Seq<PixelTable> Tables { get; init; } = [];
    public long Taps { get; init; } = 1L;

    public static PixelKernel Named(Assembly library, string entry) => new NamedKernel(library, entry);

    private sealed record NamedKernel(Assembly LibraryValue, string EntryValue) : PixelKernel {
        public override string Entry => EntryValue;
        public override Assembly Library => LibraryValue;
        public override ReadOnlyMemory<byte> Parameters => ReadOnlyMemory<byte>.Empty;
    }
}

public sealed record PixelKernel<TParameters> : PixelKernel where TParameters : unmanaged {
    private static readonly string s_namedEntry = JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(TParameters).Name);

    public PixelKernel(TParameters values) => Parameters = MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray();

    public override string Entry => s_namedEntry;
    public override Assembly Library => typeof(TParameters).Assembly;
    public override ReadOnlyMemory<byte> Parameters { get; }

    public bool Equals([NotNullWhen(true)] PixelKernel<TParameters>? other) =>
        other is not null && Taps == other.Taps && Tables.Equals(other.Tables) && Parameters.Span.SequenceEqual(other.Parameters.Span);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.Add(Taps);
        hash.Add(Tables);
        hash.AddBytes(Parameters.Span);
        return hash.ToHashCode();
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;
    public sealed record File(string Path, Option<string> Layer) : ImageSource;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PullField {
    public sealed record Illumination(Projection.Rectilinear Lens) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PositionalOperation {
    public sealed record Pull(SignalLight Color, PullField Field) : PositionalOperation;
    public sealed record Matte(PixelPass Table) : PositionalOperation;
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record PhotonNoise(float Shot, float Read, Vector4 Mix, Gamut Working, HashSeed Seed) : PositionalOperation;
    public sealed record Grain(PixelPass Draws, Vector4 Mix, float Bias, Gamut Working, GrainBands Bands) : PositionalOperation;
    public sealed record Sharpen(PixelPass Laplacian, PixelPass Rise, float Amount, float Scale) : PositionalOperation;
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record Raster(int Lines, bool Interlaced, long Count, Vector2 Beam, PhosphorMask Mask, double Pitch, float Strength, double Depth) : PositionalOperation;
    public sealed record Snow(int Lines, double Length, float Amount, float Density, float Hum, double HumPhase, Vector3 Luma, HashSeed Seed) : PositionalOperation;
    public sealed record CrossColor(PixelPass Lowpass, TelevisionSystem Standard, int Lines, long Count, float Amount) : PositionalOperation;

    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation {
        public Vector128<int> Map => Vector128.Create(Red.Key, Green.Key, Blue.Key, Alpha.Key);
    }

    public sealed record Opaque : PositionalOperation;
    public sealed record Unpremultiply : PositionalOperation;
    public sealed record Premultiply : PositionalOperation;
    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(LensFocus Focus, Projection.Rectilinear Lens, double Cap) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial class PixelPass {

    // --- [ALPHA]

    public PixelPass Opaque => new Positional(this, new PositionalOperation.Opaque());

    public PixelPass Straight => new Positional(this, new PositionalOperation.Unpremultiply()).Opaque;

    public PixelPass WithAlpha(PixelPass source) =>
        new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public PixelPass Recolored(PixelPass color) => new Positional(color.WithAlpha(this), new PositionalOperation.Premultiply());

    // --- [CASES]

    public sealed class Frame : PixelPass;

    public sealed class Guide(GuideRole role) : PixelPass {
        public GuideRole Role { get; } = role;
    }

    public sealed class Image(ImageSource source) : PixelPass {
        public ImageSource Source { get; } = source;
    }

    public sealed class Data(ImageSource source) : PixelPass {
        public ImageSource Source { get; } = source;
    }

    public sealed class Point(PixelPass input, ColorTransform transform) : PixelPass {
        public PixelPass Input { get; } = input;
        public ColorTransform Transform { get; } = transform;
    }

    public sealed class Positional(PixelPass input, PositionalOperation operation) : PixelPass {
        public PixelPass Input { get; } = input;
        public PositionalOperation Operation { get; } = operation;
    }

    public sealed class Filtered(PixelPass input, ImageFilter filter) : PixelPass {
        public PixelPass Input { get; } = input;
        public ImageFilter Filter { get; } = filter;
    }

    public sealed class Warped(PixelPass input, Seq<WarpSample> samples) : PixelPass {
        public PixelPass Input { get; } = input;
        public Seq<WarpSample> Samples { get; } = samples;
    }

    public sealed class Generated(PixelExtent extent, ProceduralField procedure) : PixelPass {
        public PixelExtent Extent { get; } = extent;
        public ProceduralField Field { get; } = procedure;
    }

    public sealed class Convolved(PixelPass input, PixelPass spread, WrapMode border) : PixelPass {
        public PixelPass Input { get; } = input;
        public PixelPass Spread { get; } = spread;
        public WrapMode Border { get; } = border;
    }

    public sealed class Composited(PixelPass backdrop, PixelPass layer, Compositing compositing) : PixelPass {
        public PixelPass Backdrop { get; } = backdrop;
        public PixelPass Layer { get; } = layer;
        public Compositing Compositing { get; } = compositing;
    }

    public sealed class Measured(PixelPass input, Measurement measurement) : PixelPass {
        public PixelPass Input { get; } = input;
        public Measurement Measurement { get; } = measurement;
    }

    public sealed class Quantized(PixelPass input, QuantizationScheme scheme) : PixelPass {
        public PixelPass Input { get; } = input;
        public QuantizationScheme Scheme { get; } = scheme;
    }

    public sealed class Sorted(PixelPass input, SortOrder order) : PixelPass {
        public PixelPass Input { get; } = input;
        public SortOrder Order { get; } = order;
    }

    public sealed class Denoised(PixelPass input, DenoiseFilter filter, DenoiseQuality quality) : PixelPass {
        public PixelPass Input { get; } = input;
        public DenoiseFilter Filter { get; } = filter;
        public DenoiseQuality Quality { get; } = quality;
    }

    public sealed class Upscaled(PixelPass input, PixelExtent extent, UpscaleMethod method) : PixelPass {
        public PixelPass Input { get; } = input;
        public PixelExtent Extent { get; } = extent;
        public UpscaleMethod Method { get; } = method;
    }

    public sealed class Kernel(PixelKernel function, Seq<PixelPass> arguments, PixelExtent extent) : PixelPass {
        public PixelKernel Function { get; } = function;
        public Seq<PixelPass> Arguments { get; } = arguments;
        public PixelExtent Extent { get; } = extent;
    }
}
