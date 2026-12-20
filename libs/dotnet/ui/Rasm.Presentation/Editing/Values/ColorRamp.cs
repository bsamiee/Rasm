using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Presentation.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorRamp {

    // --- [STOPS]

    private const int MaxSubdivisionDepth = 8;
    private const ColourSpace TableSpace = ColourSpace.Rgb;

    private ColorRamp(Seq<Stop> stops) => Stops = toSeq(stops.OrderBy(static stop => stop.At)).Strict();

    public Seq<Stop> Stops {
        get;
        private protected init => (field, Segments) = (value, value.Zip(value.Tail, static (low, high) => (low, high)).Strict());
    }

    private protected Seq<(Stop Low, Stop High)> Segments { get; private init; }

    private protected Option<ColorValue> Last => Stops.Last.Map(static stop => stop.Color);

    public ColorRamp WithStops(Seq<Stop> stops)
        => this switch {
            Smooth smooth => new Smooth(stops) { Space = smooth.Space, Turn = smooth.Turn, Easing = smooth.Easing },
            Stepped => new Stepped(stops),
            Mapped => new Smooth(stops) { Space = TableSpace },
        };

    public ColorRamp Banded(uint count)
        => new Stepped(toSeq(Enumerable.Range(0, (int)count)).Choose(band =>
            At(new Fraction((band + 0.5f) / count)).Map(color => new Stop(color, new Fraction((float)band / count)))));

    // --- [SAMPLING]

    public abstract Option<ColorValue> At(Fraction at);

    internal virtual Option<ColorValue> Valued(double value) => Fraction.Validated((float)value).Match(Succ: At, Fail: _ => (value < 0d ? Stops.Head : Stops.Last).Map(static stop => stop.Color));

    // --- [DENSITY]

    internal virtual Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColourSpace blend)
        => Subdivided(Stops.Map(static stop => stop.At), at => At(at).Bind(resolve), static color => color.ToUnicolour(), blend);

    internal virtual Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColorBoundary boundary)
        => Subdivided(Stops.Map(static stop => stop.At), at => At(at).Bind(resolve), color => color.ToUnicolour(boundary.Configuration),
                boundary.IsLinear ? ColourSpace.RgbLinear : ColourSpace.Rgb)
            .Map(samples => samples.Map(sample => (sample.At, boundary.ToWorking(sample.Color))).Strict());

    private static Option<Seq<(Fraction At, TColor Color)>> Subdivided<TColor>(
        Seq<Fraction> knots, Func<Fraction, Option<TColor>> color, Func<TColor, Unicolour> perceived, ColourSpace blend)
        => from resolved in knots.Traverse(at => color(at).Map(held => (At: at, Color: held, Perceived: perceived(held)))).As()
           from segments in resolved.Zip(resolved.Tail, static (low, high) => (Low: low, High: high))
               .Traverse(pair => Split(color, perceived, blend, pair.Low, pair.High, 0).Map(inner => inner.Add(pair.High))).As()
           select (resolved.Take(1) + segments.Flatten()).Map(static sample => (sample.At, sample.Color));

    private static Option<Seq<(Fraction At, TColor Color, Unicolour Perceived)>> Split<TColor>(
        Func<Fraction, Option<TColor>> color, Func<TColor, Unicolour> perceived, ColourSpace blend,
        (Fraction At, TColor Color, Unicolour Perceived) low, (Fraction At, TColor Color, Unicolour Perceived) high, int depth)
        => depth >= MaxSubdivisionDepth
            ? Some(Seq<(Fraction At, TColor Color, Unicolour Perceived)>())
            : low.At.Midpoint(high.At) switch {
                var at when at == low.At || at == high.At => Some(Seq<(Fraction At, TColor Color, Unicolour Perceived)>()),
                var at => from held in color(at)
                          let middle = (At: at, Color: held, Perceived: perceived(held))
                          from inner in low.Perceived.Mix(high.Perceived, blend, premultiplyAlpha: false).Difference(middle.Perceived, DeltaE.Ok) <= 0.02d
                              ? Some(Seq<(Fraction At, TColor Color, Unicolour Perceived)>())
                              : from left in Split(color, perceived, blend, low, middle, depth + 1)
                                from right in Split(color, perceived, blend, middle, high, depth + 1)
                                select left.Add(middle) + right
                          select inner,
            };

    // --- [CASES]

    public sealed record Smooth(Seq<Stop> Stops) : ColorRamp(Stops) {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Turn { get; init; } = HueSpan.Shorter;
        public Easing Easing { get; init; } = Easing.Linear;

        public override Option<ColorValue> At(Fraction at)
            => Segments.Find(segment => at <= segment.High.At).Bind(segment => at <= segment.Low.At ? Some(segment.Low.Color) : Mixed(segment.Low, segment.High, at)) | Last;

        private Option<ColorValue> Mixed(Stop low, Stop high, Fraction at)
            => from eased in Easing.At(new Fraction(((float)at - (float)low.At) / ((float)high.At - (float)low.At))).Map(static sampled => (float)sampled.Progress)
               select Fraction.Validated(eased).Match(
                   Succ: amount => new ColorValue.Mixed(low.Color, high.Color, amount) { Space = Space, Turn = Turn },
                   Fail: _ => eased < 0f ? low.Color : high.Color);
    }

    public sealed record Stepped(Seq<Stop> Stops) : ColorRamp(Stops) {
        public override Option<ColorValue> At(Fraction at) => Segments.Find(segment => at < segment.High.At).Map(static segment => segment.Low.Color) | Last;

        internal override Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColourSpace blend)
            => Stops.Traverse(stop => resolve(stop.Color).Map(color => (From: stop.At, Color: color))).As()
                .Map(static resolved => resolved.Zip(resolved.Tail.Map(static held => held.From).Add(Fraction.MaxValue),
                    static (held, until) => Seq((held.From, held.Color), (until, held.Color))).Flatten());

        internal override Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColorBoundary boundary)
            => Stops.Traverse(stop => resolve(stop.Color).Map(color => (From: stop.At, Color: boundary.ToWorking(color)))).As()
                .Map(static resolved => resolved.Zip(resolved.Tail.Map(static held => held.From).Add(Fraction.MaxValue),
                    static (held, until) => Seq((held.From, held.Color), (until, held.Color))).Flatten());
    }

    public sealed record Mapped(Colourmap Map) : ColorRamp(s_sampled(Map)) {
        private static readonly Func<Colourmap, Seq<Stop>> s_sampled = memoUnsafe<Colourmap, Seq<Stop>>(static map =>
            Subdivided([Fraction.MinValue, Fraction.MaxValue], at => Some(map.Map((float)at)), identity, TableSpace)
                .ToSeq().Flatten()
                .Map(static stop => new Stop(new ColorValue.Fixed(stop.Color), stop.At)).Strict());

        public Colourmap Map {
            get;
            init => (field, Stops) = (value, s_sampled(value));
        } = Map;

        public Option<Unicolour> Under { get; init; }
        public Option<Unicolour> Over { get; init; }

        public override Option<ColorValue> At(Fraction at) => new ColorValue.Fixed(Map.Map((float)at));

        internal override Option<ColorValue> Valued(double value) => new ColorValue.Fixed(Map.MapWithClipping(value, Under.ValueUnsafe(), Over.ValueUnsafe()));
    }
}
