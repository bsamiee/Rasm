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
using SkiaSharp;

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
    internal Option<Key> SharedColumns { get; init; }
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
        Option<(double Low, double High)> mixedRange = Value.ValueState is FieldValue<T>.Mixed mixed ? mixed.Range : None;
        Option<Seq<double>> values = Value.Value.Map(value => numbers.Read(value).Strict());
        Scale domain = Numbers<T>.Scaled(Value.Domain);
        Scale scale = domain.Over(values.IfNone(() => mixedRange.Map(static range => Seq(range.Low, range.High)).IfNone([])));
        QuantityFormat format = Value.Formatted(context.Format);
        (View text, View entry) = numbers.Entry(Value, domain, format, values);
        NodaTime.Duration repeat = context.Theme.Host.Repeat;
        View face = Presentation.Map(draw => draw((Barred(numbers, scale, values, mixedRange, format, None), entry))).IfNone(() => Form.SwitchPartially(
            (Bar: this, Numbers: numbers, Scale: scale, Values: values, MixedRange: mixedRange, Repeat: repeat, Entry: entry, Format: format),
            @default: static (held, _) => held.Bar.Arrowed(held.Numbers, held.Scale, held.Repeat, held.Format,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, held.MixedRange, held.Format, Some(held.Entry))),
            scrub: static held => held.Bar.Scrubbed(held.Numbers, held.Scale, held.Entry, held.Format),
            stepper: static held => new Flex(PhysicalAxis.Horizontal,
                held.Bar.Arrow(held.Numbers, held.Scale, held.Repeat, held.Format, -1),
                held.Entry with { BoxSizing = held.Entry.BoxSizing with { Width = Sizing.Fill } },
                held.Bar.Arrow(held.Numbers, held.Scale, held.Repeat, held.Format, 1)),
            meter: static held => held.Bar.Arrowed(held.Numbers, held.Scale, held.Repeat, held.Format,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, held.MixedRange, held.Format, None))));
        return (face with {
            Key = Value.Key,
            Style = Presentation.IsSome ? face.Style with { States = face.Style.States.Union(Value.Marks) }
                : new(Filled ? StyleRole.Field : StyleRole.Track) { States = Value.Marks },
            Behavior = face.Behavior with {
                Help = Value.Refused.Map<View>(static error => new Text(error.Message)) || (Form == ControlForm.Meter ? Some(text) : face.Behavior.Help),
            },
            Spoken = Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Label = Value.Name,
                Help = Value.Refused.Map(static error => error.Message) || Value.Help,
                Orientation = Along,
                Value = values.Bind(shown => shown.Count switch {
                    1 => shown.Head.Map(held => (AccessValue)new AccessValue.Ranged(held, domain.Limits.Low, domain.Limits.High) {
                        Description = Some(format.Write(domain.Notation, held)),
                    }),
                    _ => Some<AccessValue>(new AccessValue.Text(format.Write(domain.Notation, shown))),
                }) || mixedRange.Map<AccessValue>(range => new AccessValue.Text($"{format.Write(domain.Notation, range.Low)}\u2013{format.Write(domain.Notation, range.High)}")),
                Validation = Value.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        }).Stretched(Along);
    }

    private Layers Barred(Numbers<T> numbers, Scale scale, Option<Seq<double>> values, Option<(double Low, double High)> mixedRange, QuantityFormat format, Option<View> label) {
        Seq<int> indices = toSeq(Range(0, values.Map(static shown => shown.Count).IfNone(1))).Strict();
        Seq<View> tracks = numbers.Ordered || Ends
            ? [Track(numbers, scale, indices, values, mixedRange, format)]
            : indices.Map(index => Track(numbers, scale, [index], values, mixedRange, format));
        return new Layers((tracks.Count is 1 ? tracks : Seq<View>(new Flex(Along, tracks) { Gap = Gap.Row })) + label.ToSeq()) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Track(Numbers<T> numbers, Scale scale, Seq<int> held, Option<Seq<double>> values, Option<(double Low, double High)> mixedRange, QuantityFormat format) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        Seq<float> marks = scale.Landmarks.Filter(mark => mark.At >= low && mark.At <= high).Map(mark => (float)scale.Share(mark.At)).Distinct().Strict();
        Seq<float> neutral = Neutral.Filter(at => at >= low && at <= high).Map(at => (float)scale.Share(at)).ToSeq();
        Seq<Vector2> stops = (marks + neutral + (scale.Endless ? [] : Seq(low, high).Filter(double.IsFinite).Map(at => (float)scale.Share(at))))
            .Map(share => Along.With(s_middle, share)).Distinct().Strict();
        Option<View> mixedSpan = values.IsNone && !scale.Endless
            ? mixedRange.Bind(range => Spanned(scale, [range.Low, range.High]).Map(static span => span.WithState(StyleState.Mixed)))
            : None;
        return new Part.Drag<T>(Value, Handles(numbers, scale, Along, held)) {
            Fine = Fine,
            Detents = stops,
            Face = (key, _) => new Layers {
                BoxSizing = Thumb,
                Style = new(StyleRole.Handle) { Rules = Primary.Map(index => key == Grips.Keyed(index) ? s_mark : s_soft).IfNone(StyleSheet.Empty) },
                Spoken = values.Map(shown => Handle(shown, key, numbers, scale, format)).IfNone(Accessible.Derived),
            },
        }.Drawn(PlotPlane.Track.Unit(Along), Behind
            + (Filled ? [] : Seq(new Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + values.Filter(_ => !scale.Endless).Bind(shown => Spanned(scale, held.Choose(index => shown.At(index)))).ToSeq()
            + mixedSpan.ToSeq()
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
        Grips<T> grips = Handles(numbers, scale, plane.Along, [0]);
        Option<View> ladder = Ladder.Filter(static steps => !steps.Steps.IsEmpty).Map(steps => (View)new Flex(PhysicalAxis.Vertical,
            steps.Steps.Rev().Map(step => (View)new Text(format.Write(scale.Notation, (float)step)) {
                Role = TypeRole.Value,
                BoxSizing = BoxSizing.Content with { Height = new Sizing.Fixed(new Metric.Points((float)steps.Spacing)) },
            })) { Style = new(StyleRole.Hud) });
        View scrub = new Part.Drag<T>(Value, grips with { Placed = (value, _, _) => Some((value, Grips.Keyed(0))) }) {
            Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
            Fine = Fine,
            Travel = travel,
            Face = (key, _) => new Layers { Spoken = Value.Value.Map(value => Handle(numbers.Read(value), key, numbers, scale, format)).IfNone(Accessible.Derived) },
            Detents = (scale.Landmarks.Map(mark => mark.At) + (scale.Endless ? [] : Seq(scale.Ends.Low, scale.Ends.High)))
                    .Filter(double.IsFinite).Map(at => new Vector2((float)scale.Share(at), s_middle.Y)).Distinct().Strict(),
        }.Drawn(plane, new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1 });
        return new Grid(new Tracks(Sizing.Content, Sizing.Fill) { Shared = SharedColumns },
            Seq(scrub with { Behavior = scrub.Behavior with { Help = ladder } }, entry));
    }

    private View Arrowed(Numbers<T> numbers, Scale scale, NodaTime.Duration repeat, QuantityFormat format, View bar)
        => Value.Settable && (scale.HasStep || numbers.Ordered)
            ? new Flex(Along, Arrow(numbers, scale, repeat, format, Along == PhysicalAxis.Horizontal ? -1 : 1), bar,
                Arrow(numbers, scale, repeat, format, Along == PhysicalAxis.Horizontal ? 1 : -1)) { Gap = Gap.Row }
            : bar;

    private View Arrow(Numbers<T> numbers, Scale scale, NodaTime.Duration repeat, QuantityFormat format, int sign) {
        View face = Controls.Form.Arrow(sign, new Part.Press(_ => Shifted(numbers, scale, EditPhase.Commit, sign)) {
            Repeats = repeat,
            RepeatAction = Some<Func<SKRect, IO<Unit>>>(_ => Shifted(numbers, scale, EditPhase.Step, sign)),
            Cancelled = Value.Edited(new Edit<T>(EditPhase.Cancel, static value => value)),
        });
        return face with {
            Key = new Key.Named(sign < 0 ? "Decrease" : "Increase").Under(Value.Key),
            Style = face.Style with {
                States = Value.Settable ? [] : [StyleState.Disabled],
                Transform = Along == PhysicalAxis.Vertical && Form != ControlForm.Stepper
                    ? Some(SKMatrix.CreateRotation(-sign * float.Pi / 2f))
                    : face.Style.Transform,
            },
            Behavior = Value.Settable ? face.Behavior : Behavior.None,
            Spoken = face.Spoken with {
                Label = Messages.Of(typeof(View).Assembly).Write(format.Culture, sign < 0 ? "Value.Decrease" : "Value.Increase", ("field", Value.Name)),
            },
        };
    }

    // --- [EDITS]

    private Grips<T> Handles(Numbers<T> numbers, Scale scale, PhysicalAxis along, Seq<int> channels) {
        Seq<double> stops = scale.Landmarks.Map(static mark => mark.At)
            + Neutral.ToSeq() + Seq(scale.Ends.Low, scale.Ends.High).Filter(_ => !scale.Endless);
        Seq<(float Share, double At)> detents = stops.Filter(double.IsFinite).Map(at => ((float)scale.Share(at), at)).Strict();
        Func<T, Seq<Grip>> read = value => {
            Seq<double> shown = numbers.Read(value).Strict();
            return channels.Choose(index => shown.At(index).Map(number =>
                new Grip(Grips.Keyed(index), along.With(s_middle, (float)scale.Share(number)))));
        };
        return new(read,
            (value, targets, modifiers) => (targets.Fold(value, (held, grip) => Place(held, grip.Key, along.Of(grip.At), modifiers).IfNone(held)), [])) {
            Placed = (value, at, nearest) => from key in nearest
                                             from moved in Place(value, key, along.Of(at), KeyModifiers.None)
                                             select (moved, key),
            Incremented = Some<Func<T, Key, int, Gear, Option<T>>>((value, key, steps, gear) =>
                Adjust(value, key, (current, _) => scale.HasStep
                    ? scale.Nudged(current, steps, gear)
                    : scale.AtShare((float)scale.Share(current) + gear.Factor * steps * Scale.Percent.Step))),
            Endpoint = Some<Func<T, Key, int, Option<T>>>((value, key, sign) => Adjust(value, key,
                (_, ends) => sign < 0 ? ends.Low : ends.High)),
            Assigned = Some<Func<T, Key, double, Option<T>>>((value, key, number) => Adjust(value, key,
                (_, ends) => number >= ends.Low && number <= ends.High ? number : double.NaN)),
        };

        Option<T> Place(T value, Key key, float share, KeyModifiers modifiers)
            => Adjust(value, key, (_, _) => detents.Find(stop => stop.Share == share && !modifiers.HasFlag(KeyModifiers.Option))
                .Map(static stop => stop.At)
                .IfNone(() => scale.Positioned(share, modifiers.HasFlag(KeyModifiers.Option) ? Gear.Fine : Gear.Normal)));

        Option<T> Adjust(T value, Key key, Func<double, (double Low, double High), double> change)
            => from index in key is Key.Ordinal ordinal ? Some(int.CreateSaturating(ordinal.Index)) : None
               let values = numbers.Read(value).Strict()
               from before in values.At(index)
               let ends = Limits(numbers, scale, values, index)
               let target = change(before, ends)
               where double.IsFinite(target) && ends.Low <= ends.High
               let placed = scale.Nearest(double.Clamp(target, ends.Low, ends.High)).At
               from written in numbers.Replaced(value, values, index, placed).ToOption()
               select written;
    }

    private (double Low, double High) Limits(Numbers<T> numbers, Scale scale, Seq<double> values, int index) {
        (double low, double high) = scale.Limits;
        if (!numbers.Ordered && !Ends) return (low, high);
        Option<double> before = index is 0 ? None : values.At(index - 1);
        Option<double> after = values.At(index + 1);
        (Option<double> floor, Option<double> ceiling) = values.Head.Exists(first => values.Last.Exists(last => first > last))
            ? (after, before) : (before, after);
        return (double.Max(low, floor.IfNone(low)), double.Min(high, ceiling.IfNone(high)));
    }

    private Accessible Handle(Seq<double> values, Key key, Numbers<T> numbers, Scale scale, QuantityFormat format)
        => (from index in key is Key.Ordinal ordinal ? Some(int.CreateSaturating(ordinal.Index)) : None
            from number in values.At(index)
            let range = Limits(numbers, scale, values, index)
            let labels = Messages.Of(typeof(View).Assembly)
            let spoken = values.Count is 1 ? Value.Name
                : labels.Write(format.Culture, "Value.Component", ("field", Value.Name), ("index", index + 1))
            select Accessible.Derived with {
                Role = AccessRole.Slider,
                Label = spoken,
                Help = Value.Help,
                Value = Some<AccessValue>(new AccessValue.Ranged(number, range.Low, range.High) {
                    Description = scale.LandmarkAt(number).Map(static mark => mark.Title) || Some(format.Write(scale.Notation, number)),
                }),
            }).IfNone(Accessible.Derived);

    private IO<Unit> Shifted(Numbers<T> numbers, Scale scale, EditPhase phase, int sign)
        => Value.Edited(new Edit<T>(phase, current => {
            Seq<double> shown = numbers.Read(current).Strict();
            (double low, double high) = scale.Limits;
            return (numbers.Ordered, shown) switch {
                (_, []) => current,
                (true, [var first, _, ..]) => PastRange(first, shown.Last.IfNone(first)),
                _ => numbers.Written(current, shown.Map((held, index) => Primary.ForAll(channel => channel == index)
                    ? scale.Nudged(held, sign, Gear.Normal)
                    : held)),
            };

            Fin<T> PastRange(double first, double last) {
                double from = double.Min(first, last);
                double to = double.Max(first, last);
                return low - from <= high - to
                    ? numbers.Written(current, shown.Map(held => held + double.Clamp(sign * (to - from), low - from, high - to)))
                    : Fault.Of(UIReason.Range, (from, to));
            }
        }));

    // --- [PLACES]

    private Option<View> Spanned(Scale scale, Seq<double> shown)
        => Reach.Of([.. (shown.Count is 1 ? shown.Add(Neutral.IfNone(scale.Origin)) : shown).Map(held => (float)scale.Share(held))]).Range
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

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(Some: numbers => Turned(numbers, Value.Formatted(context.Format)), None: () => new Reading<T>(Value).Drawn(context));

    private View Turned(Numbers<T> numbers, QuantityFormat format) {
        Option<Seq<double>> values = Value.Value.Map(value => numbers.Read(value).Strict());
        Scale domain = Numbers<T>.Scaled(Value.Domain);
        Scale scale = domain.Over(values.IfNone([]));
        bool whole = scale.Curve is ScaleCurve.Periodic;
        Fraction sweep = whole ? Fraction.MaxValue : Sweep;
        float start = Reading.Top + (float)sweep / 2f;
        PlotPlane.Polar plane = whole ? PlotPlane.Polar.Unit : Reading.Turn;
        Option<double> held = values.Bind(static shown => shown.Head);
        View drawn = new Part.Drag<T>(Value, Grips.Fixed(Lens<T, Vector2>.New(
            value => new Vector2(start - (float)sweep * (float)scale.Share(numbers.Read(value).Head.IfNone(scale.Origin)), 1f),
            at => value => (float)sweep > 0f
                ? Adjust(value, _ => scale.Positioned((start - at.X) / (float)sweep, Gear.Normal)).IfNone(value)
                : value)) with {
            Incremented = Some<Func<T, Key, int, Gear, Option<T>>>((value, _, steps, gear) => Adjust(value, number =>
                scale.HasStep ? scale.Nudged(number, steps, gear)
                    : scale.AtShare((float)scale.Share(number) + steps * gear.Factor * Scale.Percent.Step))),
            Endpoint = Some<Func<T, Key, int, Option<T>>>((value, _, sign) => whole ? None : Adjust(value, _ =>
                sign < 0 ? scale.Limits.Low : scale.Limits.High)),
            Assigned = Some<Func<T, Key, double, Option<T>>>((value, _, number) => scale.Nearest(number).Refusal.IsNone
                ? Adjust(value, _ => number) : None),
        }) {
            Face = (_, _) => new Layers {
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Slider,
                    Label = Value.Name,
                    Help = Value.Help,
                    Value = held.Map(number => (AccessValue)new AccessValue.Ranged(number, scale.Limits.Low, scale.Limits.High) {
                        Description = format.Write(scale.Notation, number),
                    }),
                },
            },
        }.Drawn(plane,
            Seq(Reading.Arc(start, sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []))
                .Add(held.Bind(number => Reading.Arc(start, sweep,
                    Fraction.Clamped(float.Min((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    Fraction.Clamped(float.Max((float)scale.Share(scale.Origin), (float)scale.Share(number))),
                    StyleRole.Span, None, [])))
                .Add(held.Map(number => start - (float)sweep * (float)scale.Share(number)).Map(at => (View)new Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) {
                    Style = new(StyleRole.Needle),
                }))
                .Somes().Add(numbers.Entry(Value, domain, format, values).Entry));
        return drawn with {
            Key = Value.Key,
            Style = drawn.Style with { States = drawn.Style.States.Union(Value.Marks) },
            BoxSizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Label = Value.Name,
                Help = Value.Help,
                Value = held.Map(number => (AccessValue)new AccessValue.Text(format.Write(scale.Notation, number))),
            },
        };

        Option<T> Adjust(T value, Func<double, double> change) {
            Seq<double> shown = numbers.Read(value).Strict();
            return from before in shown.Head
                   let candidate = change(before)
                   where double.IsFinite(candidate)
                   from after in numbers.Replaced(value, shown, 0, scale.Nearest(candidate).At).ToOption()
                   select after;
        }
    }
}

internal sealed record Numbers<T>(Func<T, Seq<double>> Read, Func<T, Seq<double>, Fin<T>> Written) where T : notnull {

    // --- [EXACT_ENTRY]

    internal (View Text, View Entry) Entry(Bound<T> bound, Scale scale, QuantityFormat format, Option<Seq<double>> values) {
        Option<string> mixedText = bound.ValueState is FieldValue<T>.Mixed mixed
            ? mixed.Range.Map(range => $"{format.Write(scale.Notation, range.Low)}\u2013{format.Write(scale.Notation, range.High)}")
            : None;
        View text = values.Filter(_ => !bound.Mixed).Map(shown => (View)new View.Text(
            shown.Head.Filter(_ => shown.Count is 1).Bind(scale.LandmarkAt).Map(static mark => mark.Title)
                .IfNone(() => format.Write(scale.Notation, shown))) { Role = TypeRole.Value, MaxLines = 1 })
            .IfNone(() => mixedText.Map(range => (View)new View.Text(range) {
                Role = TypeRole.Value,
                MaxLines = 1,
                Style = new(StyleRole.Readout) { States = [StyleState.Mixed] },
            }).IfNone(Bound.Blank));
        return (text, bound.Settable ? new View.Opening(text, new Lazy<View>(() => Editor(bound, scale, format))) {
            Key = new Key.Named("Edit").Under(bound.Key),
            Trigger = new Trigger.Typed { Scope = bound.Key },
            Side = UnitPoint.Center,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(format.Culture, "Value.Edit", ("field", bound.Name)),
                Help = bound.Refused.Map(static error => error.Message) || bound.Help,
                Value = values.Map(shown => (AccessValue)new AccessValue.Text(format.Write(scale.Notation, shown)))
                    || mixedText.Map<AccessValue>(static range => new AccessValue.Text(range)),
                Validation = bound.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        } : text);
    }

    private TextField Editor(Bound<T> bound, Scale scale, QuantityFormat format) {
        Bound<string> entry = bound.Focused(value => Some(format.Write(scale.Notation, Read(value))), Parsed);
        return new TextField(entry with { Edited = Edited }) {
            Confirm = Some<Func<string, Option<string>, Fin<string>>>(ValidateConfirm),
        };

        Fin<T> Parsed(T value, string text)
            => format.Read(scale, Read(value), text).Bind(parsed => Written(value, parsed));

        Option<Error> LimitError(Seq<double> parsed)
            => parsed.Choose(number => {
                Limit stop = scale.Nearest(number);
                return stop.Refusal.Map(reason => Error.New(reason.Code,
                    Messages.Of(typeof(View).Assembly).Write(format.Culture, number > stop.At ? "Limit.Above" : "Limit.Below",
                        ("limit", format.Write(scale.Notation, stop.At))), reason));
            }).Head;

        Fin<string> ValidateConfirm(string text, Option<string> pending)
            => from value in (bound.Value || bound.Reference).ToFin(Fault.Of(UIReason.Missing, bound.Key))
               from parsed in format.Read(scale, Read(value), text)
               from result in LimitError(parsed).Match<Fin<string>>(
                   Some: error => pending == Some(text)
                       ? FinSucc(format.Write(scale.Notation, parsed.Map(number => scale.Nearest(number).At)))
                       : error,
                   None: () => FinSucc(text))
               select result;

        IO<Unit> Edited(Edit<string> edit)
            => edit.Phase == EditPhase.Cancel || edit.Phase == EditPhase.Begin
                ? bound.Edited(new Edit<T>(edit.Phase, static current => current))
                : (from text in edit.From(entry.Value)
                   from value in (bound.Value || bound.Reference).ToFin(Fault.Of(UIReason.Missing, bound.Key))
                   from parsed in format.Read(scale, Read(value), text)
                   let limitError = LimitError(parsed)
                   select limitError.Match(
                       Some: error => bound.Edited(new Edit<T>(EditPhase.Preview, _ => error)),
                       None: () => bound.Edited(new Edit<T>(edit.Phase, current => Parsed(current, text)))))
                    .IfFail(error => bound.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
    }

    // --- [DERIVATION]

    internal bool Ordered { get; init; }

    internal Fin<T> Replaced(T value, Seq<double> shown, int channel, double number)
        => Written(value, shown.Map((held, index) => index == channel ? number : held));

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
