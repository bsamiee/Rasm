using System.ComponentModel;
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
                    Accessibility = new() { Role = AccessibilityRole.Separator, Label = Weights.Name, Orientation = Along.Cross },
                }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f))), panes),
        };

        View Sized(View pane, float width) {
            Sizing.Share share = new(Fraction.Clamped(width));
            return pane with { BoxSizing = Along.Map(horizontal: pane.BoxSizing with { Width = share }, vertical: pane.BoxSizing with { Height = share }) };
        }
    }
}

[Description("Edge a person drags to size what stands before it, by pointer, arrow keys or assistive technology")]
public sealed record ResizeHandle(Bound<HashMap<Key, float>> Sizes, Key Subject, float Length, (float Least, float Most) Limits) : View.Component {
    private const float Step = 8f;

    public string Name { get => field ?? Sizes.Name; init; }
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    public Option<float> Rest { get; init; }
    public View Face { get; init; } = new Layers { Style = StyleRole.Grip }.Grown();

    public override View Build(BuildContext context) {
        (float least, float most) = Limits;
        return (least < most ? (Along == PhysicalAxis.Horizontal && !context.RightToLeft ? AxisRange.Validated(least, most) : AxisRange.Validated(most, least)).ToOption() : None)
            .Map(Drawn).IfNone(Empty);

        float Held(float length) => float.Clamp(length, least, most);

        View Drawn(AxisRange range) {
            Bound<float> length = Sizes.Focused(held => held.Find(Subject).Map(Held) || Some(Held(Length)), (held, next) => held.AddOrUpdate(Subject, Held(next))) with {
                Key = Subject,
                Name = Name,
                Value = Held(Length),
                Default = Rest.Map(Held),
            };
            return new Interaction.Drag<float>(length, Grips.Along(Along, Lens.identity<float>()) with {
                Placed = None,
                Adjusted = Some((float held, Key _, Adjustment change) => Some(Held(change switch {
                    Adjustment.Step step => held + step.Count * (float)step.StepSize.Factor * Step,
                    Adjustment.End end => end.Sign < 0 ? least : most,
                    Adjustment.Number number => (float)number.Value,
                }))),
            }) {
                Travel = Some<Func<Vector2, Vector2>>(travel => Along.With(Vector2.Zero, MathF.Sign(range.Span) * Along.Of(travel))),
                Arranges = true,
                Face = (_, _) => Face,
            }.Drawn(new PlotPlane.Track(Along, range)).Grown();
        }
    }
}
