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
public class DefinitionSummaryBenchmarks : RhinoBenchmark {
    private Archive? _archive;

    [Params(64, 512, 4_096)]
    public int Objects { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _archive = Open(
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
            }).OnMainThread), (archive, _) => Verify(DefinitionSummary.Of(archive).ThrowIfFail()));

    [Benchmark]
    public DefinitionSummary Of() => DefinitionSummary.Of(DigestValidator.Required(_archive)).ThrowIfFail();

    private void Verify(DefinitionSummary summary)
        => DigestValidator.Require("Every recorded file is listed in object order",
            summary.Files.Map(static file => file.Recorded).SequenceEqual(Enumerable.Range(0, Objects).Select(Recorded), StringComparer.Ordinal));

    private static string Recorded(int index) => string.Create(CultureInfo.InvariantCulture, $"/studio/panels/{index}.3dm");

    [GlobalCleanup]
    public void Close() {
        try {
            Verify(Of());
        } finally {
            CloseSession();
        }
    }
}
