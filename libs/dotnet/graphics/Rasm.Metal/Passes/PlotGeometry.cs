using System.Numerics;
using System.Runtime.CompilerServices;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ReducedLines {
    private readonly PlotDrawing _drawing;
    private readonly chart_buckets _buckets;
    private readonly uint[] _offsets;

    public KernelRows Buckets { get; }
    public KernelRows Joints { get; }
    public KernelRows Distances { get; }
    public KernelRows Counts { get; }
    public KernelRows Runs { get; }
    public KernelRows Paths { get; }

    internal ReducedLines(PlotDrawing drawing, chart_buckets buckets, KernelRun run, uint[] offsets) {
        (_drawing, _buckets, _offsets) = (drawing, buckets, offsets);
        (Buckets, Joints, Distances, Counts, Runs, Paths) = (run.Rows(), run.Rows(1), run.Rows(2), run.Rows(3), run.Rows(4), run.Rows(5));
    }

    public Fin<(int Offset, int Capacity)> RunRange(int line)
        => Line(line).Map(index => {
            int capacity = (int)ChartGeometry.chart_series_runs(_buckets);
            return _buckets.samples is 0 ? (index * capacity, capacity) : ((int)_offsets[index] / 2, (int)(_offsets[index + 1] - _offsets[index]) / 2);
        });

    public Fin<Picture> Band(Picture target, int upper, PlotResponse color, Option<int> lower = default, double level = 0d, float opacity = 1f)
        => from top in Line(upper)
           from bottom in lower.Traverse(Line).As()
           from table in PlotTable.Of(_drawing, [], [color])
           select _drawing.Inked(target, table, nameof(Planners.chart_band_plan), new chart_band {
               frame = _drawing.Frame, page = _drawing.Page, buckets = _buckets, color = table[color], level = (float)(level - _drawing.Up.Origin),
               upper = (uint)top, lower = bottom.Map(static index => (uint)index).IfNone(InternalMetalTypes.chart_series_none), opacity = opacity,
           }, [(chart_ink_role.paths, Paths), (chart_ink_role.joints, Joints)]);

    private Fin<int> Line(int line) => Fault.Ensure(line, index => index >= 0 && index < Paths.Count, ImagingReason.Range);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlotGeometry {
    private static readonly Seq<(chart_series_role Role, int Stride)> s_series = [
        (chart_series_role.buckets, Unsafe.SizeOf<chart_bucket>()), (chart_series_role.joints, Unsafe.SizeOf<vector_joint>()), (chart_series_role.distances, sizeof(float)),
        (chart_series_role.counts, Unsafe.SizeOf<MTLDispatchThreadgroupsIndirectArguments>()), (chart_series_role.runs, Unsafe.SizeOf<vector_ribbon>()), (chart_series_role.paths, Unsafe.SizeOf<vector_ribbon_path>()),
    ];

    private static readonly Seq<(chart_flow_role Role, int Stride)> s_flow = [
        (chart_flow_role.streaks, 0), (chart_flow_role.arrows, Unsafe.SizeOf<chart_arrow>()), (chart_flow_role.joints, Unsafe.SizeOf<vector_joint>()), (chart_flow_role.distances, sizeof(float)),
        (chart_flow_role.paths, Unsafe.SizeOf<vector_ribbon_path>()), (chart_flow_role.trails, Unsafe.SizeOf<vector_ribbon>()), (chart_flow_role.paints, Unsafe.SizeOf<vector_paint>()),
    ];

    extension(PlotDrawing drawing) {
        public Fin<ReducedLines> Reduced(Seq<PlotColumns> lines, float pixel = 1f, Option<object> stream = default, Option<KernelRows> ribbons = default) {
            chart_frame frame = drawing.Frame;
            Seq<int> indices = toSeq(Range(0, lines.Count));
            return from admitted in Fault.Unless(lines.Count is > 0 and <= ushort.MaxValue, ImagingReason.Range, lines.Count)
                   from plan in Fault.Ensure(ChartGeometry.chart_buckets_over(frame, pixel, InternalMetalTypes.chart_most_buckets, drawing.Across.Origin),
                       static held => held.count > 0, ImagingReason.Range)
                   from table in PlotTable.Of(drawing, lines)
                   let rows = table.Rows
                   let boundaries = rows.ForAll(row => Ordered(frame, row)) ? [] : rows.Scan(0L, static (at, row) => at + long.Max(2L, (row.count + 1L) & -2L)).Strict()
                   from samples in Fault.Ensure(boundaries.LastOrDefault(), static last => last <= int.MaxValue, ImagingReason.Range)
                   let offsets = boundaries.Map(static at => (uint)at).ToArray()
                   let settings = new chart_series_drawing { frame = frame, count = (uint)lines.Count, buckets = plan with { samples = (uint)samples } }
                   let strokes = ribbons.IfNone(() => KernelRows.Of([.. indices.Map(static index => new vector_ribbon {
                       path = (uint)index, stroke = (uint)index, paint = (uint)index, identity = (uint)index + 1u, beneath = NativeMethods.vector_none, beneath_paint = NativeMethods.vector_none,
                   })]))
                   from run in table.Run(drawing.Size, nameof(Planners.chart_series_plan), settings, s_series, role => ChartGeometry.chart_series_size(settings.buckets, settings.count, role), [
                       (chart_series_role.rows, KernelRows.Of([.. rows])), (chart_series_role.lines, strokes),
                       (chart_series_role.offsets, PlannedSource.Of(boundaries.IsEmpty ? None : Some(KernelRows.Of(offsets)))),
                   ], kept: stream)
                   select new ReducedLines(drawing, settings.buckets, run, offsets);
        }

        public Fin<(Picture Streaks, KernelRows Arrows, KernelRows Joints, KernelRows Distances, KernelRows Paths, KernelRows Trails, KernelRows Paints)> Flow(
            Picture vectors, PixelExtent texels, Vector2 corner, Vector2 step, Vector2 axes, float reference, float length, float grain, float spacing, int steps,
            PlotResponse color, Vector2 life, float tail, float pace, float time, int stations, uint seed = 0, bool unoriented = false, float phase = 0f, float ripple = 0f, float contrast = 1f,
            float density = 1f, float thickness = 1f, float strength = 1f, float fading = 0f, Option<Picture> coverage = default, Option<Picture> width = default, Option<Picture> light = default,
            Option<Picture> noise = default)
            => from admitted in Fault.Unless(steps >= 1 && steps <= InternalMetalTypes.chart_flow_most_steps
                   && stations >= 0 && stations <= InternalMetalTypes.chart_trail_most_stations, ImagingReason.Range, (steps, stations))
               from table in PlotTable.Of(drawing, [], [color])
               let settings = new chart_flow_drawing {
                   width = (uint)texels.Width, height = (uint)texels.Height,
                   flow = new chart_flow {
                       corner = corner, step = step, axes = axes, reference = reference, length = length, grain = grain, contrast = contrast, phase = phase, ripple = ripple, spacing = spacing,
                       steps = (uint)steps, direction = unoriented ? chart_direction.axis : chart_direction.vector, seed = seed,
                   },
                   trails = new chart_trails {
                       life = life, tail = tail, pace = pace, time = time, stations = (uint)stations, density = density, thickness = thickness, strength = strength, fading = fading,
                       color = table[color], encoding = drawing.Page.encoding,
                   },
               }
               from run in table.Run(drawing.Size, nameof(Planners.chart_flow_plan), settings, s_flow, role => ChartGeometry.chart_flow_size(settings, drawing.Size.Width, drawing.Size.Height, role), [
                   (chart_flow_role.vectors, vectors), (chart_flow_role.noise, noise), (chart_flow_role.density, coverage), (chart_flow_role.thickness, width),
                   (chart_flow_role.strength, light), (chart_flow_role.knots, table.Knots),
               ])
               select (run.Values(), run.Rows(1), run.Rows(2), run.Rows(3), run.Rows(4), run.Rows(5), run.Rows(6));
    }

    private static bool Ordered(chart_frame frame, chart_rows row) {
        return row.count is 0 || (frame is { across: { period: 0f, strength: > 0f }, up: { period: 0f, strength: > 0f } } && Placed(0d) && Placed(row.count - 1d));

        bool Placed(double at) => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(ChartGeometry.chart_frame_place(frame, Local(row.across, at), Local(row.up, at))));

        static float Local(chart_column column, double at)
            => (column.scalar, at - column.origin.X - column.origin.Y) switch {
                (chart_scalar.constant, _) => column.number,
                (chart_scalar.row, >= -16_777_216d and <= 16_777_216d and var local) when double.IsInteger(local) => (float)local,
                _ => float.NaN,
            };
    }
}
