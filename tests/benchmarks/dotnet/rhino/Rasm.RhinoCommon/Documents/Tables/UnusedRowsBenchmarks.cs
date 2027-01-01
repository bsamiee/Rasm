using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Documents.Tables;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class UnusedRowsBenchmarks : OperationBenchmark<UnusedRows> {
    [Params(1_024, 16_384)]
    public int Curves { get; init; }

    [Params(8, 400)]
    public int Blocks { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _ = Open(HeadlessDocument, (document, cancellation) => {
            SceneSpec scene = new(CurveCount: Curves, BlockDefinitionCount: Blocks, InstancesPerBlock: 0);
            _ = Run(IO.lift(() => scene.Populate(document, cancellation)).OnMainThread, cancellation);
            PrepareWork(UnusedRows.Read(document), Counted, cancellation);
        });

    [Benchmark]
    public UnusedRows Read() => Measure();

    private void Counted(UnusedRows rows)
        => DigestValidator.Require(nameof(Read), rows.Counts.Find(ModelComponentType.InstanceDefinition) == Some(Blocks) && rows.Counts.Find(ModelComponentType.Layer).IsNone);
}
