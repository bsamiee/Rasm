using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A measurement that answers with this type of value")]
public interface IMeasurement<T> where T : notnull {
    public Picture.Measured Of(Picture picture);
}

public closed record Measurement {
    [Description("Four measures of each pixel over all that count: red, green, blue and light, unless others are asked for")]
    public sealed record Statistics(
        imaging_measure X = imaging_measure.red, imaging_measure Y = imaging_measure.green, imaging_measure Z = imaging_measure.blue, imaging_measure W = imaging_measure.light)
        : Measurement, IMeasurement<PixelStatistics> {
        [Description("Counts light in stops over middle gray")]
        public bool Stops { get; init; }

        [Description("Share of the pixels left out as the darkest")]
        public Fraction Darkest { get; init; }

        [Description("Share of the pixels left out as the lightest")]
        public Fraction Lightest { get; init; }

        [Description("Share of its weight a pixel loses outside the middle half of the region")]
        public Fraction Centered { get; init; }

        [Description("Exponent of light in the weight of a pixel, 0 to leave it out")]
        public float LightPower { get; init; }

        [Description("Exponent of the spread between the channels in that weight, 0 to leave it out")]
        public float ChromaPower { get; init; }

        [Description("What the two powers are multiplied by")]
        public float Gain { get; init; } = 1f;

        [Description("What is added to them. A pixel whose weight falls below 0 does not count")]
        public float Offset { get; init; }
    }

    [Description("What a measure reaches at shares of the pixels, from 0 for the least to 1 for the greatest")]
    public sealed record Percentiles(params Seq<Fraction> Shares) : Measurement, IMeasurement<Seq<float>> {
        public imaging_measure Of { get; init; } = imaging_measure.light;
    }

    [Description("One statistic of the light in a single texel, for the color steps that read it")]
    public sealed record Luminance(FrameStatistic Statistic) : Measurement, IMeasurement<Vector4>;

    [Description("Darkest and lightest light in each cell of a grid, between two shares of its pixels, and nothing for a cell without a covered pixel")]
    public sealed record Tones(PixelExtent Grid, Fraction Low, Fraction High) : Measurement, IMeasurement<ReadOnlyMemory2D<Option<LevelRange>>>;

    [Description("Pixels with a channel below the low level, or at the high one or above it")]
    public sealed record Clipping(LevelRange Levels) : Measurement, IMeasurement<ClippedPixels>;

    [Description("How far a picture lies from a reference of its size, and where it lies furthest")]
    public sealed record Difference(Picture Reference) : Measurement, IMeasurement<PictureDifference> {
        [Description("Share of the pixels that lie no further than the quantile in the answer")]
        public Fraction Quantile { get; init; } = Fraction.MaxValue;

        [Description("Side of the square the difference is averaged over before the furthest place is looked for")]
        public Option<ShortSideLength> Window { get; init; }

        [Description("Size that place is looked for at, no larger than the picture")]
        public Option<PixelExtent> Analysis { get; init; }

        [Description("Part of the picture it is looked for in")]
        public UnitRect Interior { get; init; } = UnitRect.Unit;
    }

    [Description("Pixels in each bin of red, green, blue and light")]
    public sealed record Histogram(HistogramScale Scale) : Measurement, IMeasurement<Seq<ReadOnlyMemory<uint>>>;

    [Description("Pixels in each cell of a scope, one plane for each signal it plots")]
    public sealed record Scope(VideoScope Kind) : Measurement, IMeasurement<Seq<ReadOnlyMemory2D<float>>>;

    [Description("Cell of a scope each pixel falls in, whether or not it counts")]
    public sealed record ScopeCells(VideoScope Kind) : Measurement, IMeasurement<Analysis.ScopeCells>;

    [Description("Colors the picture holds most of, each with its share and its place. Two that look alike but for their brightness count as one")]
    public sealed record Palette(int Size) : Measurement, IMeasurement<Color.Palette>;

    [Description("Where the light of a picture comes from, how large and how warm it is, and how sure that is. Normals or a depth make it surer and tell the size, and so does a subject in Within, whose outline stands in for its shape")]
    public sealed record Lighting : Measurement, IMeasurement<MeasuredLighting> {
        [Description("Unit vectors of the surfaces in the world of the camera, or right, up and toward the viewer without a camera")]
        public Option<Picture> Normals { get; init; }

        [Description("Meters to the surface of each pixel, which takes a camera")]
        public Option<Picture> Depth { get; init; }

        public Option<Camera> Camera { get; init; }

        [Description("Light on the scene as a share of the full light, as from a render or a lamp taken out of the scene. An estimate made from the picture itself flattens the shading the way is read from")]
        public Option<Picture> Present { get; init; }

        [Description("Difference of hue and chroma over lightness at which two places stop counting as one substance")]
        [Range(0.001f, 1f), Usual(0.03d, 0.12d)] public float Likeness { get; init; } = 0.06f;

        [Description("Angle of the light toward the viewer, assumed where only the picture is given, as that does not tell it")]
        [Range(0d, double.Pi / 2d), Usual(0.35d, 1.05d)] public UnitsNet.Angle Height { get; init; } = UnitsNet.Angle.FromRadians(0.7m);

        [Description("Time since the last frame of a clip, zero to begin again as after a cut, and the time in which a reading covers 63% of a change. The history of the frame keeps what came before")]
        public Option<(NodaTime.Duration Interval, NodaTime.Duration Settling)> Clip { get; init; }

        internal bool Shaped => Within.IsSome || Normals.IsSome || Depth.IsSome;
    }

    [Description("Noise of the picture at so many sizes of grain, each twice as coarse as the one before, from the parts of it that are smooth. A small picture holds fewer")]
    public sealed record Noise([property: Range(1, 12)] int Levels = 5) : Measurement, IMeasurement<NoiseProfile> {
        [Description("Share of the picture smooth enough to show noise alone")] public Fraction Smooth { get; init; } = Fraction.Clamped(0.25f);

        [Description("Light at which a channel stops recording")] public float Clipping { get; init; } = float.PositiveInfinity;
    }

    [Description("Mean color of each patch of a chart")]
    public sealed record Patches(ChartPlacement Placement) : Measurement, IMeasurement<ChartSamples>;

    [Description("Part of the picture that is measured")]
    public UnitRect Region { get; init; } = UnitRect.Unit;

    [Description("How much each pixel counts, from 0 to 1 in the red of a picture that covers the measured one at any size. Coverage and Picture.Masked draw one. None counts every covered pixel alike")]
    public Option<Picture> Within { get; init; }

    [Description("Primaries whose light is measured. None takes those the picture states, or Rec.709 where it states none")]
    public Option<Gamut> Working { get; init; }

    public Picture.Measured Of(Picture picture) => new(picture, this);
}

[Description("Four measures of a picture, each in a lane of its own. Without others asked for, W is light")]
public sealed record PixelStatistics(Vector4 Mean, Vector4 Deviation, Vector4 Least, Vector4 Greatest) {
    [Description("Pixels that count")]
    public required int Count { get; init; }

    [Description("Share they are of the region")]
    public required Fraction Share { get; init; }

    [Description("Middle of their weight")]
    public required UnitPoint Place { get; init; }

    [Description("Deviation of their weight from there, across and down, in shares of the picture")]
    public required Vector2 Spread { get; init; }

    [Description("Where the first measure is greatest")]
    public required UnitPoint Peak { get; init; }
}

[Description("Error of the channel furthest off, for the quantile and the peak, and of all three on average for the mean")]
public sealed record PictureDifference(UnitPoint Place, float Peak, float Quantile, float Mean) {
    [Description("Peak signal over the error in decibels, infinite where the pictures are equal")]
    public required double Psnr { get; init; }

    [Description("Root mean square of the error over that of the reference, none for a black one")]
    public required Option<double> Nrmse { get; init; }
}

[Description("Shares of the pixels that count, in red, in green, in blue and, as W, in any of the three")]
public sealed record ClippedPixels(Vector4 Below, Vector4 Above, Vector4 Either) {
    [Description("Pixels that count")]
    public required int Count { get; init; }
}

public sealed record ScopeCells(PixelExtent Plot, ReadOnlyMemory2D<Vector4> Cells) {
    private Vector2 Whole => new(Cells.Width, Cells.Height);

    public int At(UnitPoint place, int plane) {
        Vector2 pixel = Vector2.Min(Vector2.Truncate(place.Vector * Whole), Whole - Vector2.One);
        return (int)Cells.Span[(int)pixel.Y, (int)pixel.X][plane];
    }

    [Description("Parts of the picture whose pixels fall in one cell, looked for between two columns where a scope keeps the columns of the picture")]
    public Seq<UnitRect> Parts(int cell, int plane, Option<(int First, int End)> columns = default) {
        (int first, int end) = columns.IfNone((0, Cells.Width));
        return toSeq(from row in Enumerable.Range(0, Cells.Height)
                     from run in Enumerable.Range(first, end - first).Where(column => Cells.Span[row, column][plane] == cell)
                         .Select(static (column, position) => (Gap: column - position, Column: column)).GroupBy(static hit => hit.Gap, static hit => hit.Column)
                     select new UnitRect(UnitPoint.Clamped(new Vector2(run.First(), row) / Whole), UnitPoint.Clamped(new Vector2(run.Last() + 1, row + 1) / Whole))).Strict();
    }
}

[Description("A value to read from pictures and from the rows of kernels. Readings combine into one, which a renderer takes in one pass")]
public sealed record Reading<T> : K<Reading, T> {
    private readonly Func<Func<KernelResource, Fin<object>>, Fin<T>> _value;

    internal Reading(Seq<KernelResource> reads, Func<Func<KernelResource, Fin<object>>, Fin<T>> value) => (Reads, _value) = (reads, value);

    [Description("Measured pictures and rows it asks a renderer for")]
    public Seq<KernelResource> Reads { get; }

    public Reading<TResult> Map<TResult>(Func<T, TResult> map) => new(Reads, found => _value(found).Map(map));

    [Description("The value, or none where no pixel counts, which otherwise fails every reading it is combined with")]
    public Reading<Option<T>> ToOption()
        => new(Reads, found => _value(found).Match<Fin<Option<T>>>(
            Succ: static value => Some(value),
            Fail: static error => error.HasReason(ImagingReason.NoSamples) ? Option<T>.None : error));

    [Description("The value, from what a renderer found: the answer of each measurement, and the bytes of rows as ReadOnlyMemory<byte>")]
    public Fin<T> From(Func<KernelResource, Fin<object>> found) => _value(found);
}

public sealed class Reading : Applicative<Reading> {
    public static K<Reading, TValue> Pure<TValue>(TValue value) => new Reading<TValue>([], _ => value);

    public static K<Reading, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Reading, TSource> ma) => ma.As().Map(f);

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, K<Reading, TSource> ma) {
        Reading<Func<TSource, TResult>> left = mf.As();
        Reading<TSource> right = ma.As();
        return new Reading<TResult>((left.Reads + right.Reads).Distinct(),
            found => (left.From(found), right.From(found)).Apply(static (map, value) => map(value)).As());
    }

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, Memo<Reading, TSource> ma) => Apply(mf, ma.Value);
}

public enum LightingStyle {
    [Description("Dark, or with deep shadow against the light")] LowKey,
    MiddleKey,
    [Description("Bright, with shadows filled to within two stops")] HighKey,
}

[Description("Light of a picture, its colors linear in the primaries it was measured in")]
public sealed record MeasuredLighting {
    [Description("Unit vector toward the light: right, up and toward the viewer. Below 0 the last one is a light from behind")]
    public required Vector3 Direction { get; init; }

    [Description("Angle around the picture within which the light lay in two of three scenes the estimate was measured on, half a turn where nothing tells")]
    public required UnitsNet.Angle TurnSpread { get; init; }

    [Description("The same angle toward or away from the viewer")]
    public required UnitsNet.Angle HeightSpread { get; init; }

    [Description("Half the angle the light fills")]
    public required UnitsNet.Angle AngularRadius { get; init; }

    [Description("Angle within which that half angle lay in two of three scenes, a quarter turn where only the picture is given, as nothing in it tells the size")]
    public required UnitsNet.Angle SizeSpread { get; init; }

    [Description("What a surface that faces the light shows of it, already dimmed by its paint")]
    public required Vector3 Lamp { get; init; }

    [Description("What every surface shows of the light from everywhere else")]
    public required Vector3 Surround { get; init; }

    [Description("Mean color of the brightest 15 percent")]
    public required Vector3 Key { get; init; }

    [Description("Mean color from the 35th to the 60th percent")]
    public required Vector3 Fill { get; init; }

    [Description("Mean color of the darkest 15 percent")]
    public required Vector3 Ambient { get; init; }

    [Description("Mean color of the brightest part outside the middle")]
    public required Option<Vector3> Rim { get; init; }

    [Description("Temperature of the key, none where it is no color of a glowing body")]
    public required Option<Temperature> Temperature { get; init; }

    [Description("Distance in u'v' between the key and the mean of all, the two answers for the color of the light. Paint decides it where they lie apart")]
    public required float ColorGap { get; init; }

    [Description("Stops from fill to key")]
    public required float Ratio { get; init; }

    [Description("Stops from the 5th to the 95th percent")]
    public required float Range { get; init; }

    [Description("Stops that bring the mean to middle gray")]
    public required float Exposure { get; init; }

    public required float Mean { get; init; }

    [Description("Difference of light between the two sides, over their sum")]
    public required float Split { get; init; }

    [Description("Stops by which what surrounds the middle outshines it")]
    public required float Backlight { get; init; }

    [Description("Steepest change of light within one substance, in stops over a 96th of the longer side")]
    public required float Steepest { get; init; }

    public required LightingStyle Style { get; init; }

    [Description("The light as a lamp in the world of the camera, for a scene whose surfaces return a share of the light that falls on them")]
    public RelightLamp LampIn(Camera camera, float albedo = 0.18f, Option<Gamut> working = default) {
        float peak = float.Max(float.Max(Lamp.X, float.Max(Lamp.Y, Lamp.Z)), float.Epsilon);
        return new(new LampPlace.Toward(Vector3.TransformNormal(Direction, camera.ViewToWorld))) {
            Color = new Unicolour(working.IfNone(Gamut.StandardRgb).Configuration, ColourSpace.RgbLinear, Lamp.X / peak, Lamp.Y / peak, Lamp.Z / peak),
            Intensity = peak * float.Pi / albedo, AngularRadius = AngularRadius,
        };
    }

    [Description("Colored lights among the two widest colors of the picture, the one on the side of the light first")]
    public Seq<PaletteColor> Gels(Palette palette)
        => toSeq(palette.Colors.Take(2)
            .Filter(static color => Gamut.StandardRgb.Linear(color.Color) switch { var light => new Unicolour(ColourSpace.Rgb, light.X, light.Y, light.Z).Hsb.S >= 0.18d })
            .OrderByDescending(color => Vector2.Dot(color.Place.IfNone(Vector2.Zero) * new Vector2(1f, -1f), new Vector2(Direction.X, Direction.Y))));
}

public sealed record FlowSettings {
    public static FlowSettings Default { get; } = new();

    [Description("Lightness step per pixel below which a patch takes the motion around it")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Contrast { get; init; } = 0.004f;

    [Description("Lightness error at which a pixel loses half its say")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Outlier { get; init; } = 0.12f;

    [Description("Refinements of each vector")]
    [Range(1, 32)] public int Steps { get; init; } = 3;

    [Description("Pixels both directions may disagree by and still be trusted")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float Tolerance { get; init; } = 0.5f;

    [Description("Share of its length a vector may disagree by on top")]
    [Range(0f, 1f)] public float Relative { get; init; } = 0.02f;

    [Description("Share of the textured picture that has to agree for both to be one shot, 0 to find no cut")]
    [Range(0f, 1f)] public float Cut { get; init; } = 0.25f;

    [Description("Farthest motion between the pictures")]
    public ShortSideLength Reach { get; init; } = ShortSideLength.Create(0.12f);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readings {
    extension<T>(K<Reading, T> reading) {
        public Reading<T> As() => (Reading<T>)reading;
    }
}
