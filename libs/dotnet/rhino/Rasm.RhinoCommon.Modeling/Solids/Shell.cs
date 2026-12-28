using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShellShapes(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Brep> Blends { get; init; }
    public Seq<Brep> Walls { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Blends, .. Walls];
}

public closed record Shell : IOperation<Brep, ShellShapes> {
    public sealed record Offset(double Distance) : Shell {
        public bool Solid { get; init; }
        public bool Extend { get; init; } = true;
        public bool Shrink { get; init; }
    }

    public sealed record Hollow(Seq<int> OpenFaces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Thickness) : Shell {
        [Description("Thickness of a wall that differs, by the outer face it stands behind. A wall that cannot take it keeps the common one and is named refused")]
        public Map<int, double> Thicknesses { get; init; }

        internal IO<(Seq<Brep> Pieces, Seq<(Seq<int> At, Error Error)> Refused)> Walled(Conditions conditions, Brep brep, Seq<Brep> pieces)
            => toSeq(Thicknesses.AsIterable()).Filter(wall => wall.Value != Thickness).FoldM((Pieces: pieces, Refused: Seq<(Seq<int> At, Error Error)>()), (held, wall) =>
                Pushed(conditions, brep, held.Pieces, wall.Key, wall.Value).Map(made => (Pieces: made, held.Refused))
                | @catch(static error => !error.WasCancelled, error => IO.pure((held.Pieces, Refused: held.Refused.Add((Seq(0, wall.Key), error))))));

        private IO<Seq<Brep>> Pushed(Conditions conditions, Brep brep, Seq<Brep> pieces, int wall, double thickness)
            => from asked in IO.lift(Fault.Unless(thickness is > 0d and < double.PositiveInfinity && !OpenFaces.Exists(wall.Equals), RhinoReason.OutOfRange, (Face: wall, Thickness: thickness)))
               from bounded in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [wall]))
               from inner in IO.lift(() => pieces.Choose((at, piece) => Inner(conditions.Tolerances.Absolute, brep.Faces[wall], piece).Map(face => (Piece: at, Face: face))).Head
                   .ToFin(Fault.Of(RhinoReason.Missing, (nameof(Hollow), Face: wall))))
               let push = new BrepEdit.PushPull(inner.Face, thickness - Thickness)
               let common = pieces[inner.Piece]
               from made in Scopes.Acquired(push.Pushed(conditions, common) | @catch(static error => !error.WasCancelled, _ => (push with { Extend = false }).Pushed(conditions, common)))
               from replaced in IO.lift(common.Dispose)
               select pieces.Map((piece, at) => at == inner.Piece ? made : piece).Strict();

        private Option<int> Inner(double tolerance, BrepFace wall, Brep piece)
            => toSeq(piece.Faces).Find(face => face.InteriorPoint().ToOption().Exists(point =>
                    wall.ClosestPoint(point, out double u, out double v) && wall.IsPointOnFace(u, v) is not PointFaceRelation.Exterior
                    && double.Abs(wall.PointAt(u, v).DistanceTo(point) - Thickness) <= 2d * tolerance
                    && face.ClosestPoint(point, out double s, out double t) && face.OrientedNormalAt(s, t) * wall.OrientedNormalAt(u, v) < 0d))
                .Map(static face => face.FaceIndex);
    }

    public sealed record Inset(Seq<int> Faces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Distance) : Shell {
        public bool Group { get; init; }
        public bool Loose { get; init; }
        public bool IgnoreSeams { get; init; }
        public bool CreaseCorners { get; init; }

        internal IO<Brep> Made(Tolerances tolerances, Brep brep, Seq<int> faces)
            => Calls.Of(() => brep.InsetFaces(faces, Distance, Group, Loose, IgnoreSeams, CreaseCorners, tolerances.Absolute, tolerances.Angle));

        internal IO<Brep> Blamed(Tolerances tolerances, Brep brep, Seq<int> faces, Error error)
            => faces.Map(static (face, at) => (Source: at, Item: face)).Apart(tolerances, face => Scopes.Acquired(Made(tolerances, brep, [face])).Map(static _ => unit).Bracket())
                .Bind(alone => IO.fail<Brep>(alone.Refused.IsEmpty ? error
                    : Error.Many(alone.Refused.Map<Error>(row => Fault.Of(RhinoReason.Declined, (nameof(Inset), Face: faces[row.At[0]]), row.At[0], row.Error)).Strict())));
    }

    public sealed record Thicken(int Face, double Distance) : Shell {
        public bool BothSides { get; init; }
        public bool Solid { get; init; } = true;
        public bool Loose { get; init; }
    }

    public IO<ShellShapes> Run(Conditions conditions, Brep brep) => Attempt(conditions, brep).Bind(static made => made.Whole);

    public IO<ShellShapes> Attempt(Conditions conditions, Brep brep)
        => Operations.Abandonable(Seq(brep), held => Made(conditions, held[0]).Map(static made => made with {
            Findings = [],
            Refused = made.Findings.IsEmpty && made.Blends.IsEmpty && made.Walls.IsEmpty ? made.Refused : made.Refused.Add((Seq(0), Fault.Of(RhinoReason.Declined, made.Findings))),
        }));

    private IO<ShellShapes> Made(Conditions conditions, Brep brep) {
        Tolerances tolerances = conditions.Tolerances;
        return this switch {
            Hollow { Thickness: not (> 0d and < double.PositiveInfinity) } or Inset { Distance: not (> 0d and < double.PositiveInfinity) } =>
                IO.fail<ShellShapes>(Fault.Of(RhinoReason.OutOfRange, this)),
            Offset { Distance: var distance, Solid: var solid, Extend: var extend, Shrink: var shrink } =>
                (from answered in Scopes.Captured(() => (
                    Offsets: Brep.CreateOffsetBrep(brep, distance, solid, extend, shrink, tolerances.Absolute, out Brep[] blends, out Brep[] walls),
                    Blends: blends,
                    Walls: walls), static made => [.. made.Offsets ?? [], .. made.Blends ?? [], .. made.Walls ?? []])
                 from made in Calls.Many(() => answered.Offsets)
                 from blends in Calls.Many(() => answered.Blends ?? [], minimum: 0)
                 from walls in Calls.Many(() => answered.Walls ?? [], minimum: 0)
                 from offsets in solid ? made.MapM(BrepEdit.Outward) : IO.pure(made)
                 select new ShellShapes(offsets) { Blends = blends, Walls = walls, Findings = Opened(tolerances, offsets, solid) }).BracketFail(),
            Hollow hollow =>
                (from open in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, hollow.OpenFaces))
                 from manifold in IO.lift(() => brep.IsSolid && brep.IsManifold ? Fin.Succ(unit) : Fault.Of(RhinoReason.Mismatched, Opened(tolerances, [brep], solid: true)))
                 from made in Scopes.Acquired(Calls.Many(() => Brep.CreateShell(brep, open, hollow.Thickness, tolerances.Absolute)))
                 from outward in made.MapM(BrepEdit.Outward)
                 from walled in hollow.Walled(conditions, brep, outward)
                 select new ShellShapes(walled.Pieces) { Refused = walled.Refused, Findings = Opened(tolerances, walled.Pieces, solid: true) }).BracketFail(),
            Inset inset =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, inset.Faces))
                 from made in Scopes.Acquired(inset.Made(tolerances, brep, held) | @catch(static error => !error.WasCancelled, error => inset.Blamed(tolerances, brep, held, error)))
                 from oriented in brep.IsSolid ? BrepEdit.Outward(made) : IO.pure(made)
                 select new ShellShapes(oriented) { Findings = Opened(tolerances, [oriented], brep.IsSolid) }).BracketFail(),
            Thicken { Face: var face, Distance: var distance, Solid: var solid } thicken =>
                from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                from parts in Scopes.Acquired(Calls.Of(() => Brep.CreateFromOffsetFace(brep.Faces[face], distance, thicken.Loose ? 0d : tolerances.Absolute, thicken.BothSides, solid)))
                    .Bind(BrepCut.Shells).Bracket()
                select new ShellShapes(parts.Values) { Findings = Opened(tolerances, parts.Values, solid) },
        };
    }

    private static Seq<Finding> Opened(Tolerances tolerances, Seq<Brep> pieces, bool solid)
        => Diagnosis.Located(tolerances.Absolute, pieces, solid ? Seq(DefectKind.NakedEdges, DefectKind.NonManifoldEdges) : Seq(DefectKind.NonManifoldEdges));
}
