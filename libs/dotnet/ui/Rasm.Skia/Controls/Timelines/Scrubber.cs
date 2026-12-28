using System.Numerics;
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

    public override View Drawn(Context context) {
        PhysicalAxis along = Plane.Along;
        AxisRange display = Plane.Axis.Domain;
        SequenceDomain domain = Domain.IfNone(SequenceDomain.Continuous.Free);
        AxisRange bounds = (Bounds || Domain.Bind(static held => held.DisplayRange)).IfNone(display);
        Key key = Grips.Keyed(0);
        Seq<View> needle = Needle(Playhead, along);
        View track = Playhead.Settable
            ? new Interaction.Drag<float>(Playhead with { Value = Playhead.Value || Playhead.Default || Some(Placed(display.From)) }, new Grips<float>(
                at => [new Grip(key, along.With(Plane.Center, at))],
                (current, targets, modifiers) => (targets.Head.Map(grip => Placed(along.Of(grip.At), Snaps(modifiers))).IfNone(current), [])) {
                Placed = Some<Func<float, Vector2, Option<Key>, KeyModifiers, Option<(float Value, Key Key)>>>((_, at, _, modifiers) => Some((Placed(along.Of(at), Snaps(modifiers)), key))),
                Incremented = Some<Func<float, Key, int, StepSize, KeyModifiers, Option<float>>>((current, _, steps, size, modifiers) =>
                    Some(domain.StepBy(current, steps, size, display, bounds, Snaps(modifiers)))),
                Endpoint = Some<Func<float, Key, int, Option<float>>>((current, _, sign) => Some(domain.EndOf(current, sign, display, bounds))),
                Assigned = Some<Func<float, Key, double, Option<float>>>((_, _, value) => double.IsFinite(value) ? Some(Placed(value)) : None),
            }) { Fine = Fine, Detents = Detents.Map(at => along.With(Plane.Center, at)).Strict() }.Drawn(Plane, needle)
            : new Layers(needle);
        return new Plotted(Plane, Ground.Add(track.Grown()).Map(view => new Pinned(Plane.Center, view))) {
            Guides = Guides.IfNone(() => [domain.Ruled(along, context.Format)]),
            Style = StyleRole.Lane,
            Behavior = Behavior.None with { Interaction = Navigation.Map<Interaction>(static part => part) },
        };

        float Placed(double at, bool snap = true) => domain.Quantize(at, display, bounds, snap);
    }

    internal static bool Snaps(KeyModifiers modifiers) => !modifiers.HasFlag(KeyModifiers.Option);
}
