using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ArchiveIntegrity {
    Complete = 0,
    DanglingMaterials = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class ArchiveGraphBenchmarks : IDisposable {
    private File3dm? _archive;
    private IO<ArchiveGraph>? _index;
    private HashSet<Guid> _missing;
    private ulong _expected;

    [Params(128, 512, 2_048, 8_192)]
    public int Objects { get; init; }

    [ParamsAllValues]
    public ArchiveIntegrity Integrity { get; init; }

    [GlobalSetup]
    public void Prepare() {
        File3dm archive = new();
        _archive = archive;
        try {
            Building building = ArchiveFixtures.Populate(archive, Objects);
            Seq<File3dmObject> missing = Integrity switch {
                ArchiveIntegrity.Complete => [],
                ArchiveIntegrity.DanglingMaterials => toSeq(archive.Objects
                    .Where(static item => !item.Attributes.IsInstanceDefinitionObject)
                    .Where(static (_, index) => index % 8 is 0)).Strict(),
            };
            int absent = building.Materials.Max(-1) + 1;
            missing.Iter(item => item.Attributes.MaterialIndex = absent);
            _missing = toHashSet(missing.Select(static item => item.Id));
            _index = ArchiveGraph.Of(archive);
            _expected = Digest();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public ArchiveGraph Of() => RhinoBenchHost.Run(DigestValidator.Required(_index));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Of), _expected, Digest());
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using File3dm? archive = disposing ? Interlocked.Exchange(ref _archive, value: null) : null;
    }

    private ulong Digest() {
        ArchiveGraph graph = Of();
        DigestValidator.Require(nameof(Of), graph.Coverage.Find(RelationKind.InGroup).IfNone(0) == Objects
            && graph.Coverage.Find(RelationKind.InstanceOf).IfNone(0) == Objects / 4
            && graph.Coverage.Find(RelationKind.UsesMaterial).IfNone(0) == Objects - _missing.Count
            && toHashSet(graph.Dangling.Where(static link => link.Kind == RelationKind.UsesMaterial).Select(static link => link.Source)) == _missing);
        int[] coverage = [.. RelationKind.Items.Select(kind => graph.Coverage.Find(kind).IfNone(0))];
        Guid[] dangling = [.. graph.Dangling.Select(static link => link.Source).Order()];
        ulong coverageDigest = DigestValidator.HashSpan<int>(coverage);
        ulong danglingDigest = DigestValidator.HashSpan<Guid>(dangling);
        return DigestValidator.RequireNonZeroDigest(nameof(Of), DigestValidator.HashSpan<ulong>([coverageDigest, danglingDigest]));
    }
}
