using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Doc;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Doc;

namespace Rasm.Grasshopper.Benchmarks.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Doc")]
public class DocumentFilesBenchmarks {
    private Ladder? _ladder;
    private byte[] _stored = [];

    [Params(102, 1_002)]
    public int Components { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _ladder = RhinoBenchHost.Run(DocFixtures.Built(Components));
        _stored = Store();
        _ = Restored();
    }

    [Benchmark]
    public byte[] Store() => RhinoBenchHost.Run(DocumentFiles.Store(ProceduralFixtures.Required(_ladder).Document, FileContents.Objects));

    [Benchmark]
    public int Read() => RhinoBenchHost.Run(Opened(static restored => restored.Objects.Count));

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Restored();
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _ladder?.Document.Close());
        }
    }

    private IO<T> Opened<T>(Func<Document, T> read)
        => use(DocumentFiles.Read(_stored), static held => IO.lift(held.Close)).Map(read).Bracket();

    private Unit Restored() {
        (int objects, int wires) = RhinoBenchHost.Run(Opened(static restored => (restored.Objects.Count, WireGraph.Of(restored.Objects.Connectivity).Graph.EdgeCount)));
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"files-{Components}"), objects == ProceduralFixtures.Required(_ladder).Document.Objects.Count && wires == DocFixtures.Wires(Components));
        return unit;
    }
}
