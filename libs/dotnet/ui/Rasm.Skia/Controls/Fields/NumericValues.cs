using System.Runtime.CompilerServices;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {

    // --- [EXACT_ENTRY]

    internal (Scale Scale, Option<Seq<double>> Values, Option<(double Low, double High)> Range) Values(Bound<T> bound) {
        Option<Seq<double>> values = bound.Value.Map(value => Read(value).Strict());
        Option<(double Low, double High)> range = bound.ValueState is FieldValue<T>.Mixed mixed ? mixed.Range : None;
        return (Scaled(bound.Domain).Over(values.IfNone(() => range.Map(static ends => Seq(ends.Low, ends.High)).IfNone([]))), values, range);
    }

    internal (View Text, View Entry, Option<AccessValue> Spoken) Entry(Bound<T> bound, Scale scale, QuantityFormat format,
        Option<Seq<double>> values, Option<(double Low, double High)> mixedRange) {
        Option<double> single = values.Bind(static shown => shown is [var held] ? Some(held) : None);
        Option<string> written = values.Map(shown => format.Write(scale.Notation, shown))
            || mixedRange.Map(range => $"{format.Write(scale.Notation, range.Low)}\u2013{format.Write(scale.Notation, range.High)}");
        Option<AccessValue> spoken = written.Map<AccessValue>(static value => new AccessValue.Text(value));
        View text = (single.Bind(scale.LandmarkAt).Map(static mark => mark.Title) || written).Map<View>(label => new View.Text(label) {
            Role = TypeRole.Value,
            MaxLines = 1,
            Style = bound.Mixed ? new(StyleRole.Readout) { States = [StyleState.Mixed] } : Look.None,
        }).IfNone(Bound.Blank);
        return (text, bound.Settable ? new View.Opening(text, new Lazy<View>(() => Editor(bound, Scaled(bound.Domain), format))) {
            Key = new Key.Named("Edit").Under(bound.Key),
            Trigger = new Trigger.Typed { Scope = bound.Key },
            Side = UnitPoint.Center,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(format.Culture, "Value.Edit", ("field", bound.Name)),
                Help = bound.Refused.Map(static error => error.Message) || bound.Help,
                Value = spoken,
                Validation = bound.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        } : text, single.Map<AccessValue>(held => new AccessValue.Ranged(held, scale.Limits.Low, scale.Limits.High) { Description = written }) || spoken);
    }

    private TextField Editor(Bound<T> bound, Scale scale, QuantityFormat format) {
        Bound<string> entry = bound.Focused(value => Domain<T>.WrittenLiteral(scale.Notation, format.Culture, value)
            || Some(format.Write(scale.Notation, Read(value))), (value, text) => Parsed(value, scale, format, text));
        return new TextField(entry with { Edited = Edited }) {
            Confirm = Some(Confirm),
        };

        Fin<string> Confirm(string text, Option<string> pending)
            => (bound.Value || bound.Reference).ToFin(Fault.Of(SkiaReason.Missing, bound.Key))
                .Bind(value => Domain<T>.Literal(scale.Notation, format.Culture, text).Map(exact => exact.Map(Read))
                    .IfNone(() => format.Read(scale, Read(value), text)))
                .Bind(parsed => {
                    Seq<(double Number, Limit Stop)> limits = parsed.Map(number => (number, scale.Nearest(number)));
                    return limits.Choose(item => item.Stop.Refusal.Map(reason => Error.New(reason.Code,
                        Messages.Of(typeof(View).Assembly).Write(format.Culture, item.Number > item.Stop.At ? "Limit.Above" : "Limit.Below",
                            ("limit", format.Write(scale.Notation, item.Stop.At))), reason))).Head.Match<Fin<string>>(
                        Some: error => pending == Some(text) ? format.Write(scale.Notation, limits.Map(static item => item.Stop.At)) : error,
                        None: () => text);
                });

        IO<Unit> Edited(Edit<string> edit)
            => edit.Phase == EditPhase.Cancel || edit.Phase == EditPhase.Begin
                ? bound.Edited(new Edit<T>(edit.Phase, static current => current))
                : edit.From(entry.Value).Bind(text => Confirm(text, None)).Match(
                    Succ: text => bound.Edited(new Edit<T>(edit.Phase, current => Parsed(current, scale, format, text))),
                    Fail: error => bound.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
    }

    // --- [DERIVATION]

    internal bool Ordered { get; init; }

    internal Fin<T> Parsed(T value, Scale scale, QuantityFormat format, string text)
        => Domain<T>.Literal(scale.Notation, format.Culture, text)
            .IfNone(() => format.Read(scale, Read(value), text).Bind(parsed => Written(value, parsed)));

    internal Fin<T> Replaced(T value, Seq<double> shown, int channel, double number)
        => Written(value, shown.Map((held, index) => index == channel ? number : held));

    internal static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(SkiaReason.Derived, numbers)) { Ordered = true })
        : Single() || Listed() || Composed();

    internal static Scale Scaled(Domain<T> domain)
        => domain switch {
            Domain<T>.Measured { Scale: var scale } => scale,
            Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File
                => (StateShape.Of<T>() is StateShape.Value { Notation: var quantity } ? quantity : None).Map(static quantity => new Scale(quantity)).IfNone(Scale.Free),
        };

    internal Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after))
            .Find(static pair => pair.First != pair.Second)
            .Bind(static pair => pair.First is 0d ? None : Some(pair.Second / pair.First))
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => after);
    }

    private static Option<Numbers<T>> Single()
        => Domain<T>.Crossed.Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(SkiaReason.Missing, typeof(T)))
                .Bind(number => scalar.Read(value).Equals(number) ? value : scalar.Written(Some(value), number))));

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(SkiaReason.Derived, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Members: { Count: >= 2 and <= 4 } held } ? Some(held) : None
           from parts in members.Traverse(static member => member is StateMember<T> owned
               ? owned.Read(new Part()) : Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>.None).As()
           select new Numbers<T>(
               value => parts.Choose(part => part.Read(value)),
               (value, numbers) => parts.Zip(numbers).FoldM(value, static (owner, pair) => pair.First.Write(owner, pair.Second)).As()) {
               Ordered = typeof(T).IsAssignableTo(typeof(ITuple)),
           };

    private sealed record Part : IMemberReader<T, Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>> {
        public Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)> Read<TMember>(StateMember<T, TMember> member) where TMember : notnull
            => member.Set.Bind(set => Domain<TMember>.Crossed.Map<(Func<T, Option<double>>, Func<T, double, Fin<T>>)>(scalar => (
                owner => member.Get(owner).Map(scalar.Read),
                (owner, number) => member.Get(owner).ToFin(Fault.Of(SkiaReason.Missing, member.Key))
                    .Bind(current => scalar.Read(current).Equals(number) ? owner : scalar.Written(Some(current), number).Bind(made => set(owner, made))))));
    }
}
