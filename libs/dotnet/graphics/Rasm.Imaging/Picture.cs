using System.ComponentModel;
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

[Description("Draws a picture of one size from its settings and the pictures they name")]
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

        [Description("Larger picture this one is a part of, with the place of its first pixel there, from which the operation counts its places. Unset, it counts them in this one alone")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }

    public sealed class Filtered(Picture input, ImageFilter filter) : InputPass(input) {
        public ImageFilter Filter { get; } = filter;
    }

    public sealed class Warped(Picture input, Warp warp) : InputPass(input) {
        public Warp Warp { get; } = warp;

        [Description("Plane of the scene the picture holds, which says whether its numbers mix")]
        public Option<PlaneRole> Role { get; init; }
    }

    public sealed class Generated(PixelExtent extent, PictureGenerator generator) : Picture {
        public PixelExtent Extent { get; } = extent;
        public PictureGenerator Generator { get; } = generator;
    }

    [Description("A field over a picture of any size, its numbers as they stand and none held between 0 and 1")]
    public sealed class Pattern(PixelExtent extent, Field field) : Picture {
        public PixelExtent Extent { get; } = extent;
        public Field Field { get; } = field;

        [Description("Larger picture this one shows a part of, and that part")]
        public Option<(PixelExtent Extent, UnitRect Part)> Whole { get; init; }

        [Description("Sides of the whole that meet, so that a pattern closes there")]
        public (bool Across, bool Down) Closed { get; init; }

        [Description("Moment its moving fields are read at")]
        public double Seconds { get; init; }

        [Description("Time they are seen moving, over which they are averaged")]
        public double Shutter { get; init; }

        [Description("What its numbers are. Colors of a field are linear Rec.709 light times their alpha")]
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

    [Description("What masks select over a picture, from 0 to 1 in gray and at its size. A mask without a picture of its own measures this one, and no masks select everything")]
    public sealed class Masked(Picture input, Seq<Mask> masks) : InputPass(input) {
        public Seq<Mask> Masks { get; } = masks;

        [Description("Selection the first mask joins, from 0 to 1 in red")]
        public Option<Picture> Before { get; init; }
    }

    public sealed class Measured(Picture input, Measurement measurement) : InputPass(input) {
        public Measurement Measurement { get; } = measurement;

        [Description("Primaries whose light is measured")]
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

        [Description("What its numbers are. Colors times their alpha where the kernel says nothing")]
        public PixelContent Stated { get; init; } = s_colors;
    }

    private static readonly PixelContent s_values = new PixelContent.Values();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Associated);
    private static readonly PixelContent s_light = new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.LinearSrgb));

    // --- [CONTENT]

    public static Picture Of(PixelFrame frame) => new Image(new PixelSource.Frame(frame));

    public static Picture Of(IGpuResource texture, PixelContent content) => new Image(new PixelSource.Held(texture, content));

    [Description("A picture larger than it should stand in memory, read a band at a time once it is drawn. Equal keys hold equal pixels. PictureFile.Deferred makes one of a file")]
    public static Picture Of(PixelReader pixels, UInt128 key) => new Image(new PixelSource.Deferred(key, pixels.Content, IO.pure(pixels)));

    public static Picture Of(PixelFrame frame, ColorEncoding working)
        => frame.Content.Encoding.Fold(Of(frame), (source, stated) => source.Converted(stated, working));

    public Picture Converted(ColorEncoding source, ColorEncoding target)
        => source == target ? this : new Transformed(this, source.To(target)) { Encoding = target };

    public Reading<T> Read<T>(IMeasurement<T> measurement) where T : notnull {
        Measured request = measurement.Of(this);
        return new([request], found => found(request).Bind(Fin<T> (value) => value is T held ? held : Fault.Of(ImagingReason.Mismatch, request.Measurement)));
    }

    [Description("Numbers a kernel or an operation looks up, in rows of a width, or in one row without one")]
    public static Fin<Picture> Table(ReadOnlySpan<Vector4> texels, Option<int> width = default) => PixelFrame.Row(texels, new PixelContent.Values(), width).Map(Of);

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
                PositionalOperation.Channels channels when channels.Alpha == ChannelSource.SourceAlpha
                    && pass.Input.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
                    => pass.Input.Content.WithAlpha(AlphaConvention.Straight),
                PositionalOperation.Channels => pass.Input.Content,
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

    private static PixelContent Uploaded(PixelContent content) => Worked(content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Straight
        ? content.WithAlpha(AlphaConvention.Associated) : content);

    [Description("Content without the headroom a file states, as any step of a picture can move its brightest light")]
    private static PixelContent Worked(PixelContent content) => content is PixelContent.Colors { Headroom: > 1f } colors ? colors with { Headroom = 1f } : content;

    // --- [ADJUSTMENTS]

    public Picture Opaque => Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque
        ? this : new Positional(this, new PositionalOperation.AlphaConversion(AlphaConvention.Opaque));

    public Picture Straight => Content switch {
        PixelContent.Values => this,
        PixelContent.Colors { Alpha: var alpha } when alpha == AlphaConvention.Associated => new Positional(this, new PositionalOperation.AlphaConversion(AlphaConvention.Straight)).Opaque,
        PixelContent.Colors => Opaque,
    };

    public Picture WithAlpha(Picture source)
        => new Positional(this, new PositionalOperation.Channels(source, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    public Picture Times(Picture light) => BlendingMode.Multiply.Composite(Opaque, light.Opaque, 1f, []).WithAlpha(this);

    [Description("The picture times a start and so much of the red and the green of a picture of numbers")]
    internal Picture Weighed(Picture numbers, float start, float red, float green = 0f)
        => Times(new Transformed(numbers.Opaque, new ColorTransform.Affine(new(red, red, red, 0f, green, green, green, 0f, 0f, 0f, 0f, 0f, start, start, start, 1f))));

    [Description("The picture with so much of the light of another added")]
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

    public Picture Drawn(PixelKernel kernel) => new KernelRun(kernel with { Reads = ((KernelResource)this).Cons(kernel.Reads) }, new KernelOutput.Picture()).Picture();

    public Picture Through(Warp warp, Option<PlaneRole> role = default)
        => warp.Still ? this
            : (this switch {
                Retained { Input: Warped held } => Some(held),
                Warped held => Some(held),
                Frame or InputPass or Guide or Image or Generated or Pattern or Composited or Kernel => Option<Warped>.None,
            }).Bind(held => warp.After(held.Warp).Map(Picture (joined) => new Warped(held.Input, joined) { Role = held.Role || role }))
                .IfNone(() => new Warped(this, warp) { Role = role });
}

[Description("Pictures of one size at a steady rate, each made when it is drawn")]
public sealed record PictureSequence(PixelExtent Extent, [property: Description("Pictures a second")] double Rate, Func<int, Picture> Picture) {
    [Description("How many it holds. None where it has no last one")]
    public Option<int> Count { get; init; }

    [Description("What its file states beside the pictures, the light levels of a movie among it")]
    public FileMetadata Metadata { get; init; } = FileMetadata.Empty;

    [Description("Number of the picture that shows at a time, below 0 before the first")]
    public int At(NodaTime.Duration time) => At(time, Rate);

    [Description("A picture of it by number, cut to the shape of another size and scaled to it")]
    internal Picture Covering(int index, PixelExtent extent) {
        double scale = double.Max((double)extent.Width / Extent.Width, (double)extent.Height / Extent.Height);
        Size kept = new(int.Clamp((int)double.Round(extent.Width / scale, MidpointRounding.ToEven), 1, Extent.Width), int.Clamp((int)double.Round(extent.Height / scale, MidpointRounding.ToEven), 1, Extent.Height));
        Picture whole = Picture(index);
        Picture cut = kept == new Size(Extent.Width, Extent.Height)
            ? whole
            : new Rasm.Imaging.Picture.Filtered(whole, new ImageFilter.Crop(new Rectangle(new Point((Extent.Width - kept.Width) / 2, (Extent.Height - kept.Height) / 2), kept)));
        return kept == new Size(extent.Width, extent.Height) ? cut : new Rasm.Imaging.Picture.Filtered(cut, new ImageFilter.Scale(extent, Resampling.Lanczos));
    }

    [Description("Names a picture without reading it")]
    internal UInt128 Key(int index) {
        return Named(Picture(index)).IfNone((UInt128)(uint)index);

        static Option<UInt128> Named(Picture picture)
            => picture switch {
                Rasm.Imaging.Picture.Image { Source: PixelSource.Deferred read } => read.Key,
                Rasm.Imaging.Picture.Transformed { Input: var input } => Named(input),
                Rasm.Imaging.Picture.Frame or Rasm.Imaging.Picture.InputPass or Rasm.Imaging.Picture.Guide or Rasm.Imaging.Picture.Image
                    or Rasm.Imaging.Picture.Generated or Rasm.Imaging.Picture.Pattern or Rasm.Imaging.Picture.Composited or Rasm.Imaging.Picture.Kernel => None,
            };
    }

    internal static int At(NodaTime.Duration time, double rate) => int.CreateSaturating(double.Floor(time.TotalSeconds * rate + 1e-6d));
}
