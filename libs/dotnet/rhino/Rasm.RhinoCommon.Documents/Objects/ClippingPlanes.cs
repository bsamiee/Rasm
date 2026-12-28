using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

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
        => toSeq(layerIds).MapM(id => Layers.Table.Find(doc, id))
            .Map(static layers => toHashSet(layers.Map(static layer => layer.Index)))
            .OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ClippingPlanes {

    // --- [DOCUMENTS]

    public static IO<Guid> Add(
        RhinoDoc doc, Plane plane, Seq<Step<ClippingPlaneSurface>> steps, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, bool reference = false)
        => (from surface in use(() => new ClippingPlaneSurface(plane))
            from staged in Scopes.Retained(surface, EditStage.InPlace<ClippingPlaneSurface>().Apply(surface, steps))
            from added in ObjectEdits.Add(doc, [new GeometryPair(staged, attributes)], history, reference)
            select added[0]).Bracket().OnMainThread;

    public static IO<Guid> Add(
        RhinoDoc doc, Plane plane, (Interval U, Interval V) extents, Seq<Guid> viewports, Seq<Step<ClippingPlaneSurface>> steps = default,
        Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default, bool reference = false)
        => (from valid in IO.lift(() => Fault.Unless(
                plane.IsValid && extents.U.IsValid && extents.V.IsValid && extents.U.Length > 0d && extents.V.Length > 0d,
                RhinoReason.Invalid, (plane, extents)))
            let shifted = new Plane(plane.PointAt(extents.U.Min, extents.V.Min), plane.XAxis, plane.YAxis)
            let record = history.ValueUnsafe()
            from created in Commits.Write(doc,
                GeometryPair.WithAttributes(doc.CreateDefaultAttributes, attributes, style =>
                    IO.lift(() => Conversions.Present(
                            doc.Objects.AddClippingPlane(shifted, extents.U.Length, extents.V.Length, viewports.Distinct(), style, record, reference))
                        .ToFin(Fault.Of(RhinoReason.Declined, nameof(ClippingPlaneSurface))))
                        .Bind(id => steps.IsEmpty
                            ? IO.pure(id)
                            : ObjectEdits.Edit(doc, new ObjectTarget.Ids([id]), _ => steps, Some(ObjectModes.Ignored)).Map(_ => id))))
            select created).OnMainThread;

    public static IO<Seq<Guid>> Detach(RhinoDoc doc, Seq<Guid> viewports)
        => IO.lift(() => Calls.Each(viewports, static (id, index) => Conversions.Required(RhinoViewport.FromId(id), index, subject: id)))
            .Bind(found => {
                Seq<RhinoViewport> distinct = toSeq(found.DistinctBy(static viewport => viewport.Id)).Strict();
                HashSet<Guid> ids = toHashSet(distinct.Map(static viewport => viewport.Id));
                return ObjectEdits.Edit(
                    doc,
                    new ObjectTarget.Lookup(objects => distinct.SelectMany(viewport => Conversions.Rows(objects.FindClippingPlanesForViewport(viewport, includeHidden: true)))
                        .DistinctBy(static plane => plane.Id)),
                    plane => plane switch {
                        ClippingPlaneObject clipping => toSeq(clipping.ClippingPlaneGeometry.ViewportIds()).Filter(ids.Contains)
                            .Map(static id => Step.Of<ClippingPlaneSurface>(surface => surface.RemoveClipViewportId(id))),
                        _ => [],
                    },
                    Some(ObjectModes.Ignored));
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

    extension(ClippingPlaneSurface surface) {
        public Option<double> Depth => Conversions.Present(surface.PlaneDepthEnabled, surface.PlaneDepth);
    }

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

    public static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills)>> Fills(RhinoDoc doc, ObjectTarget planes, bool unclippedFills = false)
        => (from scope in IO.env
            from cutters in planes.In(doc).Bind(found => IO.lift(() => Calls.Each(found, static (held, index) => held switch {
                ClippingPlaneObject plane => Fin.Succ(plane),
                _ => Fault.Of(RhinoReason.Mismatched, (held.Id, held.ObjectType), index),
            })))
            from owners in cutters.IsEmpty ? IO.pure(Seq<RhinoObject>()) : IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                NormalObjects = true,
                LockedObjects = true,
                ReferenceObjects = true,
                ObjectTypeFilter = ObjectType.Brep | ObjectType.Surface | ObjectType.Extrusion | ObjectType.SubD | ObjectType.Mesh | ObjectType.InstanceReference,
            })))
            from pieces in Instances.Placed(owners, static piece => piece.Object.Visible ? BlockEntry.Open : BlockEntry.Skip)
            let tolerance = doc.ModelAbsoluteTolerance
            from cuts in pieces.MapM(piece => Cut(piece, cutters, tolerance, unclippedFills, scope.Token))
            select cuts.Flatten().Strict()).OnMainThread;

    public static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills, ResolvedStyle Style)>> FillsStyled(
        RhinoDoc doc, ObjectTarget planes, Option<Guid> viewport = default, bool unclippedFills = false)
        => Fills(doc, planes, unclippedFills)
            .Bind(rows => rows.MapM(row => ResolvedStyle.Of(doc, row.Piece, viewport, row.Plane).Map(style => (row.Piece, row.Plane, row.Fills, Style: style)))).OnMainThread;

    private static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills)>> Cut(
        PlacedObject piece, Seq<ClippingPlaneObject> planes, double tolerance, bool unclipped, CancellationToken cancellation) {
        GeometryBase shape = piece.Object.Geometry;
        BoundingBox bounds = shape is Brep or Extrusion or SubD or Mesh ? shape.GetBoundingBox(piece.Placement) : BoundingBox.Unset;
        Seq<Point3d> corners = bounds.IsValid ? toSeq(bounds.GetCorners()) : [];
        Seq<(ClippingPlaneObject Clipper, Seq<Plane> Faces)> cutters = planes
            .Filter(plane => !plane.ClippingPlaneGeometry.ParticipationListsEnabled || plane.ObjectParticipates(piece.Owner.Id))
            .Map(static plane => (plane, Faces(plane.ClippingPlaneGeometry))).Strict();
        Seq<Plane> bounding = unclipped ? [] : cutters.Bind(static cutter => cutter.Faces).Strict();
        return cutters.MapM(cutter => cutter.Faces
                .Filter(face => corners.Exists(at => face.DistanceTo(at) <= tolerance) && corners.Exists(at => face.DistanceTo(at) >= -tolerance))
                .MapM(face => Filled(face).Bind(fills => bounding.FoldM(fills, (kept, other) => kept.MapM(fill => Shown(fill, other)).Map(static parts => parts.Flatten().Strict()))))
                .Map(fills => (Piece: piece, Plane: cutter.Clipper, Fills: fills.Flatten().Strict())))
            .Map(static cuts => cuts.Filter(static cut => !cut.Fills.IsEmpty).Strict());

        static Seq<Plane> Faces(ClippingPlaneSurface surface) {
            Plane plane = surface.Plane;
            return plane.Cons(surface.Depth.Filter(static depth => depth > 0d).Map(depth => new Plane(plane.Origin + depth * plane.ZAxis, plane.YAxis, plane.XAxis)).ToSeq());
        }

        IO<Seq<Brep>> Filled(Plane plane)
            => Scopes.Acquired(IO.lift(() => Intersection.GeometryPlane(shape, plane, tolerance, joinCurves: true, pointCloudAsPoints: false, includeHiddenObjects: false,
                    piece.Object.Document, piece.Placement, cache: null, cancellation, out Curve[] curves, out Point3d[] _) || curves is not null ? Conversions.Rows(curves) : []))
                .Map(static curves => curves.Filter(static curve => curve.IsClosed).Strict())
                .Bind(loops => loops.IsEmpty ? IO.pure(Seq<Brep>()) : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance) ?? [], minimum: 0)));

        IO<Seq<Brep>> Shown(Brep fill, Plane plane)
            => fill.GetBoundingBox(plane) switch {
                { Min.Z: var low } when low >= -tolerance => IO.pure(Seq(fill)),
                { Max.Z: var high } when high <= tolerance => IO.pure(Seq<Brep>()),
                _ => Scopes.Acquired(Calls.Many(() => fill.Trim(new Plane(plane.Origin, plane.YAxis, plane.XAxis), tolerance), minimum: 0)),
            };
    }
}
