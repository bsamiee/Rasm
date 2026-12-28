using System.Numerics;
using MathNet.Numerics;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Backdrops {
    private const float Spread = 0.5f;
    private const float Detail = 8f;
    private const float MinimumSpread = 0.05f;

    private static readonly float s_steepest = (float)SpecialFunctions.Erf(Spread / double.Sqrt(2d));
    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear);
    private static readonly SKBlender s_multiply = SKBlender.CreateBlendMode(SKBlendMode.Multiply);

    private static readonly SKRuntimeEffect s_slope = SKRuntimeEffect.CreateShader("""
        uniform shader coverage;
        uniform float reach;
        uniform float steepest;
        half4 main(float2 p) {
            float2 rise = float2(
                coverage.eval(p + float2(reach, 0.0)).a - coverage.eval(p - float2(reach, 0.0)).a,
                coverage.eval(p + float2(0.0, reach)).a - coverage.eval(p - float2(0.0, reach)).a);
            return half4(half2(0.5 + (rise * 0.5 / steepest)), 0.5, 1.0);
        }
        """, out _);

    private static readonly SKRuntimeEffect s_rim = SKRuntimeEffect.CreateShader("""
        uniform shader slope;
        half4 main(float2 p) {
            float2 rise = float2(slope.eval(p).rg) - 0.5;
            return half4(half(rise.y * rise.y / max(dot(rise, rise), 1e-6)), 0.0, 0.0, 1.0);
        }
        """, out _);

    private static readonly SKRuntimeEffect s_lamp = SKRuntimeEffect.CreateShader("""
        uniform shader slope;
        uniform float3 lamp;
        uniform float steepness;
        uniform float gloss;
        layout(color) uniform half4 tone;
        half4 main(float2 p) {
            float2 rise = (float2(slope.eval(p).rg) - 0.5) * 2.0 * steepness;
            float3 normal = normalize(float3(-rise, 1.0));
            float3 halfway = normalize(normalize(lamp - float3(p, 0.0)) + float3(0.0, 0.0, 1.0));
            half light = tone.a * half(pow(max(dot(normal, halfway), 0.0), gloss));
            return half4(tone.rgb * light, light);
        }
        """, out _);

    private static readonly SKRuntimeEffect s_lightness = SKRuntimeEffect.CreateBlender("""
        uniform float2 side;
        uniform float2 end;
        half4 main(half4 src, half4 dst) {
            if (dst.a <= 0.0) return half4(0.0);
            float3 c = float3(toLinearSrgb(dst.rgb / dst.a));
            float3 lmsRaw = float3(
                dot(float3(0.4122214708, 0.5363325363, 0.0514459929), c),
                dot(float3(0.2119034982, 0.6806995451, 0.1073969566), c),
                dot(float3(0.0883024619, 0.2817188376, 0.6299787005), c));
            float3 lms = sign(lmsRaw) * pow(abs(lmsRaw), float3(1.0 / 3.0));
            float L = dot(float3(0.2104542553, 0.7936177850, -0.0040720468), lms);
            if (L <= 0.0) return half4(0.0, 0.0, 0.0, dst.a);
            float2 curve = mix(side, end, float(src.r));
            float gain = curve.x * pow(L, curve.y - 1.0);
            return half4(fromLinearSrgb(half3(c * (gain * gain * gain))) * dst.a, dst.a);
        }
        """, out _);

    internal static Unit Drawn(SKCanvas canvas, PaintPass pass, LayoutNode node, PaintContext context, SKRect frame)
        => (from source in pass.Backdrop
            from placed in pass.Painting.Backed.Find(node.Path)
            where frame is { Width: > 0f, Height: > 0f }
            from backdrop in node.Style.Backdrop
            from shape in pass.Outlined(node, frame, 0f)
            select (source, placed, backdrop, shape)).Iter(held => {
                using SKShader? finished = pass.Finished(held.placed)
                    .Bind(drawn => Mapped(pass, drawn.Picture, drawn.Frame, held.source.Device, context.Device)).ValueUnsafe();
                if (finished is not null) {
                    using CanvasScope outlined = new(canvas);
                    held.shape.Clip(canvas, SKClipOperation.Intersect);
                    _ = Sampled(canvas, finished, None);
                    return;
                }

                SKPaint ground = pass.Cache.Solid(pass.Resources, node.Cascade.Colors.Ground.ToSKColorF().WithAlpha(1f), None);
                using SKShader? behind = held.backdrop is Backdrop.Solid
                    ? null
                    : held.source.Image.Bind(image => Mapped(pass, image, held.source.Frame, held.source.Device, context.Device)).ValueUnsafe();
                if (behind is null) {
                    held.shape.Draw(canvas, ground);
                    return;
                }

                using CanvasScope clipped = new(canvas);
                held.shape.Clip(canvas, SKClipOperation.Intersect);
                if (!FullyCovered(held.source.Frame, held.source.Device, context.Device, frame)) {
                    pass.Cache.Enter(canvas, frame, paint: null, filtered: false);
                    canvas.DrawPaint(ground);
                    SKMatrix coverage = held.source.Device;
                    SKMatrix44 current = canvas.TotalMatrix44;
                    canvas.SetMatrix(in coverage);
                    canvas.ClipRect(held.source.Frame, antialias: true);
                    canvas.SetMatrix(in current);
                    pass.Cache.Enter(canvas, frame, PaintCache.SourcePaint, filtered: false);
                }

                if (canvas.IsClipEmpty)
                    return;

                FillContext fill = new(pass, node, context, frame, 0);
                _ = held.backdrop switch {
                    Backdrop.Blur blur => Sampled(canvas, behind, Filtered(fill, blur, None)),
                    Backdrop.Glass glass => Glazed(canvas, fill, held.shape, behind, glass),
                    Backdrop.Solid => unit,
                };
            });

    private static bool FullyCovered(SKRect coverage, SKMatrix pane, SKMatrix node, SKRect local)
        => !coverage.IsEmpty && pane.TryInvert(out SKMatrix invPane)
            && invPane.PreConcat(node) is { Persp0: 0f, Persp1: 0f, Persp2: 1f } map
            && map.MapRect(local) is { Width: > 0f, Height: > 0f } mapped
            && coverage.Contains(mapped);

    private static Option<SKShader> Mapped(PaintPass pass, SKImage image, SKRect frame, SKMatrix pane, SKMatrix node) {
        if (image is not { Width: > 0, Height: > 0 } || !PaintCache.Finite(frame) || !ImageRules.FinitePositive(frame.Size)
            || !node.TryInvert(out SKMatrix inverse))
            return None;

        SKRect pixels = image.Info.Rect;
        SKMatrix toDevice = pane.PreConcat(ImageFit.Mapping(pixels, frame));
        (SKImage prepared, _, SKSamplingOptions sampling) = pass.Cache.PrepareImage(pass.Resources, image, pixels, toDevice, ImageRendering.Auto);
        return Optional(prepared.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, sampling, inverse.PreConcat(toDevice)));
    }

    private static Option<SKImageFilter> Filtered(FillContext fill, Backdrop backdrop, Option<Paint.Image> slope) {
        Seq<Filter> filters = backdrop switch {
            Backdrop.Blur blur => Filter.Css.Validated(FilterFunction.Blur, fill.Layout.Cascade.Theme.Points(blur.Radius))
                .Map(static Filter (css) => css).ToOption().ToSeq() + blur.Effects,
            Backdrop.Glass glass => glass.Effects + (from sheet in glass.Sheet
                                                     from map in slope
                                                     let bend = sheet.Bend(fill.Layout.Corners.Largest)
                                                     where bend > 0f
                                                     select (Filter)new Filter.Displace(map, 2f * bend)).ToSeq(),
            Backdrop.Solid => [],
        };
        PaintInputs inputs = PaintInputs.Of(filters.Map(static filter => filter.Inputs));
        return fill.Pass.Cache.BackdropFilters.GetOrAdd(fill.Pass.Resources, (fill.Key(inputs), backdrop, slope.Map(static map => map.Source.UniqueId)),
            () => Filter.Chained(filters, fill.Target, Filter.ExpandInput(filters, fill.Frame), SKShaderTileMode.Clamp));
    }

    private static Unit Glazed(SKCanvas canvas, FillContext held, Outline shape, SKShader behind, Backdrop.Glass glass) {
        float scale = PaintCache.Scales(held.Context.Device, held.Frame).Maximum;
        float corner = held.Layout.Corners.Largest;
        float sigma = float.Max(1f, glass.Sheet.Map(sheet => sheet.Rim(corner)).IfNone(corner)) / FilterFunction.Blur.Reach;
        float density = float.Min(PaintCache.Tier(scale), Detail / sigma);
        Option<Paint.Image> slope = density > 0f
            ? held.Pass.Cache.Slopes.GetOrAdd(held.Pass.Resources, (OutlineKey.Of(held.Layout.Style.Shape, held.Layout, held.Frame, 0f), density, sigma), () => Sloped(held, shape, sigma, density))
            : None;
        _ = Sampled(canvas, behind, Filtered(held, glass, slope));
        _ = glass.Sheet.Bind(static sheet => sheet.Tint).Bind(held.Color)
            .Iter(tint => canvas.DrawPaint(held.Pass.Cache.Solid(held.Pass.Resources, tint, Some(s_multiply))));
        _ = (from sheet in glass.Sheet from map in slope from normals in map.Shader(held.Target) select (Sheet: sheet, Normals: normals))
            .Iter(lit => lit.Normals.Using(normals => lit.Sheet.Lamps.Iter(lamp => Lit(canvas, held.Frame, lamp, lit.Sheet.Slope(corner), normals))));
        bool dark = held.Layout.Cascade.Theme.Dark;
        return slope.Filter(_ => glass.Sheet.ForAll(static sheet => sheet.Mirrors)).Bind(map => held.Pass.Cache.GlassRims.GetOrAdd(held.Pass.Resources, (glass.Style, dark, map.Source.UniqueId, held.Frame),
            () => Rim(glass.Style, dark, map, held.Target))).Iter(paint => {
                using CanvasScope clipped = new(canvas);
                held.Pass.Outlined(held.Layout, held.Frame, -1f / scale).Iter(inset => inset.Clip(canvas, SKClipOperation.Difference));
                canvas.DrawPaint(paint);
            });
    }

    private static void Lit(SKCanvas canvas, SKRect frame, Lamp lamp, float steepness, SKShader normals) {
        float spread = float.Max(MinimumSpread, lamp.Reach / float.Max(1f, lamp.Height));
        using SKRuntimeEffectUniforms uniforms = new(s_lamp) {
            ["lamp"] = new SKPoint3(float.Lerp(frame.Left, frame.Right, (float)lamp.At.X), float.Lerp(frame.Top, frame.Bottom, (float)lamp.At.Y), lamp.Height),
            [nameof(steepness)] = steepness,
            ["gloss"] = 2f / (spread * spread),
            ["tone"] = lamp.Color.ToSKColorF().WithAlpha(float.Min(1f, lamp.Strength)),
        };
        using SKRuntimeEffectChildren children = new(s_lamp) { ["slope"] = normals };
        using SKShader shader = s_lamp.ToShader(uniforms, children);
        using SKPaint paint = new() { Shader = shader, BlendMode = SKBlendMode.Screen };
        canvas.DrawPaint(paint);
    }

    private static Unit Sampled(SKCanvas canvas, SKShader behind, Option<SKImageFilter> filter) {
        using SKImageFilter? composed = filter.Bind(filtered => {
            using SKImageFilter? source = SKImageFilter.CreateShader(behind);
            return source is null ? None : Optional(SKImageFilter.CreateCompose(filtered, source));
        }).ValueUnsafe();
        using SKPaint paint = new() { Shader = composed is null ? behind : null, ImageFilter = composed };
        canvas.DrawPaint(paint);
        return unit;
    }

    private static Option<SKPaint> Rim(GlassStyle style, bool dark, Paint.Image map, PaintTarget target)
        => map.Shader(target).Map(slope => slope.Using(lit => {
            (Vector2 side, Vector2 end) = dark ? style.Dark : style.Light;
            using SKRuntimeEffectUniforms plain = new(s_rim);
            using SKRuntimeEffectChildren children = new(s_rim) { ["slope"] = lit };
            using SKShader rim = s_rim.ToShader(plain, children);
            using SKRuntimeEffectUniforms curves = new(s_lightness) { ["side"] = (SKPoint)side, ["end"] = (SKPoint)end };
            using SKBlender lightness = s_lightness.ToBlender(curves);
            return new SKPaint { IsAntialias = true, Shader = rim, Blender = lightness };
        }));

    private static Option<Paint.Image> Sloped(FillContext held, Outline shape, float sigma, float density) {
        float margin = sigma + 2f / density;
        SKSize size = new(held.Frame.Width + 2f * margin, held.Frame.Height + 2f * margin);
        return held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
            using SKImageFilter blur = SKImageFilter.CreateBlur(sigma, sigma);
            using SKPaint covered = new() { IsAntialias = true, ImageFilter = blur };
            canvas.Translate(margin, margin);
            shape.Draw(canvas, covered);
        }, raw: true)
            .Bind(coverage => coverage.Using(source => held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
                using SKShader sampled = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, s_linear, SKMatrix.CreateScale(1f / density, 1f / density));
                using SKRuntimeEffectUniforms uniforms = new(s_slope) { ["reach"] = sigma * Spread, ["steepest"] = s_steepest };
                using SKRuntimeEffectChildren children = new(s_slope) { ["coverage"] = sampled };
                using SKShader shader = s_slope.ToShader(uniforms, children);
                using SKPaint paint = new() { Shader = shader };
                canvas.DrawRect(SKRect.Create(size), paint);
            }, raw: true)))
            .Map(map => new Paint.Image(map) { RawSamples = true, Transform = Matrix3x2.CreateScale(1f / density) * Matrix3x2.CreateTranslation(-margin, -margin) });
    }
}
