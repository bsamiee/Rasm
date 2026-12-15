using System.Numerics;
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
    internal float Steepest => (float)SpecialFunctions.Erf(Spread / double.Sqrt(2d));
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

    // --- [BACKDROPS]

    internal static Unit Drawn(SKCanvas canvas, PaintCache cache, Composition composition, Painting painting, SKRect pane, float scale)
        => Backed(painting).Iter(held => Backdropped(canvas, cache, composition, held.Node, held.Frame, SKRect.Create(-pane.Left - held.Frame.Left, -pane.Top - held.Frame.Top,
            composition.Size.Width, composition.Size.Height), scale));

    private static Seq<(LayoutNode Node, SKRect Frame)> Backed(Painting painting)
        => toSeq(SuperEnumerable.TraverseDepthFirst((Node: painting.Root, Origin: SKPoint.Empty), held =>
                held.Node.Children.Map(child => (Node: child, Origin: held.Origin + held.Node.Frame.Location + painting.Shifts.Find(child.Path).IfNone(SKPoint.Empty)))))
            .Filter(held => painting.Backed.Contains(held.Node.Path))
            .Map(static held => (held.Node, SKRect.Create(held.Origin + held.Node.Frame.Location, held.Node.Frame.Size)))
            .Strict();

    private static Unit Backdropped(SKCanvas canvas, PaintCache cache, Composition composition, LayoutNode node, SKRect at, SKRect under, float scale) {
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(at.Location);
        return Outline.Of(cache.Outlines, node, SKRect.Create(at.Size), 0f).ToOption().Iter(shape => (node.Style.Backdrop.IfNone(() => new Backdrop.Solid()), composition.Behind) switch {
            (Backdrop.Blur blur, { IsSome: true } behind) => behind.Iter(image => Blurred(canvas, node, shape, image, under, blur)),
            (Backdrop.Glass glass, { IsSome: true } behind) => behind.Iter(image => Glazed(canvas, cache, node, shape, image, under, glass, scale)),
            (Backdrop.Solid or Backdrop.Blur or Backdrop.Glass, _) => Grounded(canvas, cache, node, shape),
        });
    }

    private static Unit Grounded(SKCanvas canvas, PaintCache cache, LayoutNode node, Outline shape) {
        shape.Draw(canvas, cache.Solid(node.Cascade.Colors.Ground.ToSKColorF().WithAlpha(1f), None));
        return unit;
    }

    private static Unit Blurred(SKCanvas canvas, LayoutNode node, Outline shape, SKImage behind, SKRect under, Backdrop.Blur blur) {
        using SKImageFilter blurred = FilterFunction.Blur.Built(node.Cascade.Theme[new Length.Gaps(blur.Radius)], input: null);
        using SKImageFilter saturated = FilterFunction.Saturate.Built((float)blur.Saturation, blurred);
        Option<SKImageFilter> filtered = Filter.Chained(blur.Filters, Probed(under), under).Map(outer => outer.Using(owned => SKImageFilter.CreateCompose(owned, saturated)));
        using SKPaint sampled = new() { ImageFilter = filtered.IfNone(saturated) };
        using SKAutoCanvasRestore clipped = new(canvas);
        shape.Clip(canvas, SKClipOperation.Intersect);
        canvas.DrawImage(behind, under, new SKSamplingOptions(SKFilterMode.Linear), sampled);
        return filtered.Iter(static owned => owned.Dispose());
    }

    private static Unit Glazed(SKCanvas canvas, PaintCache cache, LayoutNode node, Outline shape, SKImage behind, SKRect under, Backdrop.Glass glass, float scale) {
        GlassOptics optics = GlassOptics.Of(glass.Style, node.Cascade.Theme.Dark);
        SKRect local = SKRect.Create(node.Frame.Size);
        Option<Material.Image> slope = cache.Slopes.GetOrAdd((shape, scale), () => Sloped(cache, node, shape, local, scale, optics));
        Refracted(canvas, shape, behind, under, Filter.Chained(glass.Filters + (from refraction in glass.Refraction from map in slope select (Filter)new Filter.Displace(map, refraction)).ToSeq(),
            Probed(local), local));
        return slope.Bind(map => map.Shader(Probed(local))).Iter(lit => Outline.Of(cache.Outlines, node, local, 1f / scale).ToOption()
            .Iter(band => Rimmed(canvas, shape, band, behind, under, lit.Using(owned => Lit(optics, owned)))));
    }

    private static Unit Refracted(SKCanvas canvas, Outline shape, SKImage behind, SKRect under, Option<SKImageFilter> refraction) {
        using SKPaint sampled = new() { ImageFilter = refraction.ValueUnsafe() };
        using SKAutoCanvasRestore clipped = new(canvas);
        shape.Clip(canvas, SKClipOperation.Intersect);
        canvas.DrawImage(behind, under, new SKSamplingOptions(SKFilterMode.Linear), sampled);
        return refraction.Iter(static owned => owned.Dispose());
    }

    private static Unit Rimmed(SKCanvas canvas, Outline shape, Outline band, SKImage behind, SKRect under, SKPaint rim) {
        using SKPaint owned = rim;
        using SKAutoCanvasRestore clipped = new(canvas);
        band.Clip(canvas, SKClipOperation.Intersect);
        shape.Clip(canvas, SKClipOperation.Difference);
        canvas.DrawImage(behind, under, new SKSamplingOptions(SKFilterMode.Linear));
        band.Draw(canvas, owned);
        return unit;
    }

    private static PaintTarget Probed(SKRect frame) => PaintTarget.s_probe with { Frame = frame };

    private static Option<Material.Image> Sloped(PaintCache cache, LayoutNode node, Outline shape, SKRect frame, float scale, GlassOptics optics) {
        Vector4 radii = node.Corners.Clockwise;
        float sigma = float.Max(1f, float.Max(float.Max(radii.X, radii.Y), float.Max(radii.Z, radii.W))) / FilterFunction.Blur.Reach;
        float density = float.Min(scale, optics.Detail / sigma);
        float margin = sigma + 2f / density;
        SKSize size = new(frame.Width + 2f * margin, frame.Height + 2f * margin);
        return cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => Covered(canvas, shape, frame, sigma, margin))
            .Bind(coverage => coverage.Using(source => cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => Slanted(canvas, source, size, density, sigma, optics))))
            .Map(map => new Material.Image(map) { Transform = Matrix3x2.CreateScale(1f / density) * Matrix3x2.CreateTranslation(-margin, -margin) });
    }

    private static void Covered(SKCanvas canvas, Outline shape, SKRect frame, float sigma, float margin) {
        using SKImageFilter blur = SKImageFilter.CreateBlur(sigma, sigma);
        using SKPaint covered = new() { IsAntialias = true, ImageFilter = blur };
        canvas.Translate(margin - frame.Left, margin - frame.Top);
        shape.Draw(canvas, covered);
    }

    private static void Slanted(SKCanvas canvas, SKImage source, SKSize size, float density, float sigma, GlassOptics optics) {
        using SKShader sampled = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear), SKMatrix.CreateScale(1f / density, 1f / density));
        using SKRuntimeEffectUniforms uniforms = new(s_slope.Effect) { ["reach"] = sigma * optics.Spread, ["steepest"] = optics.Steepest };
        using SKRuntimeEffectChildren children = new(s_slope.Effect) { ["coverage"] = sampled };
        using SKShader shader = s_slope.Effect.ToShader(uniforms, children);
        using SKPaint paint = new() { Shader = shader };
        canvas.DrawRect(SKRect.Create(size), paint);
    }

    private static SKPaint Lit(GlassOptics optics, SKShader slope) {
        using SKRuntimeEffectUniforms plain = new(s_rim.Effect);
        using SKRuntimeEffectChildren children = new(s_rim.Effect) { ["slope"] = slope };
        using SKShader shader = s_rim.Effect.ToShader(plain, children);
        using SKRuntimeEffectUniforms curves = new(s_lightness.Effect) { ["side"] = (SKPoint)optics.Side, ["end"] = (SKPoint)optics.End };
        using SKBlender blender = s_lightness.Effect.ToBlender(curves);
        return new SKPaint { IsAntialias = true, Shader = shader, Blender = blender };
    }
}
