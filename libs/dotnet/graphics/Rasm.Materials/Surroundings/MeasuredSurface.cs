using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeasuredPlane(material_property Property, PixelFrame Values) {
    public float Radius { get; init; }
}

public sealed record MeasuredSurface(PixelFrame Coverage, UnitsNet.Length Texel, Seq<MeasuredPlane> Planes) {
    public Option<PixelFrame> Plane(material_property property, float radius = 0f)
        => Planes.Find(plane => plane.Property == property && plane.Radius == radius).Map(static plane => plane.Values);

    public Option<ReadOnlyMemory2D<float>> Lane(material_property property, int lane = 0, float radius = 0f, int margin = 4)
        => Plane(property, radius).Filter(_ => lane is >= 0 and < 4).Map(plane => {
            (int width, int height) = (plane.Size.Width, plane.Size.Height);
            bool[] filled = [.. Enumerable.Range(0, width * height).Select(index => Coverage[index].X > 0f)];
            float[] values = [.. filled.Select((covered, index) => covered && float.Abs(plane[index][lane]) < float.MaxValue ? plane[index][lane] : float.NaN)];
            for (int ring = 0; ring < margin; ring++)
                foreach ((int index, float value) in Ring(filled, values, width))
                    (filled[index], values[index]) = (true, value);
            return new ReadOnlyMemory2D<float>(values, height, width);
        });

    private static (int Index, float Value)[] Ring(bool[] filled, float[] values, int width)
        => [.. ParallelEnumerable.Range(0, filled.Length).Where(index => !filled[index]).SelectMany(index => {
            (int row, int column) = int.DivRem(index, width);
            (int found, int reached, float sum) = (0, 0, 0f);
            for (int y = int.Max(0, row - 1); y <= int.Min(filled.Length / width - 1, row + 1); y++)
                for (int at = y * width + int.Max(0, column - 1); at <= y * width + int.Min(width - 1, column + 1); at++)
                    if (filled[at])
                        (found, reached, sum) = float.IsNaN(values[at]) ? (found + 1, reached, sum) : (found + 1, reached + 1, sum + values[at]);
            return found is 0 ? System.Array.Empty<(int, float)>() : [(index, reached is 0 ? float.NaN : sum / reached)];
        })];
}
