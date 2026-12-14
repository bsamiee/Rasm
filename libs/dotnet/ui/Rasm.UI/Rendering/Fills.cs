using System.Numerics;
using MathNet.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FillKey(LayoutNode Layout, int Index, HashMap<Interaction, float> StateLayers, SKRect Frame, float Scale, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(Painter.Pass Pass, LayoutNode Layout, Context Context, SKRect Frame, int Index) {
    internal Option<SKBlender> Blend { get; init; }

    internal Option<SKColorF> Color(ColorValue value) => Context.Color(value, Layout, Layout.Style.Cascaded.StateLayers);

    internal FillKey Key(float scale, PaintInputs inputs)
        => new(Layout, Index, Context.StateLayers, Frame, scale, inputs.Timed || inputs.Arts.Exists(art => Pass.Cache.Art(Layout, art).Exists(static media => media.Animated)) ? Pass.Clock : 0f,
            inputs.Pointing ? Pass.PointerAt(Layout) : None);

    internal PaintTarget Target
        => new(Frame, Color, metric => Layout.Style.Metrics[metric], glyph => Pass.Cache.Art(Layout, glyph).Bind(static media => media.Still)) {
            Corners = Layout.Corners, Clock = Pass.Clock, Pointer = Pass.PointerAt(Layout),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fills {

    // --- [FILLS]

    internal static Option<Action<SKCanvas>> Fill(FillContext held, Material material, Outline shape)
        => material.SwitchPartially(
            (Held: held, Shape: shape),
            @default: static (state, material) => state.Held.Pass.Cache.Brushes.GetOrAdd(
                    state.Held.Key(material is Material.Drawn { Inputs: { Timed: false, Pointing: false } } ? state.Held.Context.Scale : 0f, material.Inputs),
                    () => Brush(state.Held, material))
                .Map(paint => material.SwitchPartially<(Outline Shape, SKPaint Paint, SKRect Frame), Action<SKCanvas>>(
                    (state.Shape, paint, state.Held.Frame),
                    @default: static (draw, _) => canvas => draw.Shape.Draw(canvas, draw.Paint),
                    hatch: static (draw, _) => Clipped(draw.Shape, canvas => draw.Shape.Draw(canvas, draw.Paint)),
                    skin: static (draw, skin) => Clipped(draw.Shape, canvas => canvas.DrawImageNinePatch(skin.Source, skin.Center, draw.Frame, SKFilterMode.Linear, draw.Paint)))),
            solid: static (state, solid) => state.Held.Color(solid.Color).Map<Action<SKCanvas>>(color => canvas => state.Shape.Draw(canvas, state.Held.Pass.Cache.Solid(color, state.Held.Blend))),
            glass: static (state, glass) => Some<Action<SKCanvas>>(canvas => Glass(canvas, state.Held, glass, state.Shape)));

    private static Option<SKPaint> Brush(FillContext held, Material material)
        => material.SwitchPartially(
            held,
            @default: static (state, material) => material.Shader(state.Target).Map(shader => Shaded(state, material, shader)),
            drawn: static (state, drawn) => (drawn.Inputs.Timed || drawn.Inputs.Pointing
                    ? drawn.Shader(state.Target)
                    : drawn.Shader((state with { Frame = SKRect.Create(state.Frame.Size) }).Target).Bind(shader => state.Pass.Cache.Rastered(shader, state.Frame, state.Context.Scale)))
                .Map(shader => Shaded(state, drawn, shader)),
            hatch: static (state, hatch) => state.Color(hatch.Color).Map(color => hatch.Lined(color, state.Blend)),
            skin: static (state, _) => Some(new SKPaint { IsAntialias = true, Blender = state.Blend.ValueUnsafe() }));

    // --- [GLASS]

    private const float Spread = 0.5f;
    private const float Detail = 8f;
    private static readonly float s_steepest = (float)SpecialFunctions.Erf(Spread / double.Sqrt(2d));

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

    private static void Glass(SKCanvas canvas, FillContext held, Material.Glass glass, Outline shape) {
        Option<Material.Image> slope = held.Pass.Cache.Slopes.GetOrAdd((shape, held.Context.Scale), () => Sloped(held, shape));
        slope.Bind(map => held.Pass.Cache.Brushes.GetOrAdd(held.Key(held.Context.Scale, default), () => map.Shader(held.Target).Map(shader => shader.Using(lit => Rimmed(held, glass, lit))))).Iter(paint => {
            using SKAutoCanvasRestore outside = new(canvas);
            shape.Clip(canvas, SKClipOperation.Difference);
            held.Pass.Outlined(held.Layout, held.Frame, Material.Glass.Band(held.Context.Scale)).Iter(band => band.Draw(canvas, paint));
        });
        Option<SKImageFilter> backdrop = held.Pass.Cache.Backdrops.GetOrAdd(held.Key(held.Context.Scale, glass.Inputs), () => Filter.Chained(
            glass.Backdrop + (from refraction in glass.Refraction from map in slope select (Filter)new Filter.Displace(map, refraction)).ToSeq(), held.Target, held.Frame));
        shape.Clip(canvas, SKClipOperation.Intersect);
        canvas.SaveLayer(new SKCanvasSaveLayerRec { Backdrop = backdrop.ValueUnsafe(), Flags = held.Pass.Cache.Precision });
    }

    private static Option<Material.Image> Sloped(FillContext held, Outline shape) {
        Vector4 radii = held.Layout.Corners.Clockwise;
        float sigma = float.Max(1f, float.Max(float.Max(radii.X, radii.Y), float.Max(radii.Z, radii.W))) / FilterFunction.Blur.Reach;
        float density = float.Min(held.Context.Scale, Detail / sigma);
        float margin = sigma + 2f / density;
        SKSize size = new(held.Frame.Width + 2f * margin, held.Frame.Height + 2f * margin);
        return held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
            using SKImageFilter blur = SKImageFilter.CreateBlur(sigma, sigma);
            using SKPaint covered = new() { IsAntialias = true, ImageFilter = blur };
            canvas.Translate(margin - held.Frame.Left, margin - held.Frame.Top);
            shape.Draw(canvas, covered);
        }).Bind(coverage => coverage.Using(source => held.Pass.Cache.Rasterized(size, density, SKColorType.RgbaF16, canvas => {
            using SKShader sampled = source.ToRawShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear), SKMatrix.CreateScale(1f / density, 1f / density));
            using SKRuntimeEffectUniforms uniforms = new(s_slope.Effect) { ["reach"] = sigma * Spread, ["steepest"] = s_steepest };
            using SKRuntimeEffectChildren children = new(s_slope.Effect) { ["coverage"] = sampled };
            using SKShader shader = s_slope.Effect.ToShader(uniforms, children);
            using SKPaint paint = new() { Shader = shader };
            canvas.DrawRect(SKRect.Create(size), paint);
        }))).Map(map => new Material.Image(map) { Transform = Matrix3x2.CreateScale(1f / density) * Matrix3x2.CreateTranslation(-margin, -margin) });
    }

    private static SKPaint Rimmed(FillContext held, Material.Glass glass, SKShader slope) {
        (SKPoint side, SKPoint end) = (glass.Clear, held.Layout.Style.States.Contains(StyleState.Dark)) switch {
            (false, false) => (new SKPoint(0.8266f, 1.2402f), new SKPoint(0.8822f, 1.1543f)),
            (false, true) => (new SKPoint(0.3867f, 0.4890f), new SKPoint(0.5761f, 0.7615f)),
            (true, false) => (new SKPoint(0.7731f, 1.3750f), new SKPoint(1f, 1f)),
            (true, true) => (new SKPoint(0.6434f, 1.1787f), new SKPoint(1f, 1f)),
        };
        using SKRuntimeEffectUniforms plain = new(s_rim.Effect);
        using SKRuntimeEffectChildren children = new(s_rim.Effect) { ["slope"] = slope };
        using SKShader shader = s_rim.Effect.ToShader(plain, children);
        using SKRuntimeEffectUniforms curves = new(s_lightness.Effect) { ["side"] = side, ["end"] = end };
        using SKBlender blender = s_lightness.Effect.ToBlender(curves);
        return new SKPaint { IsAntialias = true, Shader = shader, Blender = blender };
    }

    // --- [PAINTS]

    private static SKPaint Shaded(FillContext held, Material material, SKShader shader)
        => shader.Using(owned => new SKPaint { IsAntialias = true, Shader = owned, IsDither = material is Material.Gradient, Blender = held.Blend.ValueUnsafe() });

    private static Action<SKCanvas> Clipped(Outline shape, Action<SKCanvas> draw)
        => canvas => {
            using SKAutoCanvasRestore restore = new(canvas);
            shape.Clip(canvas, SKClipOperation.Intersect);
            draw(canvas);
        };
}
