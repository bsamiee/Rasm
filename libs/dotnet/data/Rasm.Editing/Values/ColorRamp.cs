using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using LanguageExt.ClassInstances;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ColorRamp {
    public sealed record Smooth(Seq<RampStop> Stops) : ColorRamp(Stops) {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Turn { get; init; } = HueSpan.Shorter;
        public Easing Easing { get; init; } = Easing.Linear;
    }

    public sealed record Stepped(Seq<RampStop> Stops) : ColorRamp(Stops);

    public sealed record Mapped(Colourmap Map) : ColorRamp([]) {
        public (Fraction From, Fraction To) Section { get; init; } = (Fraction.MinValue, Fraction.MaxValue);
    }

    private const ColourSpace TableSpace = ColourSpace.Rgb;
    private const double DefaultDifference = 0.02d;
    private const double DefaultAlphaTolerance = 0.01d;

    private static readonly ConditionalWeakTable<Colourmap, Lazy<Seq<RampStop>>> s_sampled = [];

    public Seq<RampStop> Stops {
        get => this is Mapped mapped ? Sectioned(mapped) : field;
        private init => field = toSeq(value.OrderBy(static stop => stop.At)).Strict();
    }

    public Option<Unicolour> Under { get; init; }
    public Option<Unicolour> Over { get; init; }
    public Option<ResponseCurve> Opacity { get; init; }

    private ColorRamp(Seq<RampStop> stops) => Stops = stops;

    private static Seq<RampStop> Sectioned(Mapped mapped) {
        (Fraction from, Fraction to) = mapped.Section;
        Seq<RampStop> inner = s_sampled.GetValue(mapped.Map, static map => new(() => Fraction.Sampled(at => Some(map.Map(at)),
                    static (low, high, actual, at) => PerceptualFit(low, high, actual, at, TableSpace, premultiplyAlpha: true))
                .IfNone([]).Map(static stop => new RampStop(stop.Value, stop.At)).Strict())).Value
            .Choose(stop => Fraction.Progress(stop.At, from, to) is > 0d and < 1d and var share ? Some(stop with { At = Fraction.Clamped((float)share) }) : None);
        return (new RampStop(mapped.Map.Map(from), Fraction.MinValue).Cons(from > to ? inner.Rev() : inner)
            + Seq(new RampStop(mapped.Map.Map(to), Fraction.MaxValue))).Strict();
    }

    private static Option<T> Between<T>(Easing easing, double at, (Fraction At, T Color) low, (Fraction At, T Color) high, Func<Fraction, T> mix)
        => easing.At(Fraction.Clamped((float)Fraction.Progress(at, low.At, high.At)))
            .Filter(static sample => double.IsFinite(sample.Progress))
            .Map(sample => (float)sample.Progress switch {
                <= 0f => low.Color,
                >= 1f => high.Color,
                var amount => mix(new Fraction(amount)),
            });

    private static Unicolour Matched(Unicolour low, Unicolour high)
        => low.Configuration == high.Configuration ? high : high.ConvertToConfiguration(low.Configuration);

    private static bool PerceptualFit(Unicolour low, Unicolour high, Unicolour actual, double amount, ColourSpace target, bool premultiplyAlpha,
        double difference = DefaultDifference, double alphaTolerance = DefaultAlphaTolerance) {
        double expectedAlpha = double.Lerp(low.Alpha.Clipped.A, high.Alpha.Clipped.A, amount);
        double actualAlpha = actual.Alpha.Clipped.A;
        double visible = double.Max(expectedAlpha, actualAlpha);
        return double.Abs(expectedAlpha - actualAlpha) <= alphaTolerance
            && (visible <= 0d || visible * low.Mix(high, target, amount, premultiplyAlpha: premultiplyAlpha).Difference(actual, DeltaE.Ok) <= difference);
    }

    // --- [EDITS]

    public ColorRamp WithStops(Seq<RampStop> stops)
        => this is Mapped ? new Smooth(stops) { Space = TableSpace, Under = Under, Over = Over, Opacity = Opacity } : this with { Stops = stops };

    public ColorRamp Banded(uint count)
        => new Stepped(toSeq(Enumerable.Range(0, (int)count)).Choose(band =>
            At((band + 0.5d) / count).Map(color => new RampStop(color, Fraction.Clamped((float)((double)band / count)))))) { Under = Under, Over = Over };

    public ColorRamp Reversed() {
        ColorRamp reversed = this switch {
            Smooth smooth => smooth with {
                Stops = smooth.Stops.Rev().Map(static stop => stop with { At = stop.At.Complement }),
                Easing = Easing.Create(1d - smooth.Easing.X2, 1d - smooth.Easing.Y2, 1d - smooth.Easing.X1, 1d - smooth.Easing.Y1),
                Turn = smooth.Turn switch {
                    HueSpan.Increasing => HueSpan.Decreasing,
                    HueSpan.Decreasing => HueSpan.Increasing,
                    HueSpan.Shorter or HueSpan.Longer => smooth.Turn,
                },
            },
            Stepped stepped => stepped with {
                Stops = stepped.Stops.Rev().Zip(Fraction.MinValue.Cons(stepped.Stops.Tail.Rev().Map(static stop => stop.At.Complement)),
                    static (stop, at) => stop with { At = at }),
            },
            Mapped mapped => mapped with { Section = (mapped.Section.To, mapped.Section.From) },
        };
        return reversed with { Under = Over, Over = Under, Opacity = Opacity.Bind(static curve => curve.Reversed().ToOption()) };
    }

    // --- [SAMPLING]

    public Option<Unicolour> At(double value) {
        return double.IsNaN(value) ? None : value switch { < 0d => Under, > 1d => Over, _ => None } || Within();

        Option<Unicolour> Within() {
            double at = double.Clamp(value, 0d, 1d);
            Option<Unicolour> sample = this is Mapped mapped ? Some(mapped.Map.Map(double.Lerp(mapped.Section.From, mapped.Section.To, at))) : Authored(Stops);
            return Opacity.Fold(sample, (held, curve) => held.Map(color => color.WithAlpha(color.Alpha.A * (float)curve.Level(at))));
        }

        Option<Unicolour> Authored(Seq<RampStop> stops) {
            int after = stops.Reached(value, static stop => stop.At);
            return stops.IsEmpty ? None : stops[int.Max(0, after - 1)] switch {
                var low when this is Smooth smooth && after < stops.Count && value > low.At && stops[after] is var high
                    => Between(smooth.Easing, value, (low.At, low.Color), (high.At, high.Color),
                        amount => low.Color.Mix(Matched(low.Color, high.Color), smooth.Space, amount, smooth.Turn)),
                var low => Some(low.Color),
            };
        }
    }

    // --- [DENSITY]

    public Option<Seq<(Fraction At, Unicolour Color)>> Dense(ColourSpace target = TableSpace, int maximumDepth = Fraction.SubdivisionDepth,
        double difference = DefaultDifference, double alphaTolerance = DefaultAlphaTolerance)
        => Dense(static color => color, (low, high, actual, at) => PerceptualFit(low, high, actual, at, target, premultiplyAlpha: false, difference, alphaTolerance),
            linear: (_, space) => space == target, maximumDepth: maximumDepth);

    public Option<Seq<(Fraction At, TColor Color)>> Dense<TColor>(Func<Unicolour, TColor> encode, Func<TColor, TColor, TColor, double, bool> fits,
        Func<TColor, TColor, Func<Unicolour, TColor>>? between = null, Func<Unicolour, ColourSpace, bool>? linear = null, int maximumDepth = Fraction.SubdivisionDepth) {
        return Opacity.Match(Some: Faded, None: Plain);

        Option<Seq<(Fraction At, TColor Color)>> Faded(ResponseCurve curve) {
            Seq<Fraction> colors = this is Mapped ? [] : Stops.Map(static stop => stop.At);
            Seq<Fraction> levels = curve.Knots.Map(static knot => knot.X);
            Seq<Fraction> edges = toSeq((colors + levels + Seq(Fraction.MinValue, Fraction.MaxValue)).Distinct().Order()).Strict();
            HashSet<Fraction> jumps = toHashSet(Changes(colors, this is Stepped) + Changes(levels, curve.Blend == ResponseBlend.Step));
            return from samples in edges.Traverse(at => At(at).Map(color => (At: at, Color: encode(color)))).As()
                   from spans in samples.Zip(samples.Tail).Traverse(pair => Blended(pair.First, pair.Second)).As()
                   select samples[0].Cons(spans.Flatten()).Strict();

            static Seq<Fraction> Changes(Seq<Fraction> places, bool stepped)
                => stepped ? places : places.Zip(places.Tail).Filter(static pair => pair.First == pair.Second).Map(static pair => pair.First);

            Option<Seq<(Fraction At, TColor Color)>> Blended((Fraction At, TColor Color) low, (Fraction At, TColor Color) high)
                => from left in jumps.Contains(high.At) ? At(double.BitDecrement((float)high.At)).Map(encode) : Some(high.Color)
                   let convert = this is Smooth ? between?.Invoke(low.Color, left) ?? encode : encode
                   from body in Fraction.Subdivide(at => At(at).Map(convert), fits, low, (high.At, left), maximumDepth)
                   select EqDefault<TColor>.Equals(left, high.Color) ? body : body.Add(high);
        }

        Option<Seq<(Fraction At, TColor Color)>> Plain() {
            Seq<(Fraction At, Unicolour Source, TColor Color)> stops = this is Mapped ? [] : Stops.Map(stop => (stop.At, stop.Color, encode(stop.Color))).Strict();
            return this switch {
                Smooth smooth => stops.Zip(stops.Tail).Traverse(pair => Span(smooth, pair.First, pair.Second)).As()
                    .Map(spans => (stops.Take(1).Map(static stop => (stop.At, stop.Color)) + spans.Flatten()).Strict()),
                Stepped => Some((stops.Take(1)
                        + stops.Zip(stops.Tail, static (low, high) => low.At == high.At || EqDefault<TColor>.Equals(low.Color, high.Color)
                            ? Seq(high) : Seq(low with { At = high.At }, high)).Flatten()
                        + stops.Last.Filter(static stop => stop.At < Fraction.MaxValue).Map(static stop => stop with { At = Fraction.MaxValue }).ToSeq())
                    .Map(static stop => (stop.At, stop.Color)).Strict()),
                Mapped => Fraction.Sampled(at => At(at).Map(encode), fits, maximumDepth),
            };
        }

        Option<Seq<(Fraction At, TColor Color)>> Span(Smooth smooth, (Fraction At, Unicolour Source, TColor Color) low, (Fraction At, Unicolour Source, TColor Color) high) {
            (double start, double end) = (low.Source.Alpha.Clipped.A, high.Source.Alpha.Clipped.A);
            return low.At == high.At || (smooth.Easing.IsLinear && smooth.Turn is HueSpan.Shorter && start.Equals(end)
                    && low.Source.Configuration == high.Source.Configuration && linear?.Invoke(low.Source, smooth.Space) is true)
                ? Some(Seq((high.At, high.Color)))
                : Interpolated();

            Option<Seq<(Fraction At, TColor Color)>> Interpolated() {
                Unicolour target = Matched(low.Source, high.Source);
                Func<Unicolour, TColor> blended = between?.Invoke(low.Color, high.Color) ?? encode;
                (Fraction At, TColor Color) first = (low.At, start is 0d ? Mixed(new Fraction(float.Epsilon)) : low.Color);
                (Fraction At, TColor Color) last = (high.At, end is 0d ? Mixed(new Fraction(float.BitDecrement(1f))) : high.Color);
                return Fraction.Subdivide(at => Between(smooth.Easing, at, first, last, Mixed), fits, first, last, maximumDepth)
                    .Map(body => start is 0d ? first.Cons(body) : body)
                    .Map(body => end is 0d ? body.Add((high.At, high.Color)) : body);

                TColor Mixed(Fraction amount) => blended(low.Source.Mix(target, smooth.Space, amount, smooth.Turn));
            }
        }
    }

    public Option<Smooth> Flattened(int maximumDepth = Fraction.SubdivisionDepth, ColourSpace target = TableSpace,
        double difference = DefaultDifference, double alphaTolerance = DefaultAlphaTolerance)
        => this is Smooth { Opacity.IsNone: true, Easing.IsLinear: true } smooth && smooth.Space == target
            ? Some(smooth)
            : Dense(static color => color, (low, high, actual, at) => PerceptualFit(low, high, actual, at, target, premultiplyAlpha: true, difference, alphaTolerance),
                    maximumDepth: maximumDepth)
                .Map(stops => new Smooth(stops.Map(static stop => new RampStop(stop.Color, stop.At))) { Space = target, Under = Under, Over = Over });
}

public sealed record RampStop(Unicolour Color, Fraction At);

internal sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options) {
        (double red, double green, double blue) = value.ConvertToConfiguration(Configuration.Default).RgbLinear;
        JsonSerializer.Serialize<double[]>(writer, [red, green, blue, value.Alpha.A], options);
    }
}

internal sealed class ColourmapJson : JsonConverter<Colourmap> {
    internal static Seq<(string Identifier, object Item)> Published { get; } = toSeq(typeof(Colourmaps).GetFields(BindingFlags.Public | BindingFlags.Static))
        .Choose(static field => field.GetValue(obj: null) is Colourmap map ? Some((field.Name, (object)map)) : None).Strict();

    public override Colourmap Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        string? name = JsonSerializer.Deserialize<string>(ref reader, options);
        return Published.Find(row => string.Equals(row.Identifier, name, StringComparison.Ordinal)).Map(static row => row.Item).ValueUnsafe() as Colourmap
            ?? throw new JsonException($"No {nameof(Colourmap)} is published as {name}");
    }

    public override void Write(Utf8JsonWriter writer, Colourmap value, JsonSerializerOptions options)
        => writer.WriteStringValue(Published.Find(row => ReferenceEquals(row.Item, value)).Map(static row => row.Identifier)
            .IfNone(() => throw new JsonException($"{value.GetType().Name} is no published {nameof(Colourmap)}")));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Unicolours {
    extension(Unicolour color) {
        public Unicolour WithAlpha(double alpha) => color.Alpha.A.Equals(alpha) ? color : new(color.Configuration, ColourSpace.RgbLinear, color.RgbLinear.Tuple, alpha);
    }
}
