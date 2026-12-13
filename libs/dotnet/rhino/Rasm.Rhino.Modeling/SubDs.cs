using System.Drawing;
using System.Runtime.Versioning;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ChainSeed {
    public sealed record Sorted(Seq<uint> Edges) : ChainSeed;

    public sealed record Grown(uint Edge, ChainDirection Direction, SubDChainType Type) : ChainSeed;
}

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed, Option<NurbsCurve> Curve, Option<NurbsCurve> LoftCurve);

public enum SubDSymmetryCoordinates { Object = 0, World = 1 }

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SubDSymmetry {
    public sealed record Reflection(Plane Mirror) : SubDSymmetry;

    public sealed record Rotation(Line Axis, uint Count) : SubDSymmetry;

    public sealed record ReflectionAndRotation(Plane Mirror, Line Axis, uint Count) : SubDSymmetry;

    public SubDSymmetryCoordinates Coordinates { get; init; }

    internal rasm_rhino_subd_symmetry Lowered => Switch(
        reflection: static p => new rasm_rhino_subd_symmetry { kind = rasm_rhino_subd_symmetry_kind.reflect, mirror = p.Mirror },
        rotation: static r => new rasm_rhino_subd_symmetry { kind = rasm_rhino_subd_symmetry_kind.rotate, axis = r.Axis, rotations = r.Count },
        reflectionAndRotation: static both => new rasm_rhino_subd_symmetry {
            kind = rasm_rhino_subd_symmetry_kind.reflect_and_rotate, mirror = both.Mirror, axis = both.Axis, rotations = both.Count,
        }) with { world = Coordinates is SubDSymmetryCoordinates.World };
}

public enum SubDPatchSize { Unset = 0, Large = 1, Medium = 2, Small = 3, Unprocessed = 4 }

public sealed record SubDLimitPatch(uint Face, Seq<ushort> SubdivisionPath, NurbsSurface Surface);

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SubDStrip {
    public sealed record Single(Seq<uint> Edges, double Offset) : SubDStrip;

    public sealed record Double(Seq<uint> Edges, double Offset) : SubDStrip;

    public sealed record Left(SubDChain Chain, double Offset) : SubDStrip;

    public sealed record Right(SubDChain Chain, double Offset) : SubDStrip;

    public sealed record Tapered(SubDChain Chain, double Start, double End) : SubDStrip;

    internal (byte Style, Interval Offsets, bool Variable, Seq<(uint Edge, bool Reversed)> Edges) Lowered => Switch(
        single: static value => ((byte)1, new Interval(value.Offset, value.Offset), false, value.Edges.Map(static id => (id, false))),
        @double: static value => ((byte)2, new Interval(value.Offset, value.Offset), false, value.Edges.Map(static id => (id, false))),
        left: static value => ((byte)3, new Interval(value.Offset, value.Offset), false, value.Chain.Edges),
        right: static value => ((byte)4, new Interval(value.Offset, value.Offset), false, value.Chain.Edges),
        tapered: static value => ((byte)1, new Interval(value.Start, value.End), true, value.Chain.Edges));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SubDEdit {
    public sealed record Patch(Seq<uint> Edges, SubDPatchStyle Style, SubDEdgeTag Tag) : SubDEdit;

    public sealed record Bridge(SubDChain From, SubDChain To, SubDEdgeTag Tag) : SubDEdit;

    public sealed record Extrude(Seq<ComponentIndex> Components, Transform By, bool BoundaryEdges, bool PermitNonManifold = false) : SubDEdit;

    public sealed record Expand(SubDStrip Strip, Option<Color> FaceColor = default) : SubDEdit;

    public sealed record Weld(SubDChain Kept, SubDChain Dropped, double Location, SubDEdgeTag Tag) : SubDEdit;

    public sealed record Separate(Seq<uint> Edges) : SubDEdit;

    public sealed record Merge(double Distance, double Aspect, double Angle, bool Boundaries = true, bool CreaseEdges = true, bool SmoothEdges = true) : SubDEdit;

    public sealed record SplitEdge(uint Edge, Option<Point3d> At = default) : SubDEdit;

    public sealed record SpinEdge(uint Edge, bool Clockwise) : SubDEdit;

    public sealed record SplitFace(uint Face, uint FromCorner, uint ToCorner) : SubDEdit;

    public sealed record Symmetric(SubDSymmetry Symmetry) : SubDEdit;

    public sealed record FollowSymmetry(Seq<uint> Moved, bool PermitTopologyChange) : SubDEdit;

    [SupportedOSPlatform("macos")]
    public Step<SubD> Apply => Step.Derived<SubD>(staged => RunStaged(staged).Map(_ => staged));

    [SupportedOSPlatform("macos")]
    public IO<(SubD Geometry, Seq<ComponentIndex> Added)> Run(SubD source) => Edits.Apply(source, RunStaged);

    [SupportedOSPlatform("macos")]
    internal unsafe IO<Seq<ComponentIndex>> RunStaged(SubD staged) =>
        Native.WithGeometry([staged], () => {
            (rasm_rhino_subd_edit_kind kind, rasm_rhino_subd_edit_parameters options, Seq<rasm_rhino_subd_component> components) = Lowered;
            using SimpleArrayInt added = new();
            fixed (rasm_rhino_subd_component* first = components.AsSpan()) {
                rasm_rhino_subd_edit edit = new() { kind = kind, parameters = options, components = first, count = (nuint)components.Count };
                rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_subd_edit((void*)Interop.NativeGeometryNonConstPointer(staged), &edit, (void*)added.NonConstPointer());
                return status.ToFin(this, unit).Map(_ => toSeq(added.ToArray().Chunk(2).Select(static row => new ComponentIndex((ComponentIndexType)row[0], row[1]))).Strict());
            }
        });

    private (rasm_rhino_subd_edit_kind Kind, rasm_rhino_subd_edit_parameters Options, Seq<rasm_rhino_subd_component> Components) Lowered =>
        Switch<(rasm_rhino_subd_edit_kind, rasm_rhino_subd_edit_parameters, Seq<rasm_rhino_subd_component>)>(
            patch: static p => (rasm_rhino_subd_edit_kind.patch, new() { patch = new() { style = (byte)p.Style, edge_tag = (byte)p.Tag } }, EdgeRows(p.Edges)),
            bridge: static b => (rasm_rhino_subd_edit_kind.bridge, Join(b.From, 0d, b.Tag), EdgeRows(b.From.Edges + b.To.Edges)),
            extrude: static e => (rasm_rhino_subd_edit_kind.extrude, new() {
                extrusion = new() {
                    transform = e.By, boundary_edges = e.BoundaryEdges, permit_non_manifold = e.PermitNonManifold,
                },
            }, e.Components.Map(static c => Component(c.ComponentIndexType, (uint)c.Index))),
            expand: static e => Expansion(e),
            weld: static w => (rasm_rhino_subd_edit_kind.weld, Join(w.Kept, w.Location, w.Tag), EdgeRows(w.Kept.Edges + w.Dropped.Edges)),
            separate: static s => (rasm_rhino_subd_edit_kind.separate, default, EdgeRows(s.Edges)),
            merge: static m => (rasm_rhino_subd_edit_kind.merge, new() {
                merge = new() {
                    distance = m.Distance, aspect = m.Aspect, angle = m.Angle, boundaries = m.Boundaries, crease_edges = m.CreaseEdges, smooth_edges = m.SmoothEdges,
                },
            }, []),
            splitEdge: static s => (rasm_rhino_subd_edit_kind.split_edge, new() { split_point = s.At.IfNone(Point3d.Unset) }, EdgeRows([s.Edge])),
            spinEdge: static s => (rasm_rhino_subd_edit_kind.spin_edge, new() { clockwise = s.Clockwise }, EdgeRows([s.Edge])),
            splitFace: static s => (rasm_rhino_subd_edit_kind.split_face, new() { split_face = new() { from = s.FromCorner, to = s.ToCorner } }, [Component(ComponentIndexType.SubdFace, s.Face)]),
            symmetric: static s => (rasm_rhino_subd_edit_kind.symmetry, new() { symmetry = s.Symmetry.Lowered }, []),
            followSymmetry: static s => (rasm_rhino_subd_edit_kind.follow_symmetry, new() { permit_topology_change = s.PermitTopologyChange },
                s.Moved.Map(static id => Component(ComponentIndexType.SubdVertex, id))));

    private static (rasm_rhino_subd_edit_kind, rasm_rhino_subd_edit_parameters, Seq<rasm_rhino_subd_component>) Expansion(Expand action) {
        (byte style, Interval offsets, bool variable, Seq<(uint Edge, bool Reversed)> edges) = action.Strip.Lowered;
        return (rasm_rhino_subd_edit_kind.expand, new() {
            expansion = new() {
                style = style,
                offsets = offsets,
                variable = variable,
                has_color = action.FaceColor.IsSome,
                face_color = new() { argb = unchecked((uint)action.FaceColor.Map(static color => color.ToArgb()).IfNone(0)) },
            },
        }, EdgeRows(edges));
    }

    private static rasm_rhino_subd_edit_parameters Join(SubDChain first, double position, SubDEdgeTag tag) =>
        new() { join = new() { first_count = (nuint)first.Edges.Count, weld_location = position, edge_tag = (byte)tag } };

    private static Seq<rasm_rhino_subd_component> EdgeRows(Seq<uint> edges) => edges.Map(static edge => Component(ComponentIndexType.SubdEdge, edge));

    private static Seq<rasm_rhino_subd_component> EdgeRows(Seq<(uint Edge, bool Reversed)> edges) =>
        edges.Map(static edge => Component(ComponentIndexType.SubdEdge, edge.Edge, edge.Reversed));

    private static rasm_rhino_subd_component Component(ComponentIndexType type, uint id, bool reversed = false) =>
        new() { type = (int)type, id = (int)id, reversed = reversed };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SubDs {

    // --- [STEPS]

    public static Step<SubD> FillHole(uint boundaryEdge) =>
        Step.Derived<SubD>(subd =>
            from boundary in IO.lift(() =>
                from held in Held(subd, [boundaryEdge])
                from found in Boundary(Boundaries(subd), boundaryEdge)
                from closed in Fault.Unless(found.Closed, RhinoReason.Invalid, boundaryEdge)
                select found)
            from filled in NativeAvailable
                ? new SubDEdit.Patch(boundary.Edges.Map(static edge => edge.Id), SubDPatchStyle.SingleFace, SubDEdgeTag.Smooth).RunStaged(subd).Map(unit)
                : Products.Accepted(() => subd.Faces.Add(boundary.Edges) is not null)
            select subd);

    public static Step<SubD> Bridge(uint edgeA, uint edgeB) =>
        Step.Derived<SubD>(subd =>
            from rails in IO.lift(() =>
                from held in Held(subd, [edgeA, edgeB])
                let boundaries = Boundaries(subd)
                from ends in (Boundary(boundaries, edgeA), Boundary(boundaries, edgeB)).Apply(static (first, second) => (First: first, Second: second)).As()
                from apart in Fault.Unless(!ends.First.Edges.Exists(link => link.Id == edgeB), RhinoReason.Repeated, (edgeA, edgeB))
                from even in Fault.Unless(ends.First.Edges.Count == ends.Second.Edges.Count, RhinoReason.Mismatched, (ends.First.Edges.Count, ends.Second.Edges.Count))
                select (First: Rotated(ends.First, edgeA), Opposite: Rotated(ends.Second with { Edges = ends.Second.Edges.Rev() }, edgeB)))
            from bridged in NativeAvailable
                ? new SubDEdit.Bridge(Shaped(rails.First), Shaped(rails.Opposite.Map(static edge => (SubDEdge)edge.ReverseComponentDirection())), SubDEdgeTag.Smooth).RunStaged(subd).Map(unit)
                : IO.lift(() => Products.Each(rails.First.Zip(rails.Opposite), (rail, index) =>
                    Quad(subd, rail.First, rail.Second).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Faces), index)))).Map(unit)
            select subd);

    [SupportedOSPlatformGuard("macos")]
    private static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    private static SubDChain Shaped(Seq<SubDEdge> rows) =>
        new(rows.Map(static edge => (edge.Id, edge.ComponentDirection)), Closed: true, None, None);

    private static Fin<Seq<int>> Held(SubD subd, Seq<uint> edges) => subd.Within(ComponentIndexType.SubdEdge, edges.Map(static edge => (int)edge));

    private static Seq<(Seq<SubDEdge> Edges, bool Closed)> Boundaries(SubD subd) =>
        toSeq(from links in SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static edge => edge.FaceCount is 1))
              let edges = links[0].RelativeFaceLeft is null ? toSeq(links) : toSeq(links).Rev().Map(static edge => (SubDEdge)edge.ReverseComponentDirection()).Strict()
              select (Edges: edges, Closed: edges.Count > 2 && edges[0].RelativeVertexFrom.Id == edges[^1].RelativeVertexTo.Id)).Strict();

    private static Fin<(Seq<SubDEdge> Edges, bool Closed)> Boundary(Seq<(Seq<SubDEdge> Edges, bool Closed)> boundaries, uint edge) =>
        boundaries.Find(boundary => boundary.Edges.Exists(link => link.Id == edge)).ToFin(Fault.Of(RhinoReason.Missing, ComponentIndexType.SubdEdge, (int)edge));

    private static Seq<SubDEdge> Rotated((Seq<SubDEdge> Edges, bool Closed) boundary, uint edge) {
        (Seq<SubDEdge> lead, Seq<SubDEdge> rest) = boundary.Edges.Span(link => boundary.Closed && link.Id != edge);
        return rest + lead;
    }

    private static Option<SubDFace> Quad(SubD subd, SubDEdge a, SubDEdge b) =>
        from up in Optional(subd.Edges.FindOrAdd(a.RelativeVertexTo, b.RelativeVertexFrom))
        from down in Optional(subd.Edges.FindOrAdd(b.RelativeVertexTo, a.RelativeVertexFrom))
        from face in Optional(subd.Faces.Add([a, up, b, down]))
        select face;

    // --- [LIMIT_SURFACE]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<SubDLimitPatch>> LimitPatches(SubD subd, SubDPatchSize size) =>
        Native.WithGeometry([subd], () => {
            using SimpleArrayInt regions = new();
            using SimpleArrayGeometryPointer surfaces = new();
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_subd_patches_read((void*)Interop.NativeGeometryConstPointer(subd), checked((byte)size),
                (void*)regions.NonConstPointer(), (void*)surfaces.NonConstPointer());
            return status.ToFin(size, unit).Map(_ => Raised(regions.ToArray(), surfaces.ToNonConstArray()));
        });

    private static Seq<SubDLimitPatch> Raised(int[] regions, GeometryBase[] surfaces) =>
        surfaces.Length is 0 ? [] : toSeq(surfaces.Select((surface, index) => {
            int start = index * (regions.Length / surfaces.Length);
            int count = regions[start + 1];
            return new SubDLimitPatch(unchecked((uint)regions[start]),
                toSeq(regions.AsSpan(start + 2, count).ToArray().Select(static corner => (ushort)corner)), (NurbsSurface)surface);
        })).Strict();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Unit> Show(RhinoDoc document, Guid subject, Option<SubD> preview) =>
        Native.Call<Unit>(subject, (_, _) => {
            SubD? geometry = preview.ValueUnsafe();
            try {
                return NativeMethods.rasm_rhino_modeling_subd_shown_set(new() { document = document.RuntimeSerialNumber, id = subject },
                    geometry is null ? null : (void*)Interop.NativeGeometryConstPointer(geometry));
            } finally {
                GC.KeepAlive(geometry);
            }
        });

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Chains(SubD subd, ChainSeed seed) =>
        seed.Switch(
            subd,
            sorted: static (at, of) => IO.lift(() => Held(at, of.Edges))
                .Bind(held => Products.Each(toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(at, held.Map(edge => at.Edges.Find(edge))))
                    .Map(links => Read(at, links[0], chain => toSeq(links).Tail.Iter(link => chain.AddEdge(link)))))),
            grown: static (at, of) => IO.lift(() => Held(at, [of.Edge]))
                .Bind(_ => Read(at, at.Edges.Find(of.Edge), chain => chain.AddAllNeighbors(of.Direction, of.Type)))
                .Map(static chain => Seq(chain)));

    private static IO<SubDChain> Read(SubD subd, SubDEdge start, Action<SubDEdgeChain> extend) =>
        (from chain in use(() => new SubDEdgeChain(subd, start))
         from extended in IO.lift(() => extend(chain))
         from curve in Products.Maybe(chain.ToNurbsCurve)
         from loft in Products.Maybe(chain.ToLoftCurve)
         select new SubDChain(toSeq(chain.Edges).Map(static edge => (Edge: edge.Id, Reversed: edge.ComponentDirection)).Strict(), chain.IsClosedLoop, curve, loft)).Bracket();
}
