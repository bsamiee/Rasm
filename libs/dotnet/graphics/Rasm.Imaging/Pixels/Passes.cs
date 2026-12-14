using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Depth)), static (plane, extent, meters) =>
        meters.Fold(plane, (distances, scale) => new PixelPass.Generated(extent, new ProceduralField.DepthMeters(distances, scale))));
    public static readonly GuideRole Normal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Normal)), static (plane, extent, _) => new PixelPass.Generated(extent, new ProceduralField.UnitNormals(plane)));
    public static readonly GuideRole Albedo = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Albedo)), static (plane, _, _) => plane);
    public static readonly GuideRole ObjectId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(ObjectId)), static (plane, _, _) => plane);
    public static readonly GuideRole MaterialId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(MaterialId)), static (plane, _, _) => plane);

    [UseDelegateFromConstructor]
    public partial PixelPass Measured(PixelPass plane, PixelExtent extent, Option<float> meters);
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

public sealed record PixelTable {
    private PixelTable(ImmutableArray<Vector4> texels, int width) => (Texels, Width) = (texels, width);

    public ImmutableArray<Vector4> Texels { get; }
    public int Width { get; }

    public static Fin<PixelTable> Row(ReadOnlySpan<Vector4> texels) => Validated([.. texels], texels.Length);

    public static Fin<PixelTable> Validated(ImmutableArray<Vector4> texels, int width) {
        int count = texels.AsSpan().Length;
        return width > 0 && count > 0 && count % width is 0 ? new PixelTable(texels, width) : Fault.Of(ImagingReason.Miscounted, (width, count));
    }

    public bool Equals([NotNullWhen(true)] PixelTable? other) => other is not null && Width == other.Width && Texels.AsSpan().SequenceEqual(other.Texels.AsSpan());

    public override int GetHashCode() => HashCode.Combine(Width, Texels.AsSpan().GetDjb2HashCode());
}

public record PixelKernel(Assembly Library, string Entry, ReadOnlyMemory<byte> Parameters = default) {
    public Seq<PixelTable> Tables { get; init; } = [];
    public long Taps { get; init; } = 1L;

    public virtual bool Equals([NotNullWhen(true)] PixelKernel? other)
        => other is not null
        && (EqualityContract, Library, Entry, Taps, Tables) == (other.EqualityContract, other.Library, other.Entry, other.Taps, other.Tables)
        && Parameters.Span.SequenceEqual(other.Parameters.Span);

    public override int GetHashCode() => HashCode.Combine(Library, Entry, Taps, Tables, Parameters.Span.GetDjb2HashCode());
}

public sealed record PixelKernel<TParameters> : PixelKernel where TParameters : unmanaged {
    private static readonly string s_namedEntry = JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(TParameters).Name);

    public PixelKernel(TParameters values) : base(typeof(TParameters).Assembly, s_namedEntry, MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray()) { }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;

    public sealed record File(string Path, Option<string> Layer = default) : ImageSource {
        public Option<PixelContent> Content { get; init; }
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PullField {
    public sealed record Illumination(Projection.Rectilinear Lens) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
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
    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    public sealed record Opaque : PositionalOperation;
    public sealed record Unpremultiply : PositionalOperation;
    public sealed record Premultiply : PositionalOperation;
    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(LensFocus Focus, Projection.Rectilinear Lens, double Cap) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial class PixelPass {

    // --- [CONTENT]

    public static PixelPass Of(PixelFrame frame) => new Image(new ImageSource.Frame(frame));

    public static PixelPass Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Map(stated => stated.To(working)).Filter(static conversion => !conversion.Steps.IsEmpty)
            .Match(Some: conversion => new Point(Of(frame), conversion), None: () => Of(frame));

    public static Fin<PixelPass> Table(ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).Map(Of);

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);

    public PixelContent Content => Switch(
        frame: static _ => s_colors,
        guide: static guide => guide.Role == GuideRole.Albedo ? s_colors : s_values,
        image: static image => image.Source.Switch(
            frame: static frame => frame.Data.Content is PixelContent.Values values ? values : s_colors,
            file: static file => file.Content.IfNone(s_colors)),
        point: static point => point.Transform is ColorTransform.Affine ? Carried(point.Input) : s_colors,
        positional: static pass => pass.Operation.Switch(pass.Input,
            pull: static (_, _) => s_colors,
            matte: static (_, _) => s_colors,
            worldPosition: static (_, _) => s_values,
            photonNoise: static (_, _) => s_colors,
            grain: static (_, _) => s_colors,
            sharpen: static (_, _) => s_colors,
            brightPass: static (_, _) => s_colors,
            raster: static (_, _) => s_colors,
            snow: static (_, _) => s_colors,
            crossColor: static (_, _) => s_colors,
            channels: static (input, _) => Carried(input),
            opaque: static (input, _) => Carried(input),
            unpremultiply: static (input, _) => input.Content is PixelContent.Values values ? values : new PixelContent.Colors(AlphaConvention.Straight),
            premultiply: static (_, _) => s_colors,
            edgeSource: static (_, _) => s_colors,
            bokehDepth: static (_, _) => s_values,
            reciprocal: static (_, _) => s_values),
        filtered: static pass => Carried(pass.Input),
        warped: static pass => Carried(pass.Input),
        generated: static pass => pass.Field is ProceduralField.DepthMeters or ProceduralField.UnitNormals or ProceduralField.STMap or ProceduralField.Normals or ProceduralField.GlitchOffsets or ProceduralField.Surface ? s_values : s_colors,
        convolved: static _ => s_colors,
        composited: static _ => s_colors,
        measured: static _ => s_colors,
        quantized: static _ => s_colors,
        sorted: static pass => Carried(pass.Input),
        denoised: static pass => Carried(pass.Input),
        upscaled: static pass => Carried(pass.Input),
        kernel: static _ => s_colors);

    private static PixelContent Carried(PixelPass input) => input.Content is PixelContent.Values values ? values : s_colors;

    // --- [ALPHA]

    public PixelPass Opaque => new Positional(this, new PositionalOperation.Opaque());

    public PixelPass Straight => new Positional(this, new PositionalOperation.Unpremultiply()).Opaque;

    public PixelPass WithAlpha(PixelPass source)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public PixelPass Times(PixelPass light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    public PixelPass Exposed(float stops) => stops is 0f ? this : new Point(this, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(stops))));

    public PixelPass Graded(ColorTransform grade, float amount = 1f) => BlendingMode.Normal.Mixed(this, new Point(this, grade), amount, []).IfNone(this);

    public PixelPass Recolored(PixelPass color) => new Positional(color.WithAlpha(this), new PositionalOperation.Premultiply());

    // --- [CASES]

    public sealed class Frame : PixelPass;

    public sealed class Guide(GuideRole role) : PixelPass {
        public GuideRole Role { get; } = role;
    }

    public sealed class Image(ImageSource source) : PixelPass {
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

    public sealed class Composited(PixelPass backdrop, PixelPass layer, BlendingMode mode, float opacity, Seq<Mask> masks, AlphaComposition alpha) : PixelPass {
        public PixelPass Backdrop { get; } = backdrop;
        public PixelPass Layer { get; } = layer;
        public BlendingMode Mode { get; } = mode;
        public float Opacity { get; } = opacity;
        public Seq<Mask> Masks { get; } = masks;
        public AlphaComposition Alpha { get; } = alpha;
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
