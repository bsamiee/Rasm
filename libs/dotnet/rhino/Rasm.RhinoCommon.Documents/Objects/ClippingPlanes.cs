using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Styling;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ClipParticipation {
    public sealed record Everything : ClipParticipation;

    public sealed record Only(HashSet<Guid> Objects, HashSet<int> Layers) : ClipParticipation;

    public sealed record Except(HashSet<Guid> Objects, HashSet<int> Layers) : ClipParticipation;

    public static ClipParticipation Of(ClippingPlaneSurface surface) {
        surface.GetClipParticipation(out System.Collections.Generic.IEnumerable<Guid> objects, out System.Collections.Generic.IEnumerable<int> layers, out bool exclusion);
        return (surface.ParticipationListsEnabled, exclusion) switch {
            (false, _) => new Everything(),
            (true, false) => new Only(toHashSet(objects), toHashSet(layers)),
            (true, true) => new Except(toHashSet(objects), toHashSet(layers)),
        };
    }

    public static IO<ClipParticipation> OnlyLayers(RhinoDoc doc, HashSet<Guid> objects, HashSet<Guid> layerIds)
        => ResolveLayerIndices(doc, layerIds).Map<ClipParticipation>(indices => new Only(objects, indices));

    public static IO<ClipParticipation> ExceptLayers(RhinoDoc doc, HashSet<Guid> objects, HashSet<Guid> layerIds)
        => ResolveLayerIndices(doc, layerIds).Map<ClipParticipation>(indices => new Except(objects, indices));

    public IO<HashSet<Guid>> LayerIds(RhinoDoc doc)
        => IO.lift(() => this switch {
            Everything => HashSet<Guid>(),
            Only only => toHashSet(toSeq(only.Layers).Choose(index => Optional(doc.Layers.FindIndex(index)).Filter(static layer => !layer.IsDeleted).Map(static layer => layer.Id))),
            Except except => toHashSet(toSeq(except.Layers).Choose(index => Optional(doc.Layers.FindIndex(index)).Filter(static layer => !layer.IsDeleted).Map(static layer => layer.Id))),
        }).OnMainThread;

    internal void Write(ClippingPlaneSurface surface) {
        Action apply = this switch {
            Everything => surface.ClearClipParticipationLists,
            Only only => () => surface.SetClipParticipation(only.Objects, only.Layers, isExclusionList: false),
            Except except => () => surface.SetClipParticipation(except.Objects, except.Layers, isExclusionList: true),
        };
        apply();
        surface.ParticipationListsEnabled = this is not Everything;
    }

    private static IO<HashSet<int>> ResolveLayerIndices(RhinoDoc doc, HashSet<Guid> layerIds)
        => toSeq(layerIds).MapM(id => Layers.Table.Find(doc, new ComponentRef<Layer>.ById(id)))
            .Map(static layers => toHashSet(layers.Map(static layer => layer.Index)))
            .OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ClippingPlanes {

    // --- [DOCUMENTS]

    public static IO<Guid> Add(
        RhinoDoc doc, Plane plane, Seq<Step<ClippingPlaneSurface>> steps, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from surface in use(() => new ClippingPlaneSurface(plane))
            from staged in Scopes.Retained(surface, EditStage.InPlace<ClippingPlaneSurface>().Apply(surface, steps))
            from added in ObjectEdits.Add(doc, [new GeometryPair(staged, attributes)], history, origin)
            select added[0]).Bracket().OnMainThread;

    public static IO<Guid> Add(
        RhinoDoc doc, Plane plane, (Interval U, Interval V) extents, Seq<Guid> viewports, Seq<Step<ClippingPlaneSurface>> steps = default,
        Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from valid in IO.lift(() => Fault.Unless(
                plane.IsValid && extents.U.IsValid && extents.V.IsValid && extents.U.Length > 0d && extents.V.Length > 0d,
                RhinoReason.Invalid, (plane, extents)))
            let shifted = new Plane(plane.PointAt(extents.U.Min, extents.V.Min), plane.XAxis, plane.YAxis)
            let reference = origin.Exists(static held => held == RowOrigin.Reference)
            let record = history.ValueUnsafe()
            from created in Commits.Commit(doc, nameof(Add),
                GeometryPair.WithAttributes(doc.CreateDefaultAttributes, attributes, style =>
                    IO.lift(() => Conversions.Present(
                            doc.Objects.AddClippingPlane(shifted, extents.U.Length, extents.V.Length, viewports.Distinct(), style, record, reference))
                        .ToFin(Fault.Of(RhinoReason.Declined, nameof(ClippingPlaneSurface))))
                        .Bind(id => steps.IsEmpty
                            ? IO.pure(id)
                            : ObjectEdits.Edit(doc, new ObjectTarget.Ids([id]), _ => steps, Some(ObjectModes.Ignored)).Map(_ => id))),
                new Redraw.Silent()).Map(static committed => committed.Value)
            select created).OnMainThread;

    public static IO<Seq<Guid>> Detach(RhinoDoc doc, Seq<Guid> viewports)
        => IO.lift(() => Calls.Each(viewports, static (id, index) => Conversions.Required(RhinoViewport.FromId(id), index, subject: id)))
            .Bind(found => {
                Seq<RhinoViewport> distinct = toSeq(found.DistinctBy(static viewport => viewport.Id)).Strict();
                return distinct.IsEmpty
                    ? IO.pure(Seq<Guid>())
                    : Commits.Commit(doc, nameof(Detach),
                        IO.lift(() => {
                            Seq<ClippingPlaneObject> planes = toSeq(distinct
                                .SelectMany(viewport => Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(viewport, includeHidden: true)))
                                .DistinctBy(static plane => plane.Id)).Strict();
                            return Calls.Each(planes, (plane, index) => {
                                Seq<RhinoViewport> attached = distinct.Filter(vp => plane.ClippingPlaneGeometry.ViewportIds().Contains(vp.Id)).Strict();
                                if (attached.IsEmpty) return Option<Guid>.None;
                                bool detached = attached.Take(attached.Count - 1).ForAll(vp => plane.RemoveClipViewport(vp, commit: false))
                                    && plane.RemoveClipViewport(attached[^1], commit: true);
                                return Fault.Unless(detached, RhinoReason.Declined, plane.Id, index).Map(_ => Some(plane.Id));
                            }).Map(static rows => rows.Somes().Strict());
                        }),
                        new Redraw.Silent()).Map(static committed => committed.Value);
            })
            .OnMainThread;

    // --- [DYNAMIC_DISPLAY]

    public static IO<bool> DynamicDisplay(RhinoDoc doc, Guid id)
        => IO.lift(() => Native.Value<bool>(id, enabled => DocumentNative.rhino_clipping_dynamic_display_read(
            new rhino_object { document = doc.RuntimeSerialNumber, id = id }, enabled))).OnMainThread;

    public static IO<Unit> SetDynamicDisplay(RhinoDoc doc, Guid id, bool enabled)
        => IO.lift(() => Native.Value<byte>(id, _ => DocumentNative.rhino_clipping_dynamic_display_set(
            new rhino_object { document = doc.RuntimeSerialNumber, id = id }, enabled))).Map(unit).OnMainThread;

    // --- [STEPS]

    public static Step<ClippingPlaneSurface> Participation(ClipParticipation wanted)
        => Step.Set<ClippingPlaneSurface, ClipParticipation>(ClipParticipation.Of, static (surface, participation) => participation.Write(surface), wanted);

    public static Step<ClippingPlaneSurface> SetDepth(Option<double> depth)
        => Step.Set<ClippingPlaneSurface, Option<double>>(static surface => surface.Depth, static (surface, wanted) => {
            wanted.Iter(value => surface.PlaneDepth = value);
            surface.PlaneDepthEnabled = wanted.IsSome;
        }, depth);

    public static Step<ClippingPlaneSurface> DimensionStyle(RhinoDoc doc, ComponentRef<DimensionStyle> style)
        => Step.Write<ClippingPlaneSurface>(surface => DimensionStyles.Table.Find(doc, style)
            .Bind(found => IO.lift(() => { surface.DimensionStyleId = found.Id; })));

    public static Step<ClippingPlaneSurface> DimensionStyle(Option<Guid> id)
        => Step.Set<ClippingPlaneSurface, Guid>(static surface => surface.DimensionStyleId, static (surface, wanted) => surface.DimensionStyleId = wanted, Conversions.Unset(id));

    public static Step<ObjectAttributes> LabelStyle(SectionLabelStyle style) => AttributeSteps.ClippingPlaneLabelStyle(style);

    public static Step<ClippingPlaneSurface> Viewports(Seq<Guid> viewports) {
        HashSet<Guid> wanted = toHashSet(viewports);
        return Step.Of<ClippingPlaneSurface>(surface => {
            HashSet<Guid> held = toHashSet(surface.ViewportIds());
            return (held - wanted).ForAll(surface.RemoveClipViewportId) && (wanted - held).ForAll(surface.AddClipViewportId);
        }) with { Holds = Some<Func<ClippingPlaneSurface, bool>>(surface => toHashSet(surface.ViewportIds()) == wanted) };
    }

    // --- [FILLS]

    public static IO<Seq<(Guid Object, Seq<Brep> Fills)>> Fills(RhinoDoc doc, ObjectTarget planes, bool unclippedFills = false)
        => TypedPlanes(doc, planes).Bind(typed => Filled(doc, typed, unclippedFills))
            .Map(static rows => rows.Map(static row => (row.Owner.Id, row.Fills)).Strict()).OnMainThread;

    public static IO<Seq<(Guid Object, Seq<Brep> Fills, ResolvedStyle Style)>> FillsStyled(
        RhinoDoc doc, ObjectTarget planes, Option<Guid> viewport = default, bool unclippedFills = false)
        => (from typed in TypedPlanes(doc, planes)
            from fills in Filled(doc, typed, unclippedFills)
            let tolerance = doc.ModelAbsoluteTolerance
            from styled in fills.MapM(row => Styled(doc, row.Owner, row.Fills, typed, viewport, tolerance))
            select styled.Bind(identity).Strict()).OnMainThread;

    private static IO<Seq<(RhinoObject Owner, Seq<Brep> Fills)>> Filled(RhinoDoc doc, Seq<ClippingPlaneObject> planes, bool unclipped) {
        return CandidateObjects(doc, planes, unclipped).Bind(objects => objects.MapM(Fill))
            .Map(static rows => rows.Filter(static row => !row.Fills.IsEmpty).Strict()).OnMainThread;

        IO<(RhinoObject Owner, Seq<Brep> Fills)> Fill(RhinoObject owner)
            => Scopes.Acquired(Calls.Many(() => RhinoObject.GetFillSurfaces(owner, planes, unclipped) ?? [], minimum: 0)).Map(fills => (owner, fills));
    }

    private static IO<Seq<(Guid Object, Seq<Brep> Fills, ResolvedStyle Style)>> Styled(
        RhinoDoc doc, RhinoObject owner, Seq<Brep> fills, Seq<ClippingPlaneObject> planes, Option<Guid> viewport, double tolerance) {
        Seq<ClippingPlaneObject> participating = planes.Filter(plane => !plane.ClippingPlaneGeometry.ParticipationListsEnabled || plane.ObjectParticipates(owner.Id)).Strict();
        return toSeq(fills.GroupBy(fill => participating.Find(plane => Contains(plane.ClippingPlaneGeometry, fill)))).MapM(group =>
            ResolvedStyles.Of(doc, owner, viewport, group.Key).Map(style => (owner.Id, toSeq(group).Strict(), style)));

        bool Contains(ClippingPlaneSurface clipper, Brep fill) {
            BoundingBox cut = fill.GetBoundingBox(clipper.Plane);
            double offset = 0.5d * (cut.Min.Z + cut.Max.Z);
            return cut.IsValid && cut.Max.Z - cut.Min.Z <= tolerance && (double.Abs(offset) <= tolerance
                || clipper.PlaneDepthEnabled && double.Abs(double.Abs(offset) - clipper.PlaneDepth) <= tolerance);
        }
    }

    private static IO<Seq<ClippingPlaneObject>> TypedPlanes(RhinoDoc doc, ObjectTarget planes)
        => planes.In(doc).Bind(found => IO.lift(() => Calls.Each(found, static (held, index) => held switch {
            ClippingPlaneObject plane => Fin.Succ(plane),
            _ => Fault.Of(RhinoReason.Mismatched, (held.Id, held.ObjectType), index),
        })));

    private static IO<Seq<RhinoObject>> CandidateObjects(RhinoDoc doc, Seq<ClippingPlaneObject> typed, bool unclippedFills)
        => IO.lift(() => {
            if (typed.IsEmpty) return Seq<RhinoObject>();
            bool everything = typed.Exists(static plane => !plane.ClippingPlaneGeometry.ParticipationListsEnabled);
            Seq<Plane> equations = typed.Map(static plane => plane.ClippingPlaneGeometry.Plane).Strict();
            return Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                NormalObjects = true,
                LockedObjects = true,
                ReferenceObjects = true,
            }))
                .Filter(held => held is not ClippingPlaneObject
                    && (everything || typed.Exists(plane => plane.ObjectParticipates(held.Id)))
                    && (unclippedFills || held.Geometry.GetBoundingBox(accurate: false) is not { IsValid: true } box || (
                        Conversions.Rows(box.GetCorners()) is var corners
                        && (corners.IsEmpty || equations.Exists(plane => {
                            (double lower, double upper) = corners.Map(plane.DistanceTo).Fold(
                                (Lower: double.PositiveInfinity, Upper: double.NegativeInfinity),
                                static (span, distance) => (Math.Min(span.Lower, distance), Math.Max(span.Upper, distance)));
                            return lower <= RhinoMath.SqrtEpsilon && upper >= -RhinoMath.SqrtEpsilon;
                        })))))
                .Strict();
        });

    // --- [FACTS]

    extension(ClippingPlaneSurface surface) {
        public Option<double> Depth => Conversions.Present(surface.PlaneDepthEnabled, surface.PlaneDepth);
    }
}
