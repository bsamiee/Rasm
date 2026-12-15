using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record GlassOptics(Vector2 Side, Vector2 End) {
    internal static GlassOptics Of(GlassStyle style, bool dark)
        => style.Switch(
            dark,
            regular: static shaded => shaded ? new GlassOptics(new(0.3867f, 0.4890f), new(0.5761f, 0.7615f)) : new GlassOptics(new(0.8266f, 1.2402f), new(0.8822f, 1.1543f)),
            clear: static shaded => shaded ? new GlassOptics(new(0.6434f, 1.1787f), Vector2.One) : new GlassOptics(new(0.7731f, 1.3750f), Vector2.One));

    internal float Spread { get; init; } = 0.5f;
    internal float Detail { get; init; } = 8f;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Backdrops {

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
            float3 lms = pow(max(float3(dot(float3(0.4122214708, 0.5363325363, 0.0514459929), c), dot(float3(0.2119034982, 0.6806995451, 0.1073969566), c), dot(float3(0.0883024619, 0.2817188376, 0.6299787005), c)), 0.0), float3(1.0 / 3.0));
            float3 lab = float3(dot(float3(0.2104542553, 0.7936177850, -0.0040720468), lms), dot(float3(1.9779984951, -2.4285922050, 0.4505937099), lms), dot(float3(0.0259040371, 0.7827717662, -0.8086757660), lms));
            float2 curve = mix(side, end, float(src.r));
            float lightness = curve.x * pow(max(lab.x, 0.0), curve.y);
            float3 shifted = float3(lightness, lab.yz * (lab.x > 0.0 ? lightness / lab.x : 0.0));
            float3 root = float3(dot(float3(1.0, 0.3963377774, 0.2158037573), shifted), dot(float3(1.0, -0.1055613458, -0.0638541728), shifted), dot(float3(1.0, -0.0894841775, -1.2914855480), shifted));
            float3 cone = root * root * root;
            float3 rgb = float3(dot(float3(4.0767416621, -3.3077115913, 0.2309699292), cone), dot(float3(-1.2684380046, 2.6097574011, -0.3413193965), cone), dot(float3(-0.0041960863, -0.7034186147, 1.7076147010), cone));
            return half4(fromLinearSrgb(half3(rgb)) * dst.a, dst.a);
        }
        """);

    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear);

    // --- [BACKDROPS]

    internal static Unit Drawn(SKCanvas canvas, PaintPass pass, Composition composition, SKRect pane, float scale)
        => toSeq(SuperEnumerable.TraverseDepthFirst((Node: pass.Painting.Root, Origin: SKPoint.Empty), held =>
                held.Node.Children.Map(child => (Node: child, Origin: held.Origin + held.Node.Frame.Location + pass.Painting.Shifts.Find(child.Path).IfNone(SKPoint.Empty)))))
            .Filter(held => pass.Painting.Backed.Contains(held.Node.Path))
            .Choose(static held => held.Node.Style.Backdrop.Map(backdrop => (held.Node, Backdrop: backdrop, At: held.Origin + held.Node.Frame.Location)))
            .Iter(held => Backdropped(canvas, pass, held.Node, held.Backdrop, held.At,
                SKRect.Create(new SKPoint(-pane.Left - held.At.X, -pane.Top - held.At.Y), composition.Size), composition.Behind, scale));

    private static Unit Backdropped(SKCanvas canvas, PaintPass pass, LayoutNode node, Backdrop backdrop, SKPoint at, SKRect under, Option<SKImage> behind, float scale) {
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(at);
        FillContext held = new(pass, node, new PaintContext(canvas.TotalMatrix), SKRect.Create(node.Frame.Size), 0);
        return pass.Outlined(node, held.Frame, 0f).Iter(shape => (backdrop, behind) switch {
            (Backdrop.Blur blur, { IsSome: true }) => behind.Iter(image => Sampled(canvas, shape, image, under, Filter.Chained(Frosted(node, blur), held.Target, held.Frame))),
            (Backdrop.Glass glass, { IsSome: true }) => behind.Iter(image => Glazed(canvas, held, shape, image, under, glass, scale)),
            (Backdrop.Solid or Backdrop.Blur or Backdrop.Glass, _) => fun(() => shape.Draw(canvas, pass.Cache.Solid(node.Cascade.Colors.Ground.ToSKColorF().WithAlpha(1f), None)))(),
        });
    }

    private static Seq<Filter> Frosted(LayoutNode node, Backdrop.Blur blur)
        => Seq((Function: FilterFunction.Blur, Amount: node.Cascade.Theme[new Length.Gaps(blur.Radius)]), (Function: FilterFunction.Saturate, Amount: (float)blur.Saturation))
            .Choose(static step => Filter.Css.Validated(step.Function, step.Amount).Map(static Filter (css) => css).ToOption()) + blur.Filters;

    private static Unit Glazed(SKCanvas canvas, FillContext held, Outline shape, SKImage behind, SKRect under, Backdrop.Glass glass, float scale) {
        GlassOptics optics = GlassOptics.Of(glass.Style, held.Layout.Cascade.Theme.Dark);
        Option<Material.Image> slope = held.Pass.Cache.Slopes.GetOrAdd((shape, scale), () => Sloped(held, shape, scale, optics));
        Sampled(canvas, shape, behind, under,
            Filter.Chained(glass.Filters + (from refraction in glass.Refraction from map in slope select (Filter)new Filter.Displace(map, refraction)).ToSeq(), held.Target, held.Frame));
        return (from map in slope
                from band in held.Pass.Outlined(held.Layout, held.Frame, 1f / scale)
                from lit in map.Shader(held.Target)
                select (Band: band, Lit: lit)).Iter(rim => Rimmed(canvas, shape, rim.Band, behind, under, optics, rim.Lit));
    }

    private static Unit Sampled(SKCanvas canvas, Outline shape, SKImage behind, SKRect under, Option<SKImageFilter> filter) {
        using SKPaint sampled = new() { ImageFilter = filter.ValueUnsafe() };
        using SKAutoCanvasRestore clipped = new(canvas);
        shape.Clip(canvas, SKClipOperation.Intersect);
        canvas.DrawImage(behind, under, s_linear, sampled);
        return filter.Iter(static owned => owned.Dispose());
    }

    private static Unit Rimmed(SKCanvas canvas, Outline shape, Outline band, SKImage behind, SKRect under, GlassOptics optics, SKShader slope) {
        using SKShader lit = slope;
        using SKRuntimeEffectUniforms plain = new(s_rim.Effect);
        using SKRuntimeEffectChildren children = new(s_rim.Effect) { ["slope"] = lit };
        using SKShader rim = s_rim.Effect.ToShader(plain, children);
        using SKRuntimeEffectUniforms curves = new(s_lightness.Effect) { ["side"] = (SKPoint)optics.Side, ["end"] = (SKPoint)optics.End };
        using SKBlender lightness = s_lightness.Effect.ToBlender(curves);
        using SKPaint rimmed = new() { IsAntialias = true, Shader = rim, Blender = lightness };
        using SKAutoCanvasRestore clipped = new(canvas);
        band.Clip(canvas, SKClipOperation.Intersect);
        shape.Clip(canvas, SKClipOperation.Difference);
        canvas.DrawImage(behind, under, s_linear);
        band.Draw(canvas, rimmed);
        return unit;
    }

    // --- [SLOPES]

    private static Option<Material.Image> Sloped(FillContext held, Outline shape, float scale, GlassOptics optics) {
        float sigma = float.Max(1f, TensorPrimitives.Max(held.Layout.Corners.Radii)) / FilterFunction.Blur.Reach;
        float density = float.Min(scale, optics.Detail / sigma);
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
                using SKRuntimeEffectUniforms uniforms = new(s_slope.Effect) {
                    ["reach"] = sigma * optics.Spread, ["steepest"] = (float)SpecialFunctions.Erf(optics.Spread / double.Sqrt(2d)),
                };
                using SKRuntimeEffectChildren children = new(s_slope.Effect) { ["coverage"] = sampled };
                using SKShader shader = s_slope.Effect.ToShader(uniforms, children);
                using SKPaint paint = new() { Shader = shader };
                canvas.DrawRect(SKRect.Create(size), paint);
            })))
            .Map(map => new Material.Image(map) { Transform = Matrix3x2.CreateScale(1f / density) * Matrix3x2.CreateTranslation(-margin, -margin) });
    }
}
