using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record MarkKey(Figure Figure, PlotFrame Frame, Pen Pen);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Marks {

    // --- [EFFECTS]

    internal const int Steps = byte.MaxValue + 1;

    private static readonly Vector2[] s_corners = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];
    private static readonly float[] s_coverage = [0f, 0f, 0f, 1f];
    private static readonly float[] s_luma = [FilterFunction.s_luma.X, FilterFunction.s_luma.Y, FilterFunction.s_luma.Z, 0f];

    private static readonly SKRuntimeShaderBuilder s_lookup = SKRuntimeEffect.BuildShader(string.Create(CultureInfo.InvariantCulture, $$"""
        uniform shader values;
        uniform shader ramp;
        uniform float4 weights;
        half4 main(float2 p) {
            float v = dot(float4(values.eval(p)), weights);
            return v >= 0.0 && v <= {{float.MaxValue}} ? ramp.eval(float2((min(v, 1.0) * {{Steps - 1}}.0) + 0.5, 0.5)) : half4(0.0);
        }
        """));

    // --- [MARKS]

    internal static Unit Mark(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Figure figure, PlotFrame frame)
        => Marked(canvas, pass, layout, context, new MarkKey(figure, frame, context.Pen(layout.Style)), context.Lead(layout));

    private static Unit Marked(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, Option<SKColorF> lead)
        => key.Figure switch {
            Figure.Points points => Points(canvas, pass, layout, context, key, points, lead),
            Figure.Field field => Field(canvas, pass, layout, key, field, lead),
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Bars or Figure.Box or Figure.Label => Traced(canvas, pass, layout, context, key, lead),
        };

    private static Unit Points(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, Figure.Points points, Option<SKColorF> lead) {
        (points is { Marker.IsNone: true, Sizes.IsNone: true, Values.IsNone: true, Opacity.IsNone: true }
            ? Some(Dots())
            : lead.Bind(color => Sprites(pass, layout, key, color, points.Marker, Placed(points, key.Frame, key.Pen))))
            .Iter(picture => canvas.DrawPicture(picture));
        return unit;

        SKPicture Dots() {
            Seq<SKPaint> paints = Edged(pass, layout, context, points, key.Frame, key.Pen);
            return pass.Cache.Dots.GetOrAdd((key, paints), () => {
                SKPoint[] at = key.Frame.Placed(points.At);
                using SKPictureRecorder recorder = new();
                SKCanvas recording = recorder.BeginRecording(Reach(at, key.Pen.Stroke));
                paints.Iter(paint => recording.DrawPoints(SKPointMode.Points, at, paint));
                return recorder.EndRecording();
            });
        }
    }

    private static Unit Traced(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, Option<SKColorF> lead) {
        (RoleStyle style, PaintCache cache, Figure figure, PlotFrame frame, Pen pen) = (layout.Style, pass.Cache, key.Figure, key.Frame, key.Pen);
        Seq<Material> materials = style.Fills;
        (materials.IsEmpty ? None : Some(cache.Interiors.GetOrAdd(key, () => Outline.Of(path => figure.Interior(path, frame, pen))))).Iter(interior => {
            SKRect bounds = interior.Path.Bounds;
            Seq<Action<SKCanvas>> fills = materials.Map((fill, index) => Fills.Fill(new FillContext(pass, layout, context, bounds, index) { Blend = style.Cascaded.Blend }, fill, interior)).Somes().Strict();
            using SKAutoCanvasRestore covered = new(canvas);
            fills.Iter(fill => fill(canvas));
        });
        Outline.Traced edge = cache.Contours.GetOrAdd(key, () => Outline.Of(path => figure.Edges(path, frame, pen)));
        Edged(pass, layout, context, figure, frame, pen).Iter(paint => canvas.DrawPath(edge.Path, paint));
        Seq<(Marker Marker, SKPoint At, float Degrees)> placements = figure.Markers(edge.Path);
        lead.Iter(color => toSeq(placements.GroupBy(static placed => placed.Marker)).Iter(group =>
            Sprites(pass, layout, key, color, Some(group.Key), toSeq(group).Map(static placed => (placed.At, placed.Degrees, Diameter: placed.Marker.Size, Value: Option<float>.None, Opacity: 1f)))
                .Iter(picture => canvas.DrawPicture(picture))));
        return unit;
    }

    private static Seq<SKPaint> Edged(PaintPass pass, LayoutNode layout, PaintContext context, Figure figure, PlotFrame frame, Pen pen) {
        float weight = figure.Weight(frame, pen);
        uint ordinal = layout.View.Style.Series.Map(static held => held.Ordinal).IfNone(0u);
        return layout.Style.Strokes.Choose(stroke => context.Color(stroke.Color, layout)
            .Map(color => pass.Cache.Stroke(stroke, color.WithAlpha(color.Alpha * weight), pen.Stroke, ordinal, pass.Clock, layout.Style.Cascaded.Blend))).Strict();
    }

    // --- [SPRITES]

    private static Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> Placed(Figure.Points points, PlotFrame frame, Pen pen)
        => points.At.Map((at, index) => (At: frame.Point(at), Degrees: 0f,
            Diameter: points.Marker.Map(static marker => marker.Size).IfNone(() => points.Sizes.Bind(sizes => sizes.At(index)).Map(size => size * pen.Icon).IfNone(pen.Stroke)),
            Value: from values in points.Values
                   from extent in values.Extent
                   from value in values.At(index)
                   select (value - extent.From) / extent.Span,
            Opacity: points.Opacity.Bind(opacity => opacity.At(index)).IfNone(1f)));

    private static Option<SKPicture> Sprites(PaintPass pass, LayoutNode layout, MarkKey key, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed)
        => pass.Cache.Stamps.GetOrAdd((layout, key, marker, color), () => Stamped(pass, layout, key.Pen.Density, color, marker, placed.Strict()));

    private static Option<SKPicture> Stamped(PaintPass pass, LayoutNode layout, float scale, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed) {
        float diameter = placed.Map(static sprite => sprite.Diameter).Max(0f);
        Option<Seq<Option<SKColorF>>> ramp = layout.Style.Cascaded.Scale.Filter(_ => placed.Exists(static sprite => sprite.Value.IsSome)).Map(held => Stops(Resolved(layout, held)));
        SKColorType type = marker.ForAll(static shown => shown.Icon switch {
            Icon.Art art => art.Tinted,
            Icon.Outlined => true,
        }) ? SKColorType.Alpha8 : SKColorType.RgbaF16;
        return pass.Cache.Sprites.GetOrAdd((layout, marker, diameter, scale), () => pass.Cache.Rasterized(new SKSize(diameter, diameter), scale, type, canvas => _ = marker.Match(
            Some: shown => Stamp(canvas, pass, layout, shown.Icon, SKRect.Create(diameter, diameter)),
            None: () => Disc(canvas, diameter)))).Map(image => {
                using SKPictureRecorder recorder = new();
                SKCanvas recording = recorder.BeginRecording(Reach(placed.Map(static sprite => sprite.At), diameter));
                placed.Iter(sprite => {
                    float shrunk = sprite.Diameter / (diameter * scale);
                    using SKAutoCanvasRestore turned = new(recording);
                    recording.Translate(sprite.At);
                    recording.RotateDegrees(sprite.Degrees);
                    recording.DrawImage(image, SKRect.Create(-sprite.Diameter / 2f, -sprite.Diameter / 2f, image.Width * shrunk, image.Height * shrunk), new SKSamplingOptions(SKFilterMode.Linear),
                        pass.Cache.Solid((from at in sprite.Value
                                          where at is >= 0f and <= 1f
                                          from stops in ramp
                                          from mapped in stops[Step(at)]
                                          select mapped).IfNone(color).WithAlpha(color.Alpha * sprite.Opacity), layout.Style.Cascaded.Blend));
                });
                return recorder.EndRecording();
            });
    }

    private static Unit Stamp(SKCanvas canvas, PaintPass pass, LayoutNode layout, Icon icon, SKRect box)
        => icon switch {
            Icon.Art art => pass.Cache.Art(layout, art).Iter(media => media.Draw(canvas, media.Fitted(box), pass.Cache.Tint(media, art, static () => Some((SKColorF)SKColors.White)))),
            Icon.Outlined { Shape: var shape } => Outline.Keyed(pass.Cache.Outlines, new OutlineKey(shape, Corners.Square, CornerCurve.Circular, box, 0f, 0f, 0f, SKFontStyleWeight.Normal))
                .Iter(outline => outline.Draw(canvas, pass.Cache.Solid(SKColors.White, None))),
        };

    private static Unit Disc(SKCanvas canvas, float diameter) {
        using SKPaint disc = new() { IsAntialias = true, Color = SKColors.White };
        canvas.DrawCircle(diameter / 2f, diameter / 2f, diameter / 2f, disc);
        return unit;
    }

    private static SKRect Reach(IEnumerable<SKPoint> points, float radius) {
        SKRect bounds = points.Aggregate(new SKRect(float.PositiveInfinity, float.PositiveInfinity, float.NegativeInfinity, float.NegativeInfinity),
            static (held, at) => new SKRect(float.Min(held.Left, at.X), float.Min(held.Top, at.Y), float.Max(held.Right, at.X), float.Max(held.Bottom, at.Y)));
        return SKRect.Inflate(bounds, radius, radius);
    }

    // --- [FIELDS]

    private static Unit Field(SKCanvas canvas, PaintPass pass, LayoutNode layout, MarkKey key, Figure.Field field, Option<SKColorF> lead)
        => pass.Cache.Fields.GetOrAdd((layout, key, lead), () => {
            Seq<Option<SKColorF>> stops = Stops(layout.Style.Cascaded.Scale.Match(
                Some: scale => Resolved(layout, scale),
                None: () => fraction => lead.Map(color => color.WithAlpha(color.Alpha * (float)fraction))));
            return key.Frame.Plane.Separable
                ? Ramp(stops).Map(ramp => Gridded(ramp, field, key.Frame, pass.Cache.Interiors.GetOrAdd(key, () => Outline.Of(path => field.Interior(path, key.Frame, key.Pen)))))
                : Levelled(stops, pass.Cache.Levels.GetOrAdd(key, () => Levels(field, key.Frame)));
        }).Iter(picture => canvas.DrawPicture(picture));

    private static SKPicture Gridded(SKShader ramp, Figure.Field field, PlotFrame frame, Outline.Traced interior) {
        float[] fractions = Fractions(field);
        Half[] cells = new Half[fractions.Length];
        TensorPrimitives.ConvertToHalf(fractions, cells);
        using SKShader colors = ramp;
        using SKImage values = SKImage.FromPixelCopy(new SKImageInfo(field.Columns, field.Rows, SKColorType.AlphaF16, SKAlphaType.Premul), MemoryMarshal.AsBytes(cells.AsSpan()));
        using SKShader raw = values.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Nearest), frame.Matrix.PreConcat(SKMatrix.CreateScale(1f / field.Columns, 1f / field.Rows)));
        using SKShader shader = Looked(raw, colors, s_coverage);
        using SKPaint paint = new() { IsAntialias = true, Shader = shader };
        using SKPictureRecorder recorder = new();
        interior.Draw(recorder.BeginRecording(interior.Path.Bounds), paint);
        return recorder.EndRecording();
    }

    private static Option<SKPicture> Levelled(Seq<Option<SKColorF>> stops, Seq<(int Step, Outline.Traced Cells)> levels) {
        using SKPictureRecorder recorder = new();
        SKCanvas recording = recorder.BeginRecording(levels.Fold(SKRect.Empty, static (held, level) => SKRect.Union(held, level.Cells.Path.Bounds)));
        levels.Iter(level => stops[level.Step].Iter(color => {
            using SKPaint flat = new() { ColorF = color };
            level.Cells.Draw(recording, flat);
        }));
        return recorder.EndRecording();
    }

    internal static Option<SKPaint> Valued(LayoutNode layout, ColorRamp scale, SKImage source, SKRect target, SKSamplingOptions sampling)
        => Ramp(Stops(Resolved(layout, scale))).Map(ramp => {
            using SKShader colors = ramp;
            using SKShader raw = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling, ImageFit.Mapping(SKRect.Create(source.Width, source.Height), target));
            using SKShader shader = Looked(raw, colors, source.IsAlphaOnly ? s_coverage : s_luma);
            return new SKPaint { IsAntialias = true, Shader = shader, Blender = layout.Style.Cascaded.Blend.ValueUnsafe() };
        });

    private static SKShader Looked(SKShader values, SKShader colors, float[] weights) {
        using SKRuntimeEffectUniforms uniforms = new(s_lookup.Effect) { ["weights"] = weights };
        using SKRuntimeEffectChildren children = new(s_lookup.Effect) { ["values"] = values, ["ramp"] = colors };
        return s_lookup.Effect.ToShader(uniforms, children);
    }

    private static Func<Fraction, Option<SKColorF>> Resolved(LayoutNode layout, ColorRamp scale) => fraction => scale.At(fraction).Bind(stop => layout.Style.Color(stop));

    private static float[] Fractions(Figure.Field field) {
        float[] fractions = new float[field.Values.Values.Length];
        (float from, float span) = field.Values.Extent.Map(static range => (range.From, range.Span)).IfNone((0f, 0f));
        TensorPrimitives.Subtract(field.Values.Values.Span, from, fractions);
        TensorPrimitives.Multiply(fractions, span > 0f ? 1f / span : 0f, fractions);
        return fractions;
    }

    private static Seq<(int Step, Outline.Traced Cells)> Levels(Figure.Field field, PlotFrame frame) {
        float[] fractions = Fractions(field);
        Vector2 grid = new(field.Columns, field.Rows);
        return toSeq(from cell in Enumerable.Range(0, fractions.Length)
                     where float.IsFinite(fractions[cell])
                     group cell by Step(fractions[cell]) into level
                     select (level.Key, Outline.Of(path => toSeq(frame.Projected([.. from cell in level from corner in s_corners select (new Vector2(cell % field.Columns, cell / field.Columns) + corner) / grid]).Chunk(s_corners.Length))
                         .Iter(corners => path.AddPoly(corners))))).Strict();
    }

    private static int Step(float fraction) => (int)MathF.Round(fraction * (Steps - 1), MidpointRounding.ToEven);

    private static Seq<Option<SKColorF>> Stops(Func<Fraction, Option<SKColorF>> at) => Fraction.Partition(Steps).Map(at).Strict();

    private static Option<SKShader> Ramp(Seq<Option<SKColorF>> stops) {
        SKColorF[] colors = [.. stops.Map(static stop => stop.IfNone(SKColors.Transparent))];
        return stops.Exists(static stop => stop.IsSome)
            ? SKImage.FromPixelCopy(new SKImageInfo(Steps, 1, SKColorType.RgbaF32, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb()), MemoryMarshal.AsBytes(colors.AsSpan()))
                .Using(static image => image.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear)))
            : None;
    }

    // --- [LABELS]

    internal static Unit Label(SKCanvas canvas, PaintPass pass, LayoutNode.Text layout, PaintContext context, Figure.Label label, SKColorF color)
        => context.Plot.Iter(frame => {
            Pen pen = context.Pen(layout.Style);
            MarkKey key = new(label.Along, frame, pen);
            Outline.Traced along = pass.Cache.Contours.GetOrAdd(key, () => Outline.Of(path => label.Along.Edges(path, frame, pen)));
            pass.Cache.Labels.GetOrAdd((layout.Typeset, key, label.Offset), () => Typesetting.Along(layout.Typeset, along.Path, label.Offset))
                .Iter(blob => canvas.DrawText(blob, 0f, 0f, pass.Cache.Solid(color, None)));
        });
}
