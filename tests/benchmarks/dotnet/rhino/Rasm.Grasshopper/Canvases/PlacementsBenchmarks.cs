using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.UI.Snap;
using Grasshopper2.Undo;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Benchmarks.Documents;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Benchmarks.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlacementsCase(string Name, int Components, ObjectPlacement Placement) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Canvases")]
public class PlacementsBenchmarks {
    private Ladder? _ladder;
    private ulong _initial;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public PlacementsCase Case { get; init; } = Cases().First();

    public static IEnumerable<PlacementsCase> Cases()
        => from components in Seq(102, 1_002)
           from placement in Seq(
               (Label: "tidy", Value: (ObjectPlacement)new ObjectPlacement.Tidy()),
               (Label: "layered", Value: new ObjectPlacement.Layered()),
               (Label: "grid", Value: new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0d, 0d, 25d))))
           select new PlacementsCase(string.Create(CultureInfo.InvariantCulture, $"{placement.Label}-{components}"), components, placement.Value);

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _ladder = RhinoBenchHost.Run(DocFixtures.Built(Case.Components));
        try {
            _ = RhinoBenchHost.OnMainThread(_ladder.Document.Undo.Clear);
            _initial = RhinoBenchHost.OnMainThread(Pivots);
            DigestValidator.Require($"{Case.Name}-moved", Move());
            _expected = DigestValidator.RequireNonZeroDigest(Case.Name, RhinoBenchHost.OnMainThread(Pivots));
            DigestValidator.Require($"{Case.Name}-changed-pivots", _expected != _initial);
            Reset();
            DigestValidator.RequireEqual($"{Case.Name}-initial", _initial, RhinoBenchHost.OnMainThread(Pivots));
        } catch {
            _ = RhinoBenchHost.OnMainThread(_ladder.Document.Close);
            throw;
        }
    }

    [Benchmark]
    public bool Move() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        return RhinoBenchHost.Run(DocumentEdit.Apply(ladder.Document, new VerbNoun(Case.Placement.Verb, "Objects"), new DocumentEdit.Arrange(new ObjectQuery.Ids(ladder.Objects), Case.Placement))
            .Map(static applied => applied.Node.IsSome)
            .OnMainThread);
    }

    [IterationCleanup]
    public void Reset()
        => RhinoBenchHost.OnMainThread(() => {
            History history = ProceduralFixtures.Required(_ladder).Document.Undo;
            Optional(history.FirstUndo).Iter(record => {
                history.Undo();
                history.Remove(record);
            });
        });

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual($"{Case.Name}-initial", _initial, RhinoBenchHost.OnMainThread(Pivots));
            DigestValidator.Require($"{Case.Name}-moved", Move());
            DigestValidator.RequireEqual(Case.Name, _expected, RhinoBenchHost.OnMainThread(Pivots));
        } finally {
            _ = RhinoBenchHost.OnMainThread(() => _ladder?.Document.Close());
        }
    }

    private ulong Pivots() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        return DigestValidator.HashSpan([.. ladder.Objects.Map(id => ProceduralFixtures.Required(ladder.Document.Objects.Find(id)).Attributes.Pivot)]);
    }
}
