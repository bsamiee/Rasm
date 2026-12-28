using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CellMeasure {
    Count = (int)chart_statistic.count, Sum = (int)chart_statistic.sum, Mean = (int)chart_statistic.mean, Least = (int)chart_statistic.least, Most = (int)chart_statistic.most,
}

public enum BarColor { Row = (int)chart_follow.row, Rise = (int)chart_follow.rise, Across = (int)chart_follow.across }

[Description("An outline of unit area, geometric or drawn from a signed distance atlas. Turn is in radians")]
public sealed record MarkOutline(float Corners = 0f, float Inset = 0f, float Roundness = 0f, float Arm = 0f, float Aspect = 1f, float Turn = 0f) {
    public Option<(Vector4 Tile, float Area)> Atlas { get; init; }
    internal chart_shape Parameters() => new() {
        corners = Corners, inset = Inset, roundness = Roundness, arm = Arm, aspect = Aspect, turn = Turn,
        tile = Atlas.Map(static item => item.Tile).IfNone(Vector4.Zero), ink = Atlas.Map(static item => item.Area).IfNone(0f),
    };
}

[Description("Counts, sums, extrema and category counts in GPU memory, and the pictures of their measure and mixed colors")]
public sealed class BinnedRows {
    internal chart_lattice Lattice { get; }
    internal chart_crowding Crowding { get; }
    public KernelRows Bins { get; }
    public Picture Values { get; }
    public Option<Picture> Tints { get; }

    internal BinnedRows(chart_binning settings, KernelRun run) {
        (Lattice, Crowding, Bins, Values) = (settings.lattice, settings.crowding, run.Rows(), run.Values(1));
        Tints = settings.category.knots is 0 ? None : Some(run.Picture(2));
    }
}

[Description("Where numbers fall on the page. A clip transform places the page on a model. With an arc, origin is the center and extent holds the two radii")]
public sealed record PlotDrawing(PixelExtent Size, PlotScale Across, PlotScale Up) {
    private readonly Option<Vector2> _origin;
    private readonly Option<Vector2> _extent;
    private readonly Option<Matrix4x4> _clip;

    public Vector2 Origin { get => _origin.IfNone(new Vector2(0f, Size.Height)); init => _origin = value; }
    public Vector2 Extent { get => _extent.IfNone(new Vector2(Size.Width, -Size.Height)); init => _extent = value; }
    public Option<(float Start, float Sweep)> Arc { get; init; }
    public Matrix4x4 Clip { get => _clip.IfNone(() => Matrix4x4.CreateOrthographicOffCenter(0f, Size.Width, Size.Height, 0f, 0f, -1f)); init => _clip = value; }
    public ColorEncoding Encoding { get; init; } = ColorEncoding.LinearSrgb;

    internal chart_page Page => new() { extent = new Vector2(Size.Width, Size.Height), clip = Clip, encoding = Encoding.Stored };
    internal chart_frame Frame => new() {
        across = Across.Parameters(), up = Up.Parameters(), origin = Origin, extent = Extent,
        layout = Arc.IsSome ? chart_layout.round : chart_layout.rectangular, start = Arc.Map(static arc => arc.Start).IfNone(0f), sweep = Arc.Map(static arc => arc.Sweep).IfNone(0f),
    };

    // --- [CELLS]

    [Description("Bin the rows into rectangular or hexagonal cells. Handover sets the counts at which marks begin and finish giving way to the cell")]
    public BinnedRows Binned(PlotColumns rows, PixelExtent cells, CellMeasure measure = CellMeasure.Count, bool hexagons = false,
        Option<PlotColumn> value = default, Option<PlotResponse> category = default, Vector2 handover = default, float thinning = 0f,
        int first = 0, Vector2 merged = default, float area = 1f) {
        PlotColumn numbers = value.IfNone(() => PlotColumn.Constant(1d));
        PlotTable table = new(Across, Up, [rows], [category.IfNone(() => PlotResponse.Number(0f))]);
        chart_binning settings = new() {
            rows = table.Row(0), category = table.Channel(0), value = numbers.Measured(), statistic = (chart_statistic)measure,
            lattice = new chart_lattice {
                across = Across.Parameters(), up = Up.Parameters(), columns = (uint)cells.Width, rows = (uint)cells.Height,
                cell = hexagons ? chart_cell.hexagonal : chart_cell.rectangular, first = (uint)first, merged = merged, area = area,
            },
            crowding = new chart_crowding { handover = handover, thinning = thinning },
        };
        bool tinted = settings.category.knots is not 0;
        Seq<chart_bins_role> roles = tinted ? [chart_bins_role.bins, chart_bins_role.picture, chart_bins_role.tints] : [chart_bins_role.bins, chart_bins_role.picture];
        PlannedOperation operation = PlannedOperation.Of(nameof(Planners.chart_bins_plan), _ => settings, roles, [(chart_bins_role.knots, table.Knots)]) with {
            Reached = table.Reached + numbers.Memory.Map(static held => new PlannedSource(held)),
        };
        KernelOutput.Rows bins = KernelOutput.Rows.Of<uint>(checked((int)ChartGeometry.chart_bins_size(settings) / sizeof(uint)));
        return new(settings, operation.Run(cells, version: None, [bins, new KernelOutput.Picture(), .. (tinted ? Seq<KernelOutput>(new KernelOutput.Picture()) : [])]));
    }

    // --- [INK]

    [Description("Draw the marks in view over a picture, interpolating from the earlier positions, sizes, turns and colors")]
    public Picture Marked(Picture target, PlotColumns rows, Seq<MarkOutline> shapes = default, Option<Picture> atlas = default,
        Option<BinnedRows> bins = default, Vector4 outline = default, float width = 0f, Option<PlotColumns> earlier = default, float progress = 1f) {
        PlotTable table = new(Across, Up, [rows, earlier.IfNone(rows)]);
        KernelRows outlines = KernelRows.Of<chart_shape>(shapes.IsEmpty ? [new MarkOutline().Parameters()] : [.. shapes.Map(static shape => shape.Parameters())]);
        return Inked(target, table, nameof(Planners.chart_marks_plan), new chart_marks {
            frame = Frame, page = Page, rows = table.Row(0), earlier = table.Row(1), progress = earlier.IsSome ? progress : 1f, shapes = (uint)outlines.Count,
            outline = outline, outline_width = width, lattice = bins.Map(static cells => cells.Lattice).IfNone(default(chart_lattice)),
            crowding = bins.Map(static cells => cells.Crowding).IfNone(default(chart_crowding)),
        }, [(chart_ink_role.shapes, outlines), (chart_ink_role.atlas, atlas), (chart_ink_role.bins, PlannedSource.Of(bins.Map(static cells => cells.Bins)))]);
    }

    [Description("Draw each interval with its own color or a color by rise or position. A cushion holds the slope and curvature of each bar")]
    public Picture Barred(Picture target, PlotColumns rows, BarColor follow = BarColor.Row, Vector4 corners = default, Vector2 gap = default, Vector2 least = default,
        Vector4 outline = default, float width = 0f, Option<(float Radius, float Strength, float Falloff)> glow = default, Option<KernelRows> cushions = default,
        Option<Vector3> light = default, float ambient = 1f, Option<PlotColumns> earlier = default, float progress = 1f) {
        PlotTable table = new(Across, Up, [rows, earlier.IfNone(rows)]);
        return Inked(target, table, nameof(Planners.chart_bars_plan), new chart_bars {
            frame = Frame, page = Page, rows = table.Row(0), earlier = table.Row(1), progress = earlier.IsSome ? progress : 1f, follow = (chart_follow)follow,
            edge = new chart_edge { corners = corners, gap = gap, least = least }, outline = outline, outline_width = width, light = light.Map(Vector3.Normalize).IfNone(Vector3.UnitZ), ambient = ambient,
            glow = glow.Map(static held => new chart_glow { radius = held.Radius, strength = held.Strength, falloff = held.Falloff }).IfNone(default(chart_glow)),
        }, [(chart_ink_role.cushions, PlannedSource.Of(cushions))]);
    }

    internal Picture Inked<T>(Picture target, PlotTable table, string planner, T settings, Seq<(chart_ink_role Role, PlannedSource Source)> read) where T : unmanaged
        => (PlannedOperation.Of(planner, settings, chart_ink_role.picture, [(chart_ink_role.knots, table.Knots), .. read]) with { Reached = table.Reached })
            .Run(Size, version: None, new KernelOutput.Updated(target)).Picture();
}
