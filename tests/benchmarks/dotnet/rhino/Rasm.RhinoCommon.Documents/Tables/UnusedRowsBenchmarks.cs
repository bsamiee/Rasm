using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Tables;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class UnusedRowsBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<UnusedRows>? _read;

    [Params(1_024, 16_384)]
    public int Curves { get; init; }

    [Params(8, 400)]
    public int Blocks { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(RhinoBenchHost.HeadlessDocument, (document, cancellation) => {
            SceneSpec scene = new(CurveCount: Curves, BlockDefinitionCount: Blocks, InstancesPerBlock: 0);
            _ = RhinoBenchHost.Run(IO.lift(() => DeterministicFixtures.PopulateScene(document, scene, cancellation)).OnMainThread, cancellation);
            _read = UnusedRows.Read(document);
            Counted(RhinoBenchHost.Run(_read, cancellation));
        }, Cancellation).Scope;

    [Benchmark]
    public UnusedRows Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, IO.lift(() => DigestValidator.Required(_read)).Flatten().Bind(rows => IO.lift(() => Counted(rows))));

    private void Counted(UnusedRows rows)
        => DigestValidator.Require(nameof(Read), rows.Counts.Find(ModelComponentType.InstanceDefinition) == Some(Blocks) && rows.Counts.Find(ModelComponentType.Layer).IsNone);
}
