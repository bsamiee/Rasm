using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlotWeight {
    private const double ObjectWeight = -10d;
    private readonly double _millimeters;

    private PlotWeight(double millimeters) => _millimeters = millimeters;

    public static PlotWeight Default { get; } = new(0d);

    public static PlotWeight NoPlot { get; } = new(-1d);

    public Option<UnitsNet.Length> Width => Some(_millimeters).Filter(static width => width > 0d).Map(static width => UnitsNet.Length.FromMillimeters(Quantities.Exact(width)));

    public static PlotWeight Of(LineWidth width) => FromHost(width.Width.Millimeters.ToDouble());

    // --- [HOST]

    public static PlotWeight FromHost(double millimeters) => millimeters < 0d ? NoPlot : new PlotWeight(millimeters);

    public double ToHost() => _millimeters;

    public static Option<PlotWeight> FromSection(double millimeters)
        => Conversions.Present(RhinoMath.IsValidDouble(millimeters) && millimeters >= NoPlot._millimeters, millimeters).Map(FromHost);

    public static double ToSection(Option<PlotWeight> weight) => weight.Map(static held => held._millimeters).IfNone(ObjectWeight);
}
