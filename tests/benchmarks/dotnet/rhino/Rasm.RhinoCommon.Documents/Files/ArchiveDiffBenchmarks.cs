using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class ArchiveDiffBenchmarks {
    private const int Replacements = 1;

    private ArchiveGraph? _before;
    private ArchiveGraph? _after;
    private HashSet<Guid> _added;
    private HashSet<Guid> _removed;
    private ulong _expected;

    [Params(512, 2_048, 8_192, 32_768)]
    public int Objects { get; init; }

    [GlobalSetup]
    public void Prepare() {
        using File3dm archive = new();
        Building building = ArchiveFixtures.Populate(archive, Objects);
        _before = RhinoBenchHost.Run(ArchiveGraph.Of(archive), CancellationToken.None);
        _removed = toHashSet(archive.Objects.Where(static item => !item.Attributes.IsInstanceDefinitionObject).Take(Replacements).Select(static item => item.Id));
        DigestValidator.RequireEqual(nameof(Replacements), Replacements, archive.Objects.Delete(_removed));
        _added = toHashSet(building.Place(Replacements, Objects));
        _after = RhinoBenchHost.Run(ArchiveGraph.Of(archive), CancellationToken.None);
        _expected = Digest();
    }

    [Benchmark]
    public ArchiveDiff Since() => DigestValidator.Required(_after).Since(DigestValidator.Required(_before));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Since), _expected, Digest());

    private ulong Digest() {
        ArchiveDiff diff = Since();
        DigestValidator.Require(nameof(Since), _added.Count == Replacements
            && toHashSet(diff.Added.Select(static entry => entry.Id)) == _added
            && toHashSet(diff.Removed.Select(static entry => entry.Id)) == _removed
            && toHashSet(diff.Linked.Select(static edge => edge.Source.Id)) == _added
            && toHashSet(diff.Unlinked.Select(static edge => edge.Source.Id)) == _removed);
        Guid[] ids = [
            .. diff.Added.Select(static entry => entry.Id).Order(),
            .. diff.Removed.Select(static entry => entry.Id).Order(),
        ];
        ulong idDigest = DigestValidator.HashSpan(ids);
        return DigestValidator.RequireNonZeroDigest(nameof(Since), DigestValidator.HashSpan([
            idDigest,
            (ulong)diff.Linked.Count,
            (ulong)diff.Unlinked.Count,
        ]));
    }
}
