using System.Collections.Generic;
using System.Reflection;
using LanguageExt.ClassInstances;
using MathNet.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Difference<TState>(Key Key, Seq<string> Place) where TState : notnull {
    public bool Divides { get; init; }
    public double Turn { get; init; } = 0.5d;

    public abstract (Option<string> From, Option<string> To) Values(QuantityFormat format);

    public abstract Option<double> Share(TState state);

    protected internal abstract Func<TState, Fin<TState>> Moved(TState state, double by);

    public Fin<TState> Over(TState state, double share = 1d) => new Differences<TState>([this]).Over(state, share);

    public Fin<TState> Without(TState state, double share = 1d) => new Differences<TState>([this]).Without(state, share);

    public string Said(QuantityFormat format) {
        (Option<string> from, Option<string> to) = Values(format);
        return Messages.Of(typeof(Messages).Assembly).Write(format.Culture, (from == to, from.IsSome, to.IsSome) switch {
            (true, _, _) => "Difference.Varied",
            (false, true, true) => "Difference.Changed",
            (false, true, false) => "Difference.Removed",
            (false, false, _) => "Difference.Added",
        }, [("name", string.Join(" · ", Place)), .. from.Map<(string, MessageValue)>(static held => ("from", held)).ToSeq(), .. to.Map<(string, MessageValue)>(static held => ("to", held)).ToSeq()]);
    }
}

public sealed record Differences<TState>(Seq<Difference<TState>> Rows) where TState : notnull {
    public Option<Func<TState, Func<TState, Fin<TState>>, Fin<TState>>> Together { get; init; }

    // --- [CARRYING]

    public Fin<TState> Over(TState state, double share = 1d) => Moved(state, 0d, share);

    public Fin<TState> Without(TState state, double share = 1d) => Moved(state, share, 0d);

    public Fin<TState> Moved(TState state, double from, double to) {
        Seq<Func<TState, Fin<TState>>> writes = Rows.Choose(row => (row.Divides, From: from >= row.Turn, To: to >= row.Turn) switch {
            _ when from.Equals(to) => None,
            (true, _, _) => Some(row.Moved(state, to - from)),
            (false, false, true) => Some(row.Moved(state, 1d)),
            (false, true, false) => Some(row.Moved(state, -1d)),
            (false, _, _) => None,
        }).Strict();
        return Together.Match(
            Some: together => together(state, held => writes.FoldM(held, static (current, write) => write(current)).As()),
            None: () => Settled(state, writes.Count));

        Fin<TState> Settled(TState held, int rounds) {
            (TState next, Seq<Error> refusals) = writes.Fold((State: held, Refusals: Seq<Error>()), static (current, write) => write(current.State).Match(
                Succ: written => (written, current.Refusals),
                Fail: refusal => (current.State, current.Refusals.Add(refusal))));
            return rounds > 0 && !EqualityComparer<TState>.Default.Equals(next, held) ? Settled(next, rounds - 1)
                : refusals.IsEmpty ? next
                : Error.Many(refusals);
        }
    }

    public double Share(TState state) {
        Seq<(bool Divides, double Share)> held = Rows.Choose(row => row.Share(state).Map(share => (row.Divides, share))).Strict();
        bool divides = held.Exists(static row => row.Divides);
        return held.Filter(row => row.Divides == divides).Map(static row => row.Share).Strict() switch {
            { IsEmpty: true } => 0d,
            var shares => double.Clamp(Enumerable.Average(shares), 0d, 1d),
        };
    }

    // --- [SELECTION]

    public Differences<TState> Except(Differences<TState> other)
        => this with { Rows = Rows.Filter(row => !other.Rows.Exists(held => row.Key.Within(held.Key) || held.Key.Within(row.Key))).Strict() };
}

internal sealed record ValueDifference<TState, T> : Difference<TState> where TState : notnull where T : notnull {
    private readonly Property<TState, T> _property;
    private readonly (TState Before, TState After) _states;
    private readonly Travel<T> _travel;

    internal ValueDifference(Property<TState, T> property, TState before, TState after, Travel<T> travel) : base(property.Key, property.Section.Add(property.Name)) {
        (_property, _states, _travel) = (property, (before, after), travel);
        Divides = property.Domain(after) is not Domain<T>.Offered && travel.Moved(travel.From, 0.5d)
            .Exists(half => !EqDefault<T>.Equals(half, travel.From) && !EqDefault<T>.Equals(half, travel.To));
    }

    public override (Option<string> From, Option<string> To) Values(QuantityFormat format)
        => (_property.Domain(_states.Before).Worded(format, _travel.From), _property.Domain(_states.After).Worded(format, _travel.To));

    public override Option<double> Share(TState state)
        => _property.Read(state).Map(value => Divides ? Within(state).Share(value) : EqDefault<T>.Equals(value, _travel.To) ? 1d : 0d);

    protected internal override Func<TState, Fin<TState>> Moved(TState state, double by)
        => _property.Read(state).Match<Func<TState, Fin<TState>>>(
            Some: value => {
                T next = (Divides, by) switch {
                    (_, 1d) when EqDefault<T>.Equals(value, _travel.From) => _travel.To,
                    (_, -1d) when EqDefault<T>.Equals(value, _travel.To) => _travel.From,
                    (true, _) => Within(state).Moved(value, by).IfNone(() => by >= Turn ? _travel.To : by <= -Turn ? _travel.From : value),
                    (false, > 0d) => _travel.To,
                    (false, _) => _travel.From,
                };
                bool beyond = (EqDefault<T>.Equals(next, _travel.To) && Refused(_states.After, next)) || (EqDefault<T>.Equals(next, _travel.From) && Refused(_states.Before, next));
                return held => _property.Read(held) == Some(next)
                    ? held
                    : _property.Write.ToFin(Fault.Of(EditingReason.ReadOnly, Key)).Bind(write => (beyond ? next : _property.Domain(held).Clamped(next)).Bind(reached => write(held, reached)));
            },
            None: static () => static held => held);

    private bool Refused(TState state, T value) => _property.Domain(state).Nearest(value).Refusal.IsSome;

    private Travel<T> Within(TState state) => _travel with { Scale = _property.Measure(state) };
}

internal sealed record Travel<T>(T From, T To, Option<Scale> Scale, Seq<Difference<T>> Items) where T : notnull {
    private static readonly Option<(Func<T, T, float, Option<T>> Toward, Func<T, T, float> Distance)> s_interpolated =
        StateShape.Implemented(typeof(T), typeof(IInterpolated<>)).Find(static held => held[0] == typeof(T))
            .Bind(static held => Optional(typeof(Travel<T>).GetMethod(nameof(Interpolated), BindingFlags.NonPublic | BindingFlags.Static)?.MakeGenericMethod(held).Invoke(obj: null, parameters: null)))
            .Bind(static made => made is ValueTuple<Func<T, T, float, Option<T>>, Func<T, T, float>> pair ? Some(pair) : None);

    private static (Func<TValue, TValue, float, Option<TValue>> Toward, Func<TValue, TValue, float> Distance) Interpolated<TValue>() where TValue : IInterpolated<TValue>
        => (static (from, to, progress) => from.Toward(to, progress), static (from, to) => from.Distance(to));

    internal Option<T> Moved(T value, double by) {
        bool alike = !Items.IsEmpty && Property.Of<T, T>([]).Differences(From, value).ForAll(static row => row.Divides);
        return Placed(value).Bind(Along) || s_interpolated.Bind(Between) || (alike ? new Differences<T>(Items).Moved(value, 0d, by).ToOption() : None);

        Option<T> Along((Numbers<T> Numbers, ScaleCurve Curve, Seq<(double At, double Low, double High)> Lanes, double Share) held) {
            double reached = held.Share + by;
            double end = double.Round(reached, 6, MidpointRounding.ToEven);
            double share = end is 0d or 1d ? end : reached;
            bool between = held.Lanes.ForAll(lane => lane.At.AlmostEqualRelative(double.Lerp(lane.Low, lane.High, held.Share), 1e-9d));
            return (between, share) switch {
                (true, 0d) => Some(From),
                (true, 1d) => Some(To),
                _ => held.Numbers.Written(value, held.Lanes.Map(lane => Stopped(held.Curve.Unwarped(lane.At + (share - held.Share) * (lane.High - lane.Low)))).Strict()).ToOption(),
            };
        }

        double Stopped(double number) => Scale.Map(scale => scale.Nearest(number).At).IfNone(number);

        Option<T> Between((Func<T, T, float, Option<T>> Toward, Func<T, T, float> Distance) held) {
            (T start, T end, float reach) = by < 0d ? (To, From, (float)-by) : (From, To, (float)by);
            return from target in held.Toward(start, end, reach)
                   from middle in held.Toward(value, target, 0.5f)
                   from reached in held.Toward(start, middle, 2f)
                   from moved in held.Toward(value, reached, 1f)
                   select moved;
        }
    }

    internal double Share(T value)
        => (Placed(value).Map(static held => held.Share)
            || s_interpolated.Map(held => (double)held.Distance(From, value) / held.Distance(From, To)).Filter(double.IsFinite)
            || (Items.IsEmpty ? None : Some(new Differences<T>(Items).Share(value))))
            .IfNone(() => EqDefault<T>.Equals(value, To) ? 1d : 0d);

    private Option<(Numbers<T> Numbers, ScaleCurve Curve, Seq<(double At, double Low, double High)> Lanes, double Share)> Placed(T value) {
        Option<Numbers<T>> numbers = value is Unicolour { Configuration: var shared } && ResponseBlend.Perceptual.Colors(shared) is Numbers<T> colors ? Some(colors) : Numbers<T>.Derived;
        Seq<ScaleCurve> curves = Scale.Map(static scale => scale.Curve).ToSeq().Add(new ScaleCurve.Linear());
        return numbers.Bind(held => curves.Choose(curve => Laid(held, curve)).Head);

        Option<(Numbers<T> Numbers, ScaleCurve Curve, Seq<(double At, double Low, double High)> Lanes, double Share)> Laid(Numbers<T> held, ScaleCurve curve) {
            (Seq<double> at, Seq<double> low, Seq<double> high) = (held.Read(value).Strict(), held.Read(From).Strict(), held.Read(To).Strict());
            Seq<(double At, double Low, double High)> lanes = low.Zip(high).Zip(at, (ends, number) =>
                (At: Unrolled(number, ends.First), Low: Unrolled(ends.First, ends.First), High: Unrolled(ends.Second, ends.First))).Strict();
            double share = lanes.Sum(static lane => (lane.At - lane.Low) * (lane.High - lane.Low)) / lanes.Sum(static lane => (lane.High - lane.Low) * (lane.High - lane.Low));
            return at.Count == low.Count && low.Count == high.Count && double.IsFinite(share) ? Some((held, curve, lanes, share)) : None;

            double Unrolled(double number, double origin)
                => curve is ScaleCurve.Periodic { Period: var period } ? origin + double.Ieee754Remainder(number - origin, period) : curve.Warped(number);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Differences {
    public static Differences<TState> Between<TState>(TState from, TState to) where TState : notnull
        => new(Property.Of<TState, TState>([]).Differences(from, to));
}
