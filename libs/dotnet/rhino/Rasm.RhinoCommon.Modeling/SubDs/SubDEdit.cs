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

public enum StripStyle { Single, Double, HalfLeft, HalfRight }

public readonly union StripOffset(double, Interval);

public readonly union EdgeSharpness(SubDEdgeSharpness, Seq<(uint Edge, SubDEdgeSharpness Sharpness)>);

public closed record SubDCorrespondence {
    public sealed record Exact(Seq<(ComponentIndex Source, ComponentIndex Target)> Pairs) : SubDCorrespondence;

    public sealed record Partial(Seq<(ComponentIndex Source, ComponentIndex Target)> Pairs) : SubDCorrespondence;

    public sealed record Unknown : SubDCorrespondence;
}

public sealed record SubDEditResult(SubD Value, Seq<ComponentIndex> Added, SubDCorrespondence Correspondence);

// --- [MODELS] --------------------------------------------------------------------------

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

    public sealed record SpinEdge(uint Edge) : SubDEdit {
        public bool Clockwise { get; init; }
    }

    public sealed record MergeConsecutive(uint Kept, uint Dropped) : SubDEdit;

    public sealed record CullDegenerate : SubDEdit;

    public sealed record Tag(Seq<uint> Edges, SubDEdgeTag Value) : SubDEdit;

    public sealed record TagVertices(Seq<uint> Vertices, SubDVertexTag Value) : SubDEdit;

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

    public override Step<SubD> Stepped(Conditions conditions) => Step.Then<SubD>(staged => Staged(conditions, staged).Map(static result => result.Value));

    public IO<SubDEditResult> Tracked(Conditions conditions, SubD subject)
        => this switch {
            Offset or Subdivide { Faces.IsEmpty: true } => Run(conditions, subject).Bind(static made => made.Only)
                .Map(static value => new SubDEditResult(value, Every(value), new SubDCorrespondence.Unknown())),
            Subdivide { Faces.IsEmpty: false } or MergeCoplanar or Dissolve => EditStage.Geometry<SubD>().Apply(subject, staged =>
                from before in IO.lift(() => toHashSet(Every(staged)))
                from changed in Staged(conditions, staged)
                select (Added: Every(changed.Value).Filter(component => !before.Contains(component)).Strict(),
                    Correspondence: (SubDCorrespondence)new SubDCorrespondence.Unknown()))
                .Map(static outcome => new SubDEditResult(outcome.Value, outcome.Result.Added, outcome.Result.Correspondence)),
            not (Offset or Subdivide or MergeCoplanar or Dissolve) => EditStage.Geometry<SubD>().Apply(subject, staged =>
                Staged(conditions, staged, report: true).Map(static changed => (changed.Added, changed.Correspondence)))
                .Map(static outcome => new SubDEditResult(outcome.Value, outcome.Result.Added, outcome.Result.Correspondence)),
        };

    public IO<(SubD Value, Seq<ComponentIndex> Added)> Adding(Conditions conditions, SubD subject)
        => Tracked(conditions, subject).Map(static result => (result.Value, result.Added));

    private static Seq<ComponentIndex> Every(SubD subd)
        => (toSeq(subd.Vertices).Map(static vertex => vertex.ComponentIndex())
            + toSeq(subd.Edges).Map(static edge => edge.ComponentIndex())
            + toSeq(subd.Faces).Map(static face => face.ComponentIndex())).Strict();

    private static void SettleEvaluation(SubD staged) {
        staged.UpdateAllTagsAndSectorCoefficients();
        staged.UpdateSurfaceMeshCache(lazyUpdate: true);
    }

    private IO<SubDEditResult> Staged(Conditions conditions, SubD staged, bool report = false) {
        IO<SubDEditResult> Unchanged<T>(IO<T> edit) => edit.Map(_ => new SubDEditResult(staged, [], new SubDCorrespondence.Exact([])));

        IO<SubDEditResult> Unmapped<T>(IO<T> edit) => edit.Map(_ => new SubDEditResult(staged, [], new SubDCorrespondence.Unknown()));

        IO<SubDEditResult> Applied(rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters,
            Seq<(ComponentIndex Component, bool Reversed)> rows = default)
            => IO.lift(() => staged.Within(rows.Map(static row => row.Component)).Bind(_ => Natively(staged, kind, parameters, rows, report)))
                .Map(result => new SubDEditResult(staged, result.Added, result.Correspondence));

        IO<Seq<int>> Held(ComponentIndexType kind, Seq<uint> ids) => IO.lift(() => staged.Within(kind, ids.Map(static id => unchecked((int)id))));

        static bool Tagged(SubDEdgeTag value) => value is not SubDEdgeTag.Unset && Enum.IsDefined(value);

        static IO<SubDEditResult> Invalid(object value) => IO.fail<SubDEditResult>(Fault.Of(RhinoReason.Invalid, value));

        return this switch {
            Patch patch when !Tagged(patch.EdgeTag) || patch.Style is SubDPatchStyle.Unset || !Enum.IsDefined(patch.Style) => Invalid((patch.Style, patch.EdgeTag)),
            Bridge bridge when !Tagged(bridge.EdgeTag) || !Tagged(bridge.BoundaryTag) => Invalid((bridge.EdgeTag, bridge.BoundaryTag)),
            Weld weld when !Tagged(weld.EdgeTag) => Invalid(weld.EdgeTag),
            Patch patch when Native.Available => Applied(rhino_subd_edit_kind.patch, new() {
                patch = new() { style = (byte)patch.Style, edge_tag = (byte)patch.EdgeTag },
            }, Ids(ComponentIndexType.SubdEdge, patch.Edges)),
            Patch patch => IO.lift(() => SubDChain.Sorted(staged, patch.Edges).Bind(chains => patch.Style switch {
                SubDPatchStyle.SingleFace when chains is [var loop] && SubDChain.Looped(loop) && loop.Count == patch.Edges.Count && loop.ForAll(static edge => edge.FaceCount is 1)
                    => Fin.Succ(SubDChain.Bounding(loop)),
                SubDPatchStyle.SingleFace => Fault.Of(RhinoReason.Invalid, (patch.Edges, Chains: chains.Count)),
                _ => Fault.Of(RhinoReason.Unavailable, patch.Style),
            })).Bind(loop =>
                from face in Calls.Of(() => staged.Faces.Add(loop))
                from tagged in IO.lift(() => {
                    staged.Edges.SetEdgeTags(loop, patch.EdgeTag);
                    staged.ClearEvaluationCache();
                    return unit;
                })
                let faceIndex = face.ComponentIndex()
                select new SubDEditResult(
                    staged,
                    Seq(faceIndex),
                    new SubDCorrespondence.Exact(loop.Map(edge => (edge.ComponentIndex(), faceIndex)).Strict()))),
            Bridge bridge => IO.lift(() => Paired(staged, bridge.From, bridge.To).Bind<SubDEditResult>(pair => {
                HashSet<uint> existingEdges = report
                    ? toHashSet((pair.First + pair.Second)
                        .SelectMany(static edge => Seq(edge.VertexFrom, edge.VertexTo))
                        .DistinctBy(static vertex => vertex.Id)
                        .SelectMany(static vertex => Enumerable.Range(0, vertex.EdgeCount).Select(vertex.EdgeAt))
                        .Select(static edge => edge.Id))
                    : HashSet<uint>();
                Seq<SubDEdge> opposite = bridge.To.Closed ? pair.Second.Take(1) + pair.Second.Tail.Rev() : pair.Second.Rev();
                return Calls.Each(pair.First, (edge, index) => Rung(staged, (edge, opposite[index], index))).Map(rungs => {
                    Seq<SubDEdge> bridges = toSeq(rungs.Bind(static rung => Seq(rung.Up, rung.Down)).DistinctBy(static edge => edge.Id)).Strict();
                    staged.Edges.SetEdgeTags(bridges, bridge.EdgeTag);
                    staged.Edges.SetEdgeTags(pair.First + pair.Second, bridge.BoundaryTag);
                    staged.ClearEvaluationCache();
                    return report ? Mapped() : new SubDEditResult(staged, [], new SubDCorrespondence.Exact([]));

                    SubDEditResult Mapped() {
                        Seq<SubDEdge> addedBridges = bridges.Filter(edge => !existingEdges.Contains(edge.Id)).Strict();
                        HashSet<uint> addedBridgeIds = toHashSet(addedBridges.Map(static edge => edge.Id));
                        Seq<ComponentIndex> added = (addedBridges.Map(static edge => edge.ComponentIndex()) + rungs.Map(static rung => rung.Face.ComponentIndex())).Strict();
                        Seq<(ComponentIndex Source, ComponentIndex Target)> facePairs = rungs
                            .Bind(static rung => Seq((rung.From.ComponentIndex(), rung.Face.ComponentIndex()), (rung.To.ComponentIndex(), rung.Face.ComponentIndex())));
                        Seq<(ComponentIndex Source, ComponentIndex Target)> edgePairs = toSeq(rungs
                            .Bind(rung => (addedBridgeIds.Contains(rung.Up.Id)
                                    ? Seq((rung.From.RelativeVertexTo.ComponentIndex(), rung.Up.ComponentIndex()), (rung.To.RelativeVertexFrom.ComponentIndex(), rung.Up.ComponentIndex()))
                                    : Seq<(ComponentIndex, ComponentIndex)>())
                                + (addedBridgeIds.Contains(rung.Down.Id)
                                    ? Seq((rung.To.RelativeVertexTo.ComponentIndex(), rung.Down.ComponentIndex()), (rung.From.RelativeVertexFrom.ComponentIndex(), rung.Down.ComponentIndex()))
                                    : Seq<(ComponentIndex, ComponentIndex)>()))
                            .Distinct());
                        return new SubDEditResult(staged, added, new SubDCorrespondence.Exact((facePairs + edgePairs).Strict()));
                    }
                });
            })),
            Weld weld => IO.lift(() => Paired(staged, weld.Kept, weld.Dropped)
                    .Bind(_ => Fault.Unless(weld.Location is >= 0d and <= 1d, RhinoReason.OutOfRange, weld.Location))
                    .Bind(_ => Natively(staged, rhino_subd_edit_kind.weld, new() {
                        join = new() { first_count = (nuint)weld.Kept.Edges.Count, weld_location = weld.Location, edge_tag = (byte)weld.EdgeTag },
                    }, Directed(weld.Kept.Edges + weld.Dropped.Edges), report)))
                .Map(result => new SubDEditResult(staged, result.Added, result.Correspondence)),
            Extrude extrude => Applied(rhino_subd_edit_kind.extrude, new() {
                extrusion = new() { transform = extrude.By, boundary_edges = extrude.BoundaryEdges, permit_non_manifold = extrude.PermitNonManifold },
            }, extrude.Components.Map(static component => (component, false))),
            Expand expand when !Enum.IsDefined(expand.Style) => Invalid(expand.Style),
            Expand expand => Applied(rhino_subd_edit_kind.expand, new() {
                expansion = new() {
                    style = expand.Style switch {
                        StripStyle.Single => 1,
                        StripStyle.Double => 2,
                        StripStyle.HalfLeft => 3,
                        StripStyle.HalfRight => 4,
                    },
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
            Subdivide divide => Unmapped(Held(ComponentIndexType.SubdFace, divide.Faces).Bind(ids => (ids, divide.Level) switch {
                (_, <= 0) => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, divide.Level)),
                ([], var level) => Calls.Accepted(() => staged.Subdivide(level)),
                (_, 1) => Calls.Accepted(() => staged.Subdivide(ids)),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (divide.Faces, divide.Level))),
            })),
            MergeCoplanar => Unmapped(IO.lift(() => staged.MergeAllCoplanarFaces(conditions.Tolerances.Absolute, conditions.Tolerances.Angle))),
            PackFaces => Unchanged(IO.lift(staged.PackFaces)),
            Offset offset => Calls.Of(() => staged.Offset(offset.Distance, offset.Solid)).Map(static made => new SubDEditResult(made, [], new SubDCorrespondence.Unknown())),
            Tag { Edges.IsEmpty: true, Value: SubDEdgeTag.Smooth } when Native.Available => Applied(rhino_subd_edit_kind.remove_creases, default),
            Tag tag when !Tagged(tag.Value) => Invalid(tag.Value),
            TagVertices tag when tag.Value is SubDVertexTag.Unset || !Enum.IsDefined(tag.Value) => Invalid(tag.Value),
            Tag tag => Unchanged(Held(ComponentIndexType.SubdEdge, tag.Edges).Bind(ids => ids.IsEmpty
                ? IO.lift(() => staged.Edges.SetEdgeTags(staged.Edges, tag.Value))
                : IO.lift(() => staged.Edges.SetEdgeTags(ids, tag.Value)))),
            TagVertices tag => Unchanged(Held(ComponentIndexType.SubdVertex, tag.Vertices).Bind(ids => ids.IsEmpty
                ? IO.lift(() => staged.Vertices.SetVertexTags(staged.Vertices, tag.Value))
                : IO.lift(() => staged.Vertices.SetVertexTags(ids, tag.Value)))),
            Sharpen sharpen => Unchanged(sharpen.By switch {
                SubDEdgeSharpness { IsZero: true } => IO.lift(staged.ClearEdgeSharpness),
                SubDEdgeSharpness sharpness => IO.lift(Fault.Unless(sharpness.IsValidOrCrease, RhinoReason.OutOfRange, sharpness))
                    .Bind(_ => IO.lift(() => staged.SetEdgeSharpness(staged.Edges, sharpness, sharpen.PreserveSymmetry))),
                Seq<ValueTuple<uint, SubDEdgeSharpness>> edges =>
                    from ids in Held(ComponentIndexType.SubdEdge, edges.Map(static row => row.Item1))
                    from values in IO.lift(Calls.Each(edges, static (row, index) =>
                        Fault.Unless(row.Item2.IsValidOrCrease, RhinoReason.OutOfRange, row.Item2, index).Map(_ => row.Item2)))
                    from changed in IO.lift(() => staged.SetEdgeSharpness(ids.Map(id => staged.Edges.Find(id)), values, sharpen.PreserveSymmetry))
                    select changed,
            }),
            Delete delete => Unmapped(IO.lift(() => staged.Within(delete.Components)).Bind(held => Calls.Accepted(() => staged.DeleteComponents(held, delete.MarkDeletedFaceEdges)))),
            Dissolve dissolve => Unmapped(IO.lift(() => staged.Within(dissolve.Components)).Bind(held => Calls.Accepted(() => staged.DissolveOrDeleteComponents(held) > 0))),
            Move move when !move.By.IsValid || move.At is SubDComponentLocation.Unset || !Enum.IsDefined(move.At) => Invalid((move.By, move.At)),
            Move move => Unchanged(IO.lift(() => staged.Within(move.Components)).Bind(held => IO.lift(() => {
                if (move.At is SubDComponentLocation.Surface) SettleEvaluation(staged);
                return staged.TransformComponents(held, move.By, move.At);
            }))),
            Interpolate interpolate => Unchanged(
                from rows in IO.lift(Conversions.Unique(interpolate.Points, static point => point.Vertex))
                from ids in Held(ComponentIndexType.SubdVertex, rows.Map(static row => row.Vertex))
                from points in IO.lift(Calls.Each(rows, static (row, index) =>
                    Fault.Unless(row.To.IsValid, RhinoReason.Invalid, row.To, index).Map(_ => row.To)))
                from settled in IO.lift(() => {
                    SettleEvaluation(staged);
                    return unit;
                })
                from solved in Calls.Accepted(() => staged.InterpolateSurfacePoints([.. rows.Map(static row => row.Vertex)], [.. points]))
                select solved),
            Flip => Unchanged(Calls.Accepted(staged.Flip)),
        };
    }

    // --- [COMPONENTS]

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

    private unsafe Fin<(Seq<ComponentIndex> Added, SubDCorrespondence Correspondence)> Natively(SubD staged, rhino_subd_edit_kind kind, rhino_subd_edit_parameters parameters,
        Seq<(ComponentIndex Component, bool Reversed)> components, bool report) {
        rhino_subd_component[] rows = [.. components.Map(static row => new rhino_subd_component {
            type = (int)row.Component.ComponentIndexType, id = row.Component.Index, reversed = row.Reversed,
        })];
        rhino_status Apply(rhino_rows changes, rhino_subd_correspondence_kind* correspondence) {
            fixed (rhino_subd_component* first = rows) {
                rhino_subd_edit edit = new() { kind = kind, parameters = parameters, components = first, count = (nuint)rows.Length };
                return ModelingNative.rhino_subd_edit_apply_tracked((void*)Interop.NativeGeometryNonConstPointer(staged), &edit, changes, correspondence);
            }
        }

        return report
            ? Native.Rows<rhino_subd_correspondence_kind, rhino_subd_change, rhino_subd_change>(
                    this, static row => row, (correspondence, changes) => Apply(changes, correspondence), staged)
                .Bind(static outcome => Conversions.Known(outcome.Value).Map(kind => {
                    Seq<ComponentIndex> added = outcome.Rows.Filter(static row => row.added).Map(static row => row.target).Strict();
                    Seq<(ComponentIndex Source, ComponentIndex Target)> pairs = outcome.Rows.Filter(static row => row.paired).Map(static row => (row.source, row.target)).Strict();
                    SubDCorrespondence correspondence = kind switch {
                        rhino_subd_correspondence_kind.exact => new SubDCorrespondence.Exact(pairs),
                        rhino_subd_correspondence_kind.partial => new SubDCorrespondence.Partial(pairs),
                        rhino_subd_correspondence_kind.unknown => new SubDCorrespondence.Unknown(),
                    };
                    return (added, correspondence);
                }))
            : Native.Value<byte>(this, _ => Apply(default, correspondence: null), staged)
                .Map(static _ => (Seq<ComponentIndex>(), (SubDCorrespondence)new SubDCorrespondence.Unknown()));
    }
}

public closed record SubDSymmetry {
    public bool World { get; init; }

    public sealed record Reflection(Plane Mirror) : SubDSymmetry;

    public sealed record Rotation(Line Axis, uint Count) : SubDSymmetry;

    public sealed record ReflectionAndRotation(Plane Mirror, Line Axis, uint Count) : SubDSymmetry;

    // --- [READS]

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

    // --- [LOWERING]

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
        => IO.lift(() => Native.Value<Unit>(subject, _ => ModelingNative.rhino_subd_preview_set(
                new() { document = document.RuntimeSerialNumber, id = subject },
                (void*)preview.Map(static shown => Interop.NativeGeometryConstPointer(shown)).IfNone(nint.Zero)), preview))
            .OnMainThread;
}
