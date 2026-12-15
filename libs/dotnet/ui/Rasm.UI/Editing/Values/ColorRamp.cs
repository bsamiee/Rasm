using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorRamp {

    // --- [STOPS]

    private ColorRamp(Seq<Stop> stops) => Stops = toSeq(stops.OrderBy(static stop => stop.At)).Strict();

    public Seq<Stop> Stops {
        get;
        private protected init => (field, Segments) = (value, toSeq(value.AsEnumerable().Window(2, static pair => (Low: pair[0], High: pair[1]))).Strict());
    }

    private protected Seq<(Stop Low, Stop High)> Segments { get; private init; }

    private protected Option<ColorValue> Last => Stops.Last.Map(static stop => stop.Color);

    public ColorRamp WithStops(Seq<Stop> stops)
        => this switch {
            Smooth smooth => new Smooth(stops) { Space = smooth.Space, Hue = smooth.Hue, Easing = smooth.Easing },
            Stepped => new Stepped(stops),
            Mapped => new Smooth(stops),
        };

    public ColorRamp Banded(uint count)
        => new Stepped(toSeq(Enumerable.Range(0, (int)count)).Choose(band =>
            At(new Fraction((band + 0.5f) / count)).Map(color => new Stop(color, new Fraction((float)band / count)))));

    // --- [SAMPLING]

    public abstract Option<ColorValue> At(Fraction at);

    internal virtual Option<ColorValue> Valued(double value)
        => Fraction.Validated((float)value).Match(Succ: At, Fail: _ => (value < 0d ? Stops.Head : Stops.Last).Map(static stop => stop.Color));

    // --- [DENSITY]

    private const double JustNoticeable = 0.02d;

    internal virtual Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColourSpace blend)
        => Subdivided(Stops.Map(static stop => stop.At), at => At(at).Bind(resolve), blend);

    private static Option<Seq<(Fraction At, SKColorF Color)>> Subdivided(Seq<Fraction> knots, Func<Fraction, Option<SKColorF>> color, ColourSpace blend)
        => from resolved in knots.Traverse(at => color(at).Map(held => new Sample(at, held, held.ToUnicolour()))).As()
           from segments in toSeq(resolved.AsEnumerable().Window(2, static pair => (Low: pair[0], High: pair[1]))).Traverse(pair => Split(color, blend, pair.Low, pair.High).Map(inner => inner.Add(pair.High))).As()
           select (resolved.Take(1) + segments.Flatten()).Map(static sample => (sample.At, sample.Color));

    private static Option<Seq<Sample>> Split(Func<Fraction, Option<SKColorF>> color, ColourSpace blend, Sample low, Sample high)
        => low.At.Midpoint(high.At) switch {
            var at when at == low.At || at == high.At => Some(Seq<Sample>()),
            var at => from held in color(at)
                      let middle = new Sample(at, held, held.ToUnicolour())
                      from inner in low.Perceived.Mix(high.Perceived, blend, premultiplyAlpha: false).Difference(middle.Perceived, DeltaE.Ok) <= JustNoticeable
                          ? Some(Seq<Sample>())
                          : from left in Split(color, blend, low, middle)
                            from right in Split(color, blend, middle, high)
                            select left.Add(middle) + right
                      select inner,
        };

    private readonly record struct Sample(Fraction At, SKColorF Color, Unicolour Perceived);

    // --- [CASES]

    public sealed record Smooth(Seq<Stop> Stops) : ColorRamp(Stops) {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Hue { get; init; } = HueSpan.Shorter;
        public Easing Easing { get; init; } = Easing.Linear;

        public override Option<ColorValue> At(Fraction at)
            => Segments.Find(segment => at <= segment.High.At).Bind(segment => at <= segment.Low.At ? Some(segment.Low.Color) : Mixed(segment.Low, segment.High, at)) | Last;

        private Option<ColorValue> Mixed(Stop low, Stop high, Fraction at)
            => from eased in Easing.At(new Fraction(((float)at - (float)low.At) / ((float)high.At - (float)low.At))).Map(static sampled => (float)sampled.Progress)
               select Fraction.Validated(eased).Match(
                   Succ: amount => new ColorValue.Mixed(low.Color, high.Color, amount) { Space = Space, Hue = Hue },
                   Fail: _ => eased < 0f ? low.Color : high.Color);
    }

    public sealed record Stepped(Seq<Stop> Stops) : ColorRamp(Stops) {
        public override Option<ColorValue> At(Fraction at) => Segments.Find(segment => at < segment.High.At).Map(static segment => segment.Low.Color) | Last;

        internal override Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<SKColorF>> resolve, ColourSpace blend)
            => Stops.Traverse(stop => resolve(stop.Color).Map(color => (From: stop.At, Color: color))).As().Map(static resolved =>
                resolved.Zip(resolved.Tail.Map(static held => held.From).Add(Fraction.MaxValue), static (held, until) => Seq((held.From, held.Color), (until, held.Color))).Bind(static pair => pair));
    }

    public sealed record Mapped(Colourmap Map) : ColorRamp(s_sampled(Map)) {
        private static readonly Func<Colourmap, Seq<Stop>> s_sampled = memoUnsafe<Colourmap, Seq<Stop>>(Sampled);

        public Colourmap Map {
            get;
            init => (field, Stops) = (value, s_sampled(value));
        } = Map;

        public Option<Unicolour> Under { get; init; }
        public Option<Unicolour> Over { get; init; }

        public override Option<ColorValue> At(Fraction at) => new ColorValue.Fixed(Map.Map((float)at));

        internal override Option<ColorValue> Valued(double value) => new ColorValue.Fixed(Map.MapWithClipping(value, Under.ValueUnsafe(), Over.ValueUnsafe()));

        private static Seq<Stop> Sampled(Colourmap map)
            => Subdivided([Fraction.MinValue, Fraction.MaxValue], at => Some(map.Map((float)at).ToSKColorF()), ColourSpace.Rgb).ToSeq().Flatten()
                .Map(static stop => new Stop(new ColorValue.Fixed(stop.Color.ToUnicolour()), stop.At)).Strict();
    }
}
