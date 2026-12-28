using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record AgedEvent(Key Control, string Name, Driven<double> Amount) {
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

internal sealed record AgedHistory(double Years, double Most, Seq<AgedEvent> Events);

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class HistoryEditor {
    internal static Field<AgedHistory, AgedHistory> Timeline { get; } = (Row.Of<AgedHistory, AgedHistory>(
        "Years", static history => Some(history), static (_, next) => next) with {
        Help = "Drag the year to see the wall at that age. Drag an event to move it, or its ends to make it start later or finish sooner.",
    }).Drawn(Drawn);

    private static View Drawn(Bound<AgedHistory> history) {
        AxisRange years = AxisRange.Validated(0f, (float)history.Value.Map(static held => held.Most).IfNone(1d)).IfFail(AxisRange.Unit);
        return new Timeline<AgedEvent>(
            new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(years)),
            history.Focused(
                static held => Some(held.Events.Map(static aged => new Lane<AgedEvent>(aged.Control, aged.Name, [aged])).Strict()),
                static (held, lanes) => held with { Events = lanes.Bind(static lane => lane.Items).Strict() }),
            static aged => aged.Control, AgedEvent.Timed) {
            Playhead = Some(history.Focused(static held => Some((float)held.Years), static (held, at) => held with { Years = at })),
            Guides = [new Guide(PhysicalAxis.Horizontal) { Format = Some<Func<float, string>>(static at => at.ToString("N0", LocalText.Culture)) }],
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
            SnapToCues = true,
        };
    }
}
