using System.Collections.Generic;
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
}

public sealed record WarpSample(CoordinateMap Map, Vector4 Gains);

public sealed record Compositing(BlendingMode Mode, float Opacity, Seq<Mask> Masks, PixelAlphaCompositionMode Alpha);

public abstract record PixelKernel {
    public abstract string Entry { get; }
    public abstract Assembly Library { get; }
    public abstract ReadOnlyMemory<byte> Parameters { get; }
}

public sealed record PixelKernel<TParameters> : PixelKernel where TParameters : unmanaged {
    private static readonly string Named = JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(TParameters).Name);

    public PixelKernel(TParameters values) => Parameters = MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray();

    public override string Entry => Named;
    public override Assembly Library => typeof(TParameters).Assembly;
    public override ReadOnlyMemory<byte> Parameters { get; }

    public bool Equals([NotNullWhen(true)] PixelKernel<TParameters>? other) => other is not null && Parameters.Span.SequenceEqual(other.Parameters.Span);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.AddBytes(Parameters.Span);
        return hash.ToHashCode();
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
    public sealed record BokehDepth(Camera Camera, double Cap) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial class PixelPass {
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

    public sealed class Denoised(PixelPass color, Option<DenoiseGuides> guides, DenoiseFilter filter, DenoiseQuality quality) : PixelPass {
        public PixelPass Color { get; } = color;
        public Option<DenoiseGuides> Guides { get; } = guides;
        public DenoiseFilter Filter { get; } = filter;
        public DenoiseQuality Quality { get; } = quality;
    }

    public sealed class Kernel(PixelKernel function, Seq<PixelPass> arguments, PixelExtent extent) : PixelPass {
        public PixelKernel Function { get; } = function;
        public Seq<PixelPass> Arguments { get; } = arguments;
        public PixelExtent Extent { get; } = extent;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PassEdges {
    extension(PixelPass pass) {
        public Seq<PixelPass> Inputs =>
            pass.Switch<Seq<PixelPass>>(
                frame: static _ => [],
                guide: static _ => [],
                image: static _ => [],
                data: static _ => [],
                point: static point => [point.Input],
                positional: static positional => positional.Input.Cons(positional.Operation.Inputs),
                filtered: static filtered => filtered.Input.Cons(filtered.Filter.Inputs),
                warped: static warped => warped.Input.Cons(warped.Samples.Bind(static sample => sample.Map.Inputs)),
                generated: static generated => generated.Field.Inputs,
                convolved: static convolved => [convolved.Input, convolved.Spread],
                composited: static composited => composited.Backdrop.Cons(composited.Layer.Cons(composited.Compositing.Masks.Bind(static mask => mask.Matte.ToSeq()))),
                measured: static measured => measured.Input.Cons(measured.Measurement.Inputs),
                quantized: static quantized => quantized.Input.Cons(quantized.Scheme.Inputs),
                sorted: static sorted => [sorted.Input],
                denoised: static denoised => denoised.Color.Cons(denoised.Guides.ToSeq().Bind(static guides => guides.Albedo.Cons(guides.Normal.ToSeq()))),
                kernel: static kernel => kernel.Arguments);
    }

    extension(PositionalOperation operation) {
        private Seq<PixelPass> Inputs =>
            operation.Switch<Seq<PixelPass>>(
                pull: static _ => [],
                matte: static matte => [matte.Table],
                worldPosition: static _ => [],
                photonNoise: static _ => [],
                grain: static grain => [grain.Draws],
                sharpen: static sharpen => [sharpen.Laplacian, sharpen.Rise],
                brightPass: static _ => [],
                raster: static _ => [],
                snow: static _ => [],
                crossColor: static cross => [cross.Lowpass],
                channels: static channels => [channels.Source],
                opaque: static _ => [],
                unpremultiply: static _ => [],
                premultiply: static _ => [],
                edgeSource: static _ => [],
                bokehDepth: static _ => [],
                reciprocal: static _ => []);
    }

    extension(ImageFilter filter) {
        private Seq<PixelPass> Inputs =>
            filter.Switch<Seq<PixelPass>>(
                gaussian: static _ => [],
                separable: static _ => [],
                convolution: static _ => [],
                box: static _ => [],
                integral: static _ => [],
                laplacian: static _ => [],
                dilate: static _ => [],
                scale: static _ => [],
                transpose: static _ => [],
                distanceTransform: static _ => [],
                cumulativeSum: static _ => [],
                normalScores: static _ => [],
                bloom: static _ => [],
                ghosts: static _ => [],
                bokehGather: static gather => [gather.Radius],
                localTone: static _ => [],
                kuwaharaQuadrants: static _ => [],
                kuwaharaSectors: static _ => [],
                edgeResponse: static _ => [],
                lines: static _ => [],
                outlines: static outlines => outlines.Depth.Cons(outlines.Strokes.Bind(static stroke =>
                    stroke.Sources.Map(static source => source.Guide) + stroke.Width.Taper.Map(static taper => taper.Taper).ToSeq())));
    }

    extension(CoordinateMap coordinates) {
        private Seq<PixelPass> Inputs =>
            coordinates.Switch<Seq<PixelPass>>(
                stMap: static map => [map.Coordinates],
                offsets: static map => [map.Plane],
                gradient: static map => [map.Height, .. map.Plane.ToSeq()],
                composed: static map => map.First.Inputs + map.Second.Inputs,
                planar: static _ => [],
                reprojection: static _ => [],
                displacement: static _ => [],
                polar: static _ => [],
                shaken: static _ => []);
    }

    extension(ProceduralField procedure) {
        private Seq<PixelPass> Inputs =>
            procedure.Switch<Seq<PixelPass>>(
                normals: static _ => [],
                tiled: static tiled => [tiled.Tile],
                spectral: static _ => [],
                distance: static _ => [],
                coverage: static _ => [],
                focus: static _ => [],
                spread: static _ => [],
                surface: static _ => [],
                glyphs: static _ => [],
                noise: static _ => [],
                stMap: static traced => traced.Map.Inputs);
    }

    extension(Measurement measurement) {
        private Seq<PixelPass> Inputs =>
            measurement.Switch<Seq<PixelPass>>(
                luminance: static _ => [],
                percentiles: static _ => [],
                metering: static _ => [],
                scope: static _ => [],
                clipping: static _ => [],
                range: static _ => [],
                palette: static _ => [],
                lighting: static _ => [],
                patches: static _ => [],
                comparison: static comparison => [comparison.Reference],
                temperature: static _ => []);
    }

    extension(QuantizationScheme scheme) {
        private Seq<PixelPass> Inputs =>
            scheme.Switch<Seq<PixelPass>>(
                threshold: static threshold => threshold.Thresholds.Inputs,
                diffused: static _ => [],
                palette: static palette => palette.Source.Inputs + palette.Method.Dithering.Inputs,
                jpeg: static _ => []);
    }

    extension(PaletteSource source) {
        private Seq<PixelPass> Inputs =>
            source.Switch<Seq<PixelPass>>(
                reduced: static _ => [],
                mapped: static mapped => [mapped.Lights]);
    }

    extension(Dithering dithering) {
        private Seq<PixelPass> Inputs =>
            dithering.Switch<Seq<PixelPass>>(
                threshold: static threshold => threshold.Thresholds.Inputs,
                diffusion: static _ => []);
    }

    extension(ThresholdMap thresholds) {
        private Seq<PixelPass> Inputs =>
            thresholds.Switch<Seq<PixelPass>>(
                rounding: static _ => [],
                ordered: static _ => [],
                whiteNoise: static _ => [],
                blueNoise: static _ => [ThresholdMap.BlueNoise.Texture]);
    }
}

public static class KernelCodes {
    public static uint Ordinal<T>(IReadOnlyList<T> items, T item) where T : class => (uint)items.Index().First(entry => ReferenceEquals(entry.Item, item)).Index;

    public static uint Code<TUnion>(TUnion value) where TUnion : class => Cases<TUnion>.Codes[value.GetType()];

    private static class Cases<TUnion> {
        internal static readonly FrozenDictionary<Type, uint> Codes =
            typeof(TUnion).GetNestedTypes().Where(static nested => nested.IsAssignableTo(typeof(TUnion))).OrderBy(static nested => nested.MetadataToken).Index()
                .ToFrozenDictionary(static entry => entry.Item, static entry => (uint)entry.Index);
    }
}

public static class Opacity {
    extension(PixelPass pass) {
        public PixelPass Opaque => new PixelPass.Positional(pass, new PositionalOperation.Opaque());

        public PixelPass Straight => new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()).Opaque;

        public PixelPass WithAlpha(PixelPass source) =>
            new PixelPass.Positional(pass, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

        public PixelPass Recolored(PixelPass color) => new PixelPass.Positional(color.WithAlpha(pass), new PositionalOperation.Premultiply());
    }
}
