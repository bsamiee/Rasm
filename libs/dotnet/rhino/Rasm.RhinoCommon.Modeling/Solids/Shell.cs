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

[Description("Makes a solid a hollow one with walls, or draws the outline of faces again inside them")]
public closed record Shell : IOperation<Brep, Shapes<Brep>> {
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
               from made in Scopes.Acquired(push.Pushed(conditions, common) | @catch(static error => !error.WasCancelled, _ => (push with { ExtendNeighbors = false }).Pushed(conditions, common)))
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

    public IO<Shapes<Brep>> Run(Conditions conditions, Brep brep) => Attempt(conditions, brep).Bind(static made => made.Whole);

    public IO<Shapes<Brep>> Attempt(Conditions conditions, Brep brep) => Operations.Abandonable(Seq(brep), held => Made(conditions, held[0]).Map(Settled));

    [Description("A piece with open or crowded edges counts as refused")]
    private static TShapes Settled<TShapes>(TShapes made) where TShapes : Shapes
        => made.Findings.IsEmpty ? made : made with { Findings = [], Refused = made.Refused.Add((Seq(0), Fault.Of(RhinoReason.Declined, made.Findings))) };

    private IO<Shapes<Brep>> Made(Conditions conditions, Brep brep) {
        Tolerances tolerances = conditions.Tolerances;
        return this switch {
            Hollow { Thickness: not (> 0d and < double.PositiveInfinity) } or Inset { Distance: not (> 0d and < double.PositiveInfinity) } =>
                IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.OutOfRange, this)),
            Hollow hollow =>
                (from open in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, hollow.OpenFaces))
                 from manifold in IO.lift(() => brep.IsSolid && brep.IsManifold ? Fin.Succ(unit) : Fault.Of(RhinoReason.Mismatched, Opened(tolerances, [brep], solid: true)))
                 from made in Scopes.Acquired(Calls.Many(() => Brep.CreateShell(brep, open, hollow.Thickness, tolerances.Absolute)))
                 from outward in made.MapM(BrepEdit.Outward)
                 from walled in hollow.Walled(conditions, brep, outward)
                 select new Shapes<Brep>(walled.Pieces) { Refused = walled.Refused, Findings = Opened(tolerances, walled.Pieces, solid: true) }).BracketFail(),
            Inset inset =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, inset.Faces))
                 from made in Scopes.Acquired(inset.Made(tolerances, brep, held) | @catch(static error => !error.WasCancelled, error => inset.Blamed(tolerances, brep, held, error)))
                 from oriented in brep.IsSolid ? BrepEdit.Outward(made) : IO.pure(made)
                 select new Shapes<Brep>(oriented) { Findings = Opened(tolerances, [oriented], brep.IsSolid) }).BracketFail(),
        };
    }

    // --- [OFFSETS]

    internal static IO<EditShapes> Thickened(Conditions conditions, GeometryEdit.Offset offset, Brep brep) {
        Tolerances tolerances = conditions.Tolerances;
        return (offset.Face.ToSeq() switch {
            [var face] =>
                from held in IO.lift(() => brep.Within(Seq(face)))
                from parts in Scopes.Acquired(Calls.Of(() => Brep.CreateFromOffsetFace(
                    brep.Faces[face.Index], offset.Distance, offset.Loose ? 0d : tolerances.Absolute, offset.BothSides, offset.Solid))).Bind(BrepCut.Shells).Bracket()
                select new EditShapes([.. parts.Values]) { Findings = Opened(tolerances, parts.Values, offset.Solid) },
            _ when offset.BothSides || offset.Loose => IO.fail<EditShapes>(Fault.Of(RhinoReason.Unsupported, offset)),
            _ => (from answered in Scopes.Captured(() => (
                      Offsets: Brep.CreateOffsetBrep(brep, offset.Distance, offset.Solid, offset.Extends, offset.Shrinks, tolerances.Absolute, out Brep[] blends, out Brep[] walls),
                      Blends: blends,
                      Walls: walls), static made => [.. made.Offsets ?? [], .. made.Blends ?? [], .. made.Walls ?? []])
                  from made in Calls.Many(() => answered.Offsets)
                  from blends in Calls.Many(() => answered.Blends ?? [], minimum: 0)
                  from walls in Calls.Many(() => answered.Walls ?? [], minimum: 0)
                  from offsets in offset.Solid ? made.MapM(BrepEdit.Outward) : IO.pure(made)
                  let findings = Opened(tolerances, offsets, offset.Solid)
                  select new EditShapes([.. offsets]) {
                      Blends = blends, Walls = walls, Findings = findings,
                      Refused = findings.IsEmpty && !(blends + walls).IsEmpty ? [(Seq(0), Fault.Of(RhinoReason.Declined, offset))] : [],
                  }).BracketFail(),
        }).Map(Settled);
    }

    private static Seq<Finding> Opened(Tolerances tolerances, Seq<Brep> pieces, bool solid)
        => Diagnosis.Located(tolerances.Absolute, pieces, solid ? Seq(DefectKind.NakedEdges, DefectKind.NonManifoldEdges) : Seq(DefectKind.NonManifoldEdges));
}
