using System.Numerics;
using Rasm.UI.Editing.Values;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate SKRuntimeEffect? Compiler(string sksl, out string errors);

// --- [MODELS] --------------------------------------------------------------------------

public closed record Material {

    // --- [SHADERS]

    internal virtual PaintInputs Inputs => default;

    internal abstract Option<SKShader> Shader(PaintTarget target);

    private static SKShader Pictured(SKRect frame, Action<SKCanvas> draw)
        => PaintCache.Recorded(frame, draw).Using(picture => picture.ToShader(SKShaderTileMode.Decal, SKShaderTileMode.Decal, SKFilterMode.Linear, SKMatrix.Identity, frame));

    private static SKMatrix Placed(SKRect frame, SKRect natural, Option<Matrix3x2> transform)
        => transform.Match(
            Some: held => ((SKMatrix44)new Matrix4x4(held)).Matrix.PostConcat(SKMatrix.CreateTranslation(frame.Left, frame.Top)),
            None: () => ImageFit.Mapping(natural, frame));

    // --- [CASES]

    public sealed record Solid(ColorValue Color) : Material {
        private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();

        internal override Option<SKShader> Shader(PaintTarget target) => target.Resolve(Color).Map(static color => SKShader.CreateColor(color, s_srgb));
    }

    public sealed record Gradient(ColorRamp Ramp, GradientShape Shape) : Material {
        internal override Option<SKShader> Shader(PaintTarget target)
            => Ramp.Dense(target.Resolve, ColourSpace.Rgb).Map(dense => Shape.Shader(target.Frame,
                [.. dense.Map(static stop => stop.Color)], [.. dense.Map(static stop => (float)stop.At)]));
    }

    public sealed record Drawn : Material {
        private readonly RuntimeEffect _effect;

        private Drawn(RuntimeEffect effect) => _effect = effect;

        internal override PaintInputs Inputs => _effect.Inputs;

        [MethodShape]
        public static Fin<Drawn> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default,
            HashMap<string, Material> children = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateShader, sksl, colors, lengths, children).Map(static effect => new Drawn(effect));

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(-target.Frame.Left, -target.Frame.Top),
                (program, uniforms, children) => program.ToShader(uniforms, children, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top)));
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Material {
        internal SKPaint Lined(SKColorF color, Option<SKBlender> blend) {
            using SKPathEffect lines = SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle)));
            return new SKPaint { IsAntialias = true, ColorF = color, PathEffect = lines, Blender = blend.ValueUnsafe() };
        }

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Resolve(Color).Map(color => Lined(color, None).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint))));
    }

    public sealed record Skin(SKImage Source, SKRectI Center) : Material {
        internal override Option<SKShader> Shader(PaintTarget target)
            => Pictured(target.Frame, canvas => canvas.DrawImageNinePatch(Source, Center, target.Frame, SKFilterMode.Linear));
    }

    public sealed record Noise(float Frequency, int Octaves) : Material {
        public float Seed { get; init; }
        public bool Turbulent { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            using SKShader noise = Turbulent
                ? SKShader.CreatePerlinNoiseTurbulence(Frequency, Frequency, Octaves, Seed)
                : SKShader.CreatePerlinNoiseFractalNoise(Frequency, Frequency, Octaves, Seed);
            return noise.WithLocalMatrix(SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
        }
    }

    public sealed record Image(SKImage Source) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<SKShaderTileMode> Vertical { get; init; }
        public SKSamplingOptions Sampling { get; init; } = new(SKFilterMode.Linear);
        public Option<SKRect> Region { get; init; }
        public Option<Matrix3x2> Transform { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            SKRect frame = target.Frame;
            SKRect origin = SKRect.Create(frame.Size);
            SKMatrix matrix = Region.Match(
                Some: region => ImageFit.Mapping(region, origin).PostConcat(Placed(frame, origin, Transform)),
                None: () => Placed(frame, Source.Info.Rect, Transform));
            return Optional(Source.ToShader(Tile, Vertical.IfNone(Tile), Sampling, matrix));
        }
    }

    public sealed record Art(Icon Icon) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new(Timed: false, Pointing: false, [Icon]);

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Icon).Map(picture => picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect));
    }
}

public closed record GradientShape {

    // --- [SHADER]

    internal abstract SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions);

    private static SKPoint Point(SKRect frame, UnitPoint at) => new(frame.Left + frame.Width * (float)at.X, frame.Top + frame.Height * (float)at.Y);

    private static float Reach(SKRect frame, UnitPoint at) => (Vector2.Max(at.Vector, Vector2.One - at.Vector) * new Vector2(frame.Width, frame.Height)).Length();

    // --- [CASES]

    public sealed record Linear(float Angle) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions) {
            SKMatrix turn = SKMatrix.CreateRotationDegrees(Angle);
            return SKShader.CreateLinearGradient(new SKPoint(-0.5f, 0f), new SKPoint(0.5f, 0f), colors, colorspace: null, positions, SKShaderTileMode.Clamp,
                SKMatrix.CreateScale(turn.MapRect(frame).Width, 1f).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(frame.MidX, frame.MidY)));
        }
    }

    public sealed record Radial(UnitPoint Center) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateRadialGradient(Point(frame, Center), Reach(frame, Center), colors, colorspace: null, positions, SKShaderTileMode.Clamp);
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateSweepGradient(Point(frame, Center), colors, colorspace: null, positions, SKShaderTileMode.Clamp, Start, Start + 360f);
    }

    public sealed record Conical(UnitPoint From, Fraction FromRadius, UnitPoint To, Fraction ToRadius) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateTwoPointConicalGradient(Point(frame, From), (float)FromRadius * Reach(frame, From), Point(frame, To), (float)ToRadius * Reach(frame, To),
                colors, colorspace: null, positions, SKShaderTileMode.Clamp);
    }
}

internal sealed record PaintTarget(SKRect Frame, Func<ColorValue, Option<SKColorF>> Resolve, Func<StyleLength, float> Length, Func<Icon, Option<SKPicture>> Art) {
    internal static readonly PaintTarget s_probe = new(SKRect.Create(1f, 1f), static _ => None, static _ => 0f, static _ => None);

    internal Corners Corners { get; init; } = Corners.Square;
    internal float Clock { get; init; }
    internal Option<SKPoint> Pointer { get; init; }
}

internal readonly record struct PaintInputs(bool Timed, bool Pointing, Seq<Icon> Arts) {
    internal static PaintInputs Of(Seq<PaintInputs> parts)
        => new(parts.Exists(static part => part.Timed), parts.Exists(static part => part.Pointing), parts.Bind(static part => part.Arts).Strict());
}

[SmartEnum<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class Uniform {
    private static readonly SKPoint s_away = new(float.PositiveInfinity, float.PositiveInfinity);

    public static readonly Uniform Size = new("size", static target => target.Frame.Size);
    public static readonly Uniform Clock = new("time", static target => target.Clock);
    public static readonly Uniform Radii = new("corners", static target => target.Corners.Radii);
    public static readonly Uniform Pointer = new("pointer", static target => target.Pointer.Map(at => at - target.Frame.Location).IfNone(s_away));

    [UseDelegateFromConstructor]
    internal partial SKRuntimeEffectUniform Value(PaintTarget target);
}

internal sealed record RuntimeEffect {

    // --- [STATE]

    private RuntimeEffect(SKRuntimeEffect program, Seq<Uniform> reads, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children)
        => (Program, Reads, Colors, Lengths, Children, Inputs) = (program, reads, colors, lengths, children,
            PaintInputs.Of(children.Values.ToSeq().Map(static child => child.Inputs)
                .Add(new(reads.Exists(static read => read == Uniform.Clock), reads.Exists(static read => read == Uniform.Pointer), []))));

    private SKRuntimeEffect Program { get; }
    private Seq<Uniform> Reads { get; }
    private HashMap<string, ColorValue> Colors { get; }
    private HashMap<string, StyleLength> Lengths { get; }
    private HashMap<string, Material> Children { get; }
    internal PaintInputs Inputs { get; }

    // --- [VALIDATION]

    internal static Fin<RuntimeEffect> Validated(Compiler compile, string sksl, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths,
        HashMap<string, Material> children)
        => compile(sksl, out string errors) switch {
            null => Fault.Of(UIReason.Refused, errors),
            var program => new RuntimeEffect(program, toSeq(program.Uniforms)
                .Choose(static name => Uniform.TryGet(name, out Uniform? read) ? Some(read) : None).Strict(), colors, lengths, children).Checked,
        };

    private Seq<string> Stated => Colors.Keys.ToSeq() + Lengths.Keys.ToSeq();

    private Fin<RuntimeEffect> Checked
        => (Absent(Stated.Filter(name => !Program.Uniforms.Contains(name, StringComparer.Ordinal))
                    + Children.Keys.ToSeq().Filter(name => !Program.Children.Contains(name, StringComparer.Ordinal))),
                Absent(toSeq(Program.Uniforms).Filter(name => !Uniform.TryGet(name, out _) && !Colors.ContainsKey(name) && !Lengths.ContainsKey(name))
                    + toSeq(Program.Children).Filter(name => !Children.ContainsKey(name))),
                Try.lift(() => new SKRuntimeEffectUniforms(Program)
                    .Using(probed => Written(probed, PaintTarget.s_probe, Colors.Keys.ToSeq().Map(static name => (name, new SKColorF())))))
                    .Run()
                    .MapFail(error => Fault.Of(UIReason.Refused, Stated, inner: error)))
            .Apply((_, _, _) => this).As()
            .MapFail(refused => Program.Using(_ => refused));

    private static Fin<Unit> Absent(Seq<string> names) => Fault.Unless(names.IsEmpty, UIReason.Missing, names);

    // --- [BINDING]

    internal Option<T> Bound<T>(PaintTarget target, SKMatrix local, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build)
        => Colors.AsIterable().ToSeq().Traverse(pair => target.Resolve(pair.Value).Map(color => (Name: pair.Key, Color: color))).As()
            .Bind(colors => Built(target, local, colors, build));

    private Option<T> Built<T>(PaintTarget target, SKMatrix local, Seq<(string Name, SKColorF Color)> colors,
        Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) {
        Seq<(string Name, Option<SKShader> Shader)> made = Children.AsIterable().ToSeq()
            .Map(pair => (Name: pair.Key, Shader: pair.Value.Shader(target).Map(shader => shader.Using(owned => owned.WithLocalMatrix(local))))).Strict();
        try {
            return made.Traverse(static held => held.Shader.Map(shader => (held.Name, Shader: shader))).As().Map(shaders => {
                using SKRuntimeEffectUniforms uniforms = new(Program);
                using SKRuntimeEffectChildren children = new(Program);
                Written(uniforms, target, colors);
                shaders.Iter(held => children[held.Name] = held.Shader);
                return build(Program, uniforms, children);
            });
        } finally {
            made.Iter(static held => held.Shader.Iter(static shader => shader.Dispose()));
        }
    }

    private Unit Written(SKRuntimeEffectUniforms uniforms, PaintTarget target, Seq<(string Name, SKColorF Color)> colors) {
        Reads.Iter(uniform => uniforms[uniform.Key] = uniform.Value(target));
        colors.Iter(color => uniforms[color.Name] = color.Color);
        return Lengths.Iter((name, length) => uniforms[name] = target.Length(length));
    }
}
