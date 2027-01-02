using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ClipParticipation {
    public sealed record Everything : ClipParticipation;
    public sealed record Only(HashSet<Guid> Objects, HashSet<int> Layers) : ClipParticipation;
    public sealed record Except(HashSet<Guid> Objects, HashSet<int> Layers) : ClipParticipation;

    private Option<(HashSet<Guid> Objects, HashSet<int> Layers, bool Excluded)> Listed
        => this switch {
            Everything => None,
            Only only => Some((only.Objects, only.Layers, Excluded: false)),
            Except except => Some((except.Objects, except.Layers, Excluded: true)),
        };

    public static ClipParticipation Of(ClippingPlaneSurface surface) {
        if (!surface.ParticipationListsEnabled) return new Everything();
        surface.GetClipParticipation(out System.Collections.Generic.IEnumerable<Guid> objects, out System.Collections.Generic.IEnumerable<int> layers, out bool exclusion);
        return Of(toHashSet(objects), toHashSet(layers), exclusion);
    }

    public static IO<ClipParticipation> OfLayers(RhinoDoc doc, HashSet<Guid> objects, HashSet<Guid> layerIds, bool excluded = false)
        => toSeq(layerIds).MapM(id => Layers.Table.Find(doc, id)).Map(rows => Of(objects, toHashSet(rows.Map(static layer => layer.Index)), excluded)).OnMainThread;

    public IO<HashSet<Guid>> LayerIds(RhinoDoc doc)
        => IO.lift(() => toHashSet(Listed.ToSeq().Bind(static held => toSeq(held.Layers))
            .Choose(index => Optional(doc.Layers.FindIndex(index)).Filter(static layer => !layer.IsDeleted).Map(static layer => layer.Id)))).OnMainThread;

    internal Option<ClipParticipation> Moved(FrozenSet<int> sources, int target)
        => Listed.Filter(held => held.Layers.Exists(sources.Contains)).Map(held => Of(held.Objects, held.Layers.Filter(layer => !sources.Contains(layer)).TryAdd(target), held.Excluded));

    internal void Write(ClippingPlaneSurface surface) {
        _ = Listed.Match(Some: held => surface.SetClipParticipation(held.Objects, held.Layers, held.Excluded), None: surface.ClearClipParticipationLists);
        surface.ParticipationListsEnabled = Listed.IsSome;
    }

    internal static ClipParticipation Of(HashSet<Guid> objects, HashSet<int> layers, bool excluded) => excluded ? new Except(objects, layers) : new Only(objects, layers);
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

    public static IO<Seq<Guid>> Detach(RhinoDoc doc, Seq<Guid> viewports)
        => IO.lift(() => {
            Func<Guid, Option<(Guid Id, ClippingPlaneObject[] Planes)>> read = memoUnsafe((Guid id) => Views.Viewports.Read(doc, id, row =>
                Some((row.Id, Planes: doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true)))));
            return Calls.Each(viewports, (id, index) => Conversions.Required(read(id), index, id));
        })
            .Bind(found => {
                HashSet<Guid> ids = toHashSet(found.Map(static row => row.Id));
                return ObjectEdits.Edit(
                    doc,
                    new ObjectTarget.Lookup(_ => found.SelectMany(static row => Conversions.Rows(row.Planes)).DistinctBy(static plane => plane.Id)),
                    plane => plane switch {
                        ClippingPlaneObject clipping => toSeq(clipping.ClippingPlaneGeometry.ViewportIds()).Filter(ids.Contains)
                            .Map(static id => Step.Of<ClippingPlaneSurface>(surface => surface.RemoveClipViewportId(id))),
                        _ => [],
                    },
                    Some(ObjectModes.Ignored));
            })
            .OnMainThread;

    public static IO<bool> DynamicDisplay(RhinoDoc doc, Guid id, Option<bool> enabled = default)
        => IO.lift(() => Native.Value<bool>(id, held => Native.Sent(enabled, stated => NativeMethods.rhino_clipping_dynamic_display_set(Native.Address(doc, id), stated, held)))).OnMainThread;

    // --- [STEPS]

    extension(ClippingPlaneSurface surface) {
        public Option<double> Depth => Conversions.Present(surface.PlaneDepthEnabled, surface.PlaneDepth);
    }

    public static Step<ClippingPlaneSurface> SetExtents(Interval u, Interval v) {
        return Step.Write<ClippingPlaneSurface>(surface => IO.lift(() => {
            surface.SetExtents(0, u, syncDomain: true);
            surface.SetExtents(1, v, syncDomain: true);
            return Fault.Unless(Sized(surface), RhinoReason.Declined, (u, v));
        })) with { Holds = Sized };

        bool Sized(ClippingPlaneSurface surface) => (surface.GetExtents(0), surface.GetExtents(1)) == (u, v);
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

    public static Step<ClippingPlaneSurface> Viewports(Seq<Guid> viewports) {
        HashSet<Guid> wanted = toHashSet(viewports);
        return Step.Of<ClippingPlaneSurface>(surface => {
            HashSet<Guid> held = toHashSet(surface.ViewportIds());
            return (held - wanted).ForAll(surface.RemoveClipViewportId) && (wanted - held).ForAll(surface.AddClipViewportId);
        }) with { Holds = surface => toHashSet(surface.ViewportIds()) == wanted };
    }

    // --- [FILLS]

    public static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills)>> Fills(RhinoDoc doc, ObjectTarget planes, bool unclippedFills = false)
        => IO.env.Bind(scope => (
            from selected in planes.In<ClippingPlaneObject>(doc)
            let cutters = selected.Map(static plane => (Clipper: plane, Faces: Faces(plane.ClippingPlaneGeometry), Participation: ClipParticipation.Of(plane.ClippingPlaneGeometry))).Strict()
            from owners in cutters.IsEmpty ? IO.pure(Seq<RhinoObject>()) : ObjectTarget.All.Shaped.In(doc)
            from pieces in Instances.Placed(owners, static piece => piece.Object.Visible ? BlockEntry.Open : BlockEntry.None)
            from cache in use(static () => new PlaneIntersectionCache())
            let tolerance = doc.ModelAbsoluteTolerance
            from cuts in pieces.MapM(piece => Cut(piece, cutters, tolerance, unclippedFills, cache, scope).Bracket())
            select cuts.Flatten().Strict()).Bracket()).OnMainThread;

    public static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills, ResolvedStyle Style)>> FillsStyled(
        RhinoDoc doc, ObjectTarget planes, Option<Guid> viewport = default, bool unclippedFills = false)
        => Fills(doc, planes, unclippedFills)
            .Bind(rows => rows.MapM(row => ResolvedStyle.Of(doc, row.Piece, viewport, row.Plane).Map(style => (row.Piece, row.Plane, row.Fills, Style: style)))).OnMainThread;

    private static Seq<Plane> Faces(ClippingPlaneSurface surface) {
        Plane plane = surface.Plane;
        return plane.Cons(surface.Depth.Filter(static depth => depth > 0d).Map(depth => new Plane(plane.Origin + depth * plane.ZAxis, plane.YAxis, plane.XAxis)).ToSeq());
    }

    private static IO<Seq<(PlacedObject Piece, ClippingPlaneObject Plane, Seq<Brep> Fills)>> Cut(
        PlacedObject piece, Seq<(ClippingPlaneObject Clipper, Seq<Plane> Faces, ClipParticipation Participation)> planes, double tolerance, bool unclipped, PlaneIntersectionCache cache, EnvIO scope) {
        GeometryBase shape = piece.Object.Geometry;
        BoundingBox bounds = shape is Brep or Extrusion or Surface or SubD or Mesh ? shape.GetBoundingBox(piece.Placement) : BoundingBox.Unset;
        Seq<Guid> path = piece.Path;
        Seq<(ClippingPlaneObject Clipper, Seq<Plane> Faces, ClipParticipation Participation)> cutters = planes.Filter(row => row.Participation switch {
            ClipParticipation.Everything => true,
            ClipParticipation.Only => path.Exists(row.Clipper.ObjectParticipates),
            ClipParticipation.Except => path.ForAll(row.Clipper.ObjectParticipates),
        }).Strict();
        Seq<Plane> bounding = unclipped ? [] : cutters.Bind(static cutter => cutter.Faces).Strict();
        Atom<FrozenSet<Brep>> visible = Atom(FrozenSet<Brep>.Empty);
        Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)> intersect =
            Section.IntersectionOf(shape, piece.Placement, tolerance, join: true, pointCloudAsPoints: false, piece.Object.Document, cache, scope.Token);
        return cutters.MapM(cutter => cutter.Faces
                .Filter(face => bounds.IsValid && face.DistanceTo(bounds, out double low, out double high) && low <= tolerance && high >= -tolerance)
                .MapM(face => Section.Cut(intersect, face, piece.Object.Id, scope.Token)
                    .Map(static section => section.Curves.Filter(static curve => curve.IsClosed).Strict())
                    .Bind(loops => loops.IsEmpty ? IO.pure(Seq<Brep>()) : Held(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance))))
                    .Bind(fills => bounding.FoldM(fills, (kept, other) => kept.MapM(fill => Shown(fill, other)).Map(static parts => parts.Flatten().Strict()))))
                .Map(fills => (Piece: piece, Plane: cutter.Clipper, Fills: fills.Flatten().Strict())))
            .Map(static cuts => cuts.Filter(static cut => !cut.Fills.IsEmpty).Strict())
            .Bind(cuts => cuts.IsEmpty ? IO.pure(cuts) : Scopes.Acquired(IO.pure(cuts.Bind(static cut => cut.Fills).Strict())).Scoped(Some(scope))
                .Bind(fills => visible.SwapIO(_ => fills.ToFrozenSet<Brep>(System.Collections.Generic.ReferenceEqualityComparer.Instance))).Map(_ => cuts).Uninterrupted);

        IO<Seq<Brep>> Held(IO<Seq<Brep>> make)
            => Scopes.Acquired(make, rows => IO.lift(() => Calls.Disposed(rows.Filter(row => !visible.Value.Contains(row)))));

        IO<Seq<Brep>> Shown(Brep fill, Plane plane)
            => fill.GetBoundingBox(plane) switch {
                { Min.Z: var low } when low >= -tolerance => IO.pure(Seq(fill)),
                { Max.Z: var high } when high <= tolerance => IO.pure(Seq<Brep>()),
                _ => Held(Calls.Many(() => fill.Trim(new Plane(plane.Origin, plane.YAxis, plane.XAxis), tolerance), minimum: 0)),
            };
    }
}
