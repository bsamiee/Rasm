using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CaptionPlace {
    public static readonly CaptionPlace Within = new(None, leads: false);
    public static readonly CaptionPlace Hidden = new(None, leads: false);
    public static readonly CaptionPlace Above = new(PhysicalAxis.Vertical, leads: true);
    public static readonly CaptionPlace Below = new(PhysicalAxis.Vertical, leads: false);
    public static readonly CaptionPlace Leading = new(PhysicalAxis.Horizontal, leads: true);
    public static readonly CaptionPlace Trailing = new(PhysicalAxis.Horizontal, leads: false);

    internal Option<PhysicalAxis> Beside { get; }
    internal bool Leads { get; }

    public bool ShowsName => Beside == Some(PhysicalAxis.Vertical);
}

public sealed record SliderStyle : Monoid<SliderStyle> {
    public static SliderStyle Empty { get; } = new();

    public Option<CaptionPlace> Caption { get; init; }
    public Option<bool> MarksDefault { get; init; }
    public Option<bool> ShowsArrows { get; init; }
    public Option<AxisRange> Band { get; init; }
    public Option<BoxSizing> Thumb { get; init; }
    [Description("How the track, the span, the handles and the marks of a slider look, by their roles. Other controls that draw with these roles keep their look")]
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;
    [Description("What changes for a slider with pictures behind its track, such as a taller one that shows them")]
    public Option<SliderStyle> OverPictures { get; init; }

    public SliderStyle Combine(SliderStyle rhs)
        => new() {
            Caption = rhs.Caption | Caption,
            MarksDefault = rhs.MarksDefault | MarksDefault,
            ShowsArrows = rhs.ShowsArrows | ShowsArrows,
            Band = rhs.Band | Band,
            Thumb = rhs.Thumb | Thumb,
            Rules = Rules.Combine(rhs.Rules),
            OverPictures = OverPictures.Fold(rhs.OverPictures, static (over, under) => Some(under.Combine(over.IfNone(Empty)))),
        };
}

internal interface ISlider {
    bool ShowsName(BuildContext context);

    View Placed(Option<View> label = default, Seq<View> behind = default, Option<Key> columns = default);
}

public sealed record Slider<T>(Bound<T> Value) : View.Component, ISlider where T : notnull {
    private static readonly StyleSheet s_span = Inked(StyleRole.Span, new ColorValue.Hue(HueRole.Mark));
    private static readonly StyleSheet s_soft = Inked(StyleRole.Handle, new ColorValue.Ink(Ink.Soft));
    private static readonly StyleSheet s_mark = Inked(StyleRole.Handle, new ColorValue.Hue(HueRole.Mark));

    public ControlKind Kind { get; init; } = ControlKind.Bar;
    public Option<ValueTrack> Track { get; init; }
    public Option<View> Label { get; init; }
    public Seq<View> Behind { get; init; }
    public bool Ends { get; init; }
    public bool Snaps { get; init; }
    public Option<int> Primary { get; init; }
    public Option<double> Neutral { get; init; }
    public Option<Factor> Fine { get; init; }
    public Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> Ladder { get; init; }
    private Option<Key> SharedColumns { get; init; }

    public bool ShowsName(BuildContext context)
        => Kind == ControlKind.Scrub || ((Kind == ControlKind.Bar || Kind == ControlKind.Dial)
            && Resolved(context).Caption.Exists(static place => place.ShowsName));

    [Description("What the sheet around it says of a slider, then of one over pictures, then what this one says itself")]
    private SliderStyle Resolved(BuildContext context) {
        SliderStyle sheet = context.Style<SliderStyle>();
        SliderStyle stated = sheet.OverPictures.Filter(_ => !Behind.IsEmpty).Fold(sheet, static (held, over) => held.Combine(over)).Combine(Style.Rules.Of<SliderStyle>());
        return stated with { Rules = stated.Rules.Combine(Style.Rules) };
    }

    View ISlider.Placed(Option<View> label, Seq<View> behind, Option<Key> columns)
        => this with { Label = Label || label, Behind = Behind + behind, SharedColumns = columns || SharedColumns };

    private static StyleSheet Inked(StyleRole role, ColorValue color) => new([(role, new ViewStyle { Fills = Seq<Paint>(new Paint.Solid(color)) })]);

    public override View Build(BuildContext context)
        => Value.Measured(context.Format).Match(
            Some: measured => Shown(measured, Resolved(context), context),
            None: () => new Readout<T>(Value).Build(context));

    private View Shown(Measurement<T> value, SliderStyle style, BuildContext context) {
        Measurement<T> measured = value with {
            Fine = Fine,
            Ordered = Ends,
            Neutral = Neutral || style.MarksDefault.Filter(identity).Bind(_ => Value.Default).Bind(rest => value.Numbers.Read(rest) is [var only] ? Some(only) : None),
        };
        ValueTrack track = Track.IfNone(Kind == ControlKind.Dial ? ValueTrack.Dial : ValueTrack.Bar) switch {
            ValueTrack.Arc when measured.Scale.Curve is ScaleCurve.Periodic => ValueTrack.Ring,
            var chosen => chosen,
        };
        View face = Kind.SwitchPartially(
            (Slider: this, Measured: measured, Style: style, Track: track, Context: context),
            @default: static (held, _) => held.Slider.Captioned(held.Measured, held.Style, held.Track, held.Context),
            meter: static held => held.Slider.Captioned(held.Measured, held.Style with { Caption = CaptionPlace.Hidden }, held.Track, held.Context),
            stepper: static held => held.Slider.Between(held.Measured, ValueTrack.Bar, held.Measured.Entry.Stretched(PhysicalAxis.Horizontal), held.Context) with { Style = StyleRole.Field },
            scrub: static held => held.Slider.Scrubbed(held.Measured) with { Style = StyleRole.Field },
            text: static held => new Layers(held.Measured.Entry));
        return (face with {
            Behavior = face.Behavior with { Help = Kind == ControlKind.Meter ? Some(measured.Reading) : face.Behavior.Help },
            Accessibility = face.Accessibility.Combine(new() {
                Role = Value.Settable ? AccessibilityRole.Group : AccessibilityRole.Status,
                Orientation = track is ValueTrack.Line ? Some(track.Along) : None,
                Value = measured.Text,
            }),
        }).Showing(Value).Stretched(track.Along);
    }

    // --- [CAPTIONS]

    private View Captioned(Measurement<T> measured, SliderStyle style, ValueTrack track, BuildContext context) {
        CaptionPlace place = style.Caption.IfNone(CaptionPlace.Within);
        bool within = place == CaptionPlace.Within;
        bool boxed = track is ValueTrack.Line && style.Band.IsNone;
        View drawn = Tracks(measured, style, track, within && track is ValueTrack.Arc ? Some(measured.Entry) : None);
        View box = track is ValueTrack.Arc ? drawn
            : Arrowed(new Layers(within ? [drawn, measured.Entry] : [drawn]) { Width = Sizing.Fill }) with {
                Style = boxed ? new(StyleRole.Field) { States = Value.States } : ElementStyle.None,
            };
        return place.Beside.Match(
            Some: beside => {
                Option<View> refusal = Value.Refused.Map<View>(error => Form.Refusal(Value.Key, error));
                View name = (refusal || Label).IfNone(() => new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1 });
                Key caption = name.Key.IfNone(Value.Key.Caption());
                View text = place.ShowsName
                    ? new Flex(PhysicalAxis.Horizontal, name.Stretched(PhysicalAxis.Horizontal) with { Key = caption }, measured.Entry) {
                        Align = UnitPoint.Leading,
                        Gap = Gap.Inner,
                    }.Stretched(PhysicalAxis.Horizontal)
                    : measured.Entry;
                View sized = boxed || track is ValueTrack.Arc ? box : box.Resized(track.Along.Cross, Thickness());
                return new Flex(beside, place.Leads ? Seq(text, sized.Stretched(track.Along)) : Seq(sized.Stretched(track.Along), text)) {
                    Align = UnitPoint.Leading,
                    Gap = Gap.Inner,
                    Width = Sizing.Fill,
                    Accessibility = !place.ShowsName ? AccessibilityProperties.Empty
                        : refusal.IsSome ? new AccessibilityProperties { ErrorMessage = caption }
                        : new AccessibilityProperties { LabelledBy = caption },
                };
            },
            None: () => within || boxed || track is ValueTrack.Arc ? box : box.Resized(track.Along.Cross, Thickness()));

        Sizing Thickness()
            => style.Thumb.Map(thumb => track.Along.Cross.Map(horizontal: thumb.Width, vertical: thumb.Height)).Filter(static size => size is Sizing.Fixed)
                .IfNone(() => new Sizing.Fixed(style.Rules.Resolve(StyleRole.Handle).Lengths.Find(LengthProperty.Extent)
                    .IfNone(() => new StyleLength(context.Length(StyleRole.Handle, LengthProperty.Extent)))));

        View Arrowed(View middle)
            => Value.Settable && style.ShowsArrows.IfNone(true) && (measured.Scale.HasStep || measured.Numbers.Ordered) ? Between(measured, track, middle.Grown(), context) : middle;
    }

    // --- [TRACKS]

    private View Tracks(Measurement<T> measured, SliderStyle style, ValueTrack track, Option<View> center) {
        Seq<int> indices = toSeq(Range(0, measured.Values.Map(static numbers => numbers.Count).IfNone(1))).Strict();
        return measured.Ordered || indices.Count is 1 ? Tracked(indices)
            : new Flex(track.Along, indices.Map(index => Tracked([index]))) { Gap = Gap.Row, Width = Sizing.Fill };

        View Tracked(Seq<int> held) {
            Scale scale = measured.Scale;
            AxisRange band = style.Band.IfNone(track.Band);
            Seq<double> shares = measured.Values.Map(numbers => held.Choose(index => numbers.At(index)).Map<double>(number => (float)scale.Share(number))).IfNone([]).Strict();
            Seq<View> ground = track is ValueTrack.Arc ? Behind + track.Between(0d, 1d, band).Map(static View (ring) => new Mark(ring) { Style = StyleRole.Track }).ToSeq()
                : style.Band.Map(stated => Seq<View>(new Plotted(track.Plane, new Positioned(track.At(0d, stated.From), new Layers(Behind) { Style = StyleRole.Track }) {
                    Span = track.Along.With(new Vector2(stated.Span), 1f),
                }).Grown())).IfNone(Behind);
            Seq<View> marks = Filled().ToSeq()
                + measured.Marked.Map(mark => (View)new Mark(track.Across((float)mark.Share, band)) { Style = mark.Role })
                + (track is ValueTrack.Arc ? shares.Map(View (share) => new Mark(track.Across(share, AxisRange.Unit)) { Style = StyleRole.Needle }) : [])
                + center.ToSeq();
            Interaction.Drag<T> drag = measured.Drag(
                number => track.At((float)scale.Share(number), track is ValueTrack.Arc ? 1f : (float)Fraction.Half),
                (at, size) => measured.At(track.Share(at), size), held);
            View drawn = (drag with {
                Snaps = Snaps,
                Face = (key, at) => drag.Face(key, at) with {
                    BoxSizing = style.Thumb.IfNone(BoxSizing.Content),
                    Style = new(StyleRole.Handle) { Rules = Primary.Map(index => key == Grips.Keyed(index) ? s_mark : s_soft).IfNone(StyleSheet.Empty) },
                },
            }).Drawn(track.Plane, ground + marks).Styled(ElementStyle.None with { Rules = style.Rules });
            return track is ValueTrack.Line ? drawn.Grown() : drawn with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = track.Plane.Aspect } };

            Option<View> Filled()
                => shares switch {
                    [] => measured.Range.Bind(mixed => Span(scale.Share(mixed.Low), scale.Share(mixed.High))).Map(static mixed => mixed.WithState(StyleState.Mixed)),
                    [var only] => Span((float)scale.Share(measured.Neutral.IfNone(scale.Origin)), only),
                    _ => Span(shares.Min(1d), shares.Max(0d)),
                };

            Option<View> Span(double from, double to)
                => !scale.Endless || track is ValueTrack.Arc ? track.Between(from, to, band)
                    .Map(View (span) => new Mark(span) { Style = new(StyleRole.Span) { Rules = Primary.IsSome ? s_span : StyleSheet.Empty } }) : None;
        }
    }

    // --- [LABELS]

    private View.Grid Scrubbed(Measurement<T> measured) {
        Scale scale = measured.Scale;
        ValueTrack track = ValueTrack.Bar;
        int index = Primary.Filter(static held => held >= 0).Filter(held => measured.Values.ForAll(numbers => held < numbers.Count)).IfNone(0);
        Option<(Factor Pitch, Factor Spacing, Seq<Factor> Steps)> ladder = Ladder.Filter(static steps => !steps.Steps.IsEmpty);
        Option<Func<Vector2, Vector2>> travel =
            from steps in ladder
            from start in measured.Values.Bind(numbers => numbers.At(index))
            select new Func<Vector2, Vector2>(delta => scale.Scrubbed(start, delta.X, delta.Y, steps.Pitch, steps.Spacing, steps.Steps)
                .Map(step => PhysicalAxis.Horizontal.With(Vector2.Zero, (float)scale.Share(step.Value.At) - (float)scale.Share(start))).IfFail(Vector2.Zero));
        Interaction.Drag<T> drag = measured.Drag(number => track.At((float)scale.Share(number), (float)Fraction.Half),
            (at, size) => travel.IsSome && size != StepSize.Coarse ? scale.AtShare(track.Share(at)) : measured.At(track.Share(at), size), index);
        return FieldGrips.Scrubbed(
            drag with { Grips = drag.Grips.Grasped(), Snaps = Snaps, Travel = travel },
            measured.Entry,
            ladder.Map(View (steps) => new Flex(PhysicalAxis.Vertical,
                steps.Steps.Rev().Map(View (step) => new Text(measured.Format.Write(scale.Notation, (float)step)) {
                    Role = TypeRole.Value,
                    Height = new Sizing.Fixed(new StyleLength((float)steps.Spacing)),
                })) { Style = StyleRole.Hud }),
            SharedColumns);
    }

    // --- [ARROWS]

    private Flex Between(Measurement<T> measured, ValueTrack track, View middle, BuildContext context) {
        PhysicalAxis along = track.Along;
        int rising = along == PhysicalAxis.Vertical || context.RightToLeft ? -1 : 1;
        return new(along, Arrow(-rising, along.Map(horizontal: UnitPoint.Leading, vertical: UnitPoint.Top)), middle, Arrow(rising, along.Map(horizontal: UnitPoint.Trailing, vertical: UnitPoint.Bottom))) { Align = UnitPoint.Center, Gap = Gap.Row };

        View Arrow(int sign, UnitPoint end)
            => CommandAppearance.Chevron(end, Value.Settable ? [] : [StyleState.Disabled]) with {
                Key = new Key.Named(sign < 0 ? "Decrease" : "Increase").Under(Value.Key),
                Behavior = Behavior.None with {
                    Interaction = Value.Settable ? Some<Interaction>(new Interaction.Press(_ => Stepped(EditPhase.Commit, sign)) {
                        Repeats = context.Theme.Host.Repeat,
                        RepeatAction = Some<Func<SKRect, IO<Unit>>>(_ => Stepped(EditPhase.Step, sign)),
                        Cancelled = Value.Edited(new Edit<T>(EditPhase.Cancel, static value => value)),
                    }) : None,
                },
                Accessibility = new() {
                    Role = AccessibilityRole.Button,
                    Label = Readout.Words.Write(measured.Format.Culture, sign < 0 ? "Value.Decrease" : "Value.Increase", ("field", Value.Name)),
                },
            };

        IO<Unit> Stepped(EditPhase phase, int sign) => Value.Edited(new Edit<T>(phase, current => measured.Shifted(current, sign, Primary)));
    }
}
