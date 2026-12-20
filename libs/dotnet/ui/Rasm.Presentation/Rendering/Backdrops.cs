using System.Numerics;
using MathNet.Numerics;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Backdrops {
    private const float Spread = 0.5f;
    private const float Detail = 8f;

    private static readonly float s_steepest = (float)SpecialFunctions.Erf(Spread / double.Sqrt(2d));

    // --- [SHADERS]

    private static readonly SKRuntimeShaderBuilder s_slope = SKRuntimeEffect.BuildShader("""
        uniform shader coverage;
        uniform float reach;
        uniform float steepest;
        half4 main(float2 p) {
            float2 rise = float2(
                coverage.eval(p + float2(reach, 0.0)).a - coverage.eval(p - float2(reach, 0.0)).a,
                coverage.eval(p + float2(0.0, reach)).a - coverage.eval(p - float2(0.0, reach)).a);
            return half4(half2(0.5 + (rise * 0.5 / steepest)), 0.5, 1.0);
        }
        """);

    private static readonly SKRuntimeShaderBuilder s_rim = SKRuntimeEffect.BuildShader("""
        uniform shader slope;
        half4 main(float2 p) {
            float2 rise = float2(slope.eval(p).rg) - 0.5;
            return half4(half(rise.y * rise.y / max(dot(rise, rise), 1e-6)), 0.0, 0.0, 1.0);
        }
        """);

    private static readonly SKRuntimeBlenderBuilder s_lightness = SKRuntimeEffect.BuildBlender("""
        uniform float2 side;
        uniform float2 end;
        half4 main(half4 src, half4 dst) {
            float3 c = float3(toLinearSrgb(dst.a > 0.0 ? dst.rgb / dst.a : half3(0.0)));
            float3 lmsRaw = float3(
                dot(float3(0.4122214708, 0.5363325363, 0.0514459929), c),
                dot(float3(0.2119034982, 0.6806995451, 0.1073969566), c),
                dot(float3(0.0883024619, 0.2817188376, 0.6299787005), c));
            float3 lms = sign(lmsRaw) * pow(abs(lmsRaw), float3(1.0 / 3.0));
            float3 lab = float3(
                dot(float3(0.2104542553, 0.7936177850, -0.0040720468), lms),
                dot(float3(1.9779984951, -2.4285922050, 0.4505937099), lms),
                dot(float3(0.0259040371, 0.7827717662, -0.8086757660), lms));
            float2 curve = mix(side, end, float(src.r));
            float lightness = curve.x * pow(max(lab.x, 0.0), curve.y);
            float3 shifted = float3(lightness, lab.yz * (lab.x > 0.0 ? lightness / lab.x : 0.0));
            float3 root = float3(
                dot(float3(1.0, 0.3963377774, 0.2158037573), shifted),
                dot(float3(1.0, -0.1055613458, -0.0638541728), shifted),
                dot(float3(1.0, -0.0894841775, -1.2914855480), shifted));
            float3 cone = root * root * root;
            float3 rgb = float3(
                dot(float3(4.0767416621, -3.3077115913, 0.2309699292), cone),
                dot(float3(-1.2684380046, 2.6097574011, -0.3413193965), cone),
                dot(float3(-0.0041960863, -0.7034186147, 1.7076147010), cone));
            return half4(fromLinearSrgb(half3(rgb)) * dst.a, dst.a);
        }
        """);

    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear);

    // --- [BACKDROPS]

    internal static Unit Drawn(SKCanvas canvas, PaintPass pass, LayoutNode node, PaintContext context, SKRect frame)
        => (from source in pass.Backdrop
            where pass.Painting.Backed.Contains(node.Path)
            from backdrop in node.Style.Backdrop
            from shape in pass.Outlined(node, frame, 0f)
            select (source, backdrop, shape)).Iter(held => {
                FillContext fill = new(pass, node, context, frame, 0);
                _ = held.backdrop switch {
                    Backdrop.Blur blur => Picture(sampled => Sampled(canvas, held.shape, sampled, Filtered(fill, blur, None))),
                    Backdrop.Glass glass => Picture(sampled => Glazed(canvas, fill, held.shape, sampled, glass, context.Scale)),
                    Backdrop.Solid => Grounded(),
                };

                Unit Grounded() => fun(() => held.shape.Draw(canvas, pass.Cache.Solid(node.Cascade.Colors.Ground.ToSKColorF().WithAlpha(1f), None)))();

                Unit Picture(Func<SKShader, Unit> paint) {
                    using SKShader? image = held.source.Image.Bind(source => Mapped(source, held.source.Frame, held.source.Device, context.Device)).ValueUnsafe();
                    return Optional(image).Match(Some: sampled => {
                        _ = Covered(SKClipOperation.Difference, Grounded);
                        return Covered(SKClipOperation.Intersect, () => paint(sampled));
                    }, None: Grounded);
                }

                Unit Covered(SKClipOperation operation, Func<Unit> draw) {
                    using SKAutoCanvasRestore clipped = new(canvas);
                    SKMatrix coverage = held.source.Device;
                    SKMatrix44 current = canvas.TotalMatrix44;
                    canvas.SetMatrix(in coverage);
                    canvas.ClipRect(held.source.Frame, operation);
                    canvas.SetMatrix(in current);
                    return canvas.IsClipEmpty ? unit : draw();
                }
            });

    private static Option<SKShader> Mapped(SKImage image, SKRect frame, SKMatrix pane, SKMatrix node)
        => frame is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity } && node.TryInvert(out SKMatrix inverse)
            ? Optional(image.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, s_linear, inverse.PreConcat(pane)
                .PreConcat(SKMatrix.CreateTranslation(frame.Left, frame.Top)).PreConcat(SKMatrix.CreateScale(frame.Width / image.Width, frame.Height / image.Height))))
            : None;

    private static Option<SKImageFilter> Filtered(FillContext fill, Backdrop backdrop, Option<Material.Image> slope)
        => fill.Pass.Cache.BackdropFilters.GetOrAdd((fill.Key(fill.Layout.Style.BackdropInputs), backdrop, slope), () => {
            Seq<Filter> filters = backdrop switch {
                Backdrop.Blur blur => Seq(
                    (Function: FilterFunction.Blur, Amount: fill.Layout.Cascade.Theme.Points(blur.Radius)),
                    (Function: FilterFunction.Saturate, Amount: (float)blur.Saturation))
                    .Choose(static step => Filter.Css.Validated(step.Function, step.Amount).Map(static Filter (css) => css).ToOption()) + blur.Filters,
                Backdrop.Glass glass => glass.Filters + (from refraction in glass.Refraction
                                                         from map in slope
                                                         select (Filter)new Filter.Displace(map, refraction)).ToSeq(),
                Backdrop.Solid => [],
            };
            SKRect expanded = Filter.ExpandInput(filters, fill.Frame);
            return Filter.Chained(filters, fill.Target, expanded, SKShaderTileMode.Clamp);
        });

    private static Unit Glazed(SKCanvas canvas, FillContext held, Outline shape, SKShader behind, Backdrop.Glass glass, float scale) {
        Option<Material.Image> slope = scale is > 0f and < float.PositiveInfinity
            ? held.Pass.Cache.Slopes.GetOrAdd((shape, scale), () => Sloped(held, shape, scale))
            : None;
        Sampled(canvas, shape, behind, Filtered(held, glass, slope));
        bool dark = held.Layout.Cascade.Theme.Dark;
        return slope.Bind(map => held.Pass.Cache.GlassRims.GetOrAdd((glass.Style, dark, map, held.Frame),
            () => Rim(glass.Style, dark, map, held.Target))).Iter(paint => {
                using SKAutoCanvasRestore clipped = new(canvas);
                shape.Clip(canvas, SKClipOperation.Intersect);
                held.Pass.Outlined(held.Layout, held.Frame, -1f / scale).Iter(inset => inset.Clip(canvas, SKClipOperation.Difference));
                canvas.DrawPaint(paint);
            });
    }

    private static Unit Sampled(SKCanvas canvas, Outline shape, SKShader behind, Option<SKImageFilter> filter)
        => filter.Match(Some: filtered => {
            using SKImageFilter source = SKImageFilter.CreateShader(behind);
            using SKImageFilter composed = SKImageFilter.CreateCompose(filtered, source);
            using SKPaint paint = new() { ImageFilter = composed };
            using SKAutoCanvasRestore clipped = new(canvas);
            shape.Clip(canvas, SKClipOperation.Intersect);
            canvas.DrawPaint(paint);
            return unit;
        }, None: () => {
            using SKPaint paint = new() { IsAntialias = true, Shader = behind };
            shape.Draw(canvas, paint);
            return unit;
        });

    private static Option<SKPaint> Rim(GlassStyle style, bool dark, Material.Image map, PaintTarget target)
        => map.Shader(target).Map(slope => slope.Using(lit => {
            (Vector2 side, Vector2 end) = style.Switch(
                dark,
                regular: static shaded => shaded ? (new Vector2(0.3867f, 0.4890f), new Vector2(0.5761f, 0.7615f)) : (new Vector2(0.8266f, 1.2402f), new Vector2(0.8822f, 1.1543f)),
                clear: static shaded => shaded ? (new Vector2(0.6434f, 1.1787f), Vector2.One) : (new Vector2(0.7731f, 1.3750f), Vector2.One));
            using SKRuntimeEffectUniforms plain = new(s_rim.Effect);
            using SKRuntimeEffectChildren children = new(s_rim.Effect) { ["slope"] = lit };
            using SKShader rim = s_rim.Effect.ToShader(plain, children);
            using SKRuntimeEffectUniforms curves = new(s_lightness.Effect) { ["side"] = (SKPoint)side, ["end"] = (SKPoint)end };
            using SKBlender lightness = s_lightness.Effect.ToBlender(curves);
            return new SKPaint { IsAntialias = true, Shader = rim, Blender = lightness };
        }));

    // --- [SLOPES]

    private static Option<Material.Image> Sloped(FillContext held, Outline shape, float scale) {
        float sigma = float.Max(1f, held.Layout.Corners.Largest) / FilterFunction.Blur.Reach;
        float density = float.Min(scale, Detail / sigma);
        float margin = sigma + 2f / density;
        SKSize size = new(held.Frame.Width + 2f * margin, held.Frame.Height + 2f * margin);
        return held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
            using SKImageFilter blur = SKImageFilter.CreateBlur(sigma, sigma);
            using SKPaint covered = new() { IsAntialias = true, ImageFilter = blur };
            canvas.Translate(margin, margin);
            shape.Draw(canvas, covered);
        })
            .Bind(coverage => coverage.Using(source => held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
                using SKShader sampled = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, s_linear, SKMatrix.CreateScale(1f / density, 1f / density));
                using SKRuntimeEffectUniforms uniforms = new(s_slope.Effect) { ["reach"] = sigma * Spread, ["steepest"] = s_steepest };
                using SKRuntimeEffectChildren children = new(s_slope.Effect) { ["coverage"] = sampled };
                using SKShader shader = s_slope.Effect.ToShader(uniforms, children);
                using SKPaint paint = new() { Shader = shader };
                canvas.DrawRect(SKRect.Create(size), paint);
            })))
            .Map(map => new Material.Image(map) { RawSamples = true, Transform = Matrix3x2.CreateScale(1f / density) * Matrix3x2.CreateTranslation(-margin, -margin) });
    }
}
