using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Documents.Tables;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class DocumentStatisticsBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<DocumentStatistics>? _read;
    private IO<Unit>? _verify;

    [Params(256, 1_024, 4_096, 16_384)]
    public int Curves { get; init; }

    [Params(0, 32)]
    public int InstancesPerBlock { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(RhinoBenchHost.HeadlessDocument, (document, cancellation) => {
            SceneSpec scene = new(CurveCount: Curves, InstancesPerBlock: InstancesPerBlock);
            int placements = scene.BlockDefinitionCount * scene.InstancesPerBlock;
            int visible = scene.CurveCount + scene.SurfaceCount + scene.BrepCount + (scene.MeshResolution > 0 ? 1 : 0) + placements;
            (int count, BoundingBox bounds) = RhinoBenchHost.Run(IO.lift(() => scene.Populate(document, cancellation)).OnMainThread, cancellation);
            DigestValidator.Require(nameof(Prepare), count == visible && bounds.IsValid);
            _read = DocumentStatistics.Read(document);
            ulong expected = Digest(scene, RhinoBenchHost.Run(_read, cancellation));
            _verify = _read.Bind(statistics => IO.lift(() => DigestValidator.RequireEqual(nameof(Read), expected, Digest(scene, statistics))));
        }, Cancellation).Scope;

    [Benchmark]
    public DocumentStatistics Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private static ulong Digest(SceneSpec scene, DocumentStatistics statistics) {
        int placements = scene.BlockDefinitionCount * scene.InstancesPerBlock;
        int surfacesAndSolids = scene.SurfaceCount + scene.BrepCount + scene.BlockDefinitionCount * scene.ObjectsPerBlock;
        int meshes = scene.MeshResolution > 0 ? 1 : 0;
        int objects = scene.CurveCount + meshes + surfacesAndSolids + placements;
        int Count(ObjectType type) => statistics.Kinds.Find(type).IfNone(0);
        DigestValidator.Require(nameof(Read), statistics.ObjectCount == objects && statistics.PlacementCount == placements
            && Count(ObjectType.Curve) == scene.CurveCount && Count(ObjectType.Mesh) == meshes && Count(ObjectType.InstanceReference) == placements
            && Count(ObjectType.Surface) + Count(ObjectType.Brep) == surfacesAndSolids
            && statistics.DefinitionGraph.Nesting.VertexCount == scene.BlockDefinitionCount
            && Enumerable.Sum(statistics.LayerUsage.Values) == objects && statistics.MemoryEstimate > 0);
        ulong[] summary = [
            (ulong)statistics.ObjectCount,
            (ulong)statistics.PlacementCount,
            (ulong)statistics.LayerLevelCount,
            statistics.MemoryEstimate,
            .. statistics.Kinds.AsIterable().OrderBy(static pair => (uint)pair.Key).Select(static pair => ((ulong)(uint)pair.Key << 32) | (uint)pair.Value),
            .. statistics.LayerUsage.AsIterable().OrderBy(static pair => pair.Key).Select(static pair => (ulong)pair.Value),
        ];
        return DigestValidator.HashSpan(summary);
    }
}
