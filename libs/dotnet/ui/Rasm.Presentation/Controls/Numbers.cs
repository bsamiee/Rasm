using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Controls;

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
        (Scale scale, Option<Seq<double>> values, Option<(double Low, double High)> mixedRange) = numbers.Values(Value);
        QuantityFormat format = Value.Formatted(context.Format);
        (View text, View entry, Option<AccessValue> spoken) = numbers.Entry(Value, scale, format, values, mixedRange);
        NodaTime.Duration repeat = context.Theme.Host.Repeat;
        View face = Presentation.Map(draw => draw((Barred(numbers, scale, values, mixedRange, format, None), entry))).IfNone(() => Form.SwitchPartially(
            (Bar: this, Numbers: numbers, Scale: scale, Values: values, MixedRange: mixedRange, Repeat: repeat, Entry: entry, Format: format),
            @default: static (held, _) => held.Bar.Arrowed(held.Numbers, held.Scale, held.Repeat, held.Format,
                held.Bar.Barred(held.Numbers, held.Scale, held.Values, held.MixedRange, held.Format, Some(held.Entry))),
            scrub: static held => held.Bar.Scrubbed(held.Numbers, held.Scale, held.Entry, held.Format, held.Values),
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
                Value = spoken,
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
        Seq<(double At, float Share, Option<StyleRole> Role)> stops = Stops(scale);
        Option<View> mixedSpan = values.IsNone && !scale.Endless
            ? mixedRange.Bind(range => Spanned(scale, [range.Low, range.High]).Map(static span => span.WithState(StyleState.Mixed)))
            : None;
        return new Part.Drag<T>(Value, Handles(numbers, scale, Along, held, stops)) {
            Fine = Fine,
            Detents = stops.Map(stop => Along.With(s_middle, stop.Share)).Distinct().Strict(),
            Face = (key, _) => new Layers {
                BoxSizing = Thumb,
                Style = new(StyleRole.Handle) { Rules = Primary.Map(index => key == Grips.Keyed(index) ? s_mark : s_soft).IfNone(StyleSheet.Empty) },
                Spoken = values.Map(shown => Handle(shown, key, numbers, scale, format)).IfNone(Accessible.Derived),
            },
        }.Drawn(PlotPlane.Track.Unit(Along), Behind
            + (Filled ? [] : Seq(new Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + values.Filter(_ => !scale.Endless).Bind(shown => Spanned(scale, held.Choose(index => shown.At(index)))).ToSeq()
            + mixedSpan.ToSeq()
            + stops.Choose(static stop => stop.Role.Map(role => (stop.Share, Role: role))).Distinct()
                .Map(mark => (View)new Mark(new Figure.Path([Along.With(new Vector2(Band.From), mark.Share), Along.With(new Vector2(Band.To), mark.Share)])) {
                    Style = new(mark.Role),
                }));
    }

    private Grid Scrubbed(Numbers<T> numbers, Scale scale, View entry, QuantityFormat format, Option<Seq<double>> values) {
        PlotPlane.Track plane = PlotPlane.Track.Unit(PhysicalAxis.Horizontal);
        Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> ladder = Ladder.Filter(static steps => !steps.Steps.IsEmpty);
        Option<Func<Vector2, Vector2>> travel =
            from scaleSteps in ladder
            from start in values.Bind(static shown => shown.Head)
            select new Func<Vector2, Vector2>(delta => scale.Scrubbed(start, delta.X, -delta.Y, scaleSteps.Pitch, scaleSteps.Spacing, scaleSteps.Steps)
                .Map(step => new Vector2((float)scale.Share(step.Value.At) - (float)scale.Share(start), 0f)).IfFail(Vector2.Zero));
        Seq<(double At, float Share, Option<StyleRole> Role)> stops = Stops(scale);
        Grips<T> grips = Handles(numbers, scale, plane.Along, [0], stops);
        Option<View> help = ladder.Map(steps => (View)new Flex(PhysicalAxis.Vertical,
            steps.Steps.Rev().Map(step => (View)new Text(format.Write(scale.Notation, (float)step)) {
                Role = TypeRole.Value,
                BoxSizing = BoxSizing.Content with { Height = new Sizing.Fixed(new Metric.Points((float)steps.Spacing)) },
            })) { Style = new(StyleRole.Hud) });
        View scrub = new Part.Drag<T>(Value, grips with { Placed = (value, _, _) => Some((value, Grips.Keyed(0))) }) {
            Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
            Fine = Fine,
            Travel = travel,
            Face = (key, _) => new Layers { Spoken = values.Map(shown => Handle(shown, key, numbers, scale, format)).IfNone(Accessible.Derived) },
            Detents = stops.Map(static stop => new Vector2(stop.Share, s_middle.Y)).Distinct().Strict(),
        }.Drawn(plane, new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1 });
        return new Grid(new Tracks(Sizing.Content, Sizing.Fill) { Shared = SharedColumns },
            Seq(scrub with { Behavior = scrub.Behavior with { Help = help } }, entry));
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

    private Seq<(double At, float Share, Option<StyleRole> Role)> Stops(Scale scale) {
        (double low, double high) = scale.Ends;
        Seq<(double At, Option<StyleRole> Role)> stops = [
            .. scale.Landmarks.Map(static mark => (mark.At, Some(StyleRole.Grid))),
            .. Neutral.Map(static at => (at, Some(StyleRole.Needle))).ToSeq(),
            .. scale.Endless ? [] : Seq((low, Option<StyleRole>.None), (high, Option<StyleRole>.None)),
        ];
        return stops.Filter(stop => double.IsFinite(stop.At) && stop.At >= low && stop.At <= high)
            .Map(stop => (stop.At, (float)scale.Share(stop.At), stop.Role)).Strict();
    }

    private Grips<T> Handles(Numbers<T> numbers, Scale scale, PhysicalAxis along, Seq<int> channels, Seq<(double At, float Share, Option<StyleRole> Role)> detents) {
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
                Adjust(value, key, (current, _) => scale.Nudged(current, steps, gear))),
            Endpoint = Some<Func<T, Key, int, Option<T>>>((value, key, sign) => Adjust(value, key,
                (_, ends) => sign < 0 ? ends.Low : ends.High)),
            Assigned = Some<Func<T, Key, double, Option<T>>>((value, key, number) => Adjust(value, key,
                (_, ends) => number >= ends.Low && number <= ends.High ? number : double.NaN)),
        };

        Option<T> Place(T value, Key key, float share, KeyModifiers modifiers)
            => Adjust(value, key, (_, _) => modifiers.HasFlag(KeyModifiers.Option)
                ? scale.Positioned(share, Gear.Fine)
                : detents.Find(stop => stop.Share == share).Map(static stop => stop.At).IfNone(() => scale.Positioned(share, Gear.Normal)));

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
        return numbers.Ordered || Ends ? Ordered() : (low, high);

        (double Low, double High) Ordered() {
            Option<double> before = index is 0 ? None : values.At(index - 1);
            Option<double> after = values.At(index + 1);
            return values[0] > values[^1]
                ? (after.Fold(low, double.Max), before.Fold(high, double.Min))
                : (before.Fold(low, double.Max), after.Fold(high, double.Min));
        }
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
                    : Fault.Of(PresentationReason.Range, (from, to));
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
        (Scale scale, Option<Seq<double>> values, Option<(double Low, double High)> mixedRange) = numbers.Values(Value);
        (_, View entry, Option<AccessValue> spoken) = numbers.Entry(Value, scale, format, values, mixedRange);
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
            Incremented = Some<Func<T, Key, int, Gear, Option<T>>>((value, _, steps, gear) =>
                Adjust(value, number => scale.Nudged(number, steps, gear))),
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
                .Somes().Add(entry));
        return drawn with {
            Key = Value.Key,
            Style = drawn.Style with { States = drawn.Style.States.Union(Value.Marks) },
            BoxSizing = BoxSizing.Content with { Aspect = plane.Aspect },
            Spoken = Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Label = Value.Name,
                Help = Value.Refused.Map(static error => error.Message) || Value.Help,
                Value = spoken,
                Validation = Value.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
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
        Bound<string> entry = bound.Focused(value => Some(format.Write(scale.Notation, Read(value))), Parsed);
        return new TextField(entry with { Edited = Edited }) {
            Confirm = Some(Confirm),
        };

        Fin<T> Parsed(T value, string text)
            => format.Read(scale, Read(value), text).Bind(parsed => Written(value, parsed));

        Fin<string> Confirm(string text, Option<string> pending)
            => (bound.Value || bound.Reference).ToFin(Fault.Of(PresentationReason.Missing, bound.Key))
                .Bind(value => format.Read(scale, Read(value), text))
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
                    Succ: text => bound.Edited(new Edit<T>(edit.Phase, current => Parsed(current, text))),
                    Fail: error => bound.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
    }

    // --- [DERIVATION]

    internal bool Ordered { get; init; }

    internal Fin<T> Replaced(T value, Seq<double> shown, int channel, double number)
        => Written(value, shown.Map((held, index) => index == channel ? number : held));

    internal static Option<Numbers<T>> Derived { get; } = typeof(T) == typeof((double, double))
        ? Some(new Numbers<T>(static value => value is ValueTuple<double, double>(var low, var high) ? [low, high] : [],
            static (_, numbers) => numbers is [var low, var high] && (low, high) is T pair ? pair : Fault.Of(PresentationReason.Derived, numbers)) { Ordered = true })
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
            (value, numbers) => numbers.Head.ToFin(Fault.Of(PresentationReason.Missing, typeof(T))).Bind(number => scalar.Written(Some(value), number))));

    private static Option<Numbers<T>> Listed()
        => typeof(T) == typeof(Seq<double>)
            ? Some(new Numbers<T>(static value => value is Seq<double> held ? held : [],
                static (_, numbers) => numbers is T made ? made : Fault.Of(PresentationReason.Derived, numbers)) { Ordered = true })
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
                (owner, number) => member.Get(owner).ToFin(Fault.Of(PresentationReason.Missing, member.Key))
                    .Bind(current => scalar.Written(Some(current), number)).Bind(made => set(owner, made)))));
    }
}
