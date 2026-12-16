using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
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

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bar<T>(Bound<T> Value) : View.Component where T : notnull {
    private static readonly Vector2 s_middle = new((float)Fraction.Half);

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    public bool Filled { get; init; } = true;
    public bool Ends { get; init; }
    public Seq<View> Behind { get; init; }
    public Seq<(string Name, T Value)> Presets { get; init; }
    public Option<Factor> Fine { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) => Numbers<T>.Derived.Match(Some: numbers => Shown(numbers, context), None: () => new Reading<T>(Value).Drawn(context));

    private View Shown(Numbers<T> numbers, Context context) {
        Option<Seq<double>> values = Value.Value.Map(numbers.Read);
        Scale scale = Widened(Numbers<T>.Scaled(Value.Domain), values.IfNone([]));
        Func<Seq<double>, string> listed = shown => context.Format.Culture.TextInfo.Listed(shown.Map(held => context.Format.Write(scale.Dimension, held)));
        NodaTime.Duration repeat = context.Theme.Host.Repeat;
        View text = Value.Mixed
            ? Reading.Dash
            : values.Map(shown => (View)new Text(Presets.Find(preset => Value.Value.Exists(held => held.Equals(preset.Value))).Map(static preset => preset.Name).IfNone(() => listed(shown))) {
                Role = TypeRole.Value,
                Layout = new() { MaxLines = 1 },
            }).IfNone(Reading.Dash);
        View entry = new Opening(text, new Lazy<View>(() => new TextField(Controls.Form.Focused(Value, Value.Key, Value.Name,
            held => Some(listed(numbers.Read(held))),
            (held, typed) => Parsed(scale, numbers.Read(held), typed, context).Bind(parsed => numbers.Written(held, parsed)))))) {
            Trigger = new Trigger.Typed(),
            Side = UnitPoint.Center,
        };
        View face = Form.SwitchPartially(
            (Bar: this, Numbers: numbers, Scale: scale, Values: values, Repeat: repeat, Entry: entry),
            @default: static (held, _) => held.Bar.Arrowed(held.Numbers, held.Scale, held.Values, held.Repeat,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, Some(held.Entry))),
            scrub: static held => held.Bar.Scrubbed(held.Numbers, held.Scale, held.Entry),
            stepper: static held => new Flex(PhysicalAxis.Horizontal,
                held.Bar.Arrow(held.Numbers, held.Values, held.Repeat, -1),
                held.Entry with { BoxSizing = held.Entry.BoxSizing with { Width = Sizing.Fill } },
                held.Bar.Arrow(held.Numbers, held.Values, held.Repeat, 1)),
            meter: static held => held.Bar.Arrowed(held.Numbers, held.Scale, held.Values, held.Repeat,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, None)));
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
                    _ => Value.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
                }),
            },
        }).Stretched(Along);
    }

    private Layers Barred(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, Option<View> label) {
        Seq<int> indices = toSeq(Range(0, values.Map(static shown => shown.Count).IfNone(1))).Strict();
        Seq<View> tracks = numbers.Ordered || Ends ? [Track(numbers, scale, indices, values)] : indices.Map(index => Track(numbers, scale, [index], values));
        return new Layers((tracks.Count is 1 ? tracks : Seq<View>(new Flex(Along, tracks) { Gap = Gap.Row })) + label.ToSeq()) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Track(Numbers<T> numbers, Scale scale, Seq<int> held, Option<Seq<double>> values)
        => new Part.Drag<T>(Value, Grips.Fixed(held.Map(index => Lens<T, Vector2>.New(
            value => Along.With(s_middle, (float)scale.Share(numbers.Read(value).At(index).IfNone(scale.Origin))),
            at => value => Moved(numbers, scale, value, index, Along.Of(at)))))) {
            Fine = Fine,
        }.Drawn(PlotPlane.Track.Unit(Along), Behind
            + (Filled ? [] : Seq(new Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + values.Bind(shown => Spanned(scale, held.Choose(index => shown.At(index)))).ToSeq());

    private Grid Scrubbed(Numbers<T> numbers, Scale scale, View entry)
        => new(new Tracks(Sizing.Content, Sizing.Fill), Seq(
            new Part.Drag<T>(Value, Grips.Along(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Lens<T, float>.New(
                value => (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)),
                share => value => Moved(numbers, scale, value, 0, share)))) {
                Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
                Fine = Fine,
            }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new Text(Value.Name) { Role = TypeRole.Label, Layout = new() { MaxLines = 1 } }),
            entry));

    private View Arrowed(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, NodaTime.Duration repeat, View bar)
        => scale.Step > 0d || numbers.Ordered
            ? new Flex(PhysicalAxis.Horizontal, Arrow(numbers, values, repeat, -1), bar, Arrow(numbers, values, repeat, 1)) { Gap = Gap.Row }
            : bar;

    private View Arrow(Numbers<T> numbers, Option<Seq<double>> values, NodaTime.Duration repeat, int sign)
        => Controls.Form.Arrow(sign, new Part.Press(_ => Shifted(numbers, values, sign)) { Repeats = repeat });

    // --- [EDITS]

    private T Moved(Numbers<T> numbers, Scale scale, T value, int index, float share) {
        Seq<double> now = numbers.Read(value);
        double target = scale.Moved(scale.Ends.Low, share, Gear.Normal);
        Seq<double> neighbours = now.Take(index).Last.ToSeq() + now.Skip(index + 1).Head.ToSeq();
        double placed = now.At(index).Filter(_ => numbers.Ordered || Ends).Map(held => double.Clamp(target,
                Enumerable.Max(neighbours.Filter(neighbour => neighbour <= held).Add(double.NegativeInfinity)),
                Enumerable.Min(neighbours.Filter(neighbour => neighbour > held).Add(double.PositiveInfinity))))
            .IfNone(target);
        return numbers.Written(value, now.Map((held, at) => at == index ? placed : held)).IfFail(value);
    }

    private IO<Unit> Shifted(Numbers<T> numbers, Option<Seq<double>> values, int sign)
        => values.Filter(_ => numbers.Ordered)
            .Bind(static shown => from first in shown.Head from last in shown.Last select last - first)
            .Match(
                Some: span => Value.Edited(new Edit<T>(EditPhase.Commit, current => numbers.Written(current, numbers.Read(current).Map(held => held + sign * span)))),
                None: () => Value.Stepped(sign, Gear.Normal));

    private static Fin<Seq<double>> Parsed(Scale scale, Seq<double> now, string typed, Context context) {
        Seq<string> parts = toSeq(typed.Split(context.Format.Culture.TextInfo.ListSeparator, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
        return parts.Count == now.Count
            ? parts.Zip(now).Traverse(part => context.Format.Read(scale.Dimension, part.Second, part.First)).As()
            : Fault.Of(UIReason.Unreadable, typed);
    }

    // --- [PLACES]

    private Option<View> Spanned(Scale scale, Seq<double> shown)
        => Reach.Of([.. (shown.Count is 1 ? shown.Add(scale.Origin) : shown).Map(held => (float)scale.Share(held))]).Range
            .Map(span => (View)new Mark(Along.Map(horizontal: new Figure.Region { First = span }, vertical: new Figure.Region { Second = span })) {
                Style = new(StyleRole.Span),
            });

    private static Scale Widened(Scale scale, Seq<double> values)
        => (scale.Usual || (double.IsFinite(scale.Low) && double.IsFinite(scale.High) ? Some((scale.Low, scale.High)) : None))
            .Map(ends => scale with { Usual = Some((Low: Enumerable.Min(values.Add(ends.Low)), High: Enumerable.Max(values.Add(ends.High)))) })
            .IfNone(scale);
}

public sealed record Pad<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Pad;
    public Seq<View> Behind { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<View> ground = Behind.Add(new Mark(new Figure.Region()) { Style = new(StyleRole.Well) });
        View shown = Value switch {
            Bound<UnitPoint> point => new Part.Drag<UnitPoint>(point, Grips.Point).Drawn(PlotPlane.Cartesian.Unit, ground),
            Bound<UnitLine> line => new Part.Drag<UnitLine>(line, Grips.Line).Drawn(PlotPlane.Cartesian.Unit, ground),
            Bound<UnitRect> rect => new Part.Drag<UnitRect>(rect, Grips.Rect(None)).Drawn(PlotPlane.Cartesian.Unit, ground),
            _ => Numbers<T>.Derived.Match(
                Some: numbers => Form == ControlForm.Sphere
                    ? new Part.Drag<T>(Value, Directed(numbers)).Drawn(PlotPlane.Polar.Unit, ground)
                    : new Part.Drag<T>(Value, Paired(numbers, Numbers<T>.Scaled(Value.Domain))).Drawn(PlotPlane.Cartesian.Unit, ground),
                None: () => new Reading<T>(Value).Drawn(context)),
        };
        return shown with {
            Style = shown.Style with { States = shown.Style.States.Union(Reading.Marks(Value)) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Slider, Label = Value.Name, Help = Value.Help, Value = Value.Text.Map<AccessValue>(static text => new AccessValue.Text(text)) },
        };
    }

    // --- [GRIPS]

    private Grips<T> Paired(Numbers<T> numbers, Scale scale)
        => Grips.Fixed(toSeq(Range(0, Value.Value.Map(value => numbers.Read(value).Count / 2).IfNone(1))).Map(pair => Lens<T, Vector2>.New(
            value => numbers.Read(value).Skip(2 * pair).Map(number => (float)scale.Share(number)) switch {
                [var x, var y, ..] => new Vector2(x, y),
                _ => new Vector2((float)scale.Share(scale.Origin)),
            },
            at => value => numbers.Written(value, numbers.Read(value).Map((held, index) => (index - 2 * pair) switch {
                0 => scale.Moved(scale.Ends.Low, at.X, Gear.Normal),
                1 => scale.Moved(scale.Ends.Low, at.Y, Gear.Normal),
                _ => held,
            })).IfFail(value))));

    private static Grips<T> Directed(Numbers<T> numbers)
        => Grips.Fixed(Lens<T, Vector2>.New(
            value => numbers.Read(value) switch {
                [var x, var y, ..] => new Vector2((float)((double.Atan2(y, x) / double.Tau + 1d) % 1d), (float)double.Min(double.Hypot(x, y), 1d)),
                _ => Vector2.Zero,
            },
            at => value => numbers.Read(value) switch {
                [_, _, var z, ..] held => numbers.Written(value, [
                    at.Y * double.Cos(at.X * double.Tau),
                    at.Y * double.Sin(at.X * double.Tau),
                    double.CopySign(double.Sqrt(double.Max(1d - double.Pow(at.Y, 2d), 0d)), z),
                    .. held.Skip(3),
                ]).IfFail(value),
                _ => value,
            }));
}

public sealed record Dial<T>(Bound<T> Value) : View.Component where T : notnull {
    public Fraction Sweep { get; init; } = new(0.75f);

    // --- [DRAWING]

    public override View Drawn(Context context) => Numbers<T>.Derived.Match(Some: Turned, None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(Numbers<T> numbers) {
        Scale scale = Numbers<T>.Scaled(Value.Domain);
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        PlotPlane.Polar plane = whole ? PlotPlane.Polar.Unit : Reading.Turn;
        Option<double> held = Value.Value.Bind(value => numbers.Read(value).Head);
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - (float)sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => numbers.Written(value, [scale.Moved(scale.Ends.Low, (start - at.X) / (float)sweep, Gear.Normal)]).IfFail(value))) with {
            Incremented = (value, _, sign) => numbers.Read(value).Head
                .Filter(_ => scale.Step > 0d)
                .Bind(number => numbers.Written(value, [scale.Nudged(number, sign, Gear.Normal)]).ToOption()),
        }).Drawn(plane,
            Seq(Reading.Arc(start, sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []))
                .Add(held.Bind(number => Reading.Arc(start, sweep,
                    Fraction.Clamped(float.Min((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    Fraction.Clamped(float.Max((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    StyleRole.Span, None, [])))
                .Add(held.Map(number => start - (float)sweep * (float)scale.Share(number)).Map(at => (View)new Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) {
                    Style = new(StyleRole.Needle),
                }))
                .Somes());
        return drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(Reading.Marks(Value)) },
            BoxSizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Value = held.Map(number => (AccessValue)new AccessValue.Ranged(number, scale.Low, scale.High)),
            },
        };
    }
}

internal sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {

    // --- [DERIVATION]

    private static readonly ParameterExpression s_held = Expression.Parameter(typeof(object));
    private static readonly MethodInfo s_numeric = ((Func<(Func<object, double> Read, Func<object, double, Fin<object>> Written)>)Numeric<int>).Method.GetGenericMethodDefinition();

    internal bool Ordered { get; init; }

    internal static Option<Numbers<T>> Derived { get; } = Single() || Listed() || Composed();

    internal static Scale Scaled(Domain<T> domain)
        => domain switch {
            Domain<T>.Measured { Scale: var scale } => scale,
            Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File
                => (StateShape.Of<T>() is StateShape.Value { Dimension: var quantity } ? quantity : None).Map(static quantity => new Scale(quantity)).IfNone(Scale.Free),
        };

    internal Fin<T> Linked(T before, T after) {
        Seq<double> was = Read(before);
        return was.Zip(Read(after)).Map(static (pair, index) => (Pair: pair, Index: index))
            .Find(static row => row.Pair.First != row.Pair.Second)
            .Bind(static row => row.Pair.First is 0d ? None : Some(row.Pair.Second / row.Pair.First))
            .Match(Some: ratio => Written(after, was.Map(held => held * ratio)), None: () => after);
    }

    private static Option<Numbers<T>> Single()
        => Scalar(typeof(T)).Map(static scalar => new Numbers<T>(
            value => Seq(scalar.Read(value)),
            (value, numbers) => numbers.Head.ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(number => scalar.Written(value, number)).Bind(Typed)));

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [], static (_, numbers) => numbers is T made ? made : Fault.Of(UIReason.Derived, numbers)) { Ordered = true })
            : None;

    private static Option<Numbers<T>> Composed()
        => from members in StateShape.Of<T>() is StateShape.Record { Members: { Count: >= 2 and <= 4 } held } ? Some(held) : None
           from parts in members.Traverse(static member =>
               from written in member.Written
               from scalar in Scalar(member.Shape.Type)
               select (member.Read, Written: written, Scalar: scalar)).As()
           select new Numbers<T>(
               value => parts.Choose(part => part.Read(value).Map(part.Scalar.Read)),
               (value, numbers) => parts.Zip(numbers).FoldM((object)value, static (owner, pair) =>
                       pair.First.Read(owner).ToFin(Fault.Of(UIReason.Missing, owner))
                           .Bind(current => pair.First.Scalar.Written(current, pair.Second))
                           .Bind(made => pair.First.Written(owner, made))).As()
                   .Bind(Typed)) {
               Ordered = typeof(T).IsAssignableTo(typeof(ITuple)),
           };

    private static Option<(Func<object, double> Read, Func<object, double, Fin<object>> Written)> Scalar(Type type)
        => type switch {
            { IsEnum: false } number when number != typeof(char) && toSeq(number.GetInterfaces()).Exists(static held => held.IsGenericType && held.GetGenericTypeDefinition() == typeof(INumber<>))
                => s_numeric.MakeGenericMethod(number).Invoke(null, parameters: null) switch {
                    ValueTuple<Func<object, double>, Func<object, double, Fin<object>>> numeric => Some((Read: numeric.Item1, Written: numeric.Item2)),
                    _ => None,
                },
            { } quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity)) => StateShape.Of(quantity).Read(new Crossing()),
            { } wrapped
                => from keyed in StateShape.Keyed(wrapped)
                   from inner in Scalar(keyed.Key)
                   from made in Made(wrapped, keyed.Key)
                   let read = Expression.Lambda<Func<object, object>>(
                       Expression.Convert(Expression.Call(Expression.Convert(s_held, wrapped), keyed.Read), typeof(object)), s_held).Compile()
                   select (
                       Read: (Func<object, double>)(held => inner.Read(read(held))),
                       Written: (Func<object, double, Fin<object>>)((current, number) => inner.Written(read(current), number).Bind(made))),
        };

    private static (Func<object, double> Read, Func<object, double, Fin<object>> Written) Numeric<TNumber>() where TNumber : INumber<TNumber>
        => (static held => double.CreateChecked((TNumber)held), static (_, number) => TNumber.CreateSaturating(number));

    private static Option<Func<object, Fin<object>>> Made(Type type, Type key)
        => Optional(type.GetMethod(nameof(Fraction.Validated), BindingFlags.Public | BindingFlags.Static, [key]))
                .Filter(factory => factory.ReturnType == typeof(Fin<>).MakeGenericType(type))
                .Map(factory => Expression.Lambda<Func<object, Fin<object>>>(
                    Expression.Call(
                        ((Func<Fin<object>, Fin<object>>)Boxed).Method.GetGenericMethodDefinition().MakeGenericMethod(type),
                        Expression.Call(factory, Expression.Convert(s_held, key))),
                    s_held).Compile())
            || StateShape.Factored(type, key).Map<Func<object, Fin<object>>>(static validate => held => validate(held).ToFin(Fault.Of(UIReason.Range, held)));

    private static Fin<object> Boxed<TMade>(Fin<TMade> made) where TMade : notnull => made.Map(static object (held) => held);

    private static Fin<T> Typed(object made) => made is T typed ? typed : Fault.Of(UIReason.Derived, made);

    private sealed record Crossing : IShapeReader<Option<(Func<object, double> Read, Func<object, double, Fin<object>> Written)>> {
        public Option<(Func<object, double> Read, Func<object, double, Fin<object>> Written)> Read<TScalar>() where TScalar : notnull
            => Domain<TScalar>.Crossed.Map(static number => (
                Read: (Func<object, double>)(held => number.Read((TScalar)held)),
                Written: (Func<object, double, Fin<object>>)((current, given) => number.Written(Some((TScalar)current), given).Map(static object (made) => made))));
    }
}
