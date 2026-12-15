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
    public override View Drawn(Context context)
        => Panes.Count > 1
            ? new Part.Drag<Seq<Factor>>(Weights, Grips.Divisions(Along)) {
                Ground = CursorShape.Default,
                Face = (_, _) => new View.Layers { Style = new(StyleRole.Grip) }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), Shared)
            : Shared;

    private View Shared
        => new View.Stack(Along, Panes.Zip(Shares, (pane, share) => Along.Map(
                horizontal: pane with { Sizing = pane.Sizing with { Width = new Sizing.Share(share) } },
                vertical: pane with { Sizing = pane.Sizing with { Height = new Sizing.Share(share) } })).Intersperse(View.Divider(Along)).Strict()) {
            Gap = Gap.Row,
        }.Grown;

    private Seq<Fraction> Shares
        => Weights.Value.Filter(weights => weights.Count == Panes.Count).Map(static weights => weights.Map(static weight => (double)(float)weight)).Match(
            Some: weights => weights.Map(weight => Fraction.Clamped((float)(weight / weights.Sum(static held => held)))),
            None: () => Panes.Map(_ => Fraction.Clamped(1f / Panes.Count)));
}
