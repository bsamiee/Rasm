using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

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
        View face = Forms.Form.Arrow(sign, new Part.Press(_ => Shifted(numbers, scale, EditPhase.Commit, sign)) {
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
                    : Fault.Of(SkiaReason.Range, (from, to));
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
