using Rasm.Grasshopper;
using Rasm.Grasshopper.Tests.Canvases;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Parameters;
using Rasm.Grasshopper.Tests.Widgets;

namespace Rasm.RhinoCommon.Host;

// --- [DEFINITIONS] ---------------------------------------------------------------------

internal static class GrasshopperDefinitions {
    internal static Seq<Hosted> Hosted => [
        Hosting.Data<Brace>(),
        Hosting.Data<Elbow>(),
        Hosting.Data<JointType>(),
        Hosting.Data<SequenceType>(),
        Hosting.Data<VersionType>(),
        Hosting.Data<WearType>(),
        Hosting.Data<WidgetState>(),
        Hosting.Object<Allowance>(),
        Hosting.Object<Batched>(),
        Hosting.Object<Bend>(),
        Hosting.Object<Capacity>(),
        Hosting.Object<Counter>(),
        Hosting.Object<CutLength>(),
        Hosting.Object<Dialed>(),
        Hosting.Object<Dispatch>(),
        Hosting.Object<Doubled>(),
        Hosting.Object<Fading>(),
        Hosting.Object<FormerWeathering>(),
        Hosting.Object<MatchingText>(),
        Hosting.Object<Precision>(),
        Hosting.Object<Quantities>(),
        Hosting.Object<Reach>(),
        Hosting.Object<Reciprocal>(),
        Hosting.Object<ReverseRotation>(),
        Hosting.Object<Sampling>(),
        Hosting.Object<Spacing>(),
        Hosting.Object<StaleRule>(),
        Hosting.Object<Stations>(),
        Hosting.Object<Subtraction>(),
        Hosting.Object<ThreeOffsets>(),
        Hosting.Object<Trim>(),
        Hosting.Object<VaryingShares>(),
        Hosting.Object<Weathering>(),
        Hosting.Object<WidgetProbe>(),
    ];
}
