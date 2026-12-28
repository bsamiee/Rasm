using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShellShapes(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Brep> Blends { get; init; }

    public Seq<Brep> Walls { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Blends, .. Walls];
}

public closed record Shell : IPartialOperation<Brep, ShellShapes> {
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

        public bool Loose { get; init; }
    }

    public IO<ShellShapes> Run(Conditions conditions, Brep brep) => Attempt(conditions, brep).Bind(static tried => tried.Whole);

    public IO<Partial<ShellShapes>> Attempt(Conditions conditions, Brep brep)
        => Operations.Abandonable(Seq(brep), held => Made(conditions.Tolerances, held[0]).Map(static made => new Partial<ShellShapes>(made with { Findings = [] },
            made.Findings.IsEmpty && made.Blends.IsEmpty && made.Walls.IsEmpty ? [] : [(0, Fault.Of(RhinoReason.Declined, made.Findings))])));

    private IO<ShellShapes> Made(Tolerances tolerances, Brep brep)
        => this switch {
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
                 select new ShellShapes(offsets) {
                     Blends = blends,
                     Walls = walls,
                     Findings = Opened(tolerances, offsets, solid),
                 }).BracketFail(),
            Hollow { OpenFaces: var faces, Thickness: var thickness } =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                 from manifold in IO.lift(() => brep.IsSolid && brep.IsManifold ? Fin.Succ(unit) : Fault.Of(RhinoReason.Mismatched, Opened(tolerances, [brep], solid: true)))
                 from made in Scopes.Acquired(Calls.Many(() => Brep.CreateShell(brep, held, thickness, tolerances.Absolute)))
                 from oriented in made.MapM(BrepEdit.Outward)
                 select new ShellShapes(oriented) { Findings = Opened(tolerances, oriented, solid: true) }).BracketFail(),
            Inset { Faces: var faces, Distance: var distance } inset =>
                (from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                 from made in Scopes.Acquired(Calls.Of(() => brep.InsetFaces(
                     held, distance, inset.Group, inset.Loose, inset.IgnoreSeams, inset.CreaseCorners, tolerances.Absolute, tolerances.Angle)))
                 from oriented in brep.IsSolid ? BrepEdit.Outward(made) : IO.pure(made)
                 select new ShellShapes(oriented) { Findings = Opened(tolerances, [oriented], brep.IsSolid) }).BracketFail(),
            Thicken { Face: var face, Distance: var distance, Solid: var solid } thicken =>
                from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                from parts in Scopes.Acquired(Calls.Of(() => Brep.CreateFromOffsetFace(brep.Faces[face], distance, thicken.Loose ? 0d : tolerances.Absolute, thicken.BothSides, solid)))
                    .Bind(BrepPartition.Disjoint.Parted).Bracket()
                select new ShellShapes(parts.Values) { Findings = Opened(tolerances, parts.Values, solid) },
        };

    private static Seq<Finding> Opened(Tolerances tolerances, Seq<Brep> pieces, bool solid)
        => Diagnosis.Located(tolerances.Absolute, pieces, solid ? Seq(DefectKind.NakedEdges, DefectKind.NonManifoldEdges) : Seq(DefectKind.NonManifoldEdges));
}
