using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripStyle { Unset, Single, Double, HalfLeft, HalfRight }

public readonly union StripOffset(double, Interval);

public readonly union EdgeSharpness(SubDEdgeSharpness, Seq<(uint Edge, SubDEdgeSharpness Sharpness)>, (SubDChain Chain, Interval Range));

public readonly union SubDTag(SubDEdgeTag, SubDVertexTag);

[SmartEnum]
public sealed partial class SubDCleanup {
    public static readonly SubDCleanup Flip = new(renumbers: false, static (subd, _) => Calls.Accepted(subd.Flip));
    public static readonly SubDCleanup MergeCoplanarFaces = new(renumbers: true, static (subd, tolerances) =>
        IO.lift(() => subd.MergeAllCoplanarFaces(tolerances.Absolute, tolerances.Angle)).Map(static _ => unit));
    public static readonly SubDCleanup PackFaces = new(renumbers: false, static (subd, _) => IO.lift(subd.PackFaces).Map(static _ => unit));

    internal bool Renumbers { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Applied(SubD subd, Tolerances tolerances);

    public static implicit operator SubDEdit(SubDCleanup cleanup) => new SubDEdit.Clean(cleanup);
}

public sealed record SubDEditResult(SubD Value, Seq<ComponentIndex> Added, Option<(bool Complete, Seq<(ComponentIndex Source, ComponentIndex Target)> Pairs)> Correspondence = default) : IDisposable {
    public Option<uint> Affected { get; init; }

    public void Dispose() => Value.Dispose();
}

public closed record SubDEdit : GeometryEdit<SubD> {

    // --- [FACES]

    public sealed record Patch(Seq<uint> Edges) : SubDEdit {
        public SubDPatchStyle Style { get; init; } = SubDPatchStyle.Automatic;

        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Bridge(SubDChain From, SubDChain To) : SubDEdit {
        public SubDEdgeTag EdgeTag { get; init; } = SubDEdgeTag.Smooth;

        public SubDEdgeTag BoundaryTag { get; init; } = SubDEdgeTag.Smooth;
    }

    public sealed record Extrude(Seq<ComponentIndex> Components, Transform By) : SubDEdit {
        public bool BoundaryEdges { get; init; }

        public bool PermitNonManifold { get; init; }
    }

    public sealed record Expand(Seq<(uint Edge, bool Reversed)> Edges, StripStyle Style, StripOffset OffsetBy) : SubDEdit {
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

    public sealed record Offset(double Distance) : SubDEdit {
        public bool Solid { get; init; }
    }

    // --- [EDGES]

    public sealed record Weld(SubDChain Kept, SubDChain Dropped) : SubDEdit {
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

    public sealed record SplitEdge(uint Edge) : SubDEdit {
        public Option<Point3d> At { get; init; }
    }

    public sealed record SpinEdge(uint Edge) : SubDEdit {
        public bool Clockwise { get; init; }
    }

    public sealed record MergeConsecutive(uint Kept, uint Dropped) : SubDEdit;

    public sealed record CullDegenerate : SubDEdit;

    public sealed record Sharpen(EdgeSharpness By) : SubDEdit {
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

    public sealed record ControlPoints(params Seq<(uint At, ControlChange Change)> Changes) : SubDEdit;

    public sealed record Interpolate(Seq<(uint Vertex, Point3d To)> Points) : SubDEdit;

    public sealed record Tag(Seq<uint> At, SubDTag Value) : SubDEdit;

    public sealed record Clean(SubDCleanup Cleanup) : SubDEdit;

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

    // --- [APPLICATION]

    public override Step<SubD> Stepped(Conditions conditions) => Step.Then<SubD>(staged => Staged(conditions, staged).Map(static result => result.Value));

    public override IO<Shapes<SubD>> Run(Conditions conditions, SubD subject)
        => Detached(conditions, subject, report: false).Map(static result => new Shapes<SubD>(result.Value));

    public IO<SubDEditResult> Tracked(Conditions conditions, SubD subject) => Detached(conditions, subject, report: true);

    private IO<SubDEditResult> Detached(Conditions conditions, SubD subject, bool report)
        => Calls.OnGeometry([subject], IO.lift(() => Fault.Unless(Chains.ForAll(chain => chain.BelongsTo(subject)), RhinoReason.Mismatched, this))
            .Bind(_ => Staged(conditions, subject, report, detached: true)));

    private Seq<SubDChain> Chains => this switch {
        Bridge bridge => [bridge.From, bridge.To],
        Weld weld => [weld.Kept, weld.Dropped],
        Sharpen { By: ValueTuple<SubDChain, Interval>(var chain, _) } => [chain],
        Patch or Extrude or Expand or SplitFace or FanFace or Subdivide or Offset or Separate or Merge or SplitEdge or SpinEdge
            or MergeConsecutive or CullDegenerate or Tag or Sharpen or Delete or Dissolve or Move or ControlPoints or Interpolate or Clean
            or Symmetric or ProjectToPlane or DeleteOnPlane or FollowSymmetry => [],
    };

    private static Seq<ComponentIndex> Every(SubD subd)
        => (toSeq(subd.Vertices).Map(static vertex => vertex.ComponentIndex())
            + toSeq(subd.Edges).Map(static edge => edge.ComponentIndex())
            + toSeq(subd.Faces).Map(static face => face.ComponentIndex())).Strict();

    private static void SettleEvaluation(SubD staged) {
        staged.UpdateAllTagsAndSectorCoefficients();
        staged.UpdateSurfaceMeshCache(lazyUpdate: true);
    }

    private IO<SubDEditResult> Staged(Conditions conditions, SubD staged, bool report = false, bool detached = false) {
        IO<SubDEditResult> Unchanged<T>(IO<T> edit) => edit.Map(_ => new SubDEditResult(staged, [], Some((true, Seq<(ComponentIndex, ComponentIndex)>()))));

        IO<SubDEditResult> Unmapped<T>(IO<T> edit)
            => from before in IO.lift(() => report && this is not Subdivide { Faces.IsEmpty: true } ? toHashSet(Every(staged)) : HashSet<ComponentIndex>())
               from changed in edit
               select new SubDEditResult(staged, report ? Every(staged).Filter(component => !before.Contains(component)).Strict() : []);

        IO<SubDEditResult> Applied(rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters,
            Seq<(ComponentIndex Component, bool Reversed)> rows = default)
            => IO.lift(() => staged.Within(rows.Map(static row => row.Component))).Bind(_ => Natively(staged, kind, parameters, rows, detached, report));

        IO<SubDEditResult> Joined(rhino_subd_edit_kind kind, SubDChain first, SubDChain second, rhino_subd_edit_parameters parameters)
            => IO.lift(() => Paired(staged, first, second)).Bind(_ => {
                bool complete = this is Weld { RequireAll: true };
                IO<SubDEditResult> edit = Natively(staged, kind, parameters, Directed(first.Edges + second.Edges), detached || complete, report || complete);
                return complete ? Scopes.Transfer(edit, made => IO.lift(Fault.Unless(made.Affected.Exists(count => count == first.Edges.Count),
                    RhinoReason.Declined, (Expected: first.Edges.Count, made.Affected)).Map(_ => made))) : edit;
            });

        IO<Seq<int>> Held(ComponentIndexType kind, Seq<uint> ids) => IO.lift(() => staged.Within(kind, ids.Map(static id => unchecked((int)id))));

        IO<Unit> Retag(params Seq<(Seq<SubDEdge> Edges, SubDEdgeTag Tag)> groups)
            => IO.lift(() => {
                groups.Iter(row => staged.Edges.SetEdgeTags(row.Edges, row.Tag));
                staged.ClearEvaluationCache();
            });

        SubDEditResult Linked(Seq<(ComponentIndex Target, Seq<ComponentIndex> Sources)> rows)
            => report
                ? new(staged, rows.Map(static row => row.Target).Strict(), Some((true, rows.Bind(static row => row.Sources.Map(source => (source, row.Target))).Strict())))
                : new(staged, []);

        static bool Tagged(SubDEdgeTag value) => value is not SubDEdgeTag.Unset && Enum.IsDefined(value);

        static IO<SubDEditResult> Invalid(object value) => IO.fail<SubDEditResult>(Fault.Of(RhinoReason.Invalid, value));

        return this switch {
            Patch patch when !Tagged(patch.EdgeTag) || patch.Style is SubDPatchStyle.Unset || !Enum.IsDefined(patch.Style) => Invalid((patch.Style, patch.EdgeTag)),
            Bridge bridge when !Tagged(bridge.EdgeTag) || !Tagged(bridge.BoundaryTag) => Invalid((bridge.EdgeTag, bridge.BoundaryTag)),
            Weld weld when !Tagged(weld.EdgeTag) => Invalid(weld.EdgeTag),
            Patch patch when Native.Available => Applied(rhino_subd_edit_kind.patch, new() {
                patch = new() { style = (byte)patch.Style, edge_tag = (byte)patch.EdgeTag },
            }, Ids(ComponentIndexType.SubdEdge, patch.Edges)),
            Bridge { EdgeTag: SubDEdgeTag.Smooth } bridge when Native.Available => Joined(rhino_subd_edit_kind.bridge, bridge.From, bridge.To, new() {
                bridge = new() { first_count = (nuint)bridge.From.Edges.Count, edge_tag = (byte)bridge.BoundaryTag },
            }),
            Weld weld when weld.Location is not (>= 0d and <= 1d) => IO.fail<SubDEditResult>(Fault.Of(RhinoReason.OutOfRange, weld.Location)),
            Weld weld => Joined(rhino_subd_edit_kind.weld, weld.Kept, weld.Dropped, new() {
                join = new() { first_count = (nuint)weld.Kept.Edges.Count, weld_location = weld.Location, edge_tag = (byte)weld.EdgeTag },
            }),
            Extrude extrude => Applied(rhino_subd_edit_kind.extrude, new() {
                extrusion = new() { transform = extrude.By, boundary_edges = extrude.BoundaryEdges, permit_non_manifold = extrude.PermitNonManifold },
            }, extrude.Components.Map(static component => (component, false))),
            Expand expand when expand.Style is StripStyle.Unset || !Enum.IsDefined(expand.Style) || expand.OffsetBy is null => Invalid(expand),
            Expand expand => Applied(rhino_subd_edit_kind.expand, new() {
                expansion = new() {
                    style = (byte)expand.Style,
                    offsets = expand.OffsetBy switch { double at => new Interval(at, at), Interval range => range },
                    variable = expand.OffsetBy is Interval,
                    has_color = expand.FaceColor.IsSome,
                    face_color = Native.Argb(Conversions.Unset(expand.FaceColor)),
                },
            }, Directed(expand.Edges)),
            Separate separate => Applied(rhino_subd_edit_kind.separate, default, Ids(ComponentIndexType.SubdEdge, separate.Edges)),
            Merge merge => Applied(rhino_subd_edit_kind.merge, new() {
                merge = new() {
                    distance = merge.Distance, aspect = merge.Aspect, angle = merge.Angle,
                    boundaries = merge.Boundaries, crease_edges = merge.CreaseEdges, smooth_edges = merge.SmoothEdges,
                },
            }),
            SplitEdge split => Applied(rhino_subd_edit_kind.split_edge, new() { point = Conversions.Unset(split.At) }, Ids(ComponentIndexType.SubdEdge, [split.Edge])),
            SpinEdge spin => Applied(rhino_subd_edit_kind.spin_edge, new() { clockwise = spin.Clockwise }, Ids(ComponentIndexType.SubdEdge, [spin.Edge])),
            SplitFace split => Applied(rhino_subd_edit_kind.split_face, new() { split_face = new() { from = split.FromCorner, to = split.ToCorner } }, Ids(ComponentIndexType.SubdFace, [split.Face])),
            FanFace fan => Applied(rhino_subd_edit_kind.fan_face, new() { point = Conversions.Unset(fan.Center) }, Ids(ComponentIndexType.SubdFace, [fan.Face])),
            MergeConsecutive merge => Applied(rhino_subd_edit_kind.merge_consecutive, default, Ids(ComponentIndexType.SubdEdge, [merge.Kept, merge.Dropped])),
            CullDegenerate => Applied(rhino_subd_edit_kind.cull_degenerate, default),
            ProjectToPlane project => Applied(rhino_subd_edit_kind.project_to_plane, new() {
                planar = new() { plane = project.Plane, distance = project.Distance.IfNone(conditions.Tolerances.Absolute) },
            }),
            DeleteOnPlane delete => Applied(rhino_subd_edit_kind.delete_on_plane, new() {
                planar = new() { plane = delete.Plane, distance = delete.Distance.IfNone(conditions.Tolerances.Absolute) },
            }),
            Symmetric symmetric => Applied(rhino_subd_edit_kind.symmetry, new() { symmetry = symmetric.Symmetry.Lowered }),
            FollowSymmetry follow => Applied(rhino_subd_edit_kind.follow_symmetry, new() { permit_topology_change = follow.PermitTopologyChange }, Ids(ComponentIndexType.SubdVertex, follow.Moved)),
            Tag { At.IsEmpty: true, Value: SubDEdgeTag.Smooth } when Native.Available => Applied(rhino_subd_edit_kind.remove_creases, default),
            Offset offset => Calls.Of(() => staged.Offset(offset.Distance, offset.Solid)).Map(made => new SubDEditResult(made, report ? Every(made) : [])),
            _ when detached => EditSequence<SubD>.Stage.Apply(staged, copy => Staged(conditions, copy, report)).Map(static outcome => outcome.Result),
            Patch patch => IO.lift(() => SubDChain.Sorted(staged, patch.Edges).Bind(chains => patch.Style switch {
                SubDPatchStyle.SingleFace when chains is [var loop] && SubDChain.Looped(loop) && loop.Count == patch.Edges.Count && loop.ForAll(static edge => edge.FaceCount is 1)
                    => Fin.Succ(SubDChain.Bounding(loop)),
                SubDPatchStyle.SingleFace => Fault.Of(RhinoReason.Invalid, (patch.Edges, Chains: chains.Count)),
                _ => Fault.Of(RhinoReason.Unavailable, patch.Style),
            })).Bind(loop =>
                from face in Calls.Of(() => staged.Faces.Add(loop))
                from tagged in Retag((loop, patch.EdgeTag))
                select Linked([(face.ComponentIndex(), loop.Map(static edge => edge.ComponentIndex()))])),
            Bridge bridge =>
                from pair in IO.lift(() => Paired(staged, bridge.From, bridge.To))
                let existing = report
                    ? toHashSet(pair.First.Bind(static edge => Seq(edge.VertexFrom, edge.VertexTo)).DistinctBy(static vertex => vertex.Id)
                        .SelectMany(static vertex => vertex.Edges).Select(static edge => edge.Id))
                    : HashSet<uint>()
                let opposite = bridge.To.Closed ? pair.Second.Take(1) + pair.Second.Tail.Rev() : pair.Second.Rev()
                from rungs in pair.First.Map((edge, index) => (From: edge, To: opposite[index], Index: index)).MapM(sides => IO.lift(() => Rung(staged, sides)))
                let bridges = toSeq(rungs.Bind(static rung => Seq(rung.Up, rung.Down)).DistinctBy(static edge => edge.Id)).Strict()
                from tagged in Retag((bridges, bridge.EdgeTag), (pair.First + pair.Second, bridge.BoundaryTag))
                select Linked(bridges.Filter(edge => !existing.Contains(edge.Id)).Map(static edge =>
                        (edge.ComponentIndex(), Seq(edge.VertexFrom.ComponentIndex(), edge.VertexTo.ComponentIndex())))
                    + rungs.Map(static rung => (rung.Face.ComponentIndex(), Seq(rung.From.ComponentIndex(), rung.To.ComponentIndex())))),
            Subdivide divide => Unmapped(Held(ComponentIndexType.SubdFace, divide.Faces).Bind(ids => (ids, divide.Level) switch {
                (_, <= 0) => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, divide.Level)),
                ([], var level) => Calls.Accepted(() => staged.Subdivide(level)),
                (_, 1) => Calls.Accepted(() => staged.Subdivide(ids)),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (divide.Faces, divide.Level))),
            })),
            Clean { Cleanup: { Renumbers: true } cleanup } => Unmapped(cleanup.Applied(staged, conditions.Tolerances)),
            Clean { Cleanup: var cleanup } => Unchanged(cleanup.Applied(staged, conditions.Tolerances)),
            Tag { Value: null } => IO.fail<SubDEditResult>(Fault.Of(RhinoReason.Missing, nameof(SubDTag))),
            Tag { Value: SubDEdgeTag value } when !Tagged(value) => Invalid(value),
            Tag { Value: SubDVertexTag value } when value is SubDVertexTag.Unset || !Enum.IsDefined(value) => Invalid(value),
            Tag { At: var at, Value: SubDEdgeTag value } => Unchanged(Held(ComponentIndexType.SubdEdge, at).Bind(ids => ids.IsEmpty
                ? IO.lift(() => staged.Edges.SetEdgeTags(staged.Edges, value))
                : IO.lift(() => staged.Edges.SetEdgeTags(ids, value)))),
            Tag { At: var at, Value: SubDVertexTag value } => Unchanged(Held(ComponentIndexType.SubdVertex, at).Bind(ids => ids.IsEmpty
                ? IO.lift(() => staged.Vertices.SetVertexTags(staged.Vertices, value))
                : IO.lift(() => staged.Vertices.SetVertexTags(ids, value)))),
            Sharpen sharpen => Unchanged(sharpen.By switch {
                null => IO.fail<uint>(Fault.Of(RhinoReason.Missing, nameof(EdgeSharpness))),
                SubDEdgeSharpness { IsZero: true } => IO.lift(staged.ClearEdgeSharpness),
                SubDEdgeSharpness sharpness => IO.lift(Fault.Unless(sharpness.IsValidOrCrease, RhinoReason.OutOfRange, sharpness))
                    .Bind(_ => IO.lift(() => staged.SetEdgeSharpness(staged.Edges, sharpness, sharpen.PreserveSymmetry))),
                ValueTuple<SubDChain, Interval>(var chain, var range) =>
                    from links in IO.lift(() => chain.On(staged))
                    let values = SubDEdgeSharpness.CreateEdgeChainSharpness(range, links.Count)
                    from paired in IO.lift(Fault.Unless(values.Length == links.Count, RhinoReason.OutOfRange, range))
                    from changed in IO.lift(() => staged.SetEdgeSharpness(links, values, sharpen.PreserveSymmetry))
                    select changed,
                Seq<ValueTuple<uint, SubDEdgeSharpness>> edges =>
                    IO.lift(() => Calls.Each(edges, (row, index) =>
                        (SubDChain.Resolved(staged, row.Item1, index), Fault.Unless(row.Item2.IsValidOrCrease, RhinoReason.OutOfRange, row.Item2, index))
                            .Apply(static (edge, _) => edge).As()))
                    .Map(links => staged.SetEdgeSharpness(links, edges.Map(static row => row.Item2), sharpen.PreserveSymmetry)),
            }),
            Delete delete => Unmapped(IO.lift(() => staged.Within(delete.Components)).Bind(held => Calls.Accepted(() => staged.DeleteComponents(held, delete.MarkDeletedFaceEdges)))),
            Dissolve dissolve => Unmapped(IO.lift(() => staged.Within(dissolve.Components)).Bind(held => Calls.Accepted(() => staged.DissolveOrDeleteComponents(held) > 0))),
            Move move when !move.By.IsValid || move.At is SubDComponentLocation.Unset || !Enum.IsDefined(move.At) => Invalid((move.By, move.At)),
            ControlPoints points =>
                from moved in ControlChange.Moved(points.Changes,
                    id => Conversions.Required(staged.Vertices.Find(id), subject: id).Map(static vertex => vertex.ControlNetPoint),
                    (id, point) => Fault.Unless(staged.Vertices.Find(id).SetControlNetPoint(point, bClearNeighborhoodCache: false), RhinoReason.Declined, id))
                from cleared in when(moved > 0, IO.lift(staged.ClearEvaluationCache)).As()
                select new SubDEditResult(staged, [], Some((true, Seq<(ComponentIndex, ComponentIndex)>()))) { Affected = moved },
            Move move => Unchanged(
                from held in IO.lift(() => staged.Within(move.Components))
                from settled in when(move.At is SubDComponentLocation.Surface, IO.lift(() => SettleEvaluation(staged))).As()
                from moved in IO.lift(() => staged.TransformComponents(held, move.By, move.At))
                from cleared in when(moved > 0, IO.lift(staged.ClearEvaluationCache)).As()
                select cleared),
            Interpolate interpolate => Unchanged(
                from rows in IO.lift(Conversions.Unique(interpolate.Points, static point => point.Vertex))
                from ids in Held(ComponentIndexType.SubdVertex, rows.Map(static row => row.Vertex))
                from points in IO.lift(Calls.Each(rows, static (row, index) =>
                    Fault.Unless(row.To.IsValid, RhinoReason.Invalid, row.To, index).Map(_ => row.To)))
                from settled in IO.lift(() => SettleEvaluation(staged))
                from solved in Calls.Accepted(() => staged.InterpolateSurfacePoints([.. rows.Map(static row => row.Vertex)], [.. points]))
                select solved),
        };
    }

    private static Fin<(Seq<SubDEdge> First, Seq<SubDEdge> Second)> Paired(SubD staged, SubDChain first, SubDChain second)
        => from a in first.On(staged)
           from b in second.On(staged)
           from apart in Fault.Unless(!a.IntersectBy(b.Select(static edge => edge.Id), static edge => edge.Id).Any(), RhinoReason.Repeated, (first, second))
           from paired in Fault.Unless(a.Count == b.Count && first.Closed == second.Closed, RhinoReason.Mismatched, (From: a.Count, To: b.Count))
           from naked in Fault.Unless(a.ForAll(static edge => edge.FaceCount is 1) && b.ForAll(static edge => edge.FaceCount is 1), RhinoReason.Invalid, (first, second))
           select (a, b);

    private static Fin<(SubDEdge From, SubDEdge To, SubDEdge Up, SubDEdge Down, SubDFace Face)> Rung(SubD staged, (SubDEdge From, SubDEdge To, int Index) sides)
        => from up in Optional(staged.Edges.FindOrAdd(sides.From.RelativeVertexTo, sides.To.RelativeVertexFrom)).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Edges), sides.Index))
           from down in Optional(staged.Edges.FindOrAdd(sides.To.RelativeVertexTo, sides.From.RelativeVertexFrom)).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Edges), sides.Index))
           from face in Optional(staged.Faces.Add([sides.From, up, sides.To, down])).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Faces), sides.Index))
           select (sides.From, sides.To, Up: up, Down: down, Face: face);

    private static Seq<(ComponentIndex Component, bool Reversed)> Ids(ComponentIndexType kind, Seq<uint> ids) => ids.Map(id => (new ComponentIndex(kind, unchecked((int)id)), false));

    private static Seq<(ComponentIndex Component, bool Reversed)> Directed(Seq<(uint Edge, bool Reversed)> edges)
        => edges.Map(static row => (new ComponentIndex(ComponentIndexType.SubdEdge, unchecked((int)row.Edge)), row.Reversed));

    private unsafe IO<SubDEditResult> Natively(SubD subject, rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters,
        Seq<(ComponentIndex Component, bool Reversed)> components, bool detached, bool report) {
        rhino_subd_component[] rows = [.. components.Map(static row => new rhino_subd_component {
            type = (int)row.Component.ComponentIndexType, id = row.Component.Index, reversed = row.Reversed,
        })];

        rhino_status Apply(rhino_subd_edit_report* receipt, rhino_rows changes, void** result, int* refused) {
            fixed (rhino_subd_component* first = rows) {
                rhino_subd_edit edit = new() { kind = kind, parameters = parameters, components = first, count = (nuint)rows.Length };
                return ModelingNative.rhino_subd_edit_apply(
                    (void*)(result is null ? Interop.NativeGeometryNonConstPointer(subject) : Interop.NativeGeometryConstPointer(subject)),
                    &edit, receipt, changes, result, refused);
            }
        }

        return report
            ? Shapes<SubD>.Reported(result => Operations.Refusing(refused => Native.Rows<rhino_subd_edit_report, rhino_subd_change, rhino_subd_change>(
                this, static row => row, (receipt, changes) => Apply(receipt, changes, result, refused), subject))
                .Bind(answer => Conversions.Known(answer.Value.correspondence).Map(quality => (answer.Rows, Receipt: answer.Value, Quality: quality))))
                .Map(static outcome => {
                    (Seq<rhino_subd_change> changes, rhino_subd_edit_report receipt, rhino_subd_correspondence_kind quality) = outcome.Report;
                    Seq<ComponentIndex> added = changes.Filter(static row => row.added).Map(static row => row.target).Strict();
                    Seq<(ComponentIndex Source, ComponentIndex Target)> pairs = changes.Filter(static row => row.paired).Map(static row => (row.source, row.target)).Strict();
                    return new SubDEditResult(outcome.Value, added, quality is rhino_subd_correspondence_kind.unknown ? None : Some((quality is rhino_subd_correspondence_kind.exact, pairs))) {
                        Affected = Conversions.Present(receipt.has_affected_count, receipt.affected),
                    };
                })
            : IO.lift(() => Operations.Refusing(refused => detached
                    ? Native.Geometry<SubD>(this, result => Apply(receipt: null, default, (void**)result, refused), subject)
                    : Native.Value<byte>(this, _ => Apply(receipt: null, default, result: null, refused), subject).Map(_ => subject)))
                .Map(static value => new SubDEditResult(value, []));
    }
}

public closed record SubDSymmetry {
    public sealed record Reflection(Plane Mirror) : SubDSymmetry;

    public sealed record Rotation(Line Axis, uint Count) : SubDSymmetry;

    public sealed record ReflectionAndRotation(Plane Mirror, Line Axis, uint Count) : SubDSymmetry;

    public bool World { get; init; }

    public static unsafe IO<Option<(SubDSymmetry Symmetry, bool Holds)>> Of(SubD subd)
        => Calls.OnGeometry([subd], IO.lift(() => Native.Value<rhino_subd_symmetry_state>(subd.ObjectType, state =>
                ModelingNative.rhino_subd_symmetry_read((void*)Interop.NativeGeometryConstPointer(subd), state), subd)
            .Found
            .Bind(static found => found.Traverse(static state => Raised(state.symmetry).Map(symmetry => (Symmetry: symmetry, Holds: state.holds))).As())));

    public static unsafe IO<Seq<ComponentIndex>> Sets(SubD subd, Seq<ComponentIndex> components)
        => Calls.OnGeometry([subd], IO.lift(() => subd.Within(components).Bind(held => Native.Rows<ComponentIndex, ComponentIndex>(subd.ObjectType, static row => row, rows => {
            fixed (ComponentIndex* first = held.AsSpan())
                return ModelingNative.rhino_subd_symmetry_sets_read((void*)Interop.NativeGeometryConstPointer(subd), first, (nuint)held.Count, *rows);
        }, subd))));

    private static Fin<SubDSymmetry> Raised(rhino_subd_symmetry lowered)
        => Conversions.Known(lowered.kind).Map<SubDSymmetry>(kind => kind switch {
            rhino_subd_symmetry_kind.reflect => new Reflection(lowered.mirror) { World = lowered.world },
            rhino_subd_symmetry_kind.rotate => new Rotation(lowered.axis, lowered.rotations) { World = lowered.world },
            rhino_subd_symmetry_kind.reflect_and_rotate => new ReflectionAndRotation(lowered.mirror, lowered.axis, lowered.rotations) { World = lowered.world },
        });

    internal rhino_subd_symmetry Lowered
        => (this switch {
            Reflection { Mirror: var mirror } => new rhino_subd_symmetry { kind = rhino_subd_symmetry_kind.reflect, mirror = mirror },
            Rotation { Axis: var axis, Count: var count } => new rhino_subd_symmetry { kind = rhino_subd_symmetry_kind.rotate, axis = axis, rotations = count },
            ReflectionAndRotation { Mirror: var mirror, Axis: var axis, Count: var count } => new rhino_subd_symmetry {
                kind = rhino_subd_symmetry_kind.reflect_and_rotate, mirror = mirror, axis = axis, rotations = count,
            },
        }) with { world = World };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SubDPreview {
    public static unsafe IO<Unit> Show(RhinoDoc document, Guid subject, Option<SubD> preview)
        => IO.lift(() => Native.Value<Unit>(subject, _ => ModelingNative.rhino_subd_dynamic_display_set(
                new() { document = document.RuntimeSerialNumber, id = subject },
                (void*)preview.Map(static shown => Interop.NativeGeometryConstPointer(shown)).IfNone(nint.Zero)), preview))
            .OnMainThread;
}
