using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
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
    private const int CellsPerMesh = ushort.MaxValue / 4;

    private static readonly int[] s_quad = [0, 1, 2, 0, 2, 3];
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

    internal static void Mark(SKCanvas canvas, Painter.Pass pass, LayoutNode layout, Context context, Figure figure, PlotFrame frame)
        => figure.SwitchPartially(
            (Canvas: canvas, Pass: pass, Layout: layout, Context: context, Key: new MarkKey(figure, frame, context.Pen(layout.Style)), Lead: context.Lead(layout)),
            @default: static (held, _) => Traced(held.Canvas, held.Pass, held.Layout, held.Context, held.Key, held.Lead),
            points: static (held, points) => Points(held.Canvas, held.Pass, held.Layout, held.Context, held.Key, points, held.Lead),
            field: static (held, field) => Field(held.Canvas, held.Pass, held.Layout, held.Key, field, held.Lead));

    private static void Points(SKCanvas canvas, Painter.Pass pass, LayoutNode layout, Context context, MarkKey key, Figure.Points points, Option<SKColorF> lead) {
        (points is { Marker.IsNone: true, Sizes.IsNone: true, Values.IsNone: true, Opacity.IsNone: true }
            ? Some(Dots())
            : lead.Bind(color => Sprites(pass, layout, key, color, points.Marker, Placed(points, key.Frame, key.Pen))))
            .Iter(picture => canvas.DrawPicture(picture));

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

    private static void Traced(SKCanvas canvas, Painter.Pass pass, LayoutNode layout, Context context, MarkKey key, Option<SKColorF> lead) {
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
    }

    private static Seq<SKPaint> Edged(Painter.Pass pass, LayoutNode layout, Context context, Figure figure, PlotFrame frame, Pen pen) {
        float weight = figure.Weight(frame, pen);
        uint ordinal = layout.View.Series.Map(static held => held.Ordinal).IfNone(0u);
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

    private static Option<SKPicture> Sprites(Painter.Pass pass, LayoutNode layout, MarkKey key, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed)
        => pass.Cache.Atlases.GetOrAdd((layout, key, marker, color), () => Atlas(pass, layout, key.Pen.Density, color, marker, placed.Strict()));

    private static Option<SKPicture> Atlas(Painter.Pass pass, LayoutNode layout, float scale, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed) {
        float diameter = placed.Map(static sprite => sprite.Diameter).Max(0f);
        Option<Seq<Option<SKColorF>>> ramp = layout.Style.Cascaded.Scale.Map(held => Stops(Resolved(layout, held)));
        Option<SKImage> sheet = pass.Cache.Sprites.GetOrAdd((layout, marker, diameter, scale), () => pass.Cache.Rasterized(new SKSize(diameter, diameter), scale, SKColorType.RgbaF16, canvas => _ = marker.Match(
            Some: shown => pass.Cache.Art(layout, shown.Art).Iter(media => media.Draw(canvas, media.Fitted(SKRect.Create(diameter, diameter)), pass.Cache.Tint(media, shown.Art, static () => Some((SKColorF)SKColors.White)))),
            None: () => {
                using SKPaint disc = new() { IsAntialias = true, Color = SKColors.White };
                canvas.DrawCircle(diameter / 2f, diameter / 2f, diameter / 2f, disc);
                return unit;
            })));
        return sheet.Map(image => {
            using SKPictureRecorder recorder = new();
            recorder.BeginRecording(Reach(placed.Map(static sprite => sprite.At), diameter)).DrawAtlas(image,
                [.. placed.Map(_ => SKRect.Create(image.Width, image.Height))],
                [.. placed.Map(sprite => SKRotationScaleMatrix.CreateDegrees(sprite.Diameter / (diameter * scale), sprite.Degrees, sprite.At.X, sprite.At.Y, image.Width / 2f, image.Height / 2f))],
                [.. placed.Map(sprite => (SKColor)(from at in sprite.Value
                                                   where at is >= 0f and <= 1f
                                                   from stops in ramp
                                                   from mapped in stops[(int)MathF.Round(at * (Steps - 1), MidpointRounding.ToEven)]
                                                   select mapped).IfNone(color).WithAlpha(color.Alpha * sprite.Opacity))],
                SKBlendMode.Modulate, new SKSamplingOptions(SKFilterMode.Linear), paint: null);
            return recorder.EndRecording();
        });
    }

    private static SKRect Reach(IEnumerable<SKPoint> points, float radius) {
        SKRect bounds = points.Aggregate(new SKRect(float.PositiveInfinity, float.PositiveInfinity, float.NegativeInfinity, float.NegativeInfinity),
            static (held, at) => new SKRect(float.Min(held.Left, at.X), float.Min(held.Top, at.Y), float.Max(held.Right, at.X), float.Max(held.Bottom, at.Y)));
        return SKRect.Inflate(bounds, radius, radius);
    }

    // --- [FIELDS]

    private static void Field(SKCanvas canvas, Painter.Pass pass, LayoutNode layout, MarkKey key, Figure.Field field, Option<SKColorF> lead)
        => pass.Cache.Fields.GetOrAdd((layout, key, lead), () => Ramp(layout.Style.Cascaded.Scale.Match(
                Some: scale => Resolved(layout, scale),
                None: () => fraction => lead.Map(color => color.WithAlpha(color.Alpha * (float)fraction))))
            .Map(ramp => FieldPaint(ramp, field, key.Frame))).Iter(key.Frame.Plane.Separable
                ? paint => canvas.DrawPath(pass.Cache.Interiors.GetOrAdd(key, () => Outline.Of(path => field.Interior(path, key.Frame, key.Pen))).Path, paint)
                : paint => pass.Cache.Meshes.GetOrAdd(key, () => Meshes(field, key.Frame)).Iter(vertices => canvas.DrawVertices(vertices, SKBlendMode.Modulate, paint)));

    private static SKPaint FieldPaint(SKImage ramp, Figure.Field field, PlotFrame frame) {
        using SKImage owned = ramp;
        using SKShader colors = owned.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear));
        using SKShader? shader = frame.Plane.Separable ? Sampled() : null;
        return new SKPaint { IsAntialias = true, Shader = shader ?? colors };

        SKShader Sampled() {
            float[] fractions = Fractions(field);
            Half[] cells = new Half[fractions.Length];
            TensorPrimitives.ConvertToHalf(fractions, cells);
            using SKImage values = SKImage.FromPixelCopy(new SKImageInfo(field.Columns, field.Rows, SKColorType.AlphaF16, SKAlphaType.Premul), MemoryMarshal.AsBytes(cells.AsSpan()));
            using SKShader raw = values.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Nearest), frame.Matrix.PreConcat(SKMatrix.CreateScale(1f / field.Columns, 1f / field.Rows)));
            return Looked(raw, colors, s_coverage);
        }
    }

    internal static Option<SKPaint> Valued(LayoutNode layout, ColorRamp scale, SKImage source, SKRect target, SKSamplingOptions sampling)
        => Ramp(Resolved(layout, scale)).Map(ramp => {
            using SKImage owned = ramp;
            using SKShader colors = owned.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear));
            using SKShader raw = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling, ImageFit.Mapping(SKRect.Create(source.Width, source.Height), target));
            using SKShader shader = Looked(raw, colors, source.IsAlphaOnly ? s_coverage : s_luma);
            return new SKPaint { IsAntialias = true, Shader = shader, Blender = layout.Style.Cascaded.Blend.ValueUnsafe() };
        });

    private static SKShader Looked(SKShader values, SKShader colors, float[] weights) {
        using SKRuntimeEffectUniforms uniforms = new(s_lookup.Effect) { ["weights"] = weights };
        using SKRuntimeEffectChildren children = new(s_lookup.Effect) { ["values"] = values, ["ramp"] = colors };
        return s_lookup.Effect.ToShader(uniforms, children);
    }

    private static Func<Fraction, Option<SKColorF>> Resolved(LayoutNode layout, ColorRamp scale)
        => fraction => scale.At(fraction).Bind(stop => layout.Cascade.Theme.Color(stop, layout.Style));

    private static float[] Fractions(Figure.Field field) {
        float[] fractions = field.Values.Values.ToArray();
        (float from, float span) = field.Values.Extent.Map(static range => (range.From, range.Span)).IfNone((0f, 0f));
        TensorPrimitives.Subtract(fractions, from, fractions);
        TensorPrimitives.Multiply(fractions, span > 0f ? 1f / span : 0f, fractions);
        return fractions;
    }

    private static Seq<SKVertices> Meshes(Figure.Field field, PlotFrame frame) {
        float[] fractions = Fractions(field);
        Vector2 grid = new(field.Columns, field.Rows);
        Seq<int> shown = toSeq(Range(0, fractions.Length)).Filter(index => float.IsFinite(fractions[index])).Strict();
        return toSeq(shown.Chunk(CellsPerMesh)).Map(cells => SKVertices.CreateCopy(SKVertexMode.Triangles,
            frame.Projected([.. from cell in cells from corner in s_corners select (new Vector2(cell % field.Columns, cell / field.Columns) + corner) / grid]),
            [.. cells.SelectMany(cell => Enumerable.Repeat(new SKPoint((fractions[cell] * (Steps - 1)) + 0.5f, 0.5f), 4))],
            colors: null,
            [.. from cell in Enumerable.Range(0, cells.Length) from corner in s_quad select (ushort)((cell * 4) + corner)])).Strict();
    }

    private static Seq<Option<SKColorF>> Stops(Func<Fraction, Option<SKColorF>> at) => Fraction.Partition(Steps).Map(at).Strict();

    private static Option<SKImage> Ramp(Func<Fraction, Option<SKColorF>> at) {
        Seq<Option<SKColorF>> stops = Stops(at);
        SKColorF[] colors = [.. stops.Map(static stop => stop.IfNone(SKColors.Transparent))];
        return stops.Exists(static stop => stop.IsSome) ? SKImage.FromPixelCopy(new SKImageInfo(Steps, 1, SKColorType.RgbaF32, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb()), MemoryMarshal.AsBytes(colors.AsSpan())) : None;
    }

    // --- [LABELS]

    internal static void Label(SKCanvas canvas, Painter.Pass pass, LayoutNode.Text layout, Context context, Figure.Label label, SKColorF color)
        => context.Plot.Iter(frame => {
            Pen pen = context.Pen(layout.Style);
            MarkKey key = new(label.Along, frame, pen);
            Outline.Traced along = pass.Cache.Contours.GetOrAdd(key, () => Outline.Of(path => label.Along.Edges(path, frame, pen)));
            pass.Cache.Labels.GetOrAdd((layout.Typeset, key, label.Offset), () => Typesetting.Along(layout.Typeset, along.Path, label.Offset))
                .Iter(blob => canvas.DrawText(blob, 0f, 0f, pass.Cache.Solid(color, None)));
        });
}
