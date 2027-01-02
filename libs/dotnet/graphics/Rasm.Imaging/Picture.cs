using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PictureGenerator;

public closed class Picture : KernelResource {
    public sealed class Frame : Picture;

    public closed class InputPass(Picture input) : Picture {
        public Picture Input { get; } = input;
    }

    public sealed class Retained(Picture input) : InputPass(input);

    public sealed class Guide(PlaneRole role) : Picture {
        public PlaneRole Role { get; } = role;
    }

    public sealed class Image(PixelSource source) : Picture {
        public PixelSource Source { get; } = source;
    }

    public sealed class Transformed(Picture input, ColorTransform transform) : InputPass(input) {
        public ColorTransform Transform { get; } = transform;
        internal Option<ColorEncoding> Encoding { get; init; }
    }

    public sealed class Positional(Picture input, PositionalOperation operation) : InputPass(input) {
        public PositionalOperation Operation { get; } = operation;
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }

    public sealed class Filtered(Picture input, ImageFilter filter) : InputPass(input) {
        public ImageFilter Filter { get; } = filter;
    }

    public sealed class Warped(Picture input, Warp warp) : InputPass(input) {
        public Warp Warp { get; } = warp;
        public Option<PlaneRole> Role { get; init; }
    }

    public sealed class Generated(PixelExtent extent, PictureGenerator generator) : Picture {
        public PixelExtent Extent { get; } = extent;
        public PictureGenerator Generator { get; } = generator;
    }

    public sealed class Pattern(PixelExtent extent, Field field) : Picture {
        public PixelExtent Extent { get; } = extent;
        public Field Field { get; } = field;
        public Option<(PixelExtent Extent, UnitRect Part)> Whole { get; init; }
        public (bool Across, bool Down) Closed { get; init; }
        public double Seconds { get; init; }
        public double Shutter { get; init; }
        public PixelContent Stated { get; init; } = s_light;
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
    }

    public sealed class Masked(Picture input, Seq<Mask> masks) : InputPass(input) {
        public Seq<Mask> Masks { get; } = masks;
        public Option<Picture> Before { get; init; }
    }

    public sealed class Measured(Picture input, Measurement measurement) : InputPass(input) {
        public Measurement Measurement { get; } = measurement;

        public Gamut Working => (Measurement.Working || Input.Content.Encoding.Map(static stated => stated.Gamut)).IfNone(Gamut.StandardRgb);
    }

    public sealed class Quantized(Picture input, QuantizationScheme scheme) : InputPass(input) {
        public QuantizationScheme Scheme { get; } = scheme;
    }

    public sealed class Sorted(Picture input, SortOrder order) : InputPass(input) {
        public SortOrder Order { get; } = order;
    }

    public sealed class Denoised(Picture input, DenoiseFilter<Picture> filter) : InputPass(input) {
        public DenoiseFilter<Picture> Filter { get; } = filter;
    }

    public sealed class Reconstructed(Picture input, PixelExtent extent, ViewReconstruction method) : InputPass(input) {
        public PixelExtent Extent { get; } = extent;
        public ViewReconstruction Method { get; } = method;
    }

    public sealed class Kernel(KernelRun run, int output = 0) : Picture {
        public KernelRun Run { get; } = run;
        public int Output { get; } = output;
        public PixelContent Stated { get; init; } = s_colors;
    }

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);
    private static readonly PixelContent s_light = new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.LinearSrgb));

    public PixelContent Content
        => this switch {
            Frame or Measured { Measurement: Measurement.Scope or Measurement.Histogram } => s_colors,
            Measured => s_values,
            Guide guide => guide.Role.IsColor ? s_colors : s_values,
            Image image => image.Source switch {
                PixelSource.Frame { Data: var frame } when frame.Origin.IsEmpty && frame.Size == frame.Extent => Uploaded(frame.Content),
                PixelSource.Frame { Data.Content: var content } => Worked(content.WithAlpha(AlphaConvention.Associated)),
                PixelSource.Held held => held.Content,
                PixelSource.Deferred deferred => Uploaded(deferred.Content),
            },
            Transformed point => point.Encoding.Fold(point.Input.Content, static (content, target) => content.Encoded(target)),
            Composited pass => pass.Backdrop.Content.WithAlpha(AlphaConvention.Associated),
            Positional pass => pass.Operation switch {
                PositionalOperation.Difference or PositionalOperation.Overlay or VignettePull
                    or PictureGrain
                    or ChromaKey or ThresholdMatte or PositionalOperation.ColorFill
                    => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
                PositionalOperation.Matte or EdgeSource or PositionalOperation.WorldPosition
                    or PositionalOperation.Reciprocal => s_values,
                PositionalOperation.Channels channels => pass.Input.Content switch {
                    PixelContent.Colors colors when colors.Alpha == AlphaConvention.Opaque && channels.Alpha != ChannelSource.InputAlpha => colors with { Alpha = AlphaConvention.Straight },
                    var content => content,
                },
                PositionalOperation.AlphaConversion { Convention: var held } => pass.Input.Content.WithAlpha(held),
            },
            Generated { Generator: TableSlice slice } => slice.Table.Content,
            Generated { Generator: VectorView view } => view.Reading switch {
                VectorReading.Ink when view.InkCount is 0 => new PixelContent.Colors(AlphaConvention.Associated, Some(view.Page)),
                VectorReading.Shape => new PixelContent.Values { Whole = true },
                _ => s_values,
            },
            Generated { Generator: Tiling.Laid { Plane: MosaicPlane.Pieces } } => new PixelContent.Values { Whole = true },
            Generated { Generator: Tiling.Laid { Plane: not MosaicPlane.Shown } or Tiling.Typeset { Plane: not PagePlane.Shown } } => s_values,
            Generated pass => pass.Generator is DepthMeters or UnitNormals or STMap or (Printing and not (Printing.Stage { Wanted: PrintStage.Proof } or Printing.Overprints or Printing.Captured))
                or NoiseMask or Sunlight or DamagedSignal { Moves: true }
                or FilmTable or GainMapEncoding or OpticalFlow or DifferenceMap or CameraVelocity or JoinedMotion or Depth.SurfacePicture { Counts: true } or Depth.SurfacePlane ? s_values : s_colors,
            Pattern pattern => pattern.Stated,
            Kernel kernel => kernel.Stated,
            Filtered { Filter: ReliefMap { Measure: ReliefMeasure.Carried { Load: var load } } } => load.Content.WithAlpha(AlphaConvention.Associated),
            Filtered { Filter: ReliefMap or DefocusFilter { Gives.IsSome: true } or CaptureFilter { Measures: true } or StippleFilter { Places: true } or FilmBurnFilter { Heats: true } or DefectSearch or RepairFilter { Measures: true } or PaintFilter { Surface.IsSome: true } or Brushwork or TracedWarp } => s_values,
            Masked or Sorted { Order: SortOrder.Spans { Moves: true } } => s_values,
            Filtered { Filter: FilmFilter { Wanted: FilmRole.Transmitted or FilmRole.Projected or FilmRole.Picture, Working: var working } } =>
                new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Linear(working))),
            Filtered { Filter: FilmFilter } => s_values,
            Filtered { Filter: ImageFilter.Scale or ImageFilter.Crop or ImageFilter.Transpose, Input.Content: PixelContent.Colors { Alpha: var alpha } content } when alpha == AlphaConvention.Straight => content,
            InputPass pass when pass is Filtered or Warped or Convolved or Reconstructed => pass.Input.Content.WithAlpha(AlphaConvention.Associated),
            InputPass pass => pass.Input.Content,
        };

    public Picture Opaque => Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
        ? this : new Positional(this, new PositionalOperation.AlphaConversion(AlphaConvention.Opaque));

    public Picture Straight => Content switch {
        PixelContent.Values => this,
        PixelContent.Colors { Alpha: var alpha } when alpha == AlphaConvention.Associated => new Positional(this, new PositionalOperation.AlphaConversion(AlphaConvention.Straight)).Opaque,
        PixelContent.Colors => Opaque,
    };

    // --- [CONTENT]

    public static Picture Of(PixelFrame frame) => new Image(new PixelSource.Frame(frame));
    public static Picture Of(IGpuResource texture, PixelContent content) => new Image(new PixelSource.Held(texture, content));
    public static Picture Of(PixelReader pixels, UInt128 key) => new Image(new PixelSource.Deferred(key, pixels.Content, IO.pure(pixels)));

    public static Picture Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Fold(Of(frame), (source, stated) => source.Converted(stated, working));

    public Picture Converted(ColorEncoding source, ColorEncoding target)
        => source == target ? this : new Transformed(this, source.To(target)) { Encoding = target };

    public Picture Scaled(PixelExtent source, PixelExtent target, Option<Resampling> sampling = default, Option<(PixelExtent Extent, Point Origin)> window = default)
        => source == target && window.IsNone ? this : new Filtered(this, new ImageFilter.Scale(target, sampling.IfNone(Resampling.Linear)) { Window = window });

    internal Picture Blurred(double sigma, WrapMode border) => sigma > 0d ? new Filtered(this, new ImageFilter.Gaussian(sigma, border)) : this;

    internal Picture Covering(PixelExtent source, PixelExtent target) {
        double scale = double.Max((double)target.Width / source.Width, (double)target.Height / source.Height);
        Size kept = new(int.Clamp((int)double.Round(target.Width / scale, MidpointRounding.ToEven), 1, source.Width), int.Clamp((int)double.Round(target.Height / scale, MidpointRounding.ToEven), 1, source.Height));
        Picture cut = kept == new Size(source.Width, source.Height)
            ? this
            : new Filtered(this, new ImageFilter.Crop(new Rectangle(new Point((source.Width - kept.Width) / 2, (source.Height - kept.Height) / 2), kept)));
        return kept == new Size(target.Width, target.Height) ? cut : new Filtered(cut, new ImageFilter.Scale(target, Resampling.Lanczos));
    }

    public Reading<T> Read<T>(IMeasurement<T> measurement) where T : notnull {
        Measured request = measurement.Of(this);
        return new([request], found => found(request).Bind(Fin<T> (value) => value is T held ? held : Fault.Of(ImagingReason.Mismatch, request.Measurement)));
    }

    public static Fin<Picture> Table(ReadOnlySpan<Vector4> texels, Option<int> width = default) => PixelFrame.Row(texels, new PixelContent.Values(), width).Map(Of);

    private static PixelContent Uploaded(PixelContent content) => Worked(content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Straight
        ? content.WithAlpha(AlphaConvention.Associated) : content);

    private static PixelContent Worked(PixelContent content) => content is PixelContent.Colors { Headroom: > 1f } colors ? colors with { Headroom = 1f } : content;

    // --- [ADJUSTMENTS]

    public Picture WithAlpha(Picture source, Option<ChannelSource> channel = default)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, channel.IfNone(ChannelSource.SourceAlpha)));

    internal Picture Channel(ChannelSource source) => new Positional(this, new PositionalOperation.Channels(this, source, source, source, source)).Opaque;

    public Picture Times(Picture light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    internal Picture Weighed(Picture numbers, float start, float red, float green = 0f)
        => Times(new Transformed(numbers.Opaque, new ColorTransform.Affine(new(red, red, red, 0f, green, green, green, 0f, 0f, 0f, 0f, 0f, start, start, start, 1f))));

    public Picture Plus(Picture light, float amount = 1f) => BlendingMode.Normal.Layered(this, light, amount, [], addsLight: true);

    public Picture Exposed(float stops) => stops is 0f ? this : new Transformed(this, Exposure(stops));

    internal static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));

    public Picture Graded(ColorTransform grade, float amount = 1f)
        => amount switch {
            0f => this,
            1f => new Transformed(this, grade),
            > 0f and < 1f when grade is ColorTransform.Affine affine => new Transformed(this, new ColorTransform.Affine(Matrix4x4.Lerp(Matrix4x4.Identity, affine.Matrix, amount))),
            _ => BlendingMode.Normal.Mixed(this, new Transformed(this, grade), amount, []).IfNone(this),
        };

    public Picture Recolored(Picture color) => new Positional(color.WithAlpha(this), new PositionalOperation.AlphaConversion(AlphaConvention.Associated));

    public Picture Drawn(PixelKernel kernel) => new KernelRun(kernel with { Reads = this.Cons(kernel.Reads) }, new KernelOutput.Picture()).Picture();

    public Picture Through(Warp warp, Option<PlaneRole> role = default)
        => warp.Still ? this
            : (this switch {
                Retained { Input: Warped held } => Some(held),
                Warped held => Some(held),
                Frame or InputPass or Guide or Image or Generated or Pattern or Composited or Kernel => Option<Warped>.None,
            }).Bind(held => warp.After(held.Warp).Map(Picture (joined) => new Warped(held.Input, joined) { Role = held.Role || role }))
                .IfNone(() => new Warped(this, warp) { Role = role });
}

public sealed record PictureSequence(PixelExtent Extent, double Rate, Func<int, Picture> Picture) {
    public Option<int> Count { get; init; }
    public FileMetadata Metadata { get; init; } = FileMetadata.Empty;

    public int At(NodaTime.Duration time) => At(time, Rate);

    internal static int At(NodaTime.Duration time, double rate) => int.CreateSaturating(double.Floor(time.TotalSeconds * rate + 1e-6d));

    internal UInt128 Key(int index) {
        return Named(Picture(index)).IfNone((UInt128)(uint)index);

        static Option<UInt128> Named(Picture picture)
            => picture switch {
                Picture.Image { Source: PixelSource.Deferred read } => read.Key,
                Picture.Image { Source: PixelSource.Frame frame } => frame.Data.Digest,
                Picture.Transformed { Input: var input } => Named(input),
                Imaging.Picture.Frame or Imaging.Picture.InputPass or Imaging.Picture.Guide or Imaging.Picture.Image
                    or Imaging.Picture.Generated or Imaging.Picture.Pattern or Imaging.Picture.Composited or Imaging.Picture.Kernel => None,
            };
    }
}
