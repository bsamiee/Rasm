using System.Numerics;
using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorRamp {

    // --- [STOPS]

    private const ColourSpace TableSpace = ColourSpace.Rgb;
    private static readonly ConditionalWeakTable<Colourmap, Lazy<Seq<Stop>>> s_sampled = [];

    private ColorRamp(Seq<Stop> stops) => Stops = stops;

    public Seq<Stop> Stops {
        get => this is Mapped mapped ? Sectioned(mapped) : field;
        private init => field = toSeq(value.OrderBy(static stop => stop.At)).Strict();
    }

    public Option<ColorValue> Under { get; init; }
    public Option<ColorValue> Over { get; init; }

    private static Seq<Stop> Sectioned(Mapped mapped) {
        (Fraction from, Fraction to) = mapped.Section;
        Seq<Stop> inner = s_sampled.GetValue(mapped.Map, static map => new(() => Sampled(at => Some(map.Map(at)),
                    static (low, high, actual, at) => PerceptualFit(low, high, actual, at, TableSpace, premultiplyAlpha: true))
                .IfNone([]).Map(static stop => new Stop(new ColorValue.Fixed(stop.Color), stop.At)).Strict())).Value
            .Map(stop => (stop.Color, Share: Fraction.Progress(stop.At, from, to)))
            .Filter(static stop => stop.Share is > 0d and < 1d)
            .Map(static stop => new Stop(stop.Color, Fraction.Clamped((float)stop.Share)));
        return (new Stop(new ColorValue.Fixed(mapped.Map.Map(from)), Fraction.MinValue).Cons(from > to ? inner.Rev() : inner)
            + Seq(new Stop(new ColorValue.Fixed(mapped.Map.Map(to)), Fraction.MaxValue))).Strict();
    }

    // --- [EDITING]

    public ColorRamp WithStops(Seq<Stop> stops)
        => this is Mapped ? new Smooth(stops) { Space = TableSpace, Under = Under, Over = Over } : this with { Stops = stops };

    public ColorRamp Banded(uint count)
        => new Stepped(toSeq(Enumerable.Range(0, (int)count)).Choose(band =>
            Valued((band + 0.5d) / count).Map(color => new Stop(color, Fraction.Clamped((float)((double)band / count)))))) { Under = Under, Over = Over };

    public ColorRamp Reversed()
        => this switch {
            Smooth smooth => smooth with {
                Stops = smooth.Stops.Rev().Map(static stop => stop with { At = stop.At.Complement }),
                Easing = Easing.Create(1d - smooth.Easing.X2, 1d - smooth.Easing.Y2, 1d - smooth.Easing.X1, 1d - smooth.Easing.Y1),
                Turn = smooth.Turn switch {
                    HueSpan.Increasing => HueSpan.Decreasing,
                    HueSpan.Decreasing => HueSpan.Increasing,
                    HueSpan.Shorter or HueSpan.Longer => smooth.Turn,
                },
                Under = Over,
                Over = Under,
            },
            Stepped stepped => stepped with {
                Stops = stepped.Stops.Rev().Zip(Fraction.MinValue.Cons(stepped.Stops.Tail.Rev().Map(static stop => stop.At.Complement)),
                    static (stop, at) => stop with { At = at }),
                Under = Over,
                Over = Under,
            },
            Mapped mapped => mapped with { Section = (mapped.Section.To, mapped.Section.From), Under = Over, Over = Under },
        };

    // --- [SAMPLING]

    public Option<ColorValue> At(Fraction at) => Valued(at);

    public Option<ColorValue> Valued(double value) {
        return double.IsNaN(value) ? None : value switch { < 0d => Under, > 1d => Over, _ => None } || this switch {
            Mapped mapped => Some<ColorValue>(new ColorValue.Fixed(mapped.Map.Map(double.Lerp(mapped.Section.From, mapped.Section.To, double.Clamp(value, 0d, 1d))))),
            Smooth or Stepped => Authored(Stops),
        };

        Option<ColorValue> Authored(Seq<Stop> stops) {
            int after = UpperBound(0, stops.Count);
            return stops.IsEmpty ? None : stops[int.Max(0, after - 1)] switch {
                var low when this is Smooth smooth && after < stops.Count && value > low.At => Mixed(smooth, low, stops[after]),
                var low => Some(low.Color),
            };

            Option<ColorValue> Mixed(Smooth smooth, Stop low, Stop high)
                => Between(smooth.Easing, value, (low.At, low.Color), (high.At, high.Color),
                    amount => new ColorValue.Mixed(low.Color, high.Color, amount) { Space = smooth.Space, Turn = smooth.Turn });

            int UpperBound(int low, int high) {
                int middle = low + (high - low) / 2;
                return low == high ? low : stops[middle].At <= value ? UpperBound(middle + 1, high) : UpperBound(low, middle);
            }
        }
    }

    private static Option<T> Between<T>(Easing easing, double at, (Fraction At, T Color) low, (Fraction At, T Color) high, Func<Fraction, T> mix)
        => easing.At(Fraction.Clamped((float)Fraction.Progress(at, low.At, high.At)))
            .Filter(static sample => double.IsFinite(sample.Progress))
            .Map(sample => (float)sample.Progress switch {
                <= 0f => low.Color,
                >= 1f => high.Color,
                var amount => mix(new Fraction(amount)),
            });

    // --- [DENSITY]

    public Option<Seq<(Fraction At, Unicolour Color)>> Dense(Func<ColorValue, Option<Unicolour>> resolve, ColourSpace target = TableSpace)
        => Dense(value => resolve(value).Map(static color => (Source: color, Color: color)), static (_, _) => static color => color,
            (low, high, actual, at) => PerceptualFit(low, high, actual, at, target, premultiplyAlpha: false), (_, space) => space == target);

    internal Option<Seq<(Fraction At, SKColorF Color)>> Dense(Func<ColorValue, Option<Unicolour>> resolve, ColorBoundary boundary) {
        return Dense(value => resolve(value).Map(authored => (Source: authored, Color: Encoded(authored))),
            Projected, Fits, (source, space) => boundary.Encoding.Exists(encoding => encoding == space) && source.Configuration == boundary.Configuration);

        SKColorF Encoded(Unicolour color) {
            SKColorF encoded = boundary.ToWorking(color);
            return encoded.WithAlpha(Fraction.Clamped(encoded.Alpha));
        }

        Func<Unicolour, SKColorF> Projected(SKColorF low, SKColorF high) {
            bool contained = Contained(low) && Contained(high);
            return mixed => Encoded(contained ? mixed.GamutMapped(boundary.Configuration) : mixed);

            static bool Contained(SKColorF color) => float.Min(color.Red, float.Min(color.Green, color.Blue)) >= -1f / byte.MaxValue;
        }

        bool Fits(SKColorF low, SKColorF high, SKColorF actual, double amount) {
            Vector4 expected = Vector4.Lerp(Channels(low), Channels(high), (float)amount);
            Vector4 observed = Channels(actual);
            return Near(Vector4.Zero) && Near(Vector4.One);

            bool Near(Vector4 ground) {
                Vector4 wanted = Composited(expected, ground);
                Vector4 drawn = Composited(observed, ground);
                return Vector4.LessThanOrEqualAll(Vector4.Abs(wanted - drawn), Vector4.Max(Vector4.One, Vector4.Max(Vector4.Abs(wanted), Vector4.Abs(drawn))) / byte.MaxValue);
            }

            Vector4 Composited(Vector4 color, Vector4 ground) {
                Vector4 light = Vector4.Lerp(ground, color with { W = 1f }, color.W);
                return boundary.IsLinear ? Vector4.CopySign(Vector4.SquareRoot(Vector4.Abs(light)), light) : light;
            }

            static Vector4 Channels(SKColorF color) => new(color.Red, color.Green, color.Blue, color.Alpha);
        }
    }

    private Option<Seq<(Fraction At, TColor Color)>> Dense<TColor>(Func<ColorValue, Option<(Unicolour Source, TColor Color)>> resolve,
        Func<TColor, TColor, Func<Unicolour, TColor>> projected, Func<TColor, TColor, TColor, double, bool> fits, Func<Unicolour, ColourSpace, bool> exact) {
        return this switch {
            Smooth smooth =>
                from stops in Resolved()
                from spans in stops.Zip(stops.Tail).Traverse(pair => Span(smooth, pair.First, pair.Second)).As()
                select (stops.Take(1).Map(static stop => (stop.At, stop.Color)) + spans.Flatten()).Strict(),
            Stepped => Resolved().Map(static stops => (stops.Take(1)
                    + stops.Zip(stops.Tail, static (low, high) => low.At == high.At || EqDefault<TColor>.Equals(low.Color, high.Color)
                        ? Seq(high) : Seq(low with { At = high.At }, high)).Flatten()
                    + stops.Last.Filter(static stop => stop.At < Fraction.MaxValue).Map(static stop => stop with { At = Fraction.MaxValue }).ToSeq())
                .Map(static stop => (stop.At, stop.Color)).Strict()),
            Mapped => Sampled(at => At(at).Bind(resolve).Map(static held => held.Color), fits),
        };

        Option<Seq<(Fraction At, Unicolour Source, TColor Color)>> Resolved()
            => Stops.Traverse(stop => resolve(stop.Color).Map(held => (stop.At, held.Source, held.Color))).As();

        Option<Seq<(Fraction At, TColor Color)>> Span(Smooth smooth, (Fraction At, Unicolour Source, TColor Color) low, (Fraction At, Unicolour Source, TColor Color) high) {
            (double start, double end) = (low.Source.Alpha.Clipped.A, high.Source.Alpha.Clipped.A);
            return low.At == high.At || (smooth.Easing == Easing.Linear && smooth.Turn is HueSpan.Shorter && start.Equals(end)
                    && low.Source.Configuration == high.Source.Configuration && exact(low.Source, smooth.Space))
                ? Some(Seq((high.At, high.Color)))
                : Interpolated();

            Option<Seq<(Fraction At, TColor Color)>> Interpolated() {
                Unicolour target = low.Source.Configuration == high.Source.Configuration ? high.Source : high.Source.ConvertToConfiguration(low.Source.Configuration);
                Func<Unicolour, TColor> project = projected(low.Color, high.Color);
                (Fraction At, TColor Color) first = (low.At, start is 0d ? Mixed(new Fraction(float.Epsilon)) : low.Color);
                (Fraction At, TColor Color) last = (high.At, end is 0d ? Mixed(new Fraction(float.BitDecrement(1f))) : high.Color);
                return Subdivide(at => Between(smooth.Easing, at, first, last, Mixed), fits, first, last)
                    .Map(body => (start is 0d ? first.Cons(body) : body) + (end is 0d ? Seq((high.At, high.Color)) : []));

                TColor Mixed(Fraction amount) => project(low.Source.Mix(target, smooth.Space, amount, smooth.Turn));
            }
        }
    }

    private static Option<Seq<(Fraction At, TColor Color)>> Sampled<TColor>(Func<Fraction, Option<TColor>> sample, Func<TColor, TColor, TColor, double, bool> fits)
        => from low in sample(Fraction.MinValue)
           from high in sample(Fraction.MaxValue)
           from rest in Subdivide(sample, fits, (Fraction.MinValue, low), (Fraction.MaxValue, high))
           select (At: Fraction.MinValue, Color: low).Cons(rest);

    private static bool PerceptualFit(Unicolour low, Unicolour high, Unicolour actual, double amount, ColourSpace target, bool premultiplyAlpha) {
        double expectedAlpha = double.Lerp(low.Alpha.Clipped.A, high.Alpha.Clipped.A, amount);
        double actualAlpha = actual.Alpha.Clipped.A;
        double visible = double.Max(expectedAlpha, actualAlpha);
        return double.Abs(expectedAlpha - actualAlpha) <= 0.01d
            && (visible <= 0d || visible * low.Mix(high, target, amount, premultiplyAlpha: premultiplyAlpha).Difference(actual, DeltaE.Ok) <= 0.02d);
    }

    private static Option<Seq<(Fraction At, TColor Color)>> Subdivide<TColor>(Func<Fraction, Option<TColor>> sample,
        Func<TColor, TColor, TColor, double, bool> fits, (Fraction At, TColor Color) low, (Fraction At, TColor Color) high) {
        return Midpoint(low, high).Bind(middle => Refine(low, middle, high, remaining: 8));

        Option<(Fraction At, TColor Color)> Midpoint((Fraction At, TColor Color) first, (Fraction At, TColor Color) last)
            => first.At.Midpoint(last.At) switch {
                var at when at == first.At => Some(first),
                var at when at == last.At => Some(last),
                var at => sample(at).Map(color => (at, color)),
            };

        Option<Seq<(Fraction At, TColor Color)>> Refine((Fraction At, TColor Color) first,
            (Fraction At, TColor Color) middle, (Fraction At, TColor Color) last, int remaining)
            => remaining is 0 || middle.At == first.At || middle.At == last.At ? Some(Seq(last))
                : (from left in Midpoint(first, middle)
                   from right in Midpoint(middle, last)
                   select (Left: left, Right: right)).Bind(probes => Fits(first, last, probes.Left) && Fits(first, last, middle) && Fits(first, last, probes.Right)
                    ? Some(Seq(last))
                    : from before in Refine(first, probes.Left, middle, remaining - 1)
                      from after in Refine(middle, probes.Right, last, remaining - 1)
                      select before + after);

        bool Fits((Fraction At, TColor Color) first, (Fraction At, TColor Color) last, (Fraction At, TColor Color) held)
            => held.At == first.At || held.At == last.At || fits(first.Color, last.Color, held.Color, Fraction.Progress(held.At, first.At, last.At));
    }

    // --- [CASES]

    public sealed record Smooth(Seq<Stop> Stops) : ColorRamp(Stops) {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Turn { get; init; } = HueSpan.Shorter;
        public Easing Easing { get; init; } = Easing.Linear;
    }

    public sealed record Stepped(Seq<Stop> Stops) : ColorRamp(Stops);

    public sealed record Mapped(Colourmap Map) : ColorRamp([]) {
        public (Fraction From, Fraction To) Section { get; init; } = (Fraction.MinValue, Fraction.MaxValue);
    }
}
