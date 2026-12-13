using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Rhino.Persistence;

namespace Rasm.Rhino.Benchmarks.Persistence;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Persistence")]
public class ArchiveDiffBenchmarks {
    private const int Objects = 10_000;
    private ArchiveGraph? _before;
    private ArchiveGraph? _after;

    [Params(1, 1_000)]
    public int Changed { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Building building = PersistenceFixtures.Built(Objects, seed: 342u);
        using (building.Archive) {
            _before = RhinoBenchHost.Run(Archives.Graph(building.Archive));
            Seq<Guid> removed = toSeq(building.Archive.Objects.Take(Changed).Select(static held => held.Id)).Strict();
            DigestValidator.Require($"diff-{Changed}-removed", removed.ForAll(building.Archive.Objects.Delete));
            _ = PersistenceFixtures.Placed(building, Changed, start: Objects, seed: 343u);
            _after = RhinoBenchHost.Run(Archives.Graph(building.Archive));
        }

        Verify();
    }

    [Benchmark]
    public ArchiveDiff Of() => ArchiveDiff.Of(ProceduralFixtures.Required(_before), ProceduralFixtures.Required(_after));

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require($"diff-{Changed}", Of() is { Added.Count: var added, Removed.Count: var removed, Linked.Count: var linked, Unlinked.Count: var unlinked }
            && (added, removed) == (Changed, Changed) && linked >= Changed && unlinked >= Changed);
}
