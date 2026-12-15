using System.Numerics;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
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
    public static readonly FilterFunction HueRotate = new(0f, float.IsFinite, Matrixed(static amount => Rotated(MathF.SinCos(float.DegreesToRadians(amount)))));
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

    private static Matrix4x4 Rotated((float Sin, float Cos) turn) => Matrix4x4.Lerp(s_luminance, Matrix4x4.Identity, turn.Cos) + s_hueRotation * turn.Sin;

    private static Func<float, SKImageFilter?, SKImageFilter> Matrixed(Func<float, Matrix4x4> affine)
        => (amount, input) => Colored(affine(amount)).Using(color => SKImageFilter.CreateColorFilter(color, input));

    private static SKColorFilter Colored(Matrix4x4 rows)
        => SKColorFilter.CreateColorMatrix([
            rows.M11, rows.M12, rows.M13, 0f, rows.M41,
            rows.M21, rows.M22, rows.M23, 0f, rows.M42,
            rows.M31, rows.M32, rows.M33, 0f, rows.M43,
            0f, 0f, 0f, 1f, 0f,
        ]);
}

public closed record Filter {

    // --- [CHAINS]

    internal static float Outset(Seq<Filter> filters) => filters.Sum(static filter => filter.Reach);

    internal abstract float Reach { get; }

    internal virtual PaintInputs Inputs => default;

    private protected abstract Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input);

    internal static Option<SKImageFilter> Chained(Seq<Filter> filters, PaintTarget target, SKRect region)
        => filters.Fold(Option<SKImageFilter>.None, (input, filter) =>
            filter.Built(target, input.ValueUnsafe()).Map(built => Superseded(input, built)) | input)
            .Map(chained => Bounded(chained, target.Frame) ? chained : chained.Using(flooding => SKImageFilter.CreateOffset(0f, 0f, flooding, region)));

    private static SKImageFilter Superseded(Option<SKImageFilter> input, SKImageFilter built) {
        input.Filter(held => !ReferenceEquals(held, built)).Iter(static held => held.Dispose());
        return built;
    }

    private static bool Bounded(SKImageFilter filter, SKRect frame) => new SKPaint { ImageFilter = filter }.Using(paint => paint.GetFastBounds(frame, out _));

    // --- [CASES]

    public sealed record Css : Filter {
        private Css(FilterFunction function, float amount) => (Function, Amount) = (function, amount);

        public FilterFunction Function { get; }
        public float Amount { get; }

        internal override float Reach => Function.Reach * Amount;

        public static Fin<Css> Validated(FilterFunction function, float amount) => Fault.Unless(function.Accepts(amount), UIReason.Range, amount).Map(_ => new Css(function, amount));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => Function.Built(Amount, input);
    }

    public sealed record Displace(Material Source, float Scale) : Filter {
        internal override PaintInputs Inputs => Source.Inputs;

        internal override float Reach => MathF.Abs(Scale) / 2f;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => Source.Shader(target).Map(map => map.Using(static shader => SKImageFilter.CreateShader(shader))
                .Using(displacement => SKImageFilter.CreateDisplacementMapEffect(SKColorChannel.R, SKColorChannel.G, Scale, displacement, input)));
    }

    public sealed record Lit(SKPoint3 Direction, ColorValue Light, float SurfaceScale, float Strength) : Filter {
        public Option<float> Shine { get; init; }

        internal override float Reach => 1f;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => target.Resolve(Light).Map(light => Shine.Match(
                Some: shine => SKImageFilter.CreateDistantLitSpecular(Direction, (SKColor)light, SurfaceScale, Strength, shine, input),
                None: () => SKImageFilter.CreateDistantLitDiffuse(Direction, (SKColor)light, SurfaceScale, Strength, input)));
    }

    public sealed record Magnify(float Zoom, float Inset) : Filter {
        internal override float Reach => 0f;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => SKImageFilter.CreateMagnifier(target.Frame, Zoom, Inset, new SKSamplingOptions(SKFilterMode.Linear), input);
    }

    public sealed record Convolve : Filter {
        private Convolve(SKSizeI size, Seq<float> kernel, float gain, float bias) => (Size, Kernel, Gain, Bias) = (size, kernel.Strict(), gain, bias);

        public SKSizeI Size { get; }
        public Seq<float> Kernel { get; }
        public float Gain { get; }
        public float Bias { get; }

        internal override float Reach => int.Max(Size.Width, Size.Height) / 2;

        public static Fin<Convolve> Validated(SKSizeI size, Seq<float> kernel, float gain, float bias)
            => Fault.Unless(size is { Width: > 0, Height: > 0 } && kernel.Count == Math.BigMul(size.Width, size.Height), UIReason.Range, (size, kernel.Count))
                .Map(_ => new Convolve(size, kernel, gain, bias));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => SKImageFilter.CreateMatrixConvolution(Size, Kernel.AsSpan(), Gain, Bias, new SKPointI(Size.Width / 2, Size.Height / 2), SKShaderTileMode.Clamp, convolveAlpha: false, input);
    }

    public sealed record Effect : Filter {
        private readonly RuntimeEffect _effect;

        private Effect(RuntimeEffect effect) => _effect = effect;

        internal override float Reach => 0f;

        internal override PaintInputs Inputs => _effect.Inputs;

        public static Fin<Effect> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default, HashMap<string, Material> children = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateColorFilter, sksl, colors, lengths, children).Map(static effect => new Effect(effect));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input)
            => _effect.Bound(target, SKMatrix.Identity, static (program, uniforms, children) => program.ToColorFilter(uniforms, children))
                .Map(filter => filter.Using(owned => SKImageFilter.CreateColorFilter(owned, input)));
    }

    public sealed record ColorFilter(SKColorFilter Source) : Filter {
        internal override float Reach => 0f;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => SKImageFilter.CreateColorFilter(Source, input);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blenders {
    public static SKBlender Plus { get; } = SKBlender.CreateBlendMode(SKBlendMode.Plus);
    public static SKBlender PlusDarker { get; } = SKRuntimeEffect.BuildBlender(
        "half4 main(half4 src, half4 dst) { half a = src.a + dst.a - (src.a * dst.a); return half4(max(half3(0.0), a - (dst.a - dst.rgb) - (src.a - src.rgb)), a); }").Using(static builder => builder.Build());
}
