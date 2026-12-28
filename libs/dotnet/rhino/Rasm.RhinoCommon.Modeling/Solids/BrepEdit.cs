using System.ComponentModel;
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

public closed record BrepEdit : GeometryEdit<Brep> {

    // --- [CLEANING]

    public static BrepEdit CapHoles { get; } = new Plain(nameof(CapHoles), static conditions => Step.Then<Brep>(brep => Capped(brep, conditions.Tolerances.Absolute)));
    public static BrepEdit CullUnused { get; } = new Plain(nameof(CullUnused), static _ => Step.Write<Brep>(static brep => IO.lift(brep.Compact)));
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

    public sealed record RebuildEdges(Seq<int> Faces) : BrepEdit {
        [Description("Takes the place of the surface under each face before its edges are drawn on it")]
        public Option<Surface> Surface { get; init; }
        public bool RebuildSharedEdges { get; init; } = true;
        public bool RebuildVertices { get; init; } = true;

        internal Fin<Unit> Drawn(BrepFace face, Option<int> surface, double tolerance, int at)
            => Fault.Unless(surface.ForAll(face.ChangeSurface), RhinoReason.Declined, (nameof(BrepFace.ChangeSurface), Face: face.FaceIndex), at)
                .Bind(_ => Fault.Unless(face.RebuildEdges(tolerance, RebuildSharedEdges, RebuildVertices), RhinoReason.Declined, (nameof(BrepFace.RebuildEdges), Face: face.FaceIndex), at));
    }

    public sealed record SplitFace(int Face, Seq<Curve> Cutters) : BrepEdit;

    public sealed record DeleteFaces(Seq<int> Faces) : BrepEdit;

    public sealed record FlipFaces(Seq<int> Faces) : BrepEdit;

    public sealed record Shrink(Seq<int> Faces) : BrepEdit {
        public BrepFace.ShrinkDisableSide Keep { get; init; } = BrepFace.ShrinkDisableSide.ShrinkAllSides;
        [Description("Ends the surface at the outermost edge itself, on every side")]
        public bool ToEdge { get; init; }

        internal Fin<Unit> Shrunk(BrepFace face, int at)
            => ToEdge
                ? Fault.Unless(face.ShrinkSurfaceToEdge(), RhinoReason.Declined, (nameof(BrepFace.ShrinkSurfaceToEdge), Face: face.FaceIndex), at)
                : Fault.Unless(face.ShrinkFace(Keep), RhinoReason.Declined, (nameof(BrepFace.ShrinkFace), Face: face.FaceIndex), at);
    }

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

    [Description("Two faces on one plane or one cylinder, one face with its coplanar neighbors, or without faces every pair of coplanar neighbors")]
    public sealed record MergeFaces : BrepEdit {
        public Seq<int> Faces { get; init; }
    }

    [Description("Moves a face by a distance along its outward normal")]
    public sealed record PushPull(int Face, double Distance) : BrepEdit {
        [Description("Turns or shifts the face before the distance is added")]
        public Transform Placement { get; init; } = Transform.Identity;
        [Description("Extends the neighbors until they meet the moved face, which Rhino does between planes alone. Otherwise the body the face passes through is added or taken away")]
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
                       from extended in Calls.Of(() => brep.PushPullExtend(Face, Transform.Translation(Distance * normal) * Placement, tolerance))
                       select extended)
                   select pushed;
        }

        private IO<Brep> Extruded(Conditions conditions, Brep brep, BrepFace face, Point3d inside, Vector3d normal) {
            double tolerance = conditions.Tolerances.Absolute;
            Vector3d along = Distance * normal + new Vector3d(Placement.M03, Placement.M13, Placement.M23);
            return (from moving in IO.lift(Fault.Unless((Placement.IsIdentity || Placement.IsTranslation) && double.Abs(along * normal) > tolerance,
                        RhinoReason.Unsupported, (nameof(Extend), Distance, Placement)))
                    from body in Scopes.Acquired(!Placement.IsIdentity || face.IsPlanar(tolerance) ? Swept() : Offset(1d) | @catch(static error => !error.WasCancelled, _ => Offset(-1d)))
                    from pushed in new SolidBoolean(along * normal > 0d ? SetOperation.Union : SetOperation.Difference).With(conditions,
                        along * normal > 0d ? new Operands<Brep>([brep, body]) : new Operands<Brep>([brep], Seq(body)), static made => made.Only)
                    select pushed).Bracket();

            IO<Brep> Swept() => use(() => new LineCurve(inside, inside + along)).Bind(path => new Extrude(path) { Faces = [Face] }.Extruded(brep)).Bracket();

            IO<Brep> Offset(double side)
                => Scopes.Transfer(Calls.Of(() => Brep.CreateFromOffsetFace(face, side * Distance, tolerance, bothSides: false, createSolid: true)), body =>
                    IO.lift(() => Fault.Unless(body.IsSolid && body.IsPointInside(inside + along / 2d, tolerance, strictlyIn: false), RhinoReason.Declined, (nameof(Extend), Face)))
                        .Bind(_ => Outward(body)));
        }
    }

    // --- [EDGES]

    public sealed record ReplaceEdges(Seq<int> Edges, BrepReplaceEdgeMethod Method) : BrepEdit {
        [Description("What takes the place of the edges where the method is a curve")]
        public Option<Curve> Path { get; init; }
    }

    public sealed record SplitEdge(int Edge, Seq<double> Parameters) : BrepEdit;

    public sealed record MergeEdges : BrepEdit {
        public Option<int> Edge { get; init; }
    }

    public sealed record JoinEdges(Seq<(int First, int Second)> Pairs) : BrepEdit;

    [Description("Makes one vertex of each group of vertices, and one edge of each group of edges")]
    public sealed record Combine(Seq<Seq<int>> Vertices, Seq<Seq<int>> Edges) : BrepEdit {
        [Description("Refuses a result in which some group stayed apart")]
        public bool Complete { get; init; } = true;

        internal static Fin<Seq<int>> Marked(Brep brep, ComponentIndexType kind, int count, Seq<Seq<int>> groups)
            => from single in Conversions.Unique(groups.Flatten().Strict(), static member => member)
               from held in brep.Within(kind, single)
               let marks = toHashMap(groups.Map(static (members, at) => members.Map(member => (member, at + 1))).Flatten())
               select toSeq(Range(0, count)).Map(index => marks.Find(index).IfNone(groups.Count + 1 + index)).Strict();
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

    [Description("The body a brep passes through along a path, from its open edges or from the faces chosen")]
    public sealed record Extrude(Curve Path) : BrepEdit {
        public Seq<int> Faces { get; init; }
        [Description("Extrudes one loop of a face alone, in place of faces")]
        public Option<int> Loop { get; init; }
        public bool Cap { get; init; } = true;

        internal IO<Brep> Extruded(Brep brep)
            => (from held in IO.lift(() => (brep.Within(ComponentIndexType.BrepFace, Faces), brep.Within(ComponentIndexType.BrepLoop, Loop.ToSeq()))
                    .Apply(static (whole, single) => (Faces: whole, Loop: single.Head)).As())
                from stated in IO.lift(Fault.Unless(Faces.IsEmpty || Loop.IsNone, RhinoReason.Unsupported, (Faces, Loop)))
                let loop = held.Loop.Map(index => brep.Loops[index])
                let faces = loop.Map(static found => Seq(found.Face.FaceIndex)).IfNone(held.Faces)
                from alone in faces.IsEmpty ? IO.pure(brep) : Scopes.Acquired(Calls.Of(() => brep.DuplicateSubBrep(faces)))
                from made in Scopes.Transfer(loop.Match(
                    Some: found => Calls.Of(() => alone.Faces[0].Loops[found.Face.Loops.TakeWhile(other => other.LoopIndex != found.LoopIndex).Count()].CreateExtrusion(Path, Cap)),
                    None: () => Calls.Of(() => alone.CreateExtrusion(Path, Cap))), Outward)
                select made).Bracket();
    }

    public sealed record ExtrudeToPoint(int Face, Point3d Apex) : BrepEdit;

    public sealed record ChangeSeam(int Face, SurfaceDirection Direction, double At) : BrepEdit;

    // --- [APPLICATION]

    internal override bool SelfContained => this is not (RebuildEdges { Surface.IsSome: true } or SplitFace or ReplaceEdges { Path.IsSome: true } or Extrude);

    public override unsafe Step<Brep> Stepped(Conditions conditions) {
        (double tolerance, double angle) = (conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
        return this switch {
            Plain plain => plain.Steps(conditions),
            RebuildEdges { Faces: var faces, Surface: var surface } rebuild => Step.Write<Brep>(brep => Calls.OnGeometry([.. surface.ToSeq()],
                from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                from added in IO.lift(() => surface.Traverse(made => Conversions.Required(Conversions.Present(brep.AddSurface(made)))).As())
                from drawn in IO.lift(() => Calls.Each(held, (face, at) => rebuild.Drawn(brep.Faces[face], added, tolerance, at)))
                select unit)),
            SplitFace split => Step.Then<Brep>(brep => Calls.OnGeometry([.. split.Cutters],
                IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [split.Face])).Bind(_ => Calls.Of(() => brep.Faces[split.Face].Split(split.Cutters, tolerance))))),
            DeleteFaces { Faces: var faces } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                .Bind(held => Calls.Of(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Except(held))))),
            FlipFaces { Faces: var faces } => Step.Write<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces)
                .Map(held => held.Iter(face => brep.Faces[face].OrientationIsReversed ^= true)))),
            Shrink { ToEdge: true, Keep: not BrepFace.ShrinkDisableSide.ShrinkAllSides } => Refused(RhinoReason.Unsupported),
            Shrink shrink => Step.Write<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, shrink.Faces)
                .Bind(held => Calls.Each(held, (face, at) => shrink.Shrunk(brep.Faces[face], at))).Map(static _ => unit))),
            Untrim trim => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, trim.Faces))
                .Bind(faces => EditStage.InPlace<Brep>().Apply(brep, faces.Map(face =>
                    Modified(current => trim.KeepHoles ? current.UntrimOuterLoop(face) : current.UntrimFace(face, tolerance))).Strict()))),
            RefitTrim refit => Step.Then<Brep>(brep => refit.Rejoined(conditions, brep)),
            RemoveHoles { Loops.IsNone: true } => Modified(brep => brep.RemoveHoles(tolerance)),
            RemoveHoles { Loops: var loops } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepLoop, loops.IfNone([]))
                    .Bind(held => Calls.Each(held, (loop, at) => brep.Loops[loop].LoopType switch {
                        BrepLoopType.Inner => Fin.Succ(new ComponentIndex(ComponentIndexType.BrepLoop, loop)),
                        var type => Fault.Of(RhinoReason.Mismatched, (Loop: loop, Type: type), at),
                    })))
                .Bind(inner => Calls.Of(() => brep.RemoveHoles(inner, tolerance)))),
            SplitKinks { Compact: var compact } => Step.Of<Brep>(brep => brep.Faces.SplitKinkyFaces(angle, compact)),
            SplitTangents { Aggressive: var aggressive } => Step.Of<Brep>(brep => brep.Faces.SplitFacesAtTangents(aggressive)),
            SplitClosed { MinimumDegree: var degree } => Step.Of<Brep>(brep => brep.Faces.SplitClosedFaces(degree)),
            MergeFaces { Faces: [] } => Step.Of<Brep>(brep => brep.MergeCoplanarFaces(tolerance, angle)),
            MergeFaces { Faces: [var only] } => Step.At<Brep>(ComponentIndexType.BrepFace, [only], (brep, _) => brep.MergeCoplanarFaces(only, tolerance, angle)),
            MergeFaces { Faces: [var first, var second] } => Step.At<Brep>(ComponentIndexType.BrepFace, [first, second], (brep, _) =>
                brep.MergeCoplanarFaces(first, second, tolerance, angle) || brep.MergeCylindricalFaces(first, second, tolerance, angle)),
            MergeFaces => Refused(RhinoReason.Mismatched),
            PushPull push => Step.Then<Brep>(brep => push.Pushed(conditions, brep)),
            ReplaceEdges { Path: var path, Method: var method } when path.IsSome != (method is BrepReplaceEdgeMethod.Curve) => Refused(RhinoReason.Mismatched),
            ReplaceEdges { Edges: var edges, Method: var method, Path: var path } => Step.Then<Brep>(brep => Calls.OnGeometry([.. path.ToSeq()],
                IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges)).Bind(held => Calls.Of(() => brep.ReplaceEdge(held, method, path.ValueUnsafe(), tolerance))))),
            SplitEdge split => Step.Write<Brep>(brep =>
                from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [split.Edge]))
                let domain = brep.Edges[split.Edge].Domain
                from parameters in IO.lift(Calls.Each(split.Parameters, (at, index) => Fault.Unless(domain.IncludesParameter(at), RhinoReason.OutOfRange, (domain, at), index)))
                from splitAt in IO.lift(() => Fault.Unless(brep.Edges.SplitEdgeAtParameters(split.Edge, split.Parameters) > 0, RhinoReason.Declined, split))
                from compacted in IO.lift(brep.Compact)
                select unit),
            MergeEdges { Edge: var edge } => edge
                .Map(held => Step.At<Brep>(ComponentIndexType.BrepEdge, [held], (brep, _) => brep.Edges.MergeEdge(held, angle) >= 0))
                .IfNone(() => Step.Count<Brep>(brep => brep.Edges.MergeAllEdges(angle), static merged => merged >= 0)),
            JoinEdges { Pairs: var pairs } => Step.Write<Brep>(brep =>
                from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, pairs.Bind(static pair => Seq(pair.First, pair.Second))))
                from joined in IO.lift(() => pairs.Map(static (pair, index) => (Pair: pair, Index: index)).FoldM(unit, (_, row) =>
                    Fault.Unless(brep.JoinEdges(row.Pair.First, row.Pair.Second, tolerance, compact: false), RhinoReason.Declined, row.Pair, row.Index)).As())
                from compacted in IO.lift(brep.Compact)
                select unit),
            Combine combine => Step.Then<Brep>(brep =>
                (from marks in IO.lift(() => (Combine.Marked(brep, ComponentIndexType.BrepVertex, brep.Vertices.Count, combine.Vertices),
                     Combine.Marked(brep, ComponentIndexType.BrepEdge, brep.Edges.Count, combine.Edges)).Apply(static (points, sides) => (Vertices: points, Edges: sides)).As())
                 from made in Scopes.Captured(IO.lift(() => Native.Value<(nint Address, bool Complete)>(combine, output => {
                     fixed (int* vertices = marks.Vertices.AsSpan(), edges = marks.Edges.AsSpan()) {
                         rhino_brep_edit edit = new() {
                             kind = rhino_brep_edit_kind.combine,
                             data = new() {
                                 combine = new() {
                                     vertex_marks = vertices, edge_marks = edges, tolerance = tolerance,
                                     vertex_count = (nuint)marks.Vertices.Count, edge_count = (nuint)marks.Edges.Count,
                                 },
                             },
                         };
                         return ModelingNative.rhino_brep_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(brep), &edit, (ON_Geometry**)&output->Address, &output->Complete);
                     }
                 }, brep).Map(static output => (Piece: Native.AdoptedGeometry(output.Address), output.Complete))), static output => [output.Piece])
                 from solid in IO.lift(Calls.Validated<Brep>(made.Piece, combine))
                 from accepted in IO.lift(Fault.Unless(made.Complete || !combine.Complete, RhinoReason.Declined, combine))
                 select solid).BracketFail()),
            CollapseEdge { Edge: var edge, Vertex: var vertex, CloseTrimGap: var close } => Step.Then<Brep>(brep => IO.lift(() => (
                    brep.Within(ComponentIndexType.BrepEdge, [edge]), brep.Within(ComponentIndexType.BrepVertex, vertex.ToSeq())).Apply(static (_, _) => unit).As())
                .Bind(_ => Applied(brep, new() {
                    kind = rhino_brep_edit_kind.collapse_edge,
                    data = new() { collapse = new() { edge = edge, vertex = Conversions.Unset(vertex), close_trim_gap = close } },
                }))),
            DisconnectEdge { Edge: var edge } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [edge]))
                .Bind(_ => Applied(brep, new() { kind = rhino_brep_edit_kind.disconnect_edge, data = new() { edge = edge } }))),
            Unnest { Edges: false, Trims: false } => Refused(RhinoReason.OutOfRange),
            Unnest { Edges: var edges, Trims: var trims, SingleSegments: var single } => Step.Then<Brep>(brep => Applied(brep, new() {
                kind = rhino_brep_edit_kind.unnest,
                data = new() {
                    unnest = new() { curves = !trims ? rhino_unnest_curves.edges : edges ? rhino_unnest_curves.both : rhino_unnest_curves.trims, extract_single_segments = single },
                },
            })),
            Move move => Step.Write<Brep>(brep => IO.lift(() => brep.Within(move.Components)).Bind(held => Calls.Accepted(() => brep.TransformComponent(
                held, move.By, tolerance, move.TimeLimit.Map(static span => span.TotalSeconds).IfNone(0d), move.MultipleThreads)))),
            Extrude extrusion => Step.Then<Brep>(brep => Calls.OnGeometry([extrusion.Path], extrusion.Extruded(brep))),
            ExtrudeToPoint { Face: var face, Apex: var apex } => Step.Then<Brep>(brep => (
                from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                from alone in Scopes.Acquired(Calls.Of(() => brep.Faces[face].DuplicateFace(duplicateMeshes: false)))
                from made in Scopes.Transfer(Calls.Of(() => alone.Faces[0].CreateExtrusionToPoint(apex)), Outward)
                select made).Bracket()),
            ChangeSeam { Face: var face, Direction.Index: var direction, At: var at } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                .Bind(_ => Calls.Of(() => Brep.ChangeSeam(brep.Faces[face], direction, at, tolerance)))),
        };
    }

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

    private Step<Brep> Refused(RhinoReason reason) => Step.Then<Brep>(_ => IO.fail<Brep>(Fault.Of(reason, this)));

    private unsafe IO<Brep> Applied(Brep brep, rhino_brep_edit edit)
        => IO.lift(() => Native.Geometry<Brep>(this, made => {
            rhino_brep_edit request = edit;
            return ModelingNative.rhino_brep_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(brep), &request, (ON_Geometry**)made, complete: null);
        }, brep));
}
