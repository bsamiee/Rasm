using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Scrubber(PlotPlane.Track Plane, Bound<float> Playhead) : View.Component {
    public Option<SequenceDomain> Domain { get; init; }
    public Option<AxisRange> Bounds { get; init; }
    public Option<Interaction.Navigate> Navigation { get; init; }
    public Seq<View> Ground { get; init; }
    public Option<Factor> Fine { get; init; }
    public Seq<float> Detents { get; init; }
    public Option<Seq<Guide>> Guides { get; init; }

    public static Seq<View> Needle(Option<Bound<float>> playhead, PhysicalAxis along)
        => playhead.Bind(static head => head.Value).Filter(float.IsFinite)
            .Map<View>(at => new Mark(Figure.Grid.At(along, at)) { Inspect = false, Style = StyleRole.Needle }).ToSeq();

    public override View Build(BuildContext context) {
        PhysicalAxis along = Plane.Along;
        AxisRange display = Plane.Axis.Domain;
        SequenceDomain domain = Domain.IfNone(Scale.Free);
        AxisRange bounds = (Bounds || Domain.Bind(static held => held.DisplayRange)).IfNone(display);
        Seq<View> needle = Needle(Playhead, along);
        View track = Playhead.Settable
            ? new Interaction.Drag<float>(Playhead with { Value = Playhead.Value || Playhead.Default || Some(Placed(display.From)) }, Grips.Of<float>(
                at => Grips.Numbered([along.With(Plane.Center, at)]),
                (_, grip, modifiers) => Placed(along.Of(grip.At), modifiers.StepSize != StepSize.Fine)) with {
                Adjusted = Some((float current, Key _, Adjustment change) => Some(change switch {
                    Adjustment.Step step => domain.StepBy(current, step.Count, step.StepSize, display, bounds, step.StepSize != StepSize.Fine),
                    Adjustment.End end => domain.EndOf(current, end.Sign, display, bounds),
                    Adjustment.Number number => Placed(number.Value),
                })),
            }) { Fine = Fine, Detents = Detents.Map(at => along.With(Plane.Center, at)).Strict() }.Drawn(Plane, needle)
            : new Layers(needle);
        return new Plotted(Plane, Ground.Add(track.Grown()).Map<Positioned>(static view => view)) {
            Guides = Guides.IfNone(() => [domain.Ruled(along, context.Format)]),
            Style = StyleRole.Lane,
            Behavior = Behavior.None with { Interaction = Navigation.Map<Interaction>(static part => part) },
        };

        float Placed(double at, bool snap = true) => domain.Quantize(at, display, bounds, snap);
    }
}
