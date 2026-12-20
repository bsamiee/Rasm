using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Presentation.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record MarkKey(Figure Figure, PlotFrame Frame, Pen Pen) {
    internal static MarkKey Of(Figure figure, PlotFrame frame, Pen pen)
        => new(figure, frame, pen with { Stroke = Samples.Canonical(pen.Stroke), Spacing = Samples.Canonical(pen.Spacing), Icon = Samples.Canonical(pen.Icon) });

    internal MarkKey Geometry() {
        float density = Samples.Canonical(Pen.Density);
        return Figure switch {
            Figure.Label label => (this with { Figure = label.Along }).Geometry(),
            Figure.Field => this with { Pen = Pen.Hit },
            Figure.Points => this with { Pen = Pen.Hit with { Icon = Pen.Icon } },
            Figure.Grid => this with { Pen = Pen with { Icon = 0f } },
            Figure.Path { Closed: false, Vertices.Count: 2 } path when path.Interpolation == Interpolation.Linear && Frame.Plane.Separable
                => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Region or Figure.Bars or Figure.Box => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Path or Figure.Curve or Figure.Graph => this with { Pen = Pen.Hit with { Device = SKMatrix.CreateScale(density, density) } },
        };
    }

    internal Outline.Traced Contour(PaintPass pass) => pass.Cache.Contours.GetOrAdd(this, () => Outline.Of(path => Figure.Edges(path, Frame, Pen)));

    internal Outline.Traced Interior(PaintPass pass) => pass.Cache.Interiors.GetOrAdd(this, () => Outline.Of(path => Figure.Interior(path, Frame, Pen)));
}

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

    internal static Unit Mark(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Figure figure, PlotFrame frame) {
        MarkKey key = MarkKey.Of(figure, frame, context.Pen(layout.Style));
        Option<SKColorF> lead = context.Lead(layout);
        return figure switch {
            Figure.Points points => (points is { Marker.IsNone: true, Sizes.IsNone: true, Values.IsNone: true, Opacity.IsNone: true }
                    ? Some(Dots(pass, layout, context, key, points))
                    : lead.Bind(color => Sprites(pass, layout, key, color, points.Marker, Placed(points, key.Frame, key.Pen))))
                .Iter(picture => canvas.DrawPicture(picture)),
            Figure.Field field => pass.Cache.Fields.GetOrAdd((layout, key, lead), () => {
                MarkKey geometry = key.Geometry();
                Seq<Option<SKColorF>> stops = Stops(layout.Style.Cascaded.Scale.Match(
                    Some: scale => Resolved(layout, scale),
                    None: () => fraction => lead.Map(color => color.WithAlpha(color.Alpha * (float)fraction))));
                return key.Frame.Plane.Separable
                    ? Ramp(stops).Bind(ramp => Gridded(ramp, field, geometry.Frame, geometry.Interior(pass)))
                    : Levelled(pass, stops, pass.Cache.Levels.GetOrAdd(geometry, () => Levels(field, geometry.Frame)));
            }).Iter(picture => canvas.DrawPicture(picture)),
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Bars or Figure.Box or Figure.Label
                => Traced(canvas, pass, layout, context, key, lead),
        };
    }

    private static SKPicture Dots(PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, Figure.Points points) {
        Seq<SKPaint> paints = Edged(pass, layout, context, key);
        return pass.Cache.Dots.GetOrAdd((key, paints), () => {
            SKPoint[] at = key.Frame.Placed(points.At);
            return PaintCache.Recorded(Reach(toSeq(at), key.Pen.Stroke), recording => paints.Iter(paint => recording.DrawPoints(SKPointMode.Points, at, paint)));
        });
    }

    private static Unit Traced(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, Option<SKColorF> lead) {
        MarkKey geometry = key.Geometry();
        layout.Style.Fills.Head.Map(_ => geometry.Interior(pass)).Iter(interior => {
            using SKAutoCanvasRestore covered = new(canvas);
            SKRect frame = interior.Path.Bounds;
            layout.Style.Fills.Map((material, index) => (Material: material, Paint: Fills.Painted(new FillContext(pass, layout, context, frame, index), material)))
                .Iter(fill => fill.Paint.Iter(paint => Fills.Draw(canvas, interior, frame, fill.Material, paint)));
        });
        Outline.Traced edge = geometry.Contour(pass);
        Edged(pass, layout, context, key).Iter(paint => canvas.DrawPath(edge.Path, paint));
        return lead.Iter(color => toSeq(key.Figure.Markers(edge.Path).GroupBy(static placed => placed.Marker)).Iter(group =>
            Sprites(pass, layout, key, color, Some(group.Key),
                    toSeq(group).Map(static placed => (placed.At, placed.Degrees, Diameter: placed.Marker.Size, Value: Option<float>.None, Opacity: 1f)))
                .Iter(picture => canvas.DrawPicture(picture))));
    }

    private static Seq<SKPaint> Edged(PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key) {
        float weight = key.Figure.Weight(key.Frame, key.Pen);
        uint ordinal = layout.View.Style.Series.Map(static held => held.Ordinal).IfNone(0u);
        return layout.Style.Strokes.Choose(stroke => context.Color(stroke.Color, layout)
            .Map(color => pass.Cache.Stroke(stroke, color.WithAlpha(color.Alpha * weight), key.Pen.Stroke, ordinal, (float)pass.Time(layout).TotalSeconds, None))).Strict();
    }

    // --- [SPRITES]

    private static Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> Placed(Figure.Points points, PlotFrame frame, Pen pen)
        => points.At.Map((at, index) => (At: frame.Point(at), Degrees: 0f,
            Diameter: points.Marker.Map(static marker => marker.Size).IfNone(() => points.Sizes.Bind(sizes => sizes.At(index)).Map(size => size * pen.Icon).IfNone(pen.Stroke)),
            Value: from values in points.Values
                   from value in values.At(index)
                   select values.Reach.Fraction(value),
            Opacity: points.Opacity.Bind(opacity => opacity.At(index)).IfNone(1f)));

    private static Option<SKPicture> Sprites(PaintPass pass, LayoutNode layout, MarkKey key, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed) {
        NodaTime.Duration at = marker.Bind(held => Optional(held.Icon as Icon.Art))
            .Bind(art => pass.Art(layout, art)).Filter(static art => art.Animated)
            .Map(art => art switch {
                LoadedMedia.Lottie lottie when lottie.Motion.Fps > 0d => NodaTime.Duration.FromSeconds(lottie.FrameAt(pass.Time(layout)) / lottie.Motion.Fps),
                LoadedMedia.Lottie or LoadedMedia.Svg => pass.Time(layout),
            }).IfNone(NodaTime.Duration.Zero);
        return pass.Cache.Stamps.GetOrAdd((layout, key, marker, color, at), () => Stamped(pass, layout, key.Pen.Density, color, marker, placed, at));
    }

    private static Option<SKPicture> Stamped(PaintPass pass, LayoutNode layout, float scale, SKColorF color, Option<Marker> marker,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> placed, NodaTime.Duration at) {
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> visible = placed
            .Filter(static sprite => sprite is { Diameter: > 0f and < float.PositiveInfinity, Opacity: > 0f }
                && float.IsFinite(sprite.At.X) && float.IsFinite(sprite.At.Y) && float.IsFinite(sprite.Degrees)).Strict();
        float diameter = visible.Map(static sprite => sprite.Diameter).Max(0f);
        bool tinted = marker.ForAll(static shown => shown.Icon switch {
            Icon.Art art => art.Tinted,
            Icon.Outlined => true,
        });
        return (diameter, scale) switch {
            ( > 0f, > 0f and < float.PositiveInfinity) => pass.Cache.Sprites.GetOrAdd((layout, marker, diameter, scale, at),
                () => pass.Cache.Rasterized(new SKSize(diameter, diameter), scale, SKColorType.RgbaF16, canvas => _ = marker.Match(
                    Some: shown => Stamp(canvas, pass, layout, shown.Icon, SKRect.Create(diameter, diameter)),
                    None: () => {
                        canvas.DrawCircle(diameter / 2f, diameter / 2f, diameter / 2f, pass.Cache.Solid(SKColors.White, None));
                        return unit;
                    })))
                .Map(image => SpritesPicture(layout, image, diameter, visible, color, tinted)),
            _ => None,
        };
    }

    private static SKPicture SpritesPicture(LayoutNode layout, SKImage image, float diameter,
        Seq<(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity)> visible, SKColorF color, bool tinted) {
        Option<Seq<Option<SKColorF>>> ramp = layout.Style.Cascaded.Scale.Filter(_ => tinted && visible.Exists(static sprite => sprite.Value.IsSome))
            .Map(held => Stops(Resolved(layout, held)));
        Seq<(SKPoint At, float Degrees, float Diameter, SKColorF Color)> sprites = visible.Map(sprite => {
            SKColorF ink = sprite.Value.Filter(static value => value is >= 0f and <= 1f).Bind(value => ramp.Bind(colors => colors[Step(value)])).IfNone(color);
            return (sprite.At, sprite.Degrees, sprite.Diameter,
                (tinted ? ink : (SKColorF)SKColors.White).WithAlpha(float.Clamp(ink.Alpha * sprite.Opacity, 0f, 1f)));
        }).Strict();
        SKRect bounds = Reach(sprites.Map(static sprite => sprite.At), diameter);
        SKSamplingOptions sampling = new(SKFilterMode.Linear);
        return sprites.ForAll(static sprite => sprite.Color is { Red: >= 0f and <= 1f, Green: >= 0f and <= 1f, Blue: >= 0f and <= 1f })
            ? PaintCache.Recorded(bounds, recording => Atlas(recording, image, sprites, sampling, tinted))
            : PaintCache.Recorded(bounds, recording => sprites.Iter(sprite => {
                using SKAutoCanvasRestore turned = new(recording);
                using SKColorFilter filter = sprite.Color.Tinting();
                using SKPaint paint = new() { ColorFilter = filter, IsAntialias = true };
                recording.Translate(sprite.At);
                recording.RotateDegrees(sprite.Degrees);
                recording.DrawImage(image, SKRect.Create(-sprite.Diameter / 2f, -sprite.Diameter / 2f, sprite.Diameter, sprite.Diameter), sampling, paint);
            }));
    }

    private static void Atlas(SKCanvas canvas, SKImage image, Seq<(SKPoint At, float Degrees, float Diameter, SKColorF Color)> sprites,
        SKSamplingOptions sampling, bool tinted) {
        SKRect atlas = SKRect.Create(image.Width, image.Height);
        using SKPaint paint = new() { IsAntialias = true };
        canvas.DrawAtlas(image, [.. sprites.Map(_ => atlas)],
            [.. sprites.Map(sprite => SKRotationScaleMatrix.CreateDegrees(sprite.Diameter / image.Width, sprite.Degrees,
                sprite.At.X, sprite.At.Y, atlas.MidX, atlas.MidY))], [.. sprites.Map(static sprite => (SKColor)sprite.Color)],
            tinted ? SKBlendMode.DstIn : SKBlendMode.Modulate, sampling, paint);
    }

    private static Unit Stamp(SKCanvas canvas, PaintPass pass, LayoutNode layout, Icon icon, SKRect box)
        => icon switch {
            Icon.Art art => pass.Art(layout, art)
                .Iter(media => media.Draw(canvas, media.Fitted(box), pass.Time(layout), pass.Cache.Tint(art, static () => Some((SKColorF)SKColors.White)))),
            Icon.Outlined { Shape: var shape } => Outline.Keyed(pass.Cache.Outlines, OutlineKey.Glyph(shape, layout, box))
                .Iter(outline => outline.Draw(canvas, pass.Cache.Solid(SKColors.White, None))),
        };

    private static SKRect Reach(Seq<SKPoint> points, float radius)
        => points.Head.Map(first => SKRect.Inflate(points.Tail.Fold(SKRect.Create(first, SKSize.Empty),
            static (held, at) => SKRect.Union(held, SKRect.Create(at, SKSize.Empty))), radius, radius)).IfNone(SKRect.Empty);

    // --- [FIELDS]

    private static Option<SKPicture> Gridded(SKShader ramp, Figure.Field field, PlotFrame frame, Outline.Traced interior) {
        using SKShader colors = ramp;
        float[] fractions = field.Fractions();
        using SpanOwner<Half> cells = SpanOwner<Half>.Allocate(fractions.Length);
        TensorPrimitives.ConvertToHalf(fractions, cells.Span);
        using SKImage? values = SKImage.FromPixelCopy(new SKImageInfo(field.Columns, field.Rows, SKColorType.AlphaF16, SKAlphaType.Premul), MemoryMarshal.AsBytes(cells.Span));
        SKMatrix matrix = frame.Matrix.PreConcat(SKMatrix.CreateScale(1f / field.Columns, 1f / field.Rows));
        return Looked(values, colors, new SKSamplingOptions(SKFilterMode.Nearest), matrix, s_coverage)
            .Map(paint => paint.Using(owned => PaintCache.Recorded(interior.Path.Bounds, recording => interior.Draw(recording, owned))));
    }

    private static Option<SKPicture> Levelled(PaintPass pass, Seq<Option<SKColorF>> stops, Seq<(int Step, Outline.Traced Cells)> levels)
        => levels.Head.Filter(_ => stops.Exists(static stop => stop.IsSome)).Map(first => PaintCache.Recorded(
            levels.Tail.Fold(first.Cells.Path.Bounds, static (held, level) => SKRect.Union(held, level.Cells.Path.Bounds)),
            recording => levels.Iter(level => stops[level.Step].Iter(color => level.Cells.Draw(recording, pass.Cache.Solid(color, None))))));

    internal static Option<SKPaint> Valued(LayoutNode layout, ColorRamp scale, SKImage source, SKRect crop, SKRect target, SKSamplingOptions sampling)
        => Ramp(Stops(Resolved(layout, scale))).Bind(ramp => ramp.Using(colors =>
            Looked(source, colors, sampling, ImageFit.Mapping(crop, target), source.IsAlphaOnly ? s_coverage : s_luma)));

    private static Option<SKPaint> Looked(SKImage? image, SKShader colors, SKSamplingOptions sampling, SKMatrix mapping, float[] weights) {
        using SKShader? values = image?.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling, mapping);
        if (values is null)
            return None;

        using SKRuntimeEffectUniforms uniforms = new(s_lookup.Effect) { ["weights"] = weights };
        using SKRuntimeEffectChildren children = new(s_lookup.Effect) { ["values"] = values, ["ramp"] = colors };
        using SKShader? shader = s_lookup.Effect.ToShader(uniforms, children);
        return Optional(shader).Map(static held => new SKPaint { IsAntialias = true, Shader = held });
    }

    private static Func<Fraction, Option<SKColorF>> Resolved(LayoutNode layout, ColorRamp scale) => fraction => scale.At(fraction).Bind(stop => layout.Style.Color(stop));

    private static Seq<(int Step, Outline.Traced Cells)> Levels(Figure.Field field, PlotFrame frame) {
        float[] fractions = field.Fractions();
        Vector2 grid = new(field.Columns, field.Rows);
        return toSeq(from cell in Enumerable.Range(0, fractions.Length)
                     where float.IsFinite(fractions[cell])
                     group cell by Step(fractions[cell]) into level
                     let vertices = from cell in level
                                    let origin = new Vector2(cell % field.Columns, cell / field.Columns)
                                    from corner in s_corners
                                    select (origin + corner) / grid
                     select (level.Key, Outline.Of(path => toSeq(frame.Projected([.. vertices]).Chunk(s_corners.Length)).Iter(corners => path.AddPoly(corners))))).Strict();
    }

    private static int Step(float fraction) => (int)MathF.Round(float.Clamp(fraction, 0f, 1f) * (Steps - 1), MidpointRounding.ToEven);

    private static Seq<Option<SKColorF>> Stops(Func<Fraction, Option<SKColorF>> at) => Fraction.Partition(Steps).Map(at).Strict();

    private static Option<SKShader> Ramp(Seq<Option<SKColorF>> stops)
        => Some(stops).Filter(static held => held.Exists(static stop => stop.IsSome)).Bind(static held => {
            SKColorF[] colors = [.. held.Map(static stop => stop.IfNone(SKColors.Transparent))];
            return Optional(SKImage.FromPixelCopy(new SKImageInfo(Steps, 1, SKColorType.RgbaF32, SKAlphaType.Unpremul, SkiaColors.Srgb), MemoryMarshal.AsBytes(colors.AsSpan())))
                .Bind(static image => image.Using(static owned => Optional(owned.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear)))));
        });

    // --- [LABELS]

    internal static Unit Label(SKCanvas canvas, PaintPass pass, LayoutNode.Text layout, PaintContext context, Figure.Label label, SKColorF color)
        => context.Plot.Iter(frame => {
            MarkKey geometry = MarkKey.Of(label.Along, frame, context.Pen(layout.Style)).Geometry();
            Outline.Traced along = geometry.Contour(pass);
            pass.Cache.Labels.GetOrAdd((layout.Typeset, geometry, Samples.Canonical(label.Offset)), () => Typesetting.Along(layout.Typeset, along.Path, label.Offset))
                .Iter(blob => canvas.DrawText(blob, 0f, 0f, pass.Cache.Solid(color, None)));
        });
}
