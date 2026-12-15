using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WidgetFixtures {
    internal static StateSource<Unit> Static { get; } = StateSource.Held(unit);

    internal static Widget Gridlines(int parts)
        => new(toSeq(Range(0, parts)).Map(static index => new WidgetPart(new Primitive.Path(new ScalarPoint(index, 0d, 0d), new ScalarPoint(index, 1d, 0d)))).Strict());
}
