using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Bar<T>(Bound<T> Value) : View.Component where T : notnull {
    private static readonly StyleSheet s_span = Inked(StyleRole.Span, new ColorValue.Hue(PaletteHue.Mark));
    private static readonly StyleSheet s_soft = Inked(StyleRole.Handle, new ColorValue.Ink(Ink.Soft));
    private static readonly StyleSheet s_mark = Inked(StyleRole.Handle, new ColorValue.Hue(PaletteHue.Mark));

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    public bool Filled { get; init; } = true;
    public bool Ends { get; init; }
    public Seq<View> Behind { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public Option<int> Primary { get; init; }
    public Option<double> Neutral { get; init; }
    internal Option<Key> SharedColumns { get; init; }
    public BoxSizing Thumb { get; init; } = BoxSizing.Content;
    public AxisRange Band { get; init; } = AxisRange.Unit;
    public Option<Func<(View Track, View Entry), View>> Presentation { get; init; }
    public Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> Ladder { get; init; }

    private static StyleSheet Inked(StyleRole role, ColorValue color) => new([(role, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]);

    public override View Drawn(Context context)
        => Numbers<T>.Derived.Match(
            Some: numbers => Shown(new(numbers, Value, Value.Formatted(context.Format), Fine, Neutral, Ends), context),
            None: () => new Reading<T>(Value).Drawn(context));

    private View Shown(NumericField<T> field, Context context) {
        View entry = field.Entry;
        int rising = context.RightToLeft ? -1 : 1;
        View Standard(Option<View> label) {
            View bar = Barred(field, label);
            return Value.Settable && (field.Scale.HasStep || field.Numbers.Ordered)
                ? Between(Along, bar.Grown(), Along == PhysicalAxis.Horizontal ? rising : -1) with { Gap = Gap.Row }
                : bar;
        }

        Flex Between(PhysicalAxis along, View middle, int last)
            => new(along, Arrow(field, context.Theme.Host.Repeat, -last), middle, Arrow(field, context.Theme.Host.Repeat, last)) { Align = UnitPoint.Center };
        View Stepper() => Between(PhysicalAxis.Horizontal, entry.Stretched(PhysicalAxis.Horizontal), rising);

        View face = Presentation.Match(
            Some: draw => draw((Barred(field, None), entry)),
            None: () => Form.SwitchPartially(
                (Bar: this, Field: field, Entry: entry, Standard: (Func<Option<View>, View>)Standard, Stepper: (Func<View>)Stepper),
                @default: static (held, _) => held.Standard(held.Entry),
                scrub: static held => held.Bar.Scrubbed(held.Field, held.Entry),
                stepper: static held => held.Stepper(),
                meter: static held => held.Standard(None)));
        return Reading.Marked(face with {
            Key = Value.Key,
            Style = Presentation.IsSome ? face.Style : new(Filled ? StyleRole.Field : StyleRole.Track),
            Behavior = face.Behavior with { Help = Form == ControlForm.Meter ? Some(field.Text) : face.Behavior.Help },
            Spoken = face.Spoken.Combine(Accessible.Derived with {
                Role = Value.Settable ? AccessRole.Group : AccessRole.Status,
                Orientation = Along,
                Value = field.Spoken,
            }),
        }, Value).Stretched(Along);
    }

    private Layers Barred(NumericField<T> field, Option<View> label) {
        Seq<int> indices = toSeq(Range(0, field.Values.Map(static shown => shown.Count).IfNone(1))).Strict();
        Seq<View> tracks = field.Numbers.Ordered || Ends
            ? [Track(field, indices)]
            : indices.Map(index => Track(field, [index]));
        return new Layers((tracks.Count is 1 ? tracks : Seq<View>(new Flex(Along, tracks) { Gap = Gap.Row })) + label.ToSeq()) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Track(NumericField<T> field, Seq<int> held) {
        Option<View> span = Some(field.Scale).Filter(static scale => !scale.Endless).Bind(scale => field.Values.Match(
            Some: shown => Spanned(scale, held.Choose(index => shown.At(index))),
            None: () => field.Range.Bind(range => Spanned(scale, [range.Low, range.High])).Map(static mixed => mixed.WithState(StyleState.Mixed))));
        Part.Drag<T> drag = field.Drag(held, At, (at, gear) => field.Ticks.Quantized(Along.Of(at), gear), Snaps);
        return (drag with {
            Face = (key, at) => drag.Face(key, at) with {
                BoxSizing = Thumb,
                Style = new(StyleRole.Handle) { Rules = Primary.Map(index => key == Grips.Keyed(index) ? s_mark : s_soft).IfNone(StyleSheet.Empty) },
            },
        }).Drawn(PlotPlane.Track.Unit(Along), Behind
            + (Filled ? [] : Seq(new Layers { Style = new(StyleRole.Track) }.Stretched(Along)))
            + span.ToSeq()
            + field.Ticks.Marked.Map(mark => (View)new Mark(new Figure.Path([
                Along.With(new Vector2(Band.From), mark.Share), Along.With(new Vector2(Band.To), mark.Share)])) { Style = new(mark.Role) })).Grown();

        Vector2 At(double share) => FieldGrips.OnTrack(Along, share);
    }

    private Grid Scrubbed(NumericField<T> field, View entry) {
        Scale scale = field.Scale;
        int channel = Primary.Filter(static index => index >= 0).Filter(index => field.Values.ForAll(shown => index < shown.Count)).IfNone(0);
        Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> ladder = Ladder.Filter(static steps => !steps.Steps.IsEmpty);
        Option<Func<Vector2, Vector2>> travel =
            from steps in ladder
            from start in field.Values.Bind(shown => shown.At(channel))
            select new Func<Vector2, Vector2>(delta => scale.Scrubbed(start, delta.X, -delta.Y, steps.Pitch, steps.Spacing, steps.Steps)
                .Map(step => PhysicalAxis.Horizontal.With(Vector2.Zero, (float)scale.Share(step.Value.At) - (float)scale.Share(start))).IfFail(Vector2.Zero));
        Part.Drag<T> drag = field.Drag([channel], static share => FieldGrips.OnTrack(PhysicalAxis.Horizontal, share),
            (at, gear) => travel.IsSome && gear != Gear.Coarse ? scale.AtShare(at.X) : field.Ticks.Quantized(at.X, gear), Snaps);
        return FieldGrips.Scrubbed(
            drag with {
                Grips = drag.Grips with { Placed = Some<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>((value, _, _, _) => Some((value, Grips.Keyed(channel)))) },
                Travel = travel,
            },
            entry,
            ladder.Map(steps => (View)new Flex(PhysicalAxis.Vertical,
                steps.Steps.Rev().Map(step => (View)new Text(field.Format.Write(scale.Notation, (float)step)) {
                    Role = TypeRole.Value,
                    BoxSizing = BoxSizing.Content with { Height = new Sizing.Fixed(new Metric.Points((float)steps.Spacing)) },
                })) { Style = new(StyleRole.Hud) }),
            SharedColumns);
    }

    private Layers Arrow(NumericField<T> field, NodaTime.Duration repeat, int sign)
        => new() {
            Key = new Key.Named(sign < 0 ? "Decrease" : "Increase").Under(Value.Key),
            Style = new(StyleRole.Chevron) {
                States = Value.Settable ? [] : [StyleState.Disabled],
                Transform = Along == PhysicalAxis.Vertical && Form != ControlForm.Stepper ? Some(SKMatrix.CreateRotation(-sign * float.Pi / 2f))
                    : sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None,
            },
            Behavior = Behavior.None with {
                Part = Value.Settable ? Some<Part>(new Part.Press(_ => Shifted(field, EditPhase.Commit, sign)) {
                    Repeats = repeat,
                    RepeatAction = Some<Func<SKRect, IO<Unit>>>(_ => Shifted(field, EditPhase.Step, sign)),
                    Cancelled = Value.Edited(new Edit<T>(EditPhase.Cancel, static value => value)),
                }) : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Reading.Words.Write(field.Format.Culture, sign < 0 ? "Value.Decrease" : "Value.Increase", ("field", Value.Name)),
            },
        };

    private IO<Unit> Shifted(NumericField<T> field, EditPhase phase, int sign)
        => Value.Edited(new Edit<T>(phase, current => {
            Seq<double> shown = field.Numbers.Read(current).Strict();
            (double low, double high) = field.Scale.Limits;
            return (field.Numbers.Ordered, shown) switch {
                (_, []) => current,
                (true, [var first, _, ..]) => PastRange(first, shown.Last.IfNone(first)),
                _ => field.Numbers.Written(current, shown.Map((held, index) => Primary.ForAll(channel => channel == index)
                    ? field.Ticks.Stepped(held, sign, Gear.Normal)
                    : held)),
            };

            Fin<T> PastRange(double first, double last) {
                double from = double.Min(first, last);
                double to = double.Max(first, last);
                double delta = sign * Some(to - from).Filter(span => span > 0d && !field.Ticks.Discrete && (field.Scale.Endless || !field.Scale.HasStep))
                    .IfNone(() => field.Ticks.Reach(first, Gear.Normal).IfNone(0d));
                return low - from <= high - to
                    ? field.Numbers.Written(current, shown.Map(held => held + double.Clamp(delta, low - from, high - to)))
                    : Fault.Of(SkiaReason.Range, (from, to));
            }
        }));

    private Option<View> Spanned(Scale scale, Seq<double> shown)
        => Reach.Of([.. (shown.Count is 1 ? shown.Add(Neutral.IfNone(scale.Origin)) : shown).Map(held => (float)scale.Share(held))]).Range
            .Map(span => (View)new Mark(Reading.Band(Along, span, Band)) {
                Style = new(StyleRole.Span) { Rules = Primary.IsSome ? s_span : StyleSheet.Empty },
            });
}
