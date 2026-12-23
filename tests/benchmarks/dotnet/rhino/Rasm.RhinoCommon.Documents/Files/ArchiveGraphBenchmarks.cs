using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Files;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class ArchiveGraphBenchmarks : IDisposable {
    private File3dm? _archive;
    private IO<ArchiveGraph>? _index;
    private ulong _expected;

    [Params(128, 512, 2_048, 8_192)]
    public int Objects { get; init; }

    [GlobalSetup]
    public void Prepare() {
        File3dm archive = new();
        _archive = archive;
        try {
            _ = ArchiveFixtures.Populate(archive, Objects);
            _index = ArchiveGraph.Of(archive);
            _expected = Digest();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public ArchiveGraph Of() => RhinoBenchHost.Run(DigestValidator.Required(_index), CancellationToken.None);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Of), _expected, Digest());
        } finally {
            Dispose();
        }
    }

    private ulong Digest() {
        ArchiveGraph graph = Of();
        DigestValidator.Require(nameof(Of), graph.Coverage.Find(RelationKind.InGroup).IfNone(0) == Objects
            && graph.Coverage.Find(RelationKind.InstanceOf).IfNone(0) == Objects / 4
            && graph.Coverage.Find(RelationKind.UsesMaterial).IfNone(0) == Objects
            && !graph.Dangling.Exists(static link => link.Kind == RelationKind.UsesMaterial));
        int[] coverage = [.. RelationKind.Items.Select(kind => graph.Coverage.Find(kind).IfNone(0))];
        Guid[] dangling = [.. graph.Dangling.Select(static link => link.Source).Order()];
        ulong coverageDigest = DigestValidator.HashSpan(coverage);
        ulong danglingDigest = DigestValidator.HashSpan(dangling);
        return DigestValidator.RequireNonZeroDigest(nameof(Of), DigestValidator.HashSpan([coverageDigest, danglingDigest]));
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using File3dm? archive = disposing ? Interlocked.Exchange(ref _archive, value: null) : null;
    }
}
