using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Host;

internal static class Grasshopper2BenchPlugIn {
    private static bool s_loaded;

    internal static IO<Unit> Loaded { get; } = IO.lift(static () => s_loaded)
        .Bind(static loaded => loaded ? unitIO : GrasshopperHost.Loaded
            .Map(static _ => {
                s_loaded = true;
                return unit;
            }).Uninterrupted)
        .OnMainThread;
}
