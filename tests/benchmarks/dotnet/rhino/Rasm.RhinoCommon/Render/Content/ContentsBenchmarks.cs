using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino.Render;

namespace Rasm.RhinoCommon.Benchmarks.Render.Content;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ListChange {
    RenameOne = 0,
    LoadAll = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class ContentRowsBenchmarks : OperationBenchmark<Seq<(Guid Id, (string Name, uint Hash) Row)>> {
    private static readonly ReadModel<Seq<(Guid Id, (string Name, uint Hash) Row)>> s_materials =
        Contents.Rows<RenderMaterial, (string Name, uint Hash)>(static material => (material.Name, material.RenderHash));

    [Params(64, 600)]
    public int Materials { get; init; }

    [ParamsAllValues]
    public ListChange Change { get; init; }

    [GlobalSetup]
    public void Prepare()
        => PrepareWork(
            from doc in HeadlessDocument
            from made in Range(0, Materials).ToSeq().MapM(index => Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some(string.Create(CultureInfo.InvariantCulture, $"Brick {index % 8}"))))
            from added in Contents.Attach(doc, made)
            from rows in s_materials.Read(doc)
            from raised in atomIO(Seq<Func<Seq<(Guid Id, (string Name, uint Hash) Row)>, IO<Seq<(Guid Id, (string Name, uint Hash) Row)>>>>())
            from watched in s_materials.Updates(doc).Subscribe(patch => ignore(raised.Swap(held => held.Add(patch))))
            let id = rows[Materials / 2].Id
            let find = Calls.Of(() => doc.RenderMaterials.Find(id))
            let read = (Change switch {
                ListChange.RenameOne => find.Map(fun<RenderMaterial>(Renamed)).Bind(_ => raised.ValueIO)
                    .Bind(patches => raised.SwapIO(static _ => []).Bind(_ => patches.FoldM(rows, static (held, patch) => patch(held)))),
                ListChange.LoadAll => s_materials.Read(doc),
            }).OnMainThread
            let verify = from prior in find.Map(static material => material.Name).OnMainThread
                         from actual in read
                         from current in s_materials.Read(doc)
                         from matched in IO.lift(() => DigestValidator.Require(nameof(Read), rows.Count == Materials && actual.Count == rows.Count && actual == current
                             && actual.Zip(rows).ForAll(pair => pair.First.Id == pair.Second.Id && (Change is ListChange.RenameOne && pair.First.Id == id
                                 ? pair.First.Row.Name is "Brick" or "Clay" && !string.Equals(pair.First.Row.Name, prior, StringComparison.Ordinal)
                                 : pair.First.Row == pair.Second.Row && pair.First.Row.Name.StartsWith("Brick", StringComparison.Ordinal)))))
                         select unit
            from prepared in verify
            select (read, verify));

    [Benchmark]
    public Seq<(Guid Id, (string Name, uint Hash) Row)> Read() => Measure();

    private static void Renamed(RenderMaterial material) => material.SetName(material.Name is "Clay" ? "Brick" : "Clay", renameEvents: true, ensureNameUnique: false);
}
