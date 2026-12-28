using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Wacton.Unicolour;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class ResponseMeasure {
    public static readonly ResponseMeasure Value = new("value");
    public static readonly ResponseMeasure Area = new("area");
    public static readonly ResponseMeasure Piece = new("piece");
}

public sealed record Response<T>(params Seq<Knot<T>> Knots) : IInterpolated<Response<T>> where T : notnull {
    public static Seq<ResponseBlend> Blends { get; } = typeof(T) == typeof(Unicolour) ? toSeq(ResponseBlend.Items)
        : Numbers<T>.Derived.IsSome ? [ResponseBlend.Smooth, ResponseBlend.Linear, ResponseBlend.Step]
        : [ResponseBlend.Step];

    public static Response<T> Through { get; } = new();

    public Seq<Knot<T>> Knots { get; init => field = Placed(value); } = Placed(Knots);
    public ResponseBlend Blend { get; init; } = Blends[0];
    public ResponseMeasure Measure { get; init; } = ResponseMeasure.Value;

    private static Seq<Knot<T>> Placed(Seq<Knot<T>> knots)
        => toSeq(knots.Filter(static knot => double.IsFinite(knot.At)).OrderBy(static knot => knot.At)).Strict();

    // --- [EVALUATION]

    public Option<T> At(double driver)
        => (Knots, Knots.Reached(driver, static knot => knot.At)) switch {
            _ when double.IsNaN(driver) => None,
            ([], _) => Domain<T>.Numbered(None, driver).Bind(static made => made.ToOption()),
            ([var first, ..], 0) => first.Value,
            ([.., var last], var reached) when reached == Knots.Count => last.Value,
            (_, var reached) => Between(reached, driver),
        };

    private T Between(int reached, double driver) {
        Seq<Knot<T>> span = Seq(int.Max(0, reached - 2), reached - 1, reached, int.Min(reached + 1, Knots.Count - 1)).Map(index => Knots[index]).Strict();
        return Channels(span[1].Value).Bind(Mixed).IfNone(span[1].Value);

        Option<T> Mixed(Numbers<T> channels) {
            Seq<Seq<double>> numbers = span.Map(knot => channels.Read(knot.Value).Strict()).Strict();
            return numbers.ForAll(held => held.Count == numbers[1].Count)
                ? channels.Written(span[1].Value, numbers[1].Map((_, lane) =>
                    Blend.Span(Lane(0, lane), Lane(1, lane), Lane(2, lane), Lane(3, lane)).At(driver)).Strict()).ToOption()
                : None;

            Knot<double> Lane(int place, int lane) => new(span[place].At, numbers[place][lane]);
        }
    }

    private Option<Numbers<T>> Channels(T value)
        => value is Unicolour { Configuration: var shared } && Blend.Colors(shared) is Numbers<T> colors ? Some(colors) : Numbers<T>.Derived;

    // --- [CHANGES]

    public Option<Response<T>> Toward(Response<T> to, float progress) {
        return float.IsFinite(progress) && Knots.Count == to.Knots.Count && Blend == to.Blend && Measure == to.Measure
            ? Knots.Zip(to.Knots).Traverse(pair => Blended(pair.First, pair.Second)).As().Map(knots => this with { Knots = knots })
            : None;

        Option<Knot<T>> Blended(Knot<T> first, Knot<T> next)
            => from channels in Channels(first.Value)
               let numbers = channels.Read(first.Value).Zip(channels.Read(next.Value), (low, high) => double.Lerp(low, high, progress)).Strict()
               from value in channels.Written(first.Value, numbers).ToOption()
               select new Knot<T>(double.Lerp(first.At, next.At, progress), value);
    }

    public float Distance(Response<T> to)
        => Knots.Count == to.Knots.Count
            ? (float)Knots.Zip(to.Knots).Bind(pair => Channels(pair.First.Value)
                .Map(channels => channels.Read(pair.First.Value).Zip(channels.Read(pair.Second.Value), static (low, high) => double.Abs(high - low))).IfNone([])).Max(0d)
            : float.PositiveInfinity;

    public Response<T> Fitted(double low, double high)
        => Knots is [{ At: var start }, .., { At: var end }] && start < end
            ? this with { Knots = Knots.Map(knot => knot with { At = double.Lerp(low, high, (knot.At - start) / (end - start)) }) }
            : this with { Knots = Knots.Map(knot => knot with { At = double.Clamp(knot.At, low, high) }) };
}

public sealed record Following<T>(Key Driver, Response<T> Response) : IInterpolated<Following<T>> where T : notnull {
    public Option<Following<T>> Toward(Following<T> to, float progress)
        => Driver == to.Driver ? Response.Toward(to.Response, progress).Map(response => this with { Response = response }) : None;

    public float Distance(Following<T> to) => Driver == to.Driver ? Response.Distance(to.Response) : float.PositiveInfinity;
}

internal interface IDriven {
    internal Option<Key> Driver { get; }

    internal bool Same(object other);

    internal Fin<object> Multiplied(double times);
}

[DefaultProperty(nameof(Value))]
public sealed record Driven<T>(T Value) : IDriven where T : notnull {
    public Seq<Following<T>> Followed { get; init; }
    public bool Follows { get; init; }

    public Option<Following<T>> Following => Follows ? Followed.Head : None;

    Option<Key> IDriven.Driver => Following.Map(static held => held.Driver);

    public static implicit operator Driven<T>(T value) => new(value);

    public T In(Func<Key, Option<double>> drivers)
        => (from held in Following from driver in drivers(held.Driver) from value in held.Response.At(driver) select value).IfNone(Value);

    // --- [EDITS]

    public Driven<T> Hold(Option<T> value = default) => this with { Value = value.IfNone(Value), Follows = false };

    public Driven<T> Follow(Key driver, Option<Response<T>> response = default) {
        Response<T> next = (response || Followed.Find(held => held.Driver == driver).Map(static held => held.Response)).IfNone(Response<T>.Through);
        return this with {
            Followed = new Following<T>(driver, next).Cons(Followed.Filter(held => held.Driver != driver || held.Response.Measure != next.Measure)).Strict(),
            Follows = true,
        };
    }

    public Driven<T> Follow(Driver driver, Domain<T> domain)
        => Follow(driver.Key, Followed.Find(held => held.Driver == driver.Key).Map(static held => held.Response).IfNone(() => driver.Started(domain, Value)));

    public Driven<T> Measured(Driver driver, ResponseMeasure measure)
        => Following.Filter(held => held.Driver == driver.Key && held.Response.Measure != measure)
            .Map(current => Follow(driver.Key, Followed.Find(held => held.Driver == driver.Key && held.Response.Measure == measure).Map(static held => held.Response)
                .IfNone(() => driver.Measured(current.Response, measure)))).IfNone(this);

    // --- [NUMBERS]

    bool IDriven.Same(object other) => other is Driven<T> driven && Value.Equals(driven.Value);

    Fin<object> IDriven.Multiplied(double times)
        => from value in Domain<T>.Multiplied(Value, times)
           from followed in Followed.Traverse(held => held.Response.Knots
               .Traverse(knot => Domain<T>.Multiplied(knot.Value, times).Map(scaled => knot with { Value = scaled })).As()
               .Map(knots => held with { Response = held.Response with { Knots = knots } })).As()
           select (object)(this with { Value = value, Followed = followed.Strict() });
}

public sealed record Driver(Key Key, string Name) {
    public Scale Scale { get; init; } = Scale.Free;
    public Option<string> Section { get; init; }
    public Option<string> Help { get; init; }
    public Option<IDistribution> Distribution { get; init; }

    public (double Low, double High) Reach
        => Distribution.Filter(static held => held.Least < held.Most).Map(static held => (held.Least, held.Most)).IfNone(() => Scale.Over([]).Ends);

    // --- [SHARES]

    public double ShareBelow(double value)
        => Distribution.Map(held => held.ShareBelow(value))
            .IfNone(() => Reach is var (low, high) && low < high ? double.Clamp((value - low) / (high - low), 0d, 1d) : 0d);

    public double ValueAt(double share)
        => Distribution.Map(held => held.ValueAt(share)).IfNone(() => double.Lerp(Reach.Low, Reach.High, double.Clamp(share, 0d, 1d)));

    // --- [RESPONSES]

    public Response<T> Started<T>(Domain<T> domain, T value) where T : notnull {
        (T low, T high) = domain.Spread(value, 2) is [var first, var last] ? (first, last) : (value, value);
        return new(new Knot<T>(Reach.Low, low), new Knot<T>(Reach.High, high));
    }

    public Response<T> Measured<T>(Response<T> response, ResponseMeasure measure) where T : notnull {
        bool valued = response.Measure == ResponseMeasure.Value;
        return response with {
            Measure = measure,
            Knots = valued == (measure == ResponseMeasure.Value)
                ? response.Knots
                : response.Knots.Map(knot => knot with { At = valued ? ShareBelow(knot.At) : ValueAt(knot.At) }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DrivenValues {
    public static Option<StateShape> InnerShape(Type type)
        => type is { IsConstructedGenericType: true, GenericTypeArguments: [var inner] } && type.GetGenericTypeDefinition() == typeof(Driven<>) ? Some(StateShape.Of(inner)) : None;

    extension<T>(Domain<T> domain) where T : notnull {
        public Domain<Driven<T>> Driven(params Seq<Driver> drivers)
            => domain switch {
                Domain<T>.Any => new Domain<Driven<T>>.Any { Drivers = drivers },
                Domain<T>.Measured { Scale: var scale } => new Domain<Driven<T>>.Measured(scale) { Drivers = drivers },
                Domain<T>.Offered { Items: var items } => new Domain<Driven<T>>.Offered(items.Map(static item => new Driven<T>(item)).Strict()) { Drivers = drivers },
                Domain<T>.Text { Rules: var rules } => new Domain<Driven<T>>.Text(rules) { Drivers = drivers },
                Domain<T>.File { Rules: var rules } => new Domain<Driven<T>>.File(rules) { Drivers = drivers },
            };
    }

    extension<T>(Domain<Driven<T>> domain) where T : notnull {
        public Domain<T> Inner
            => domain switch {
                Domain<Driven<T>>.Any => new Domain<T>.Any(),
                Domain<Driven<T>>.Measured { Scale: var scale } => new Domain<T>.Measured(scale),
                Domain<Driven<T>>.Offered { Items: var items } => new Domain<T>.Offered(items.Map(static item => item.Value).Strict()),
                Domain<Driven<T>>.Text { Rules: var rules } => new Domain<T>.Text(rules),
                Domain<Driven<T>>.File { Rules: var rules } => new Domain<T>.File(rules),
            };
    }

    extension(Response<double> response) {
        public Seq<CurveSpan> Spans
            => response.Knots.Zip(response.Knots.Tail).Map((pair, at) => (From: pair.First, To: pair.Second, At: at))
                .Filter(static span => span.To.At > span.From.At)
                .Map(span => response.Blend.Span(response.Knots[int.Max(0, span.At - 1)], span.From, span.To, response.Knots[int.Min(span.At + 2, response.Knots.Count - 1)]))
                .Strict();
    }

    extension<T>(Bound<Response<T>> bound) where T : notnull {
        public Option<Bound<Response<double>>> Curve
            => Domain<T>.Crossed.Map(crossing => bound.Focused(
                held => Some(new Response<double>(held.Knots.Map(knot => new Knot<double>(knot.At, crossing.Read(knot.Value)))) { Blend = held.Blend, Measure = held.Measure }),
                (held, next) => next.Knots
                    .Traverse(knot => crossing.Written((held.Knots.Find(other => other.At.Equals(knot.At)) || held.Knots.Head).Map(static other => other.Value), knot.Value)
                        .Map(value => new Knot<T>(knot.At, value))).As()
                    .Map(knots => held with { Knots = knots, Blend = next.Blend, Measure = next.Measure })));
    }

    extension<T>(Bound<Driven<T>> bound) where T : notnull {
        public Bound<Response<T>> Response
            => bound.Focused(static held => held.Following.Map(static following => following.Response), (held, next) => held.Following
                .Map(following => held.Follow(following.Driver, next)).ToFin(Fault.Of(EditingReason.Missing, bound.Key)));

        public Bound<T> Number => bound.Focused(static held => Some(held.Value), static (held, value) => held.Hold(value), bound.Domain.Inner);
    }
}
