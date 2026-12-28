using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Brush(Bound<PlotPlane> Value) {
    public View Drawn(PlotPlane plane) {
        PlotPlane brush = Value.Value.IfNone(plane);
        Grips<PlotPlane> ends = Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end))));
        return new Interaction.Drag<PlotPlane>(Value, ends with {
            Placed = ends.Placed.Map<Func<PlotPlane, Vector2, Option<Key>, KeyModifiers, Option<(PlotPlane Value, Key Key)>>>(place => (current, at, nearest, modifiers) => (
                from bands in Some(current.Dimensions.Choose(held => plane.Ruler(held.Along).Bands.Map(axis => (held.Along, Axis: axis))).Strict())
                where !bands.IsEmpty && !modifiers.HasFlag(KeyModifiers.Shift)
                from banded in bands.FoldM(current, (held, band) => band.Axis.BandAt(band.Along.Of(at)).Bind(range => held.WithDomain(band.Along, range))).As()
                select (Value: banded, Key: (Key)new Key.Ordinal(1u))) || place(current, at, nearest, modifiers)),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = StyleRole.Selection }).Grown();
    }

    private static Lens<PlotPlane, Vector2> End(PlotPlane plane, PhysicalAxis along, Lens<AxisRange, float> end)
        => Lens<PlotPlane, Vector2>.New(
            brush => along.With(plane.Center, brush.Dimension(along).Map(axis => end.Get(axis.Domain)).IfNone(along.Of(plane.Center))),
            to => brush => brush.Dimension(along)
                .Bind(axis => brush.WithDomain(along, end.Set(plane.Ruler(along).Bands.Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));
}
