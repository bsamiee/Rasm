using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Persistence;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Persistence")]
public class ArchiveDiffBenchmarks {
    private const int Objects = 10_000;
    private ArchiveGraph? _before;
    private ArchiveGraph? _after;
    private (HashSet<Guid> Added, HashSet<Guid> Removed) _changes;

    [Params(1, 1_000)]
    public int Changed { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Building building = PersistenceFixtures.Built(Objects, seed: 342u);
        using (building.Archive) {
            _before = RhinoBenchHost.Run(Archives.Graph(building.Archive));
            Seq<Guid> removed = toSeq(building.Archive.Objects.Where(static held => !held.Attributes.IsInstanceDefinitionObject)
                .Take(Changed).Select(static held => held.Id)).Strict();
            DigestValidator.RequireEqual(Label, Changed, building.Archive.Objects.Delete(removed));
            _changes = (toHashSet(PersistenceFixtures.Placed(building, Changed, start: Objects, seed: 343u)), toHashSet(removed));
            _after = RhinoBenchHost.Run(Archives.Graph(building.Archive));
        }

        Verify();
    }

    [Benchmark]
    public ArchiveDiff Of() => ArchiveDiff.Of(ProceduralFixtures.Required(_before), ProceduralFixtures.Required(_after));

    [GlobalCleanup]
    public void Verify() {
        ArchiveDiff diff = Of();
        DigestValidator.Require(Label, toHashSet(diff.Added.Select(static entry => entry.Id)) == _changes.Added
            && toHashSet(diff.Removed.Select(static entry => entry.Id)) == _changes.Removed
            && toHashSet(diff.Linked.Select(static edge => edge.Source.Id)) == _changes.Added
            && toHashSet(diff.Unlinked.Select(static edge => edge.Source.Id)) == _changes.Removed);
    }

    private string Label => string.Create(CultureInfo.InvariantCulture, $"diff-{Changed}");
}
