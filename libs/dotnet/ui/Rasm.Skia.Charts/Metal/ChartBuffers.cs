using System.Collections.Generic;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Textures;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Charts.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
public sealed class ChartFrame : IDisposable {
    private readonly ChartBuffers _buffers;
    public Picture Picture { get; }

    internal ChartFrame(Picture picture, ChartBuffers buffers) => (Picture, _buffers) = (picture, buffers);
    public void Dispose() => _buffers.Dispose();
}

[SupportedOSPlatform("macos27.0")]
public sealed class ChartBuffers(TexturePool pool) : IDisposable {
    private readonly Lock _gate = new();
    private readonly Dictionary<object, BufferLease> _held = [];
    private Dictionary<object, BufferLease>? _recent = [];
    private ChartBuffers? Source { get; init; }

    public Fin<ChartFrame> Drawn(Chart chart, QuantityFormat format, PixelExtent size, Picture target,
        Func<Series, uint, (Vector4 Color, float Stroke, float Icon)> ink, Func<Picture, Series, Vector4, ReducedLines, Picture> stroke, Func<Picture, Series, PlotFrame, Picture> other,
        Option<Gamut> working = default) {
        Gamut gamut = (working || target.Content.Encoding.Map(static encoding => encoding.Gamut)).IfNone(Gamut.StandardRgb);
        return Try.lift(() => new ChartBuffers(pool) { Source = this }).Run().Transferring(buffers =>
            chart.Plots(format, new SKSize(size.Width, size.Height))
                .Bind(layers => layers.FoldM(target, (picture, layer) => Painted(buffers, picture, layer)).As())
                .Map(picture => Published(picture, buffers)));

        Fin<Picture> Painted(ChartBuffers buffers, Picture picture, (Series Series, PlotFrame Frame, uint Ordinal, Option<ColorAxis> Color) layer) {
            (Series series, PlotFrame frame, uint ordinal, Option<ColorAxis> color) = layer;
            (Vector4 light, float width, float icon) = ink(series, ordinal);
            Vector4 tint = light with { W = light.W * (float)series.Opacity };
            return (Drawing(frame, size).Case, series.Plotted.Case) switch {
                (PlotDrawing drawing, Figure.Points { At.IsEmpty: false, Marker.IsNone: true } points)
                    when (points.Values.IsNone || color.Bind(axis => ScaleOf(points.Intensity.IfNone(axis.Axis))).IsSome)
                        && (points.Sizes.IsNone || icon > 0f) && Seq(points.Values, points.Sizes, points.Opacity).Somes().ForAll(samples => Covers(samples, points.At.Count)) =>
                    buffers.Points(points, color, tint, width, icon, gamut).Bind(rows => drawing.Marked(picture, rows)),
                (PlotDrawing drawing, Figure.Bars { Values.Items.IsEmpty: false } bars) when Covers(bars.Floor, bars.Values.Items.Length) =>
                    buffers.Bars(bars, frame.Plane.Ruler(PhysicalAxis.Horizontal).Bandwidth, tint).Bind(rows => drawing.Barred(picture, rows, least: new Vector2((float)bars.MinimumPixels, 0f))),
                (PlotDrawing drawing, Figure.Curve { Samples.Items.IsEmpty: false, Step.IsNone: true } line)
                    when line.Interpolation == Interpolation.Linear && line.Domain.Span > 0f && line.Fill.ForAll(floor => Covers(floor, line.Samples.Items.Length)) =>
                    from lines in buffers.Lines(line, drawing, series)
                    from filled in line.Fill.Traverse(floor => lines.Band(picture, 0, PlotResponse.Color(tint), floor.Items.Length > 1 ? Some(1) : None, floor.Items[0])).As()
                    select stroke(filled.IfNone(picture), series, tint, lines),
                _ => other(picture, series, frame),
            };
        }

        static bool Covers(Samples samples, int count) => samples.Items.Length is 1 || samples.Items.Length >= count;
    }

    public static Option<PlotDrawing> Drawing(PlotFrame frame, PixelExtent size) {
        SKMatrix matrix = frame.Matrix;
        return from across in ScaleOf(frame.Plane.Ruler(PhysicalAxis.Horizontal))
               from up in ScaleOf(frame.Plane.Ruler(PhysicalAxis.Vertical))
               where matrix is { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f } && matrix.IsInvertible
                   && (frame.Plane is PlotPlane.Cartesian || (frame.Plane is PlotPlane.Polar && matrix.ScaleX > 0f && matrix.ScaleX == -matrix.ScaleY))
               let page = new PlotDrawing(size, across, up)
               select frame.Plane is PlotPlane.Polar
                    ? page with { Origin = matrix.MapPoint(0.5f, 0.5f), Extent = new Vector2(0f, matrix.ScaleX / 2f), Arc = Some((0f, -float.Tau)) }
                    : page with { Origin = new Vector2(matrix.TransX, matrix.TransY), Extent = new Vector2(matrix.ScaleX, matrix.ScaleY) };
    }

    public Fin<PlotColumns> Points(Figure.Points points, Option<ColorAxis> color, Vector4 tint, float width, float icon, Option<Gamut> working = default)
        => from positions in Held(points.At, () => pool.Leased<Vector2>(points.At.AsSpan()), buffer =>
               from across in PlotColumn.Of<float>(buffer, points.At.Count, stride: 2 * sizeof(float))
               from up in PlotColumn.Of<float>(buffer, points.At.Count, offset: sizeof(float), stride: 2 * sizeof(float))
               select (Across: across, Up: up))
           from sizes in points.Sizes.Traverse(Column).As()
           from opacity in points.Opacity.Traverse(Column).As()
           from colors in (from values in points.Values from axis in color select (values, axis)).Match(
               Some: pair => Colored(pair.values, pair.axis with { Axis = points.Intensity.IfNone(pair.axis.Axis) }, tint.W, working.IfNone(Gamut.StandardRgb)), None: () => PlotResponse.Color(tint))
           select new PlotColumns(points.At.Count, positions.Across, positions.Up) {
               Radius = sizes.Map(values => new PlotResponse(values) { Scale = new PlotScale(0f, 2f / icon) }).IfNone(() => PlotResponse.Number(width / 2f)),
               Opacity = opacity.Map(static values => new PlotResponse(values)).IfNone(() => PlotResponse.Number(1f)), Color = colors,
           };

    public Fin<PlotColumns> Bars(Figure.Bars bars, float bandwidth, Vector4 tint)
        => from across in Positions(bars.Values, bars.Domain)
           from low in Column(bars.Floor)
           from high in Column(bars.Values)
           let half = 0.5d * bandwidth * (float)bars.Width * double.Abs(bars.Values.Spacing(bars.Domain))
           select new PlotColumns(bars.Values.Items.Length, across with { Shift = across.Shift - half }, low) {
               AcrossEnd = across with { Shift = across.Shift + half }, UpEnd = high, Color = PlotResponse.Color(tint),
           };

    public Fin<ReducedLines> Lines(Figure.Curve line, PlotDrawing drawing, Series series)
        => line.Samples.Cons(line.Fill.Filter(static floor => floor.Items.Length > 1).ToSeq()).TraverseM(samples =>
            from across in Positions(samples, line.Domain)
            from up in Column(samples)
            select new PlotColumns(samples.Items.Length, across, up)).As().Bind(rows => drawing.Reduced(rows, stream: Some<object>((Source ?? this, series.Key))));

    public Fin<PlotColumn> Column(Samples samples)
        => samples.Items.Length is 1 ? PlotColumn.Constant(samples.Items[0])
            : Held(samples.Items, () => pool.Leased<float>(samples.Items.AsSpan()), buffer => PlotColumn.Of<float>(buffer, samples.Items.Length));

    private static Option<PlotScale> ScaleOf(Axis axis)
        => axis switch { { Stops.IsEmpty: false } or Axis.Continuous { Mapping.IsSome: true } or Axis.Continuous { Scale.Curve: ScaleCurve.SymmetricLog } => None,
            Axis.Continuous continuous => new PlotScale(axis.Domain.From, axis.Domain.To) { Curve = continuous.Scale.Curve },
            Axis.Band or Axis.Time => new PlotScale(axis.Domain.From, axis.Domain.To),
        };

    private Fin<PlotResponse> Colored(Samples values, ColorAxis axis, float opacity, Gamut working)
        => from column in Column(values)
           from scale in ScaleOf(axis.Axis).ToFin(Fault.Of(ChartReason.Range, axis.Axis))
           from ramp in RampTable.Of(axis.Ramp, working)
           select new PlotResponse(column) {
               Scale = scale, Response = new Response<Vector4>([.. ramp.Samples.Select((color, index) =>
                   new Knot<Vector4>(index / (ramp.Samples.Length - 1d), color with { W = color.W * opacity }))]) { Blend = ResponseBlend.Linear },
           };

    private Fin<PlotColumn> Positions(Samples samples, AxisRange domain) {
        int count = samples.Items.Length;
        double spacing = samples.Spacing(domain);
        return spacing is 1d ? PlotColumn.Index with { Shift = domain.From }
            : Held((domain, count), () => pool.Leased<float>([.. Enumerable.Range(0, count).Select(index => (float)(domain.From + index * spacing))]),
                buffer => PlotColumn.Of<float>(buffer, count));
    }

    private Fin<T> Held<T>(object key, Func<Fin<BufferLease>> fill, Func<BufferLease, Fin<T>> columns) {
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_recent is null, this);
            return _held.TryGetValue(key, out BufferLease? found) ? columns(found)
                : (Source?.Reused(key) ?? None).Match(Some: Fin.Succ, None: fill).Map(lease => _held[key] = lease).Bind(columns);
        }
    }

    private Option<BufferLease> Reused(object key) {
        lock (_gate) return _recent?.GetValueOrDefault(key)?.Retain() ?? None;
    }

    private ChartFrame Published(Picture picture, ChartBuffers frame) {
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_recent is null, this);
            foreach (object key in _recent.Keys.Except(frame._held.Keys).ToArray())
                if (_recent.Remove(key, out BufferLease? unused)) unused.Dispose();
            foreach (object key in frame._held.Keys.Except(_recent.Keys))
                frame._held[key].Retain().Iter(lease => _recent.Add(key, lease));
        }

        return new ChartFrame(picture, frame);
    }

    public void Dispose() {
        Dictionary<object, BufferLease>? held;
        lock (_gate) (held, _recent) = (_recent, null);
        _ = Optional(held).ToSeq().Bind(buffers => toSeq(buffers.Values.Concat(_held.Values))).Map(static lease => IO.lift(lease.Dispose)).RunEvery().Run();
    }
}
