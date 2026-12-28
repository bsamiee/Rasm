using System.ComponentModel;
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
    private static readonly ConditionalWeakTable<Colourmap, Lazy<Seq<RampStop>>> s_sampled = [];

    public Seq<RampStop> Stops {
        get => this is Mapped mapped ? Sectioned(mapped) : field;
        private init => field = toSeq(value.OrderBy(static stop => stop.At)).Strict();
    }

    public Option<Unicolour> Under { get; init; }
    public Option<Unicolour> Over { get; init; }

    [Description("Multiplies the alpha of the colors across the ramp. The colors below and above it keep their own alpha")]
    public Option<ResponseCurve> Opacity { get; init; }

    private ColorRamp(Seq<RampStop> stops) => Stops = stops;

    private static Seq<RampStop> Sectioned(Mapped mapped) {
        (Fraction from, Fraction to) = mapped.Section;
        Seq<RampStop> inner = s_sampled.GetValue(mapped.Map, static map => new(() => Sampled(at => Some(map.Map(at)),
                    static (low, high, actual, at) => PerceptualFit(low, high, actual, at, TableSpace, premultiplyAlpha: true))
                .IfNone([]).Map(static stop => new RampStop(stop.Color, stop.At)).Strict())).Value
            .Map(stop => (stop.Color, Share: Fraction.Progress(stop.At, from, to)))
            .Filter(static stop => stop.Share is > 0d and < 1d)
            .Map(static stop => new RampStop(stop.Color, Fraction.Clamped((float)stop.Share)));
        return (new RampStop(mapped.Map.Map(from), Fraction.MinValue).Cons(from > to ? inner.Rev() : inner)
            + Seq(new RampStop(mapped.Map.Map(to), Fraction.MaxValue))).Strict();
    }

    // --- [EDITING]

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

        Option<Unicolour> Within() => Opacity.Match(
            Some: curve => Sample().Map(color => color.WithAlpha(color.Alpha.A * (float)curve.Level(double.Clamp(value, 0d, 1d)))),
            None: Sample);

        Option<Unicolour> Sample() => this switch {
            Mapped mapped => Some(mapped.Map.Map(double.Lerp(mapped.Section.From, mapped.Section.To, double.Clamp(value, 0d, 1d)))),
            Smooth or Stepped => Authored(Stops),
        };

        Option<Unicolour> Authored(Seq<RampStop> stops) {
            int after = stops.Reached(value, static stop => stop.At);
            return stops.IsEmpty ? None : stops[int.Max(0, after - 1)] switch {
                var low when this is Smooth smooth && after < stops.Count && value > low.At => Mixed(smooth, low, stops[after]),
                var low => Some(low.Color),
            };

            Option<Unicolour> Mixed(Smooth smooth, RampStop low, RampStop high)
                => Between(smooth.Easing, value, (low.At, low.Color), (high.At, high.Color),
                    amount => low.Color.Mix(Matched(low.Color, high.Color), smooth.Space, amount, smooth.Turn));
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

    private static Unicolour Matched(Unicolour low, Unicolour high)
        => low.Configuration == high.Configuration ? high : high.ConvertToConfiguration(low.Configuration);

    // --- [DENSITY]

    public Option<Seq<(Fraction At, Unicolour Color)>> Dense(ColourSpace target = TableSpace)
        => Dense(static color => color, (low, high, actual, at) => PerceptualFit(low, high, actual, at, target, premultiplyAlpha: false), linear: (_, space) => space == target);

    [Description("A ramp for a host that takes RGB stops alone. Each stop includes the opacity at its place")]
    public Option<Smooth> Flattened()
        => this is Smooth { Space: TableSpace, Opacity.IsNone: true } smooth
            && smooth.Easing.X1.Equals(smooth.Easing.Y1) && smooth.Easing.X2.Equals(smooth.Easing.Y2)
                ? Some(smooth)
                : Dense(static color => color, static (low, high, actual, at) => PerceptualFit(low, high, actual, at, TableSpace, premultiplyAlpha: true))
                    .Map(stops => new Smooth(stops.Map(static stop => new RampStop(stop.Color, stop.At))) { Space = TableSpace, Under = Under, Over = Over });

    [Description("Stops so close that a straight mix between two of them fits, in the colors a target holds. A blend given for two ends can encode what lies between them otherwise, and a space the target mixes in needs no further stops")]
    public Option<Seq<(Fraction At, TColor Color)>> Dense<TColor>(Func<Unicolour, TColor> encode, Func<TColor, TColor, TColor, double, bool> fits,
        Func<TColor, TColor, Func<Unicolour, TColor>>? between = null, Func<Unicolour, ColourSpace, bool>? linear = null) {
        return Opacity.Match(Some: Faded, None: Plain);

        Option<Seq<(Fraction At, TColor Color)>> Faded(ResponseCurve curve) {
            Seq<Fraction> colors = this is Mapped ? [] : Stops.Map(static stop => stop.At);
            Seq<Fraction> levels = curve.Knots.Map(static knot => knot.X);
            Seq<Fraction> edges = toSeq((colors + levels + Seq(Fraction.MinValue, Fraction.MaxValue)).Distinct().Order()).Strict();
            HashSet<Fraction> jumps = toHashSet(Changes(colors, this is Stepped) + Changes(levels, curve.Blend == ResponseBlend.Step));
            return from first in At(Fraction.MinValue)
                   from spans in edges.Zip(edges.Tail).Traverse(pair => Blended(pair.First, pair.Second)).As()
                   select (At: Fraction.MinValue, Color: encode(first)).Cons(spans.Flatten()).Strict();

            static Seq<Fraction> Changes(Seq<Fraction> places, bool stepped)
                => stepped ? places : places.Zip(places.Tail).Filter(static pair => pair.First == pair.Second).Map(static pair => pair.First);

            Option<Seq<(Fraction At, TColor Color)>> Blended(Fraction low, Fraction to)
                => from start in At(low).Map(encode)
                   from end in At(to).Map(encode)
                   from left in jumps.Contains(to) ? At(double.BitDecrement((float)to)).Map(encode) : Some(end)
                   let convert = this is Smooth ? between?.Invoke(start, left) ?? encode : encode
                   from body in Subdivide(at => At(at).Map(convert), fits, (low, start), (to, left))
                   select EqDefault<TColor>.Equals(left, end) ? body : body.Add((to, end));
        }

        Option<Seq<(Fraction At, TColor Color)>> Plain() {
            Seq<(Fraction At, Unicolour Source, TColor Color)> stops = Stops.Map(stop => (stop.At, stop.Color, encode(stop.Color))).Strict();
            return this switch {
                Smooth smooth => stops.Zip(stops.Tail).Traverse(pair => Span(smooth, pair.First, pair.Second)).As()
                    .Map(spans => (stops.Take(1).Map(static stop => (stop.At, stop.Color)) + spans.Flatten()).Strict()),
                Stepped => Some((stops.Take(1)
                        + stops.Zip(stops.Tail, static (low, high) => low.At == high.At || EqDefault<TColor>.Equals(low.Color, high.Color)
                            ? Seq(high) : Seq(low with { At = high.At }, high)).Flatten()
                        + stops.Last.Filter(static stop => stop.At < Fraction.MaxValue).Map(static stop => stop with { At = Fraction.MaxValue }).ToSeq())
                    .Map(static stop => (stop.At, stop.Color)).Strict()),
                Mapped => Sampled(at => At(at).Map(encode), fits),
            };
        }

        Option<Seq<(Fraction At, TColor Color)>> Span(Smooth smooth, (Fraction At, Unicolour Source, TColor Color) low, (Fraction At, Unicolour Source, TColor Color) high) {
            (double start, double end) = (low.Source.Alpha.Clipped.A, high.Source.Alpha.Clipped.A);
            return low.At == high.At || (smooth.Easing == Easing.Linear && smooth.Turn is HueSpan.Shorter && start.Equals(end)
                    && low.Source.Configuration == high.Source.Configuration && linear?.Invoke(low.Source, smooth.Space) is true)
                ? Some(Seq((high.At, high.Color)))
                : Interpolated();

            Option<Seq<(Fraction At, TColor Color)>> Interpolated() {
                Unicolour target = Matched(low.Source, high.Source);
                Func<Unicolour, TColor> blended = between?.Invoke(low.Color, high.Color) ?? encode;
                (Fraction At, TColor Color) first = (low.At, start is 0d ? Mixed(new Fraction(float.Epsilon)) : low.Color);
                (Fraction At, TColor Color) last = (high.At, end is 0d ? Mixed(new Fraction(float.BitDecrement(1f))) : high.Color);
                return Subdivide(at => Between(smooth.Easing, at, first, last, Mixed), fits, first, last)
                    .Map(body => (start is 0d ? first.Cons(body) : body) + (end is 0d ? Seq((high.At, high.Color)) : []));

                TColor Mixed(Fraction amount) => blended(low.Source.Mix(target, smooth.Space, amount, smooth.Turn));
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
}

public sealed record RampStop(Unicolour Color, Fraction At);

[Description("A color as linear red, green, blue and alpha in the default configuration, whatever its own is")]
internal sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<double[]>(writer, [.. value.ConvertToConfiguration(Configuration.Default).RgbLinear.Triplet.ToArray(), value.Alpha.A], options);
}

[Description("A published colour map by its name. One of a studio's own takes a converter the studio lists")]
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
        public Unicolour WithAlpha(double alpha) => color.Alpha.A.Equals(alpha) ? color : new(color.Configuration, ColourSpace.Rgb, color.Rgb.Tuple, alpha);
    }
}
