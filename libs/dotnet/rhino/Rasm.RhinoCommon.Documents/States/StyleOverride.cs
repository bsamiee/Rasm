using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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
        => Scopes.Owned(Captured(doc, viewports).Bind(revert => Applied(doc).Ensuring(result => when(result.IsFail, revert).As()).Map(_ => revert)))
            .Map(static held => new DocumentHold(held.Value, held.Release)).OnMainThread;

    private IO<Unit> Applied(RhinoDoc doc)
        => toSeq(Layers.AsIterable()).Filter(static row => !row.Value.IsEmpty).IterM(row => Tables.Layers.Table.Put(doc, row.Key, row.Value).Map(unit))
            >> toSeq(Objects.AsIterable()).Filter(static row => !row.Value.IsEmpty).IterM(row =>
                ObjectEdits.Attributes(doc, new ObjectTarget.Ids([row.Key]), _ => row.Value, Some(ObjectModes.Ignored)).Map(unit))
            >> toSeq(LightEnabled.AsIterable()).IterM(row => Lit(doc, row.Key, row.Value));

    private IO<IO<Unit>> Captured(RhinoDoc doc, Option<Seq<Guid>> viewports)
        => from tracked in IO.lift(() => viewports.IfNone(() =>
               Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.All)).Map(static view => view.MainViewport.Id)
               + Conversions.Rows(doc.Views.GetPageViews()).Bind(static page => Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.Viewport.Id))).Distinct().Strict())
           from layers in toSeq(Layers.Keys).MapM(id => Layered(doc, id, tracked))
           from objects in toSeq(Objects.Keys).MapM(id => Dressed(doc, id))
           from lights in toSeq(LightEnabled.Keys).MapM(id => IO.lift(() => Light(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id))).Map(row => Lit(doc, id, row.LightGeometry.IsEnabled)))
           select Calls.Each(Seq(lights, objects, layers).Map(static rows => Calls.Each(rows.Rev()).Map(unit))).Map(unit).OnMainThread;

    private static IO<IO<Unit>> Layered(RhinoDoc doc, Guid id, Seq<Guid> viewports)
        => from live in Tables.Layers.Table.Find(doc, id)
           from copy in Scopes.Acquired(IO.lift(() => {
               Layer kept = new();
               kept.CopyAttributesFrom(live);
               return kept;
           }))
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

    private static Option<LightObject> Light(RhinoDoc doc, Guid id) => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true)).Bind(index => Optional(doc.Lights.FindIndex(index)));

    private static IO<Unit> Lit(RhinoDoc doc, Guid id, bool enabled)
        => IO.lift(() => Light(doc, id).Filter(live => live.LightGeometry.IsEnabled != enabled)).Bind(found => found.Traverse(live =>
            use(live.DuplicateLightGeometry).Bind(copy => IO.lift(() => {
                copy.IsEnabled = enabled;
                return Fault.Unless(doc.Lights.Modify(id, copy), RhinoReason.Declined, id);
            })).Bracket()).As()).Map(unit);
}
