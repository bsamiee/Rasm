using System.Collections.Concurrent;
using System.Numerics;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate SKRuntimeEffect? Compiler(string sksl, out string errors);

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PaintTarget(SKColorSpace Space, SKRect Frame, Func<ColorValue, Option<SKColorF>> Resolve, Func<Metric, float> Metric, Func<GlyphSource, Option<SKPicture>> Art) {
    internal static readonly PaintTarget s_probe = new(SKColorSpace.CreateSrgb(), SKRect.Create(1f, 1f), static _ => None, static metric => metric.Default, static _ => None);

    internal Corners Corners { get; init; } = Corners.Square;
    internal float Clock { get; init; }
    internal Option<SKPoint> Pointer { get; init; }
}

[SmartEnum<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class Uniform {
    private static readonly SKPoint s_away = new(float.PositiveInfinity, float.PositiveInfinity);

    public static readonly Uniform Size = new("size", static target => target.Frame.Size);
    public static readonly Uniform Clock = new("time", static target => target.Clock);
    public static readonly Uniform Radii = new("corners", static target => target.Corners.Clockwise.ToArray());
    public static readonly Uniform Pointer = new("pointer", static target => target.Pointer.Map(at => at - target.Frame.Location).IfNone(s_away));

    [UseDelegateFromConstructor]
    internal partial SKRuntimeEffectUniform Value(PaintTarget target);
}

internal sealed record RuntimeEffect {

    // --- [STATE]

    private RuntimeEffect(SKRuntimeEffect program, Seq<Uniform> reads, HashMap<string, ColorValue> colors, HashMap<string, Metric> floats, HashMap<string, Material> children) =>
        (Program, Reads, Colors, Floats, Children) = (program, reads, colors, floats, children);

    private SKRuntimeEffect Program { get; }
    private Seq<Uniform> Reads { get; }
    private HashMap<string, ColorValue> Colors { get; }
    private HashMap<string, Metric> Floats { get; }
    private HashMap<string, Material> Children { get; }

    internal Seq<GlyphSource> Arts => Children.Values.ToSeq().Bind(static child => child.Arts);

    internal bool Timed => Reads.Exists(static uniform => uniform == Uniform.Clock) || Children.Values.Exists(static child => child.Timed);

    internal bool Pointing => Reads.Exists(static uniform => uniform == Uniform.Pointer) || Children.Values.Exists(static child => child.Pointing);

    // --- [VALIDATION]

    internal static Fin<RuntimeEffect> Validated(Compiler compile, string sksl, HashMap<string, ColorValue> colors, HashMap<string, Metric> floats, HashMap<string, Material> children) =>
        compile(sksl, out string errors) switch {
            null => Fault.Of(UIReason.Refused, errors),
            var program => Declared(program, colors, floats, children).MapFail(refused => {
                program.Dispose();
                return refused;
            }),
        };

    private static Fin<RuntimeEffect> Declared(SKRuntimeEffect program, HashMap<string, ColorValue> colors, HashMap<string, Metric> floats, HashMap<string, Material> children) {
        Seq<string> stated = colors.Keys.ToSeq() + floats.Keys.ToSeq();
        Seq<(string Name, Option<Uniform> Read)> declared = toSeq(program.Uniforms).Map(static name => (Name: name, Read: Uniform.TryGet(name, out Uniform? uniform) ? Some(uniform) : None)).Strict();
        RuntimeEffect effect = new(program, declared.Choose(static held => held.Read).Strict(), colors, floats, children);
        Seq<string> stray = stated.Filter(name => !program.Uniforms.Contains(name, StringComparer.Ordinal)) + children.Keys.ToSeq().Filter(name => !program.Children.Contains(name, StringComparer.Ordinal));
        Seq<string> unbound = declared.Filter(held => held.Read.IsNone && !colors.ContainsKey(held.Name) && !floats.ContainsKey(held.Name)).Map(static held => held.Name)
            + toSeq(program.Children).Filter(name => !children.ContainsKey(name));
        Fin<Unit> typed = Try.lift(() => {
            using SKRuntimeEffectUniforms probed = new(program);
            effect.Written(probed, PaintTarget.s_probe, colors.Keys.ToSeq().Map(static name => (name, new SKColorF())));
            return unit;
        }).Run().MapFail(error => Fault.Of(UIReason.Refused, stated, inner: error));
        return (Fault.Unless(stray.IsEmpty, UIReason.Missing, stray), Fault.Unless(unbound.IsEmpty, UIReason.Missing, unbound), typed)
            .Apply((_, _, _) => effect).As();
    }

    // --- [BINDING]

    internal Option<T> Bound<T>(PaintTarget target, SKMatrix local, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) =>
        Colors.AsIterable().ToSeq().Traverse(pair => target.Resolve(pair.Value).Map(color => (pair.Key, color))).As().Bind(colors => {
            SKRuntimeEffectChildren bound = new(Program);
            try {
                return Children.AsIterable().ToSeq().TraverseM(pair => pair.Value.Shader(target).Map(made => {
                    using SKShader shader = made;
                    bound[pair.Key] = shader.WithLocalMatrix(local);
                    return unit;
                })).As().Map(_ => {
                    using SKRuntimeEffectUniforms uniforms = new(Program);
                    Written(uniforms, target, colors);
                    return build(Program, uniforms, bound);
                });
            } finally {
                bound.ToArray().AsIterable().Iter(static child => child?.Dispose());
            }
        });

    private void Written(SKRuntimeEffectUniforms uniforms, PaintTarget target, Seq<(string Name, SKColorF Color)> colors) {
        Reads.Iter(uniform => uniforms[uniform.Key] = uniform.Value(target));
        colors.Iter(color => uniforms[color.Name] = color.Color);
        Floats.Iter((name, metric) => uniforms[name] = target.Metric(metric));
    }
}

[SmartEnum]
public sealed partial class FilterFunction {
    internal static readonly Vector3 s_luma = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);
    private static readonly Matrix4x4 s_luminance = Rows(s_luma, s_luma, s_luma);
    private static readonly Matrix4x4 s_sepiaMatrix = Rows(new(0.393f, 0.769f, 0.189f), new(0.349f, 0.686f, 0.168f), new(0.272f, 0.534f, 0.131f));
    private static readonly Matrix4x4 s_hueRotation = Rows(new(-s_luma.X, -s_luma.Y, 1f - s_luma.Z), new(0.143f, 0.140f, -0.283f), new(s_luma.X - 1f, s_luma.Y, s_luma.Z));
    private static readonly Matrix4x4 s_midGray = Matrix4x4.CreateScale(0f) with { Translation = new Vector3(0.5f) };
    private static readonly Matrix4x4 s_negative = Matrix4x4.CreateScale(-1f) with { Translation = Vector3.One };

    public static readonly FilterFunction Blur = new(NonNegative, static (amount, input, _) => SKImageFilter.CreateBlur(amount, amount, input));
    public static readonly FilterFunction Grayscale = new(NonNegative, Matrixed(static amount => Toward(s_luminance, amount)));
    public static readonly FilterFunction Saturate = new(NonNegative, Matrixed(static amount => Matrix4x4.Lerp(s_luminance, Matrix4x4.Identity, amount)));
    public static readonly FilterFunction Brightness = new(NonNegative, Matrixed(Matrix4x4.CreateScale));
    public static readonly FilterFunction Contrast = new(NonNegative, Matrixed(static amount => Matrix4x4.Lerp(s_midGray, Matrix4x4.Identity, amount)));
    public static readonly FilterFunction HueRotate = new(float.IsFinite, Matrixed(static amount => MathF.SinCos(float.DegreesToRadians(amount)) switch {
        var (sin, cos) => Matrix4x4.Lerp(s_luminance, Matrix4x4.Identity, cos) + (s_hueRotation * sin),
    }));
    public static readonly FilterFunction Invert = new(NonNegative, Matrixed(static amount => Toward(s_negative, amount)));
    public static readonly FilterFunction Sepia = new(NonNegative, Matrixed(static amount => Toward(s_sepiaMatrix, amount)));

    [UseDelegateFromConstructor]
    internal partial bool Accepts(float amount);

    [UseDelegateFromConstructor]
    internal partial SKImageFilter Built(float amount, SKImageFilter? input, SKColorSpace target);

    private static bool NonNegative(float amount) => amount is >= 0f and < float.PositiveInfinity;

    private static Matrix4x4 Rows(Vector3 red, Vector3 green, Vector3 blue) => new(red.X, red.Y, red.Z, 0f, green.X, green.Y, green.Z, 0f, blue.X, blue.Y, blue.Z, 0f, 0f, 0f, 0f, 1f);

    private static Matrix4x4 Toward(Matrix4x4 full, float amount) => Matrix4x4.Lerp(full, Matrix4x4.Identity, 1f - float.Min(amount, 1f));

    private static Func<float, SKImageFilter?, SKColorSpace, SKImageFilter> Matrixed(Func<float, Matrix4x4> affine) =>
        (amount, input, target) => {
            Matrix4x4 rows = affine(amount);
            using SKColorFilter color = target.ColorMatrix([
                rows.M11, rows.M12, rows.M13, 0f, rows.M41,
                rows.M21, rows.M22, rows.M23, 0f, rows.M42,
                rows.M31, rows.M32, rows.M33, 0f, rows.M43,
                0f, 0f, 0f, 1f, 0f,
            ]);
            return SKImageFilter.CreateColorFilter(color, input);
        };
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Filter {

    // --- [CHAINS]

    private static readonly ConcurrentDictionary<Seq<Filter>, float> s_outsets = new();

    internal static float Outset(Seq<Filter> filters) => s_outsets.GetOrAdd(filters, static held => Chained(held, PaintTarget.s_probe).Map(Reach).IfNone(0f));

    internal virtual Seq<GlyphSource> Arts => [];

    internal virtual bool Timed => false;

    internal virtual bool Pointing => false;

    private protected abstract Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input);

    internal static Option<SKImageFilter> Chained(Seq<Filter> filters, PaintTarget target) =>
        filters.Fold(Option<SKImageFilter>.None, (input, filter) =>
            filter.Built(target, input.ValueUnsafe()).Map(built => {
                input.Filter(held => !ReferenceEquals(held, built)).Iter(static held => held.Dispose());
                return built;
            }) | input);

    // --- [REACH]

    internal static float Reach(SKImageFilter graph) {
        using SKImageFilter owned = graph;
        using SKPaint probe = new() { ImageFilter = owned };
        probe.GetFastBounds(SKRect.Create(1f, 1f), out SKRect bounds);
        return float.Max(float.Max(-bounds.Left, -bounds.Top), float.Max(bounds.Right - 1f, bounds.Bottom - 1f));
    }

    // --- [CASES]

    public sealed record Css : Filter {
        private Css(FilterFunction function, float amount) => (Function, Amount) = (function, amount);

        public FilterFunction Function { get; }
        public float Amount { get; }

        public static Fin<Css> Validated(FilterFunction function, float amount) => Fault.Unless(function.Accepts(amount), UIReason.Range, amount).Map(_ => new Css(function, amount));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => Function.Built(Amount, input, target.Space);
    }

    public sealed record Displace(Material Source, float Scale) : Filter {
        internal override Seq<GlyphSource> Arts => Source.Arts;

        internal override bool Timed => Source.Timed;

        internal override bool Pointing => Source.Pointing;

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) =>
            Source.Shader(target).Map(map => {
                using SKShader owned = map;
                using SKImageFilter displacement = SKImageFilter.CreateShader(owned);
                return SKImageFilter.CreateDisplacementMapEffect(SKColorChannel.R, SKColorChannel.G, Scale, displacement, input);
            });
    }

    public sealed record Lit(SKPoint3 Direction, ColorValue Light, float SurfaceScale, float Strength) : Filter {
        public Option<float> Shine { get; init; }

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) =>
            target.Resolve(Light).Map(light => Shine.Match(
                Some: shine => SKImageFilter.CreateDistantLitSpecular(Direction, (SKColor)light, SurfaceScale, Strength, shine, input),
                None: () => SKImageFilter.CreateDistantLitDiffuse(Direction, (SKColor)light, SurfaceScale, Strength, input)));
    }

    public sealed record Magnify(float Zoom, float Inset) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) =>
            SKImageFilter.CreateMagnifier(target.Frame, Zoom, Inset, new SKSamplingOptions(SKFilterMode.Linear), input);
    }

    public sealed record Convolve : Filter {
        private Convolve(SKSizeI size, Seq<float> kernel, float gain, float bias) => (Size, Kernel, Gain, Bias) = (size, kernel, gain, bias);

        public SKSizeI Size { get; }
        public Seq<float> Kernel { get; }
        public float Gain { get; }
        public float Bias { get; }

        public static Fin<Convolve> Validated(SKSizeI size, Seq<float> kernel, float gain, float bias) =>
            Fault.Unless(size is { Width: > 0, Height: > 0 } && kernel.Count == Math.BigMul(size.Width, size.Height), UIReason.Range, (size, kernel.Count)).Map(_ => new Convolve(size, kernel, gain, bias));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) =>
            SKImageFilter.CreateMatrixConvolution(Size, [.. Kernel], Gain, Bias, new SKPointI(Size.Width / 2, Size.Height / 2), SKShaderTileMode.Clamp, convolveAlpha: false, input);
    }

    public sealed record Effect : Filter {
        private readonly RuntimeEffect _effect;

        private Effect(RuntimeEffect effect) => _effect = effect;

        internal override Seq<GlyphSource> Arts => _effect.Arts;

        internal override bool Timed => _effect.Timed;

        internal override bool Pointing => _effect.Pointing;

        public static Fin<Effect> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, Metric> floats = default, HashMap<string, Material> children = default) =>
            RuntimeEffect.Validated(SKRuntimeEffect.CreateColorFilter, sksl, colors, floats, children).Map(static effect => new Effect(effect));

        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) =>
            _effect.Bound(target, SKMatrix.Identity, static (program, uniforms, children) => program.ToColorFilter(uniforms, children))
                .Map(filter => {
                    using SKColorFilter owned = filter;
                    return SKImageFilter.CreateColorFilter(owned, input);
                });
    }

    public sealed record ColorFilter(SKColorFilter Source) : Filter {
        private protected override Option<SKImageFilter> Built(PaintTarget target, SKImageFilter? input) => SKImageFilter.CreateColorFilter(Source, input);
    }
}

public sealed record Shadow(ColorValue Color, float Blur) {
    private static readonly SKColorF s_probe = new(0f, 0f, 0f, 1f);
    private static readonly ConcurrentDictionary<Seq<Shadow>, float> s_outsets = new();

    internal static float Outset(Seq<Shadow> shadows) =>
        s_outsets.GetOrAdd(shadows, static held => held.Filter(static shadow => !shadow.Inside).Map(static shadow => Filter.Reach(shadow.Filtered(s_probe, PaintTarget.s_probe.Space))).Max(0f));

    public float X { get; init; }
    public float Y { get; init; }
    public float Spread { get; init; }
    public bool Inside { get; init; }

    internal SKImageFilter Filtered(SKColorF color, SKColorSpace target) {
        using SKImageFilter? morphed = (Inside ? -Spread : Spread) switch { > 0f and var grown => SKImageFilter.CreateDilate(grown, grown), < 0f and var shrunk => SKImageFilter.CreateErode(-shrunk, -shrunk), _ => null };
        using SKImageFilter moved = SKImageFilter.CreateOffset(X, Y, morphed);
        using SKImageFilter blurred = SKImageFilter.CreateBlur(Blur, Blur, moved);
        using SKImageFilter? hollowed = Inside ? SKImageFilter.CreateBlendMode(SKBlendMode.DstOut, background: null, foreground: blurred) : null;
        using SKColorFilter tinted = target.Tinted(color, inverted: false);
        return SKImageFilter.CreateColorFilter(tinted, hollowed ?? blurred);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blenders {
    public static SKBlender Plus { get; } = SKBlender.CreateBlendMode(SKBlendMode.Plus);
    public static SKBlender PlusDarker { get; } = Built("half4 main(half4 src, half4 dst) { half a = src.a + dst.a - (src.a * dst.a); return half4(max(half3(0.0), a - (dst.a - dst.rgb) - (src.a - src.rgb)), a); }");

    private static SKBlender Built(string sksl) {
        using SKRuntimeBlenderBuilder builder = SKRuntimeEffect.BuildBlender(sksl);
        return builder.Build();
    }
}
