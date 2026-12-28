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

    public SubDComponentLocation VertexLocation { get; init; } = SubDComponentLocation.Surface;

    public IO<SubD> Run(Conditions conditions, GeometricPrimitive primitive)
        => IO.lift(Fault.Unless(Stated(Cap) && Stated(CapEdges) && Stated(VertexLocation) && SubDEdgeSharpness.IsValidValue(Sharpness, creaseResult: true),
                RhinoReason.Invalid, (Cap, CapEdges, VertexLocation, Sharpness)))
            .Bind(_ => primitive.Made(
                _ => FromMesh(primitive),
                box => IO.lift(() => Divisions.Flat(box.X.Length, box.Y.Length, box.Z.Length))
                    .Bind(faces => Calls.Of(() => SubD.CreateSubDBox(box, Sharpness, (uint)faces.X, (uint)faces.Y, (uint)faces.Z))),
                round =>
                    from covered in IO.lift(() => round.Covered(SphereTiling))
                    from region in IO.lift(() => round.Region(bottom: true, top: true))
                    from faces in IO.lift(() => Divisions.Round(region))
                    from made in (covered.ToSeq(), round.IsEntire, round.Primitive) switch {
                        ([var row, ..], _, _) => Calls.Of(() => row.Cover.Smoothed(row.Sphere, VertexLocation, (uint)row.Cover.Subdivisions(faces.Around))),
                        (_, true, Sphere sphere) => Calls.Of(() => SubD.CreateGlobeSphere(sphere, VertexLocation, (uint)faces.Along, (uint)faces.Around)),
                        (_, true, Cylinder { Height1: var one, Height2: var two } cylinder) => Calls.Of(() => SubD.CreateFromCylinder(
                            cylinder with { Height1 = double.Min(one, two), Height2 = double.Max(one, two) }, (uint)faces.Around, (uint)faces.Along, Cap, CapEdges, VertexLocation)),
                        _ => FromMesh(primitive),
                    }
                    select made));

    private static bool Stated<T>(T value) where T : struct, Enum => Enum.IsDefined(value) && !EqualityComparer<T>.Default.Equals(value, default);

    private IO<SubD> FromMesh(GeometricPrimitive primitive)
        => (from mesh in Scopes.Acquired(new PrimitiveMesh {
            Divisions = Divisions,
            Caps = (Cap is not SubDEndCapStyle.None, Cap is not SubDEndCapStyle.None),
            CapFaces = Cap switch {
                SubDEndCapStyle.Quads => CapFaces.Quads,
                SubDEndCapStyle.Ngon => CapFaces.Ngon,
                SubDEndCapStyle.Triangles or SubDEndCapStyle.None or SubDEndCapStyle.Unset => CapFaces.Triangles,
            },
        }.Made(primitive, split: false))
            from options in use(() => new SubDCreationOptions {
                ConvexCornerTest = SubDCreationOptions.ConvexCornerOption.AtMeshCorner,
                InteriorCreaseTest = CapEdges is SubDEdgeTag.Crease ? SubDCreationOptions.InteriorCreaseOption.AtMeshDoubleEdge : SubDCreationOptions.InteriorCreaseOption.None,
            })
            from subd in Scopes.Transfer(Calls.Of(() => SubD.CreateFromMesh(mesh, options)), made =>
                when(VertexLocation is SubDComponentLocation.Surface,
                        Calls.Accepted(() => made.InterpolateSurfacePoints([.. made.Vertices.Select(static vertex => vertex.ControlNetPoint)])))
                    .As().Map(_ => made))
            select subd).Bracket();
}
