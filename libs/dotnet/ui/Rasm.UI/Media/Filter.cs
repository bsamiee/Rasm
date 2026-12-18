using System.Numerics;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FilterFunction {
    internal static readonly Vector3 s_luma = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);
    private static readonly Matrix4x4 s_luminance = Rows(s_luma, s_luma, s_luma);
    private static readonly Matrix4x4 s_sepiaMatrix = Rows(new(0.393f, 0.769f, 0.189f), new(0.349f, 0.686f, 0.168f), new(0.272f, 0.534f, 0.131f));
    private static readonly Matrix4x4 s_hueRotation = Rows(new(-s_luma.X, -s_luma.Y, 1f - s_luma.Z), new(0.143f, 0.140f, -0.283f), new(s_luma.X - 1f, s_luma.Y, s_luma.Z));
    private static readonly Matrix4x4 s_midGray = Matrix4x4.CreateScale(0f) with { Translation = new Vector3(0.5f) };
    private static readonly Matrix4x4 s_negative = Matrix4x4.CreateScale(-1f) with { Translation = Vector3.One };

    public static readonly FilterFunction Blur = new(3f, NonNegative, static (amount, input) => SKImageFilter.CreateBlur(amount, amount, input));
    public static readonly FilterFunction Grayscale = new(0f, NonNegative, Matrixed(static amount => Toward(s_luminance, amount)));
    public static readonly FilterFunction Saturate = new(0f, NonNegative, Matrixed(static amount => Matrix4x4.Lerp(s_luminance, Matrix4x4.Identity, amount)));
    public static readonly FilterFunction Brightness = new(0f, NonNegative, Matrixed(Matrix4x4.CreateScale));
    public static readonly FilterFunction Contrast = new(0f, NonNegative, Matrixed(static amount => Matrix4x4.Lerp(s_midGray, Matrix4x4.Identity, amount)));
    public static readonly FilterFunction HueRotate = new(0f, float.IsFinite,
        Matrixed(static amount => Matrix4x4.Lerp(s_luminance, Matrix4x4.Identity, float.CosPi(amount / 180f)) + s_hueRotation * float.SinPi(amount / 180f)));
    public static readonly FilterFunction Invert = new(0f, NonNegative, Matrixed(static amount => Toward(s_negative, amount)));
    public static readonly FilterFunction Sepia = new(0f, NonNegative, Matrixed(static amount => Toward(s_sepiaMatrix, amount)));

    internal float Reach { get; }

    [UseDelegateFromConstructor]
    internal partial bool Accepts(float amount);

    [UseDelegateFromConstructor]
    internal partial SKImageFilter Built(float amount, SKImageFilter? input);

    private static bool NonNegative(float amount) => amount is >= 0f and < float.PositiveInfinity;

    private static Matrix4x4 Rows(Vector3 red, Vector3 green, Vector3 blue) => new(red.X, red.Y, red.Z, 0f, green.X, green.Y, green.Z, 0f, blue.X, blue.Y, blue.Z, 0f, 0f, 0f, 0f, 1f);

    private static Matrix4x4 Toward(Matrix4x4 full, float amount) => Matrix4x4.Lerp(full, Matrix4x4.Identity, 1f - float.Min(amount, 1f));

    private static Func<float, SKImageFilter?, SKImageFilter> Matrixed(Func<float, Matrix4x4> affine)
        => (amount, input) => {
            Matrix4x4 rows = affine(amount);
            return SKColorFilter.CreateColorMatrix([
                rows.M11, rows.M12, rows.M13, 0f, rows.M41,
                rows.M21, rows.M22, rows.M23, 0f, rows.M42,
                rows.M31, rows.M32, rows.M33, 0f, rows.M43,
                0f, 0f, 0f, 1f, 0f,
            ]).Using(color => SKImageFilter.CreateColorFilter(color, input));
        };
}

public closed record Filter {

    // --- [CHAINS]

    internal static float Outset(Seq<Filter> filters) => filters.Sum(static filter => filter.Reach);

    internal float Reach
        => this switch {
            Css { Function.Reach: var reach, Amount: var amount } => reach * amount,
            Displace { Scale: var scale } => MathF.Abs(scale) / 2f,
            Lit => 1f,
            Convolve { Size: var size, Anchor: var anchor } => int.Max(
                int.Max(anchor.X, size.Width - anchor.X - 1), int.Max(anchor.Y, size.Height - anchor.Y - 1)),
            Magnify or Effect or ColorFilter => 0f,
        };

    internal virtual PaintInputs Inputs => default;

    private protected abstract Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input);

    internal static Option<SKImageFilter> Chained(Seq<Filter> filters, PaintTarget target, SKRect region)
        => filters.Fold(Option<SKImageFilter>.None, (input, filter) => filter.Built(target, input.ValueUnsafe())
                .Map(built => input.Map(held => held.Using(_ => built)).IfNone(built)) | input)
            .Map(chained => {
                using SKPaint probe = new() { ImageFilter = chained };
                return probe.GetFastBounds(target.Frame, out _) ? chained : chained.Using(unbounded => SKImageFilter.CreateCrop(region, SKShaderTileMode.Decal, unbounded));
            });

    // --- [CASES]

    public sealed record Css : Filter {
        private Css(FilterFunction function, float amount) => (Function, Amount) = (function, amount);

        public FilterFunction Function { get; }
        public float Amount { get; }

        [MethodShape]
        public static Fin<Css> Validated(FilterFunction function, float amount) => Fault.Unless(function.Accepts(amount), UIReason.Range, amount).Map(_ => new Css(function, amount));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => Function.Built(Amount, input);
    }

    public sealed record Displace(Material Source, float Scale) : Filter {
        public SKColorChannel Horizontal { get; init; } = SKColorChannel.R;
        public SKColorChannel Vertical { get; init; } = SKColorChannel.G;

        internal override PaintInputs Inputs => Source.Inputs;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => Source.Shader(target).Map(map => map.Using(static shader => SKImageFilter.CreateShader(shader))
                .Using(displacement => SKImageFilter.CreateDisplacementMapEffect(Horizontal, Vertical, Scale, displacement, input)));
    }

    public sealed record Lit(LightSource Source, Reflection Surface, ColorValue Color, float SurfaceScale) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => target.Resolve(Color).Map(resolved => (Source, Surface, (SKColor)resolved) switch {
                (LightSource.Distant distant, Reflection.Diffuse diffuse, var color)
                    => SKImageFilter.CreateDistantLitDiffuse(distant.Direction, color, SurfaceScale, diffuse.Constant, input),
                (LightSource.Distant distant, Reflection.Specular specular, var color)
                    => SKImageFilter.CreateDistantLitSpecular(distant.Direction, color, SurfaceScale, specular.Constant, specular.Shininess, input),
                (LightSource.Point point, Reflection.Diffuse diffuse, var color)
                    => SKImageFilter.CreatePointLitDiffuse(point.Position, color, SurfaceScale, diffuse.Constant, input),
                (LightSource.Point point, Reflection.Specular specular, var color)
                    => SKImageFilter.CreatePointLitSpecular(point.Position, color, SurfaceScale, specular.Constant, specular.Shininess, input),
                (LightSource.Spot spot, Reflection.Diffuse diffuse, var color)
                    => SKImageFilter.CreateSpotLitDiffuse(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, color, SurfaceScale, diffuse.Constant, input),
                (LightSource.Spot spot, Reflection.Specular specular, var color)
                    => SKImageFilter.CreateSpotLitSpecular(spot.Position, spot.Target, spot.Falloff, (float)spot.Cone.Degrees, color,
                        SurfaceScale, specular.Constant, specular.Shininess, input),
            });
    }

    public sealed record Magnify(float Zoom, float Inset) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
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
            return (Fault.Unless(size is { Width: > 0, Height: > 0 } && kernel.Count == Math.BigMul(size.Width, size.Height), UIReason.Range, (size, kernel.Count)),
                Fault.Unless(pivot.X >= 0 && pivot.X < size.Width && pivot.Y >= 0 && pivot.Y < size.Height, UIReason.Range, pivot),
                Fault.Unless(float.IsFinite(gain) && float.IsFinite(bias) && kernel.ForAll(float.IsFinite), UIReason.Range, (gain, bias)))
                .Apply((_, _, _) => new Convolve(size, kernel, gain, bias, pivot)).As();
        }

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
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

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => _effect.Bound(target, SKMatrix.Identity, static (program, uniforms, children) => program.ToColorFilter(uniforms, children))
                .Map(filter => filter.Using(owned => SKImageFilter.CreateColorFilter(owned, input)));
    }

    public sealed record ColorFilter(SKColorFilter Source) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => SKImageFilter.CreateColorFilter(Source, input);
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
    public float X { get; init; }
    public float Y { get; init; }
    public float Spread { get; init; }
    public bool Inside { get; init; }

    internal float Reach => MathF.Abs(float.MaxMagnitude(X, Y)) + FilterFunction.Blur.Reach * Blur + MathF.Abs(Spread);

    internal static float Outset(Seq<Shadow> shadows) => shadows.Filter(static shadow => !shadow.Inside).Map(static shadow => shadow.Reach).Max(0f);

    internal SKImageFilter Filtered(SKColorF color) {
        using SKImageFilter? morphed = (Inside ? -Spread : Spread) switch {
            > 0f and var grown => SKImageFilter.CreateDilate(grown, grown),
            < 0f and var shrunk => SKImageFilter.CreateErode(-shrunk, -shrunk),
            _ => null,
        };
        using SKImageFilter cast = SKImageFilter.CreateDropShadowOnly(X, Y, Blur, Blur, SKColors.Black, morphed);
        using SKColorFilter tinted = color.Tinting();
        using SKImageFilter? hollowed = Inside ? SKImageFilter.CreateBlendMode(SKBlendMode.DstOut, background: null, foreground: cast) : null;
        return SKImageFilter.CreateColorFilter(tinted, hollowed ?? cast);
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
