using System.ComponentModel;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One property measured on an object, a texel for each of its atlas")]
public sealed record MeasuredPlane(material_property Property, PixelFrame Values) {
    [Description("Radius in meters a convexity was measured within, 0 for anything else")]
    public float Radius { get; init; }
}

[Description("What was measured on an object laid flat, with the share of each texel it covers")]
public sealed record MeasuredSurface(PixelFrame Coverage, UnitsNet.Length Texel, Seq<MeasuredPlane> Planes) {
    public Option<PixelFrame> Plane(material_property property, float radius = 0f)
        => Planes.Find(plane => plane.Property == property && plane.Radius == radius).Map(static plane => plane.Values);

    [Description("This surface after a change around it: what was measured again, over what was not. A value that moved by no more than both may be off stays as it was, so a change that barely reaches a surface leaves it the same bit for bit")]
    public MeasuredSurface After(MeasuredSurface earlier, Func<material_property, float> error)
        => this with {
            Planes = (earlier.Planes.Filter(plane => !Planes.Exists(again => again.Property == plane.Property)) + Planes.Map(plane => plane with {
                Values = earlier.Plane(plane.Property, plane.Radius).Filter(held => held.Size == plane.Values.Size).Map(held => {
                    Vector4 most = new(2f * error(plane.Property));
                    return plane.Values.Sampled(plane.Values.Content, index =>
                        Vector4.LessThanOrEqualAll(Vector4.Abs(plane.Values[index] - held[index]), most) ? held[index] : plane.Values[index]);
                }).IfNone(plane.Values),
            })).Strict(),
        };

    [Description("This surface with a window of it measured again, as those that a moved neighbor changed. Everything outside the window stays")]
    public MeasuredSurface With(MeasuredSurface window) {
        return this with {
            Coverage = Laid(Coverage, window.Coverage),
            Planes = Planes.Map(plane => plane with { Values = window.Plane(plane.Property, plane.Radius).Fold(plane.Values, Laid) }).Strict(),
        };

        static PixelFrame Laid(PixelFrame held, PixelFrame part) => held.Sampled(held.Content, index => {
            (int row, int column) = int.DivRem(index, held.Size.Width);
            (int x, int y) = (held.Origin.X + column - part.Origin.X, held.Origin.Y + row - part.Origin.Y);
            return x >= 0 && x < part.Size.Width && y >= 0 && y < part.Size.Height ? part[(y * part.Size.Width) + x] : held[index];
        });
    }

    // --- [READING]

    [Description("""
        What was measured, as a design that forms on the object reads it: gone on with past each border, and in meters of a material that lies so many times its size there.
        A distance to something past the reach of the measuring counts as that reach
        """)]
    public Seq<MeasuredPlane> Given(double scale = 1d, float reach = float.MaxValue)
        => Planes.Map(plane => {
            MaterialChannel channel = plane.Property.Channel;
            ReadOnlyMemory2D<float>[] lanes = [.. toSeq(Enumerable.Range(0, channel.Lanes)).Map(lane => Lane(plane.Property, lane, plane.Radius, margin: 2)).Somes()];
            (float unit, float most) = channel.Unit switch {
                parameter_unit.meter => ((float)(1d / scale), reach),
                parameter_unit.per_meter => ((float)scale, float.MaxValue),
                _ => (1f, float.MaxValue),
            };
            return plane with {
                Radius = (float)(plane.Radius / scale),
                Values = Coverage.Sampled(Coverage.Content, index => {
                    (int row, int column) = int.DivRem(index, Coverage.Size.Width);
                    Vector4 value = default;
                    for (int lane = 0; lane < lanes.Length; lane++)
                        value[lane] = unit * (lanes[lane].Span[row, column] is var held && float.IsNaN(held) ? float.Clamp(channel.Unformed[lane], -most, most) : held);
                    return value;
                }),
            };
        }).Strict();

    [Description("The same in textures of a library, which last as long as the scope that asks. A raster planned from them keeps them for itself")]
    public IO<Seq<MaterialSupply>> Supplies(MaterialLibrary library, double scale = 1d, float reach = float.MaxValue)
        => Given(scale, reach).MapM(plane => use(library.Texture(plane.Values)).Map(texture => new MaterialSupply(texture, plane)));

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

public sealed class AreaDistribution : IDistribution {
    private readonly struct Bound(double sought, bool included) : IComparable<float>, IComparable<double> {
        public int CompareTo(double other) => other < sought || (included && other <= sought) ? 1 : -1;

        public int CompareTo(float other) => CompareTo((double)other);
    }

    private readonly float[] _values;

    private readonly double[] _below;

    private readonly (double Under, double Over) _beyond;

    private AreaDistribution((float Value, double Area)[] reached, (double Under, double Over) beyond) {
        _values = [.. reached.Select(static texel => texel.Value)];
        _below = [.. reached.Select(static texel => texel.Area)];
        _beyond = beyond;
        System.Array.Sort(_values, _below);
        for (int index = 1; index < _below.Length; index++)
            _below[index] += _below[index - 1];
    }

    public double Area => _below[^1];

    public double Unreached => _beyond.Under + _beyond.Over;

    public double Least => _values[0];

    public double Most => _values[^1];

    public static Fin<AreaDistribution> Of(Seq<(MeasuredSurface Surface, PixelFrame Plane)> rows, int lane = 0)
        => from valid in rows.Map((row, index) => Fault.Unless(row.Surface.Coverage.Size == row.Plane.Size && lane is >= 0 and < 4, ImagingReason.Mismatch, (row.Plane.Size, lane), index))
               .Traverse(identity).As()
           let covered = rows.AsEnumerable().SelectMany(static row => {
               double side = row.Surface.Texel.Meters.ToDouble();
               double texel = side * side;
               return Enumerable.Range(0, row.Plane.Size.Width * row.Plane.Size.Height)
                   .Select(index => (Value: row.Plane[index], Area: texel * row.Surface.Coverage[index].X));
           }).Select(texel => (Value: texel.Value[lane], texel.Area)).Where(static texel => texel.Area > 0d && !float.IsNaN(texel.Value))
               .ToLookup(static texel => texel.Value switch { >= float.MaxValue => 1, <= -float.MaxValue => -1, _ => 0 })
           from present in Fault.Unless(covered.Contains(0), ImagingReason.NoSamples, nameof(rows))
           select new AreaDistribution([.. covered[0]], (covered[-1].Sum(static texel => texel.Area), covered[1].Sum(static texel => texel.Area)));

    // --- [SHARES]

    public double ShareBelow(double value)
        => ~_values.AsSpan().BinarySearch(new Bound(value, included: true)) switch {
            0 => 0d,
            var reached => _below[reached - 1] / Area,
        };

    public double ValueAt(double share)
        => _values[int.Min(~_below.AsSpan().BinarySearch(new Bound(double.Clamp(share, 0d, 1d) * Area, included: false)), _values.Length - 1)];

    public Seq<double> Histogram(int bins) {
        int count = int.Max(1, bins);
        Seq<double> below = toSeq(Range(1, count)).Map(bin => ShareBelow(double.Lerp(Least, Most, (double)bin / count))).Strict();
        return below.Zip(0d.Cons(below), static (through, before) => through - before).Strict();
    }

    public double Above(double value) => ((1d - ShareBelow(value)) * Area + (value < float.MaxValue ? _beyond.Over : 0d)) / (Area + Unreached);

    public double Where(Func<double, bool> chosen)
        => (Enumerable.Range(0, _values.Length).Sum(index => chosen(_values[index]) ? _below[index] - (index > 0 ? _below[index - 1] : 0d) : 0d)
            + (chosen(-float.MaxValue) ? _beyond.Under : 0d) + (chosen(float.MaxValue) ? _beyond.Over : 0d)) / (Area + Unreached);
}
