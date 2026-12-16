using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ClipParticipation {
    public sealed record Everything : ClipParticipation;

    public sealed record Only(LanguageExt.HashSet<Guid> Objects, LanguageExt.HashSet<int> Layers) : ClipParticipation;

    public sealed record Except(LanguageExt.HashSet<Guid> Objects, LanguageExt.HashSet<int> Layers) : ClipParticipation;

    public static ClipParticipation Of(ClippingPlaneSurface surface) {
        surface.GetClipParticipation(out IEnumerable<Guid> objects, out IEnumerable<int> layers, out bool exclusion);
        return (surface.ParticipationListsEnabled, exclusion) switch {
            (false, _) => new Everything(),
            (true, false) => new Only(toHashSet(objects), toHashSet(layers)),
            (true, true) => new Except(toHashSet(objects), toHashSet(layers)),
        };
    }

    internal void Write(ClippingPlaneSurface surface)
        => (this switch {
            Everything => new Action(surface.ClearClipParticipationLists),
            Only only => () => surface.SetClipParticipation(only.Objects, only.Layers, isExclusionList: false),
            Except except => () => surface.SetClipParticipation(except.Objects, except.Layers, isExclusionList: true),
        } + (() => surface.ParticipationListsEnabled = this is not Everything))();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ClippingPlanes {

    // --- [DOCUMENTS]

    public static IO<Guid> Add(
        RhinoDoc doc, Plane plane, Seq<Step<ClippingPlaneSurface>> steps, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => (from surface in use(() => new ClippingPlaneSurface(plane))
            from staged in EditStage.InPlace<ClippingPlaneSurface>().Apply(surface, steps)
            from id in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.AddClippingPlaneSurface(staged, attributes.ValueUnsafe(), history.ValueUnsafe(), reference: false))))
            select id).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Detach(RhinoDoc doc, Seq<Guid> viewports)
        => IO.lift(() => Products.Each(viewports, static (id, index) => Conversions.Required(RhinoViewport.FromId(id), index, subject: id)))
            .Bind(found => ObjectEdits.Edit(
                doc,
                new ObjectTarget.Lookup(objects => found.Bind(viewport => Conversions.Rows(objects.FindClippingPlanesForViewport(viewport, includeHidden: true)))
                    .DistinctBy(static plane => plane.Id)),
                plane => plane switch {
                    ClippingPlaneObject clipping => viewports.Filter(toHashSet(clipping.ClippingPlaneGeometry.ViewportIds()).Contains)
                        .Map(static id => Step.Of<ClippingPlaneSurface>(surface => surface.RemoveClipViewportId(id))),
                    _ => [],
                },
                Some(ObjectModes.Ignored)))
            .OnMainThread;

    // --- [STEPS]

    public static Step<ClippingPlaneSurface> Participation(ClipParticipation wanted)
        => Step.Set<ClippingPlaneSurface, ClipParticipation>(ClipParticipation.Of, static (surface, participation) => participation.Write(surface), wanted);

    // --- [FILLS]

    public static IO<Seq<(Guid Object, Seq<Brep> Fills)>> Fills(RhinoDoc doc, ObjectTarget planes, bool unclippedFills)
        => (from found in planes.In(doc)
            from typed in IO.lift(() => Products.Each(found, static (held, index) => held switch {
                ClippingPlaneObject plane => Fin.Succ(plane),
                _ => Fault.Of(RhinoReason.Mismatched, (held.Id, held.ObjectType), index),
            }))
            let everything = typed.Exists(static plane => !plane.ClippingPlaneGeometry.ParticipationListsEnabled)
            from objects in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = false, LockedObjects = true, ReferenceObjects = true }))
                .Filter(held => held is not ClippingPlaneObject && (everything || typed.Exists(plane => plane.ObjectParticipates(held.Id))))
                .Strict())
            from rows in objects.MapM(held => Products.Acquired(Products.Many(() => RhinoObject.GetFillSurfaces(held, typed, unclippedFills) ?? [], required: false))
                .Map(fills => (Object: held.Id, Fills: fills)))
            select rows.Filter(static row => !row.Fills.IsEmpty).Strict()).OnMainThread;

    // --- [FACTS]

    extension(ClippingPlaneSurface surface) {
        public Option<double> Depth => Conversions.Present(surface.PlaneDepthEnabled, surface.PlaneDepth);
    }
}
