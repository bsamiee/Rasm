using System.Numerics;
using MaterialStudio.Repairs;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class HistoryEditor {
    private sealed record AgedEvent(Key Control, string Name, Driven<double> Amount) {
        private Option<(Following<double> Held, double From, double To)> Course
            => from held in Amount.Following
               let knots = held.Response.Knots
               from first in knots.Head
               from last in knots.Last
               let begins = knots.TakeWhile(knot => knot.Value.Equals(first.Value)).Last().At
               let ends = knots.Rev().TakeWhile(knot => knot.Value.Equals(last.Value)).Last().At
               select begins < ends ? (held, begins, ends) : (held, first.At, first.At);

        private AgedEvent Placed(double from, double to)
            => Course.Map(course => this with {
                Amount = Amount.Follow(course.Held.Driver, Some(course.Held.Response with {
                    Knots = course.Held.Response.Knots.Map(knot => knot with {
                        At = knot.At switch {
                            var at when at <= course.From => at - course.From + from,
                            var at when at >= course.To => at - course.To + to,
                            var at => double.Lerp(from, to, (at - course.From) / (course.To - course.From)),
                        },
                    }),
                })),
            }).IfNone(this);

        internal static Lens<AgedEvent, Cue> Timed { get; } = Lens<AgedEvent, Cue>.New(
            static aged => aged.Course.Map(static course => AxisRange.Validated((float)course.From, (float)course.To).Match<Cue>(
                Succ: static span => new Cue.Clip(span), Fail: _ => new Cue.Point((float)course.From))).IfNone(static () => new Cue.Point(0f)),
            static cue => aged => cue switch {
                Cue.Clip { Span: var span } => aged.Placed(span.From, span.To),
                Cue.Point { At: var at } => aged.Placed(at, at),
            });
    }

    private sealed record AgedHistory(double Years, double Most, Seq<AgedEvent> Events);

    // --- [TIMELINE]

    private static View Drawn(Bound<AgedHistory> history) {
        AxisRange years = AxisRange.Validated(0f, (float)history.Value.Map(static held => held.Most).IfNone(1d)).IfFail(AxisRange.Unit);
        return new Timeline<AgedEvent>(
            new PlotPlane.Track(PhysicalAxis.Horizontal, years),
            history.Focused(
                static held => Some(held.Events.Map(static aged => new Lane<AgedEvent>(aged.Control, aged.Name, [aged])).Strict()),
                static (held, lanes) => held with { Events = lanes.Bind(static lane => lane.Items).Strict() }),
            static aged => aged.Control, AgedEvent.Timed) {
            Playhead = Some(history.Focused(static held => Some((float)held.Years), static (held, at) => held with { Years = at })),
            Guides = [new AxisGuide(PhysicalAxis.Horizontal) { Format = Some<Func<float, string>>(static at => LocalText.Write("{year, number}", ("year", double.Round(at, MidpointRounding.ToEven)))) }],
            Width = Sizing.Fill,
            SnapToCues = true,
        };
    }

    // --- [DESIGNS]

    internal static Group<StudioState> Age { get; } = new Group<AgedHistory>((Row.Of<AgedHistory, AgedHistory>(
        nameof(AgedHistory.Years), static history => Some(history), static (_, next) => next) with {
        Help = "Drag the year to see the wall at that age. Drag an event to move it, or its ends to make it start later or finish sooner.",
    }).Drawn(Drawn)) { Name = nameof(Age) }
        .Under(new StateScope<MaterialDesign, AgedHistory>(Read) { Write = Some(Written) })
        .Under(StudioState.Designed) with {
        Shown = static state => state.Age.IsSome,
    };

    private static Option<AgedHistory> Read(MaterialDesign design)
        => from value in RepairPlan.Clock(design)
           let repairs = RepairEvent.Of(design).Choose(static held => held.Dated.Map(dated => (held.Strokes, held.Name, dated.Date))).Strict()
           let driven = Amounts(design).Choose(member => member.Read(design)
               .Filter(static amount => amount.Following.Exists(static held => !held.Response.Knots.IsEmpty))
               .Map(amount => new AgedEvent(member.Key, member.Section.Head.IfNone(member.Name), amount)))
           select new AgedHistory(value.value.X, repairs.Map(static held => held.Date).Add(value.value.X).Max(value.most),
               (driven + repairs.Map(static held => new AgedEvent(new Key.Named(held.Strokes), held.Name,
                   new Driven<double>(1d).Follow(new Key.Named(RepairPlan.Years), Some(new Response<double>(new Knot<double>(held.Date, 0d), new Knot<double>(held.Date, 1d))))))).Strict());

    private static Seq<Property<MaterialDesign, Driven<double>>> Amounts(MaterialDesign design)
        => design.Followers(RepairPlan.Years).Choose(static field => Optional(field as Field<MaterialDesign, Driven<double>>)).Map(static field => field.Member);

    private static Fin<MaterialDesign> Written(MaterialDesign design, AgedHistory next)
        => from held in Read(design).ToFin(Fault.Of(RhinoReason.Missing, RepairPlan.Years))
           from dated in next.Years.Equals(held.Years) ? design : design.Edit(RepairPlan.Age(design).Set(new Vector4((float)next.Years)))
           let existing = toHashSet(held.Events)
           from changed in next.Events.Filter(aged => !existing.Contains(aged)).FoldM(dated, Changed).As()
           select changed;

    private static Fin<MaterialDesign> Changed(MaterialDesign design, AgedEvent aged)
        => (from held in RepairEvent.Of(design).Find(held => aged.Control == new Key.Named(held.Strokes))
            from knot in aged.Amount.Following.Bind(static course => course.Response.Knots.Head)
            select held.At(design, knot.At)).IfNone(() =>
                Amounts(design).Find(member => member.Key == aged.Control).ToFin(Fault.Of(RhinoReason.Missing, aged.Name)).Bind(member => member.Written(design, aged.Amount)));
}
