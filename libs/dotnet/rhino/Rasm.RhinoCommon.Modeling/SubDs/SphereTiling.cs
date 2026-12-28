using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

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
