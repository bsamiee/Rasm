using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StyleOverride(
    HashMap<Guid, Seq<Step<Layer>>> Layers = default,
    HashMap<Guid, Seq<Step<ObjectAttributes>>> Objects = default,
    HashMap<Guid, bool> LightEnabled = default) {
    public IO<T> Within<T>(RhinoDoc doc, IO<T> body, HoldScope? scope = null) {
        HoldScope held = scope ?? new HoldScope();
        return DocumentHold.Run(doc, held, Hold(doc, held.Viewports), body);
    }

    public IO<DocumentHold> Hold(RhinoDoc doc, Option<Seq<Guid>> viewports = default)
        => Scopes.Owned((from tracked in viewports.Match(
                             Some: static ids => IO.pure(ids.Distinct().Strict()),
                             None: () => Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true)).Map(static rows => rows.Map(static row => row.Id).Strict()).Bracket())
                         from layers in toSeq(Layers.Keys).MapM(id => Layered(doc, id, tracked))
                         from objects in toSeq(Objects.Keys).MapM(id => Dressed(doc, id))
                         from lights in toSeq(LightEnabled.Keys).MapM(id => IO.lift(() => Lights.Found(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id))).Map(row => Lit(doc, id, row.LightGeometry.IsEnabled)))
                         select (layers + objects + lights).Rev().RunEvery().OnMainThread)
                .Bind(revert => Applied(doc).Ensuring(result => when(result.IsFail, revert).As()).Map(_ => revert)))
            .Map(static held => new DocumentHold(held.Value, held.Release)).OnMainThread;

    private IO<Unit> Applied(RhinoDoc doc)
        => toSeq(Layers.AsIterable()).Filter(static row => !row.Value.IsEmpty).IterM(row => Tables.Layers.Table.Put(doc, row.Key, row.Value).Map(unit))
            >> toSeq(Objects.AsIterable()).Filter(static row => !row.Value.IsEmpty).IterM(row =>
                ObjectEdits.Attributes(doc, new ObjectTarget.Ids([row.Key]), _ => row.Value, Some(ObjectModes.Ignored)).Map(unit))
            >> toSeq(LightEnabled.AsIterable()).IterM(row => Lit(doc, row.Key, row.Value));

    private static IO<IO<Unit>> Layered(RhinoDoc doc, Guid id, Seq<Guid> viewports)
        => from live in Tables.Layers.Table.Find(doc, id)
           from copy in Scopes.Acquired(IO.lift(static () => new Layer()))
           from held in IO.lift(() => copy.CopyAttributesFrom(live))
           let inherited = viewports.Filter(viewport => !live.HasPerViewportSettings(viewport)).Strict()
           select IO.lift(() => Optional(doc.Layers.FindId(id)).Filter(static row => !row.IsDeleted).Match(
               Some: row => {
                   inherited.Iter(copy.DeletePerViewportSettings);
                   return Fault.Unless(doc.Layers.Modify(copy, row.Index, quiet: true), RhinoReason.Declined, id);
               },
               None: static () => unit));

    private static IO<IO<Unit>> Dressed(RhinoDoc doc, Guid id)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)).Bind(live => Scopes.Acquired(Calls.Of(live.Attributes.Duplicate)))
            .Map(copy => IO.lift(() => Optional(doc.Objects.FindId(id)).Match(
                Some: held => Fault.Unless(doc.Objects.ModifyAttributes(held, copy, quiet: true), RhinoReason.Declined, id),
                None: static () => unit)));

    private static IO<Unit> Lit(RhinoDoc doc, Guid id, bool enabled)
        => IO.lift(() => Lights.Found(doc, id).Filter(live => live.LightGeometry.IsEnabled != enabled)).Bind(found => found.Traverse(live =>
            use(live.DuplicateLightGeometry).Bind(copy => IO.lift(() => {
                copy.IsEnabled = enabled;
                return Fault.Unless(doc.Lights.Modify(id, copy), RhinoReason.Declined, id);
            })).Bracket()).As()).Map(unit);
}
