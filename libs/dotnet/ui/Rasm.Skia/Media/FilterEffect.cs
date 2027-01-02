using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using UnitsNet;

namespace Rasm.Skia.Media;

// --- [VALUES] --------------------------------------------------------------------------

public static class Blenders {
    public static SKBlender Plus { get; } = SKBlender.CreateBlendMode(SKBlendMode.Plus);

    public static SKBlender PlusDarker { get; } = SKRuntimeEffect.BuildBlender("""
        half4 main(half4 src, half4 dst) {
            float a = clamp(float(src.a) + float(dst.a) - float(src.a) * float(dst.a), 0.0, 1.0);
            float3 rgb = max(float3(0.0), a - (float(dst.a) - float3(dst.rgb)) - (float(src.a) - float3(src.rgb)));
            return half4(half3(rgb), half(a));
        }
        """).Using(static builder => builder.Build());
}

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FilterFunction {
    private static readonly Matrix4x4 s_sepia = Rows(new(0.393f, 0.769f, 0.189f), new(0.349f, 0.686f, 0.168f), new(0.272f, 0.534f, 0.131f));
    private static readonly Matrix4x4 s_negative = Matrix4x4.CreateScale(-1f) with { Translation = Vector3.One };

    private static readonly SKRuntimeColorFilterBuilder s_affine = SKRuntimeEffect.BuildColorFilter("""
        uniform float4x4 affine;
        uniform int extended;
        uniform int perceptual;
        uniform colorFilter encode;
        uniform colorFilter decode;
        half4 main(half4 color) {
            if (color.a <= 0.0) return half4(0.0);
            if (perceptual != 0) color = encode.eval(half4(toLinearSrgb(color.rgb / color.a) * color.a, color.a));
            float4 made = affine * float4(color);
            half4 result = half4(extended != 0 ? made : float4(clamp(made.rgb, 0.0, made.a), made.a));
            return perceptual != 0 ? half4(fromLinearSrgb(decode.eval(result).rgb / result.a) * result.a, result.a) : result;
        }
        """);

    private static readonly SKRuntimeEffectChildren s_transfer = new(s_affine.Effect) {
        ["encode"] = SKColorFilter.CreateLinearToSrgbGamma(),
        ["decode"] = SkiaColors.ToLinear,
    };

    public static readonly FilterFunction Blur = new(3f, 0f, NonNegative, static (amount, input, _, tile) => amount is 0f ? input : SKImageFilter.CreateBlur(amount, amount, tile, input));
    public static readonly FilterFunction Grayscale = new(0f, 0f, NonNegative, Matrixed(static (amount, luma) => Toward(Rows(luma, luma, luma), amount)));
    public static readonly FilterFunction Saturate = new(0f, 1f, NonNegative, Matrixed(static (amount, luma) => Matrix4x4.Lerp(Rows(luma, luma, luma), Matrix4x4.Identity, amount)));
    public static readonly FilterFunction Brightness = new(0f, 1f, NonNegative, Matrixed(static (amount, _) => Matrix4x4.CreateScale(amount)));

    public static readonly FilterFunction Contrast = new(0f, 1f, NonNegative, Matrixed(static (amount, _)
        => Matrix4x4.CreateScale(amount) with { Translation = new Vector3((1f - amount) / 2f) }, perceptual: true));

    public static readonly FilterFunction HueRotate = new(0f, 0f, float.IsFinite, Matrixed(static (amount, luma) => {
        (float sin, float cos) = float.SinCosPi(amount % 360f / 180f);
        Vector3 red = Vector3.UnitZ - luma;
        Vector3 blue = luma - Vector3.UnitX;
        Vector3 green = -(luma.X * red + luma.Z * blue) / luma.Y;
        return (Matrix4x4.Lerp(Rows(luma, luma, luma), Matrix4x4.Identity, cos) + Rows(red, green, blue) * sin) with { M44 = 1f };
    }));

    public static readonly FilterFunction Invert = new(0f, 0f, NonNegative, Matrixed(static (amount, _) => Toward(s_negative, amount), perceptual: true));
    public static readonly FilterFunction Sepia = new(0f, 0f, NonNegative, Matrixed(static (amount, _) => Toward(s_sepia, amount), perceptual: true));

    public static readonly FilterFunction Opacity = new(0f, 1f, NonNegative, static (amount, input, _, _)
        => Applied(Matrix4x4.Identity * float.Min(amount, 1f), input, extended: true));

    internal float Reach { get; }
    internal float Neutral { get; }

    [UseDelegateFromConstructor]
    internal partial bool Accepts(float amount);

    [UseDelegateFromConstructor]
    internal partial SKImageFilter? Built(float amount, SKImageFilter? input, ColorBoundary boundary, SKShaderTileMode tile);

    private static bool NonNegative(float amount) => amount is >= 0f and < float.PositiveInfinity;
    private static Matrix4x4 Rows(Vector3 red, Vector3 green, Vector3 blue) => new(red.X, green.X, blue.X, 0f, red.Y, green.Y, blue.Y, 0f, red.Z, green.Z, blue.Z, 0f, 0f, 0f, 0f, 1f);
    private static Matrix4x4 Toward(Matrix4x4 full, float amount) => Matrix4x4.Lerp(Matrix4x4.Identity, full, float.Min(amount, 1f));

    private static Func<float, SKImageFilter?, ColorBoundary, SKShaderTileMode, SKImageFilter?> Matrixed(Func<float, Vector3, Matrix4x4> affine, bool perceptual = false)
        => (amount, input, boundary, _) => Applied(affine(amount, boundary.Luma), input, boundary.PreservesExtendedRange, perceptual && !boundary.Destination.IsSrgb);

    private static SKImageFilter? Applied(Matrix4x4 affine, SKImageFilter? input, bool extended, bool perceptual = false) {
        if (affine.IsIdentity)
            return input;

        using SKRuntimeEffectUniforms uniforms = new(s_affine.Effect) {
            [nameof(affine)] = MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in affine)),
            [nameof(extended)] = extended ? 1 : 0,
            [nameof(perceptual)] = perceptual ? 1 : 0,
        };
        using SKColorFilter color = s_affine.Effect.ToColorFilter(uniforms, s_transfer);
        return SKImageFilter.CreateColorFilter(color, input);
    }
}

public closed record FilterEffect {
    public sealed record Css : FilterEffect {
        public FilterFunction Function { get; }
        public float Amount { get; }

        private Css(FilterFunction function, float amount) => (Function, Amount) = (function, amount);

        [MethodShape]
        public static Fin<Css> Validated(FilterFunction function, float amount) => Fault.Unless(function.Accepts(amount), SkiaReason.Range, amount).Map(_ => new Css(function, amount));

        internal static Seq<FilterEffect> Chain(params Seq<(FilterFunction Function, float Amount)> steps)
            => steps.Filter(static step => step.Function.Accepts(step.Amount) && step.Amount.CompareTo(step.Function.Neutral) is not 0)
                .Map(static FilterEffect (step) => new Css(step.Function, step.Amount)).Strict();
    }

    public sealed record Displace(Paint Source, float Scale) : FilterEffect {
        public SKColorChannel Horizontal { get; init; } = SKColorChannel.R;
        public SKColorChannel Vertical { get; init; } = SKColorChannel.G;
    }

    public sealed record Lit(LightSource Source, ColorValue Color) : FilterEffect {
        public float SurfaceScale { get; init; } = 1f;
        public float Reflectance { get; init; } = 1f;
        public Option<float> Shininess { get; init; }

        internal SKImageFilter? White(SKImageFilter? input)
            => (Source, Shininess.ToNullable()) switch {
                (LightSource.Distant distant, null) => SKImageFilter.CreateDistantLitDiffuse(distant.Direction, SKColors.White, SurfaceScale, Reflectance, input),
                (LightSource.Distant distant, float shininess)
                    => SKImageFilter.CreateDistantLitSpecular(distant.Direction, SKColors.White, SurfaceScale, Reflectance, shininess, input),
                (LightSource.Point point, null) => SKImageFilter.CreatePointLitDiffuse(point.Position, SKColors.White, SurfaceScale, Reflectance, input),
                (LightSource.Point point, float shininess)
                    => SKImageFilter.CreatePointLitSpecular(point.Position, SKColors.White, SurfaceScale, Reflectance, shininess, input),
                (LightSource.Spot spot, null)
                    => SKImageFilter.CreateSpotLitDiffuse(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, SKColors.White, SurfaceScale, Reflectance, input),
                (LightSource.Spot spot, float shininess)
                    => SKImageFilter.CreateSpotLitSpecular(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, SKColors.White,
                        SurfaceScale, Reflectance, shininess, input),
            };
    }

    public sealed record Magnify(float Zoom, float Inset) : FilterEffect {
        public SKSamplingOptions Sampling { get; init; } = new(SKFilterMode.Linear);
    }

    public sealed record Morphology : FilterEffect {
        public float RadiusX { get; }
        public float RadiusY { get; }
        public bool Erode { get; }

        private Morphology(float radiusX, float radiusY, bool erode) => (RadiusX, RadiusY, Erode) = (radiusX, radiusY, erode);

        [MethodShape]
        public static Fin<Morphology> Validated(float radiusX, float radiusY, bool erode = false)
            => Fault.Unless(radiusX is >= 0f and < float.PositiveInfinity && radiusY is >= 0f and < float.PositiveInfinity, SkiaReason.Range, (radiusX, radiusY))
                .Map(_ => new Morphology(radiusX, radiusY, erode));
    }

    public sealed record Convolve : FilterEffect {
        public SKSizeI Size { get; }
        public Seq<float> Kernel { get; }
        public float Gain { get; }
        public float Bias { get; }
        public SKPointI Anchor { get; }
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<SKRect> Region { get; init; }
        public bool ConvolveAlpha { get; init; }

        private Convolve(SKSizeI size, Seq<float> kernel, float gain, float bias, SKPointI anchor) => (Size, Kernel, Gain, Bias, Anchor) = (size, kernel, gain, bias, anchor);

        [MethodShape]
        public static Fin<Convolve> Validated(SKSizeI size, Seq<float> kernel, float gain, float bias, Option<SKPointI> anchor = default) {
            Seq<float> weights = kernel.Strict();
            SKPointI pivot = anchor.IfNone(new SKPointI(size.Width / 2, size.Height / 2));
            return Fault.Unless(size is { Width: > 0, Height: > 0 } && weights.Count == Math.BigMul(size.Width, size.Height)
                    && float.IsFinite(gain) && float.IsFinite(bias) && weights.ForAll(float.IsFinite), SkiaReason.Range, (size, weights.Count, gain, bias))
                .Bind(_ => Optional(SKImageFilter.CreateMatrixConvolution(size, weights.AsSpan(), gain, bias, pivot, SKShaderTileMode.Decal, convolveAlpha: false))
                    .ToFin(Fault.Of(SkiaReason.Range, (size, pivot))))
                .Map(accepted => accepted.Using(_ => new Convolve(size, weights, gain, bias, pivot)));
        }
    }

    public sealed record Runtime : FilterEffect {
        internal RuntimeEffect<SKColorFilter> Program { get; }

        private Runtime(RuntimeEffect<SKColorFilter> program) => Program = program;

        [MethodShape]
        public static Fin<Runtime> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, LengthProperty> lengths = default,
            HashMap<string, Paint> children = default, HashMap<string, Func<SKRuntimeEffectUniform>> uniforms = default,
            HashMap<string, SKRuntimeEffectChild> nativeChildren = default)
            => RuntimeEffect<SKColorFilter>.Validated(SKRuntimeEffect.CreateColorFilter, static (program, values, effects, _) => program.ToColorFilter(values, effects),
                sksl, colors, lengths, children, uniforms, nativeChildren).Map(static program => new Runtime(program));
    }

    public sealed record ColorFilter(SKColorFilter Source) : FilterEffect;

    internal PaintInputs Inputs
        => this switch {
            Css { Function: var function } => new() { RequestsHeadroom = function != FilterFunction.Blur && function != FilterFunction.Opacity },
            Displace { Source.Inputs: var inputs } => inputs,
            Runtime { Program.Inputs: var inputs } => inputs,
            Lit or Magnify or Morphology or Convolve or ColorFilter => default,
        };

    private Vector4 InputReach
        => this switch {
            Css { Function.Reach: var reach, Amount: var amount } => new(reach * amount),
            Displace { Scale: var scale } when float.IsFinite(scale) => new(float.Abs(scale) / 2f),
            Lit => Vector4.One,
            Convolve { Size: var size, Anchor: var anchor } => new(anchor.X, anchor.Y, size.Width - anchor.X - 1, size.Height - anchor.Y - 1),
            Morphology { RadiusX: var rx, RadiusY: var ry } => new(rx, ry, rx, ry),
            Displace or Magnify or Runtime or ColorFilter => Vector4.Zero,
        };

    internal static SKRect Expand(Seq<FilterEffect> filters, SKRect source)
        => Expanded(source, filters.Fold(Vector4.Zero, static (reach, step) =>
            reach + (step is Morphology { Erode: true } ? Vector4.Zero : Vector4.Shuffle(step.InputReach, 2, 3, 0, 1))));

    internal static SKRect ExpandInput(Seq<FilterEffect> filters, SKRect output) => Expanded(output, filters.Fold(Vector4.Zero, static (reach, step) => reach + step.InputReach));

    internal static Option<SKImageFilter> Chained(Seq<FilterEffect> filters, PaintTarget target, SKRect region, SKShaderTileMode blurTile = SKShaderTileMode.Decal) {
        SKImageFilter? chain = filters.Fold((SKImageFilter?)null, (held, filter) => Applied(held, input => filter.Built(target, input, blurTile) ?? input));
        return Optional(chain).Bind(held => Optional(Applied(held, input => {
            using SKPaint paint = new() { ImageFilter = input };
            return paint.GetFastBounds(region, out _) ? input : SKImageFilter.CreateCrop(Expand(filters, region), SKShaderTileMode.Decal, input);
        })));

        static SKImageFilter? Applied(SKImageFilter? held, Func<SKImageFilter?, SKImageFilter?> apply) {
            SKImageFilter? result = null;
            try {
                return result = apply(held);
            } finally {
                if (!ReferenceEquals(held, result)) held?.Dispose();
            }
        }
    }

    private static SKRect Expanded(SKRect rect, Vector4 reach) => new(rect.Left - reach.X, rect.Top - reach.Y, rect.Right + reach.Z, rect.Bottom + reach.W);

    private SKImageFilter? Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
        => this switch {
            Css { Function: var function, Amount: var amount } => function.Built(amount, input, target.Boundary, blurTile),
            Displace { Source: var source, Scale: var scale, Horizontal: var horizontal, Vertical: var vertical } => source.Shader(target)
                .Bind(static map => Optional(map.Using(static held => SKImageFilter.CreateShader(held))))
                .Bind(map => Optional(map.Using(held => SKImageFilter.CreateDisplacementMapEffect(horizontal, vertical, scale, held, input)))).ValueUnsafe(),
            Lit lit => target.Resolve(lit.Color)
                .Bind(color => Optional(lit.White(input)).Map(white => white.Using(light => color.Tinting(mask: false).Using(tint => SKImageFilter.CreateColorFilter(tint, light))))).ValueUnsafe(),
            Magnify { Zoom: var zoom, Inset: var inset, Sampling: var sampling } => SKImageFilter.CreateMagnifier(target.Frame, zoom, inset, sampling, input),
            Morphology { Erode: true, RadiusX: var rx, RadiusY: var ry } => SKImageFilter.CreateErode(rx, ry, input),
            Morphology { RadiusX: var rx, RadiusY: var ry } => SKImageFilter.CreateDilate(rx, ry, input),
            Convolve { Tile: SKShaderTileMode.Decal, Region.IsNone: true } kernel
                => SKImageFilter.CreateMatrixConvolution(kernel.Size, kernel.Kernel.AsSpan(), kernel.Gain, kernel.Bias, kernel.Anchor, kernel.Tile, kernel.ConvolveAlpha, input),
            Convolve kernel => SKImageFilter.CreateMatrixConvolution(kernel.Size, kernel.Kernel.AsSpan(), kernel.Gain, kernel.Bias, kernel.Anchor, kernel.Tile,
                kernel.ConvolveAlpha, input, kernel.Region.IfNone(target.Frame)),
            Runtime { Program: var program } => program.Bound(target, SKMatrix.Identity).Map(color => color.Using(held => SKImageFilter.CreateColorFilter(held, input))).ValueUnsafe(),
            ColorFilter { Source: var source } => SKImageFilter.CreateColorFilter(source, input),
        };
}

public closed record LightSource {
    public sealed record Distant(Angle Azimuth, Angle Elevation) : LightSource {
        internal SKPoint3 Direction {
            get {
                (double sinAzimuth, double cosAzimuth) = double.SinCos(Azimuth.Radians);
                (double sinElevation, double cosElevation) = double.SinCos(Elevation.Radians);
                return new((float)(cosAzimuth * cosElevation), (float)(sinAzimuth * cosElevation), (float)sinElevation);
            }
        }
    }

    public sealed record Point(SKPoint3 Position) : LightSource;

    public sealed record Spot(SKPoint3 Position, SKPoint3 Target, float Falloff, Angle Cone) : LightSource;
}

public sealed record Shadow(ColorValue Color, float Blur) {
    public float Blur { get; init => field = Sigma(value); } = Sigma(Blur);
    public float X { get; init => field = Finite(value); }
    public float Y { get; init => field = Finite(value); }
    public float Spread { get; init => field = Finite(value); }
    public bool Inside { get; init; }

    internal float Growth => Inside ? -Spread : Spread;
    internal float Reach => float.Max(float.Abs(X), float.Abs(Y)) + FilterFunction.Blur.Reach * Blur + (Inside ? float.Abs(Spread) : Spread);

    public static float Outset(Seq<Shadow> shadows) => shadows.Filter(static shadow => !shadow.Inside).Map(static shadow => shadow.Reach).Max(0f);

    internal SKImageFilter Filtered(SKColorF color) {
        using SKImageFilter? shaped = Growth switch {
            > 0f and var by => SKImageFilter.CreateDilate(by, by),
            < 0f and var by => SKImageFilter.CreateErode(-by, -by),
            _ => null,
        };
        using SKImageFilter moved = SKImageFilter.CreateOffset(X, Y, shaped);
        using SKImageFilter blurred = SKImageFilter.CreateBlur(Blur, Blur, moved);
        using SKImageFilter? hollowed = Inside ? SKImageFilter.CreateBlendMode(SKBlendMode.DstOut, background: null, foreground: blurred) : null;
        using SKColorFilter tint = color.Tinting();
        return SKImageFilter.CreateColorFilter(tint, hollowed ?? blurred);
    }

    private static float Sigma(float blur) => blur is > 0f and < float.PositiveInfinity ? blur : 0f;
    private static float Finite(float value) => float.IsFinite(value) ? value : 0f;
}
