using System.Collections.Generic;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ClipParticipation {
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
        => Switch(
            surface,
            everything: static (target, _) => target.ClearClipParticipationLists(),
            only: static (target, only) => target.SetClipParticipation(only.Objects, only.Layers, isExclusionList: false),
            except: static (target, except) => target.SetClipParticipation(except.Objects, except.Layers, isExclusionList: true));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ClippingPlanes {

    // --- [DOCUMENTS]

    public static IO<Guid> Add(RhinoDoc doc, Plane plane, Seq<Step<ClippingPlaneSurface>> steps, Option<ObjectAttributes> attributes, Option<HistoryRecord> history)
        => (from surface in use(() => new ClippingPlaneSurface(plane))
            from staged in Edits.Apply(Stage.InPlace<ClippingPlaneSurface>(), surface, steps)
            from id in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.AddClippingPlaneSurface(staged, attributes.ValueUnsafe(), history.ValueUnsafe(), reference: false))))
            select id).Bracket();

    public static IO<Seq<Guid>> Detach(RhinoDoc doc, Seq<RhinoViewport> viewports)
        => IO.lift(() => toSeq(viewports.Bind(viewport => Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(viewport, includeHidden: true))).DistinctBy(static plane => plane.Id)).Strict())
            .Bind(planes => RhinoObjects.Edit<ClippingPlaneObject, ClippingPlaneSurface>(doc, planes, ObjectModes.Ignored, plane => viewports.Map(static viewport => viewport.Id)
                .Filter(toHashSet(plane.ClippingPlaneGeometry.ViewportIds()).Contains).Map(static id => Step.Of<ClippingPlaneSurface>(surface => surface.RemoveClipViewportId(id)))));

    // --- [STEPS]

    public static Step<ClippingPlaneSurface> Participation(ClipParticipation wanted)
        => Step.Set<ClippingPlaneSurface, ClipParticipation>(
            ClipParticipation.Of,
            static (surface, participation) => {
                participation.Write(surface);
                surface.ParticipationListsEnabled = participation is not ClipParticipation.Everything;
            },
            wanted);

    // --- [FILLS]

    public static IO<Seq<(Guid Object, Seq<Brep> Fills)>> Fills(RhinoDoc doc, Seq<ClippingPlaneObject> planes, bool unclippedFills)
        => IO.lift(() => planes.Exists(static plane => !plane.ClippingPlaneGeometry.ParticipationListsEnabled)
                ? (Func<RhinoObject, bool>)(static _ => true)
                : found => planes.Exists(plane => plane.ObjectParticipates(found.Id)))
            .Bind(participates => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = false, LockedObjects = true, ReferenceObjects = true }))
                .Filter(found => found is not ClippingPlaneObject && participates(found)).Strict()))
            .Bind(objects => objects.MapM(found => Products.Acquired(Products.Many(() => RhinoObject.GetFillSurfaces(found, planes, unclippedFills) ?? [], required: false))
                .Map(fills => (Object: found.Id, Fills: fills))))
            .Map(static rows => rows.Filter(static row => !row.Fills.IsEmpty).Strict());

    // --- [FACTS]

    extension(ClippingPlaneSurface surface) {
        public Option<double> Depth => Conversions.Present(surface.PlaneDepthEnabled, surface.PlaneDepth);
    }
}
