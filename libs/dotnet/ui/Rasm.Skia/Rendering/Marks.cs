using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MarkKey(Figure Figure, PlotFrame Frame, Pen Pen) {
    internal static MarkKey Of(Figure figure, PlotFrame frame, Pen pen)
        => new(figure, frame, pen with { Stroke = Samples.Canonical(pen.Stroke), Spacing = Samples.Canonical(pen.Spacing), Icon = Samples.Canonical(pen.Icon) });

    internal MarkKey Geometry() {
        float density = PaintCache.Tier(Pen.Density);
        return Figure switch {
            Figure.Label label => (this with { Figure = label.Along }).Geometry(),
            Figure.Field => this with { Pen = Pen.Hit },
            Figure.Points => this with { Pen = Pen with { Spacing = 0f, Device = SKMatrix.CreateScale(density, density) } },
            Figure.Grid => this with { Pen = Pen with { Icon = 0f } },
            Figure.Path { Closed: false, Vertices.Count: 2 } path when path.Interpolation == Interpolation.Linear && Frame.Plane.Separable
                => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Region or Figure.Bars or Figure.Box => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Path or Figure.Curve => this with { Pen = Pen.Hit with { Device = SKMatrix.CreateScale(density, density) } },
        };
    }

    internal Outline Traced(PaintPass pass, bool interior = false)
        => pass.Cache.Traces.GetOrAdd(pass.Resources, (this, interior), () => Outline.Of(path => {
            if (interior) Figure.Interior(path, Frame, Pen);
            else Figure.Edges(path, Frame, Pen);
        }));
}

internal sealed record MarkPicture(LayoutNode Layout, MarkKey Mark) {
    internal Option<FillKey> Stroke { get; init; }
    internal Option<SKColorF> Lead { get; init; }
    internal Option<Marker> Marker { get; init; }
    internal double Sample { get; init; }
    internal bool Extended { get; init; }
}

internal readonly record struct Sprite(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Marks {
    private const int Steps = byte.MaxValue + 1;

    private static readonly Vector2[] s_corners = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];
    private static readonly float[] s_luma = [ColorBoundary.Srgb.Luma.X, ColorBoundary.Srgb.Luma.Y, ColorBoundary.Srgb.Luma.Z];

    private static readonly SKRuntimeShaderBuilder s_lookup = SKRuntimeEffect.BuildShader("""
        uniform shader values;
        uniform shader ramp;
        half4 main(float2 p) {
            float v = float(values.eval(p).a);
            return v >= 0.0 && v < 1e38 ? ramp.eval(float2(min(v, 1.0), 0.0)) : half4(0.0);
        }
        """);

    private static readonly SKRuntimeShaderBuilder s_valued = SKRuntimeEffect.BuildShader("""
        uniform shader values;
        uniform shader ramp;
        uniform float3 luma;
        half4 main(float2 p) {
            half4 c = values.eval(p);
            if (c.a <= 0.0) return half4(0.0);
            float v = dot(float3(toLinearSrgb(c.rgb / c.a)), luma);
            return v > -1e38 && v < 1e38 ? ramp.eval(float2(clamp(v, 0.0, 1.0), 0.0)) * c.a : half4(0.0);
        }
        """);

    private static SKRect Reach(Seq<SKPoint> points, float radius)
        => points.Head.Map(first => SKRect.Inflate(points.Tail.Fold(SKRect.Create(first, SKSize.Empty),
            static (held, at) => SKRect.Union(held, SKRect.Create(at, SKSize.Empty))), radius, radius)).IfNone(SKRect.Empty);

    private static Func<Fraction, Option<SKColorF>> Resolved(LayoutNode layout, ColorRamp scale) => fraction => scale.At(fraction).Map(color => color.Mapped(layout.Cascade.Theme.Theme.ColorScheme.Gamut));
    private static int Step(float fraction) => (int)MathF.Round(float.Clamp(fraction, 0f, 1f) * (Steps - 1), MidpointRounding.ToEven);
    private static Seq<Option<SKColorF>> Stops(Func<Fraction, Option<SKColorF>> at) => Fraction.Partition(Steps).Map(at).Strict();

    private static Option<SKShader> Ramp(ColorRamp scale, ColorBoundary boundary)
        => scale.Shader(new GradientShape.Linear(0f), SKRect.Create(1f, 1f), boundary, SKShaderTileMode.Clamp, SKMatrix.Identity);

    // --- [MARKS]

    internal static Unit Mark(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Figure figure, PlotFrame frame) {
        MarkKey key = MarkKey.Of(figure, frame, context.Pen(layout.Style));
        MarkKey geometry = key.Geometry();
        Option<SKColorF> lead = context.Lead(layout);
        return figure switch {
            Figure.Points points => (points.UsesSprites
                    ? lead.Bind(color => Sprites(pass, layout, geometry, color, points.Marker, () => Placed(points, geometry.Frame, geometry.Pen)))
                    : Dots(pass, layout, context, geometry, points))
                .Iter(picture => canvas.DrawPicture(picture)),
            Figure.Field field => pass.Cache.Marks.GetOrAdd(pass.Resources,
                new(layout, geometry) { Lead = lead, Extended = pass.Cache.Boundary.PreservesExtendedRange }, () => {
                    Option<ColorRamp> scale = layout.Style.Cascaded.Scale;
                    if (geometry.Frame.Plane.Separable)
                        return scale.Match(Some: ramp => Ramp(ramp, pass.Cache.Boundary), None: () => lead.Bind(color => Optional(SKShader.CreateLinearGradient(
                                SKPoint.Empty, new SKPoint(1f, 0f), [color.WithAlpha(0f), color], SkiaColors.Srgb, SKShaderTileMode.Clamp))))
                            .Bind(ramp => ramp.Using(colors => Gridded(colors, field, geometry.Frame, geometry.Traced(pass, interior: true))));

                    Seq<Option<SKColorF>> stops = Stops(scale.Match(
                        Some: ramp => Resolved(layout, ramp),
                        None: () => fraction => lead.Map(color => color.WithAlpha(color.Alpha * (float)fraction))));
                    return Levelled(pass, stops, pass.Cache.Levels.GetOrAdd(pass.Resources, geometry, () => Levels(field, geometry.Frame)));
                }).Iter(picture => canvas.DrawPicture(picture)),
            Figure.Path or Figure.Region or Figure.Curve or Figure.Grid or Figure.Bars or Figure.Box or Figure.Label
                => Traced(canvas, pass, layout, context, key, geometry, lead),
        };
    }

    internal static Unit Label(SKCanvas canvas, PaintPass pass, LayoutNode.Text layout, PaintContext context, Figure.Label label, SKColorF color)
        => context.Plot.Iter(frame => {
            MarkKey geometry = MarkKey.Of(label.Along, frame, context.Pen(layout.Style)).Geometry();
            pass.Cache.Labels.GetOrAdd(pass.Resources, (layout.Typeset, geometry, Samples.Canonical(label.Offset)), () => layout.Typeset.Along(geometry.Traced(pass).Path, label.Offset))
                .Iter(blob => canvas.DrawText(blob, 0f, 0f, pass.Cache.Solid(pass.Resources, color)));
        });

    private static Option<SKPicture> Dots(PaintPass pass, LayoutNode layout, PaintContext context, MarkKey geometry, Figure.Points points) {
        FillContext fill = new(pass, layout, context, SKRect.Empty);
        return pass.Cache.Marks.GetOrAdd(pass.Resources, new(layout, geometry) { Stroke = fill.Key(layout.Style.Inputs) }, () => {
            SKPoint[] at = geometry.Frame.Placed(points.At);
            FillContext ink = fill with { Frame = Reach(toSeq(at), 2f * layout.Style.HalfStroke) };
            return Some(PaintCache.Recorded(ink.Frame, recording => layout.Style.Strokes.Iter(stroke =>
                Fills.Painted(ink, stroke.Paint, stroke.Line(layout.Style.Weight(stroke), 0u, ink.Clock))
                    .Iter(paint => recording.DrawPoints(SKPointMode.Points, at, paint)))));
        });
    }

    private static Unit Traced(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, MarkKey geometry, Option<SKColorF> lead) {
        layout.Style.Fills.Head.Map(_ => geometry.Traced(pass, interior: true)).Iter(interior => {
            SKRect frame = interior.Path.Bounds;
            Fills.Layers(new(pass, layout, context, frame)).Iter(fill => Fills.Draw(canvas, interior, frame, fill.Source, fill.Paint));
        });
        Outline edge = geometry.Traced(pass);
        float weight = key.Figure.Weight(key.Frame, key.Pen);
        uint ordinal = layout.View.Style.Series.Map(static held => held.Ordinal).IfNone(0u);
        FillContext ink = new(pass, layout, context, SKRect.Inflate(edge.Path.Bounds, layout.Style.HalfStroke, layout.Style.HalfStroke));
        layout.Style.Strokes.Iter(stroke => Fills.Stroke(canvas, ink, stroke, edge, layout.Style.Weight(stroke), ordinal, weight));
        return lead.Iter(color => toSeq(key.Figure.Markers(edge.Path).GroupBy(static placed => placed.Marker)).Iter(group =>
            Sprites(pass, layout, geometry, color, Some(group.Key), () => toSeq(group).Map(static placed => new Sprite(placed.At, placed.Degrees, placed.Marker.Size, Value: None, Opacity: 1f)))
                .Iter(picture => canvas.DrawPicture(picture))));
    }

    // --- [SPRITES]

    private static Seq<Sprite> Placed(Figure.Points points, PlotFrame frame, Pen pen) {
        Seq<float> colors = toSeq(points.Fractions());
        return frame.Points(points.At).Map((at, index) => new Sprite(at, Degrees: 0f, points.Diameter(index, pen.Stroke, pen.Icon), colors.At(index), points.OpacityAt(index)));
    }

    private static Option<SKPicture> Sprites(PaintPass pass, LayoutNode layout, MarkKey geometry, SKColorF color, Option<Marker> marker, Func<Seq<Sprite>> placed) {
        double at = (from held in marker
                     from icon in held.Icon is Icon.Art art ? Some(art) : None
                     from art in pass.Art(layout, icon)
                     from sample in art.Media.Sample(pass.Time(layout))
                     select sample).IfNone(0d);
        return pass.Cache.Marks.GetOrAdd(pass.Resources, new(layout, geometry) { Marker = marker, Lead = color, Sample = at },
            () => Stamped(pass, layout, PaintCache.Tier(geometry.Pen.Density), color, marker, placed(), at));
    }

    private static Option<SKPicture> Stamped(PaintPass pass, LayoutNode layout, float density, SKColorF color, Option<Marker> marker, Seq<Sprite> placed, double at) {
        bool tinted = marker.ForAll(static shown => shown.Icon switch {
            Icon.Art art => art.Tinted,
            Icon.Outlined => true,
        });
        Option<Seq<Option<SKColorF>>> ramp = layout.Style.Cascaded.Scale.Filter(_ => tinted && placed.Exists(static sprite => sprite.Value.IsSome))
            .Map(held => Stops(Resolved(layout, held)));
        Seq<(Sprite Placed, SKColorF Color)> sprites = placed
            .Filter(static sprite => sprite is { Diameter: > 0f and < float.PositiveInfinity, Opacity: > 0f }
                && Figure.Placeable(sprite.At) && float.IsFinite(sprite.Degrees))
            .Map(sprite => {
                SKColorF ink = sprite.Value.Filter(static value => value is >= 0f and <= 1f).Bind(value => ramp.Bind(colors => colors[Step(value)])).IfNone(color);
                return (sprite, (tinted ? ink : (SKColorF)SKColors.White).WithAlpha(float.Clamp(ink.Alpha * sprite.Opacity, 0f, 1f)));
            }).Strict();
        float diameter = sprites.Map(static held => held.Placed.Diameter).Max(0f);
        if (diameter is 0f || density is 0f)
            return None;

        SKRect bounds = Reach(sprites.Map(static held => held.Placed.At), diameter);
        return pass.Cache.Detached || sprites.Exists(static held => held.Color is not { Red: >= 0f and <= 1f, Green: >= 0f and <= 1f, Blue: >= 0f and <= 1f })
            ? Some(Vectors())
            : Atlas();

        SKPicture Vectors()
            => PaintCache.Recorded(bounds, recording => sprites.Iter(held => {
                using CanvasScope turned = new(recording);
                float size = held.Placed.Diameter;
                recording.Translate(held.Placed.At);
                recording.RotateDegrees(held.Placed.Degrees);
                recording.Translate(-size / 2f, -size / 2f);
                pass.Cache.Group(recording, SKRect.Create(size, size), tinted ? 1f : held.Color.Alpha);
                _ = Stamp(recording, size, held.Color);
            }));

        Option<SKPicture> Atlas()
            => pass.Cache.Sprites.GetOrAdd(pass.Resources, (layout, marker, diameter, density, at),
                () => pass.Cache.Rasterized(new SKSize(diameter, diameter), density, SKColorType.RgbaF16, canvas => _ = Stamp(canvas, diameter, SKColors.White))).Map(Recorded);

        SKPicture Recorded(SKImage image) {
            float smallest = sprites.Map(static held => held.Placed.Diameter).Min(diameter) / diameter;
            (SKImage ready, _, SKSamplingOptions sampling) = ImageRendering.Auto.PrefersMipmaps(smallest)
                ? pass.Cache.PrepareImage(pass.Resources, image, image.Info.Rect, SKMatrix.CreateScale(smallest, smallest), ImageRendering.Auto)
                : (image, SKRect.Empty, ImageRendering.Auto.Magnification);
            SKRect atlas = ready.Info.Rect;
            return PaintCache.Recorded(bounds, recording => {
                using SKPaint paint = new() { IsAntialias = true };
                recording.DrawAtlas(ready, [.. sprites.Map(_ => atlas)],
                    [.. sprites.Map(held => SKRotationScaleMatrix.CreateDegrees(held.Placed.Diameter / atlas.Width, held.Placed.Degrees,
                        held.Placed.At.X, held.Placed.At.Y, atlas.MidX, atlas.MidY))], [.. sprites.Map(static held => (SKColor)held.Color)],
                    tinted ? SKBlendMode.DstIn : SKBlendMode.Modulate, sampling, paint);
            });
        }

        Unit Stamp(SKCanvas canvas, float size, SKColorF ink)
            => marker.Match(
                Some: shown => Icons.Draw(canvas, pass, layout, shown.Icon, SKRect.Create(size, size), () => Some(ink), shape => OutlineKey.Glyph(shape, layout, SKRect.Create(size, size))),
                None: () => {
                    canvas.DrawCircle(size / 2f, size / 2f, size / 2f, pass.Cache.Solid(pass.Resources, ink));
                    return unit;
                });
    }

    // --- [SCALAR_FIELDS]

    internal static Option<SKPaint> Valued(PaintPass pass, ColorRamp scale, SKImage source, SKRect crop, SKRect target, SKSamplingOptions sampling)
        => pass.Cache.Valued.GetOrAdd(pass.Resources, (scale, source.UniqueId, crop, target, sampling, pass.Cache.Boundary.PreservesExtendedRange),
            () => Ramp(scale, pass.Cache.Boundary).Bind(ramp => ramp.Using(colors => Looked(source, colors, sampling, ImageFit.Mapping(crop, target)))));

    extension(Figure.Field values) {
        internal SKImageInfo CellFormat => new(values.Columns, values.Rows, SKColorType.AlphaF16, SKAlphaType.Premul);
    }

    private static Option<SKPicture> Gridded(SKShader ramp, Figure.Field field, PlotFrame frame, Outline interior) {
        SKImageInfo info = field.CellFormat;
        using SKData cells = SKData.Create(info.BytesSize64);
        TensorPrimitives.ConvertToHalf(field.Fractions(), MemoryMarshal.Cast<byte, Half>(cells.Span));
        using SKImage? values = SKImage.FromPixels(info, cells);
        SKMatrix matrix = frame.Matrix.PreConcat(SKMatrix.CreateScale(1f / field.Columns, 1f / field.Rows));
        return Looked(values, ramp, SKSamplingOptions.Default, matrix)
            .Map(paint => paint.Using(owned => PaintCache.Recorded(interior.Path.Bounds, recording => recording.DrawPath(interior.Path, owned))));
    }

    private static Option<SKPicture> Levelled(PaintPass pass, Seq<Option<SKColorF>> stops, Seq<(int Step, Outline Cells)> levels)
        => levels.Head.Filter(_ => stops.Exists(static stop => stop.IsSome)).Map(first => PaintCache.Recorded(
            levels.Tail.Fold(first.Cells.Path.Bounds, static (held, level) => SKRect.Union(held, level.Cells.Path.Bounds)),
            recording => levels.Iter(level => stops[level.Step].Iter(color => recording.DrawPath(level.Cells.Path, pass.Cache.Solid(pass.Resources, color))))));

    private static Option<SKPaint> Looked(SKImage? image, SKShader colors, SKSamplingOptions sampling, SKMatrix mapping) {
        if (image is null)
            return None;

        bool raw = image.IsAlphaOnly;
        using SKShader? values = Paint.Image.Sampled(image, mapping, sampling, raw);
        if (values is null)
            return None;

        SKRuntimeEffect effect = raw ? s_lookup.Effect : s_valued.Effect;
        using SKRuntimeEffectUniforms uniforms = new(effect);
        if (!raw)
            uniforms["luma"] = s_luma;

        using SKRuntimeEffectChildren children = new(effect) { ["values"] = values, ["ramp"] = colors };
        return Optional(effect.ToShader(uniforms, children)).Map(static held => held.Using(static owned => new SKPaint { IsAntialias = true, Shader = owned }));
    }

    private static Seq<(int Step, Outline Cells)> Levels(Figure.Field field, PlotFrame frame) {
        float[] fractions = field.Fractions();
        Vector2 grid = new(field.Columns, field.Rows);
        return toSeq(from cell in Enumerable.Range(0, fractions.Length)
                     where float.IsFinite(fractions[cell])
                     group cell by Step(fractions[cell]) into level
                     let vertices = from cell in level
                                    let origin = new Vector2(cell % field.Columns, cell / field.Columns)
                                    from corner in s_corners
                                    select (origin + corner) / grid
                     let projected = frame.Projected([.. vertices])
                     select (level.Key, Outline.Of(path => {
                         for (int at = 0; at < projected.Length; at += s_corners.Length)
                             path.AddPoly(projected.AsSpan(at, s_corners.Length), close: true);
                     }))).Strict();
    }
}
