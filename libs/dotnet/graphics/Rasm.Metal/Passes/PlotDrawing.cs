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

[Flags]
public enum CellOutput { None = 0, Bins = 1 << 0, Values = 1 << 1, Both = Bins | Values }

public sealed record MarkOutline(float Corners = 0f, float Inset = 0f, float Roundness = 0f, float Arm = 0f, float Aspect = 1f, float Turn = 0f) {
    public Option<(Vector4 Tile, float Area)> Atlas { get; init; }

    internal chart_shape Parameters() => new() {
        corners = Corners, inset = Inset, roundness = Roundness, arm = Arm, aspect = Aspect, turn = Turn,
        tile = Atlas.Map(static item => item.Tile).IfNone(Vector4.Zero), ink = Atlas.Map(static item => item.Area).IfNone(0f),
    };
}

public sealed class BinnedRows {
    internal chart_lattice Lattice { get; }
    internal chart_crowding Crowding { get; }
    public Option<KernelRows> Bins { get; }
    public Option<Picture> Values { get; }
    public Option<Picture> Tints { get; }

    internal BinnedRows(chart_binning settings, KernelRun run, CellOutput output) {
        (Lattice, Crowding) = (settings.lattice, settings.crowding);
        Bins = output.HasFlag(CellOutput.Bins) ? Some(run.Rows()) : None;
        Values = output.HasFlag(CellOutput.Values) ? Some(run.Values((int)Bins.IsSome.Flag)) : None;
        Tints = settings.category.knots is 0 ? None : Some(run.Picture(run.Outputs.Count - 1));
    }
}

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

    public Fin<BinnedRows> Binned(PlotColumns rows, PixelExtent cells, CellMeasure measure = CellMeasure.Count, bool hexagons = false,
        Option<PlotColumn> value = default, Option<PlotResponse> category = default, Vector2 handover = default, float thinning = 0f,
        int first = 0, Vector2 merged = default, float area = 1f, CellOutput output = CellOutput.Both) {
        PlotColumn numbers = value.IfNone(() => PlotColumn.Constant(1d));
        PlotResponse colors = category.IfNone(() => PlotResponse.Number(0f));
        return from admitted in Fault.Unless(first >= 0 && rows.Count > 0, ImagingReason.Range, (first, rows.Count))
               from table in PlotTable.Of(this, [rows], [colors])
               let settings = new chart_binning {
                   rows = table.Rows[0], category = table[colors], value = numbers.Measured(), statistic = (chart_statistic)measure,
                   lattice = new chart_lattice {
                       across = Across.Parameters(), up = Up.Parameters(), columns = (uint)cells.Width, rows = (uint)cells.Height,
                       cell = hexagons ? chart_cell.hexagonal : chart_cell.rectangular, first = (uint)first, merged = merged, area = area,
                   },
                   crowding = new chart_crowding { handover = handover, thinning = thinning },
               }
               from requested in Fault.Unless((output & CellOutput.Both) is not CellOutput.None || settings.category.knots > 0, ImagingReason.Missing, output)
               from run in table.Run(cells, nameof(Planners.chart_bins_plan), settings,
                   [.. output.HasFlag(CellOutput.Bins) ? Seq((chart_bins_role.bins, sizeof(uint))) : [],
                    .. output.HasFlag(CellOutput.Values) ? Seq((chart_bins_role.picture, 0)) : [], .. settings.category.knots is 0 ? [] : Seq((chart_bins_role.tints, 0))],
                   _ => ChartGeometry.chart_bins_size(settings), [(chart_bins_role.knots, table.Knots)], numbers.Memory.Map(static held => new PlannedSource(held)))
               select new BinnedRows(settings, run, output);
    }

    // --- [INK]

    public Fin<Picture> Marked(Picture target, PlotColumns rows, Seq<MarkOutline> shapes = default, Option<Picture> atlas = default,
        Option<BinnedRows> bins = default, Vector4 outline = default, float width = 0f, Option<PlotColumns> earlier = default, float progress = 1f) {
        KernelRows outlines = KernelRows.Of<chart_shape>(shapes.IsEmpty ? [new MarkOutline().Parameters()] : [.. shapes.Map(static shape => shape.Parameters())]);
        return Fault.Unless(bins.ForAll(static cells => cells.Bins.IsSome), ImagingReason.Missing, nameof(BinnedRows.Bins)).Bind(_ =>
            Inked(target, rows, earlier, progress, nameof(Planners.chart_marks_plan), (current, before, share) => new chart_marks {
                frame = Frame, page = Page, rows = current, earlier = before, progress = share, shapes = (uint)outlines.Count,
                outline = outline, outline_width = width, lattice = bins.Map(static cells => cells.Lattice).IfNone(default(chart_lattice)),
                crowding = bins.Map(static cells => cells.Crowding).IfNone(default(chart_crowding)),
            }, [(chart_ink_role.shapes, outlines), (chart_ink_role.atlas, atlas), (chart_ink_role.bins, PlannedSource.Of(bins.Bind(static cells => cells.Bins)))]));
    }

    public Fin<Picture> Barred(Picture target, PlotColumns rows, BarColor follow = BarColor.Row, Vector4 corners = default, Vector2 gap = default, Vector2 least = default,
        Vector4 outline = default, float width = 0f, Option<(float Radius, float Strength, float Falloff)> glow = default, Option<KernelRows> cushions = default,
        Option<Vector3> light = default, float ambient = 1f, Option<PlotColumns> earlier = default, float progress = 1f)
        => Inked(target, rows, earlier, progress, nameof(Planners.chart_bars_plan), (current, before, share) => new chart_bars {
            frame = Frame, page = Page, rows = current, earlier = before, progress = share, follow = (chart_follow)follow,
            edge = new chart_edge { corners = corners, gap = gap, least = least }, outline = outline, outline_width = width, light = light.Map(Vector3.Normalize).IfNone(Vector3.UnitZ), ambient = ambient,
            glow = glow.Map(static held => new chart_glow { radius = held.Radius, strength = held.Strength, falloff = held.Falloff }).IfNone(default(chart_glow)),
        }, [(chart_ink_role.cushions, PlannedSource.Of(cushions))]);

    private Fin<Picture> Inked<T>(Picture target, PlotColumns rows, Option<PlotColumns> earlier, float progress, string planner,
        Func<chart_rows, chart_rows, float, T> settings, Seq<(chart_ink_role Role, PlannedSource Source)> read) where T : unmanaged
        => from drawn in Fault.Unless(rows.Count > 0 || earlier.Exists(static before => before.Count > 0), ImagingReason.Range, rows.Count)
           from table in PlotTable.Of(this, rows.Cons(earlier.ToSeq()))
           select Inked(target, table, planner, settings(table.Rows[0], table.Rows[^1], earlier.IsSome ? progress : 1f), read);

    internal Picture Inked<T>(Picture target, PlotTable table, string planner, T settings, Seq<(chart_ink_role Role, PlannedSource Source)> read) where T : unmanaged
        => (PlannedOperation.Of(planner, settings, chart_ink_role.picture, [(chart_ink_role.knots, table.Knots), .. read]) with { Reached = table.Reached })
            .Run(Size, version: None, new KernelOutput.Updated(target)).Picture();
}
