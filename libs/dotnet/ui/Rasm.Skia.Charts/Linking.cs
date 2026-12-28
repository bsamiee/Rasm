using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SeriesPoint(Key Series, DataPoint Point) {
    public Option<Key> Key { get; init; }
}

public sealed record LinkedCursor(Vector2 At) {
    public Option<PlotChannel> Channel { get; init; }
    public Option<SeriesPoint> Point { get; init; }

    public bool Compatible(PlotPlane plane, Option<PlotChannel> target)
        => Figure.Placeable(At)
            && Channel.Match(
                Some: channel => channel.Compatible(plane, target),
                None: () => target.IsNone && plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(At))));
}

public sealed record LinkedRange(AxisRange Range, PlotChannel Channel) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> target) => Channel.Compatible(plane, target);

    internal View Drawn(PlotPlane plane, Bound<Option<LinkedRange>> value)
        => value.Settable ? new Brush(value.Focused(
            active => active.Map(held => (PlotPlane)new PlotPlane.Track(held.Channel.Along,
                plane.Ruler(held.Channel.Along).WithDomain(held.Range).IfNone(() => new Axis.Linear(held.Range)))),
            (active, edit) => (from held in active
                               from axis in edit.Dimension(held.Channel.Along)
                               select (Option<LinkedRange>)(held with { Range = axis.Domain })).ToFin(Fault.Of(ChartReason.Missing, Channel.Id)))).Drawn(plane)
            : Traced;

    internal View.Mark Traced => new(Figure.Region.Across(Channel.Along, Range)) { Inspect = false, Style = StyleRole.Selection };
}
