using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record MarkKey(Figure Figure, PlotFrame Frame, Pen Pen) {
    internal static MarkKey Of(Figure figure, PlotFrame frame, Pen pen)
        => new(figure, frame, pen with { Stroke = Samples.Canonical(pen.Stroke), Spacing = Samples.Canonical(pen.Spacing), Icon = Samples.Canonical(pen.Icon) });

    internal MarkKey Geometry() {
        float density = PaintCache.Tier(Pen.Density);
        return Figure switch {
            Figure.Label label => (this with { Figure = label.Along }).Geometry(),
            Figure.Field => this with { Pen = Pen.Hit },
            Figure.Points => this with { Pen = Pen.Hit with { Icon = Pen.Icon, Device = SKMatrix.CreateScale(density, density) } },
            Figure.Grid => this with { Pen = Pen with { Icon = 0f } },
            Figure.Path { Closed: false, Vertices.Count: 2 } path when path.Interpolation == Interpolation.Linear && Frame.Plane.Separable
                => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Region or Figure.Bars or Figure.Box => this with { Pen = Pen with { Icon = 0f, Spacing = 0f } },
            Figure.Path or Figure.Curve or Figure.Graph => this with { Pen = Pen.Hit with { Device = SKMatrix.CreateScale(density, density) } },
        };
    }

    internal Outline.Traced Contour(PaintPass pass) => pass.Cache.Contours.GetOrAdd(pass.Resources, this, () => Outline.Of(path => Figure.Edges(path, Frame, Pen)));

    internal Outline.Traced Interior(PaintPass pass) => pass.Cache.Interiors.GetOrAdd(pass.Resources, this, () => Outline.Of(path => Figure.Interior(path, Frame, Pen)));
}

internal readonly record struct Sprite(SKPoint At, float Degrees, float Diameter, Option<float> Value, float Opacity);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Marks {

    // --- [EFFECTS]

    internal const int Steps = byte.MaxValue + 1;

    private static readonly Vector2[] s_corners = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];
    private static readonly float[] s_luma = [ColorBoundary.Srgb.Luma.X, ColorBoundary.Srgb.Luma.Y, ColorBoundary.Srgb.Luma.Z];

    private static readonly SKRuntimeEffect s_lookup = SKRuntimeEffect.CreateShader("""
        uniform shader values;
        uniform shader ramp;
        half4 main(float2 p) {
            float v = float(values.eval(p).a);
            return v >= 0.0 && v < 1e38 ? ramp.eval(float2(min(v, 1.0), 0.0)) : half4(0.0);
        }
        """, out _);

    private static readonly SKRuntimeEffect s_valued = SKRuntimeEffect.CreateShader("""
        uniform shader values;
        uniform shader ramp;
        uniform float3 luma;
        half4 main(float2 p) {
            half4 c = values.eval(p);
            if (c.a <= 0.0) return half4(0.0);
            float v = dot(float3(toLinearSrgb(c.rgb / c.a)), luma);
            return v > -1e38 && v < 1e38 ? ramp.eval(float2(clamp(v, 0.0, 1.0), 0.0)) * c.a : half4(0.0);
        }
        """, out _);

    // --- [MARKS]

    internal static Unit Mark(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Figure figure, PlotFrame frame) {
        MarkKey key = MarkKey.Of(figure, frame, context.Pen(layout.Style));
        MarkKey geometry = key.Geometry();
        Option<SKColorF> lead = context.Lead(layout);
        return figure switch {
            Figure.Points points => (points.UsesSprites
                    ? lead.Bind(color => Sprites(pass, layout, geometry, color, points.Marker, Placed(points, key.Frame, key.Pen)))
                    : Some(Dots(pass, layout, context, key, geometry, points)))
                .Iter(picture => canvas.DrawPicture(picture)),
            Figure.Field field => pass.Cache.Fields.GetOrAdd(pass.Resources, (layout, geometry, lead, context.Tones, pass.Cache.Boundary.PreservesExtendedRange), () => {
                Option<ColorRamp> scale = layout.Style.Cascaded.Scale;
                Option<SKColorF> Resolve(ColorValue value) => context.Color(value, layout);
                if (geometry.Frame.Plane.Separable)
                    return scale.Match(Some: ramp => Ramp(ramp, value => context.Pigment(value, layout), pass.Cache.Boundary), None: () => lead.Bind(color => Optional(SKShader.CreateLinearGradient(
                            SKPoint.Empty, new SKPoint(1f, 0f), [color.WithAlpha(0f), color], SkiaColors.Srgb, SKShaderTileMode.Clamp))))
                        .Bind(ramp => ramp.Using(colors => Gridded(colors, field, geometry.Frame, geometry.Interior(pass))));

                Seq<Option<SKColorF>> stops = Stops(scale.Match<Func<Fraction, Option<SKColorF>>>(
                    Some: ramp => fraction => ramp.At(fraction).Bind(Resolve),
                    None: () => fraction => lead.Map(color => color.WithAlpha(color.Alpha * (float)fraction))));
                return Levelled(pass, stops, pass.Cache.Levels.GetOrAdd(pass.Resources, geometry, () => Levels(field, geometry.Frame)));
            }).Iter(picture => canvas.DrawPicture(picture)),
            Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Bars or Figure.Box or Figure.Label
                => Traced(canvas, pass, layout, context, key, geometry, lead),
        };
    }

    private static SKPicture Dots(PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, MarkKey geometry, Figure.Points points) {
        float clock = layout.Style.Strokes.Exists(static stroke => stroke.Timed) ? (float)pass.Time(layout).TotalSeconds : 0f;
        return pass.Cache.Dots.GetOrAdd(pass.Resources, (layout, geometry, context.Tones, clock), () => {
            Seq<SKPaint> paints = Edged(pass, layout, context, key);
            SKPoint[] at = key.Frame.Placed(points.At);
            return PaintCache.Recorded(Reach(toSeq(at), key.Pen.Stroke), recording => paints.Iter(paint => recording.DrawPoints(SKPointMode.Points, at, paint)));
        });
    }

    private static Unit Traced(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key, MarkKey geometry, Option<SKColorF> lead) {
        layout.Style.Fills.Head.Map(_ => geometry.Interior(pass)).Iter(interior => {
            using CanvasScope covered = new(canvas);
            SKRect frame = interior.Path.Bounds;
            layout.Style.Fills.Map((material, index) => (Material: material, Paint: Fills.Painted(new FillContext(pass, layout, context, frame, index), material)))
                .Iter(fill => fill.Paint.Iter(paint => Fills.Draw(canvas, interior, frame, fill.Material, paint)));
        });
        Outline.Traced edge = geometry.Contour(pass);
        Edged(pass, layout, context, key).Iter(paint => canvas.DrawPath(edge.Path, paint));
        return lead.Iter(color => toSeq(key.Figure.Markers(edge.Path).GroupBy(static placed => placed.Marker)).Iter(group =>
            Sprites(pass, layout, geometry, color, Some(group.Key), toSeq(group).Map(static placed => new Sprite(placed.At, placed.Degrees, placed.Marker.Size, Value: None, Opacity: 1f)))
                .Iter(picture => canvas.DrawPicture(picture))));
    }

    private static Seq<SKPaint> Edged(PaintPass pass, LayoutNode layout, PaintContext context, MarkKey key) {
        float weight = key.Figure.Weight(key.Frame, key.Pen);
        uint ordinal = layout.View.Style.Series.Map(static held => held.Ordinal).IfNone(0u);
        return layout.Style.Strokes.Choose(stroke => context.Color(stroke.Color, layout)
            .Map(color => pass.Cache.Stroke(pass.Resources, stroke, color.WithAlpha(color.Alpha * weight), key.Pen.Stroke, ordinal, (float)pass.Time(layout).TotalSeconds, None))).Strict();
    }

    // --- [SPRITES]

    private static Seq<Sprite> Placed(Figure.Points points, PlotFrame frame, Pen pen)
        => points.At.Map((at, index) => new Sprite(frame.Point(at), Degrees: 0f, points.Diameter(index, pen.Stroke, pen.Icon),
            from values in points.Values
            from value in values.At(index)
            select values.Reach.Fraction(value),
            points.OpacityAt(index)));

    private static Option<SKPicture> Sprites(PaintPass pass, LayoutNode layout, MarkKey geometry, SKColorF color, Option<Marker> marker, Seq<Sprite> placed) {
        double at = (from held in marker
                     from icon in held.Icon is Icon.Art art ? Some(art) : None
                     from art in pass.Art(layout, icon)
                     from sample in art.Media.Sample(pass.Time(layout))
                     select sample).IfNone(0d);
        return pass.Cache.Stamps.GetOrAdd(pass.Resources, (layout, geometry, marker, color, at),
            () => Stamped(pass, layout, PaintCache.Tier(geometry.Pen.Density), color, marker, placed, at));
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
                && float.IsFinite(sprite.At.X) && float.IsFinite(sprite.At.Y) && float.IsFinite(sprite.Degrees))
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
                pass.Cache.Group(pass.Resources, recording, SKRect.Create(size, size), tinted ? 1f : held.Color.Alpha);
                _ = Stamp(recording, size, held.Color);
            }));

        Option<SKPicture> Atlas()
            => pass.Cache.Sprites.GetOrAdd(pass.Resources, (layout, marker, diameter, density, at),
                () => pass.Cache.Rasterized(new SKSize(diameter, diameter), density, SKColorType.RgbaF16, canvas => _ = Stamp(canvas, diameter, SKColors.White))).Map(Recorded);

        SKPicture Recorded(SKImage image) {
            float smallest = sprites.Map(static held => held.Placed.Diameter).Min(diameter) / diameter;
            (SKImage ready, _, SKSamplingOptions sampling) = ImageRendering.Auto.PrefersMipmaps(smallest)
                ? pass.Cache.PrepareImage(pass.Resources, image, image.Info.Rect, SKMatrix.CreateScale(smallest, smallest), ImageRendering.Auto)
                : (image, SKRect.Empty, new SKSamplingOptions(SKFilterMode.Linear));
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
                    canvas.DrawCircle(size / 2f, size / 2f, size / 2f, pass.Cache.Solid(pass.Resources, ink, None));
                    return unit;
                });
    }

    private static SKRect Reach(Seq<SKPoint> points, float radius)
        => points.Head.Map(first => SKRect.Inflate(points.Tail.Fold(SKRect.Create(first, SKSize.Empty),
            static (held, at) => SKRect.Union(held, SKRect.Create(at, SKSize.Empty))), radius, radius)).IfNone(SKRect.Empty);

    // --- [FIELDS]

    private static Option<SKPicture> Gridded(SKShader ramp, Figure.Field field, PlotFrame frame, Outline.Traced interior) {
        float[] fractions = field.Fractions();
        using SpanOwner<Half> cells = SpanOwner<Half>.Allocate(fractions.Length);
        TensorPrimitives.ConvertToHalf(fractions, cells.Span);
        using SKImage? values = SKImage.FromPixelCopy(new SKImageInfo(field.Columns, field.Rows, SKColorType.AlphaF16, SKAlphaType.Premul), MemoryMarshal.AsBytes(cells.Span));
        SKMatrix matrix = frame.Matrix.PreConcat(SKMatrix.CreateScale(1f / field.Columns, 1f / field.Rows));
        return Looked(values, ramp, new SKSamplingOptions(SKFilterMode.Nearest), matrix, raw: true)
            .Map(paint => paint.Using(owned => PaintCache.Recorded(interior.Path.Bounds, recording => interior.Draw(recording, owned))));
    }

    private static Option<SKPicture> Levelled(PaintPass pass, Seq<Option<SKColorF>> stops, Seq<(int Step, Outline.Traced Cells)> levels)
        => levels.Head.Filter(_ => stops.Exists(static stop => stop.IsSome)).Map(first => PaintCache.Recorded(
            levels.Tail.Fold(first.Cells.Path.Bounds, static (held, level) => SKRect.Union(held, level.Cells.Path.Bounds)),
            recording => levels.Iter(level => stops[level.Step].Iter(color => level.Cells.Draw(recording, pass.Cache.Solid(pass.Resources, color, None))))));

    internal static Option<SKPaint> Valued(FillContext fill, ColorRamp scale, SKImage source, SKRect crop, SKSamplingOptions sampling)
        => Ramp(scale, fill.Pigment, fill.Pass.Cache.Boundary).Bind(ramp =>
            ramp.Using(colors => Looked(source, colors, sampling, ImageFit.Mapping(crop, fill.Frame), raw: source.IsAlphaOnly)));

    private static Option<SKPaint> Looked(SKImage? image, SKShader colors, SKSamplingOptions sampling, SKMatrix mapping, bool raw) {
        if (image is null)
            return None;

        using SKShader? values = raw
            ? image.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling.UseCubic ? new SKSamplingOptions(SKFilterMode.Linear) : sampling, mapping)
            : image.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling, mapping);
        if (values is null)
            return None;

        SKRuntimeEffect effect = raw ? s_lookup : s_valued;
        using SKRuntimeEffectUniforms uniforms = new(effect);
        if (!raw)
            uniforms["luma"] = s_luma;

        using SKRuntimeEffectChildren children = new(effect) { ["values"] = values, ["ramp"] = colors };
        return Optional(effect.ToShader(uniforms, children)).Map(static held => held.Using(static owned => new SKPaint { IsAntialias = true, Shader = owned }));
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

    private static Option<SKShader> Ramp(ColorRamp scale, Func<ColorValue, Option<Unicolour>> resolve, ColorBoundary boundary)
        => scale.Dense(color => Some(resolve(color).IfNone(static () => ((SKColorF)SKColors.Transparent).ToUnicolour())), boundary).Bind(stops => stops.Count switch {
            0 => None,
            1 => Optional(SKShader.CreateColor(stops[0].Color, boundary.Destination)),
            _ => Optional(SKShader.CreateLinearGradient(SKPoint.Empty, new SKPoint(1f, 0f), [.. stops.Map(static stop => stop.Color)],
                boundary.Destination, [.. stops.Map(static stop => (float)stop.At)], SKShaderTileMode.Clamp)),
        });

    // --- [LABELS]

    internal static Unit Label(SKCanvas canvas, PaintPass pass, LayoutNode.Text layout, PaintContext context, Figure.Label label, SKColorF color)
        => context.Plot.Iter(frame => {
            MarkKey geometry = MarkKey.Of(label.Along, frame, context.Pen(layout.Style)).Geometry();
            Outline.Traced along = geometry.Contour(pass);
            pass.Cache.Labels.GetOrAdd(pass.Resources, (layout.Typeset, geometry, Samples.Canonical(label.Offset)), () => GlyphGeometry.Along(layout.Typeset, along.Path, label.Offset))
                .Iter(blob => canvas.DrawText(blob, 0f, 0f, pass.Cache.Solid(pass.Resources, color, None)));
        });
}
