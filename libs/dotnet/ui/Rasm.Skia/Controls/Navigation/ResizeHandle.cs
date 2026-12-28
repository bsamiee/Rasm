using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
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
        return new Interaction.Drag<float>(length, Grips.Along(Plane, Lens.identity<float>()) with {
            Placed = None,
            Incremented = Some<Func<float, Key, int, StepSize, KeyModifiers, Option<float>>>((held, _, steps, size, _) => axis.Constrained(held + steps * (float)size.Factor * Step)),
        }) { Ratio = Some<float>(MathF.Sign(axis.Domain.Span)), Arranges = true, Face = (_, _) => Face }.Drawn(Plane).Grown();
    }
}
