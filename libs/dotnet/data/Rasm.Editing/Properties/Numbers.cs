using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;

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

    public static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(EditingReason.Unfit, numbers)) { Ordered = true })
        : Domain<T>.Crossed.Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(EditingReason.Missing, typeof(T)))
                .Bind(number => scalar.Read(value).Equals(number) ? value : scalar.Written(Some(value), number)))) || Listed() || Composed();

    // --- [EDITS]

    public Fin<T> Parsed(T value, Scale scale, QuantityFormat format, string text)
        => Scanned(scale, format, Read(value), text).Bind(held => held.Limits.Choose(static item => item.Stop.Refusal).Head.Match(
            Some: static error => error,
            None: () => Rebuilt(value, held.Limits, held.Exact)));

    public Fin<T> Rebuilt(T value, Seq<(double Number, Limit Stop)> limits, Option<T> exact)
        => exact.Filter(_ => limits.ForAll(static item => item.Number.Equals(item.Stop.At))).Match(
            Some: static literal => literal,
            None: () => Written(value, limits.Map(static item => item.Stop.At)));

    public Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after))
            .Find(static pair => pair.First != pair.Second)
            .Bind(static pair => pair.First is not 0d && double.IsFinite(pair.Second / pair.First) ? Some(pair.Second / pair.First) : None)
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => after);
    }

    public Fin<(Seq<(double Number, Limit Stop)> Limits, Option<T> Exact)> Scanned(Scale scale, QuantityFormat format, Seq<double> basis, string text) {
        Seq<(double, Limit)> Limits(Seq<double> values) => values.Map(number => (number, scale.Nearest(number))).Strict();
        string input = QuantityFormat.DecimalDigits(text);
        return Domain<T>.Literal(scale.Notation, format.Culture, input)
            .Map(exact => exact.Map(value => (Limits(Read(value)), Some(value))))
            .IfNone(() => format.Read(scale, basis, input, expand: typeof(T) == typeof(Seq<double>)).Map(values => (Limits(values), Option<T>.None)));
    }

    // --- [SHAPES]

    public static Scale Scaled(Domain<T> domain)
        => domain switch {
            Domain<T>.Measured { Scale: var scale } => scale,
            Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File
                => (StateShape.Of<T>() is StateShape.Value { Notation: var quantity } ? quantity : None).Map(static quantity => new Scale(quantity)).IfNone(Scale.Free),
        };

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(EditingReason.Unfit, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Stored: { Count: >= 2 } held } ? Some(held) : None
           from parts in members.Traverse(static member => member is StateMember<T> owned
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
