using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rhino;
using Rhino.FileIO;

namespace Rasm.Rhino.Benchmarks.Document;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ArchiveCorpus {
    Small = 0,
    Full = 1,
    JitteredGrid50 = 2,
    RegularGrid50 = 3,
}

public enum DocumentScale {
    Compact = 0,
    Large = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Document")]
public class ArchiveAndTablesBenchmarks : IDisposable {

    // --- [FIXTURES]

    private File3dm? _archive;
    private byte[] _encoded = [];

    [ParamsAllValues]
    public ArchiveCorpus Corpus { get; init; }

    [GlobalSetup]
    public void PrepareArchive() {
        File3dmSpec spec = Corpus switch {
            ArchiveCorpus.Small => File3dmSpec.Small,
            ArchiveCorpus.Full => File3dmSpec.Full,
            ArchiveCorpus.JitteredGrid50 => File3dmSpec.JitteredGrid50,
            ArchiveCorpus.RegularGrid50 => File3dmSpec.RegularGridPathology,
        };
        _archive = DeterministicFixtures.CreateFile3dmCorpus(spec);
        _encoded = ProceduralFixtures.Required(_archive).ToByteArray();
        int expectedObjects = spec.MeshCount + spec.CurveCount + spec.BrepCount + spec.PointCount;
        DigestValidator.RequireEqual("Rhino.Document.CorpusObjects", expectedObjects, ProceduralFixtures.Required(_archive).Objects.Count);
        DigestValidator.RequireEqual("Rhino.Document.CorpusLayers", spec.LayerCount, ProceduralFixtures.Required(_archive).AllLayers.Count);
        DigestValidator.Require("Rhino.Document.EncodedArchive", _encoded.Length > 100_000);

        using File3dm loaded = ReadArchive(_encoded);
        DigestValidator.RequireEqual("Rhino.Document.ReadObjects", expectedObjects, loaded.Objects.Count);
        DigestValidator.RequireEqual("Rhino.Document.ReadLayers", spec.LayerCount, loaded.AllLayers.Count);
        DigestValidator.Require("Rhino.Document.GeometryRoundtrip", ProceduralFixtures.Required(_archive).Objects.Zip(loaded.Objects).All(static pair =>
            pair.First.Geometry.ObjectType == pair.Second.Geometry.ObjectType
            && pair.First.Attributes.LayerIndex == pair.Second.Attributes.LayerIndex
            && SameBounds(pair.First.Geometry.GetBoundingBox(accurate: false), pair.Second.Geometry.GetBoundingBox(accurate: false))));
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _archive?.Dispose();
    }

    private static bool SameBounds(BoundingBox expected, BoundingBox actual) =>
        expected.IsValid && actual.IsValid && expected.Min.DistanceTo(actual.Min) <= 0.001d && expected.Max.DistanceTo(actual.Max) <= 0.001d;

    private static File3dm ReadArchive(byte[] bytes) =>
        File3dm.FromByteArray(bytes) ?? throw new InvalidDataException("File3dm.FromByteArray failed.");

    // --- [BENCHMARKS]

    [Benchmark]
    public int WriteFile3dmToMemory() => ProceduralFixtures.Required(_archive).ToByteArray().Length;

    [Benchmark]
    public int ReadFile3dmFromMemory() {
        using File3dm loaded = ReadArchive(_encoded);
        return loaded.Objects.Count;
    }
}

[BenchmarkCategory("Rhino", "Document")]
public class DocumentMutationBenchmarks {

    // --- [FIXTURES]

    private RhinoDoc? _document;
    private SceneSpec? _spec;
    private SceneSummary? _summary;

    [ParamsAllValues]
    public DocumentScale Scale { get; init; }

    [GlobalSetup]
    public void PrepareScene() {
        _spec = Scale switch {
            DocumentScale.Compact => new SceneSpec(LayerCount: 16, CurveCount: 80, SurfaceCount: 6, BrepCount: 20, MeshResolution: 20, BlockDefinitionCount: 4, InstancesPerBlock: 2),
            DocumentScale.Large => new SceneSpec(LayerCount: 80, CurveCount: 600, SurfaceCount: 24, BrepCount: 120, MeshResolution: 60, BlockDefinitionCount: 16, InstancesPerBlock: 4),
        };

        RhinoBenchHost.WithHeadlessDocument(doc => {
            Validate(DeterministicFixtures.PopulateScene(doc, ProceduralFixtures.Required(_spec)));
            return DisplayBenchHarness.RequireCleanAudit(doc, "document mutation fixture");
        });
    }

    [IterationSetup]
    public void OpenDocument() => _document = RhinoBenchHost.OpenHeadlessDocument();

    [IterationCleanup]
    public void AuditAndCloseDocument() {
        try {
            Validate(ProceduralFixtures.Required(_summary));
            _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), "after document mutations");
        } finally {
            _ = RhinoBenchHost.CloseDocument(ProceduralFixtures.Required(_document));
        }
    }

    private void Validate(SceneSummary summary) {
        SceneSpec spec = ProceduralFixtures.Required(_spec);
        DigestValidator.RequireEqual("Rhino.Document.MutationLayers", spec.LayerCount, summary.LayerCount);
        DigestValidator.RequireEqual("Rhino.Document.MutationBlocks", spec.BlockDefinitionCount, summary.BlockDefinitionCount);
        DigestValidator.RequireEqual("Rhino.Document.MutationObjects",
            spec.CurveCount + spec.SurfaceCount + spec.BrepCount + 1 + (spec.BlockDefinitionCount * spec.InstancesPerBlock), summary.ObjectCount);
        DigestValidator.Require("Rhino.Document.MutationBounds", summary.Bounds.IsValid && summary.Bounds.IsDegenerate(0.001d) is 0);
    }

    // --- [BENCHMARKS]

    [Benchmark]
    public int BatchDocumentMutations() {
        _summary = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(ProceduralFixtures.Required(_document), ProceduralFixtures.Required(_spec)));
        return _summary.ObjectCount + _summary.LayerCount;
    }
}
