using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Numerics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Depth)), static (plane, extent, meters) =>
        meters.Fold(plane, (distances, scale) => new PixelPass.Generated(extent, new ProceduralField.DepthMeters(distances, scale))));
    public static readonly GuideRole Normal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Normal)),
        static (plane, extent, _) => new PixelPass.Generated(extent, new ProceduralField.UnitNormals(plane)));
    public static readonly GuideRole Albedo = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Albedo)), Unchanged);
    public static readonly GuideRole ObjectId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(ObjectId)), Unchanged);
    public static readonly GuideRole MaterialId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(MaterialId)), Unchanged);

    private static PixelPass Unchanged(PixelPass plane, PixelExtent extent, Option<float> meters) => plane;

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

    [MethodShape]
    public static Fin<PixelTable> Validated(ImmutableArray<Vector4> texels, int width)
        => (Width: width, Count: texels.AsSpan().Length) switch {
            ( > 0, > 0 and var count) when count % width is 0 => new PixelTable(texels, width),
            var held => Fault.Of(ImagingReason.Miscounted, held),
        };

    public bool Equals([NotNullWhen(true)] PixelTable? other) => other is not null && Width == other.Width && Texels.AsSpan().SequenceEqual(other.Texels.AsSpan());

    public override int GetHashCode() => HashCode.Combine(Width, Texels.AsSpan().GetDjb2HashCode());
}

public record PixelKernel(Assembly Library, string Entry, ReadOnlyMemory<byte> Parameters = default) {
    public Seq<(int Offset, PixelPass Plane)> Planes { get; init; } = [];
    public Seq<PixelTable> Tables { get; init; } = [];
    public long Taps { get; init; } = 1L;
    public Option<PixelExtent> Block { get; init; }
    public bool SupportsRegions { get; init; }

    public virtual bool Equals([NotNullWhen(true)] PixelKernel? other)
        => other is not null
        && (EqualityContract, Library, Entry, Taps, Block, SupportsRegions, Tables, Planes)
            == (other.EqualityContract, other.Library, other.Entry, other.Taps, other.Block, other.SupportsRegions, other.Tables, other.Planes)
        && Parameters.Span.SequenceEqual(other.Parameters.Span);

    public override int GetHashCode() => HashCode.Combine(Library, Entry, Taps, Block, SupportsRegions, Tables, Planes, Parameters.Span.GetDjb2HashCode());
}

public sealed record PixelKernel<TParameters> : PixelKernel where TParameters : unmanaged {
    private static readonly string s_namedEntry = JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(TParameters).Name);

    public PixelKernel(TParameters values) : base(typeof(TParameters).Assembly, s_namedEntry, MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray()) { }
}

public closed record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;

    public sealed record File(string Path, Option<string> Layer = default) : ImageSource {
        public Option<PixelContent> Content { get; init; }
    }
}

public closed record PullField {
    public sealed record Illumination(Projection.Rectilinear Lens, float Reach) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}

public closed record DifferenceGain {
    public sealed record Fixed(float Gain) : DifferenceGain;
    public sealed record Scaled(
        float Target, float Low, float High, float Quantile, float Floor = 0f,
        Option<ShortSideLength> Window = default, Option<PixelExtent> Analysis = default, Option<UnitRect> Interior = default) : DifferenceGain;
}

public sealed record DifferenceAlpha(float Base, float Limit, float Slope) {
    public static DifferenceAlpha Opaque { get; } = new(1f, 1f, 0f);
}

public sealed record HatchGeometry {
    public static HatchGeometry Default { get; } = new();
    [Description("Angle of the hatch normal, clockwise from the right of the image")]
    public Angle Normal { get; init; } = Angle.FromDegrees(45d);
    [Description("Filled share of each repeat")]
    public Fraction Duty { get; init; } = Fraction.Half;
    [Description("Offset as a share of one repeat")]
    public Fraction Phase { get; init; }
    [Description("Filter width in output pixels, with zero for a hard edge")]
    public float FilterWidth { get; init; }
}

public sealed record IsolationHatch(SignalLight Color, float Pitch, float Opacity) {
    public HatchGeometry Geometry { get; init; } = HatchGeometry.Default;
}

public sealed record HotPixelResponse(
    [property: Description("Relative frequencies of red, green, blue, and neutral defects")] Vector4 Weights,
    [property: Description("Share of response in the other channels of a colored defect")] Fraction Crosstalk,
    [property: Description("Share of the defect radius that fades")] Fraction Softness);

public closed record PositionalOperation {
    public sealed record Difference(PixelPass Reference, DifferenceGain Gain, float Midpoint = 0.5f, Option<DifferenceAlpha> Alpha = default) : PositionalOperation;
    public sealed record Contours(
        PixelPass Light, Gamut Working, SignalLight Above, SignalLight Below, SignalLight Burn, float Step, float Saturation, float Dim,
        float LineWidth, float ZeroWidth, float LineOpacity, float HatchPitch, float BurnOpacity, Option<float> BurnStops = default) : PositionalOperation {
        public float ReferenceLight { get; init; } = Metering.MiddleGray;
        public HatchGeometry Hatch { get; init; } = HatchGeometry.Default;
    }
    public sealed record Isolation(
        PixelPass Mask, Gamut Working, SignalLight Outline, float Saturation, float Dim,
        float LineWidth, float OutlineOpacity, Option<IsolationHatch> Hatch = default) : PositionalOperation {
        public Fraction Boundary { get; init; } = Fraction.Half;
    }
    public sealed record Pull(SignalLight Color, PullField Field, float Highlights) : PositionalOperation;
    public sealed record Matte(PixelPass Table) : PositionalOperation {
        public static Fin<PixelPass> Of(PixelPass ids, Map<ushort, Vector3> colors)
            => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(PixelPass (size) => {
                Vector4[] entries = new Vector4[size.Width * size.Height];
                foreach ((ushort id, Vector3 color) in colors) entries[id] = new Vector4(color, 1f);
                return new PixelPass.Positional(ids, new Matte(PixelPass.Of(new PixelFrame(default, size, size, new PixelContent.Values(), entries))));
            });
    }
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record PhotonNoise(float Shot, float Read, Vector4 Mix, Gamut Working, HashSeed Seed, float Size, float Row, PointScatter Hot) : PositionalOperation {
        public Option<HotPixelResponse> Response { get; init; }
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record Grain(
        Option<PixelPass> Draws, Vector3 Sizes, HashSeed Seed, Vector4 Mix, Gamut Working,
        (float Shadows, float Midtones, float Highlights) Weights, Vector2 Slopes, float Onset) : PositionalOperation {
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record DamageMarks(
        SpotMarks Specks, SpotMarks Dirt, SpotMarks Blotches, FilmMark Scratches, float ScratchCount,
        float ScratchWidth, float ScratchDrift, float Wander, float Run, float Opacity,
        FilmMark Hairs, float HairCount, float HairWidth, float HairLength, float HairCurl, float HairDrift, Octaves CurlOctaves, float Gate) : PositionalOperation {
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record FlickerGain(float Depth, float Position, Octaves Flutter, HashSeed Seed) : PositionalOperation;
    public sealed record VideoNoise(float Length, int Lines, float Luma, float Chroma, float Link, HashSeed Seed) : PositionalOperation;
    public sealed record Raster(int Lines, bool Interlaced, long Count, Vector2 Beam, PhosphorMask Mask, double Pitch, float Strength,
        double Depth, float Fade, float Sweep, Vector3 Misalignment) : PositionalOperation;
    public sealed record Snow(int Lines, double Length, float Amount, VaryingNumber Density, float Hum,
        double HumPhase, Vector3 Luma, HashSeed Seed, float Start = 0f) : PositionalOperation;
    public sealed record CrossColor(PixelPass Lowpass, TelevisionSystem Standard, int Lines, long Count, float Amount) : PositionalOperation;
    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    public sealed record Opaque : PositionalOperation;
    public sealed record Unpremultiply : PositionalOperation;
    public sealed record Premultiply : PositionalOperation;
    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(double FocusDistance, double Cap, VaryingNumber Scale) : PositionalOperation {
        public BokehDepth(LensFocus focus, Projection.Rectilinear lens, double cap, VaryingNumber scale)
            : this((double)focus.FocusDistance.Meters, cap, scale with {
                Value = (float)(scale.Value * ((double)focus.FocalLength.Meters / ((double)focus.FocusDistance.Meters - (double)focus.FocalLength.Meters)
                    * lens.Extent.ShortSide / (2d * float.Min(lens.Window.Size.X, lens.Window.Size.Y)) / focus.FNumber)),
            }) { }
    }
    public sealed record Reciprocal : PositionalOperation;
}

public closed class PixelPass {

    // --- [CONTENT]

    public static PixelPass Of(PixelFrame frame) => new Image(new ImageSource.Frame(frame));

    public static PixelPass Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Fold(Of(frame), (source, stated) => source.Converted(stated, working));

    public PixelPass Converted(ColorEncoding source, ColorEncoding target)
        => source == target ? this : new Point(this, source.To(target));

    public static Fin<PixelPass> Table(ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).Map(Of);

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);
    private static readonly PixelContent s_straight = new PixelContent.Colors(AlphaConvention.Straight);

    public PixelContent Content
        => this switch {
            Frame or Convolved or Composited or Measured or Quantized or Kernel => s_colors,
            Retained retained => retained.Input.Content,
            Guide guide => guide.Role == GuideRole.Albedo ? s_colors : s_values,
            Image image => image.Source switch {
                ImageSource.Frame frame => frame.Data.Content is PixelContent.Values values ? values : s_colors,
                ImageSource.File file => file.Content.IfNone(s_colors),
            },
            Point point => point.Transform is ColorTransform.Affine ? Carried(point.Input) : s_colors,
            Positional pass => pass.Operation switch {
                PositionalOperation.Difference or PositionalOperation.Contours or PositionalOperation.Isolation
                    or PositionalOperation.Pull or PositionalOperation.Matte or PositionalOperation.PhotonNoise
                        or PositionalOperation.Grain or PositionalOperation.BrightPass
                    or PositionalOperation.DamageMarks or PositionalOperation.FlickerGain or PositionalOperation.VideoNoise or PositionalOperation.Raster
                        or PositionalOperation.Snow or PositionalOperation.CrossColor or PositionalOperation.Premultiply or PositionalOperation.EdgeSource => s_colors,
                PositionalOperation.WorldPosition or PositionalOperation.BokehDepth or PositionalOperation.Reciprocal => s_values,
                PositionalOperation.Channels or PositionalOperation.Opaque => Carried(pass.Input),
                PositionalOperation.Unpremultiply => pass.Input.Content is PixelContent.Values values ? values : s_straight,
            },
            Filtered pass => Carried(pass.Input),
            Warped pass => Carried(pass.Input),
            Generated pass => pass.Field is ProceduralField.DepthMeters or ProceduralField.UnitNormals or ProceduralField.STMap
                or ProceduralField.Normals or ProceduralField.GlitchOffsets or ProceduralField.Surface
                or Effects.Finishing.EncodeGain ? s_values : s_colors,
            Sorted pass => Carried(pass.Input),
            Denoised pass => Carried(pass.Input),
            Upscaled pass => Carried(pass.Input),
        };

    private static PixelContent Carried(PixelPass input) => input.Content is PixelContent.Values values ? values : s_colors;

    // --- [ALPHA]

    public PixelPass Opaque => new Positional(this, new PositionalOperation.Opaque());

    public PixelPass Straight => new Positional(this, new PositionalOperation.Unpremultiply()).Opaque;

    public PixelPass WithAlpha(PixelPass source)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public PixelPass Times(PixelPass light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    public PixelPass Exposed(float stops) => stops is 0f ? this : new Point(this, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(stops))));

    public PixelPass Graded(ColorTransform grade, float amount = 1f)
        => amount switch {
            0f => this,
            1f => new Point(this, grade),
            > 0f and < 1f when grade is ColorTransform.Affine affine => new Point(this, new ColorTransform.Affine(Matrix4x4.Lerp(Matrix4x4.Identity, affine.Matrix, amount))),
            _ => BlendingMode.Normal.Mixed(this, new Point(this, grade), amount, []).IfNone(this),
        };

    public PixelPass Recolored(PixelPass color) => new Positional(color.WithAlpha(this), new PositionalOperation.Premultiply());

    public PixelPass Through(CoordinateMap map) => new Warped(this, [new WarpSample(map, Vector4.One)]);

    // --- [CASES]

    public sealed class Frame : PixelPass;

    public sealed class Retained(PixelPass input) : PixelPass {
        public PixelPass Input { get; } = input;
    }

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
        public VaryingNumber Share { get; init; } = new(1f);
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
        public uint MemoryBudgetMiB { get; init; }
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
