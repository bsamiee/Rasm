using Rasm.Imaging;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class AreaDistribution {
    private readonly float[] _values;

    private readonly double[] _areas;

    private AreaDistribution(float[] values, double[] areas) {
        (_values, _areas) = (values, areas);
        System.Array.Sort(_values, _areas);
        int reached = System.Array.FindLastIndex(_values, static value => value < float.MaxValue) + 1;
        int first = System.Array.FindIndex(_values, static value => value > -float.MaxValue);
        Reached = first < 0 || reached <= first ? default : first..reached;
        Area = _areas.AsSpan(Reached).ToArray().Sum();
        Unreached = _areas.Sum() - Area;
    }

    private System.Range Reached { get; }

    public double Area { get; }

    public double Unreached { get; }

    public float Least => _values.AsSpan(Reached) is [var least, ..] ? least : float.NaN;

    public float Most => _values.AsSpan(Reached) is [.., var most] ? most : float.NaN;

    public static Fin<AreaDistribution> Of(Seq<(MeasuredSurface Surface, PixelFrame Plane)> rows, int lane = 0)
        => from valid in rows.Map((row, index) => Fault.Unless(row.Surface.Coverage.Size == row.Plane.Size && lane is >= 0 and < 4, ImagingReason.Mismatch, (row.Plane.Size, lane), index))
               .Traverse(identity).As()
           let covered = rows.AsEnumerable().SelectMany(static row => {
               double side = row.Surface.Texel.Meters.ToDouble();
               double texel = side * side;
               return Enumerable.Range(0, row.Plane.Size.Width * row.Plane.Size.Height)
                   .Select(index => (Value: row.Plane[index], Area: texel * row.Surface.Coverage[index].X));
           }).Select(texel => (Value: texel.Value[lane], texel.Area)).Where(static texel => texel.Area > 0d && !float.IsNaN(texel.Value)).ToArray()
           from present in Fault.Unless(covered.Length > 0, ImagingReason.NoSamples, nameof(rows))
           select new AreaDistribution([.. covered.Select(static texel => texel.Value)], [.. covered.Select(static texel => texel.Area)]);

    public Seq<double> Histogram(int bins) {
        double[] sums = new double[int.Max(bins, 1)];
        double step = ((double)Most - Least) / sums.Length;
        (int start, int length) = Reached.GetOffsetAndLength(_values.Length);
        for (int index = start; index < start + length; index++)
            sums[step > 0d ? int.Min((int)((_values[index] - (double)Least) / step), sums.Length - 1) : 0] += _areas[index];
        return toSeq(sums);
    }

    public float At(double share) {
        double sought = double.Clamp(share, 0d, 1d) * Area;
        (int start, int length) = Reached.GetOffsetAndLength(_values.Length);
        double passed = 0d;
        int index = start;
        for (; index < start + length - 1 && passed + _areas[index] < sought; index++)
            passed += _areas[index];
        return length > 0 ? _values[index] : float.NaN;
    }

    public double Above(float value) => Where(held => held > value);

    public double Where(Func<float, bool> chosen) => Enumerable.Range(0, _values.Length).Sum(index => chosen(_values[index]) ? _areas[index] : 0d) / (Area + Unreached);
}
