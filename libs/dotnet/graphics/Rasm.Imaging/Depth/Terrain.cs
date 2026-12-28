using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Properties;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Ground that rises from a plane as a picture of heights says")]
public sealed record Terrain(
    [property: Description("Heights in red, in units of the rise. Not a number or infinite where none is known")] Picture Heights,
    [property: Description("Plane they rise from, its origin at the top left corner of the picture and its up toward the top")] ScenePlane Plane,
    UnitsNet.Length Width, UnitsNet.Length Length) {
    [Description("Height of one unit of the picture, with any exaggeration")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Rise { get; init; } = UnitsNet.Length.FromMeters(1);

    [Description("Cells and coarser blocks of them a ray may cross")]
    [Range(1, 512)] [Usual(64d, 256d)] public int Steps { get; init; } = 192;

    public uint Object { get; init; } = 1u;
    public uint Material { get; init; }

    [Description("Place in the world its views are measured from, which has to be that of a model seen with it. Omit for the origin of its plane")]
    public Option<(double X, double Y, double Z)> Origin { get; init; }

    [Description("Whether the whole of it lies over the picture as a map")]
    public bool Mapped { get; private init; }

    public (double X, double Y, double Z) Place => Origin.IfNone(Plane.Origin);

    public ViewSurface Seen(Camera camera) => SurfacePlane.View(this, camera) with { Origin = Place };

    [Description("The whole ground from straight above, as a map with the up of its plane at the top. The eye stands so far over the plane, and above every height")]
    public Fin<ViewSurface> Map(PixelExtent extent, UnitsNet.Length eye) {
        (Vector3 across, Vector3 up) = Plane.Axes;
        Vector2 size = new((float)Width.Meters, (float)Length.Meters);
        ((double x, double y, double z), (double left, double back, double down)) = (Plane.Origin, Place);
        Vector3 normal = Vector3.Cross(across, up);
        Vector3 stands = new Vector3((float)(x - left), (float)(y - back), (float)(z - down)) + 0.5f * (size.X * across - size.Y * up) + (float)eye.Meters * normal;
        return ViewWindow.Validated(Vector2.Zero, size).Map(window => (this with { Mapped = true }).Seen(new Camera(
            new Matrix4x4(across.X, across.Y, across.Z, 0f, up.X, up.Y, up.Z, 0f, normal.X, normal.Y, normal.Z, 0f, stands.X, stands.Y, stands.Z, 1f), new LensProjection.Orthographic(extent, window), None)));
    }

    [Description("The ground as a body of a model, which stands among the others in one view and is cut as earth. Its heights come from a frame, so those a GPU makes are rendered first")]
    public Fin<ModelBody> Body()
        => Heights is Picture.Image { Source: PixelSource.Frame { Data.View: var texels } } ? Meshed(texels) : Fault.Of(ImagingReason.Unsupported, Heights.GetType());

    private ModelBody Meshed(ReadOnlyMemory2D<Vector4> texels) {
        (int columns, int rows, float rise) = (texels.Width, texels.Height, (float)Rise.Meters);
        (Vector3 across, Vector3 up) = Plane.Axes;
        (Vector3 right, Vector3 down, Vector3 normal) = ((float)Width.Meters / columns * across, (float)Length.Meters / rows * -up, Vector3.Cross(across, up));
        float[] heights = [.. Enumerable.Range(0, columns * rows).Select(at => rise * texels.Span[at / columns, at % columns].X)];
        uint[] triangles = [.. Enumerable.Range(0, columns * int.Max(rows - 1, 0)).Where(at => at % columns < columns - 1
            && float.IsFinite(heights[at] + heights[at + 1] + heights[at + columns] + heights[at + columns + 1]))
            .SelectMany(at => (uint[])[(uint)at, (uint)(at + columns), (uint)(at + 1), (uint)(at + 1), (uint)(at + columns), (uint)(at + columns + 1)])];
        return new(new MeshBody(Vertices((x, y, height) => (x + 0.5f) * right + (y + 0.5f) * down + height * normal), triangles) {
            Origin = Plane.Origin,
            Normals = new(Vertices((x, y, height) => Vector3.Normalize(normal
                - Slope(height, x, columns, step => y * columns + step) / right.LengthSquared() * right - Slope(height, y, rows, step => step * columns + x) / down.LengthSquared() * down)), triangles),
        }) { Object = Some(Object), Materials = [Material], Fill = CutFill.Below };

        Vector3[] Vertices(Func<int, int, float, Vector3> vertex)
            => [.. heights.Select((height, at) => vertex(at % columns, at / columns, float.IsFinite(height) ? height : 0f))];

        float Slope(float own, int at, int count, Func<int, int> place) {
            (int before, int after) = (int.Max(at - 1, 0), int.Min(at + 1, count - 1));
            return after > before ? (Known(heights[place(after)], own) - Known(heights[place(before)], own)) / (after - before) : 0f;
        }

        static float Known(float height, float own) => float.IsFinite(height) ? height : own;
    }
}
