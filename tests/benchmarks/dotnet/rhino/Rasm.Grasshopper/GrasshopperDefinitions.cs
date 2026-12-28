using Rasm.Grasshopper.Benchmarks.Canvases;
using Rasm.Grasshopper.Benchmarks.Components;

namespace Rasm.Grasshopper.Benchmarks;

// --- [DEFINITIONS] ---------------------------------------------------------------------

internal static class GrasshopperDefinitions {
    internal static Seq<Hosted> Hosted => [
        Hosting.Object<AffineStage>(),
        Hosting.Object<KeptRail>(),
        Hosting.Object<PerItemBay>(),
        Hosting.Object<SumStage>(),
        Hosting.Object<WholeTreeBay>(),
    ];
}
