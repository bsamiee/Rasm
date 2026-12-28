using System.Numerics;
using Rasm.Imaging;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MaterialShape {
    public sealed record Alone : MaterialShape;

    public sealed record Sheet(int Across = 1, int Down = 1) : MaterialShape;

    public sealed record Mesh(ImmutableArray<Vector3> Positions, ImmutableArray<Vector3> Normals, ImmutableArray<Vector2> Coordinates, ImmutableArray<int> Triangles) : MaterialShape {
        internal ImmutableArray<Vector4> Tangents {
            get {
                (Vector3 Across, Vector3 Up)[] sums = new (Vector3 Across, Vector3 Up)[Positions.Length];
                foreach (int[] corners in Triangles.Chunk(3)) {
                    (Vector3 first, Vector3 second) = (Positions[corners[1]] - Positions[corners[0]], Positions[corners[2]] - Positions[corners[0]]);
                    (Vector2 near, Vector2 far) = (Coordinates[corners[1]] - Coordinates[corners[0]], Coordinates[corners[2]] - Coordinates[corners[0]]);
                    float turn = float.Sign((near.X * far.Y) - (far.X * near.Y));
                    foreach (int corner in corners)
                        sums[corner] = (sums[corner].Across + (turn * ((first * far.Y) - (second * near.Y))), sums[corner].Up + (turn * ((second * near.X) - (first * far.X))));
                }

                return [.. sums.Zip(Normals, static (sum, normal) => {
                    Vector3 across = sum.Across - (normal * Vector3.Dot(normal, sum.Across));
                    Vector3 tangent = Vector3.Normalize(across.LengthSquared() > 0f ? across : Vector3.Cross(normal, float.Abs(normal.X) < 0.9f ? Vector3.UnitX : Vector3.UnitY));
                    return new Vector4(tangent, Vector3.Dot(Vector3.Cross(normal, tangent), sum.Up) < 0f ? -1f : 1f);
                })];
            }
        }
    }

    internal static Fin<Option<Mesh>> Geometry(Option<MaterialShape> stated, MaterialMaps maps)
        => stated.IfNone(() => maps.Placement is MapPlacement.Unwrapped ? new Alone() : new Sheet()) switch {
            Alone => Option<Mesh>.None,
            Sheet sheet => Fault.Unless(sheet is { Across: > 0, Down: > 0 }, ImagingReason.Range, sheet).Map(_ => Some(Flat(maps, sheet))),
            Mesh mesh => Fault.Unless(mesh.Normals.Length == mesh.Positions.Length && mesh.Coordinates.Length == mesh.Positions.Length
                && mesh.Triangles is { Length: > 0 } && mesh.Triangles.Length % 3 is 0 && mesh.Triangles.All(index => index >= 0 && index < mesh.Positions.Length),
                ImagingReason.Miscounted, (mesh.Positions.Length, mesh.Normals.Length, mesh.Coordinates.Length, mesh.Triangles.Length)).Map(_ => Some(mesh)),
        };

    private static Mesh Flat(MaterialMaps maps, Sheet sheet) {
        Vector2 repeats = new(sheet.Across, sheet.Down);
        Vector2 half = maps.Pitch.Map(pitch => (float)pitch.Meters * new Vector2(maps.Extent.Width, maps.Extent.Height)).IfNone(Vector2.One) * repeats / 2f;
        return new Mesh([new(-half.X, -half.Y, 0f), new(half.X, -half.Y, 0f), new(half.X, half.Y, 0f), new(-half.X, half.Y, 0f)],
            [Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ], [Vector2.Zero, new(repeats.X, 0f), repeats, new(0f, repeats.Y)], [0, 1, 2, 0, 2, 3]);
    }
}
