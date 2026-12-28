using System.ComponentModel.DataAnnotations;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IMeasurement<T> where T : notnull {
    public Picture.Measured Of(Picture picture);
}

public sealed record SteadyReading(
    NodaTime.Duration Interval,
    NodaTime.Duration Rise, NodaTime.Duration Fall) {
    public LevelRange Within { get; init; } = new(float.NegativeInfinity, float.PositiveInfinity);
}

public closed record Measurement {
    public sealed record Statistics(
        PixelMeasure X = PixelMeasure.Red, PixelMeasure Y = PixelMeasure.Green, PixelMeasure Z = PixelMeasure.Blue, PixelMeasure W = PixelMeasure.Light)
        : Measurement, IMeasurement<PixelStatistics> {
        public bool Stops { get; init; }

        public Fraction Darkest { get; init; }

        public Fraction Lightest { get; init; }

        public Fraction Centered { get; init; }

        public float LightPower { get; init; }

        public float ChromaPower { get; init; }

        public float Gain { get; init; } = 1f;

        public float Offset { get; init; }

        public Option<SteadyReading> Steady { get; init; }
    }

    public sealed record Percentiles(params Seq<Fraction> Shares) : Measurement, IMeasurement<Seq<float>> {
        public PixelMeasure Measure { get; init; } = PixelMeasure.Light;
    }

    public sealed record Luminance(FrameStatistic Statistic) : Measurement, IMeasurement<Vector4> {
        public Option<SteadyReading> Steady { get; init; }
    }

    public sealed record Tones(PixelExtent Grid, Fraction Low, Fraction High) : Measurement, IMeasurement<ReadOnlyMemory2D<Option<LevelRange>>>;

    public sealed record Clipping(LevelRange Levels) : Measurement, IMeasurement<ClippedPixels>;

    public sealed record Difference(Picture Reference) : Measurement, IMeasurement<PictureDifference> {
        public Fraction Quantile { get; init; } = Fraction.MaxValue;

        public Option<ShortSideLength> Window { get; init; }

        public Option<PixelExtent> Analysis { get; init; }

        public UnitRect Interior { get; init; } = UnitRect.Unit;
    }

    public sealed record Histogram(HistogramScale Scale) : Measurement, IMeasurement<Seq<ReadOnlyMemory<uint>>>;

    public sealed record Scope(VideoScope Kind) : Measurement, IMeasurement<Seq<ReadOnlyMemory2D<float>>>;

    public sealed record ScopeCells(VideoScope Kind) : Measurement, IMeasurement<Analysis.ScopeCells>;

    public sealed record Palette(int Size) : Measurement, IMeasurement<Color.Palette>;

    public sealed record Lighting : Measurement, IMeasurement<MeasuredLighting> {
        public Option<Picture> Normals { get; init; }

        public Option<Picture> Depth { get; init; }

        public Option<Camera> Camera { get; init; }

        public Option<Picture> Present { get; init; }

        [Range(0.001f, 1f)][Usual(0.03d, 0.12d)] public float Likeness { get; init; } = 0.06f;

        [Range(0d, double.Pi / 2d)][Usual(0.35d, 1.05d)] public UnitsNet.Angle Height { get; init; } = UnitsNet.Angle.FromRadians(0.7m);

        public Option<(NodaTime.Duration Interval, NodaTime.Duration Settling)> Clip { get; init; }

        public bool Shaped => Within.IsSome || Normals.IsSome || Depth.IsSome;
    }

    public sealed record Noise([property: Range(1, 12)] int Levels = 5) : Measurement, IMeasurement<NoiseProfile> {
        public Fraction Smooth { get; init; } = Fraction.Clamped(0.25f);

        public float ClippingLevel { get; init; } = float.PositiveInfinity;
    }

    public sealed record Patches(ChartPlacement Placement) : Measurement, IMeasurement<ChartSamples>;

    public UnitRect Region { get; init; } = UnitRect.Unit;

    public Option<Picture> Within { get; init; }

    public Option<Gamut> Working { get; init; }

    public Picture.Measured Of(Picture picture) => new(picture, this);
}

public sealed record PixelStatistics(Vector4 Mean, Vector4 Deviation, Vector4 Least, Vector4 Greatest) {
    public required int Count { get; init; }

    public required Fraction Share { get; init; }

    public required UnitPoint Place { get; init; }

    public required Vector2 Spread { get; init; }

    public required UnitPoint Peak { get; init; }
}

public sealed record PictureDifference(UnitPoint Place, float Peak, float Quantile, float Mean) {
    public required double Psnr { get; init; }

    public required Option<double> Nrmse { get; init; }
}

public sealed record ClippedPixels(Vector4 Below, Vector4 Above, Vector4 Either) {
    public required int Count { get; init; }
}

public sealed record ScopeCells(PixelExtent Plot, ReadOnlyMemory2D<Vector4> Cells) {
    private Vector2 Whole => new(Cells.Width, Cells.Height);

    public int At(UnitPoint place, int plane) {
        Vector2 pixel = Vector2.Min(Vector2.Truncate(place.Vector * Whole), Whole - Vector2.One);
        return (int)Cells.Span[(int)pixel.Y, (int)pixel.X][plane];
    }

    public Seq<UnitRect> Parts(int cell, int plane, Option<(int First, int End)> columns = default) {
        (int first, int end) = columns.IfNone((0, Cells.Width));
        return toSeq(from row in Enumerable.Range(0, Cells.Height)
                     from run in Enumerable.Range(first, end - first).Where(column => Cells.Span[row, column][plane] == cell)
                         .Select(static (column, position) => (Gap: column - position, Column: column)).GroupBy(static hit => hit.Gap, static hit => hit.Column)
                     select new UnitRect(UnitPoint.Clamped(new Vector2(run.First(), row) / Whole), UnitPoint.Clamped(new Vector2(run.Last() + 1, row + 1) / Whole))).Strict();
    }
}

public sealed record Reading<T> : K<Reading, T> {
    private readonly Func<Func<KernelResource, Fin<object>>, Fin<T>> _value;

    internal Reading(Seq<KernelResource> reads, Func<Func<KernelResource, Fin<object>>, Fin<T>> value) => (Reads, _value) = (reads, value);

    public Seq<KernelResource> Reads { get; }

    public Reading<TResult> Map<TResult>(Func<T, TResult> map) => new(Reads, found => _value(found).Map(map));

    public Reading<Option<T>> ToOption()
        => new(Reads, found => _value(found).Match<Fin<Option<T>>>(
            Succ: static value => Some(value),
            Fail: static error => error.HasReason(ImagingReason.NoSamples) ? Option<T>.None : error));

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
    LowKey,
    MiddleKey,
    HighKey,
}

public sealed record MeasuredLighting {
    public required Vector3 Direction { get; init; }

    public required UnitsNet.Angle TurnSpread { get; init; }

    public required UnitsNet.Angle HeightSpread { get; init; }

    public required UnitsNet.Angle AngularRadius { get; init; }

    public required UnitsNet.Angle SizeSpread { get; init; }

    public required Vector3 Lamp { get; init; }

    public required Vector3 Surround { get; init; }

    public required Vector3 Key { get; init; }

    public required Vector3 Fill { get; init; }

    public required Vector3 Ambient { get; init; }

    public required Option<Vector3> Rim { get; init; }

    public required Option<Wacton.Unicolour.Temperature> Temperature { get; init; }

    public required float ColorGap { get; init; }

    public required float Ratio { get; init; }

    public required float Range { get; init; }

    public required float Exposure { get; init; }

    public required float Mean { get; init; }

    public required float Split { get; init; }

    public required float Backlight { get; init; }

    public required float Steepest { get; init; }

    public required LightingStyle Style { get; init; }

    public EffectLamp LampIn(Camera camera, float albedo = 0.18f, Option<Gamut> working = default)
        => EffectLamp.Facing(new(Vector3.TransformNormal(Direction, camera.ViewToWorld), 0f),
            Vector3.Transform(Lamp, working.IfNone(Gamut.StandardRgb).MatrixTo(Gamut.StandardRgb)) * (float.Pi / albedo), AngularRadius);

    public Seq<PaletteColor> Gels(Palette palette)
        => toSeq(palette.Colors.Take(2)
            .Filter(static color => Gamut.StandardRgb.Linear(color.Color) switch { var light => new Unicolour(ColourSpace.Rgb, light.X, light.Y, light.Z).Hsb.S >= 0.18d })
            .OrderByDescending(color => Vector2.Dot(color.Place.IfNone(Vector2.Zero) * new Vector2(1f, -1f), new Vector2(Direction.X, Direction.Y))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readings {
    extension<T>(K<Reading, T> reading) {
        public Reading<T> As() => (Reading<T>)reading;
    }
}
