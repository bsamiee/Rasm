using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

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
        }) { Travel = Some<PointerTravel>(float.CopySign(1f, axis.Domain.Span)), Arranges = true, Face = (_, _) => Face }.Drawn(Plane).Grown();
    }
}
