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
    public static IO<DocumentHold> Acquire(RhinoDoc doc, StyleOverride overrides, Option<Seq<Guid>> viewports = default) {
        return Scopes.Owned(Capture()).Map(static held => new DocumentHold(held.Value, held.Release)).OnMainThread;

        IO<IO<Unit>> Capture()
            => from serial in IO.lift(() => doc.RuntimeSerialNumber)
               let tracked = viewports.IfNone(() =>
                   Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.All)).Map(static view => view.MainViewport.Id)
                   + Conversions.Rows(doc.Views.GetPageViews()).Bind(static page => Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.Viewport.Id)))
                   .Distinct().Strict()
               from layers in overrides.Layers.AsIterable().ToSeq().MapM(entry => CaptureLayer(entry.Key, entry.Value, tracked))
               from objects in overrides.Objects.AsIterable().ToSeq().MapM(entry => CaptureObject(entry.Key, entry.Value))
               from lights in IO.lift(Lights)
               let revert = Revert(serial, layers, objects, lights)
               from applied in Apply(layers, objects, lights).Ensuring(result => when(result.IsFail, revert).As())
               select revert;

        IO<LayerHold> CaptureLayer(Guid id, Seq<Step<Layer>> steps, Seq<Guid> tracked)
            => from live in Layers.Table.Find(doc, new ComponentRef<Layer>.ById(id))
               from copy in Scopes.Acquired(IO.lift(() => {
                   Layer snapshot = new();
                   snapshot.CopyAttributesFrom(live);
                   return snapshot;
               }))
               select new LayerHold(id, copy, steps, tracked.Filter(viewport => !live.HasPerViewportSettings(viewport)).Strict());

        IO<ObjectHold> CaptureObject(Guid id, Seq<Step<ObjectAttributes>> steps)
            => from live in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
               from copy in Scopes.Acquired(Calls.Of(live.Attributes.Duplicate))
               select new ObjectHold(id, copy, steps);

        Fin<Seq<(Guid Id, bool Prior, bool Wanted)>> Lights()
            => Calls.Each(overrides.LightEnabled.AsIterable().ToSeq(), (entry, index) =>
                from row in Conversions.Present(doc.Lights.Find(entry.Key, ignoreDeleted: true))
                    .Bind(found => Optional(doc.Lights.FindIndex(found)))
                    .ToFin(Fault.Of(RhinoReason.Missing, entry.Key, index))
                select (Id: entry.Key, Prior: row.LightGeometry.IsEnabled, Wanted: entry.Value));

        IO<Unit> Apply(Seq<LayerHold> layers, Seq<ObjectHold> objects, Seq<(Guid Id, bool Prior, bool Wanted)> lights)
            => layers.Filter(static entry => !entry.Steps.IsEmpty).IterM(entry =>
                    Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(entry.Id)), entry.Steps).Map(unit))
                >> objects.Filter(static entry => !entry.Steps.IsEmpty).IterM(entry =>
                    ObjectEdits.Attributes(doc, new ObjectTarget.Ids([entry.Id]), _ => entry.Steps, Some(ObjectModes.Ignored)).Map(unit))
                >> lights.Filter(static entry => entry.Prior != entry.Wanted).IterM(entry => SetLightEnabled(doc, entry.Id, entry.Wanted));
    }

    public static IO<T> Within<T>(RhinoDoc doc, StyleOverride overrides, HoldScope scope, IO<T> body)
        => DocumentHold.Run(doc, scope, Acquire(doc, overrides, scope.Viewports), body);

    private static IO<Unit> Revert(uint serial, Seq<LayerHold> layers, Seq<ObjectHold> objects, Seq<(Guid Id, bool Prior, bool Wanted)> lights) {
        return IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread
            .Bind(live => live.Map(Restore).IfNone(unitIO));

        IO<Unit> Restore(RhinoDoc doc) {
            IO<Unit> restoreLights = Calls.Each(lights.Rev().Map(entry => SetLightEnabled(doc, entry.Id, entry.Prior))).Map(unit);
            IO<Unit> restoreObjects = IO.lift(() => Calls.Each(objects.Rev(), RestoreObject)).Map(unit);
            IO<Unit> restoreLayers = IO.lift(() => Calls.Each(layers.Rev(), (entry, index) => entry.Restore(doc, index))).Map(unit);
            return Calls.Each(Seq(restoreLights, restoreObjects, restoreLayers)).Map(unit);

            Fin<Unit> RestoreObject(ObjectHold entry, int index) => doc.Objects.FindId(entry.Id) switch {
                { } held => Fault.Unless(doc.Objects.ModifyAttributes(held, entry.Snapshot, quiet: true), RhinoReason.Declined, entry.Id, index),
                null => unit,
            };
        }
    }

    private static IO<Unit> SetLightEnabled(RhinoDoc doc, Guid id, bool enabled)
        => IO.lift(() => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true)).Bind(index => Optional(doc.Lights.FindIndex(index)))).Bind(found => found.Match(
            Some: live => live.LightGeometry.IsEnabled == enabled
                ? unitIO
                : use(live.DuplicateLightGeometry).Bind(copy => IO.lift(() => {
                    copy.IsEnabled = enabled;
                    return Fault.Unless(doc.Lights.Modify(id, copy), RhinoReason.Declined, id);
                })).Bracket(),
            None: static () => unitIO)).OnMainThread;

    private sealed record LayerHold(Guid Id, Layer Snapshot, Seq<Step<Layer>> Steps, Seq<Guid> InheritedViewports) {
        internal Fin<Unit> Restore(RhinoDoc doc, int index) => doc.Layers.FindId(Id) switch {
            { IsDeleted: false } held => Applied(doc, held.Index, index),
            _ => unit,
        };

        private Fin<Unit> Applied(RhinoDoc doc, int layer, int index) {
            InheritedViewports.Iter(viewport => Snapshot.DeletePerViewportSettings(viewport));
            return Fault.Unless(doc.Layers.Modify(Snapshot, layer, quiet: true), RhinoReason.Declined, Id, index);
        }
    }

    private sealed record ObjectHold(Guid Id, ObjectAttributes Snapshot, Seq<Step<ObjectAttributes>> Steps);
}
