using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino.Render;

namespace Rasm.RhinoCommon.Benchmarks.Render.Content;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ListChange {
    RenameOne = 0,
    UndoElsewhere = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class ContentRowsBenchmarks {
    private static readonly ReadModel<ContentRows<(Guid Id, string Name, uint Hash)>> s_materials =
        ContentRows.Of<RenderMaterial, (Guid Id, string Name, uint Hash)>(static material => (material.Id, material.Name, material.RenderHash));

    private RhinoBenchHost.Scope? _scope;
    private IO<ContentRows<(Guid Id, string Name, uint Hash)>>? _read;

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
            from made in Range(0, Materials).ToSeq().MapM(index => Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some($"Brick {index % 8}")))
            from added in Contents.Attach(doc, made)
            from datum in Commits.Commit(doc, "Datum", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)))
            from rows in s_materials.Read(doc)
            from raised in atomIO(Seq<Func<ContentRows<(Guid Id, string Name, uint Hash)>, IO<ContentRows<(Guid Id, string Name, uint Hash)>>>>())
            from watched in s_materials.Updates(doc).Subscribe(patch => ignore(raised.Swap(held => held.Add(patch))))
            let id = rows.Rows[Materials / 2].Id
            select IO.lift(() => ignore(Change switch {
                ListChange.RenameOne => Renamed(doc.RenderMaterials.Find(id)),
                ListChange.UndoElsewhere => doc.GetRedoRecords().Length > 0 ? doc.Redo() : doc.Undo(),
            })).Bind(_ => raised.ValueIO).Bind(patches => raised.SwapIO(static _ => []).Bind(_ => patches.FoldM(rows, static (held, patch) => patch(held)))).OnMainThread,
            (read, cancellation) => {
                _read = read;
                Require(RhinoBenchHost.Run(read, cancellation));
            }, Cancellation).Scope;

    [Benchmark]
    public ContentRows<(Guid Id, string Name, uint Hash)> Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, IO.lift(() => DigestValidator.Required(_read)).Flatten().Bind(rows => IO.lift(() => Require(rows))));

    private void Require(ContentRows<(Guid Id, string Name, uint Hash)> rows)
        => DigestValidator.Require(nameof(Read), rows.Rows.Count == Materials
            && rows.Rows.Filter(static row => !row.Name.StartsWith("Brick", StringComparison.Ordinal)).Count <= (Change is ListChange.RenameOne ? 1 : 0));

    private static bool Renamed(RenderMaterial material) {
        material.SetName(material.Name is "Clay" ? "Brick" : "Clay", renameEvents: true, ensureNameUnique: false);
        return true;
    }
}
