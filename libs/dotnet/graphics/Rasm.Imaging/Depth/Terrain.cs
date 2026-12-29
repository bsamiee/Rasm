using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Terrain(
    Picture Heights,
    ScenePlane Plane,
    UnitsNet.Length Width, UnitsNet.Length Length) {
    public UnitsNet.Length Rise { get; init; } = UnitsNet.Length.FromMeters(1);

    public int Steps { get; init; } = 192;

    public uint Object { get; init; } = 1u;
    public uint Material { get; init; }

    public Option<(double X, double Y, double Z)> Origin { get; init; }

    public bool Mapped { get; private init; }

    public (double X, double Y, double Z) Place => Origin.IfNone(Plane.Origin);

    public ViewSurface Seen(Camera camera) => SurfacePlane.View(this, camera) with { Origin = Place };

    public Fin<ViewSurface> Map(PixelExtent extent, UnitsNet.Length eye) {
        (Vector3 across, Vector3 up) = Plane.Axes;
        Vector2 size = new((float)Width.Meters, (float)Length.Meters);
        ((double x, double y, double z), (double left, double back, double down)) = (Plane.Origin, Place);
        Vector3 normal = Vector3.Cross(across, up);
        Vector3 stands = new Vector3((float)(x - left), (float)(y - back), (float)(z - down)) + 0.5f * (size.X * across - size.Y * up) + (float)eye.Meters * normal;
        return ViewWindow.Validated(Vector2.Zero, size).Map(window => (this with { Mapped = true }).Seen(new Camera(
            new Matrix4x4(across.X, across.Y, across.Z, 0f, up.X, up.Y, up.Z, 0f, normal.X, normal.Y, normal.Z, 0f, stands.X, stands.Y, stands.Z, 1f), new LensProjection.Orthographic(extent, window), None)));
    }

    public Fin<ModelBody> Body()
        => Heights is Picture.Image { Source: PixelSource.Frame { Data.View: var texels } } ? Meshed(texels) : Fault.Of(ImagingReason.Unsupported, Heights.GetType());

    private ModelBody Meshed(ReadOnlyMemory2D<Vector4> texels) {
        (int columns, int rows, float rise) = (texels.Width, texels.Height, (float)Rise.Meters);
        (Vector3 across, Vector3 up) = Plane.Axes;
        (Vector3 right, Vector3 down, Vector3 normal) = ((float)Width.Meters / columns * across, (float)Length.Meters / rows * -up, Vector3.Cross(across, up));
        float[] heights = [.. Enumerable.Range(0, columns * rows).Select(at => rise * texels.Span[at / columns, at % columns].X)];
        int[] corners = [0, columns, 1, 1, columns, columns + 1];
        uint[] triangles = [.. Enumerable.Range(0, columns * (rows - 1)).Where(at => at % columns < columns - 1
            && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(new(heights[at], heights[at + 1], heights[at + columns], heights[at + columns + 1]))))
            .SelectMany(_ => corners, static (at, offset) => (uint)(at + offset))];
        return new(new MeshBody(Vertices((at, height) => (at % columns + 0.5f) * right + (at / columns + 0.5f) * down + height * normal), triangles) {
            Origin = Plane.Origin,
            Normals = new(Vertices((at, height) => Vector3.Normalize(normal
                - Slope(height, at, at % columns, columns, 1) / right.LengthSquared() * right
                - Slope(height, at, at / columns, rows, columns) / down.LengthSquared() * down)), triangles),
        }) { Object = Some(Object), Materials = [Material], Fill = CutFill.Below };

        Vector3[] Vertices(Func<int, float, Vector3> vertex) => [.. heights.Select((height, at) => vertex(at, Known(height, 0f)))];

        float Slope(float own, int index, int at, int count, int stride) {
            (int before, int after) = (at > 0 ? 1 : 0, at + 1 < count ? 1 : 0);
            return count > 1 ? (Known(heights[index + after * stride], own) - Known(heights[index - before * stride], own)) / (after + before) : 0f;
        }

        static float Known(float height, float own) => float.IsFinite(height) ? height : own;
    }
}
