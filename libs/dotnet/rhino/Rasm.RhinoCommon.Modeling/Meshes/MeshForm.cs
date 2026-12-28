using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.SubDs;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MeshForm : IOperation<Plane, Shapes<Mesh>> {
    public sealed record Grid(Interval Width, Interval Height, int X, int Y) : MeshForm;

    public sealed record Cuboid(Interval X, Interval Y, Interval Z, (int X, int Y, int Z) Faces) : MeshForm;

    public sealed record Spherical(double Radius, SphereTiling Tiling) : MeshForm;

    public sealed record Cylindrical(double Radius, Interval Height, int Vertical, int Around) : MeshForm {
        public (bool Bottom, bool Top) Caps { get; init; } = (true, true);
        public bool QuadCaps { get; init; }
        public bool Circumscribe { get; init; }
    }

    public sealed record Conical(double Radius, double Height, int Vertical, int Around) : MeshForm {
        public bool Solid { get; init; } = true;
        public bool QuadCaps { get; init; }
    }

    public sealed record Toroidal(double Major, double Minor, int Vertical, int Around) : MeshForm;

    public IO<Shapes<Mesh>> Run(Conditions conditions, Plane frame) {
        IO<Mesh> Make<T>(T shape, Func<T, bool> valid, Func<T, Mesh?> create) => IO.lift(Fault.Unless(valid(shape), RhinoReason.OutOfRange, this)).Bind(_ => Calls.Of(() => create(shape)));

        IO<Mesh> Sphere(Spherical sphere, Func<Sphere, IO<Mesh>> create) => IO.lift(() => sphere.Tiling.On(frame, sphere.Radius)).Bind(create);

        return Shapes<Mesh>.Framed(frame, () => this switch {
            Grid grid => Make(frame, _ => grid.X > 0 && grid.Y > 0 && grid.Width.IsValid && grid.Height.IsValid
                    && grid.Width.Length / grid.X >= RhinoMath.SqrtEpsilon && grid.Height.Length / grid.Y >= RhinoMath.SqrtEpsilon,
                plane => Mesh.CreateFromPlane(plane, grid.Width, grid.Height, grid.X, grid.Y)),
            Cuboid box => Make(new Box(frame, box.X, box.Y, box.Z), bounds => box.Faces is ( > 0, > 0, > 0) && bounds.IsValid,
                bounds => Mesh.CreateFromBox(bounds, box.Faces.X, box.Faces.Y, box.Faces.Z)),
            Spherical { Tiling: SphereTiling.Globe globe } sphere => Sphere(sphere, surface => Calls.Of(() => Mesh.CreateFromSphere(surface, globe.Equatorial, globe.Axial))),
            Spherical { Tiling: SphereTiling.Tri tri } sphere => Sphere(sphere, surface => Make(tri.Level, static level => level <= 7, level => Mesh.CreateIcoSphere(surface, level))),
            Spherical { Tiling: SphereTiling.Icosahedron } sphere => Sphere(sphere, static surface => Calls.Of(() => Mesh.CreateIcoSphere(surface, 0))),
            Spherical { Tiling: SphereTiling.Quad quad } sphere => Sphere(sphere, surface => Make(quad.Level, static level => level <= 8, level => Mesh.CreateQuadSphere(surface, level))),
            Cylindrical cylinder => SurfaceForm.CylinderOn(frame, cylinder.Radius, cylinder.Height).Bind(shape =>
                Make(cylinder, static form => form is { Vertical: > 0, Around: >= 3 },
                    form => Mesh.CreateFromCylinder(shape, form.Vertical, form.Around, form.Caps.Bottom, form.Caps.Top, form.Circumscribe, form.QuadCaps))),
            Conical cone => Make(new Cone(frame, cone.Height, cone.Radius), shape => shape.IsValid && cone is { Vertical: > 0, Around: >= 3 },
                shape => Mesh.CreateFromCone(shape, cone.Vertical, cone.Around, cone.Solid, cone.QuadCaps)),
            Toroidal torus => Make(new Torus(frame, torus.Major, torus.Minor), shape => shape.IsValid && torus is { Vertical: >= 3, Around: >= 3 },
                shape => Mesh.CreateFromTorus(shape, torus.Vertical, torus.Around)),
        });
    }
}
