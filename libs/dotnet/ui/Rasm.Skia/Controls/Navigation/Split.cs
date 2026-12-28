using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Split(PhysicalAxis Along, Seq<View> Panes, Bound<Seq<Factor>> Weights) : View.Component {
    public float MinShare { get; init; } = 0.05f;

    public override View Drawn(Context context) {
        Seq<Factor> weights = Weights.Value.Filter(held => held.Count == Panes.Count).IfNone(() => Panes.Map(static _ => Factor.Unit));
        TrackPartition partition = TrackPartition.FromWidths(weights.Map(static weight => (float)weight));
        View panes = new Flex(Along, Panes.Zip(partition.Widths, Sized).Intersperse(Divider(Along)).Strict()) { Gap = Gap.Row }.Grown();
        return Panes.Count switch {
            0 => new Layers(),
            1 => panes,
            _ => new Part.Drag<Seq<Factor>>(Weights with { Value = weights }, Grips.Divisions(Along, float.Clamp(MinShare, 0f, 1f / Panes.Count))) {
                Arranges = true,
                Face = (_, _) => new Layers {
                    Style = new(StyleRole.Grip),
                    Spoken = Accessible.Derived with { Role = AccessRole.Separator, Label = Weights.Name, Orientation = Along.Cross },
                }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes),
        };

        View Sized(View pane, float width) {
            Sizing.Share share = new(Fraction.Clamped(width));
            return pane with { BoxSizing = Along.Map(horizontal: pane.BoxSizing with { Width = share }, vertical: pane.BoxSizing with { Height = share }) };
        }
    }
}
