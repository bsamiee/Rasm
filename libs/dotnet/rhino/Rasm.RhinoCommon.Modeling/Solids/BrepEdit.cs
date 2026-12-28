using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union EdgeReplacement(BrepReplaceEdgeMethod, Curve);

public readonly union FaceMove(Transform, double);

public closed record BrepEdit : GeometryEdit<Brep> {

    // --- [CLEANING]

    public static BrepEdit CapHoles { get; } = new Plain(nameof(CapHoles), static conditions => Step.Then<Brep>(brep => Capped(brep, conditions.Tolerances.Absolute)));
    public static BrepEdit CullUnused { get; } = new Plain(nameof(CullUnused), static _ => Step.Of<Brep>(static brep =>
        brep.CullUnusedFaces() && brep.CullUnusedLoops() && brep.CullUnusedTrims() && brep.CullUnusedEdges()
        && brep.CullUnusedVertices() && brep.CullUnused3dCurves() && brep.CullUnused2dCurves() && brep.CullUnusedSurfaces()));
    public static BrepEdit Flip { get; } = new Plain(nameof(Flip), static _ => Step.Write<Brep>(static brep => IO.lift(brep.Flip)));
    public static BrepEdit JoinNakedEdges { get; } = new Plain(nameof(JoinNakedEdges), static conditions =>
        Step.Count<Brep>(brep => brep.JoinNakedEdges(conditions.Tolerances.Absolute), static joined => joined >= 0));
    public static BrepEdit PrepareForBooleans { get; } = new Plain(nameof(PrepareForBooleans), static conditions => Step.Of<Brep>(brep => brep.PrepareForBooleans(conditions.Tolerances.Angle)));
    public static BrepEdit RemoveFins { get; } = new Plain(nameof(RemoveFins), static _ => Step.Of<Brep>(static brep => brep.RemoveFins()));
    public static BrepEdit RemoveMicroEdges { get; } = new Plain(nameof(RemoveMicroEdges), static conditions =>
        Step.Count<Brep>(brep => brep.Edges.RemoveNakedMicroEdges(conditions.Tolerances.Absolute, cleanUp: true), static removed => removed >= 0));
    public static BrepEdit RemoveSlits { get; } = new Plain(nameof(RemoveSlits), static _ => Step.Of<Brep>(static brep => brep.Faces.RemoveSlits()));
    public static BrepEdit Repair { get; } = new Plain(nameof(Repair), static conditions => Step.Of<Brep>(brep => brep.Repair(conditions.Tolerances.Absolute)));
    public static BrepEdit SplitBipolarFaces { get; } = new Plain(nameof(SplitBipolarFaces), static _ => Step.Of<Brep>(static brep => brep.Faces.SplitBipolarFaces()));
    public static BrepEdit Standardize { get; } = new Plain(nameof(Standardize), static _ => Step.Write<Brep>(static brep => IO.lift(brep.Standardize).Bind(_ => IO.lift(brep.Compact))));
    public static BrepEdit Straighten { get; } = new Plain(nameof(Straighten), static conditions => Fitted(conditions.Tolerances, rhino_fit_kind.straighten, IO.pure));

    private sealed record Plain(string Name, Func<Conditions, Step<Brep>> Steps) : BrepEdit {
        public override string ToString() => Name;
    }

    // --- [FACES]

    public closed record Rebuild : BrepEdit {
        public bool RebuildSharedEdges { get; init; } = true;
        public bool RebuildVertices { get; init; } = true;

        internal bool Rebuilt(BrepFace face, double tolerance) => face.RebuildEdges(tolerance, RebuildSharedEdges, RebuildVertices);
    }

    public sealed record ReplaceSurface(int Face, Surface Surface) : Rebuild;

    public sealed record RebuildEdges(Seq<int> Faces) : Rebuild;

    public sealed record SplitFace(int Face, Seq<Curve> Cutters) : BrepEdit;

    public sealed record DeleteFaces(Seq<int> Faces) : BrepEdit;

    public sealed record FlipFaces(Seq<int> Faces) : BrepEdit;

    public sealed record Shrink(Seq<int> Faces) : BrepEdit {
        public BrepFace.ShrinkDisableSide Keep { get; init; } = BrepFace.ShrinkDisableSide.ShrinkAllSides;
    }

    public sealed record ShrinkToEdge(int Face) : BrepEdit;

    public sealed record Untrim(Seq<int> Faces) : BrepEdit {
        public bool KeepHoles { get; init; }
    }

    public sealed record RefitTrim(int Face, int Edge, Seq<double> Knots) : BrepEdit {
        public int Degree { get; init; } = 3;

        public bool BezierSections { get; init; }

        public IO<Shapes<Brep>> Fitted(Conditions conditions, Brep brep)
            => Fit(conditions, brep).Map(static made => new Shapes<Brep>(made.Piece) {
                Findings = made.Deviation.Map(static Finding (line) => new Finding.Deviation(line.Length) { Between = line }).ToSeq(),
            });

        private IO<(Brep Piece, Option<Line> Deviation)> Fit(Conditions conditions, Brep brep)
            => Calls.OnGeometry([brep],
                (from bounded in IO.lift(() => (brep.Within(ComponentIndexType.BrepFace, [Face]), brep.Within(ComponentIndexType.BrepEdge, [Edge]))
                    .Apply(static (_, _) => unit).As())
                 from degree in IO.lift(Fault.Unless(Degree >= 0, RhinoReason.OutOfRange, Degree))
                 from knots in IO.lift(Calls.Each(Knots, static (knot, index) => Fault.Unless(knot is >= 0d and <= 1d, RhinoReason.OutOfRange, knot, index)))
                 from answer in Scopes.Captured(() => (
                     Refit: brep.Faces[Face].RefitTrim(brep.Edges[Edge], Knots, Degree, BezierSections,
                         conditions.Tolerances.Absolute, out Line deviation, out RefitTrimFailure failure),
                     Deviation: deviation, Failure: failure), static result => [result.Refit])
                 from piece in IO.lift(() => answer.Refit is { } refit
                     ? Calls.Validated<Brep>(refit, this)
                     : Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(answer.Failure))))
                 select (piece, Conversions.Present(answer.Deviation))).BracketFail());

        internal IO<Brep> Rejoined(Conditions conditions, Brep brep)
            => brep.Faces.Count is 1
                ? Fit(conditions, brep).Map(static fit => fit.Piece)
                : (from fit in Scopes.Captured(Fit(conditions, brep), static fit => [fit.Piece])
                   let tolerance = conditions.Tolerances.Absolute + fit.Deviation.Map(static line => line.Length).IfNone(0d)
                   from joined in Scopes.Transfer(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Where(other => other != Face)), rest =>
                       from appended in IO.lift(() => rest.Append(fit.Piece))
                       from count in IO.lift(() => rest.JoinNakedEdges(tolerance))
                       from accepted in IO.lift(Fault.Unless(count >= 0, RhinoReason.Declined, Face))
                       select rest)
                   select joined).Bracket();
    }

    public sealed record RemoveHoles : BrepEdit {
        public Option<Seq<int>> Loops { get; init; }
    }

    public sealed record SplitKinks : BrepEdit {
        public bool Compact { get; init; } = true;
    }

    public sealed record SplitTangents : BrepEdit {
        public bool Aggressive { get; init; } = true;
    }

    public sealed record SplitClosed(int MinimumDegree) : BrepEdit;

    public sealed record MergeCoplanar : BrepEdit {
        public Seq<int> Faces { get; init; }
    }

    public sealed record MergeCylinders(int First, int Second) : BrepEdit;

    public sealed record PushPull(int Face, FaceMove By) : BrepEdit {
        public bool Extend { get; init; } = true;

        internal IO<Brep> Pushed(Conditions conditions, Brep brep) {
            double tolerance = conditions.Tolerances.Absolute;
            return from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [Face]))
                   let face = brep.Faces[Face]
                   from inside in IO.lift(() => face.InteriorPoint())
                   from normal in IO.lift(() => Fault.Unless(face.ClosestPoint(inside, out double u, out double v), RhinoReason.Declined, Face).Map(_ => face.OrientedNormalAt(u, v)))
                   from pushed in !Extend ? Extruded(conditions, brep, face, inside, normal) : (
                       from flat in IO.lift(() => Face.Cons(toSeq(face.AdjacentFaces())).Filter(at => !brep.Faces[at].IsPlanar(tolerance)).Strict() is { IsEmpty: false } curved
                           ? Fault.Of(RhinoReason.Mismatched, (nameof(Extend), Curved: curved))
                           : Fin.Succ(unit))
                       from extended in Calls.Of(() => brep.PushPullExtend(Face, By switch {
                           Transform move => move,
                           double distance => Transform.Translation(distance * normal),
                           null => Transform.Unset,
                       }, tolerance))
                       select extended)
                   select pushed;
        }

        private IO<Brep> Extruded(Conditions conditions, Brep brep, BrepFace face, Point3d inside, Vector3d normal) {
            double tolerance = conditions.Tolerances.Absolute;
            Vector3d along = By switch {
                Transform { IsTranslation: true } move => new Vector3d(move.M03, move.M13, move.M23),
                double distance => distance * normal,
                Transform or null => Vector3d.Zero,
            };
            return (from moving in IO.lift(Fault.Unless(double.Abs(along * normal) > tolerance, RhinoReason.Unsupported, (nameof(Extend), By)))
                    from body in Scopes.Acquired(By is Transform || face.IsPlanar(tolerance) ? Swept() : Offset(1d) | @catch(static error => !error.WasCancelled, _ => Offset(-1d)))
                    from pushed in new SolidBoolean(along * normal > 0d ? SetOperation.Union : SetOperation.Difference).With(conditions,
                        along * normal > 0d ? new Operands<Brep>([brep, body]) : new Operands<Brep>([brep], Seq(body)), static made => made.Only)
                    select pushed).Bracket();

            IO<Brep> Swept() => use(() => new LineCurve(inside, inside + along)).Bind(path => new FaceExtrusion.Along(path).Run(conditions, face)).Bracket();

            IO<Brep> Offset(double side)
                => Scopes.Transfer(Calls.Of(() => Brep.CreateFromOffsetFace(face, side * along * normal, tolerance, bothSides: false, createSolid: true)), body =>
                    IO.lift(() => Fault.Unless(body.IsSolid && body.IsPointInside(inside + along / 2d, tolerance, strictlyIn: false), RhinoReason.Declined, (nameof(Extend), Face)))
                        .Bind(_ => Outward(body)));
        }
    }

    // --- [EDGES]

    public sealed record ReplaceEdges(Seq<int> Edges, EdgeReplacement By) : BrepEdit;

    public sealed record SplitEdge(int Edge, Seq<double> Parameters) : BrepEdit;

    public sealed record MergeEdges : BrepEdit {
        public Option<int> Edge { get; init; }
    }

    public sealed record JoinEdges(Seq<(int First, int Second)> Pairs) : BrepEdit;

    public sealed record Combine(Seq<int> Vertices, Seq<int> Edges) : BrepEdit {
        public bool Complete { get; init; } = true;
    }

    public sealed record CollapseEdge(int Edge) : BrepEdit {
        public Option<int> Vertex { get; init; }

        public bool CloseTrimGap { get; init; } = true;
    }

    public sealed record DisconnectEdge(int Edge) : BrepEdit;

    public sealed record Unnest : BrepEdit {
        public bool SingleSegments { get; init; }

        public bool Edges { get; init; } = true;

        public bool Trims { get; init; } = true;
    }

    // --- [BREPS]

    public sealed record Move(Seq<ComponentIndex> Components, Transform By) : BrepEdit {
        public Option<NodaTime.Duration> TimeLimit { get; init; }

        public bool MultipleThreads { get; init; } = true;
    }

    public sealed record Extrude(Curve Path) : BrepEdit {
        public bool Capped { get; init; } = true;
    }

    public sealed record ChangeSeam(int Face, SurfaceDirection Direction, double At) : BrepEdit;

    // --- [APPLICATION]

    internal override bool SelfContained => this is not (ReplaceSurface or SplitFace or ReplaceEdges or Extrude);

    public override unsafe Step<Brep> Stepped(Conditions conditions)
        => this switch {
            ReplaceSurface replace => Step.Write<Brep>(brep => Calls.OnGeometry([replace.Surface],
                from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [replace.Face]))
                from index in IO.lift(() => Conversions.Required(Conversions.Present(brep.AddSurface(replace.Surface))))
                let face = brep.Faces[replace.Face]
                from rebuilt in IO.lift(() => Fault.Unless(face.ChangeSurface(index) && replace.Rebuilt(face, conditions.Tolerances.Absolute),
                    RhinoReason.Declined, (replace.Face, Surface: index)))
                select unit)),
            RebuildEdges rebuild => Step.At<Brep>(ComponentIndexType.BrepFace, rebuild.Faces, (brep, held) =>
                held.ForAll(face => rebuild.Rebuilt(brep.Faces[face], conditions.Tolerances.Absolute))),
            SplitFace split => Step.Then<Brep>(brep => Calls.OnGeometry([.. split.Cutters],
                IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [split.Face]))
                    .Bind(_ => Calls.Of(() => brep.Faces[split.Face].Split(split.Cutters, conditions.Tolerances.Absolute))))),
            DeleteFaces { Faces: var faces } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                .Bind(held => Calls.Of(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Except(held))))),
            FlipFaces { Faces: var faces } => Step.Write<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces)
                .Map(held => held.Iter(face => brep.Faces[face].OrientationIsReversed ^= true)))),
            Shrink { Faces: var faces, Keep: var keep } => Step.At<Brep>(ComponentIndexType.BrepFace, faces,
                (brep, held) => held.ForAll(face => brep.Faces[face].ShrinkFace(keep))),
            ShrinkToEdge { Face: var face } => Step.At<Brep>(ComponentIndexType.BrepFace, [face], (brep, _) => brep.Faces[face].ShrinkSurfaceToEdge()),
            Untrim trim => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, trim.Faces))
                .Bind(faces => EditStage.InPlace<Brep>().Apply(brep, faces.Map(face => Modified(current => trim.KeepHoles
                    ? current.UntrimOuterLoop(face)
                    : current.UntrimFace(face, conditions.Tolerances.Absolute))).Strict()))),
            RefitTrim refit => Step.Then<Brep>(brep => refit.Rejoined(conditions, brep)),
            RemoveHoles { Loops: var loops } => loops
                .Map(held => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepLoop, held)
                        .Bind(inner => Calls.Each(inner, (loop, at) => brep.Loops[loop].LoopType switch {
                            BrepLoopType.Inner => Fin.Succ(new ComponentIndex(ComponentIndexType.BrepLoop, loop)),
                            var type => Fault.Of(RhinoReason.Mismatched, (Loop: loop, Type: type), at),
                        })))
                    .Bind(inner => Calls.Of(() => brep.RemoveHoles(inner, conditions.Tolerances.Absolute)))))
                .IfNone(() => Modified(brep => brep.RemoveHoles(conditions.Tolerances.Absolute))),
            SplitKinks { Compact: var compact } => Step.Of<Brep>(brep => brep.Faces.SplitKinkyFaces(conditions.Tolerances.Angle, compact)),
            SplitTangents { Aggressive: var aggressive } => Step.Of<Brep>(brep => brep.Faces.SplitFacesAtTangents(aggressive)),
            SplitClosed { MinimumDegree: var degree } => Step.Of<Brep>(brep => brep.Faces.SplitClosedFaces(degree)),
            MergeCoplanar { Faces: [] } => Step.Of<Brep>(brep => brep.MergeCoplanarFaces(conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces: [var face] } => Step.At<Brep>(ComponentIndexType.BrepFace, [face], (brep, _) =>
                brep.MergeCoplanarFaces(face, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces: [var first, var second] } => Step.At<Brep>(ComponentIndexType.BrepFace, [first, second], (brep, _) =>
                brep.MergeCoplanarFaces(first, second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces.Count: var count } => Step.Then<Brep>(_ => IO.fail<Brep>(Fault.Of(RhinoReason.Mismatched, (nameof(MergeCoplanar), count)))),
            MergeCylinders { First: var first, Second: var second } => Step.At<Brep>(ComponentIndexType.BrepFace, [first, second], (brep, _) =>
                brep.MergeCylindricalFaces(first, second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            PushPull push => Step.Then<Brep>(brep => push.Pushed(conditions, brep)),
            ReplaceEdges { Edges: var edges, By: var by } => Step.Then<Brep>(brep => by switch {
                Curve path => Calls.OnGeometry([path], Retrimmed(brep, edges, BrepReplaceEdgeMethod.Curve, path, conditions.Tolerances.Absolute)),
                BrepReplaceEdgeMethod method => Retrimmed(brep, edges, method, path: null, conditions.Tolerances.Absolute),
                null => IO.fail<Brep>(Fault.Of(RhinoReason.Missing, nameof(EdgeReplacement))),
            }),
            SplitEdge split => Step.Write<Brep>(brep =>
                from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [split.Edge]))
                let domain = brep.Edges[split.Edge].Domain
                from parameters in IO.lift(Calls.Each(split.Parameters, (at, index) => Fault.Unless(domain.IncludesParameter(at), RhinoReason.OutOfRange, (domain, at), index)))
                from splitAt in IO.lift(() => Fault.Unless(brep.Edges.SplitEdgeAtParameters(split.Edge, split.Parameters) > 0, RhinoReason.Declined, split))
                from compacted in IO.lift(brep.Compact)
                select unit),
            MergeEdges { Edge: var edge } => edge
                .Map(held => Step.At<Brep>(ComponentIndexType.BrepEdge, [held], (brep, _) => brep.Edges.MergeEdge(held, conditions.Tolerances.Angle) >= 0))
                .IfNone(() => Step.Count<Brep>(brep => brep.Edges.MergeAllEdges(conditions.Tolerances.Angle), static merged => merged >= 0)),
            JoinEdges { Pairs: var pairs } => Step.Write<Brep>(brep =>
                from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, pairs.Bind(static pair => Seq(pair.First, pair.Second))))
                from joined in IO.lift(() => pairs.Map(static (pair, index) => (Pair: pair, Index: index)).FoldM(unit, (_, row) =>
                    Fault.Unless(brep.JoinEdges(row.Pair.First, row.Pair.Second, conditions.Tolerances.Absolute, compact: false), RhinoReason.Declined, row.Pair, row.Index)).As())
                from compacted in IO.lift(brep.Compact)
                select unit),
            Combine combine => Step.Then<Brep>(brep =>
                (from bounded in IO.lift(() => Fault.Unless(combine.Vertices.Count == brep.Vertices.Count && combine.Edges.Count == brep.Edges.Count, RhinoReason.Mismatched,
                    (Vertices: (combine.Vertices.Count, brep.Vertices.Count), Edges: (combine.Edges.Count, brep.Edges.Count))))
                 from made in Scopes.Captured(IO.lift(() => Native.Value<(nint Address, bool Complete)>(combine, output => {
                     fixed (int* vertices = combine.Vertices.AsSpan(), edges = combine.Edges.AsSpan()) {
                         rhino_brep_edit edit = new() {
                             kind = rhino_brep_edit_kind.combine,
                             data = new() {
                                 combine = new() {
                                     vertex_marks = vertices, edge_marks = edges, vertex_count = (nuint)combine.Vertices.Count, edge_count = (nuint)combine.Edges.Count,
                                     tolerance = conditions.Tolerances.Absolute,
                                 },
                             },
                         };
                         return ModelingNative.rhino_brep_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(brep), &edit, (ON_Geometry**)&output->Address, &output->Complete);
                     }
                 }, brep).Map(static output => (Piece: Native.AdoptedGeometry(output.Address), output.Complete))), static output => [output.Piece])
                 from solid in IO.lift(Calls.Validated<Brep>(made.Piece, combine))
                 from accepted in IO.lift(Fault.Unless(made.Complete || !combine.Complete, RhinoReason.Declined, (combine.Vertices, combine.Edges)))
                 select solid).BracketFail()),
            CollapseEdge collapse => Step.Then<Brep>(brep => IO.lift(() => (brep.Within(ComponentIndexType.BrepEdge, [collapse.Edge]),
                brep.Within(ComponentIndexType.BrepVertex, collapse.Vertex.ToSeq()))
                    .Apply(static (_, _) => unit).As())
                .Bind(_ => Applied(brep, new() {
                    kind = rhino_brep_edit_kind.collapse_edge,
                    data = new() { collapse = new() { edge = collapse.Edge, vertex = Conversions.Unset(collapse.Vertex), close_trim_gap = collapse.CloseTrimGap } },
                }))),
            DisconnectEdge { Edge: var edge } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [edge]))
                .Bind(_ => Applied(brep, new() { kind = rhino_brep_edit_kind.disconnect_edge, data = new() { edge = edge } }))),
            Unnest { Edges: false, Trims: false } unnest => Step.Then<Brep>(_ => IO.fail<Brep>(Fault.Of(RhinoReason.OutOfRange, unnest))),
            Unnest unnest => Step.Then<Brep>(brep => Applied(brep, new() {
                kind = rhino_brep_edit_kind.unnest,
                data = new() {
                    unnest = new() {
                        curves = unnest is { Edges: true, Trims: true } ? rhino_unnest_curves.both : unnest.Edges ? rhino_unnest_curves.edges : rhino_unnest_curves.trims,
                        extract_single_segments = unnest.SingleSegments,
                    },
                },
            })),
            Plain plain => plain.Steps(conditions),
            Move move => Step.Write<Brep>(brep => IO.lift(() => brep.Within(move.Components))
                .Bind(held => Calls.Accepted(() => brep.TransformComponent(
                    held, move.By, conditions.Tolerances.Absolute, move.TimeLimit.Map(static span => span.TotalSeconds).IfNone(0d), move.MultipleThreads)))),
            Extrude extrusion => Step.Then<Brep>(brep => Calls.OnGeometry([extrusion.Path],
                Scopes.Transfer(Calls.Of(() => brep.CreateExtrusion(extrusion.Path, extrusion.Capped)), Outward))),
            ChangeSeam { Face: var face, Direction.Index: var direction, At: var at } =>
                Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                    .Bind(_ => Calls.Of(() => Brep.ChangeSeam(brep.Faces[face], direction, at, conditions.Tolerances.Absolute)))),
        };

    internal static IO<Brep> Outward(Brep made) => when(made.SolidOrientation is BrepSolidOrientation.Inward, IO.lift(made.Flip)).As().Map(_ => made);

    internal static IO<Seq<Brep>> Outward(IO<Seq<Brep>> make, Option<double> cap, bool requireSolid = false)
        => Scopes.Captured(make, static pieces => pieces.AsEnumerable()).Bind(pieces => pieces.MapM(piece => cap.Filter(_ => !piece.IsSolid).Match(
            Some: tolerance =>
                from capped in Scopes.Acquired(Capped(piece, tolerance))
                from released in IO.lift(piece.Dispose)
                from closed in IO.lift(Fault.Unless(!requireSolid || capped.IsSolid, RhinoReason.Declined, nameof(Brep.IsSolid)))
                select capped,
            None: () => Outward(piece)))).BracketFail();

    internal static IO<Brep> Capped(Brep brep, double tolerance) => Scopes.Transfer(Calls.Of(() => brep.CapPlanarHoles(tolerance)), Outward);

    private static IO<Brep> Retrimmed(Brep brep, Seq<int> edges, BrepReplaceEdgeMethod method, Curve? path, double tolerance)
        => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges)).Bind(held => Calls.Of(() => brep.ReplaceEdge(held, method, path, tolerance)));

    private static unsafe IO<Brep> Applied(Brep brep, rhino_brep_edit edit)
        => IO.lift(() => Native.Geometry<Brep>(edit.kind, made => {
            rhino_brep_edit request = edit;
            return ModelingNative.rhino_brep_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(brep), &request, (ON_Geometry**)made, complete: null);
        }, brep));
}
