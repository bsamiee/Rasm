using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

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
