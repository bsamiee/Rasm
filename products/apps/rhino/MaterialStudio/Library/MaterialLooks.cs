using Rasm.Imaging.Analysis;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class MaterialLooks(HashMap<object, Option<Fin<Appearance>>> measured) {
    private const int Batch = 16;
    private static readonly Ref<HashMap<object, Option<Fin<Appearance>>>> s_measured = Ref(HashMap<object, Option<Fin<Appearance>>>());

    internal static IO<MaterialLooks> Read => s_measured.ValueIO.Map(static held => new MaterialLooks(held));

    internal static HostEvent<Unit> Changed => HostEvent.Of(s_measured).Signal();

    internal Option<Fin<Appearance>> Find(MaterialTile tile) => measured.Find(tile.Content).Bind(identity);

    // --- [MEASURING]

    internal static IO<Unit> Know(Seq<(object Content, Appearance Look)> looks)
        => s_measured.Exchange(held => looks.Fold(held, static (rows, row) => rows.AddOrUpdate(row.Content, Some(Fin.Succ(row.Look))))).Map(static _ => unit);

    internal static IO<Unit> Measure(RhinoDoc doc, Seq<MaterialTile> shown) {
        Seq<MaterialTile> tiles = shown.Filter(static tile => tile.Given.IsNone).Strict();
        return from prior in s_measured.Exchange(held => tiles.Fold(held, static (rows, tile) => rows.TryAdd(tile.Content, None)))
               let missing = toSeq(tiles.Filter(tile => !prior.ContainsKey(tile.Content)).DistinctBy(static tile => tile.Content)).Strict()
               from started in when(!missing.IsEmpty, IO.lift(() => ignore(Session.StartAsync(Measured(missing))))).As()
               select unit;

        IO<Unit> Measured(Seq<MaterialTile> missing)
            => toSeq(missing.Chunk(Batch)).IterM(batch => toSeq(batch).MapM(One)
                    .Bind(rows => s_measured.Exchange(held => rows.Fold(held, static (kept, row) => kept.AddOrUpdate(row.Content, Some(row.Look))))).Map(static _ => unit))
                .Ensuring(s_measured.Exchange(held => missing.Fold(held, static (rows, tile) =>
                    rows.Find(tile.Content).Exists(static look => look.IsNone) ? rows.Remove(tile.Content) : rows)).Map(static _ => unit));

        IO<(object Content, Fin<Appearance> Look)> One(MaterialTile tile)
            => (tile.Look(doc).Map(static look => Fin.Succ(look)) | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Appearance>(error))))
                .Map(look => (tile.Content, Look: look));
    }
}
