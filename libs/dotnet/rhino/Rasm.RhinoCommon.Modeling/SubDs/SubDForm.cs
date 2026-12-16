using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SubDForm : IOperation<Plane, Shapes<SubD>> {
    public sealed record Cuboid(Interval X, Interval Y, Interval Z, (int X, int Y, int Z) Faces) : SubDForm {
        public double Sharpness { get; init; } = SubDEdgeSharpness.SmoothValue;
    }

    public sealed record Spherical([property: Range(double.Epsilon, double.MaxValue)] double Radius, SphereTiling Tiling) : SubDForm {
        public SubDComponentLocation At { get; init; } = SubDComponentLocation.Surface;
    }

    public sealed record Cylindrical(
        [property: Range(double.Epsilon, double.MaxValue)] double Radius,
        Interval Height,
        [property: Range(3, int.MaxValue)] int Around,
        [property: Range(1, int.MaxValue)] int Vertical) : SubDForm {
        public SubDEndCapStyle Cap { get; init; } = SubDEndCapStyle.Quads;

        public SubDEdgeTag CapEdges { get; init; } = SubDEdgeTag.Crease;

        public SubDComponentLocation RadiusAt { get; init; } = SubDComponentLocation.Surface;
    }

    // --- [FORMS]

    public IO<Shapes<SubD>> Run(Conditions conditions, Plane frame)
        => from valid in IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
           from made in this switch {
               Cuboid box => IO.lift(() => new Box(frame, box.X, box.Y, box.Z))
                   .Bind(bounds => IO.lift(Fault.Unless(bounds.IsValid, RhinoReason.Invalid, bounds)
                           .Bind(_ => Fault.Unless(box.Faces is ( > 0, > 0, > 0) && SubDEdgeSharpness.IsValidValue(box.Sharpness, creaseResult: true),
                               RhinoReason.OutOfRange, (box.Faces, box.Sharpness))))
                       .Bind(_ => Calls.Of(() => SubD.CreateSubDBox(bounds, box.Sharpness, (uint)box.Faces.X, (uint)box.Faces.Y, (uint)box.Faces.Z)))),
               Spherical sphere => IO.lift(() => Fault.Unless(sphere.At is not SubDComponentLocation.Unset && Enum.IsDefined(sphere.At), RhinoReason.Invalid, sphere.At)
                       .Bind(_ => sphere.Tiling.On(frame, sphere.Radius)))
                   .Bind(surface => Calls.Of(() => sphere.Tiling switch {
                       SphereTiling.Quad quad => SubD.CreateQuadSphere(surface, sphere.At, (uint)quad.Level),
                       SphereTiling.Globe globe => SubD.CreateGlobeSphere(surface, sphere.At, (uint)globe.Axial, (uint)globe.Equatorial),
                       SphereTiling.Tri tri => SubD.CreateTriSphere(surface, sphere.At, (uint)tri.Level),
                       SphereTiling.Icosahedron => SubD.CreateIcosahedron(surface, sphere.At),
                   })),
               Cylindrical cylinder => IO.lift(Fault.Unless(cylinder is { Radius: > 0d and < double.PositiveInfinity, Around: >= 3, Vertical: > 0 }
                           && cylinder.Height.IsValid && cylinder.Height.Length is not 0d, RhinoReason.OutOfRange, cylinder)
                       .Bind(_ => Fault.Unless(
                           cylinder.Cap is not SubDEndCapStyle.Unset && Enum.IsDefined(cylinder.Cap)
                           && cylinder.CapEdges is not SubDEdgeTag.Unset && Enum.IsDefined(cylinder.CapEdges)
                           && cylinder.RadiusAt is not SubDComponentLocation.Unset && Enum.IsDefined(cylinder.RadiusAt),
                           RhinoReason.Invalid, (cylinder.Cap, cylinder.CapEdges, cylinder.RadiusAt))))
                   .Bind(_ => Calls.Of(() => SubD.CreateFromCylinder(
                       new Cylinder(new Circle(frame, cylinder.Radius)) { Height1 = cylinder.Height.T0, Height2 = cylinder.Height.T1 },
                       (uint)cylinder.Around, (uint)cylinder.Vertical, cylinder.Cap, cylinder.CapEdges, cylinder.RadiusAt))),
           }
           select new Shapes<SubD>(made);
}

public closed record SphereTiling {
    public sealed record Quad([property: Range(0, int.MaxValue)] int Level) : SphereTiling;

    public sealed record Globe([property: Range(2, int.MaxValue)] int Axial, [property: Range(3, int.MaxValue)] int Equatorial) : SphereTiling;

    public sealed record Tri([property: Range(0, int.MaxValue)] int Level) : SphereTiling;

    public sealed record Icosahedron : SphereTiling;

    internal Fin<Sphere> On(Plane frame, double radius)
        => Fault.Unless(radius is > 0d and < double.PositiveInfinity && (this switch {
            Quad quad => quad.Level >= 0,
            Globe globe => globe is { Axial: >= 2, Equatorial: >= 3 },
            Tri tri => tri.Level >= 0,
            Icosahedron => true,
        }), RhinoReason.OutOfRange, (radius, this)).Map(_ => new Sphere(frame, radius));
}
