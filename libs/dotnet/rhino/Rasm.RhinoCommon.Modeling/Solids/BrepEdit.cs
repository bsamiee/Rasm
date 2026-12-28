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

[Flags]
public enum FaceBreaks {
    None = 0,
    Kinks = 1,
    Tangents = 2,
    Closed = 4,
    Poles = 8,
}

[Description("What only a solid or a sheet of joined faces has. Every other change is a GeometryEdit")]
public closed record BrepEdit : GeometryEdit {

    // --- [CLEANING]

    public static BrepEdit CapHoles { get; } = new Plain(nameof(CapHoles), static conditions => Step.Then<Brep>(brep => Capped(brep, conditions.Tolerances.Absolute)));
    public static BrepEdit CullUnused { get; } = new Plain(nameof(CullUnused), static _ => Step.Write<Brep>(static brep => IO.lift(brep.Compact)));
    public static BrepEdit JoinNakedEdges { get; } = new Plain(nameof(JoinNakedEdges), static conditions =>
        Step.Count<Brep>(brep => brep.JoinNakedEdges(conditions.Tolerances.Absolute), static joined => joined >= 0));
    public static BrepEdit PrepareForBooleans { get; } = new Plain(nameof(PrepareForBooleans), static conditions => Step.Of<Brep>(brep => brep.PrepareForBooleans(conditions.Tolerances.Angle)));
    public static BrepEdit RemoveFins { get; } = new Plain(nameof(RemoveFins), static _ => Step.Of<Brep>(static brep => brep.RemoveFins()));
    public static BrepEdit RemoveMicroEdges { get; } = new Plain(nameof(RemoveMicroEdges), static conditions =>
        Step.Count<Brep>(brep => brep.Edges.RemoveNakedMicroEdges(conditions.Tolerances.Absolute, cleanUp: true), static removed => removed >= 0));
    public static BrepEdit RemoveSlits { get; } = new Plain(nameof(RemoveSlits), static _ => Step.Of<Brep>(static brep => brep.Faces.RemoveSlits()));
    public static BrepEdit Standardize { get; } = new Plain(nameof(Standardize), static _ => Step.Write<Brep>(static brep => IO.lift(brep.Standardize).Bind(_ => IO.lift(brep.Compact))));

    private sealed record Plain(string Name, Func<Conditions, Step<Brep>> Change) : BrepEdit {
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

    public sealed record RefitTrim(int Face, int Edge, Seq<double> RailKnots) : BrepEdit {
        public int Degree { get; init; } = 3;
        public bool BezierSections { get; init; }

        internal override Option<IO<EditShapes>> Reported(Conditions conditions, GeometryBase subject)
            => subject is Brep brep ? Rejoined(conditions, brep).Map(static made => new EditShapes(made.Piece) {
                Findings = made.Deviation.Map(static Finding (line) => new Finding.Deviation(line.Length) { Between = line }).ToSeq(),
            }) : None;

        private IO<(Brep Piece, Option<Line> Deviation)> Refitted(Conditions conditions, Brep brep)
            => Calls.OnGeometry([brep],
                (from bounded in IO.lift(() => (brep.Within(ComponentIndexType.BrepFace, [Face]), brep.Within(ComponentIndexType.BrepEdge, [Edge]))
                    .Apply(static (_, _) => unit).As())
                 from degree in IO.lift(Fault.Unless(Degree >= 0, RhinoReason.OutOfRange, Degree))
                 from knots in IO.lift(Calls.Each(RailKnots, static (knot, index) => Fault.Unless(knot is >= 0d and <= 1d, RhinoReason.OutOfRange, knot, index)))
                 from answer in Scopes.Captured(() => (
                     Refit: brep.Faces[Face].RefitTrim(brep.Edges[Edge], RailKnots, Degree, BezierSections,
                         conditions.Tolerances.Absolute, out Line deviation, out RefitTrimFailure failure),
                     Deviation: deviation, Failure: failure), static result => [result.Refit])
                 from piece in IO.lift(() => answer.Refit is { } refit
                     ? Calls.Validated<Brep>(refit, this)
                     : Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(answer.Failure))))
                 select (piece, Conversions.Present(answer.Deviation))).BracketFail());

        internal IO<(Brep Piece, Option<Line> Deviation)> Rejoined(Conditions conditions, Brep brep)
            => brep.Faces.Count is 1
                ? Refitted(conditions, brep)
                : (from fit in Scopes.Captured(Refitted(conditions, brep), static fit => [fit.Piece])
                   let tolerance = conditions.Tolerances.Absolute + fit.Deviation.Map(static line => line.Length).IfNone(0d)
                   from joined in Scopes.Transfer(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Where(other => other != Face)), rest =>
                       from appended in IO.lift(() => rest.Append(fit.Piece))
                       from count in IO.lift(() => rest.JoinNakedEdges(tolerance))
                       from accepted in IO.lift(Fault.Unless(count >= 0, RhinoReason.Declined, Face))
                       select rest)
                   select (joined, fit.Deviation)).Bracket();
    }

    [Description("Divides every face at its kinks, at its tangents, where it closes on itself or between its poles")]
    public sealed record SplitFaces(FaceBreaks At) : BrepEdit {
        [Description("Takes out what the division leaves unused")]
        public bool Compact { get; init; } = true;
        [Description("Divides also at tangents a face hardly shows")]
        public bool Aggressive { get; init; } = true;
        [Description("Least degree of a closed face that is divided, so 2 keeps one of straight pieces whole")]
        public int MinimumDegree { get; init; } = 1;
    }

    [Description("Moves a face by a distance along its outward normal")]
    public sealed record PushPull(int Face, double Distance) : BrepEdit {
        [Description("Turns or shifts the face before the distance is added")]
        public Transform Placement { get; init; } = Transform.Identity;
        [Description("Extends the neighbors until they meet the moved face, which Rhino does between planes alone. Otherwise the body the face passes through is added or taken away")]
        public bool ExtendNeighbors { get; init; } = true;

        internal IO<Brep> Pushed(Conditions conditions, Brep brep) {
            double tolerance = conditions.Tolerances.Absolute;
            return from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [Face]))
                   let face = brep.Faces[Face]
                   from inside in IO.lift(() => face.InteriorPoint())
                   from normal in IO.lift(() => Fault.Unless(face.ClosestPoint(inside, out double u, out double v), RhinoReason.Declined, Face).Map(_ => face.OrientedNormalAt(u, v)))
                   from pushed in !ExtendNeighbors ? Extruded(conditions, brep, face, inside, normal) : (
                       from flat in IO.lift(() => Face.Cons(toSeq(face.AdjacentFaces())).Filter(at => !brep.Faces[at].IsPlanar(tolerance)).Strict() is { IsEmpty: false } curved
                           ? Fault.Of(RhinoReason.Mismatched, (nameof(ExtendNeighbors), Curved: curved))
                           : Fin.Succ(unit))
                       from extended in Calls.Of(() => brep.PushPullExtend(Face, Transform.Translation(Distance * normal) * Placement, tolerance))
                       select extended)
                   select pushed;
        }

        private IO<Brep> Extruded(Conditions conditions, Brep brep, BrepFace face, Point3d inside, Vector3d normal) {
            double tolerance = conditions.Tolerances.Absolute;
            Vector3d along = Distance * normal + new Vector3d(Placement.M03, Placement.M13, Placement.M23);
            return (from moving in IO.lift(Fault.Unless((Placement.IsIdentity || Placement.IsTranslation) && double.Abs(along * normal) > tolerance,
                        RhinoReason.Unsupported, (nameof(ExtendNeighbors), Distance, Placement)))
                    from body in Scopes.Acquired(!Placement.IsIdentity || face.IsPlanar(tolerance) ? Swept() : Offset(1d) | @catch(static error => !error.WasCancelled, _ => Offset(-1d)))
                    from pushed in new SolidBoolean(along * normal > 0d ? SetOperation.Union : SetOperation.Difference).With(conditions,
                        along * normal > 0d ? new Operands<Brep>([brep, body]) : new Operands<Brep>([brep], Seq(body)), static made => made.Only)
                    select pushed).Bracket();

            IO<Brep> Swept() => use(() => new LineCurve(inside, inside + along)).Bind(path => new Extrude(path) { Parts = [new ComponentIndex(ComponentIndexType.BrepFace, Face)] }.Bodied(brep)).Bracket();

            IO<Brep> Offset(double side)
                => Scopes.Transfer(Calls.Of(() => Brep.CreateFromOffsetFace(face, side * Distance, tolerance, bothSides: false, createSolid: true)), body =>
                    IO.lift(() => Fault.Unless(body.IsSolid && body.IsPointInside(inside + along / 2d, tolerance, strictlyIn: false), RhinoReason.Declined, (nameof(ExtendNeighbors), Face)))
                        .Bind(_ => Outward(body)));
        }
    }

    // --- [EDGES]

    public sealed record ReplaceEdges(Seq<int> Edges, BrepReplaceEdgeMethod Method) : BrepEdit {
        [Description("What takes the place of the edges where the method is a curve")]
        public Option<Curve> Path { get; init; }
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

    public sealed record DisconnectEdge(int Edge) : BrepEdit;

    public sealed record Unnest : BrepEdit {
        public bool SingleSegments { get; init; }
        public bool Edges { get; init; } = true;
        public bool Trims { get; init; } = true;
    }

    // --- [APPLICATION]

    internal override bool SelfContained => this is not (RebuildEdges { Surface.IsSome: true } or SplitFace or ReplaceEdges { Path.IsSome: true });

    internal override unsafe Option<Step<Brep>> OnBrep(Conditions conditions) {
        (double tolerance, double angle) = (conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
        return this switch {
            Plain plain => plain.Change(conditions),
            RebuildEdges { Faces: var faces, Surface: var surface } rebuild => Step.Write<Brep>(brep => Calls.OnGeometry([.. surface.ToSeq()],
                from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                from added in IO.lift(() => surface.Traverse(made => Conversions.Required(Conversions.Present(brep.AddSurface(made)))).As())
                from drawn in IO.lift(() => Calls.Each(held, (face, at) => rebuild.Drawn(brep.Faces[face], added, tolerance, at)))
                select unit)),
            SplitFace split => Step.Then<Brep>(brep => Calls.OnGeometry([.. split.Cutters],
                IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [split.Face])).Bind(_ => Calls.Of(() => brep.Faces[split.Face].Split(split.Cutters, tolerance))))),
            Shrink { ToEdge: true, Keep: not BrepFace.ShrinkDisableSide.ShrinkAllSides } => Refused<Brep>(RhinoReason.Unsupported),
            Shrink shrink => Step.Write<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, shrink.Faces)
                .Bind(held => Calls.Each(held, (face, at) => shrink.Shrunk(brep.Faces[face], at))).Map(static _ => unit))),
            Untrim trim => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, trim.Faces))
                .Bind(faces => EditStage.InPlace<Brep>().Apply(brep, faces.Map(face =>
                    Modified<Brep>(current => trim.KeepHoles ? current.UntrimOuterLoop(face) : current.UntrimFace(face, tolerance))).Strict()))),
            RefitTrim refit => Step.Then<Brep>(brep => refit.Rejoined(conditions, brep).Map(static made => made.Piece)),
            SplitFaces { At: FaceBreaks.None } => Refused<Brep>(RhinoReason.OutOfRange),
            SplitFaces split => Step.Of<Brep>(brep => (!split.At.HasFlag(FaceBreaks.Kinks) || brep.Faces.SplitKinkyFaces(angle, split.Compact))
                && (!split.At.HasFlag(FaceBreaks.Tangents) || brep.Faces.SplitFacesAtTangents(split.Aggressive))
                && (!split.At.HasFlag(FaceBreaks.Closed) || brep.Faces.SplitClosedFaces(split.MinimumDegree))
                && (!split.At.HasFlag(FaceBreaks.Poles) || brep.Faces.SplitBipolarFaces())),
            PushPull push => Step.Then<Brep>(brep => push.Pushed(conditions, brep)),
            ReplaceEdges { Path: var path, Method: var method } when path.IsSome != (method is BrepReplaceEdgeMethod.Curve) => Refused<Brep>(RhinoReason.Mismatched),
            ReplaceEdges { Edges: var edges, Method: var method, Path: var path } => Step.Then<Brep>(brep => Calls.OnGeometry([.. path.ToSeq()],
                IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges)).Bind(held => Calls.Of(() => brep.ReplaceEdge(held, method, path.ValueUnsafe(), tolerance))))),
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
            DisconnectEdge { Edge: var edge } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [edge]))
                .Bind(_ => Applied(this, brep, new() { kind = rhino_brep_edit_kind.disconnect_edge, data = new() { edge = edge } }))),
            Unnest { Edges: false, Trims: false } => Refused<Brep>(RhinoReason.OutOfRange),
            Unnest { Edges: var edges, Trims: var trims, SingleSegments: var single } => Step.Then<Brep>(brep => Applied(this, brep, new() {
                kind = rhino_brep_edit_kind.unnest,
                data = new() {
                    unnest = new() { curves = !trims ? rhino_unnest_curves.edges : edges ? rhino_unnest_curves.both : rhino_unnest_curves.trims, extract_single_segments = single },
                },
            })),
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

    internal static unsafe IO<Brep> Applied(GeometryEdit subject, Brep brep, rhino_brep_edit edit)
        => IO.lift(() => Native.Geometry<Brep>(subject, made => {
            rhino_brep_edit request = edit;
            return ModelingNative.rhino_brep_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(brep), &request, (ON_Geometry**)made, complete: null);
        }, brep));
}
