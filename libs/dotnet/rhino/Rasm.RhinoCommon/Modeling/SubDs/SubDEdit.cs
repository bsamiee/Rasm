using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripStyle { Unset, Single, Double, HalfLeft, HalfRight }

public readonly union SubDTag(SubDEdgeTag, SubDVertexTag);

internal sealed record SubDStage(GeometryEdit Edit, SubD Staged, Conditions Conditions, bool Report) {
    internal IO<Unit> Settled => IO.lift(() => {
        Staged.UpdateAllTagsAndSectorCoefficients();
        Staged.UpdateSurfaceMeshCache(lazyUpdate: true);
    });

    // --- [RESULTS]

    internal IO<EditShapes> Unchanged<T>(IO<T> edit) => edit.Map(_ => new EditShapes(Staged) { Correspondence = Some((true, Seq<(ComponentIndex, ComponentIndex)>())) });

    internal IO<EditShapes> Unmapped<T>(IO<T> edit, bool renewed = false) {
        return from before in IO.lift(() => Report && !renewed ? toHashSet(Every()) : HashSet<ComponentIndex>())
               from changed in edit
               select new EditShapes(Staged) { Added = Report ? Every().Filter(part => !before.Contains(part)).Strict() : [] };

        Seq<ComponentIndex> Every()
            => (toSeq(Staged.Vertices).Map(static vertex => vertex.ComponentIndex())
                + toSeq(Staged.Edges).Map(static edge => edge.ComponentIndex())
                + toSeq(Staged.Faces).Map(static face => face.ComponentIndex())).Strict();
    }

    internal EditShapes Linked(Seq<(ComponentIndex Target, Seq<ComponentIndex> Sources)> rows)
        => Report
            ? new(Staged) { Added = rows.Map(static row => row.Target).Strict(), Correspondence = Some((true, rows.Bind(static row => row.Sources.Map(source => (source, row.Target))).Strict())) }
            : new(Staged);

    internal static IO<EditShapes> Invalid(object value) => IO.fail<EditShapes>(Fault.Of(RhinoReason.Invalid, value));

    // --- [STEPS]

    internal IO<Seq<int>> Held(ComponentIndexType kind, Seq<uint> ids) => IO.lift(() => Staged.Within(kind, ids.Map(static id => unchecked((int)id))));

    internal IO<Unit> Retag(params Seq<(Seq<SubDEdge> Edges, SubDEdgeTag Tag)> groups)
        => IO.lift(() => {
            groups.Iter(row => Staged.Edges.SetEdgeTags(row.Edges, row.Tag));
            Staged.ClearEvaluationCache();
        });

    internal static bool Tagged(SubDEdgeTag value) => value is not SubDEdgeTag.Unset && Enum.IsDefined(value);

    internal IO<EditShapes> Applied(rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters, Seq<(ComponentIndex Component, bool Reversed)> rows = default)
        => IO.lift(() => Staged.Within(rows.Map(static row => row.Component))).Bind(_ => Natively(kind, parameters, rows, Report));

    internal IO<EditShapes> Joined(rhino_subd_edit_kind kind, SubDChain first, SubDChain second, rhino_subd_edit_parameters parameters, bool complete = false)
        => IO.lift(() => Paired(Staged, first, second)).Bind(_ => Natively(kind, parameters, Directed(first.Edges + second.Edges), Report || complete))
            .Bind(made => IO.lift(Fault.Unless(!complete || made.Affected.Exists(count => count == first.Edges.Count), RhinoReason.Declined, (Expected: first.Edges.Count, made.Affected)).Map(_ => made)));

    internal IO<EditShapes> Patched(Seq<uint> edges, SubDPatchStyle style, SubDEdgeTag tag)
        => (Native.Available, style) switch {
            _ when !Tagged(tag) || style is SubDPatchStyle.Unset || !Enum.IsDefined(style) => Invalid((style, tag)),
            (true, _) => Applied(rhino_subd_edit_kind.patch, new() { patch = new() { style = (byte)style, edge_tag = (byte)tag } }, Ids(ComponentIndexType.SubdEdge, edges)),
            (_, SubDPatchStyle.SingleFace) =>
                from loop in IO.lift(() => SubDChain.Sorted(Staged, edges).Bind(chains => chains is [var only] && SubDChain.Looped(only) && only.Count == edges.Count && only.ForAll(static edge => edge.FaceCount is 1)
                    ? Fin.Succ(SubDChain.Bounding(only))
                    : Fault.Of(RhinoReason.Invalid, (edges, Chains: chains.Count))))
                from face in Calls.Of(() => Staged.Faces.Add(loop))
                from tagged in Retag((loop, tag))
                select Linked([(face.ComponentIndex(), loop.Map(static edge => edge.ComponentIndex()))]),
            _ => IO.fail<EditShapes>(Fault.Of(RhinoReason.Unavailable, style)),
        };

    // --- [PARTS]

    internal static Fin<(Seq<SubDEdge> First, Seq<SubDEdge> Second)> Paired(SubD staged, SubDChain first, SubDChain second)
        => from a in first.On(staged)
           from b in second.On(staged)
           from apart in Fault.Unless(!a.IntersectBy(b.Select(static edge => edge.Id), static edge => edge.Id).Any(), RhinoReason.Repeated, (first, second))
           from paired in Fault.Unless(a.Count == b.Count && first.Closed == second.Closed, RhinoReason.Mismatched, (From: a.Count, To: b.Count))
           from naked in Fault.Unless(a.ForAll(static edge => edge.FaceCount is 1) && b.ForAll(static edge => edge.FaceCount is 1), RhinoReason.Invalid, (first, second))
           select (a, b);

    internal static Fin<(SubDEdge From, SubDEdge To, SubDEdge Up, SubDEdge Down, SubDFace Face)> Rung(SubD staged, (SubDEdge From, SubDEdge To, int Index) sides)
        => from up in Optional(staged.Edges.FindOrAdd(sides.From.RelativeVertexTo, sides.To.RelativeVertexFrom)).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Edges), sides.Index))
           from down in Optional(staged.Edges.FindOrAdd(sides.To.RelativeVertexTo, sides.From.RelativeVertexFrom)).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Edges), sides.Index))
           from face in Optional(staged.Faces.Add([sides.From, up, sides.To, down])).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Faces), sides.Index))
           select (sides.From, sides.To, Up: up, Down: down, Face: face);

    internal static Seq<(ComponentIndex Component, bool Reversed)> Ids(ComponentIndexType kind, Seq<uint> ids) => ids.Map(id => (new ComponentIndex(kind, unchecked((int)id)), false));

    internal static Seq<(ComponentIndex Component, bool Reversed)> Directed(Seq<(uint Edge, bool Reversed)> edges)
        => edges.Map(static row => (new ComponentIndex(ComponentIndexType.SubdEdge, unchecked((int)row.Edge)), row.Reversed));

    // --- [NATIVE]

    private unsafe IO<EditShapes> Natively(rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters,
        Seq<(ComponentIndex Component, bool Reversed)> components, bool report) {
        rhino_subd_component[] rows = [.. components.Map(static row => new rhino_subd_component { component = row.Component, reversed = row.Reversed })];

        rhino_status Apply(rhino_subd_edit_report* receipt, rhino_rows changes, int* refused) {
            fixed (rhino_subd_component* first = rows) {
                rhino_subd_edit edit = new() { kind = kind, parameters = parameters, components = first, count = (nuint)rows.Length };
                return NativeMethods.rhino_subd_edit_apply((ON_Geometry*)Interop.NativeGeometryNonConstPointer(Staged), &edit, receipt, changes, refused);
            }
        }

        return IO.lift(() => Native.Refusing(refused => report
            ? Native.Rows<rhino_subd_edit_report, rhino_subd_change, rhino_subd_change>(Edit, static row => row, (receipt, changes) => Apply(receipt, changes, refused), Staged)
                .Bind(answer => Conversions.Known(answer.Value.correspondence).Map(quality => new EditShapes(Staged) {
                    Added = answer.Rows.Filter(static row => row.added).Map(static row => row.target).Strict(),
                    Correspondence = quality is rhino_subd_correspondence_kind.unknown ? None : Some((quality is rhino_subd_correspondence_kind.exact,
                        answer.Rows.Filter(static row => row.paired).Map(static row => (row.source, row.target)).Strict())),
                    Affected = Conversions.Present(answer.Value.has_affected_count, answer.Value.affected),
                }))
            : Native.Value<byte>(Edit, _ => Apply(receipt: null, default, refused), Staged).Map(_ => new EditShapes(Staged))));
    }
}

public closed record SubDEdit : GeometryEdit {

    // --- [FACES]

    public sealed record Bridge(SubDChain From, SubDChain To) : SubDEdit {
        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;
        public SubDEdgeTag BoundaryTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Expand(Seq<(uint Edge, bool Reversed)> Edges, StripStyle Style, Interval Offsets) : SubDEdit {
        public Option<Color> FaceColor { get; init; }
    }

    public sealed record SplitFace(uint Face, uint FromCorner, uint ToCorner) : SubDEdit;

    public sealed record FanFace(uint Face) : SubDEdit {
        public Option<Point3d> Center { get; init; }
    }

    // --- [EDGES]

    public sealed record Stitch(SubDChain Kept, SubDChain Dropped) : SubDEdit {
        [Range(0d, 1d)] public double Location { get; init; } = 0.5;

        public bool RequireAll { get; init; }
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

    public sealed record SpinEdge(uint Edge) : SubDEdit {
        public bool Clockwise { get; init; }
    }

    public sealed record Sharpen(Seq<(uint Edge, bool Reversed)> Edges, Interval Range) : SubDEdit {
        public bool PreserveSymmetry { get; init; }
    }

    // --- [COMPONENTS]

    public sealed record Interpolate(Seq<(uint Vertex, Point3d To)> Points) : SubDEdit {
        internal IO<EditShapes> Applied(SubDStage stage)
            => stage.Unchanged(
                from rows in IO.lift(() => Conversions.Unique(Points, static point => point.Vertex))
                from held in stage.Held(ComponentIndexType.SubdVertex, rows.Map(static row => row.Vertex))
                from targets in IO.lift(Calls.Each(rows, static (row, index) => Fault.Ensure(row, static point => point.To.IsValid, RhinoReason.Invalid, index)))
                from settled in stage.Settled
                from solved in Calls.Accepted(() => Solve(stage.Staged, toMap(targets)))
                select solved);

        private static bool Solve(SubD staged, Map<uint, Point3d> targets) {
            using SubDSurfaceInterpolator solver = new();
            using SimpleArrayUint ids = new(targets.Keys);
            uint count = UnsafeNativeMethods.ON_SubD_SubDSurfaceInterpolator_CreateFromVertexIdList(solver.NonConstPointer(), staged.NonConstPointer(), ids.ConstPointer());
            bool solved = count > 0 && count == targets.Count && solver.VertexIdList() is var order && order.Length == count
                && toSeq(order).Traverse(id => targets.Find(id)).As().Exists(points => solver.Solve([.. points]));
            GC.KeepAlive(staged);
            return solved;
        }
    }

    public sealed record Tag(Seq<uint> At, SubDTag Value) : SubDEdit;

    // --- [SYMMETRY]

    public sealed record Symmetric(SubDSymmetry Symmetry) : SubDEdit;

    public sealed record OnPlane(Plane Plane) : SubDEdit {
        public Option<double> Distance { get; init; }
        public bool Deletes { get; init; }
    }

    public sealed record FollowSymmetry(Seq<uint> Moved) : SubDEdit {
        public bool PermitTopologyChange { get; init; }
    }

    // --- [WITHOUT_SETTINGS]

    public static SubDEdit CullDegenerate { get; } = new Plain(nameof(CullDegenerate), static stage => stage.Applied(rhino_subd_edit_kind.cull_degenerate, default));
    public static SubDEdit PackFaces { get; } = new Plain(nameof(PackFaces), static stage => stage.Unchanged(IO.lift(stage.Staged.PackFaces)));

    private sealed record Plain(string Name, Func<SubDStage, IO<EditShapes>> Change) : SubDEdit {
        public override string ToString() => Name;
    }

    // --- [APPLICATION]

    internal override Option<Func<SubDStage, IO<EditShapes>>> OnSubD => Some(Staged);

    private IO<EditShapes> Staged(SubDStage stage)
        => this switch {
            Bridge bridge when !SubDStage.Tagged(bridge.EdgeTag) || !SubDStage.Tagged(bridge.BoundaryTag) => SubDStage.Invalid((bridge.EdgeTag, bridge.BoundaryTag)),
            Stitch stitch when !SubDStage.Tagged(stitch.EdgeTag) => SubDStage.Invalid(stitch.EdgeTag),
            Bridge { EdgeTag: SubDEdgeTag.Smooth } bridge when Native.Available => stage.Joined(rhino_subd_edit_kind.bridge, bridge.From, bridge.To, new() {
                join = new() { first_count = (nuint)bridge.From.Edges.Count, edge_tag = (byte)bridge.BoundaryTag },
            }),
            Stitch stitch when stitch.Location is not (>= 0d and <= 1d) => IO.fail<EditShapes>(Fault.Of(RhinoReason.OutOfRange, stitch.Location)),
            Stitch stitch => stage.Joined(rhino_subd_edit_kind.weld, stitch.Kept, stitch.Dropped, new() {
                join = new() { first_count = (nuint)stitch.Kept.Edges.Count, weld_location = stitch.Location, edge_tag = (byte)stitch.EdgeTag },
            }, stitch.RequireAll),
            Expand expand when expand.Style is StripStyle.Unset || !Enum.IsDefined(expand.Style) => SubDStage.Invalid(expand),
            Expand expand => stage.Applied(rhino_subd_edit_kind.expand, new() {
                expansion = new() {
                    style = (byte)expand.Style,
                    offsets = expand.Offsets,
                    variable = !expand.Offsets.IsSingleton,
                    has_color = expand.FaceColor.IsSome,
                    face_color = Native.Argb(Conversions.Unset(expand.FaceColor)),
                },
            }, SubDStage.Directed(expand.Edges)),
            Separate separate => stage.Applied(rhino_subd_edit_kind.separate, default, SubDStage.Ids(ComponentIndexType.SubdEdge, separate.Edges)),
            Merge merge => stage.Applied(rhino_subd_edit_kind.merge, new() {
                merge = new() {
                    distance = merge.Distance, aspect = merge.Aspect, angle_radians = merge.Angle,
                    boundaries = merge.Boundaries, crease_edges = merge.CreaseEdges, smooth_edges = merge.SmoothEdges,
                },
            }),
            SpinEdge spin => stage.Applied(rhino_subd_edit_kind.spin_edge, new() { clockwise = spin.Clockwise }, SubDStage.Ids(ComponentIndexType.SubdEdge, [spin.Edge])),
            SplitFace split => stage.Applied(rhino_subd_edit_kind.split_face, new() { split_face = new() { from = split.FromCorner, to = split.ToCorner } }, SubDStage.Ids(ComponentIndexType.SubdFace, [split.Face])),
            FanFace fan => stage.Applied(rhino_subd_edit_kind.fan_face, new() { point = Conversions.Unset(fan.Center) }, SubDStage.Ids(ComponentIndexType.SubdFace, [fan.Face])),
            OnPlane planar => stage.Applied(planar.Deletes ? rhino_subd_edit_kind.delete_on_plane : rhino_subd_edit_kind.project_to_plane, new() {
                planar = new() { plane = planar.Plane, distance = planar.Distance.IfNone(stage.Conditions.Tolerances.Absolute) },
            }),
            Symmetric symmetric => IO.lift(symmetric.Symmetry.Lowered).Bind(symmetry => stage.Applied(rhino_subd_edit_kind.symmetry, new() { symmetry = symmetry })),
            FollowSymmetry follow => stage.Applied(rhino_subd_edit_kind.follow_symmetry, new() { permit_topology_change = follow.PermitTopologyChange }, SubDStage.Ids(ComponentIndexType.SubdVertex, follow.Moved)),
            Tag { At.IsEmpty: true, Value: SubDEdgeTag.Smooth } when Native.Available => stage.Applied(rhino_subd_edit_kind.remove_creases, default),
            Bridge bridge =>
                from pair in IO.lift(() => SubDStage.Paired(stage.Staged, bridge.From, bridge.To))
                let existing = stage.Report
                    ? toHashSet(pair.First.Bind(static edge => Seq(edge.VertexFrom, edge.VertexTo)).DistinctBy(static vertex => vertex.Id)
                        .SelectMany(static vertex => vertex.Edges).Select(static edge => edge.Id))
                    : HashSet<uint>()
                let opposite = bridge.To.Closed ? pair.Second.Take(1) + pair.Second.Tail.Rev() : pair.Second.Rev()
                from rungs in pair.First.Map((edge, index) => (From: edge, To: opposite[index], Index: index)).MapM(sides => IO.lift(() => SubDStage.Rung(stage.Staged, sides)))
                let bridges = toSeq(rungs.Bind(static rung => Seq(rung.Up, rung.Down)).DistinctBy(static edge => edge.Id)).Strict()
                from tagged in stage.Retag((bridges, bridge.EdgeTag), (pair.First + pair.Second, bridge.BoundaryTag))
                select stage.Linked(bridges.Filter(edge => !existing.Contains(edge.Id)).Map(static edge =>
                        (edge.ComponentIndex(), Seq(edge.VertexFrom.ComponentIndex(), edge.VertexTo.ComponentIndex())))
                    + rungs.Map(static rung => (rung.Face.ComponentIndex(), Seq(rung.From.ComponentIndex(), rung.To.ComponentIndex())))),
            Plain plain => plain.Change(stage),
            Tag { Value: null } => IO.fail<EditShapes>(Fault.Of(RhinoReason.Missing, nameof(SubDTag))),
            Tag { Value: SubDEdgeTag value } when !SubDStage.Tagged(value) => SubDStage.Invalid(value),
            Tag { Value: SubDVertexTag value } when value is SubDVertexTag.Unset || !Enum.IsDefined(value) => SubDStage.Invalid(value),
            Tag { At: var at, Value: SubDEdgeTag value } => stage.Unchanged(stage.Held(ComponentIndexType.SubdEdge, at).Bind(ids => ids.IsEmpty
                ? IO.lift(() => stage.Staged.Edges.SetEdgeTags(stage.Staged.Edges, value))
                : IO.lift(() => stage.Staged.Edges.SetEdgeTags(ids, value)))),
            Tag { At: var at, Value: SubDVertexTag value } => stage.Unchanged(stage.Held(ComponentIndexType.SubdVertex, at).Bind(ids => ids.IsEmpty
                ? IO.lift(() => stage.Staged.Vertices.SetVertexTags(stage.Staged.Vertices, value))
                : IO.lift(() => stage.Staged.Vertices.SetVertexTags(ids, value)))),
            Sharpen { Edges.IsEmpty: true, Range: { T0: 0d, T1: 0d } } => stage.Unchanged(IO.lift(stage.Staged.ClearEdgeSharpness)),
            Sharpen { Edges: var edges, Range: var range } sharpen => stage.Unchanged(
                from links in IO.lift(() => edges.IsEmpty ? toSeq(stage.Staged.Edges) : Calls.Each(edges, (row, index) => SubDChain.Resolved(stage.Staged, row, index)))
                let values = SubDEdgeSharpness.CreateEdgeChainSharpness(range, links.Count)
                from paired in IO.lift(Fault.Unless(values.Length == links.Count && (!edges.IsEmpty || range.IsSingleton), RhinoReason.OutOfRange, range))
                from changed in IO.lift(() => stage.Staged.SetEdgeSharpness(links, values, sharpen.PreserveSymmetry))
                select changed),
            Interpolate interpolate => interpolate.Applied(stage),
        };

    // --- [PREVIEW]

    public static unsafe IO<Unit> Preview(RhinoDoc document, Guid subject, Option<SubD> shown)
        => Scopes.Acquired(shown.Traverse(static subd => Calls.Copied(subd)).As()).Bind(held => IO.lift(() => Native.Value<Unit>(subject, _ => NativeMethods.rhino_subd_dynamic_display_set(
                new() { document = document.RuntimeSerialNumber, id = subject },
                (ON_Geometry*)held.Map(static subd => Interop.NativeGeometryConstPointer(subd)).IfNone(nint.Zero)), held)))
            .Bracket().OnMainThread;
}

public sealed record SubDSymmetry {
    public Option<Plane> Mirror { get; init; }
    public Option<(Line Axis, uint Count)> Turns { get; init; }
    public bool World { get; init; }

    public static unsafe IO<Option<(SubDSymmetry Symmetry, bool Holds)>> Of(SubD subd)
        => Calls.OnGeometry([subd], IO.lift(() => Native.Value<rhino_subd_symmetry_state>(subd.ObjectType, state =>
                NativeMethods.rhino_subd_symmetry_read((ON_Geometry*)Interop.NativeGeometryConstPointer(subd), state), subd)
            .Found
            .Bind(static found => found.Traverse(static state => Conversions.Known(state.symmetry.kind).Map(kind => (Symmetry: new SubDSymmetry {
                Mirror = Conversions.Present(kind is not rhino_subd_symmetry_kind.rotate, state.symmetry.mirror),
                Turns = Conversions.Present<(Line Axis, uint Count)>(kind is not rhino_subd_symmetry_kind.reflect, (state.symmetry.axis, state.symmetry.rotations)),
                World = state.symmetry.world,
            }, Holds: state.holds))).As())));

    public static unsafe IO<Seq<ComponentIndex>> Sets(SubD subd, Seq<ComponentIndex> components)
        => Scopes.Acquired(Calls.Copied(subd)).Bind(own => IO.lift(() => own.Within(components).Bind(held => Native.Rows<ComponentIndex, ComponentIndex>(own.ObjectType, static row => row, rows => {
            fixed (ComponentIndex* first = held.AsSpan())
                return NativeMethods.rhino_subd_symmetry_sets_read((ON_Geometry*)Interop.NativeGeometryConstPointer(own), first, (nuint)held.Count, *rows);
        }, own)))).Bracket();

    internal Fin<rhino_subd_symmetry> Lowered
        => ((Mirror.IsSome, Turns.IsSome) switch {
            (true, true) => Fin.Succ(rhino_subd_symmetry_kind.reflect_and_rotate),
            (true, false) => rhino_subd_symmetry_kind.reflect,
            (false, true) => rhino_subd_symmetry_kind.rotate,
            (false, false) => Fault.Of(RhinoReason.Missing, nameof(Mirror)),
        }).Map(kind => {
            (Line axis, uint count) = Turns.IfNone(default((Line, uint)));
            return new rhino_subd_symmetry { kind = kind, mirror = Mirror.IfNone(default(Plane)), axis = axis, rotations = count, world = World };
        });
}
