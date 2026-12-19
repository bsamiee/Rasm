using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StyleOverride(
    HashMap<Guid, Seq<Step<Layer>>> Layers = default,
    HashMap<Guid, Seq<Step<ObjectAttributes>>> Objects = default,
    HashMap<Guid, bool> LightEnabled = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StyleHolds {
    public static IO<DocumentHold> Acquire(RhinoDoc doc, StyleOverride overrides, Option<Seq<Guid>> viewports = default)
        => (from serial in IO.lift(() => doc.RuntimeSerialNumber)
            let trackedViewports = viewports.IfNone(() =>
                Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.All)).Map(static view => view.MainViewport.Id)
                + Conversions.Rows(doc.Views.GetPageViews()).Bind(static page => Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.Viewport.Id)))
                .Distinct().Strict()
            from layers in Scopes.Transfer(overrides.Layers.AsIterable().ToSeq().Map(entry =>
                from live in Layers.Table.Find(doc, new ComponentRef<Layer>.ById(entry.Key))
                from copy in IO.lift(() => {
                    Layer snapshot = new();
                    snapshot.CopyAttributesFrom(live);
                    return snapshot;
                })
                select new LayerHold(entry.Key, copy, entry.Value,
                    trackedViewports.Map(vp => (Viewport: vp, HadSettings: live.HasPerViewportSettings(vp))).Strict())))
            from objects in Scopes.Transfer(overrides.Objects.AsIterable().ToSeq().Map(entry =>
                from live in IO.lift(() => Conversions.Required(doc.Objects.FindId(entry.Key), subject: entry.Key))
                from copy in Calls.Of(live.Attributes.Duplicate)
                select new ObjectHold(entry.Key, copy, entry.Value)))
                | @catch(error => IO.lift(() => layers.Iter(static entry => entry.Dispose())).Uninterrupted >> IO.fail<Seq<ObjectHold>>(error))
            from lights in IO.lift(() => Calls.Each(overrides.LightEnabled.AsIterable().ToSeq(), (entry, index) =>
                from row in Conversions.Present(doc.Lights.Find(entry.Key, ignoreDeleted: true))
                    .Bind(found => Optional(doc.Lights.FindIndex(found)))
                    .ToFin(Fault.Of(RhinoReason.Missing, entry.Key, index))
                select (Id: entry.Key, Prior: row.LightGeometry.IsEnabled, Wanted: entry.Value)))
                | @catch(error => IO.lift(() => {
                    layers.Iter(static entry => entry.Dispose());
                    objects.Iter(static entry => entry.Dispose());
                }).Uninterrupted >> IO.fail<Seq<(Guid Id, bool Prior, bool Wanted)>>(error))
            let release = IO.lift(() => {
                layers.Iter(static entry => entry.Dispose());
                objects.Iter(static entry => entry.Dispose());
            })
            let revert = IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread.Bind(live => live.Match<IO<Unit>>(
                Some: open => Calls.Each(Seq(
                    Calls.Each(lights.Rev().Map(entry => SetLightEnabled(open, entry.Id, entry.Prior))).Map(unit),
                    IO.lift(() => Calls.Each(objects.Rev(), (entry, index) =>
                        Optional(open.Objects.FindId(entry.Id)).Match<Fin<Unit>>(
                            Some: held => Fault.Unless(open.Objects.ModifyAttributes(held, entry.Snapshot, quiet: true), RhinoReason.Declined, entry.Id, index),
                            None: static () => unit))).Map(unit),
                    IO.lift(() => Calls.Each(layers.Rev(), (entry, index) =>
                        Optional(open.Layers.FindId(entry.Id)).Filter(static layer => !layer.IsDeleted).Match<Fin<Unit>>(
                            Some: held => {
                                entry.Viewports.Filter(static row => !row.HadSettings).Iter(row => entry.Snapshot.DeletePerViewportSettings(row.Viewport));
                                return Fault.Unless(open.Layers.Modify(entry.Snapshot, held.Index, quiet: true), RhinoReason.Declined, entry.Id, index);
                            },
                            None: static () => unit))).Map(unit))).Map(unit),
                None: static () => unitIO))
            from applied in (
                from changedLayers in layers.IterM(entry => entry.Steps.IsEmpty
                    ? unitIO
                    : Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(entry.Id)), entry.Steps).Map(unit))
                from changedObjects in objects.IterM(entry => entry.Steps.IsEmpty
                    ? unitIO
                    : ObjectEdits.Attributes(doc, new ObjectTarget.Ids([entry.Id]), _ => entry.Steps, Some(ObjectModes.Ignored)).Map(unit))
                from changedLights in lights.IterM(entry => entry.Prior == entry.Wanted ? unitIO : SetLightEnabled(doc, entry.Id, entry.Wanted))
                select new DocumentHold(revert, release))
                | @catch(error => Calls.Each(Seq(revert, release)).Map(unit).Uninterrupted
                    .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<DocumentHold>(error))
            select applied).OnMainThread;

    public static IO<T> Within<T>(RhinoDoc doc, StyleOverride overrides, HoldScope scope, IO<T> body)
        => DocumentHold.Run(doc, scope, Acquire(doc, overrides, scope.Viewports), body);

    private static IO<Unit> SetLightEnabled(RhinoDoc doc, Guid id, bool enabled)
        => IO.lift(() => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true)).Bind(index => Optional(doc.Lights.FindIndex(index)))).Bind(found => found.Match(
            Some: live => live.LightGeometry.IsEnabled == enabled
                ? unitIO
                : use(live.DuplicateLightGeometry).Bind(copy => IO.lift(() => {
                    copy.IsEnabled = enabled;
                    return Fault.Unless(doc.Lights.Modify(id, copy), RhinoReason.Declined, id);
                })).Bracket(),
            None: static () => unitIO)).OnMainThread;
}

file sealed record LayerHold(Guid Id, Layer Snapshot, Seq<Step<Layer>> Steps, Seq<(Guid Viewport, bool HadSettings)> Viewports) : IDisposable {
    public void Dispose() => Snapshot.Dispose();
}

file sealed record ObjectHold(Guid Id, ObjectAttributes Snapshot, Seq<Step<ObjectAttributes>> Steps) : IDisposable {
    public void Dispose() => Snapshot.Dispose();
}
