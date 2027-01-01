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
    private static readonly Func<Response<double>, int, double, double> s_scalar = static (curve, right, at) => curve.Across(right, curve.Blend.Span).At(at);

    public Seq<Knot<T>> Knots { get; init => field = Placed(value); } = Placed(Knots);
    public ResponseBlend Blend { get; init; } = ResponseBlend.Of<T>()[0];
    public ResponseMeasure Measure { get; init; } = ResponseMeasure.Value;

    private static Seq<Knot<T>> Placed(Seq<Knot<T>> knots) {
        Seq<Knot<T>> finite = knots.Filter(static knot => double.IsFinite(knot.At)).Strict();
        return finite.Zip(finite.Tail).ForAll(static pair => pair.First.At <= pair.Second.At)
            ? finite : toSeq(finite.OrderBy(static knot => knot.At)).Strict();
    }

    private Option<Numbers<T>> Channels(T value)
        => value is Unicolour { Configuration: var shared } && Blend.Colors(shared) is Numbers<T> colors ? Some(colors) : Numbers<T>.Derived;

    // --- [EVALUATION]

    internal TResult Across<TResult>(int right, Func<Knot<T>, Knot<T>, Knot<T>, Knot<T>, TResult> span)
        => span(Knots[int.Max(0, right - 2)], Knots[right - 1], Knots[right], Knots[int.Min(right + 1, Knots.Count - 1)]);

    public Option<T> At(double driver) {
        return (Knots, Knots.Reached(driver, static knot => knot.At)) switch {
            _ when double.IsNaN(driver) => None,
            ([], _) => Domain<T>.Numbered(None, driver).Bind(static made => made.ToOption()),
            ([var first, ..], 0) => first.Value,
            ([.., var last], var reached) when reached == Knots.Count => last.Value,
            (_, var reached) when s_scalar is Func<Response<T>, int, double, T> sample => sample(this, reached, driver),
            (_, var reached) => Across(reached, Mixed),
        };

        T Mixed(Knot<T> before, Knot<T> low, Knot<T> high, Knot<T> after)
            => Channels(low.Value).Bind(channels => {
                Seq<double> first = channels.Read(before.Value).Strict();
                Seq<double> start = channels.Read(low.Value).Strict();
                Seq<double> end = channels.Read(high.Value).Strict();
                Seq<double> last = channels.Read(after.Value).Strict();
                return first.Count == start.Count && end.Count == start.Count && last.Count == start.Count
                    ? channels.Written(low.Value, start.Map((value, lane) => Blend.Span(new(before.At, first[lane]), new(low.At, value),
                        new(high.At, end[lane]), new(after.At, last[lane])).At(driver)).Strict()).ToOption()
                    : None;
            }).IfNone(low.Value);
    }

    // --- [CHANGES]

    public Response<TResult> Map<TResult>(Func<T, TResult> transform) where TResult : notnull
        => new(Knots.Map(knot => new Knot<TResult>(knot.At, transform(knot.Value)))) { Blend = Blend, Measure = Measure };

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

    private Option<Response<T>> Saved(Key driver, Option<ResponseMeasure> measure = default)
        => Followed.Find(held => held.Driver == driver && measure.ForAll(required => held.Response.Measure == required)).Map(static held => held.Response);

    public Driven<T> Follow(Key driver, Option<Response<T>> response = default) {
        Response<T> next = (response || Saved(driver)).IfNone(static () => new Response<T>());
        return this with {
            Followed = new Following<T>(driver, next).Cons(Followed.Filter(held => held.Driver != driver || held.Response.Measure != next.Measure)).Strict(),
            Follows = true,
        };
    }

    public Driven<T> Follow(Driver driver, Domain<T> domain)
        => Follow(driver.Key, Saved(driver.Key).IfNone(() => driver.Started(domain, Value)));

    public Driven<T> Measured(Driver driver, ResponseMeasure measure)
        => Following.Filter(held => held.Driver == driver.Key && held.Response.Measure != measure)
            .Map(current => Follow(driver.Key, Saved(driver.Key, measure).IfNone(() => driver.Measured(current.Response, measure)))).IfNone(this);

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
    public Option<EmpiricalDistribution> Distribution { get; init; }

    public (double Low, double High) Reach
        => Distribution.Filter(static held => held.Least < held.Most).Map(static held => (held.Least, held.Most)).IfNone(() => Scale.Over([]).Ends);

    // --- [SHARES]

    public double ShareBelow(double value)
        => Distribution.Map(held => held.ShareBelow(value))
            .IfNone(() => Reach is var (low, high) && low < high ? double.Clamp((value - low) / (high - low), 0d, 1d) : 0d);

    public double ValueAt(double share)
        => Distribution.Map(held => held.ValueAt(share)).IfNone(() => {
            (double low, double high) = Reach;
            return double.Lerp(low, high, double.Clamp(share, 0d, 1d));
        });

    // --- [RESPONSES]

    public Response<T> Started<T>(Domain<T> domain, T value) where T : notnull {
        (T low, T high) = domain.Spread(value, 2) is [var first, var last] ? (first, last) : (value, value);
        (double start, double end) = Reach;
        return new(new Knot<T>(start, low), new Knot<T>(end, high));
    }

    public Response<T> Measured<T>(Response<T> response, ResponseMeasure measure) where T : notnull {
        bool valued = response.Measure == ResponseMeasure.Value;
        return valued == (measure == ResponseMeasure.Value) ? response with { Measure = measure }
            : response with { Measure = measure, Knots = response.Knots.Map(knot => knot with { At = valued ? ShareBelow(knot.At) : ValueAt(knot.At) }) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DrivenValues {
    public static Option<StateShape> InnerShape(Type type)
        => type is { IsConstructedGenericType: true, GenericTypeArguments: [var inner] } && type.GetGenericTypeDefinition() == typeof(Driven<>) ? Some(StateShape.Of(inner)) : None;

    extension<T>(Domain<T> domain) where T : notnull {
        public Domain<Driven<T>> Driven(params Seq<Driver> drivers) => domain.Mapped(static item => new Driven<T>(item)) with { Drivers = drivers };
    }

    extension<T>(Domain<Driven<T>> domain) where T : notnull {
        public Domain<T> Inner => domain.Mapped(static item => item.Value);
    }

    extension(Response<double> response) {
        public Seq<CurveSpan> Spans
            => response.Knots.Tail.Choose((left, to) => response.Knots[left].At < to.At ? Some(response.Across(left + 1, response.Blend.Span)) : None).Strict();
    }

    extension<T>(Bound<Response<T>> bound) where T : notnull {
        public Option<Bound<Response<double>>> Curve
            => Domain<T>.Crossed.Map(crossing => bound.Focused(
                held => Some(held.Map(crossing.Read)),
                (held, next) => {
                    HashMap<double, T> values = HashMap<double, T>().TryAddRange(held.Knots.Map(static knot => (knot.At, knot.Value)));
                    Option<T> first = held.Knots.Head.Map(static knot => knot.Value);
                    return next.Knots.Traverse(knot => crossing.Written(values.Find(knot.At) || first, knot.Value).Map(value => new Knot<T>(knot.At, value))).As()
                        .Map(knots => held with { Knots = knots, Blend = next.Blend, Measure = next.Measure });
                }));
    }

    extension<T>(Bound<Driven<T>> bound) where T : notnull {
        public Bound<Response<T>> Response
            => bound.Focused(static held => held.Following.Map(static following => following.Response), (held, next) => held.Following
                .Map(following => held.Follow(following.Driver, next)).ToFin(Fault.Of(EditingReason.Missing, bound.Key)));

        public Bound<T> Number => bound.Focused(static held => Some(held.Value), static (held, value) => held.Hold(value), bound.Domain.Inner);
    }
}
