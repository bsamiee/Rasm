using Rasm.RhinoCommon.Widgets;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WidgetFixtures {
    internal static WidgetBinding<Unit> Static { get; } = new(IO.pure(unit), static _ => IO.pure(unit));

    internal static Widget Gridlines(int parts)
        => new(toSeq(Range(0, parts)).Map(static index => new Part([new Primitive.Path(new Place(index, 0d, 0d), new Place(index, 1d, 0d))])).Strict());
}
