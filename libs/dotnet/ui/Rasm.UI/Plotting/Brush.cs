using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Brush(Bound<PlotPlane> Value) {
    internal View Drawn(PlotPlane plane) => Shown(plane, Value.Value.IfNone(plane));

    private View Shown(PlotPlane plane, PlotPlane brush)
        => new Part.Drag<PlotPlane>(Value, Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end)))) with {
            Placed = (current, at, _) => Snapped(plane, current, at),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = new(StyleRole.Selection) });

    private static Option<(PlotPlane Value, Key Key)> Snapped(PlotPlane plane, PlotPlane brush, Vector2 at)
        => from banded in brush.Dimensions.Fold(Some(brush), (held, free) =>
               from current in held
               from band in Banded(plane, free.Along)
               let under = free.Along.Of(at) - 0.5f
               from range in AxisRange.Validated(band.Edge(under, 0), band.Edge(under, 1)).ToOption()
               from next in current.WithDomain(free.Along, range)
               select next)
           select (banded, (Key)new Key.Ordinal(1u));

    private static Lens<PlotPlane, Vector2> End(PlotPlane plane, PhysicalAxis along, Lens<AxisRange, float> end)
        => Lens<PlotPlane, Vector2>.New(
            brush => along.With(plane.Center, brush.Dimension(along).Map(axis => end.Get(axis.Domain)).IfNone(along.Of(plane.Center))),
            to => brush => brush.Dimension(along)
                .Bind(axis => brush.WithDomain(along, end.Set(Banded(plane, along).Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));

    private static Option<Axis.Band> Banded(PlotPlane plane, PhysicalAxis along)
        => plane.Dimension(along).Bind(static axis => axis switch {
            Axis.Band band => Some(band),
            Axis.Linear or Axis.SymLog or Axis.Log or Axis.Time or Axis.Warped or Axis.Periodic => Option<Axis.Band>.None,
        });
}
