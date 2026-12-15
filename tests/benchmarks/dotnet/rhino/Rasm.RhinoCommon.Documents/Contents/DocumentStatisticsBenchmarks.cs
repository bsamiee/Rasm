using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Contents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class DocumentStatisticsBenchmarks {
    private RhinoDoc? _document;
    private SceneSummary? _summary;

    [Params(128, 4_096)]
    public int Curves { get; init; }

    [GlobalSetup]
    public void Prepare() {
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        _summary = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: Curves)));
        Validate(Read());
    }

    [Benchmark]
    public DocumentStatistics Read() => RhinoBenchHost.Run(DocumentStatistics.Read(ProceduralFixtures.Required(_document)).OnMainThread);

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate(Read());
        } finally {
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private void Validate(DocumentStatistics statistics)
        => DigestValidator.Require(nameof(Read), statistics.ObjectCount >= ProceduralFixtures.Required(_summary).ObjectCount
            && Enumerable.Sum(statistics.LayerUsage.Values) == statistics.ObjectCount && statistics.PlacementCount > 0 && statistics.MemoryEstimate > 0);
}
