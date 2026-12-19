using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ShellShapes(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Brep> Blends { get; init; }

    public Seq<Brep> Walls { get; init; }

    public bool IsPartial => !Blends.IsEmpty || !Walls.IsEmpty || Findings.Exists(static finding => finding is Finding.Located);

    public override Seq<GeometryBase> Geometry => [.. Values, .. Blends, .. Walls];
}

public closed record Shell : IOperation<Brep, ShellShapes> {
    public sealed record Offset(double Distance) : Shell {
        public bool Solid { get; init; }

        public bool Extend { get; init; } = true;

        public bool Shrink { get; init; }
    }

    public sealed record Hollow(Seq<int> OpenFaces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Thickness) : Shell;

    public sealed record Inset(Seq<int> Faces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Distance) : Shell {
        public bool Group { get; init; }

        public bool Loose { get; init; }

        public bool IgnoreSeams { get; init; }

        public bool CreaseCorners { get; init; }
    }

    public sealed record Thicken(int Face, double Distance) : Shell {
        public bool BothSides { get; init; }

        public bool Solid { get; init; } = true;
    }

    public IO<ShellShapes> Run(Conditions conditions, Brep brep)
        => Calls.OnGeometry([brep], this switch {
            Hollow or Inset when !Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true) =>
                IO.fail<ShellShapes>(Fault.Of(RhinoReason.OutOfRange, this)),
            Offset { Distance: var distance, Solid: var solid, Extend: var extend, Shrink: var shrink } =>
                (from answered in IO.lift(() => (
                    Offsets: Brep.CreateOffsetBrep(brep, distance, solid, extend, shrink, conditions.Tolerances.Absolute, out Brep[] blends, out Brep[] walls),
                    Blends: blends,
                    Walls: walls))
                 from parts in Scopes.Acquired(Scopes.Transfer(Seq(
                    Calls.Many(() => answered.Offsets),
                    Calls.Many(() => answered.Blends ?? [], minimum: 0),
                    Calls.Many(() => answered.Walls ?? [], minimum: 0))), static sets => IO.lift(() => sets.Flatten().Iter(static piece => piece.Dispose())))
                 from offsets in solid ? parts[0].MapM(BrepEdit.Outward) : IO.pure(parts[0])
                 select new ShellShapes(offsets) {
                     Blends = parts[1],
                     Walls = parts[2],
                     Findings = TopologyFindings(offsets, expectSolid: solid),
                 }).BracketFail(),
            Hollow { OpenFaces: var faces, Thickness: var thickness } =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                 from manifold in IO.lift(() => Fault.Unless(brep.IsSolid && brep.IsManifold, RhinoReason.Mismatched, (brep.ObjectType, brep.IsSolid, brep.IsManifold)))
                 from made in Scopes.Acquired(Calls.Many(() => Brep.CreateShell(brep, held, thickness, conditions.Tolerances.Absolute)))
                 from oriented in made.MapM(BrepEdit.Outward)
                 select new ShellShapes(oriented) { Findings = TopologyFindings(oriented, expectSolid: true) }).BracketFail(),
            Inset { Faces: var faces, Distance: var distance } inset =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                 from made in Scopes.Acquired(Calls.Of(() => brep.InsetFaces(
                     held, distance, inset.Group, inset.Loose, inset.IgnoreSeams, inset.CreaseCorners, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))
                 from oriented in brep.IsSolid ? BrepEdit.Outward(made) : IO.pure(made)
                 select new ShellShapes(oriented) { Findings = TopologyFindings([oriented], expectSolid: brep.IsSolid) }).BracketFail(),
            Thicken { Face: var face, Distance: var distance, BothSides: var both, Solid: var solid } =>
                (from _ in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                 from made in Scopes.Acquired(Calls.Of(() => Brep.CreateFromOffsetFace(brep.Faces[face], distance, conditions.Tolerances.Absolute, both, solid)))
                 from oriented in solid ? BrepEdit.Outward(made) : IO.pure(made)
                 select new ShellShapes(oriented) { Findings = TopologyFindings([oriented], expectSolid: solid) }).BracketFail(),
        });

    private static Seq<Finding> TopologyFindings(Seq<Brep> pieces, bool expectSolid) {
        Seq<Point3d> naked = expectSolid
            ? pieces.Bind(static brep => toSeq(brep.Edges).Filter(static edge => edge.Valence is EdgeAdjacency.Naked).Map(static edge => edge.PointAt(edge.Domain.Mid))).Strict()
            : [];
        Seq<Point3d> nonManifold = pieces
            .Bind(static brep => toSeq(brep.Edges).Filter(static edge => edge.Valence is EdgeAdjacency.NonManifold).Map(static edge => edge.PointAt(edge.Domain.Mid))).Strict();
        return ((naked.IsEmpty ? Seq<Finding>() : Seq<Finding>(new Finding.Located(DefectKind.NakedEdges, naked)))
            + (nonManifold.IsEmpty ? Seq<Finding>() : Seq<Finding>(new Finding.Located(DefectKind.NonManifoldEdges, nonManifold)))).Strict();
    }
}
