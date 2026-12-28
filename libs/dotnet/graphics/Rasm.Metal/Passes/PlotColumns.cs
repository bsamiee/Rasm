using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A column of numbers already on the GPU. Its caller owns the buffers until the drawing is submitted")]
public sealed record PlotColumn {
    private readonly chart_column _column;
    internal Seq<KernelResource> Memory { get; }
    public double Shift { get; init; }

    private PlotColumn(chart_column column, Seq<KernelResource> memory = default) => (_column, Memory) = (column, memory);

    public static PlotColumn Index { get; } = new(new chart_column { scalar = chart_scalar.row });

    public static PlotColumn Constant(double number) => new(new chart_column { scalar = chart_scalar.constant }) { Shift = number };

    [Description("Offset and stride in bytes, a bit of presence for each element where some are missing. A capacity wraps the rows back to the start of the buffer. A count of zero uses all available rows")]
    public static Fin<PlotColumn> Of<T>(BufferLease values, int count, int offset = 0, int stride = 0, int first = 0, int capacity = 0,
        Option<(BufferLease Bits, int Offset)> present = default) where T : unmanaged, INumber<T> {
        int width = Unsafe.SizeOf<T>();
        int step = stride is 0 ? width : stride;
        long bytes = (long)values.Length - offset;
        long slots = step > 0 && offset >= 0 && bytes >= width ? 1 + (bytes - width) / step : 0;
        long stated = present.Fold(slots, static (room, mask) => mask.Offset < 0 ? 0L : long.Min(room, ((long)mask.Bits.Length - mask.Offset) * 8));
        long available = capacity is 0 ? stated - first : capacity <= stated && first < capacity ? capacity : 0;
        long rows = count is 0 ? available : long.Min(count, available);
        return first < 0 || rows <= 0 ? Fault.Of(ImagingReason.NoSamples, (count, offset, stride, first, capacity)) : Scalar(default(T)).Map(scalar => new PlotColumn(new chart_column {
            values = values.Buffer.GpuAddress + (ulong)offset, present = present.Map(static mask => mask.Bits.Buffer.GpuAddress + (ulong)mask.Offset).IfNone(0UL),
            scalar = scalar, count = uint.CreateSaturating(rows), stride = (uint)step, first = (uint)first, capacity = (uint)capacity,
        }, [Held(values), .. present.Map(static mask => Held(mask.Bits)).ToSeq()]));
    }

    internal chart_column Measured(double from = 0d) {
        double origin = from - Shift;
        float high = (float)origin;
        return _column with { origin = new Vector2(high, (float)(origin - high)), number = (float)-origin };
    }

    private static KernelRows.Held Held(BufferLease lease) => new KernelRows.Held(lease, int.CreateSaturating(lease.Length), sizeof(byte));

    private static Fin<chart_scalar> Scalar<T>(T number) where T : unmanaged
        => number switch {
            Half => chart_scalar.float16,
            float => chart_scalar.float32,
            double => chart_scalar.float64,
            sbyte => chart_scalar.int8,
            short => chart_scalar.int16,
            int => chart_scalar.int32,
            long => chart_scalar.int64,
            byte => chart_scalar.uint8,
            ushort => chart_scalar.uint16,
            uint => chart_scalar.uint32,
            ulong => chart_scalar.uint64,
            _ => Fault.Of(ImagingReason.Unsupported, typeof(T)),
        };
}

[Description("The numbers at the ends of an axis, stated relative to an origin near the view for dates and other large coordinates")]
public sealed record PlotScale(float From, float To) {
    public double Origin { get; init; }
    public ScaleCurve Curve { get; init; } = Scale.Free.Curve;
    public Option<float> Middle { get; init; }
    public float Interval { get; init; }
    public float Banding { get; init; }
    public float Edge { get; init; }

    internal shading_value_scale Parameters() {
        shading_value_scale scale = ShadingTypes.shading_value_scale_between(From, To) with { middle = Middle.IfNone(From), interval = Interval, banding = Banding, origin = Edge };
        return Curve switch {
            ScaleCurve.Linear => scale,
            ScaleCurve.Log => scale with { transfer = shading_value_transfer.logarithmic },
            ScaleCurve.Power power => scale with { transfer = shading_value_transfer.power, strength = (float)power.Exponent },
            ScaleCurve.SymmetricLog symmetric => scale with { transfer = shading_value_transfer.symmetric, strength = (float)symmetric.Threshold },
            ScaleCurve.Periodic periodic => scale with { period = (float)periodic.Period },
        };
    }
}

[Description("How a column controls the size, angle, color or opacity of each mark")]
public sealed record PlotResponse(PlotColumn Column) {
    public PlotScale Scale { get; init; } = new(0f, 1f);
    public Response<Vector4> Response { get; init; } = new();
    [Description("One row of values in rising order, where the scale measures ranks")] public Option<TextureLease> Ranks { get; init; }

    public static PlotResponse Number(float value) => new(PlotColumn.Constant(value));
    public static PlotResponse Color(Vector4 value) => new(PlotColumn.Constant(0d)) { Response = new(new Knot<Vector4>(0d, value)) };

    internal chart_channel Parameters(int first) => new() {
        column = Column.Measured(Scale.Origin), scale = Ranks.IsSome ? Scale.Parameters() with { transfer = shading_value_transfer.ranked } : Scale.Parameters(),
        ranks = new shading_texture_table { handle = Ranks.Map(static lease => lease.Texture.GpuResourceId.Impl).IfNone(0UL) },
        first = (uint)first, knots = (uint)Response.Knots.Count,
        blend = Response.Blend.Map(smooth: field_blend.smooth, linear: field_blend.linear, step: field_blend.step, pigment: field_blend.pigment, perceptual: field_blend.perceptual),
    };
}

[Description("Columns read together. Ends state intervals, and a shape column selects among the outlines supplied for a drawing")]
public sealed record PlotColumns(int Count, PlotColumn Across, PlotColumn Up) {
    private readonly Option<PlotColumn> _acrossEnd;
    private readonly Option<PlotColumn> _upEnd;

    public PlotColumn AcrossEnd { get => _acrossEnd.IfNone(Across); init => _acrossEnd = value; }
    public PlotColumn UpEnd { get => _upEnd.IfNone(Up); init => _upEnd = value; }
    public PlotColumn Shape { get; init; } = PlotColumn.Constant(0d);
    public PlotResponse Radius { get; init; } = PlotResponse.Number(1f);
    public PlotResponse Turn { get; init; } = PlotResponse.Number(0f);
    public PlotResponse Color { get; init; } = PlotResponse.Color(Vector4.One);
    public PlotResponse Opacity { get; init; } = PlotResponse.Number(1f);
    public bool Anchored { get; init; } = true;

    internal Seq<PlotResponse> Channels => [Radius, Turn, Color, Opacity];
    internal Seq<PlotColumn> Places => [Across, Up, AcrossEnd, UpEnd, Shape];
}

internal sealed class PlotTable {
    private readonly PlotScale _across;
    private readonly PlotScale _up;
    private readonly Seq<PlotColumns> _rows;
    private readonly int _first;
    private readonly Seq<PlotResponse> _channels;
    private readonly Seq<chart_channel> _placed;

    internal PlotTable(PlotScale across, PlotScale up, Seq<PlotColumns> rows, Seq<PlotResponse> others = default) {
        (_across, _up, _rows, _first) = (across, up, rows, others.Count);
        _channels = (others + rows.Bind(static row => row.Channels)).Strict();
        _placed = _channels.Offsets(0, static (at, channel) => at + channel.Response.Knots.Count, static (channel, at) => channel.Parameters(at)).Strict();
    }

    internal Seq<PlannedSource> Reached => ((_rows.Bind(static row => row.Places) + _channels.Map(static channel => channel.Column)).Bind(static column => column.Memory)
        + _channels.Choose(static channel => channel.Ranks.Map<KernelResource>(static lease => new KernelVolume.Held(lease)))).Distinct().Map(static held => new PlannedSource(held)).Strict();

    internal PlannedSource Knots => PlannedSource.Of(Some(_channels.Bind(static channel => channel.Response.Knots)).Filter(static knots => !knots.IsEmpty)
        .Map(static knots => KernelRows.Of([.. knots.Map(static knot => new field_knot { at = (float)knot.At, value = knot.Value })])));

    internal chart_channel Channel(int index) => _placed[index];

    internal chart_rows Row(int index) {
        PlotColumns row = _rows[index];
        int start = _first + index * row.Channels.Count;
        return new() {
            across = row.Across.Measured(_across.Origin), up = row.Up.Measured(_up.Origin), across_end = row.AcrossEnd.Measured(_across.Origin), up_end = row.UpEnd.Measured(_up.Origin),
            shape = row.Shape.Measured(), radius = Channel(start), turn = Channel(start + 1), color = Channel(start + 2), opacity = Channel(start + 3),
            count = (uint)row.Count, anchored = row.Anchored.Flag,
        };
    }
}
