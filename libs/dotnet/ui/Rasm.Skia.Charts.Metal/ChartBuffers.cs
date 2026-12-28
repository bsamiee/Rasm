using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Textures;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Charts.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Columns of a chart held on one GPU through pan and zoom. Dispose after submitting the last drawing that uses them")]
public sealed class ChartBuffers(TexturePool pool) : IDisposable {
    private readonly Dictionary<object, BufferLease> _held = [];

    public void Dispose() {
        ignore(toSeq(_held.Values).Iter(static lease => lease.Dispose()));
        _held.Clear();
    }

    [Description("Draw the visible layers in order, with the host's colors, stroke renderer and drawing for components and other figures")]
    public Fin<Picture> Drawn(Chart chart, QuantityFormat format, PixelExtent size, Picture target,
        Func<Series, uint, (Vector4 Color, float Stroke, float Icon)> ink, Func<Picture, Series, Vector4, ReducedLines, Picture> stroke, Func<Picture, Series, PlotFrame, Picture> other)
        => chart.Plots(format, new SKSize(size.Width, size.Height)).Bind(layers => layers.FoldM(target, (picture, layer) => {
            (Series series, PlotFrame frame, uint ordinal, Option<ColorAxis> color) = layer;
            (Vector4 light, float width, float icon) = ink(series, ordinal);
            Vector4 tint = light with { W = light.W * (float)series.Opacity };
            return (Drawing(frame, size).ToSeq(), series.Plotted.ToSeq()) switch {
                ([var drawing], [Figure.Points { At.IsEmpty: false, Marker.IsNone: true } points])
                    when (points.Values.IsNone || color.Bind(axis => ScaleOf(axis.Axis)).IsSome)
                        && (points.Sizes.IsNone || icon > 0f) && Seq(points.Values, points.Sizes, points.Opacity).Somes().ForAll(samples => Covers(samples, points.At.Count)) =>
                    Points(points, color, tint, width, icon).Map(rows => drawing.Marked(picture, rows)),
                ([var drawing], [Figure.Bars { Values.Items.IsEmpty: false } bars]) when Covers(bars.Floor, bars.Values.Items.Length) =>
                    Bars(bars, frame.Plane.Ruler(PhysicalAxis.Horizontal).Bandwidth, tint).Map(rows => drawing.Barred(picture, rows, least: new Vector2((float)bars.MinimumPixels, 0f))),
                ([var drawing], [Figure.Curve { Samples.Items.IsEmpty: false, Step.IsNone: true } line])
                    when line.Interpolation == Interpolation.Linear && line.Domain.Span > 0f && line.Fill.ForAll(floor => Covers(floor, line.Samples.Items.Length)) =>
                    Lines(line, drawing, series).Map(lines => stroke(line.Fill.Match(
                        Some: floor => lines.Band(picture, 0, PlotResponse.Color(tint), floor.Items.Length > 1 ? Some(1) : None, floor.Items[0]),
                        None: () => picture), series, tint, lines)),
                _ => Fin.Succ(other(picture, series, frame)),
            };

            static bool Covers(Samples samples, int count) => samples.Items.Length is 1 || samples.Items.Length >= count;
        }).As());

    [Description("The fitted axes and page an accelerated layer shares with its Skia drawing")]
    public static Option<PlotDrawing> Drawing(PlotFrame frame, PixelExtent size) {
        SKRect box = frame.Box;
        return from across in ScaleOf(frame.Plane.Ruler(PhysicalAxis.Horizontal))
               from up in ScaleOf(frame.Plane.Ruler(PhysicalAxis.Vertical))
               where frame.Plane is PlotPlane.Cartesian or PlotPlane.Polar
               let page = new PlotDrawing(size, across, up)
               select frame.Plane is PlotPlane.Polar
                    ? page with { Origin = new Vector2(box.MidX, box.MidY), Extent = new Vector2(0f, box.Width / 2f), Arc = Some((0f, -float.Tau)) }
                    : page with { Origin = new Vector2(box.Left, box.Bottom), Extent = new Vector2(box.Width, -box.Height) };
    }

    private static Option<PlotScale> ScaleOf(Axis axis)
        => axis switch {
            Axis.Continuous { Mapping.IsSome: true } or Axis.Continuous { Scale.Curve: ScaleCurve.SymmetricLog } => None,
            Axis.Continuous continuous => new PlotScale(axis.Domain.From, axis.Domain.To) { Curve = continuous.Scale.Curve },
            _ => new PlotScale(axis.Domain.From, axis.Domain.To),
        };

    // --- [COLUMNS]

    public Fin<PlotColumns> Points(Figure.Points points, Option<ColorAxis> color, Vector4 tint, float width, float icon)
        => from buffer in Held(points.At, () => pool.Leased<Vector2>([.. points.At]))
           from across in PlotColumn.Of<float>(buffer, points.At.Count, stride: 2 * sizeof(float))
           from up in PlotColumn.Of<float>(buffer, points.At.Count, offset: sizeof(float), stride: 2 * sizeof(float))
           from sizes in points.Sizes.Traverse(Column).As()
           from opacity in points.Opacity.Traverse(Column).As()
           from colors in (from values in points.Values from axis in color select (values, axis)).Match(
               Some: pair => Colored(pair.values, pair.axis, tint.W), None: () => Fin.Succ(PlotResponse.Color(tint)))
           select new PlotColumns(points.At.Count, across, up) {
               Radius = sizes.Map(values => new PlotResponse(values) { Scale = new PlotScale(0f, 2f / icon) }).IfNone(() => PlotResponse.Number(width / 2f)),
               Opacity = opacity.Map(static values => new PlotResponse(values)).IfNone(() => PlotResponse.Number(1f)), Color = colors,
           };

    private Fin<PlotResponse> Colored(Samples values, ColorAxis axis, float opacity)
        => from column in Column(values)
           from scale in ScaleOf(axis.Axis).ToFin(Fault.Of(ChartReason.Range, axis.Axis))
           from ramp in RampTable.Of(axis.Ramp, Gamut.StandardRgb)
           select new PlotResponse(column) {
               Scale = scale, Response = new Response<Vector4>([.. ramp.Samples.Select((color, index) =>
                   new Knot<Vector4>(index / (ramp.Samples.Length - 1d), color with { W = color.W * opacity }))]) { Blend = ResponseBlend.Linear },
           };

    public Fin<PlotColumns> Bars(Figure.Bars bars, float bandwidth, Vector4 tint)
        => from across in Positions(bars.Values, bars.Domain)
           from low in Column(bars.Floor)
           from high in Column(bars.Values)
           let half = 0.5d * bandwidth * (float)bars.Width * double.Abs(bars.Values.Spacing(bars.Domain))
           select new PlotColumns(bars.Values.Items.Length, across with { Shift = -half }, low) { AcrossEnd = across with { Shift = half }, UpEnd = high, Color = PlotResponse.Color(tint) };

    public Fin<ReducedLines> Lines(Figure.Curve line, PlotDrawing drawing, Series series)
        => from across in Positions(line.Samples, line.Domain)
           from up in Column(line.Samples)
           from below in line.Fill.Filter(static samples => samples.Items.Length > 1).Traverse(Column).As()
           let main = new PlotColumns(line.Samples.Items.Length, across, up)
           select drawing.Reduced([main, .. below.Map(values => main with { Up = values, UpEnd = values }).ToSeq()], stream: Some<object>((this, series.Key)));

    private Fin<PlotColumn> Positions(Samples samples, AxisRange domain)
        => domain.From is 0f && samples.Spacing(domain) is 1d ? PlotColumn.Index
            : Held((domain, samples.Items.Length), () => pool.Leased<float>([.. Enumerable.Range(0, samples.Items.Length).Select(index => (float)(domain.From + index * samples.Spacing(domain)))]))
                .Bind(buffer => PlotColumn.Of<float>(buffer, samples.Items.Length));

    public Fin<PlotColumn> Column(Samples samples)
        => samples.Items.Length is 1 ? PlotColumn.Constant(samples.Items[0])
            : Held(samples.Items, () => pool.Leased<float>(samples.Items.AsSpan())).Bind(buffer => PlotColumn.Of<float>(buffer, samples.Items.Length));

    private Fin<BufferLease> Held(object key, Func<Fin<BufferLease>> fill)
        => _held.TryGetValue(key, out BufferLease? found) ? found : fill().Map(lease => _held[key] = lease);
}
