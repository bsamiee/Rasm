using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Files;

[BenchmarkCategory("Files")]
public class ArchiveGraphBenchmarks {
    private File3dm? _archive;
    private IO<ArchiveGraph>? _index;
    private HashSet<Guid> _missing;

    [Params(128, 512, 2_048, 8_192)]
    public int Objects { get; init; }

    [ParamsAllValues]
    public bool MissingMaterials { get; init; }

    [GlobalSetup]
    public void Prepare() {
        File3dm archive = new();
        _archive = archive;
        try {
            Building building = ArchiveFixtures.Populate(archive, Objects);
            Seq<File3dmObject> missing = MissingMaterials
                ? toSeq(archive.Objects.Where(static item => !item.Attributes.IsInstanceDefinitionObject).Where(static (_, index) => index % 8 is 0)).Strict()
                : [];
            int absent = building.Materials.Max(-1) + 1;
            missing.Iter(item => item.Attributes.MaterialIndex = absent);
            _missing = toHashSet(missing.Select(static item => item.Id));
            _index = ArchiveGraph.Of(archive);
            Validate();
        } catch {
            archive.Dispose();
            throw;
        }
    }

    [Benchmark]
    public ArchiveGraph Of() => RhinoBenchHost.Run(DigestValidator.Required(_index));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _archive?.Dispose();
        }
    }

    private void Validate() {
        ArchiveGraph graph = Of();
        DigestValidator.Require(nameof(Of), graph.Coverage.Find(RelationKind.InGroup).IfNone(0) == Objects
            && graph.Coverage.Find(RelationKind.InstanceOf).IfNone(0) == Objects / 4
            && graph.Coverage.Find(RelationKind.UsesMaterial).IfNone(0) == Objects - _missing.Count
            && toHashSet(graph.Dangling.Where(static link => link.Kind == RelationKind.UsesMaterial).Select(static link => link.Source)) == _missing);
    }
}
