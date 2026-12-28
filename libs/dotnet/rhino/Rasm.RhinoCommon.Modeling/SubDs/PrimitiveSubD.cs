using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PrimitiveSubD : ISingleOperation<GeometricPrimitive, SubD> {
    public FaceDivisions Divisions { get; init; } = new FaceDivisions.Counts { Around = 8 };

    public Option<SphereTiling> SphereTiling { get; init; }

    public SubDEndCapStyle Cap { get; init; } = SubDEndCapStyle.Quads;

    public SubDEdgeTag CapEdges { get; init; } = SubDEdgeTag.Crease;

    public double Sharpness { get; init; } = SubDEdgeSharpness.SmoothValue;

    public SubDComponentLocation At { get; init; } = SubDComponentLocation.Surface;

    public IO<SubD> Run(Conditions conditions, GeometricPrimitive primitive)
        => IO.lift(Fault.Unless(Stated(Cap) && Stated(CapEdges) && Stated(At) && SubDEdgeSharpness.IsValidValue(Sharpness, creaseResult: true),
                RhinoReason.Invalid, (Cap, CapEdges, At, Sharpness)))
            .Bind(_ => IO.lift(primitive.Checked)).Bind(held => (held, SphereTiling.ToSeq()) switch {
                (Box box, _) => IO.lift(() => Divisions.Flat(box.X.Length, box.Y.Length, box.Z.Length))
                    .Bind(faces => Calls.Of(() => SubD.CreateSubDBox(box, Sharpness, (uint)faces.X, (uint)faces.Y, (uint)faces.Z))),
                (Sphere sphere, [var tiling, ..]) => Divided(held, faces => tiling.Smoothed(sphere, At, (uint)tiling.Subdivisions(faces.Around))),
                (Sphere sphere, _) => Divided(held, faces => SubD.CreateGlobeSphere(sphere, At, (uint)faces.Along, (uint)faces.Around)),
                (Cylinder cylinder, _) => Divided(held, faces => SubD.CreateFromCylinder(cylinder, (uint)faces.Around, (uint)faces.Along, Cap, CapEdges, At)),
                (Rectangle3d or Cone or Torus, _) => FromMesh(held),
                (null, _) => IO.fail<SubD>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
            });

    private static bool Stated<T>(T value) where T : struct, Enum => Enum.IsDefined(value) && !EqualityComparer<T>.Default.Equals(value, default);

    private IO<SubD> Divided(GeometricPrimitive primitive, Func<(int Around, int Along), SubD?> make)
        => IO.lift(() => Divisions.Round(primitive, double.Tau)).Bind(faces => Calls.Of(() => make(faces)));

    private IO<SubD> FromMesh(GeometricPrimitive primitive)
        => (from mesh in Scopes.Acquired(new PrimitiveMesh {
            Divisions = Divisions,
            Caps = (Cap is not SubDEndCapStyle.None, false),
            CapFaces = Cap switch {
                SubDEndCapStyle.Quads => CapFaces.Quads,
                SubDEndCapStyle.Ngon => CapFaces.Ngon,
                SubDEndCapStyle.Triangles or SubDEndCapStyle.None or SubDEndCapStyle.Unset => CapFaces.Triangles,
            },
        }.Made(primitive, seamed: false))
            from options in use(() => new SubDCreationOptions {
                ConvexCornerTest = SubDCreationOptions.ConvexCornerOption.AtMeshCorner,
                InteriorCreaseTest = CapEdges is SubDEdgeTag.Crease ? SubDCreationOptions.InteriorCreaseOption.AtMeshDoubleEdge : SubDCreationOptions.InteriorCreaseOption.None,
            })
            from subd in Scopes.Transfer(Calls.Of(() => SubD.CreateFromMesh(mesh, options)), made =>
                when(At is SubDComponentLocation.Surface, Calls.Accepted(() => made.InterpolateSurfacePoints([.. made.Vertices.Select(static vertex => vertex.ControlNetPoint)])))
                    .As().Map(_ => made))
            select subd).Bracket();
}
