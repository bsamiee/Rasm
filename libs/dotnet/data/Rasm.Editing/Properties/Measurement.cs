using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {
    private sealed record Part : IMemberReader<T, Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>> {
        public Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)> Read<TMember>(StateMember<T, TMember> member) where TMember : notnull
            => member.Set.Bind(set => Domain<TMember>.Crossed.Map<(Func<T, Option<double>>, Func<T, double, Fin<T>>)>(scalar => (
                owner => member.Get(owner).Map(scalar.Read),
                (owner, number) => member.Get(owner).ToFin(Fault.Of(EditingReason.Missing, member.Key))
                    .Bind(current => scalar.Read(current).Equals(number) ? owner : scalar.Written(Some(current), number).Bind(made => set(owner, made))))));
    }

    public bool Ordered { get; init; }

    internal static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(EditingReason.Unfit, numbers)) { Ordered = true })
        : Domain<T>.Crossed.Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(EditingReason.Missing, typeof(T)))
                .Bind(number => scalar.Read(value).Equals(number) ? value : scalar.Written(Some(value), number)))) || Listed() || Composed();

    // --- [EDITS]

    public Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after))
            .Find(static pair => pair.First != pair.Second)
            .Bind(static pair => pair.First is not 0d && double.IsFinite(pair.Second / pair.First) ? Some(pair.Second / pair.First) : None)
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => after);
    }

    // --- [SHAPES]

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(EditingReason.Unfit, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Stored: { Count: >= 2 } held } ? Some(held) : None
           from parts in members.Traverse(static member => member is IMember<T> owned
               ? owned.Read(new Part()) : Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>.None).As()
           select new Numbers<T>(
               value => parts.Choose(part => part.Read(value)),
               (value, numbers) => {
                   Seq<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)> present = parts.Filter(part => part.Read(value).IsSome).Strict();
                   return Fault.Unless(present.Count == numbers.Count, EditingReason.Range, numbers)
                       .Bind(_ => present.Zip(numbers).FoldM(value, static (owner, pair) => pair.First.Write(owner, pair.Second)).As());
               }) {
               Ordered = typeof(T).IsAssignableTo(typeof(ITuple)),
           };
}

public sealed record Measurement<T> where T : notnull {
    public Bound<T> Value { get; }
    public Numbers<T> Numbers { get; }
    public QuantityFormat Format { get; }
    public Option<Seq<double>> Values { get; }
    public Option<(double Low, double High)> Range { get; }
    public Scale Scale { get; }

    public Option<Factor> Fine { get; init; }
    public Option<double> Neutral { get; init; }
    public bool Ordered { get => field || Numbers.Ordered; init; }

    public Measurement(Bound<T> value, Numbers<T> numbers, QuantityFormat format) {
        (Value, Numbers, Format) = (value, numbers, format);
        Values = value.Value.Map(held => numbers.Read(held).Strict());
        Range = value.Range;
        Scale = value.Domain.EffectiveScale.Over((Values || Range.Map(static ends => Seq(ends.Low, ends.High))).IfNone([]));
    }

    // --- [READINGS]

    public Option<string> Text
        => (Value.Value.Bind(held => Values.Map(numbers => (numbers is [var only] ? Scale.DetentAt(only).Map(static mark => mark.Title) : None)
                .IfNone(() => Domain<T>.Displayed(held, Scale.Notation, Format, numbers)))))
            || Range.Map(ends => $"{Format.Write(Scale.Notation, ends.Low)}\u2013{Format.Write(Scale.Notation, ends.High)}");

    public string Written(double number)
        => (Scale.DetentAt(number).Map(static mark => mark.Title)
                || Value.Value.Filter(_ => Values.Exists(static held => held.Count is 1)).Map(held => Domain<T>.Displayed(held, Scale.Notation, Format, [number])))
            .IfNone(() => Format.Write(Scale.Notation, number));

    public Seq<double> Stops
        => (Scale.Detents.Map(static mark => mark.At) + Neutral.ToSeq() + (Scale.Endless ? [] : Seq(Scale.Ends.Low, Scale.Ends.High))).Filter(Shows).Distinct().Strict();

    public bool Shows(double number) => double.IsFinite(number) && number >= Scale.Ends.Low && number <= Scale.Ends.High;

    // --- [STEPS]

    private bool Discrete => Scale.Step is > 0d and < double.PositiveInfinity;

    private Option<double> Refinement(StepSize size) => Fine.Filter(_ => size == StepSize.Fine).Map(factor => (float)factor / size.Factor);

    private Scale Tuned(StepSize size) => Refinement(size).Filter(_ => Discrete).Map(finer => Scale with { Step = Scale.Step * finer }).IfNone(Scale);

    public double At(double share, StepSize size)
        => size == StepSize.Fine ? Fine.IsSome && !Discrete ? Scale.AtShare(share) : Tuned(size).Positioned(share, size)
            : Stops.Find(stop => double.Abs((float)Scale.Share(stop) - share) <= float.BitIncrement(1f) - 1f).IfNone(() => Scale.Positioned(share, size));

    public Option<double> Reach(double number, StepSize size)
        => (Discrete ? Seq(Scale.Step * size.Factor) : Seq(1, -1).Map(sign => double.Abs(Scale.Nudged(number, sign, size) - number)))
            .Find(static step => step is > 0d and < double.PositiveInfinity);

    public double Stepped(double number, int steps, StepSize size)
        => Refinement(size).Filter(_ => !Discrete && steps is not 0).Map(finer => Scale.HasStep
                ? double.Lerp(number, Scale.Nudged(number, steps, size), finer)
                : Scale.Moved(number, steps * Scale.Percent.Step * finer, size))
            .IfNone(() => Tuned(size).Nudged(number, steps, size));

    // --- [CHANGES]

    public (double Low, double High) Limits(Seq<double> values, int index) {
        int sign = values is [var first, _, ..] && first > values[^1] ? -1 : 1;
        return Ordered
            ? (Neighbour(index - sign).Fold(Scale.Limits.Low, double.Max), Neighbour(index + sign).Fold(Scale.Limits.High, double.Min))
            : Scale.Limits;

        Option<double> Neighbour(int at) => (at >= 0 ? values.At(at) : None).Filter(double.IsFinite);
    }

    public Option<T> Adjusted(T value, int index, Func<double, (double Low, double High), double> change)
        => from values in Some(Numbers.Read(value).Strict())
           from before in values.At(index)
           let limits = Limits(values, index)
           let target = change(before, limits)
           where double.IsFinite(target) && limits.Low <= limits.High
           let number = Scale.Nearest(double.Clamp(target, limits.Low, limits.High)).At
           from changed in Numbers.Written(value, values.Map((held, at) => at == index ? number : held)).ToOption()
           select changed;

    public Option<T> Stepped(T value, int index, int steps, StepSize size) => Adjusted(value, index, (number, _) => Stepped(number, steps, size));

    public Option<T> Ended(T value, int index, int sign)
        => Scale.Curve is ScaleCurve.Periodic ? None : Adjusted(value, index, (_, limits) => sign < 0 ? limits.Low : limits.High);

    public Option<T> Assigned(T value, int index, double number)
        => Adjusted(value, index, (_, limits) => Scale.Nearest(number) is { Refusal.IsNone: true, At: var at } && at >= limits.Low && at <= limits.High ? at : double.NaN);

    public Fin<T> Shifted(T value, int steps, Option<int> index = default) {
        (double low, double high) = Scale.Limits;
        return Numbers.Read(value).Strict() switch {
            [] => value,
            [var first, _, ..] values when Ordered => Together(values, double.Min(first, values[^1]), double.Max(first, values[^1])),
            var values => Numbers.Written(value, values.Map((held, at) => index.ForAll(only => only == at) ? Stepped(held, steps, StepSize.Normal) : held)),
        };

        Fin<T> Together(Seq<double> values, double from, double to) {
            double delta = steps * Some(to - from).Filter(span => span > 0d && !Discrete && (Scale.Endless || !Scale.HasStep))
                .IfNone(() => Reach(from, StepSize.Normal).IfNone(0d));
            return low - from <= high - to
                ? Numbers.Written(value, values.Map(held => held + double.Clamp(delta, low - from, high - to)))
                : Fault.Of(EditingReason.Range, (from, to));
        }
    }

    // --- [TEXT]

    public Bound<string> Typed {
        get {
            Bound<string> text = Value.Focused(held => Domain<T>.WrittenLiteral(Scale.Notation, Format.Culture, held) || Some(Format.Write(Scale.Notation, Numbers.Read(held))),
                Parsed, restored: Value.Restored);
            return text with {
                Edited = edit => edit.Phase == EditPhase.Cancel || edit.Phase == EditPhase.Begin
                    ? Value.Edited(new Edit<T>(edit.Phase, static current => current))
                    : edit.From(text.Value).Bind(typed => Confirmed(typed, None)).Match(
                        Succ: typed => Value.Edited(new Edit<T>(edit.Phase, current => Parsed(current, typed))),
                        Fail: error => Value.Edited(new Edit<T>(EditPhase.Preview, _ => error))),
            };
        }
    }

    public Fin<T> Parsed(T value, string text)
        => from read in Scanned(Numbers.Read(value), text)
           from _ in Refusal(read.Limits).Match<Fin<Unit>>(Some: static error => error, None: static () => unit)
           from made in read.Exact.Filter(_ => read.Limits.ForAll(static item => item.Number.Equals(item.Stop.At)))
               .Match(Some: static literal => literal, None: () => Numbers.Written(value, read.Limits.Map(static item => item.Stop.At)))
           select made;

    public Fin<string> Confirmed(string text, Option<string> pending) {
        Seq<double> basis = (Value.Value || Value.Reference || Value.Default).Map(Numbers.Read).IfNone([Scale.Origin]).Strict();
        return Scanned(basis, text).Bind(read => Refusal(read.Limits).Match(
            Some: error => pending == Some(text) ? Clamped(read.Limits.Map(static item => item.Stop.At)) : error,
            None: () => text));

        Fin<string> Clamped(Seq<double> stops) {
            QuantityFormat exact = Format with { Written = (kind, amount) => Some((kind.FromBase(amount).ToString("R", Format.Culture), Option<string>.None)) };
            return Seq(exact, Format).Map(written => written.Write(Scale.Notation, stops))
                .Find(candidate => Scanned(basis, candidate).Exists(read => Refusal(read.Limits).IsNone && read.Limits.Map(static item => item.Stop.At) == stops))
                .ToFin(Fault.Of(EditingReason.Range, stops));
        }
    }

    private Fin<(Seq<(double Number, Limit Stop)> Limits, Option<T> Exact)> Scanned(Seq<double> basis, string text) {
        string input = QuantityFormat.DecimalDigits(text);
        return Domain<T>.Literal(Scale.Notation, Format.Culture, input)
            .Map(exact => exact.Map(value => (Settled(Numbers.Read(value)), Some(value))))
            .IfNone(() => Format.Read(Scale, basis, input, expand: typeof(T) == typeof(Seq<double>)).Map(values => (Settled(values), Option<T>.None)));

        Seq<(double, Limit)> Settled(Seq<double> values) => values.Map(number => (number, Scale.Nearest(number))).Strict();
    }

    private Option<Error> Refusal(Seq<(double Number, Limit Stop)> limits) {
        return limits.Choose(item => item.Stop.Refusal.Map(reason => Error.New(reason.Code, Said(item.Number, item.Stop), reason))).Head;

        string Said(double number, double stop)
            => Some(number > stop ? Scale.High : Scale.Low).Filter(end => end.Excluded || number.Equals(stop)).Bind(_ => Scale.Extent(Format))
                .IfNone(() => Messages.Of(typeof(Measurement<T>).Assembly).Write(Format.Culture, number > stop ? "Limit.Above" : "Limit.Below",
                    ("limit", Format.Write(Scale.Notation, stop))));
    }
}
