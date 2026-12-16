using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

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

    public sealed record Hollow(Seq<int> OpenFaces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Thickness) : Shell;

    public sealed record Inset(Seq<int> Faces, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Distance) : Shell {
        public bool Loose { get; init; }

        public bool IgnoreSeams { get; init; }

        public bool CreaseCorners { get; init; }
    }

    public sealed record Thicken(int Face, double Distance) : Shell {
        public bool BothSides { get; init; }

        public bool Solid { get; init; } = true;
    }

    public IO<ShellShapes> Run(Conditions conditions, Brep brep)
        => Products.OnGeometry([brep], this switch {
            Hollow or Inset when !Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true) =>
                IO.fail<ShellShapes>(Fault.Of(RhinoReason.OutOfRange, this)),
            Offset { Distance: var distance, Solid: var solid, Extend: var extend, Shrink: var shrink } =>
                (from answered in IO.lift(() => (
                    Offsets: Brep.CreateOffsetBrep(brep, distance, solid, extend, shrink, conditions.Tolerances.Absolute, out Brep[] blends, out Brep[] walls),
                    Blends: blends,
                    Walls: walls))
                 from parts in Products.Acquired(Products.Transfer(Seq(
                    Products.Many(() => answered.Offsets),
                    Products.Many(() => answered.Blends, minimum: 0),
                    Products.Many(() => answered.Walls, minimum: 0))), static sets => IO.lift(() => sets.Flatten().Iter(static piece => piece.Dispose())))
                from oriented in when(solid, IO.lift(() => parts[0].Filter(static piece => piece.SolidOrientation is BrepSolidOrientation.Inward).Iter(static piece => piece.Flip()))).As()
                select new ShellShapes(parts[0]) { Blends = parts[1], Walls = parts[2] }).BracketFail(),
            Hollow { OpenFaces: var faces, Thickness: var thickness } => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                .Bind(held => Products.Many(() => Brep.CreateShell(brep, held, thickness, conditions.Tolerances.Absolute)))
                .Map(static made => new ShellShapes(made)),
            Inset { Faces: var faces, Distance: var distance } inset => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                .Bind(held => Products.Of(() => brep.InsetFaces(
                    held, distance, inset.Loose, inset.IgnoreSeams, inset.CreaseCorners, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))
                .Map(static made => new ShellShapes(made)),
            Thicken { Face: var face, Distance: var distance, BothSides: var both, Solid: var solid } => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face]))
                .Bind(_ => Products.Of(() => Brep.CreateFromOffsetFace(brep.Faces[face], distance, conditions.Tolerances.Absolute, both, solid)))
                .Map(static made => new ShellShapes(made)),
        });
}
