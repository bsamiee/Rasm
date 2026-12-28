using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Split(PhysicalAxis Along, Seq<View> Panes, Bound<Seq<Factor>> Weights) : View.Component {
    public float MinShare { get; init; } = 0.05f;

    public override View Build(BuildContext context) {
        Seq<Factor> weights = Weights.Value.Filter(held => held.Count == Panes.Count).IfNone(() => Panes.Map(static _ => Factor.Unit));
        TrackPartition partition = TrackPartition.FromWidths(weights.Map(static weight => (float)weight));
        View panes = new Flex(Along, Panes.Zip(partition.Widths, Sized).Intersperse(Divider(Along)).Strict()) { Gap = Gap.Row }.Grown();
        return Panes.Count switch {
            0 => new Layers(),
            1 => panes,
            _ => new Interaction.Drag<Shares>((Weights with { Value = weights }).Focused(
                static held => Shares.Of(held.Map(static weight => (double)(float)weight)).ToOption(),
                static (_, shares) => shares.Weights.Traverse(static weight => Factor.Validated((float)weight)).As()), Grips.Shares(Along, MinShare)) {
                Arranges = true,
                Face = (_, _) => new Layers {
                    Style = StyleRole.Grip,
                    Spoken = Accessible.Derived with { Role = AccessRole.Separator, Label = Weights.Name, Orientation = Along.Cross },
                }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f))), panes),
        };

        View Sized(View pane, float width) {
            Sizing.Share share = new(Fraction.Clamped(width));
            return pane with { BoxSizing = Along.Map(horizontal: pane.BoxSizing with { Width = share }, vertical: pane.BoxSizing with { Height = share }) };
        }
    }
}

public sealed record ResizeHandle(Bound<HashMap<Key, float>> Sizes, Key Subject, float Length, PlotPlane.Track Plane) : View.Component {
    private const float Step = 8f;

    public string Name { get; init; } = Sizes.Name;
    public Option<float> Rest { get; init; }
    public View Face { get; init; } = new Layers { Style = StyleRole.Grip }.Grown();

    public override View Build(BuildContext context) {
        Axis axis = Plane.Axis;
        float current = axis.Constrained(Length);
        Bound<float> length = Sizes.Focused(held => held.Find(Subject).Map(axis.Constrained) || Some(current), (held, next) => held.AddOrUpdate(Subject, axis.Constrained(next))) with {
            Key = Subject,
            Name = Name,
            Value = current,
            Default = Rest.Map(axis.Constrained),
        };
        return new Interaction.Drag<float>(length, Grips.Along(Plane.Along, Lens.identity<float>()) with {
            Placed = None,
            Adjusted = Some((float held, Key _, Adjustment change) => Some(axis.Constrained(change switch {
                Adjustment.Step step => held + step.Count * (float)step.StepSize.Factor * Step,
                Adjustment.End end => end.Sign < 0 ? axis.Domain.Low : axis.Domain.High,
                Adjustment.Number number => (float)number.Value,
            }))),
        }) {
            Travel = Some<Func<Vector2, Vector2>>(travel => Plane.Along.With(Vector2.Zero, MathF.Sign(axis.Domain.Span) * Plane.Along.Of(travel))),
            Arranges = true,
            Face = (_, _) => Face,
        }.Drawn(Plane).Grown();
    }
}
