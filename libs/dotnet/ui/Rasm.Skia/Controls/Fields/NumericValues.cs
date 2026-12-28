using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {
    private sealed record Part : IMemberReader<T, Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>> {
        public Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)> Read<TMember>(StateMember<T, TMember> member) where TMember : notnull
            => member.Set.Bind(set => Domain<TMember>.Crossed.Map<(Func<T, Option<double>>, Func<T, double, Fin<T>>)>(scalar => (
                owner => member.Get(owner).Map(scalar.Read),
                (owner, number) => member.Get(owner).ToFin(Fault.Of(SkiaReason.Missing, member.Key))
                    .Bind(current => scalar.Read(current).Equals(number) ? owner : scalar.Written(Some(current), number).Bind(made => set(owner, made))))));
    }

    internal bool Ordered { get; init; }

    internal static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(SkiaReason.Derived, numbers)) { Ordered = true })
        : Domain<T>.Crossed.Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(SkiaReason.Missing, typeof(T)))
                .Bind(number => scalar.Read(value).Equals(number) ? value : scalar.Written(Some(value), number)))) || Listed() || Composed();

    // --- [EDITS]

    internal Fin<T> Parsed(T value, Scale scale, QuantityFormat format, string text)
        => Scanned(scale, format, Read(value), text).Bind(held => held.Limits.Choose(static item => item.Stop.Refusal).Head.Match(
            Some: static error => error,
            None: () => Rebuilt(value, held.Limits, held.Exact)));

    internal Fin<T> Rebuilt(T value, Seq<(double Number, Limit Stop)> limits, Option<T> exact)
        => exact.Filter(_ => limits.ForAll(static item => item.Number.Equals(item.Stop.At))).Match(
            Some: static literal => literal,
            None: () => Written(value, limits.Map(static item => item.Stop.At)));

    internal Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after))
            .Find(static pair => pair.First != pair.Second)
            .Bind(static pair => pair.First is not 0d && double.IsFinite(pair.Second / pair.First) ? Some(pair.Second / pair.First) : None)
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => after);
    }

    internal Fin<(Seq<(double Number, Limit Stop)> Limits, Option<T> Exact)> Scanned(Scale scale, QuantityFormat format, Seq<double> basis, string text) {
        Seq<(double, Limit)> Limits(Seq<double> values) => values.Map(number => (number, scale.Nearest(number))).Strict();
        string input = TextField.DecimalDigits(text);
        return Domain<T>.Literal(scale.Notation, format.Culture, input)
            .Map(exact => exact.Map(value => (Limits(Read(value)), Some(value))))
            .IfNone(() => format.Read(scale, basis, input, expand: typeof(T) == typeof(Seq<double>)).Map(values => (Limits(values), Option<T>.None)));
    }

    // --- [SHAPES]

    internal static Scale Scaled(Domain<T> domain)
        => domain switch {
            Domain<T>.Measured { Scale: var scale } => scale,
            Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File
                => (StateShape.Of<T>() is StateShape.Value { Notation: var quantity } ? quantity : None).Map(static quantity => new Scale(quantity)).IfNone(Scale.Free),
        };

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(SkiaReason.Derived, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Stored: { Count: >= 2 } held } ? Some(held) : None
           from parts in members.Traverse(static member => member is StateMember<T> owned
               ? owned.Read(new Part()) : Option<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)>.None).As()
           select new Numbers<T>(
               value => parts.Choose(part => part.Read(value)),
               (value, numbers) => {
                   Seq<(Func<T, Option<double>> Read, Func<T, double, Fin<T>> Write)> present = parts.Filter(part => part.Read(value).IsSome).Strict();
                   return Fault.Unless(present.Count == numbers.Count, SkiaReason.Range, numbers)
                       .Bind(_ => present.Zip(numbers).FoldM(value, static (owner, pair) => pair.First.Write(owner, pair.Second)).As());
               }) {
               Ordered = typeof(T).IsAssignableTo(typeof(ITuple)),
           };
}

internal sealed class NumericField<T>(Numbers<T> numbers, Bound<T> bound, QuantityFormat format, Option<Factor> fine, Option<double> neutral, bool ordered = false) where T : notnull {
    private readonly bool _ordered = numbers.Ordered || ordered;

    internal Numbers<T> Numbers => numbers;
    internal QuantityFormat Format => format;
    internal Option<Seq<double>> Values { get; } = bound.Value.Map(value => numbers.Read(value).Strict());
    internal Option<(double Low, double High)> Range { get; } = bound.ValueState is FieldValue<T>.Mixed mixed ? mixed.Range : None;
    internal Ticks Ticks => field ??= new(Numbers<T>.Scaled(bound.Domain).Over(Values.IfNone(() => Range.Map(static ends => Seq(ends.Low, ends.High)).IfNone([]))), fine, neutral);
    internal Scale Scale => Ticks.Scale;

    private Option<string> Written => bound.Value.Bind(value => Values.Map(shown => Domain<T>.Displayed(value, Scale.Notation, format, shown)))
        || Range.Map(ends => $"{format.Write(Scale.Notation, ends.Low)}\u2013{format.Write(Scale.Notation, ends.High)}");

    internal Option<AccessValue> Spoken => Written.Map<AccessValue>(static value => new AccessValue.Text(value));

    // --- [ENTRY]

    internal View Text
        => (Values.Bind(static shown => shown is [var held] ? Some(held) : None).Bind(Scale.LandmarkAt).Map(static mark => mark.Title) || Written).Map<View>(label => new View.Text(label) {
            Role = TypeRole.Value,
            MaxLines = 1,
            Style = bound.Mixed ? new(StyleRole.Readout) { States = [StyleState.Mixed] } : Look.None,
        }).IfNone(Bound.Blank);

    internal View Entry
        => bound.Settable ? new View.Opening(Text, Editor) {
            Key = new Key.Named("Edit").Under(bound.Key),
            Trigger = new Trigger.Typed { Scope = bound.Key },
            Side = UnitPoint.Center,
            Spoken = Reading.Described(bound, Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Reading.Words.Write(format.Culture, "Value.Edit", ("field", bound.Name)),
                Value = Spoken,
            }),
        } : Text;

    private TextField Editor() {
        Bound<string> entry = bound.Focused(value => Domain<T>.WrittenLiteral(Scale.Notation, format.Culture, value)
            || Some(format.Write(Scale.Notation, numbers.Read(value))), Admitted, restored: bound.Restored);
        Seq<double> basis = (bound.Value || bound.Reference || bound.Default).Map(numbers.Read).IfNone([Scale.Origin]).Strict();
        return new TextField(entry with { Edited = Edited }) { Confirm = Some(Confirm) };

        Fin<string> Confirm(string text, Option<string> pending)
            => numbers.Scanned(Scale, format, basis, text).Bind(held => Refusal(held.Limits).Match(
                Some: error => pending == Some(text) ? ClampedText(held.Limits.Map(static limit => limit.Stop.At)) : error,
                None: () => text));

        Fin<T> Admitted(T value, string text)
            => numbers.Scanned(Scale, format, numbers.Read(value), text).Bind(held => Refusal(held.Limits).Match(
                Some: static error => error,
                None: () => numbers.Rebuilt(value, held.Limits, held.Exact)));

        Option<Error> Refusal(Seq<(double Number, Limit Stop)> limits)
            => limits.Choose(item => item.Stop.Refusal.Map(reason => Error.New(reason.Code,
                Reading.Words.Write(format.Culture, item.Number > item.Stop.At ? "Limit.Above" : "Limit.Below",
                    ("limit", format.Write(Scale.Notation, item.Stop.At))), reason))).Head;

        Fin<string> ClampedText(Seq<double> stops) {
            QuantityFormat exact = format with {
                Written = (kind, amount) => Some((kind.FromBase(amount).ToString("R", format.Culture), Option<string>.None)),
            };
            return Seq(exact, format).Map(written => written.Write(Scale.Notation, stops))
                .Find(candidate => numbers.Scanned(Scale, format, basis, candidate).Exists(parsed =>
                    Refusal(parsed.Limits).IsNone && parsed.Limits.Map(static item => item.Stop.At) == stops))
                .ToFin(Fault.Of(SkiaReason.Range, stops));
        }

        IO<Unit> Edited(Edit<string> edit)
            => edit.Phase == EditPhase.Cancel || edit.Phase == EditPhase.Begin
                ? bound.Edited(new Edit<T>(edit.Phase, static current => current))
                : edit.From(entry.Value).Bind(text => Confirm(text, None)).Match(
                    Succ: text => bound.Edited(new Edit<T>(edit.Phase, current => Admitted(current, text))),
                    Fail: error => bound.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
    }

    // --- [DRAGGING]

    internal Part.Drag<T> Drag(Seq<int> channels, Func<double, Vector2> project, Func<Vector2, Gear, double> place, bool snaps) {
        Grips<T> grips = Ticks.Stepping(FieldGrips.Fixed<T>(value => {
            Seq<double> values = numbers.Read(value).Strict();
            return channels.Choose(index => values.At(index).Map(number => new Grip(Grips.Keyed(index), project(Scale.Share(number)))));
        }, (value, key, to, gear) => Adjust(value, key, (_, _) => place(to, gear))), Adjust);
        return new(bound, grips) {
            Fine = fine,
            Snaps = snaps,
            Detents = Ticks.Stops.Map(stop => project(stop.Share)).Distinct().Strict(),
            Face = (key, _) => new View.Layers {
                Spoken = (from values in Values
                          from index in FieldGrips.Channel(key)
                          from number in values.At(index)
                          select Ticks.Spoken(bound, format, number, Limits(values, index), index, values.Count)).IfNone(Accessible.Derived),
            },
        };

        Option<T> Adjust(T value, Key key, Func<double, (double Low, double High), double> change)
            => from index in FieldGrips.Channel(key)
               let values = numbers.Read(value).Strict()
               from before in values.At(index)
               let range = Limits(values, index)
               let target = change(before, range)
               where double.IsFinite(target) && range.Low <= range.High
               let number = Scale.Nearest(double.Clamp(target, range.Low, range.High)).At
               from changed in numbers.Written(value, values.Map((held, channel) => channel == index ? number : held)).ToOption()
               select changed;
    }

    private (double Low, double High) Limits(Seq<double> values, int index) {
        int sign = values is [var first, _, ..] && first > values[^1] ? -1 : 1;
        Option<double> At(int channel) => channel >= 0 ? values.At(channel) : None;
        return _ordered
            ? (At(index - sign).Filter(double.IsFinite).Fold(Scale.Limits.Low, double.Max),
                At(index + sign).Filter(double.IsFinite).Fold(Scale.Limits.High, double.Min))
            : Scale.Limits;
    }
}

internal sealed class Ticks(Scale scale, Option<Factor> fine, Option<double> neutral = default) {
    internal Scale Scale => scale;

    internal bool Discrete => scale.Step is > 0d and < double.PositiveInfinity;

    internal Seq<(double At, float Share, Option<StyleRole> Role)> Stops { get; } = (
        from stop in scale.Landmarks.Map(static mark => (mark.At, Role: Some(StyleRole.Grid)))
            + neutral.Map(static at => (At: at, Role: Some(StyleRole.Needle))).ToSeq()
            + (scale.Endless ? [] : Seq((At: scale.Ends.Low, Role: Option<StyleRole>.None), (At: scale.Ends.High, Role: Option<StyleRole>.None)))
        where double.IsFinite(stop.At) && stop.At >= scale.Ends.Low && stop.At <= scale.Ends.High
        select (stop.At, (float)scale.Share(stop.At), stop.Role)).Strict();

    internal Seq<(float Share, StyleRole Role)> Marked => Stops.Choose(static stop => stop.Role.Map(role => (stop.Share, Role: role))).Distinct().Strict();

    internal double Quantized(double share, Gear gear)
        => gear == Gear.Fine ? fine.IsSome && !Discrete ? scale.AtShare(share) : Tuned(gear).Positioned(share, gear)
            : Stops.Find(stop => double.Abs(stop.Share - share) <= float.BitIncrement(1f) - 1f).Map(static stop => stop.At)
                .IfNone(() => scale.Positioned(share, gear));

    internal Option<double> Reach(double current, Gear gear)
        => (Discrete ? Seq(scale.Step * gear.Factor) : Seq(1, -1).Map(sign => double.Abs(scale.Nudged(current, sign, gear) - current)))
            .Find(static step => step is > 0d and < double.PositiveInfinity);

    internal double Stepped(double current, int steps, Gear gear)
        => fine.Filter(_ => gear == Gear.Fine && !Discrete && steps is not 0).Map(factor => scale.HasStep
                ? double.Lerp(current, scale.Nudged(current, steps, gear), (float)factor / gear.Factor)
                : scale.Moved(current, steps * Scale.Percent.Step * ((float)factor / gear.Factor), gear))
            .IfNone(() => Tuned(gear).Nudged(current, steps, gear));

    internal Grips<T> Stepping<T>(Grips<T> grips, Func<T, Key, Func<double, (double Low, double High), double>, Option<T>> adjust) where T : notnull
        => grips with {
            Incremented = Some<Func<T, Key, int, Gear, KeyModifiers, Option<T>>>((value, key, steps, gear, _) => adjust(value, key, (current, _) => Stepped(current, steps, gear))),
            Endpoint = Some<Func<T, Key, int, Option<T>>>((value, key, sign) => scale.Curve is ScaleCurve.Periodic ? None
                : adjust(value, key, (_, limits) => sign < 0 ? limits.Low : limits.High)),
            Assigned = Some<Func<T, Key, double, Option<T>>>((value, key, target) => adjust(value, key, (_, limits) =>
                scale.Nearest(target) is { Refusal.IsNone: true, At: var at } && at >= limits.Low && at <= limits.High ? at : double.NaN)),
        };

    private Scale Tuned(Gear gear)
        => fine.Filter(_ => gear == Gear.Fine && Discrete).Map(factor => scale with { Step = scale.Step * ((float)factor / gear.Factor) }).IfNone(scale);

    internal Accessible Spoken<T>(Bound<T> bound, QuantityFormat format, double number, (double Low, double High) range, int index, int count) where T : notnull
        => Reading.Described(bound, Accessible.Derived with {
            Role = AccessRole.Slider,
            Label = Reading.Component(bound, format, index, count),
            Value = Some<AccessValue>(new AccessValue.Ranged(number, range.Low, range.High) {
                Description = scale.LandmarkAt(number).Map(static mark => mark.Title)
                    || Some(bound.Value.Filter(_ => count is 1).Map(value => Domain<T>.Displayed(value, scale.Notation, format, [number])).IfNone(() => format.Write(scale.Notation, number))),
            }),
            Range = Reach(number, Gear.Normal).Map(step => new AccessRange(number, range.Low, range.High) {
                SmallStep = step,
                LargeStep = Reach(number, Gear.Coarse),
            }),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FieldGrips {
    private static readonly StyleSheet s_hidden = new([(StyleRole.Handle, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, new Metric.Controls(0f))] })]);

    internal static Grips<T> Fixed<T>(Func<T, Seq<Grip>> read, Func<T, Key, Vector2, Gear, Option<T>> place) where T : notnull
        => new(read, (value, targets, modifiers) => (targets.Fold(value, (held, target) =>
            place(held, target.Key, target.At, Gear.Adjusting(modifiers)).IfNone(held)), [])) {
            Placed = Some<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>((value, at, nearest, modifiers) =>
                from key in nearest
                from moved in place(value, key, at, Gear.Adjusting(modifiers))
                select (moved, key)),
        };

    internal static Grips<T> Geared<T>(Grips<T> grips, Option<Vector2> divisions = default) where T : notnull {
        Vector2 lattice = divisions.IfNone(new Vector2(20f));
        return grips with {
            Moved = (value, targets, modifiers) => {
                Seq<Grip> held = grips.Read(value).Strict();
                return grips.Moved(value, targets.Map(target => target with {
                    At = Quantized(held.Find(grip => grip.Key == target.Key).Map(static grip => grip.At), target.At, modifiers),
                }), modifiers);
            },
            Placed = grips.Placed.Map<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>(place =>
                (value, at, nearest, modifiers) => place(value, Quantized(None, at, modifiers), nearest, modifiers)),
        };

        Vector2 Quantized(Option<Vector2> from, Vector2 to, KeyModifiers modifiers)
            => Gear.Adjusting(modifiers) == Gear.Coarse
                ? Vector2.ConditionalSelect(Vector2.Equals(from.IfNone(new Vector2(float.NaN)), to), to, Vector2.Round(to * lattice) / lattice)
                : to;
    }

    internal static Vector2 OnTrack(PhysicalAxis along, double share) => along.With(UnitPoint.Center.Vector, (float)share);

    internal static Option<int> Channel(Key key) => key is Key.Ordinal { Index: <= int.MaxValue and var index } ? Some((int)index) : None;

    internal static View Chevron(bool flipped)
        => new View.Layers { Style = new(StyleRole.Chevron) { Transform = flipped ? Some(SKMatrix.CreateScale(-1f, 1f)) : None } };

    internal static View.Grid Scrubbed<T>(Part.Drag<T> drag, View entry, Option<View> help = default, Option<Key> shared = default) where T : notnull
        => new(new Tracks(Sizing.Content, Sizing.Fill) { Shared = shared }, Seq(
            new View.Layers(
                new View.Text(drag.Value.Name) { Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half },
                (drag with { Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)) }).Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal)).Grown()) {
                Style = Look.None with { States = drag.Value.Marks.Union(drag.Value.Settable ? [] : [StyleState.Disabled]), Rules = s_hidden },
                Behavior = Behavior.None with { Help = help },
            }, entry));
}
