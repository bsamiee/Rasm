using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SubDSymmetryCoordinates { Object, World }

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SubDEdit : GeometryEdit<SubD> {

    // --- [FACES]

    public sealed record Patch(Seq<uint> Edges) : SubDEdit {
        public SubDPatchStyle Style { get; init; } = SubDPatchStyle.Automatic;

        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Bridge(SubDChain From, SubDChain To) : SubDEdit {
        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Extrude(Seq<ComponentIndex> Components, Transform By) : SubDEdit {
        public bool BoundaryEdges { get; init; }

        public bool PermitNonManifold { get; init; }
    }

    public sealed record Expand(SubDStrip Strip) : SubDEdit {
        public Option<Color> FaceColor { get; init; }
    }

    public sealed record SplitFace(uint Face, uint FromCorner, uint ToCorner) : SubDEdit;

    public sealed record FanFace(uint Face) : SubDEdit {
        public Option<Point3d> Center { get; init; }
    }

    public sealed record Subdivide : SubDEdit {
        public Seq<uint> Faces { get; init; }

        [Range(1, int.MaxValue)] public int Level { get; init; } = 1;
    }

    public sealed record MergeCoplanar : SubDEdit;

    public sealed record PackFaces : SubDEdit;

    public sealed record Offset(double Distance) : SubDEdit {
        public bool Solid { get; init; }
    }

    // --- [EDGES]

    public sealed record Weld(SubDChain Kept, SubDChain Dropped) : SubDEdit {
        [Range(0d, 1d)] public double Location { get; init; } = 0.5;

        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Separate(Seq<uint> Edges) : SubDEdit;

    public sealed record Merge(
        [property: Range(0d, double.MaxValue)] double Distance,
        [property: Range(0d, double.MaxValue)] double Aspect,
        [property: Range(0d, double.Pi / 2d)] double Angle) : SubDEdit {
        public bool Boundaries { get; init; } = true;

        public bool CreaseEdges { get; init; } = true;

        public bool SmoothEdges { get; init; } = true;
    }

    public sealed record SplitEdge(uint Edge) : SubDEdit {
        public Option<Point3d> At { get; init; }
    }

    public sealed record SpinEdge(uint Edge, bool Clockwise) : SubDEdit;

    public sealed record MergeConsecutive(uint Kept, uint Dropped) : SubDEdit;

    public sealed record CullDegenerate : SubDEdit;

    public sealed record Tag(Seq<uint> Edges, SubDEdgeTag Value) : SubDEdit;

    public sealed record TagVertices(Seq<uint> Vertices, SubDVertexTag Value) : SubDEdit;

    public sealed record Sharpen(Seq<uint> Edges, Option<SubDEdgeSharpness> Sharpness) : SubDEdit {
        public bool PreserveSymmetry { get; init; }
    }

    // --- [COMPONENTS]

    public sealed record Delete(Seq<ComponentIndex> Components) : SubDEdit {
        public bool MarkDeletedFaceEdges { get; init; }
    }

    public sealed record Dissolve(Seq<ComponentIndex> Components) : SubDEdit;

    public sealed record Move(Seq<ComponentIndex> Components, Transform By) : SubDEdit {
        public SubDComponentLocation At { get; init; } = SubDComponentLocation.ControlNet;
    }

    public sealed record Interpolate(Seq<(uint Vertex, Point3d To)> Points) : SubDEdit;

    public sealed record Flip : SubDEdit;

    // --- [SYMMETRY]

    public sealed record Symmetric(SubDSymmetry Symmetry) : SubDEdit;

    public sealed record ProjectToPlane(Plane Plane) : SubDEdit {
        public Option<double> Distance { get; init; }
    }

    public sealed record DeleteOnPlane(Plane Plane) : SubDEdit {
        public Option<double> Distance { get; init; }
    }

    public sealed record FollowSymmetry(Seq<uint> Moved) : SubDEdit {
        public bool PermitTopologyChange { get; init; }
    }

    // --- [STEPS]

    public override Step<SubD> Stepped(Conditions conditions) => Step.Then<SubD>(staged => Staged(conditions, staged).Map(static changed => changed.Value));

    public IO<(SubD Value, Seq<ComponentIndex> Added)> Adding(Conditions conditions, SubD subject)
        => this switch {
            Offset => Run(conditions, subject).Bind(static made => made.Only).Map(static value => (value, Every(value))),
            not Offset => EditStage.Geometry<SubD>().Apply(subject, staged => Staged(conditions, staged).Map(static changed => changed.Added)),
        };

    private IO<(SubD Value, Seq<ComponentIndex> Added)> Staged(Conditions conditions, SubD staged)
        => IO.lift(() => staged.Within(Referenced.Map(static row => row.Component))).Bind(_ => this switch {
            Patch patch => iff(Native.Available,
                Natively(staged, rasm_rhino_subd_edit_kind.patch, new() { patch = new() { style = (byte)patch.Style, edge_tag = (byte)patch.EdgeTag } }),
                Patched(staged, patch)).As(),
            Bridge { From: var source, To: var target } bridge => IO.lift(Apart(source, target).Bind(_ =>
                    Fault.Unless(source.Edges.Count == target.Edges.Count, RhinoReason.Mismatched, (From: source.Edges.Count, To: target.Edges.Count))))
                .Bind(_ => Bridged(staged, bridge)),
            Extrude extrude => Natively(staged, rasm_rhino_subd_edit_kind.extrude, new() {
                extrusion = new() { transform = extrude.By, boundary_edges = extrude.BoundaryEdges, permit_non_manifold = extrude.PermitNonManifold },
            }),
            Expand { Strip.Lowered: var strip, FaceColor: var color } => Natively(staged, rasm_rhino_subd_edit_kind.expand, new() {
                expansion = new() {
                    style = strip.Style, offsets = strip.Offsets, variable = strip.Variable, has_color = color.IsSome, face_color = Native.Argb(Conversions.Unset(color)),
                },
            }),
            Weld { Kept: var kept, Dropped: var dropped } weld => IO.lift(Apart(kept, dropped))
                .Bind(_ => Natively(staged, rasm_rhino_subd_edit_kind.weld, Joined(kept, weld.EdgeTag, weld.Location))),
            Separate => Natively(staged, rasm_rhino_subd_edit_kind.separate, default),
            Merge merge => Natively(staged, rasm_rhino_subd_edit_kind.merge, new() {
                merge = new() {
                    distance = merge.Distance, aspect = merge.Aspect, angle = merge.Angle,
                    boundaries = merge.Boundaries, crease_edges = merge.CreaseEdges, smooth_edges = merge.SmoothEdges,
                },
            }),
            SplitEdge split => Natively(staged, rasm_rhino_subd_edit_kind.split_edge, new() { point = Conversions.Unset(split.At) }),
            SpinEdge spin => Natively(staged, rasm_rhino_subd_edit_kind.spin_edge, new() { clockwise = spin.Clockwise }),
            SplitFace split => Natively(staged, rasm_rhino_subd_edit_kind.split_face, new() { split_face = new() { from = split.FromCorner, to = split.ToCorner } }),
            FanFace fan => Natively(staged, rasm_rhino_subd_edit_kind.fan_face, new() { point = Conversions.Unset(fan.Center) }),
            MergeConsecutive => Natively(staged, rasm_rhino_subd_edit_kind.merge_consecutive, default),
            CullDegenerate => Natively(staged, rasm_rhino_subd_edit_kind.cull_degenerate, default),
            ProjectToPlane { Plane: var plane, Distance: var distance } =>
                Natively(staged, rasm_rhino_subd_edit_kind.project_to_plane, new() { planar = new() { plane = plane, distance = distance.IfNone(conditions.Tolerances.Absolute) } }),
            DeleteOnPlane { Plane: var plane, Distance: var distance } =>
                Natively(staged, rasm_rhino_subd_edit_kind.delete_on_plane, new() { planar = new() { plane = plane, distance = distance.IfNone(conditions.Tolerances.Absolute) } }),
            Symmetric symmetric => Natively(staged, rasm_rhino_subd_edit_kind.symmetry, new() { symmetry = symmetric.Symmetry.Lowered }),
            FollowSymmetry follow => Natively(staged, rasm_rhino_subd_edit_kind.follow_symmetry, new() { permit_topology_change = follow.PermitTopologyChange }),
            Subdivide { Faces.IsEmpty: true, Level: var level } => Products.Accepted(() => staged.Subdivide(level)).Map(_ => (Value: staged, Added: Every(staged))),
            Subdivide { Faces: var faces, Level: 1 } => Fresh(staged, Products.Accepted(() => staged.Subdivide(faces.Map(static face => (int)face)))),
            Subdivide { Faces: var faces, Level: var level } => IO.fail<(SubD Value, Seq<ComponentIndex> Added)>(Fault.Of(RhinoReason.Unsupported, (Faces: faces, Level: level))),
            MergeCoplanar => Fresh(staged, IO.lift(() => staged.MergeAllCoplanarFaces(conditions.Tolerances.Absolute, conditions.Tolerances.Angle))),
            PackFaces => NoneAdded(staged, IO.lift(staged.PackFaces)),
            Offset { Distance: var distance, Solid: var solid } => Products.Of(() => staged.Offset(distance, solid)).Map(static made => (Value: made, Added: Every(made))),
            Tag { Edges.IsEmpty: true, Value: SubDEdgeTag.Smooth } when Native.Available => Natively(staged, rasm_rhino_subd_edit_kind.remove_creases, default),
            Tag { Edges: var edges, Value: var tag } => NoneAdded(staged, IO.lift(() => staged.Edges.SetEdgeTags(Resolved(edges, staged.Edges, staged.Edges.Find), tag))),
            TagVertices { Vertices: var vertices, Value: var tag } =>
                NoneAdded(staged, IO.lift(() => staged.Vertices.SetVertexTags(Resolved(vertices, staged.Vertices, staged.Vertices.Find), tag))),
            Sharpen { Edges.IsEmpty: true, Sharpness.IsNone: true } => NoneAdded(staged, IO.lift(staged.ClearEdgeSharpness)),
            Sharpen { Edges: var edges, Sharpness: var sharpness, PreserveSymmetry: var symmetric } =>
                NoneAdded(staged, IO.lift(() => staged.SetEdgeSharpness(Resolved(edges, staged.Edges, staged.Edges.Find), sharpness.IfNone(SubDEdgeSharpness.Smooth), symmetric))),
            Delete { Components: var components, MarkDeletedFaceEdges: var marked } => NoneAdded(staged, Products.Accepted(() => staged.DeleteComponents(components, marked))),
            Dissolve { Components: var components } => Fresh(staged, Products.Accepted(() => staged.DissolveOrDeleteComponents(components) > 0)),
            Move { Components: var components, By: var by, At: var at } => NoneAdded(staged, IO.lift(() => staged.TransformComponents(components, by, at))),
            Interpolate { Points: var points } => NoneAdded(staged, Products.Accepted(() =>
                staged.InterpolateSurfacePoints([.. points.Map(static point => point.Vertex)], [.. points.Map(static point => point.To)]))),
            Flip => NoneAdded(staged, Products.Accepted(staged.Flip)),
        });

    // --- [COMPONENTS]

    private Seq<(ComponentIndex Component, bool Reversed)> Referenced
        => this switch {
            Patch { Edges: var edges } => Ids(ComponentIndexType.SubdEdge, edges),
            Bridge { From.Edges: var source, To.Edges: var target } => Chain(source + target),
            Extrude { Components: var components } => components.Map(static component => (component, false)),
            Expand { Strip.Lowered.Edges: var edges } => Chain(edges),
            Weld { Kept.Edges: var kept, Dropped.Edges: var dropped } => Chain(kept + dropped),
            Separate { Edges: var edges } => Ids(ComponentIndexType.SubdEdge, edges),
            SplitEdge { Edge: var edge } => Ids(ComponentIndexType.SubdEdge, [edge]),
            SpinEdge { Edge: var edge } => Ids(ComponentIndexType.SubdEdge, [edge]),
            SplitFace { Face: var face } => Ids(ComponentIndexType.SubdFace, [face]),
            FanFace { Face: var face } => Ids(ComponentIndexType.SubdFace, [face]),
            MergeConsecutive { Kept: var kept, Dropped: var dropped } => Ids(ComponentIndexType.SubdEdge, [kept, dropped]),
            FollowSymmetry { Moved: var moved } => Ids(ComponentIndexType.SubdVertex, moved),
            Subdivide { Faces: var faces } => Ids(ComponentIndexType.SubdFace, faces),
            Tag { Edges: var edges } => Ids(ComponentIndexType.SubdEdge, edges),
            TagVertices { Vertices: var vertices } => Ids(ComponentIndexType.SubdVertex, vertices),
            Sharpen { Edges: var edges } => Ids(ComponentIndexType.SubdEdge, edges),
            Delete { Components: var components } => components.Map(static component => (component, false)),
            Dissolve { Components: var components } => components.Map(static component => (component, false)),
            Move { Components: var components } => components.Map(static component => (component, false)),
            Interpolate { Points: var points } => Ids(ComponentIndexType.SubdVertex, points.Map(static point => point.Vertex)),
            Merge or MergeCoplanar or PackFaces or Offset or Flip or Symmetric or CullDegenerate or ProjectToPlane or DeleteOnPlane => [],
        };

    private static Seq<(ComponentIndex Component, bool Reversed)> Ids(ComponentIndexType kind, Seq<uint> ids) => ids.Map(id => (new ComponentIndex(kind, (int)id), false));

    private static Seq<(ComponentIndex Component, bool Reversed)> Chain(Seq<(uint Edge, bool Reversed)> rows)
        => rows.Map(static row => (new ComponentIndex(ComponentIndexType.SubdEdge, (int)row.Edge), row.Reversed));

    private static Seq<(uint Edge, bool Reversed)> Backward(SubDChain chain) => chain.Closed ? chain.Edges.Take(1) + chain.Edges.Skip(1).Rev() : chain.Edges.Rev();

    private static Seq<T> Resolved<T>(Seq<uint> ids, IEnumerable<T> all, Func<uint, T> find) => ids.IsEmpty ? toSeq(all) : ids.Map(find);

    private static Seq<ComponentIndex> Every(SubD subd)
        => toSeq(subd.Vertices).Map(static vertex => vertex.ComponentIndex())
            + toSeq(subd.Edges).Map(static edge => edge.ComponentIndex())
            + toSeq(subd.Faces).Map(static face => face.ComponentIndex());

    private static IO<(SubD Value, Seq<ComponentIndex> Added)> Fresh<TChange>(SubD staged, IO<TChange> change)
        => from before in IO.lift(() => toHashSet(Every(staged)))
           from changed in change
           select (Value: staged, Added: Every(staged).Filter(component => !before.Contains(component)));

    private static IO<(SubD Value, Seq<ComponentIndex> Added)> NoneAdded<TChange>(SubD staged, IO<TChange> change)
        => change.Map(_ => (Value: staged, Added: Seq<ComponentIndex>()));

    // --- [NATIVE]

    private unsafe IO<(SubD Value, Seq<ComponentIndex> Added)> Natively(SubD staged, rasm_rhino_subd_edit_kind kind, rasm_rhino_subd_edit_parameters parameters)
        => IO.lift(() => Referenced.Map(static row => new rasm_rhino_subd_component {
            type = (int)row.Component.ComponentIndexType, id = row.Component.Index, reversed = row.Reversed,
        }).ToArray())
            .Bind(rows => IO.lift(() => Native.Rows<ComponentIndex, ComponentIndex>(this, static row => row, added => {
                fixed (rasm_rhino_subd_component* first = rows) {
                    rasm_rhino_subd_edit edit = new() { kind = kind, parameters = parameters, components = first, count = (nuint)rows.Length };
                    return ModelingNative.rasm_rhino_subd_edit_apply((void*)Interop.NativeGeometryNonConstPointer(staged), &edit, *added);
                }
            }, staged)))
            .Map(added => (Value: staged, Added: added));

    private static rasm_rhino_subd_edit_parameters Joined(SubDChain first, SubDEdgeTag tag, double location = default)
        => new() { join = new() { first_count = (nuint)first.Edges.Count, weld_location = location, edge_tag = (byte)tag } };

    private static Fin<Unit> Apart(SubDChain first, SubDChain second)
        => Fault.Unless(!first.Edges.Exists(row => second.Edges.Exists(other => other.Edge == row.Edge)), RhinoReason.Repeated, (First: first, Second: second));

    // --- [MANAGED]

    private static IO<(SubD Value, Seq<ComponentIndex> Added)> Bridged(SubD staged, Bridge bridge)
        => from quads in IO.lift(() => Products.Each(bridge.From.Edges.Zip(Backward(bridge.To)), (pair, index) =>
               Quad(staged, SubDChain.Directed(staged, pair.First), SubDChain.Directed(staged, pair.Second)).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Faces), index))))
           let rungs = quads.Bind(static quad => Seq(quad.Up, quad.Down))
           from smoothed in IO.lift(() => staged.Edges.SetEdgeTags(rungs, SubDEdgeTag.Smooth))
           from tagged in IO.lift(() => staged.Edges.SetEdgeTags(quads.Bind(static quad => Seq(quad.Source, quad.Target)), bridge.EdgeTag))
           select (Value: staged, Added: quads.Map(static quad => quad.Face.ComponentIndex()) + rungs.Map(static rung => rung.ComponentIndex()).Distinct());

    private static Option<(SubDFace Face, SubDEdge Source, SubDEdge Target, SubDEdge Up, SubDEdge Down)> Quad(SubD staged, SubDEdge source, SubDEdge target)
        => from up in Optional(staged.Edges.FindOrAdd(source.RelativeVertexTo, target.RelativeVertexFrom))
           from down in Optional(staged.Edges.FindOrAdd(target.RelativeVertexTo, source.RelativeVertexFrom))
           from face in Optional(staged.Faces.Add([source, up, target, down]))
           select (face, source, target, up, down);

    private static IO<(SubD Value, Seq<ComponentIndex> Added)> Patched(SubD staged, Patch patch)
        => patch.Style switch {
            SubDPatchStyle.SingleFace =>
                from loop in IO.lift(() => toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(staged, patch.Edges.Map(edge => staged.Edges.Find(edge)))).Map(static links => toSeq(links)) switch {
                    [var only] when SubDChain.Looped(only) => Fin.Succ(SubDChain.Bounding(only)),
                    var chains => Fault.Of(RhinoReason.Invalid, (patch.Edges, Chains: chains.Count)),
                })
                from face in Products.Of(() => staged.Faces.Add(loop))
                select (Value: staged, Added: Seq(face.ComponentIndex())),
            _ => IO.fail<(SubD Value, Seq<ComponentIndex> Added)>(Fault.Of(RhinoReason.Unavailable, patch.Style)),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SubDSymmetry {
    public SubDSymmetryCoordinates Coordinates { get; init; }

    public sealed record Reflection(Plane Mirror) : SubDSymmetry;

    public sealed record Rotation(Line Axis, uint Count) : SubDSymmetry;

    public sealed record ReflectionAndRotation(Plane Mirror, Line Axis, uint Count) : SubDSymmetry;

    // --- [READS]

    public static unsafe IO<Option<(SubDSymmetry Symmetry, bool Holds)>> Of(SubD subd)
        => Products.OnGeometry([subd], IO.lift(() => Native.Value<rasm_rhino_subd_symmetry_state>(subd.ObjectType, state =>
                ModelingNative.rasm_rhino_subd_symmetry_read((void*)Interop.NativeGeometryConstPointer(subd), state), subd)
            .Found
            .Bind(static found => found.Traverse(static state => Raised(state.symmetry).Map(symmetry => (Symmetry: symmetry, Holds: state.holds))).As())));

    public static unsafe IO<Seq<ComponentIndex>> Sets(SubD subd, Seq<ComponentIndex> components)
        => Products.OnGeometry([subd], IO.lift(() => subd.Within(components).Bind(held => Native.Rows<ComponentIndex, ComponentIndex>(subd.ObjectType, static row => row, rows => {
            fixed (ComponentIndex* first = held.AsSpan())
                return ModelingNative.rasm_rhino_subd_symmetry_sets_read((void*)Interop.NativeGeometryConstPointer(subd), first, (nuint)held.Count, *rows);
        }, subd))));

    private static Fin<SubDSymmetry> Raised(rasm_rhino_subd_symmetry lowered)
        => (lowered.kind switch {
            rasm_rhino_subd_symmetry_kind.reflect => Fin.Succ<SubDSymmetry>(new Reflection(lowered.mirror)),
            rasm_rhino_subd_symmetry_kind.rotate => Fin.Succ<SubDSymmetry>(new Rotation(lowered.axis, lowered.rotations)),
            rasm_rhino_subd_symmetry_kind.reflect_and_rotate => Fin.Succ<SubDSymmetry>(new ReflectionAndRotation(lowered.mirror, lowered.axis, lowered.rotations)),
            var other => Fault.Of(RhinoReason.Unsupported, other),
        }).Map(symmetry => symmetry with { Coordinates = lowered.world ? SubDSymmetryCoordinates.World : SubDSymmetryCoordinates.Object });

    // --- [LOWERING]

    internal rasm_rhino_subd_symmetry Lowered
        => (this switch {
            Reflection { Mirror: var mirror } => new rasm_rhino_subd_symmetry { kind = rasm_rhino_subd_symmetry_kind.reflect, mirror = mirror },
            Rotation { Axis: var axis, Count: var count } => new rasm_rhino_subd_symmetry { kind = rasm_rhino_subd_symmetry_kind.rotate, axis = axis, rotations = count },
            ReflectionAndRotation { Mirror: var mirror, Axis: var axis, Count: var count } => new rasm_rhino_subd_symmetry {
                kind = rasm_rhino_subd_symmetry_kind.reflect_and_rotate, mirror = mirror, axis = axis, rotations = count,
            },
        }) with { world = Coordinates is SubDSymmetryCoordinates.World };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SubDPreview {
    public static unsafe IO<Unit> Show(RhinoDoc document, Guid subject, Option<SubD> preview)
        => IO.lift(() => Native.Value<Unit>(subject, _ => ModelingNative.rasm_rhino_subd_preview_set(
                new() { document = document.RuntimeSerialNumber, id = subject },
                (void*)preview.Map(static shown => Interop.NativeGeometryConstPointer(shown)).IfNone(nint.Zero)), preview))
            .OnMainThread;
}
