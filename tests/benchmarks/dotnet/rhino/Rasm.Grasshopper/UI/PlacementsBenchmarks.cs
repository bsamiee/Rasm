using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Grasshopper2.UI.Snap;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Benchmarks.Doc;
using Rasm.Grasshopper.UI;
using Rasm.Rhino;

namespace Rasm.Grasshopper.Benchmarks.UI;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlacementsCase(string Name, int Components, ObjectPlacement Placement) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("UI")]
public class PlacementsBenchmarks {
    private Ladder? _ladder;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public PlacementsCase Case { get; init; } = Cases().First();

    public static IEnumerable<PlacementsCase> Cases() =>
        from components in new[] { 102, 1_002 }
        from placement in new[] {
            (Label: "tidy", Value: (ObjectPlacement)new ObjectPlacement.Tidy()),
            (Label: "layered", Value: new ObjectPlacement.Layered()),
            (Label: "grid", Value: new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0d, 0d, 25d))),
        }
        select new PlacementsCase($"{placement.Label}-{components}", components, placement.Value);

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _ladder = RhinoBenchHost.Run(DocFixtures.Built(Case.Components));
        DigestValidator.Require($"{Case.Name}-moved", Arrange());
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Settled());
    }

    [Benchmark]
    public bool Arrange() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        return RhinoBenchHost.Run(Placements.Arrange(ladder.Document, ladder.Objects, [Case.Placement]).OnUiThread());
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Settled());
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _ladder?.Document.Close());
        }
    }

    private ulong Settled() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        DigestValidator.Require($"{Case.Name}-settled", !Arrange());
        return DigestValidator.HashSpan<float>([.. ladder.Objects.Bind(id => Optional(ladder.Document.Objects.Find(id)).ToSeq()).Bind(static found => Seq(found.Attributes.Pivot.X, found.Attributes.Pivot.Y))]);
    }
}
