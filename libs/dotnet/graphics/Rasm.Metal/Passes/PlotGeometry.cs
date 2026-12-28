using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Visible parts of a set of lines. Each line has one path and one indirect draw count. Its runs stop at gaps")]
public sealed class ReducedLines {
    private readonly PlotDrawing _drawing;
    private readonly chart_buckets _buckets;

    public KernelRows Buckets { get; }
    public KernelRows Joints { get; }
    public KernelRows Distances { get; }
    public KernelRows Counts { get; }
    public KernelRows Runs { get; }
    public KernelRows Paths { get; }
    public int RunsPerLine => (int)ChartGeometry.chart_series_runs(_buckets);

    internal ReducedLines(PlotDrawing drawing, chart_buckets buckets, KernelRun run, KernelRows paths) {
        (_drawing, _buckets) = (drawing, buckets);
        (Buckets, Joints, Distances, Counts, Runs, Paths) = (run.Rows(), run.Rows(1), run.Rows(2), run.Rows(3), run.Rows(4), paths);
    }

    [Description("Fill to another line, or to a level in the units of the vertical axis. The color follows the value beneath each pixel")]
    public Picture Band(Picture target, int upper, PlotResponse color, Option<int> lower = default, double level = 0d, float opacity = 1f) {
        PlotTable table = new(_drawing.Across, _drawing.Up, [], [color]);
        return _drawing.Inked(target, table, nameof(Planners.chart_band_plan), new chart_band {
            frame = _drawing.Frame, page = _drawing.Page, buckets = _buckets, color = table.Channel(0), level = (float)(level - _drawing.Up.Origin),
            upper = (uint)upper, lower = lower.Map(static index => (uint)index).IfNone(InternalMetalTypes.chart_series_none), opacity = opacity,
        }, [(chart_ink_role.buckets, Buckets)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlotGeometry {
    extension(PlotDrawing drawing) {
        [Description("Reduce columns in increasing horizontal order to a pixel's worth of samples at a time. A stream holds the distances of the same lines through a pan")]
        public ReducedLines Reduced(Seq<PlotColumns> lines, float pixel = 1f, Option<object> stream = default, Option<KernelRows> ribbons = default) {
            PlotTable table = new(drawing.Across, drawing.Up, lines);
            chart_buckets buckets = ChartGeometry.chart_buckets_over(drawing.Frame, pixel, InternalMetalTypes.chart_most_buckets, drawing.Across.Origin);
            chart_series_drawing settings = new() { frame = drawing.Frame, count = (uint)lines.Count, buckets = buckets };
            Seq<int> indices = toSeq(Range(0, lines.Count));
            KernelRows rows = KernelRows.Of<chart_rows>([.. indices.Map(table.Row)]);
            KernelRows strokes = ribbons.IfNone(() => KernelRows.Of<vector_ribbon>([.. indices.Map(static index => new vector_ribbon {
                path = (uint)index, stroke = (uint)index, paint = (uint)index, identity = (uint)index + 1u, beneath = NativeMethods.vector_none, beneath_paint = NativeMethods.vector_none,
            })]));
            Seq<chart_series_role> roles = [chart_series_role.buckets, chart_series_role.joints, chart_series_role.distances, chart_series_role.counts, chart_series_role.runs];
            PlannedOperation operation = PlannedOperation.Of(nameof(Planners.chart_series_plan), _ => settings, roles,
                [(chart_series_role.rows, rows), (chart_series_role.lines, strokes)]) with { Reached = table.Reached, Kept = stream };
            KernelRows paths = KernelRows.Of<vector_ribbon_path>([.. indices.Map(index => ChartGeometry.chart_series_path(buckets, (uint)index))]);
            return new(drawing, buckets, operation.Run(drawing.Size, version: None, Output<chart_bucket>(roles[0]), Output<vector_joint>(roles[1]),
                Output<float>(roles[2]), Output<(uint, uint, uint)>(roles[3]), Output<vector_ribbon>(roles[4])), paths);

            KernelOutput.Rows Output<T>(chart_series_role role) where T : unmanaged
                => KernelOutput.Rows.Of<T>(checked((int)(ChartGeometry.chart_series_size(buckets, settings.count, role) / (nuint)Unsafe.SizeOf<T>())));
        }

        [Description("Streak values, arrow positions and a ribbon for each trail, all from the same field. Life, tail and time are seconds, pace is pixels per second")]
        public (Picture Streaks, KernelRows Arrows, KernelRows Joints, KernelRows Distances, KernelRows Paths, KernelRows Trails, KernelRows Paints) Flow(
            Picture vectors, PixelExtent texels, Vector2 corner, Vector2 step, Vector2 axes, float reference, float length, float grain, float spacing, int steps,
            PlotResponse color, Vector2 life, float tail, float pace, float time, int stations, uint seed = 0, bool unoriented = false, float phase = 0f, float ripple = 0f, float contrast = 1f,
            float density = 1f, float thickness = 1f, float strength = 1f, float fading = 0f, Option<Picture> coverage = default, Option<Picture> width = default, Option<Picture> light = default,
            Option<Picture> noise = default) {
            PlotTable table = new(drawing.Across, drawing.Up, [], [color]);
            chart_flow_drawing settings = new() {
                width = (uint)texels.Width, height = (uint)texels.Height,
                flow = new chart_flow {
                    corner = corner, step = step, axes = axes, reference = reference, length = length, grain = grain, contrast = contrast, phase = phase, ripple = ripple, spacing = spacing,
                    steps = (uint)steps, direction = unoriented ? chart_direction.axis : chart_direction.vector, seed = seed,
                },
                trails = new chart_trails {
                    life = life, tail = tail, pace = pace, time = time, stations = (uint)stations, density = density, thickness = thickness, strength = strength, fading = fading,
                    color = table.Channel(0), encoding = drawing.Page.encoding,
                },
            };
            Seq<chart_flow_role> roles = [chart_flow_role.streaks, chart_flow_role.arrows, chart_flow_role.joints, chart_flow_role.distances, chart_flow_role.paths, chart_flow_role.trails, chart_flow_role.paints];
            PlannedOperation operation = PlannedOperation.Of(nameof(Planners.chart_flow_plan), _ => settings, roles, [
                (chart_flow_role.vectors, vectors), (chart_flow_role.noise, noise), (chart_flow_role.density, coverage), (chart_flow_role.thickness, width),
                (chart_flow_role.strength, light), (chart_flow_role.knots, table.Knots),
            ]) with { Reached = table.Reached };
            KernelRun run = operation.Run(drawing.Size, version: None, new KernelOutput.Picture(), Output<chart_arrow>(roles[1]), Output<vector_joint>(roles[2]),
                Output<float>(roles[3]), Output<vector_ribbon_path>(roles[4]), Output<vector_ribbon>(roles[5]), Output<vector_paint>(roles[6]));
            return (run.Values(), run.Rows(1), run.Rows(2), run.Rows(3), run.Rows(4), run.Rows(5), run.Rows(6));

            KernelOutput.Rows Output<T>(chart_flow_role role) where T : unmanaged
                => KernelOutput.Rows.Of<T>(checked((int)(ChartGeometry.chart_flow_size(settings, drawing.Size.Width, drawing.Size.Height, role) / (nuint)Unsafe.SizeOf<T>())));
        }
    }
}
