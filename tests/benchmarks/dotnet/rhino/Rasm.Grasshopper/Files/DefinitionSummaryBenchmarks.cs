using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Standard;
using GrasshopperIO.DataBase;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Files;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Benchmarks.Files;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class DefinitionSummaryBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private Archive? _archive;

    [Params(64, 512, 4_096)]
    public int Objects { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_archive, _scope) = RhinoBenchHost.OpenSession(
            GrasshopperHost.Loaded >> GrasshopperHost.Inert.Bind(document => IO.lift(() => {
                DigestValidator.Require("Grasshopper accepted every parameter", Enumerable.Range(0, Objects).All(index => document.Objects.Add(new TextParameter {
                    Flavour = TextFlavour.OpenFile,
                    PersistentDataWeak = Garden.TreeFromList([Recorded(index)]),
                })));
                Archive archive = new(location: null);
                Node root = Node.Create(nameof(Document));
                document.Store(root, FileContents.Objects);
                archive.AddRoot("Document.root", root);
                return archive;
            }).OnMainThread),
            cancellationToken: Cancellation);
        Verify();
    }

    [Benchmark]
    public DefinitionSummary Of() => DefinitionSummary.Of(DigestValidator.Required(_archive)).ThrowIfFail();

    private void Verify()
        => DigestValidator.Require("Every recorded file is listed in object order",
            Of().Files.Map(static file => file.Recorded).SequenceEqual(Enumerable.Range(0, Objects).Select(Recorded), StringComparer.Ordinal));

    private static string Recorded(int index) => string.Create(CultureInfo.InvariantCulture, $"/studio/panels/{index}.3dm");

    [GlobalCleanup]
    public void Close() {
        Verify();
        RhinoBenchHost.CloseSession(ref _scope);
    }
}
