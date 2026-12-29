using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Benchmarks.Content;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ListChange {
    RenameOne = 0,
    LoadAll = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class ContentRowsBenchmarks {
    private static readonly ReadModel<Seq<(Guid Id, (string Name, uint Hash) Row)>> s_materials =
        Contents.Rows<RenderMaterial, (string Name, uint Hash)>(static material => (material.Name, material.RenderHash));

    private RhinoBenchHost.Scope? _scope;
    private IO<Seq<(Guid Id, (string Name, uint Hash) Row)>>? _read;

    [Params(64, 600)]
    public int Materials { get; init; }

    [ParamsAllValues]
    public ListChange Change { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(
            from doc in RhinoBenchHost.HeadlessDocument
            from made in Range(0, Materials).ToSeq().MapM(index => Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some(string.Create(CultureInfo.InvariantCulture, $"Brick {index % 8}"))))
            from added in Contents.Attach(doc, made)
            from rows in s_materials.Read(doc)
            from raised in atomIO(Seq<Func<Seq<(Guid Id, (string Name, uint Hash) Row)>, IO<Seq<(Guid Id, (string Name, uint Hash) Row)>>>>())
            from watched in s_materials.Updates(doc).Subscribe(patch => ignore(raised.Swap(held => held.Add(patch))))
            let id = rows[Materials / 2].Id
            select (Change switch {
                ListChange.RenameOne => IO.lift(() => Renamed(doc.RenderMaterials.Find(id))).Bind(_ => raised.ValueIO)
                    .Bind(patches => raised.SwapIO(static _ => []).Bind(_ => patches.FoldM(rows, static (held, patch) => patch(held)))),
                ListChange.LoadAll => s_materials.Read(doc),
            }).OnMainThread,
            (read, cancellation) => {
                _read = read;
                Require(RhinoBenchHost.Run(read, cancellation));
            }, Cancellation).Scope;

    [Benchmark]
    public Seq<(Guid Id, (string Name, uint Hash) Row)> Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, IO.lift(() => DigestValidator.Required(_read)).Flatten().Bind(rows => IO.lift(() => Require(rows))));

    private void Require(Seq<(Guid Id, (string Name, uint Hash) Row)> rows)
        => DigestValidator.Require(nameof(Read), rows.Count == Materials
            && rows.Filter(static row => !row.Row.Name.StartsWith("Brick", StringComparison.Ordinal)).Count <= (Change is ListChange.RenameOne ? 1 : 0));

    private static void Renamed(RenderMaterial material) => material.SetName(material.Name is "Clay" ? "Brick" : "Clay", renameEvents: true, ensureNameUnique: false);
}
