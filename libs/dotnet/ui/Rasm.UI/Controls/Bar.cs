using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Thinktecture.Internal;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bar<T>(Bound<T> Value) : View.Component where T : notnull {
    private static readonly NodaTime.Duration s_repeat = NodaTime.Duration.FromMilliseconds(50);
    private static readonly Vector2 s_middle = new((float)Fraction.Half);

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    public bool Filled { get; init; } = true;
    public bool Ends { get; init; }
    public Seq<View> Behind { get; init; }
    public Seq<(string Name, T Value)> Presets { get; init; }
    public Option<Factor> Fine { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(Some: numbers => Shown(numbers, context), None: () => new Reading<T>(Value).Drawn(context));

    private View Shown(Numbers<T> numbers, Context context) {
        Option<Seq<double>> values = Value.Value.Map(numbers.Read);
        Scale scale = Widened(Numbers<T>.Scaled(Value.Domain), values.IfNone([]));
        View text = Written(scale, values, context);
        View entry = new View.Opening(text, new Lazy<View>(() => new TextField(Entry(numbers, scale, values, context)))) { Trigger = new Trigger.Typed(), Side = UnitPoint.Center };
        View face = Form switch {
            var form when form == ControlForm.Scrub => Scrubbed(numbers, scale, entry),
            var form when form == ControlForm.Stepper => new View.Stack(PhysicalAxis.Horizontal, Arrow(numbers, values, -1), entry with { Sizing = entry.Sizing with { Width = Sizing.Fill } }, Arrow(numbers, values, 1)),
            var form => Arrowed(numbers, scale, values, Barred(numbers, scale, values, form == ControlForm.Meter ? None : Some(entry))),
        };
        return (face with {
            Style = new(Filled ? StyleRole.Field : StyleRole.Track) { States = Reading.Marks(Value) },
            Behavior = face.Behavior with { Help = Form == ControlForm.Meter ? Some(text) : face.Behavior.Help },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Orientation = Along,
                Value = values.Bind(shown => shown.Count switch {
                    1 => shown.Head.Map(held => (AccessValue)new AccessValue.Ranged(held, scale.Low, scale.High)),
                    _ => Some<AccessValue>(new AccessValue.Text(Value.Text)),
                }),
            },
        }).Stretched(Along);
    }

    private View Barred(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, Option<View> label) {
        Seq<int> indices = toSeq(Range(0, values.Map(static shown => shown.Count).IfNone(1))).Strict();
        Seq<View> tracks = numbers.Ordered || Ends ? [Track(numbers, scale, indices, values)] : indices.Map(index => Track(numbers, scale, [index], values));
        return new View.Layers((tracks.Count == 1 ? tracks : Seq<View>(new View.Stack(Along, tracks) { Gap = Gap.Row })) + label.ToSeq()) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Track(Numbers<T> numbers, Scale scale, Seq<int> held, Option<Seq<double>> values) {
        PlotPlane.Track plane = PlotPlane.Track.Unit(Along);
        return new Part.Drag<T>(Value, Grips.Fixed(held.Map(index => Lens<T, Vector2>.New(
            value => Along.With(s_middle, (float)scale.Share(numbers.Read(value).At(index).IfNone(scale.Origin))),
            at => value => Moved(numbers, scale, value, index, Along.Of(at)))))) {
            Gearing = Fine.Map(static fine => (float)fine),
        }.Drawn(plane, Behind
            + (Filled ? [] : Seq<View>(new View.Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + values.Bind(shown => Spanned(scale, held.Choose(index => shown.At(index)))).ToSeq());
    }

    private View Scrubbed(Numbers<T> numbers, Scale scale, View entry) {
        PlotPlane.Track plane = PlotPlane.Track.Unit(PhysicalAxis.Horizontal);
        View handle = new Part.Drag<T>(Value, Grips.Along(plane, Lens<T, float>.New(
            value => (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)),
            share => value => Moved(numbers, scale, value, 0, share)))) {
            Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
            Gearing = Fine.Map(static fine => (float)fine),
        }.Drawn(plane, new View.Text(Value.Name) { Role = TypeRole.Label, Layout = new() { MaxLines = 1 } });
        return new View.Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(handle, entry));
    }

    private View Arrowed(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, View bar)
        => scale.Step > 0d || numbers.Ordered
            ? new View.Stack(PhysicalAxis.Horizontal, Arrow(numbers, values, -1), bar, Arrow(numbers, values, 1)) { Gap = Gap.Row }
            : bar;

    private View Arrow(Numbers<T> numbers, Option<Seq<double>> values, int sign)
        => new View.Layers {
            Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None },
            Behavior = Behavior.None with { Part = new Part.Press(_ => Shifted(numbers, values, sign)) { Repeats = s_repeat } },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private View Written(Scale scale, Option<Seq<double>> values, Context context)
        => values.Map(shown => (View)new View.Text(Presets.Find(preset => Value.Value.Exists(held => held.Equals(preset.Value))).Map(static preset => preset.Name)
            .IfNone(() => context.Format.Culture.TextInfo.Listed(shown.Map(held => context.Format.Write(scale.Quantity, held))))) {
            Role = TypeRole.Value,
            Layout = new() { MaxLines = 1 },
        }).IfNone(Reading.Dash);

    // --- [EDITS]

    private T Moved(Numbers<T> numbers, Scale scale, T value, int index, float share) {
        Seq<double> now = numbers.Read(value);
        double target = scale.Moved(scale.Ends.Low, share, Gear.Normal);
        double placed = numbers.Ordered || Ends
            ? double.Clamp(target, now.At(index - 1).IfNone(double.NegativeInfinity), now.At(index + 1).IfNone(double.PositiveInfinity))
            : target;
        return numbers.Written(value, now.Map((held, at) => at == index ? placed : held)).IfFail(value);
    }

    private IO<Unit> Shifted(Numbers<T> numbers, Option<Seq<double>> values, int sign)
        => values.Filter(_ => numbers.Ordered)
            .Bind(shown => from first in shown.Head from last in shown.Last select shown.Map(held => held + sign * (last - first)))
            .Match(
                Some: shifted => IO.lift(() => Value.Value.ToFin(Fault.Of(UIReason.Missing, Value.Key)).Bind(value => numbers.Written(value, shifted)))
                    .Bind(next => Value.Write(EditPhase.Commit, next)),
                None: () => Value.Stepped(sign, Gear.Normal));

    private Bound<string> Entry(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, Context context) {
        string shown = values.Map(held => context.Format.Culture.TextInfo.Listed(held.Map(number => context.Format.Write(scale.Quantity, number)))).IfNone("");
        return new(Value.Key, Value.Name, Some(shown), edit => when(edit.Phase == EditPhase.Commit, IO.lift(() =>
                from typed in edit.Change(shown)
                from current in Value.Value.ToFin(Fault.Of(UIReason.Missing, Value.Key))
                from parsed in Parsed(scale, numbers.Read(current), typed, context)
                from next in numbers.Written(current, parsed)
                select next)
            .Bind(next => Value.Write(EditPhase.Commit, next))).As()) {
            Help = Value.Help,
            Settable = Value.Settable,
            Refused = Value.Refused,
        };
    }

    private static Fin<Seq<double>> Parsed(Scale scale, Seq<double> now, string typed, Context context) {
        Seq<string> parts = toSeq(typed.Split(context.Format.Culture.TextInfo.ListSeparator, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
        return parts.Count == now.Count
            ? parts.Zip(now).Traverse(part => context.Format.Read(scale.Quantity, part.Second, part.First)).As()
            : Fault.Of(UIReason.Unreadable, typed);
    }

    // --- [PLACES]

    private Option<View> Spanned(Scale scale, Seq<double> shown)
        => Reach.Of([.. (shown.Count == 1 ? shown.Add(scale.Origin) : shown).Map(held => (float)scale.Share(held))]).Range
            .Map(span => (View)new View.Mark(Along.Map(horizontal: new Figure.Region { First = span }, vertical: new Figure.Region { Second = span })) {
                Style = new(StyleRole.Span),
            });

    private static Scale Widened(Scale scale, Seq<double> values)
        => (scale.Usual || (double.IsFinite(scale.Low) && double.IsFinite(scale.High) ? Some((Low: scale.Low, High: scale.High)) : None))
            .Map(ends => scale with { Usual = Some((Low: Enumerable.Min(values.Add(ends.Low)), High: Enumerable.Max(values.Add(ends.High)))) })
            .IfNone(scale);
}

internal sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {

    // --- [DERIVATION]

    private static readonly ReflectionTypeShapeProvider s_provider = ReflectionTypeShapeProvider.Default;
    private static readonly ParameterExpression s_held = Expression.Parameter(typeof(object));
    private static readonly MethodInfo s_numeric = ((Func<(Func<object, double> Read, Func<object, double, Fin<object>> Written)>)Numeric<int>).Method.GetGenericMethodDefinition();

    internal bool Ordered { get; init; }

    internal static Option<Numbers<T>> Derived { get; } = Single() || Listed() || Composed();

    internal static Scale Scaled(Domain<T> domain)
        => domain switch {
            Domain<T>.Measured { Scale: var scale } => scale,
            Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File
                => (StateShape.Of<T>() is StateShape.Value { Quantity: var quantity } ? quantity : None).Map(static quantity => new Scale(quantity)).IfNone(Scale.Free),
        };

    internal Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after)).Map(static (pair, index) => (Pair: pair, Index: index))
            .Find(static row => row.Pair.First != row.Pair.Second)
            .Bind(static row => row.Pair.First is 0d ? None : Some(row.Pair.Second / row.Pair.First))
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => FinSucc(after));
    }

    private static Option<Numbers<T>> Single()
        => Scalar(typeof(T)).Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(number => scalar.Written(value, number)).Bind(Typed)));

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [], static (_, numbers) => numbers is T made ? FinSucc(made) : Fault.Of(UIReason.Derived, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Members: { Count: >= 2 and <= 4 } held } ? Some(held) : None
           from parts in members.Traverse(static member =>
               from info in member.Info
               from written in member.Written
               from scalar in Scalar(member.Shape.Type)
               select (Read: StateShape.Held(info), Written: written, Scalar: scalar)).As()
           select new Numbers<T>(
               value => parts.Choose(part => Optional(part.Read(value)).Map(part.Scalar.Read)),
               (value, numbers) => parts.Zip(numbers).FoldM((object)value, static (owner, pair) =>
                       Optional(pair.First.Read(owner)).ToFin(Fault.Of(UIReason.Missing, owner))
                           .Bind(current => pair.First.Scalar.Written(current, pair.Second))
                           .Bind(made => pair.First.Written(owner, made))).As()
                   .Bind(Typed)) {
               Ordered = s_provider.GetTypeShape(typeof(T)) is IObjectTypeShape { IsTupleType: true },
           };

    private static Option<(Func<object, double> Read, Func<object, double, Fin<object>> Written)> Scalar(Type type)
        => (type, MetadataLookup.Find(type)) switch {
            ( { IsEnum: false } number, _) when number != typeof(char) && toSeq(number.GetInterfaces()).Exists(static held => held.IsGenericType && held.GetGenericTypeDefinition() == typeof(INumber<>))
                => s_numeric.MakeGenericMethod(number).Invoke(null, null) switch {
                    ValueTuple<Func<object, double>, Func<object, double, Fin<object>>> numeric => Some((Read: numeric.Item1, Written: numeric.Item2)),
                    _ => None,
                },
            (_, Metadata.Keyed.ValueObject { KeyType: var key, ConvertToKeyExpression: var keyed })
                => from inner in Scalar(key)
                   from made in Made(type, key)
                   let read = Keyed(type, keyed)
                   select (Read: (Func<object, double>)(held => inner.Read(read(held))), Written: (Func<object, double, Fin<object>>)((current, number) => inner.Written(read(current), number).Bind(made))),
            ( { } quantity, _) when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => Some((Read: (Func<object, double>)(static held => Based((UnitsNet.IQuantity)held)), Written: (Func<object, double, Fin<object>>)(static (current, number) => Unitized((UnitsNet.IQuantity)current, number)))),
            _ => None,
        };

    private static (Func<object, double> Read, Func<object, double, Fin<object>> Written) Numeric<TNumber>() where TNumber : INumber<TNumber>
        => (static held => double.CreateChecked((TNumber)held), static (_, number) => FinSucc<object>(TNumber.CreateSaturating(number)));

    private static Func<object, object> Keyed(Type type, LambdaExpression keyed)
        => Expression.Lambda<Func<object, object>>(Expression.Convert(Expression.Invoke(keyed, Expression.Convert(s_held, type)), typeof(object)), s_held).Compile();

    private static Option<Func<object, Fin<object>>> Made(Type type, Type key)
        => Optional(type.GetMethod(nameof(Fraction.Validated), BindingFlags.Public | BindingFlags.Static, [key]))
            .Filter(factory => factory.ReturnType == typeof(Fin<>).MakeGenericType(type))
            .Map(factory => Expression.Lambda<Func<object, Fin<object>>>(
                Expression.Call(typeof(Numbers<T>), nameof(Boxed), [type], Expression.Call(factory, Expression.Convert(s_held, key))), s_held).Compile());

    private static double Based(UnitsNet.IQuantity quantity)
        => UnitsNet.UnitConverter.Default.ConvertValue(quantity.Value, quantity.UnitKey, quantity.QuantityInfo.BaseUnitInfo.UnitKey).ToDouble();

    private static Fin<object> Unitized(UnitsNet.IQuantity current, double number)
        => Try.lift(() => (object)current.QuantityInfo.From(UnitsNet.UnitConverter.Default.ConvertValue(number, current.QuantityInfo.BaseUnitInfo.UnitKey, current.UnitKey), current.UnitKey))
            .Run()
            .MapFail(_ => Fault.Of(UIReason.Range, number));

    private static Fin<object> Boxed<TMade>(Fin<TMade> made) where TMade : notnull => made.Map(static object (held) => held);

    private static Fin<T> Typed(object made) => made is T typed ? FinSucc(typed) : Fault.Of(UIReason.Derived, made);
}
