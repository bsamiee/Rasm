using System.Numerics;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Presentation.Media;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FilterFunction {
    internal static readonly Vector3 s_luma = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);
    private static readonly Matrix4x4 s_sepiaMatrix = Rows(new(0.393f, 0.769f, 0.189f), new(0.349f, 0.686f, 0.168f), new(0.272f, 0.534f, 0.131f));
    private static readonly Matrix4x4 s_midGray = Matrix4x4.CreateScale(0f) with { Translation = new Vector3(0.5f) };
    private static readonly Matrix4x4 s_negative = Matrix4x4.CreateScale(-1f) with { Translation = Vector3.One };

    public static readonly FilterFunction Blur = new(3f, NonNegative, static (amount, input, _, tile) => SKImageFilter.CreateBlur(amount, amount, tile, input));
    public static readonly FilterFunction Grayscale = new(0f, NonNegative, Matrixed(static (amount, luma) => Toward(Rows(luma, luma, luma), amount)));
    public static readonly FilterFunction Saturate = new(0f, NonNegative, Matrixed(static (amount, luma) => Matrix4x4.Lerp(Rows(luma, luma, luma), Matrix4x4.Identity, amount)));
    public static readonly FilterFunction Brightness = new(0f, NonNegative, Matrixed(static (amount, _) => Matrix4x4.CreateScale(amount)));
    public static readonly FilterFunction Contrast = new(0f, NonNegative, Matrixed(static (amount, _) => Matrix4x4.Lerp(s_midGray, Matrix4x4.Identity, amount)));
    public static readonly FilterFunction HueRotate = new(0f, float.IsFinite,
        Matrixed(static (amount, luma) => Matrix4x4.Lerp(Rows(luma, luma, luma), Matrix4x4.Identity, float.CosPi(amount / 180f))
            + Rows(
                new(-luma.X, -luma.Y, 1f - luma.Z),
                luma.Y > 1e-5f
                    ? new((luma.X * luma.X + luma.Z * (1f - luma.X)) / luma.Y, luma.X - luma.Z, -(luma.X * (1f - luma.Z) + luma.Z * luma.Z) / luma.Y)
                    : new(0.143f, 0.140f, -0.283f),
                new(luma.X - 1f, luma.Y, luma.Z)) * float.SinPi(amount / 180f)));
    public static readonly FilterFunction Invert = new(0f, NonNegative, Matrixed(static (amount, _) => Toward(s_negative, amount)));
    public static readonly FilterFunction Sepia = new(0f, NonNegative, Matrixed(static (amount, _) => Toward(s_sepiaMatrix, amount)));

    internal float Reach { get; }

    [UseDelegateFromConstructor]
    internal partial bool Accepts(float amount);

    [UseDelegateFromConstructor]
    internal partial SKImageFilter Built(float amount, SKImageFilter? input, Vector3 luma, SKShaderTileMode tile);

    private static bool NonNegative(float amount) => amount is >= 0f and < float.PositiveInfinity;

    private static Matrix4x4 Rows(Vector3 red, Vector3 green, Vector3 blue) => new(red.X, red.Y, red.Z, 0f, green.X, green.Y, green.Z, 0f, blue.X, blue.Y, blue.Z, 0f, 0f, 0f, 0f, 1f);

    private static Matrix4x4 Toward(Matrix4x4 full, float amount) => Matrix4x4.Lerp(full, Matrix4x4.Identity, 1f - float.Min(amount, 1f));

    private static Func<float, SKImageFilter?, Vector3, SKShaderTileMode, SKImageFilter> Matrixed(Func<float, Vector3, Matrix4x4> affine)
        => (amount, input, luma, _) => {
            Matrix4x4 rows = affine(amount, luma);
            ReadOnlySpan<float> matrix = [
                rows.M11, rows.M12, rows.M13, 0f, rows.M41,
                rows.M21, rows.M22, rows.M23, 0f, rows.M42,
                rows.M31, rows.M32, rows.M33, 0f, rows.M43,
                0f, 0f, 0f, 1f, 0f,
            ];
            return SKColorFilter.CreateColorMatrix(matrix).Using(color => SKImageFilter.CreateColorFilter(color, input));
        };
}

public closed record Filter {

    // --- [CHAINS]

    internal static float Outset(Seq<Filter> filters) => filters.Sum(static filter => filter.Reach);

    internal static (float X, float Y) Outset(Seq<Filter> filters, SKMatrix transform) {
        (float rx, float ry) = filters.Fold((X: 0f, Y: 0f), static (total, filter) => {
            (float left, float top, float right, float bottom) = filter.Dependency;
            return (total.X + float.Max(left, right), total.Y + float.Max(top, bottom));
        });
        float sx = float.Hypot(transform.ScaleX, transform.SkewY);
        float sy = float.Hypot(transform.SkewX, transform.ScaleY);
        return (rx * sx, ry * sy);
    }

    internal static SKRect Expand(Seq<Filter> filters, SKRect rect)
        => filters.IsEmpty ? rect : filters.Fold(rect, static (current, filter) => {
            (float left, float top, float right, float bottom) = filter.Dependency;
            return new(current.Left - left, current.Top - top, current.Right + right, current.Bottom + bottom);
        });

    internal static SKRect ExpandInput(Seq<Filter> filters, SKRect output)
        => filters.IsEmpty ? output : filters.Rev().Fold(output, static (current, filter) => {
            (float left, float top, float right, float bottom) = filter switch {
                Convolve { Size: var size, Anchor: var anchor } => (size.Width - anchor.X - 1, size.Height - anchor.Y - 1, anchor.X, anchor.Y),
                Css or Displace or Lit or Magnify or Effect or ColorFilter => (filter.Reach, filter.Reach, filter.Reach, filter.Reach),
            };
            return new(current.Left - left, current.Top - top, current.Right + right, current.Bottom + bottom);
        });

    internal float Reach
        => this switch {
            Css { Function.Reach: var reach, Amount: var amount } => reach * amount,
            Displace { Scale: var scale } => MathF.Abs(scale) / 2f,
            Lit => 1f,
            Convolve { Size: var size, Anchor: var anchor } => int.Max(
                int.Max(anchor.X, size.Width - anchor.X - 1), int.Max(anchor.Y, size.Height - anchor.Y - 1)),
            Magnify { Inset: var inset } => MathF.Abs(inset),
            Effect or ColorFilter => 0f,
        };

    private (float Left, float Top, float Right, float Bottom) Dependency
        => this switch {
            Convolve { Size: var size, Anchor: var anchor } => (anchor.X, anchor.Y, size.Width - anchor.X - 1, size.Height - anchor.Y - 1),
            Magnify => (0f, 0f, 0f, 0f),
            Css or Displace or Lit or Effect or ColorFilter => (Reach, Reach, Reach, Reach),
        };

    internal virtual PaintInputs Inputs => default;

    private protected abstract Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile);

    internal static Option<SKImageFilter> Chained(Seq<Filter> filters, PaintTarget target, SKRect region, SKShaderTileMode blurTile = SKShaderTileMode.Decal)
        => filters.Fold(Option<SKImageFilter>.None, (input, filter) => Appended(input, filter, target, blurTile))
            .Map(chained => {
                using SKPaint probe = new() { ImageFilter = chained };
                return probe.GetFastBounds(region, out _)
                    ? chained
                    : chained.Using(unbounded => SKImageFilter.CreateCrop(Expand(filters, region), blurTile, unbounded));
            });

    private static Option<SKImageFilter> Appended(Option<SKImageFilter> input, Filter filter, PaintTarget target, SKShaderTileMode tile) {
        try {
            return filter.Built(target, input.ValueUnsafe(), tile).Match(
                Some: next => {
                    input.Filter(previous => !ReferenceEquals(previous, next)).Iter(static previous => previous.Dispose());
                    return Some(next);
                },
                None: () => input);
        } catch {
            input.Iter(static previous => previous.Dispose());
            throw;
        }
    }

    // --- [CASES]

    public sealed record Css : Filter {
        private Css(FilterFunction function, float amount) => (Function, Amount) = (function, amount);

        public FilterFunction Function { get; }
        public float Amount { get; }

        [MethodShape]
        public static Fin<Css> Validated(FilterFunction function, float amount) => Fault.Unless(function.Accepts(amount), PresentationReason.Range, amount).Map(_ => new Css(function, amount));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => Function.Built(Amount, input, target.Boundary.Luma, blurTile);
    }

    public sealed record Displace(Material Source, float Scale) : Filter {
        public SKColorChannel Horizontal { get; init; } = SKColorChannel.R;
        public SKColorChannel Vertical { get; init; } = SKColorChannel.G;

        internal override PaintInputs Inputs => Source.Inputs;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => Source.Shader(target).Map(map => map.Using(static shader => SKImageFilter.CreateShader(shader))
                .Using(displacement => SKImageFilter.CreateDisplacementMapEffect(Horizontal, Vertical, Scale, displacement, input)));
    }

    public sealed record Lit(LightSource Source, Reflection Surface, ColorValue Color, float SurfaceScale) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => target.Resolve(Color).Map(resolved => {
                using SKImageFilter lit = (Source, Surface) switch {
                    (LightSource.Distant distant, Reflection.Diffuse diffuse)
                        => SKImageFilter.CreateDistantLitDiffuse(distant.Direction, SKColors.White, SurfaceScale, diffuse.Constant, input),
                    (LightSource.Distant distant, Reflection.Specular specular)
                        => SKImageFilter.CreateDistantLitSpecular(distant.Direction, SKColors.White, SurfaceScale, specular.Constant, specular.Shininess, input),
                    (LightSource.Point point, Reflection.Diffuse diffuse)
                        => SKImageFilter.CreatePointLitDiffuse(point.Position, SKColors.White, SurfaceScale, diffuse.Constant, input),
                    (LightSource.Point point, Reflection.Specular specular)
                        => SKImageFilter.CreatePointLitSpecular(point.Position, SKColors.White, SurfaceScale, specular.Constant, specular.Shininess, input),
                    (LightSource.Spot spot, Reflection.Diffuse diffuse)
                        => SKImageFilter.CreateSpotLitDiffuse(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, SKColors.White, SurfaceScale, diffuse.Constant, input),
                    (LightSource.Spot spot, Reflection.Specular specular)
                        => SKImageFilter.CreateSpotLitSpecular(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, SKColors.White,
                            SurfaceScale, specular.Constant, specular.Shininess, input),
                };
                using SKImageFilter tint = SkiaColors.TintFilter(resolved);
                return SKImageFilter.CreateBlendMode(SKBlendMode.Modulate, lit, tint);
            });
    }

    public sealed record Magnify(float Zoom, float Inset) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => SKImageFilter.CreateMagnifier(target.Frame, Zoom, Inset, new SKSamplingOptions(SKFilterMode.Linear), input);
    }

    public sealed record Convolve : Filter {
        private Convolve(SKSizeI size, Seq<float> kernel, float gain, float bias, SKPointI anchor)
            => (Size, Kernel, Gain, Bias, Anchor) = (size, kernel.Strict(), gain, bias, anchor);

        public SKSizeI Size { get; }
        public Seq<float> Kernel { get; }
        public float Gain { get; }
        public float Bias { get; }
        public SKPointI Anchor { get; }
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public bool ConvolveAlpha { get; init; }

        [MethodShape]
        public static Fin<Convolve> Validated(SKSizeI size, Seq<float> kernel, float gain, float bias, Option<SKPointI> anchor = default) {
            SKPointI pivot = anchor.IfNone(new SKPointI(size.Width / 2, size.Height / 2));
            return (Fault.Unless(size is { Width: > 0, Height: > 0 } && kernel.Count == Math.BigMul(size.Width, size.Height), PresentationReason.Range, (size, kernel.Count)),
                Fault.Unless(pivot.X >= 0 && pivot.X < size.Width && pivot.Y >= 0 && pivot.Y < size.Height, PresentationReason.Range, pivot),
                Fault.Unless(float.IsFinite(gain) && float.IsFinite(bias) && kernel.ForAll(float.IsFinite), PresentationReason.Range, (gain, bias)))
                .Apply((_, _, _) => new Convolve(size, kernel, gain, bias, pivot)).As();
        }

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => SKImageFilter.CreateMatrixConvolution(Size, Kernel.AsSpan(), Gain, Bias, Anchor, Tile, ConvolveAlpha, input);
    }

    public sealed record Effect : Filter {
        private readonly RuntimeEffect _effect;

        private Effect(RuntimeEffect effect) => _effect = effect;

        internal override PaintInputs Inputs => _effect.Inputs;

        [MethodShape]
        public static Fin<Effect> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default,
            HashMap<string, Material> children = default, HashMap<string, Func<SKRuntimeEffectUniform>> uniforms = default,
            HashMap<string, SKRuntimeEffectChild> nativeChildren = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateColorFilter, static (program, values, effects) => program.ToColorFilter(values, effects),
                sksl, colors, lengths, children, uniforms, nativeChildren).Map(static effect => new Effect(effect));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => _effect.Bound(target, SKMatrix.Identity, static (program, uniforms, children) => program.ToColorFilter(uniforms, children))
                .Map(filter => filter.Using(owned => SKImageFilter.CreateColorFilter(owned, input)));
    }

    public sealed record ColorFilter(SKColorFilter Source) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input, SKShaderTileMode blurTile)
            => SKImageFilter.CreateColorFilter(Source, input);
    }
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

public closed record Reflection {
    public sealed record Diffuse(float Constant) : Reflection;

    public sealed record Specular(float Constant, float Shininess) : Reflection;
}

public sealed record Shadow(ColorValue Color, float Blur) {
    private static readonly SKRuntimeColorFilterBuilder s_radialMorph = SKRuntimeEffect.BuildColorFilter("""
        uniform float low;
        uniform float high;
        half4 main(half4 c) {
            float a = smoothstep(low, high, float(c.a));
            return half4(0.0, 0.0, 0.0, half(a));
        }
        """);

    public float X { get; init; }
    public float Y { get; init; }
    public float Spread { get; init; }
    public bool Inside { get; init; }

    internal float Reach => MathF.Abs(float.MaxMagnitude(X, Y)) + FilterFunction.Blur.Reach * Blur + MathF.Abs(Spread);

    internal static float Outset(Seq<Shadow> shadows) => shadows.Filter(static shadow => !shadow.Inside).Map(static shadow => shadow.Reach).Max(0f);

    internal SKImageFilter Filtered(SKColorF color) {
        using SKImageFilter? shaped = (Inside ? -Spread : Spread) switch {
            0f => null,
            var spread => RadialSpread(spread),
        };
        using SKImageFilter moved = SKImageFilter.CreateOffset(X, Y, shaped);
        using SKImageFilter? blurred = Blur > 0f ? SKImageFilter.CreateBlur(Blur, Blur, SKShaderTileMode.Decal, moved) : null;
        SKImageFilter cast = blurred ?? moved;
        using SKImageFilter? hollowed = Inside ? SKImageFilter.CreateBlendMode(SKBlendMode.DstOut, background: null, foreground: cast) : null;
        using SKImageFilter tint = SkiaColors.TintFilter(color);
        return SKImageFilter.CreateBlendMode(SKBlendMode.SrcIn, hollowed ?? cast, tint);

        static SKImageFilter RadialSpread(float spread) {
            float sigma = float.Max(0.5f, MathF.Abs(spread) * 0.8f);
            float center = spread > 0f ? 0.11f : 0.89f;
            using SKImageFilter radial = SKImageFilter.CreateBlur(sigma, sigma, SKShaderTileMode.Decal);
            using SKRuntimeEffectUniforms uniforms = new(s_radialMorph.Effect) { ["low"] = center - 0.09f, ["high"] = center + 0.09f };
            using SKColorFilter threshold = s_radialMorph.Effect.ToColorFilter(uniforms);
            return SKImageFilter.CreateColorFilter(threshold, radial);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blenders {
    public static SKBlender Plus { get; } = SKBlender.CreateBlendMode(SKBlendMode.Plus);
    public static SKBlender PlusDarker { get; } = SKRuntimeEffect.BuildBlender("""
        half4 main(half4 src, half4 dst) {
            half a = src.a + dst.a - (src.a * dst.a);
            return half4(max(half3(0.0), a - (dst.a - dst.rgb) - (src.a - src.rgb)), a);
        }
        """).Using(static builder => builder.Build());
}
