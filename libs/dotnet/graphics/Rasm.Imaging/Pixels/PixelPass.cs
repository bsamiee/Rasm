using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WarpSample(CoordinateMap Map, Vector4 Gains);

public closed record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;

    public sealed record File(string Path, Option<string> Layer = default) : ImageSource {
        public Option<PixelContent> Content { get; init; }
    }
}

public closed class PixelPass {
    public sealed class Frame : PixelPass;

    public closed class InputPass(PixelPass input) : PixelPass {
        public PixelPass Input { get; } = input;
    }

    public sealed class Retained(PixelPass input) : InputPass(input);

    public sealed class Guide(GuideRole role) : PixelPass {
        public GuideRole Role { get; } = role;
    }

    public sealed class Image(ImageSource source) : PixelPass {
        public ImageSource Source { get; } = source;
    }

    public sealed class Point(PixelPass input, ColorTransform transform) : InputPass(input) {
        public ColorTransform Transform { get; } = transform;
        internal Option<ColorEncoding> Encoding { get; init; }
    }

    public sealed class Positional(PixelPass input, PositionalOperation operation) : InputPass(input) {
        public PositionalOperation Operation { get; } = operation;
    }

    public sealed class Filtered(PixelPass input, ImageFilter filter) : InputPass(input) {
        public ImageFilter Filter { get; } = filter;
    }

    public sealed class Warped(PixelPass input, Seq<WarpSample> samples) : InputPass(input) {
        public Seq<WarpSample> Samples { get; } = samples;
        public VaryingNumber Share { get; init; } = new(1f);
        public Vector4 Weight { get; init; } = samples.Fold(Vector4.Zero, static (sum, sample) => sum + sample.Gains);
        public Option<PixelPass> Before { get; init; }
    }

    public sealed class Placed(PixelPass frame, CoordinateMap map) : InputPass(frame) {
        public CoordinateMap Map { get; } = map;
        public Option<Vector2> Probe { get; init; }
        public bool Open { get; init; } = true;
    }

    public sealed class Generated(PixelExtent extent, ProceduralField procedure) : PixelPass {
        public PixelExtent Extent { get; } = extent;
        public ProceduralField Field { get; } = procedure;
    }

    public sealed class Convolved(PixelPass input, PixelPass spread, WrapMode border) : InputPass(input) {
        public PixelPass Spread { get; } = spread;
        public WrapMode Border { get; } = border;
    }

    public sealed class Composited(PixelPass backdrop, PixelPass layer, BlendingMode mode, float opacity, Seq<Mask> masks, AlphaComposition alpha, BlendingSpace space) : PixelPass {
        public PixelPass Backdrop { get; } = backdrop;
        public PixelPass Layer { get; } = layer;
        public BlendingMode Mode { get; } = mode;
        public float Opacity { get; } = opacity;
        public Seq<Mask> Masks { get; } = masks;
        public AlphaComposition Alpha { get; } = alpha;
        public BlendingSpace Space { get; } = space;
        public Option<PixelPass> Transmission { get; init; }
        public uint Seed { get; init; }
        public Option<PixelPass> Matte { get; } = Masked.Of(backdrop, masks);
    }

    public sealed class Masked : InputPass {
        private const int Most = 4;

        public Seq<Mask> Masks { get; }
        public Option<PixelPass> Before { get; private init; }

        private Masked(PixelPass input, Seq<Mask> masks) : base(input) => Masks = masks;

        public static Option<PixelPass> Of(PixelPass canvas, Seq<Mask> masks) {
            PixelPass input = masks.Traverse(static mask => mask.Matte).As().Bind(static mattes => mattes.Head).IfNone(canvas);
            return toSeq(masks.Chunk(Most)).Fold(Option<PixelPass>.None, (before, held) => new Masked(input, toSeq(held)) { Before = before });
        }
    }

    public sealed class Measured(PixelPass input, Measurement measurement) : InputPass(input) {
        public Measurement Measurement { get; } = measurement;
    }

    public sealed class Quantized(PixelPass input, QuantizationScheme scheme) : InputPass(input) {
        public QuantizationScheme Scheme { get; } = scheme;
    }

    public sealed class Sorted(PixelPass input, SortOrder order) : InputPass(input) {
        public SortOrder Order { get; } = order;
    }

    public sealed class Denoised(PixelPass input, DenoiseFilter filter, DenoiseQuality quality) : InputPass(input) {
        public DenoiseFilter Filter { get; } = filter;
        public DenoiseQuality Quality { get; } = quality;
        public Option<uint> MemoryBudgetMiB { get; init; }
    }

    public sealed class Upscaled(PixelPass input, PixelExtent extent, UpscaleMethod method) : InputPass(input) {
        public PixelExtent Extent { get; } = extent;
        public UpscaleMethod Method { get; } = method;
    }

    public sealed class Kernel(PixelKernel function, Seq<PixelPass> arguments, PixelExtent extent) : PixelPass {
        public PixelKernel Function { get; } = function;
        public Seq<PixelPass> Arguments { get; } = arguments;
        public PixelExtent Extent { get; } = extent;
    }

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);

    // --- [CONTENT]

    public static PixelPass Of(PixelFrame frame) => new Image(new ImageSource.Frame(frame));

    public static PixelPass Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Fold(Of(frame), (source, stated) => source.Converted(stated, working));

    public PixelPass Converted(ColorEncoding source, ColorEncoding target)
        => source == target ? this : new Point(this, source.To(target)) { Encoding = target };

    public static Fin<PixelPass> Table(ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).Map(Of);

    public PixelContent Content
        => this switch {
            Frame or Kernel or Measured { Measurement: Measurement.Scope } => s_colors,
            Measured => s_values,
            Guide guide => guide.Role.IsColor ? s_colors : s_values,
            Image image => image.Source switch {
                ImageSource.Frame { Data: var frame } when frame.Origin.IsEmpty && frame.Size == frame.Extent => Uploaded(frame.Content),
                ImageSource.Frame { Data.Content: var content } => content.WithAlpha(AlphaConvention.Associated),
                ImageSource.File file => file.Content.Map(Uploaded).IfNone(s_colors),
            },
            Point point => point.Encoding.Fold(point.Input.Content, static (content, target) => content.Encoded(target)),
            Composited pass => pass.Backdrop.Content.WithAlpha(AlphaConvention.Associated),
            Positional pass => pass.Operation switch {
                PositionalOperation.Difference or PositionalOperation.Contours or PositionalOperation.Isolation or PositionalOperation.Pull
                    or PositionalOperation.PhotonNoise or PositionalOperation.PictureGrain or PositionalOperation.BrightPass
                    or PositionalOperation.ChromaKey or PositionalOperation.ThresholdMatte or PositionalOperation.ColorFill or PositionalOperation.Premultiply
                    => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
                PositionalOperation.Matte or PositionalOperation.EdgeSource or PositionalOperation.WorldPosition or PositionalOperation.BokehDepth
                    or PositionalOperation.Reciprocal => s_values,
                PositionalOperation.Channels channels when channels.Alpha == ChannelSource.SourceAlpha
                    && pass.Input.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
                    => pass.Input.Content.WithAlpha(AlphaConvention.Straight),
                PositionalOperation.Channels or PositionalOperation.Halftone => pass.Input.Content,
                PositionalOperation.Opaque => pass.Input.Content.WithAlpha(AlphaConvention.Opaque),
                PositionalOperation.Unpremultiply => pass.Input.Content.WithAlpha(AlphaConvention.Straight),
            },
            Generated { Field: ProceduralField.Slice slice } => slice.Table.Content,
            Generated pass => pass.Field is ProceduralField.DepthMeters or ProceduralField.UnitNormals or ProceduralField.STMap or (Effects.Printing and not Effects.Printing.Sheet)
                or ProceduralField.Normals or ProceduralField.Surface or ProceduralField.NoiseMask
                or ProceduralField.FilmTable or Effects.Finishing.EncodeGain or Effects.Reprojection.Flow or Effects.Reprojection.Velocity ? s_values : s_colors,
            Placed or Masked => s_values,
            Filtered { Filter: ImageFilter.Film film } => new PixelContent.Colors(AlphaConvention.Associated, Some(film.Output)),
            InputPass pass when pass is Filtered or Warped or Convolved or Upscaled => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
            InputPass pass => pass.Input.Content,
        };

    private static PixelContent Uploaded(PixelContent content) => content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Straight
        ? content.WithAlpha(AlphaConvention.Associated) : content;

    // --- [ADJUSTMENTS]

    public PixelPass Opaque => Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
        ? this : new Positional(this, new PositionalOperation.Opaque());

    public PixelPass Straight => Content switch {
        PixelContent.Values => this,
        PixelContent.Colors { Alpha: var alpha } when alpha == AlphaConvention.Associated => new Positional(this, new PositionalOperation.Unpremultiply()).Opaque,
        PixelContent.Colors => Opaque,
    };

    public PixelPass WithAlpha(PixelPass source)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public PixelPass Times(PixelPass light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    public PixelPass Exposed(float stops) => stops is 0f ? this : new Point(this, Exposure(stops));

    internal static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));

    public PixelPass Graded(ColorTransform grade, float amount = 1f)
        => amount switch {
            0f => this,
            1f => new Point(this, grade),
            > 0f and < 1f when grade is ColorTransform.Affine affine => new Point(this, new ColorTransform.Affine(Matrix4x4.Lerp(Matrix4x4.Identity, affine.Matrix, amount))),
            _ => BlendingMode.Normal.Mixed(this, new Point(this, grade), amount, []).IfNone(this),
        };

    public PixelPass Recolored(PixelPass color) => new Positional(color.WithAlpha(this), new PositionalOperation.Premultiply());

    public PixelPass Through(CoordinateMap map) => new Warped(this, [new WarpSample(map, Vector4.One)]);
}
