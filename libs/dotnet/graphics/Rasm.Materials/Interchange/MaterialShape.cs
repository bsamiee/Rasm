using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MaterialShape {
    public sealed record Alone : MaterialShape;

    public sealed record Sheet(int Across = 1, int Down = 1) : MaterialShape;

    public sealed record Mesh(MeshBody Body) : MaterialShape;

    internal static Fin<Option<MeshBody>> Geometry(Option<MaterialShape> stated, MaterialMaps maps)
        => stated.IfNone(() => maps.Placement is MapPlacement.Unwrapped ? new Alone() : new Sheet()) switch {
            Alone => Option<MeshBody>.None,
            Sheet sheet => Fault.Unless(sheet is { Across: > 0, Down: > 0 }, ImagingReason.Range, sheet).Map(_ => Some(Flat(maps, sheet))),
            Mesh { Body: var body } => from whole in Fault.Unless(!body.Triangles.IsEmpty && !body.Normals.Values.IsEmpty && !body.Coordinates.Values.IsEmpty,
                                           ImagingReason.Missing, (body.Triangles.Length, body.Normals.Values.Length, body.Coordinates.Values.Length))
                                       from split in body.ByVertex()
                                       select Some(split.InMeters),
        };

    private static MeshBody Flat(MaterialMaps maps, Sheet sheet) {
        Vector2 repeats = new(sheet.Across, sheet.Down);
        Vector2 half = maps.Pitch.Map(pitch => (float)pitch.Meters * new Vector2(maps.Extent.Width, maps.Extent.Height)).IfNone(Vector2.One) * repeats / 2f;
        uint[] triangles = [0u, 1u, 2u, 0u, 2u, 3u];
        return new MeshBody(new Vector3[] { new(-half.X, -half.Y, 0f), new(half.X, -half.Y, 0f), new(half.X, half.Y, 0f), new(-half.X, half.Y, 0f) }, triangles) {
            Normals = new(new[] { Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ }, triangles),
            Coordinates = new(new Vector2[] { Vector2.Zero, new(repeats.X, 0f), repeats, new(0f, repeats.Y) }, triangles),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SurfaceMeshes {
    extension(MeshBody body) {
        internal MeshBody InMeters {
            get {
                Matrix4x4 frame = body.Frame;
                Matrix4x4 turned = Matrix4x4.Invert(frame, out Matrix4x4 back) ? Matrix4x4.Transpose(back) : frame;
                uint[] triangles = body.Triangles.ToArray();
                uint[] wound = frame.GetDeterminant() < 0f ? [.. triangles.Chunk(3).SelectMany(static corners => new[] { corners[0], corners[2], corners[1] })] : triangles;
                return frame.IsIdentity ? body : body with {
                    Frame = Matrix4x4.Identity,
                    Positions = MemoryMarshal.ToEnumerable(body.Positions).Select(at => Vector3.Transform(at, frame)).ToArray(),
                    Triangles = wound,
                    Normals = new(MemoryMarshal.ToEnumerable(body.Normals.Values).Select(normal => Vector3.Normalize(Vector3.TransformNormal(normal, turned))).ToArray(), wound),
                    Coordinates = body.Coordinates with { Indices = wound },
                };
            }
        }

        internal Vector4[] Tangents {
            get {
                (Vector3 Across, Vector3 Up)[] sums = new (Vector3 Across, Vector3 Up)[body.Positions.Length];
                (ReadOnlyMemory<Vector3> positions, ReadOnlyMemory<Vector2> coordinates) = (body.Positions, body.Coordinates.Values);
                foreach (uint[] corners in MemoryMarshal.ToEnumerable(body.Triangles).Chunk(3)) {
                    (int start, int next, int last) = ((int)corners[0], (int)corners[1], (int)corners[2]);
                    (Vector3 first, Vector3 second) = (positions.Span[next] - positions.Span[start], positions.Span[last] - positions.Span[start]);
                    (Vector2 near, Vector2 far) = (coordinates.Span[next] - coordinates.Span[start], coordinates.Span[last] - coordinates.Span[start]);
                    float turn = float.Sign((near.X * far.Y) - (far.X * near.Y));
                    foreach (uint corner in corners)
                        sums[corner] = (sums[corner].Across + (turn * ((first * far.Y) - (second * near.Y))), sums[corner].Up + (turn * ((second * near.X) - (first * far.X))));
                }

                return [.. sums.Zip(MemoryMarshal.ToEnumerable(body.Normals.Values), static (sum, normal) => {
                    Vector3 across = sum.Across - (normal * Vector3.Dot(normal, sum.Across));
                    Vector3 tangent = Vector3.Normalize(across.LengthSquared() > 0f ? across : Vector3.Cross(normal, float.Abs(normal.X) < 0.9f ? Vector3.UnitX : Vector3.UnitY));
                    return new Vector4(tangent, Vector3.Dot(Vector3.Cross(normal, tangent), sum.Up) < 0f ? -1f : 1f);
                })];
            }
        }
    }
}
