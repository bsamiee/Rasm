using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rhino.FileIO;

namespace Rasm.Rhino.Benchmarks.Document;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Document")]
public class ArchiveAndTablesBenchmarks : IDisposable {

    // --- [FIXTURES]

    private File3dm? _corpusSmall;
    private File3dm? _corpusRegularGrid;
    private byte[] _encodedSmall = [];
    private byte[] _encodedRegularGrid = [];
    private int _expectedSmallObjects;
    private int _expectedRegularObjects;

    [GlobalSetup]
    public void PrepareArchives() {
        _corpusSmall = DeterministicFixtures.CreateFile3dmCorpus(File3dmSpec.Small);
        _corpusRegularGrid = DeterministicFixtures.CreateFile3dmCorpus(File3dmSpec.RegularGridPathology);
        _expectedSmallObjects = _corpusSmall.Objects.Count;
        _expectedRegularObjects = _corpusRegularGrid.Objects.Count;

        _encodedSmall = _corpusSmall.ToByteArray();
        _encodedRegularGrid = _corpusRegularGrid.ToByteArray();

        DigestValidator.RequireEqual("Rhino.Document.ReadSmall", _expectedSmallObjects, ReadFile3dmFromMemory(regularGridPathology: false));
        DigestValidator.RequireEqual("Rhino.Document.ReadRegularGrid", _expectedRegularObjects, ReadFile3dmFromMemory(regularGridPathology: true));
        DigestValidator.Require("Rhino.Document.WriteSmall", WriteFile3dmToMemory(regularGridPathology: false) > 100_000);
        DigestValidator.Require("Rhino.Document.BatchTables", BatchDocumentMutations(hard: false) > 100);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _corpusRegularGrid?.Dispose();
        _corpusSmall?.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int WriteFile3dmToMemory(bool regularGridPathology) {
        File3dm archive = Optional(regularGridPathology ? _corpusRegularGrid : _corpusSmall).ToFin(Error.New("File3dm corpus not initialized.")).ThrowIfFail();
        byte[] bytes = archive.ToByteArray();
        return bytes.Length;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int ReadFile3dmFromMemory(bool regularGridPathology) {
        byte[] source = regularGridPathology ? _encodedRegularGrid : _encodedSmall;
        using File3dm loaded = Optional(File3dm.FromByteArray(source)).ToFin(Error.New("File3dm.FromByteArray failed.")).ThrowIfFail();
        return loaded.Objects.Count;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int BatchDocumentMutations(bool hard) =>
        RhinoBenchHost.WithHeadlessDocument(doc => {
            SceneSpec spec = hard
                ? new SceneSpec(LayerCount: 80, CurveCount: 600, SurfaceCount: 24, BrepCount: 120, MeshResolution: 60, BlockDefinitionCount: 16, InstancesPerBlock: 4)
                : new SceneSpec(LayerCount: 16, CurveCount: 80, SurfaceCount: 6, BrepCount: 20, MeshResolution: 20, BlockDefinitionCount: 4, InstancesPerBlock: 2);
            SceneSummary summary = DeterministicFixtures.PopulateScene(doc, spec);
            _ = DisplayBenchHarness.RequireCleanAudit(doc, "after BatchDocumentMutations");
            return summary.ObjectCount + summary.LayerCount;
        });
}
