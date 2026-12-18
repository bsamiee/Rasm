using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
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
    public Option<Factor> Fine { get; init; }
    public Option<int> Primary { get; init; }
    public Option<double> Neutral { get; init; }
    public BoxSizing Thumb { get; init; } = BoxSizing.Content;
    public AxisRange Band { get; init; } = AxisRange.Unit;
    public Option<Func<(View Track, View Entry), View>> Presentation { get; init; }
    public Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> Ladder { get; init; }

    private static readonly StyleSheet s_mark = Inked(StyleRole.Handle, new ColorValue.Hue(PaletteHue.Mark));
    private static readonly StyleSheet s_soft = Inked(StyleRole.Handle, new ColorValue.Ink(Ink.Soft));
    private static readonly StyleSheet s_span = Inked(StyleRole.Span, new ColorValue.Hue(PaletteHue.Mark));

    private static StyleSheet Inked(StyleRole role, ColorValue color) => new([(role, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]);

    // --- [DRAWING]

    public override View Drawn(Context context) => Numbers<T>.Derived.Match(Some: numbers => Shown(numbers, context), None: () => new Reading<T>(Value).Drawn(context));

    private View Shown(Numbers<T> numbers, Context context) {
        Option<Seq<double>> values = Value.Value.Map(value => numbers.Read(value).Strict());
        Scale domain = Numbers<T>.Scaled(Value.Domain);
        Scale scale = Neutral.Fold(domain.Over(values.IfNone([])), static (held, origin) => held with { Origin = origin });
        Notation notation = scale.Notation;
        QuantityFormat format = Value.Formatted(context.Format);
        Func<Seq<double>, string> listed = shown => format.Culture.TextInfo.Listed(shown.Map(held => format.Write(notation, held)));
        NodaTime.Duration repeat = context.Theme.Host.Repeat;
        View text = Value.Mixed
            ? Bound.Blank
            : values.Map(shown => (View)new Text(shown.Head.Filter(_ => shown.Count is 1).Bind(scale.LandmarkAt).Map(static mark => mark.Title).IfNone(() => listed(shown))) {
                Role = TypeRole.Value,
                MaxLines = 1,
            }).IfNone(Bound.Blank);
        View entry = new Opening(text, new Lazy<View>(() => Entry(numbers, domain, listed, format))) {
            Trigger = new Trigger.Typed(),
            Side = UnitPoint.Center,
        };
        View face = Presentation.Map(draw => draw((Barred(numbers, scale, values, None), entry))).IfNone(() => Form.SwitchPartially(
            (Bar: this, Numbers: numbers, Scale: scale, Values: values, Repeat: repeat, Entry: entry, Format: format),
            @default: static (held, _) => held.Bar.Arrowed(held.Numbers, held.Scale, held.Values, held.Repeat,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, Some(held.Entry))),
            scrub: static held => held.Bar.Scrubbed(held.Numbers, held.Scale, held.Entry, held.Format),
            stepper: static held => new Flex(PhysicalAxis.Horizontal,
                held.Bar.Arrow(held.Numbers, held.Values, held.Repeat, -1),
                held.Entry with { BoxSizing = held.Entry.BoxSizing with { Width = Sizing.Fill } },
                held.Bar.Arrow(held.Numbers, held.Values, held.Repeat, 1)),
            meter: static held => held.Bar.Arrowed(held.Numbers, held.Scale, held.Values, held.Repeat,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, None))));
        return (face with {
            Style = Presentation.IsSome ? face.Style with { States = face.Style.States.Union(Value.Marks) }
                : new(Filled ? StyleRole.Field : StyleRole.Track) { States = Value.Marks },
            Behavior = face.Behavior with { Help = Form == ControlForm.Meter ? Some(text) : face.Behavior.Help },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Orientation = Along,
                Value = values.Bind(shown => shown.Count switch {
                    1 => shown.Head.Map(held => (AccessValue)new AccessValue.Ranged(held, domain.Ends.Low, domain.Ends.High) {
                        Description = Some(format.Write(notation, held)),
                    }),
                    _ => Some<AccessValue>(new AccessValue.Text(listed(shown))),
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

    private View Track(Numbers<T> numbers, Scale scale, Seq<int> held, Option<Seq<double>> values) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        Scale motion = scale with { Landmarks = [] };
        Seq<float> marks = scale.Landmarks.Filter(mark => mark.At >= low && mark.At <= high).Map(mark => (float)scale.Share(mark.At)).Distinct().Strict();
        Seq<float> neutral = Neutral.Filter(at => at >= low && at <= high).Map(at => (float)scale.Share(at)).ToSeq();
        Seq<Vector2> stops = (marks + neutral + (scale.Endless ? [] : Seq(low, high).Filter(double.IsFinite).Map(at => (float)scale.Share(at))))
            .Map(share => Along.With(s_middle, share)).Distinct().Strict();
        return new Part.Drag<T>(Value, Grips.Fixed(held.Map(index => Lens<T, Vector2>.New(
            value => Along.With(s_middle, (float)scale.Share(numbers.Read(value).At(index).IfNone(scale.Origin))),
            at => value => Moved(numbers, motion, value, index, Along.Of(at)))))) {
            Fine = Fine,
            Detents = stops,
            Face = (key, _) => new Layers {
                BoxSizing = Thumb,
                Style = new(StyleRole.Handle) { Rules = Primary.Map(index => key == Grips.Keyed(index) ? s_mark : s_soft).IfNone(StyleSheet.Empty) },
            },
        }.Drawn(PlotPlane.Track.Unit(Along), Behind
            + (Filled ? [] : Seq(new Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + values.Filter(_ => !scale.Endless).Bind(shown => Spanned(scale, held.Choose(index => shown.At(index)))).ToSeq()
            + (marks.Map(static share => (Share: share, Role: StyleRole.Grid)) + neutral.Map(static share => (Share: share, Role: StyleRole.Needle)))
                .Map(mark => (View)new Mark(new Figure.Path([Along.With(new Vector2(Band.From), mark.Share), Along.With(new Vector2(Band.To), mark.Share)])) {
                    Style = new(mark.Role),
                }));
    }

    private Grid Scrubbed(Numbers<T> numbers, Scale scale, View entry, QuantityFormat format) {
        PlotPlane.Track plane = PlotPlane.Track.Unit(PhysicalAxis.Horizontal);
        Option<double> anchor = Value.Value.Bind(value => numbers.Read(value).Head);
        Option<Func<Vector2, Vector2>> travel =
            from scaleSteps in Ladder.Filter(static steps => !steps.Steps.IsEmpty)
            from start in anchor
            select new Func<Vector2, Vector2>(delta => scale.Scrubbed(start, delta.X, -delta.Y, scaleSteps.Pitch, scaleSteps.Spacing, scaleSteps.Steps)
                .Map(step => new Vector2((float)scale.Share(step.Value.At) - (float)scale.Share(start), 0f)).IfFail(Vector2.Zero));
        Scale motion = scale with { Landmarks = [] };
        Grips<T> grips = Grips.Along(plane, Lens<T, float>.New(
            value => (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)),
            share => value => Moved(numbers, motion, value, 0, share)));
        Option<View> ladder = Ladder.Filter(static steps => !steps.Steps.IsEmpty).Map(steps => (View)new Flex(PhysicalAxis.Vertical,
            steps.Steps.Rev().Map(step => (View)new Text(format.Write(scale.Notation, (float)step)) {
                Role = TypeRole.Value,
                BoxSizing = BoxSizing.Content with { Height = new Sizing.Fixed(new Metric.Points((float)steps.Spacing)) },
            })) { Style = new(StyleRole.Hud) });
        View scrub = new Part.Drag<T>(Value, grips with { Placed = (value, _, _) => Some((value, Grips.Keyed(0))) }) {
            Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
            Fine = Fine,
            Travel = travel,
            Detents = (scale.Landmarks.Map(mark => mark.At) + (scale.Endless ? [] : Seq(scale.Ends.Low, scale.Ends.High)))
                    .Filter(double.IsFinite).Map(at => new Vector2((float)scale.Share(at), s_middle.Y)).Distinct().Strict(),
        }.Drawn(plane, new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1 });
        return new Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(scrub with { Behavior = scrub.Behavior with { Help = ladder } }, entry));
    }

    private View Arrowed(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, NodaTime.Duration repeat, View bar)
        => scale.Step is > 0d and < double.PositiveInfinity || scale.Endless || numbers.Ordered
            ? new Flex(PhysicalAxis.Horizontal, Arrow(numbers, values, repeat, -1), bar, Arrow(numbers, values, repeat, 1)) { Gap = Gap.Row }
            : bar;

    private View Arrow(Numbers<T> numbers, Option<Seq<double>> values, NodaTime.Duration repeat, int sign)
        => Controls.Form.Arrow(sign, new Part.Press(_ => Shifted(numbers, values, sign)) { Repeats = repeat });

    // --- [EDITS]

    private T Moved(Numbers<T> numbers, Scale scale, T value, int index, float share) {
        Seq<double> now = numbers.Read(value);
        double target = scale.Moved(scale.Ends.Low, share, Gear.Normal);
        Option<double> before = now.Take(index).Last;
        Option<double> after = now.Skip(index + 1).Head;
        (Option<double> Floor, Option<double> Ceiling) bounds = now.Head.Exists(first => now.Last.Exists(last => first > last)) ? (after, before) : (before, after);
        double placed = now.At(index).Filter(_ => numbers.Ordered || Ends)
            .Map(_ => double.Max(double.Min(target, bounds.Ceiling.IfNone(double.PositiveInfinity)), bounds.Floor.IfNone(double.NegativeInfinity)))
            .IfNone(target);
        return numbers.Written(value, now.Map((held, at) => at == index ? placed : held)).IfFail(value);
    }

    private IO<Unit> Shifted(Numbers<T> numbers, Option<Seq<double>> values, int sign)
        => values.Filter(_ => numbers.Ordered)
            .Bind(static shown => from first in shown.Head from last in shown.Last select last - first)
            .Match(
                Some: span => Value.Edited(new Edit<T>(EditPhase.Commit, current => numbers.Written(current, numbers.Read(current).Map(held => held + sign * span)))),
                None: () => Value.Stepped(sign, Gear.Normal));

    private TextField Entry(Numbers<T> numbers, Scale scale, Func<Seq<double>, string> listed, QuantityFormat format) {
        Atom<(Option<Error> Refused, Option<string> Confirmed)> session = Atom((Option<Error>.None, Option<string>.None));
        Bound<string> entry = Value.Focused(value => Some(listed(numbers.Read(value))),
            (value, typed) => format.Read(scale, numbers.Read(value), typed).Bind(parsed => numbers.Written(value, parsed)));
        return new TextField(entry with { Edited = Edited }) { Refusal = Some(() => session.Value.Refused) };

        IO<Unit> Edited(Edit<string> edit)
            => edit.Phase == EditPhase.Cancel || edit.Phase == EditPhase.Begin
                ? session.SwapIO(static _ => (None, None)).Bind(_ => entry.Edited(edit))
                : (from value in Value.Value.ToFin(Fault.Of(UIReason.Missing, Value.Key))
                   from text in edit.From(entry.Value)
                   from parsed in format.Read(scale, numbers.Read(value), text)
                   select Entered(text, parsed, edit.Phase))
                    .IfFail(error => session.SwapIO(_ => (Some(error), None)).Bind(_ => Value.Edited(new Edit<T>(EditPhase.Preview, _ => error))));

        IO<Unit> Entered(string text, Seq<double> parsed, EditPhase phase) {
            Seq<(double Number, double At, Option<Error> Refusal)> stops = parsed.Map(number => {
                (double at, Option<Error> refusal) = scale.Nearest(number);
                return (number, at, refusal);
            }).Strict();
            Option<Error> error = stops.Choose(stop => stop.Refusal.Map(reason => Error.New(reason.Code,
                Messages.Of(typeof(View).Assembly).Write(format.Culture, stop.Number > stop.At ? "Limit.Above" : "Limit.Below",
                    ("limit", format.Write(scale.Notation, stop.At))), reason))).Head;
            Seq<double> target = stops.Map(static stop => stop.At).Strict();
            Edit<T> accepted = new(phase, current => numbers.Written(current, target).Map(next => Value.Domain.Nearest(next).At));
            Edit<T> direct = new(phase, current => numbers.Written(current, parsed));
            bool flagged = phase == EditPhase.Commit && error.IsSome;
            return session.SwapIO(held => (flagged, held.Confirmed == Some(text)) switch {
                (true, true) => (None, None),
                (true, false) => (error, Some(text)),
                (false, _) => (error, None),
            }).Bind(swapped => Value.Edited(flagged && swapped.Refused.IsNone
                ? accepted
                : swapped.Confirmed.Bind(_ => error).Map(reason => new Edit<T>(EditPhase.Preview, _ => reason)).IfNone(direct)));
        }
    }

    // --- [PLACES]

    private Option<View> Spanned(Scale scale, Seq<double> shown)
        => Reach.Of([.. (shown.Count is 1 ? shown.Add(scale.Origin) : shown).Map(held => (float)scale.Share(held))]).Range
            .Map(span => (View)new Mark(Along.Map(
                horizontal: new Figure.Region { First = span, Second = Band }, vertical: new Figure.Region { First = Band, Second = span })) {
                Style = new(StyleRole.Span) { Rules = Primary.IsSome ? s_span : StyleSheet.Empty },
            });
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
                    : new Part.Drag<T>(Value, Paired(numbers, Numbers<T>.Scaled(Value.Domain).Over(Value.Value.Map(numbers.Read).IfNone([]))))
                        .Drawn(PlotPlane.Cartesian.Unit, ground),
                None: () => new Reading<T>(Value).Drawn(context)),
        };
        return shown with {
            Style = shown.Style with { States = shown.Style.States.Union(Value.Marks) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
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
        Scale scale = Numbers<T>.Scaled(Value.Domain).Over(Value.Value.Map(numbers.Read).IfNone([]));
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        PlotPlane.Polar plane = whole ? PlotPlane.Polar.Unit : Reading.Turn;
        Option<double> held = Value.Value.Bind(value => numbers.Read(value).Head);
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - (float)sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => (float)sweep > 0f ? numbers.Written(value, [scale.Moved(scale.Ends.Low, (start - at.X) / (float)sweep, Gear.Normal)]).IfFail(value) : value)) with {
            Incremented = (value, _, sign) => numbers.Read(value).Head
                .Filter(_ => scale.Step is > 0d and < double.PositiveInfinity || scale.Endless)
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
            Style = drawn.Style with { States = drawn.Style.States.Union(Value.Marks) },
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

    internal bool Ordered { get; init; }

    internal static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(UIReason.Derived, numbers)) { Ordered = true })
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
            (value, numbers) => numbers.Head.ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(number => scalar.Written(Some(value), number))));

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(UIReason.Derived, numbers)) { Ordered = true })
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
                (owner, number) => member.Get(owner).ToFin(Fault.Of(UIReason.Missing, member.Key))
                    .Bind(current => scalar.Written(Some(current), number)).Bind(made => set(owner, made)))));
    }
}
