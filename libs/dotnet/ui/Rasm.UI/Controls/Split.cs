using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Split(PhysicalAxis Along, Seq<View> Panes, Bound<Seq<Factor>> Weights) : View.Component {

    // --- [DRAWING]

    public override View Drawn(Context context) => Divided(Shared(Weighed.Sum(static weight => (float)weight)));

    private View Divided(View panes)
        => Panes.Count switch {
            > 1 => new Part.Drag<Seq<Factor>>(Weights with { Value = Weighed }, Grips.Divisions(Along)) {
                Ground = CursorShape.Default,
                Face = (_, _) => new View.Layers { Style = new(StyleRole.Grip) }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes),
            _ => panes,
        };

    private View Shared(float total)
        => new View.Stack(Along, Panes.Zip(Weighed, (pane, weight) => Sized(pane, Fraction.Clamped((float)weight / total))).Intersperse(View.Divider(Along)).Strict()) {
            Gap = Gap.Row,
        }.Grown;

    private View Sized(View pane, Fraction share)
        => pane with { Sizing = Along.Map(horizontal: pane.Sizing with { Width = new Sizing.Share(share) }, vertical: pane.Sizing with { Height = new Sizing.Share(share) }) };

    // --- [READS]

    private Seq<Factor> Weighed => Weights.Value.Filter(weights => weights.Count == Panes.Count).IfNone(() => Panes.Map(static _ => Factor.Unit));
}
