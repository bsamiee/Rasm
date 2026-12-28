using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public closed class Picture : KernelResource {
    public sealed class Frame : Picture;

    public closed class InputPass(Picture input) : Picture {
        public Picture Input { get; } = input;
    }

    public sealed class Retained(Picture input) : InputPass(input);

    public sealed class Guide(PlaneRole role) : Picture {
        public PlaneRole Role { get; } = role;
    }

    public sealed class Image(ImageSource source) : Picture {
        public ImageSource Source { get; } = source;
    }

    public sealed class Point(Picture input, ColorTransform transform) : InputPass(input) {
        public ColorTransform Transform { get; } = transform;
        internal Option<ColorEncoding> Encoding { get; init; }
    }

    public sealed class Positional(Picture input, PositionalOperation operation) : InputPass(input) {
        public PositionalOperation Operation { get; } = operation;
    }

    public sealed class Filtered(Picture input, ImageFilter filter) : InputPass(input) {
        public ImageFilter Filter { get; } = filter;
    }

    public sealed class Warped(Picture input, Warp warp) : InputPass(input) {
        public Warp Warp { get; } = warp;

        [Description("Plane of the scene the picture holds, which says whether its numbers mix")]
        public Option<PlaneRole> Role { get; init; }
    }

    public sealed class Generated(PixelExtent extent, ProceduralField procedure) : Picture {
        public PixelExtent Extent { get; } = extent;
        public ProceduralField Field { get; } = procedure;
    }

    public sealed class Convolved(Picture input, Picture spread, WrapMode border) : InputPass(input) {
        public Picture Spread { get; } = spread;
        public WrapMode Border { get; } = border;
    }

    public sealed class Composited(Picture backdrop, Picture layer, BlendingMode mode, float opacity, Seq<Mask> masks, AlphaComposition alpha, BlendingSpace space) : Picture {
        public Picture Backdrop { get; } = backdrop;
        public Picture Layer { get; } = layer;
        public BlendingMode Mode { get; } = mode;
        public float Opacity { get; } = opacity;
        public Seq<Mask> Masks { get; } = masks;
        public AlphaComposition Alpha { get; } = alpha;
        public BlendingSpace Space { get; } = space;
        public Option<Picture> Transmission { get; init; }
        public uint Seed { get; init; }
        public Option<Picture> Matte { get; } = Masked.Of(backdrop, masks);
    }

    public sealed class Masked : InputPass {
        private const int Most = 4;

        public Seq<Mask> Masks { get; }
        public Option<Picture> Before { get; private init; }

        private Masked(Picture input, Seq<Mask> masks) : base(input) => Masks = masks;

        public static Option<Picture> Of(Picture canvas, Seq<Mask> masks) {
            Picture input = masks.Traverse(static mask => mask.Matte).As().Bind(static mattes => mattes.Head).IfNone(canvas);
            return toSeq(masks.Chunk(Most)).Fold(Option<Picture>.None, (before, held) => new Masked(input, toSeq(held)) { Before = before });
        }
    }

    public sealed class Measured(Picture input, Measurement measurement) : InputPass(input) {
        public Measurement Measurement { get; } = measurement;
    }

    public sealed class Quantized(Picture input, QuantizationScheme scheme) : InputPass(input) {
        public QuantizationScheme Scheme { get; } = scheme;
    }

    public sealed class Sorted(Picture input, SortOrder order) : InputPass(input) {
        public SortOrder Order { get; } = order;
    }

    public sealed class Denoised(Picture input, DenoiseFilter<Picture> filter, DenoiseQuality quality) : InputPass(input) {
        public DenoiseFilter<Picture> Filter { get; } = filter;
        public DenoiseQuality Quality { get; } = quality;
        public Option<uint> MemoryBudgetMiB { get; init; }
    }

    public sealed class Reconstructed(Picture input, PixelExtent extent, ViewReconstruction method) : InputPass(input) {
        public PixelExtent Extent { get; } = extent;
        public ViewReconstruction Method { get; } = method;
    }

    public sealed class Kernel(KernelRun run, int output = 0) : Picture {
        public KernelRun Run { get; } = run;
        public int Output { get; } = output;
    }

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);

    // --- [CONTENT]

    public static Picture Of(PixelFrame frame) => new Image(new ImageSource.Frame(frame));

    public static Picture Of(IGpuResource texture, PixelContent content) => new Image(new ImageSource.Held(texture, content));

    public static Picture Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Fold(Of(frame), (source, stated) => source.Converted(stated, working));

    public Picture Converted(ColorEncoding source, ColorEncoding target)
        => source == target ? this : new Point(this, source.To(target)) { Encoding = target };

    public Reading<T> Read<T>(IMeasurement<T> measurement) where T : notnull {
        Measured request = measurement.Of(this);
        return new([request], found => found(request).Bind(static value => value is T held ? Some(held) : None).ToFin(Fault.Of(ImagingReason.Missing, request.Measurement)));
    }

    public static Fin<Picture> Table(ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).Map(Of);

    public PixelContent Content
        => this switch {
            Frame or Kernel or Measured { Measurement: Measurement.Scope or Measurement.Histogram } => s_colors,
            Measured => s_values,
            Guide guide => guide.Role.IsColor ? s_colors : s_values,
            Image image => image.Source switch {
                ImageSource.Frame { Data: var frame } when frame.Origin.IsEmpty && frame.Size == frame.Extent => Uploaded(frame.Content),
                ImageSource.Frame { Data.Content: var content } => content.WithAlpha(AlphaConvention.Associated),
                ImageSource.File file => file.Content.Map(Uploaded).IfNone(s_colors),
                ImageSource.Held held => held.Content,
                ImageSource.Deferred deferred => Uploaded(deferred.Content),
            },
            Point point => point.Encoding.Fold(point.Input.Content, static (content, target) => content.Encoded(target)),
            Composited pass => pass.Backdrop.Content.WithAlpha(AlphaConvention.Associated),
            Positional pass => pass.Operation switch {
                PositionalOperation.Difference or PositionalOperation.Contours or PositionalOperation.Isolation or PositionalOperation.Pull
                    or PositionalOperation.PhotonNoise or PositionalOperation.PictureGrain or PositionalOperation.BrightPass
                    or PositionalOperation.PictureDamage or PositionalOperation.FlickerGain
                    or PositionalOperation.ChromaKey or PositionalOperation.ThresholdMatte or PositionalOperation.ColorFill or PositionalOperation.Premultiply
                    => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
                PositionalOperation.Matte or PositionalOperation.EdgeSource or PositionalOperation.WorldPosition or PositionalOperation.BokehDepth
                    or PositionalOperation.Reciprocal => s_values,
                PositionalOperation.Channels channels when channels.Alpha == ChannelSource.SourceAlpha
                    && pass.Input.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
                    => pass.Input.Content.WithAlpha(AlphaConvention.Straight),
                PositionalOperation.Channels => pass.Input.Content,
                PositionalOperation.Opaque => pass.Input.Content.WithAlpha(AlphaConvention.Opaque),
                PositionalOperation.Unpremultiply => pass.Input.Content.WithAlpha(AlphaConvention.Straight),
            },
            Generated { Field: ProceduralField.Slice slice } => slice.Table.Content,
            Generated pass => pass.Field is ProceduralField.DepthMeters or ProceduralField.UnitNormals or ProceduralField.STMap or (Print.Printing and not (Print.Printing.Stage { Wanted: Print.PrintStage.Proof } or Print.Printing.Overprints or Print.Printing.Captured))
                or ProceduralField.Normals or ProceduralField.Surface or ProceduralField.NoiseMask
                or ProceduralField.FilmTable or ProceduralField.FlickerStops or Filters.Finishing.EncodeGain or Depth.Reprojection.Flow or Depth.Reprojection.Velocity ? s_values : s_colors,
            Filtered { Filter: ImageFilter.ReliefMap { Measure: ReliefMeasure.Carried { Load: var load } } } => load.Content.WithAlpha(AlphaConvention.Associated),
            Filtered { Filter: ImageFilter.ReliefMap } => s_values,
            Masked => s_values,
            Filtered { Filter: ImageFilter.Film film } => new PixelContent.Colors(AlphaConvention.Associated, Some(film.Output)),
            InputPass pass when pass is Filtered or Warped or Convolved or Reconstructed => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
            InputPass pass => pass.Input.Content,
        };

    private static PixelContent Uploaded(PixelContent content) => content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Straight
        ? content.WithAlpha(AlphaConvention.Associated) : content;

    // --- [ADJUSTMENTS]

    public Picture Opaque => Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
        ? this : new Positional(this, new PositionalOperation.Opaque());

    public Picture Straight => Content switch {
        PixelContent.Values => this,
        PixelContent.Colors { Alpha: var alpha } when alpha == AlphaConvention.Associated => new Positional(this, new PositionalOperation.Unpremultiply()).Opaque,
        PixelContent.Colors => Opaque,
    };

    public Picture WithAlpha(Picture source)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public Picture Times(Picture light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    public Picture Exposed(float stops) => stops is 0f ? this : new Point(this, Exposure(stops));

    internal static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));

    public Picture Graded(ColorTransform grade, float amount = 1f)
        => amount switch {
            0f => this,
            1f => new Point(this, grade),
            > 0f and < 1f when grade is ColorTransform.Affine affine => new Point(this, new ColorTransform.Affine(Matrix4x4.Lerp(Matrix4x4.Identity, affine.Matrix, amount))),
            _ => BlendingMode.Normal.Mixed(this, new Point(this, grade), amount, []).IfNone(this),
        };

    public Picture Recolored(Picture color) => new Positional(color.WithAlpha(this), new PositionalOperation.Premultiply());

    public Picture Drawn(PixelKernel kernel) => new KernelRun(kernel with { Reads = ((KernelResource)this).Cons(kernel.Reads) }, new KernelOutput.Picture()).Picture();

    public Picture Through(Warp warp, Option<PlaneRole> role = default)
        => warp.Still ? this
            : (this switch {
                Retained { Input: Warped held } => Some(held),
                Warped held => Some(held),
                _ => Option<Warped>.None,
            }).Bind(held => warp.After(held.Warp).Map(Picture (joined) => new Warped(held.Input, joined) { Role = held.Role || role }))
                .IfNone(() => new Warped(this, warp) { Role = role });
}
