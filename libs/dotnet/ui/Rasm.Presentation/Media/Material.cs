using System.Numerics;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Media;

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
        internal override Option<SKShader> Shader(PaintTarget target) => target.Resolve(Color).Map(SkiaColors.SolidShader);
    }

    public sealed record Gradient(ColorRamp Ramp, GradientShape Shape) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Matrix3x2 UnitTransform { get; init; } = Matrix3x2.Identity;

        internal override Option<SKShader> Shader(PaintTarget target)
            => Ramp.Dense(target.Resolve, target.Boundary).Filter(static dense => !dense.IsEmpty).Map(dense => {
                SKRect frame = target.Frame;
                SKMatrix unit = SKMatrix.CreateScaleTranslation(frame.Width, frame.Height, frame.Left, frame.Top);
                SKMatrix local = UnitTransform.IsIdentity
                    ? SKMatrix.Identity
                    : unit.Invert().PostConcat(((SKMatrix44)new Matrix4x4(UnitTransform)).Matrix).PostConcat(unit);
                return Shape.Shader(frame, [.. dense.Map(static stop => stop.Color)], target.Boundary.Destination, [.. dense.Map(static stop => (float)stop.At)], Tile, local);
            });
    }

    public sealed record Drawn : Material {
        private readonly RuntimeEffect _effect;

        private Drawn(RuntimeEffect effect) => _effect = effect;

        internal override PaintInputs Inputs => _effect.Inputs;

        [MethodShape]
        public static Fin<Drawn> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default,
            HashMap<string, Material> children = default, HashMap<string, Func<SKRuntimeEffectUniform>> uniforms = default,
            HashMap<string, SKRuntimeEffectChild> nativeChildren = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateShader, static (program, values, effects) => program.ToShader(values, effects),
                sksl, colors, lengths, children, uniforms, nativeChildren).Map(static effect => new Drawn(effect));

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(-target.Frame.Left, -target.Frame.Top),
                (program, uniforms, children) => program.ToShader(uniforms, children, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top)));
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Material {
        internal SKPaint Lined(SKColorF color, Option<SKBlender> blend) {
            using SKPathEffect lines = SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle)));
            return SkiaColors.Tagged(new SKPaint { IsAntialias = true, PathEffect = lines, Blender = blend.ValueUnsafe() }, color);
        }

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Resolve(Color).Map(color => Lined(color, None).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint))));
    }

    public sealed record Skin(SKImage Source, SKRectI Center) : Material {
        internal override Option<SKShader> Shader(PaintTarget target) => Pictured(target.Frame, canvas => canvas.DrawImageNinePatch(Source, Center, target.Frame, SKFilterMode.Linear));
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
        public bool RawSamples { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            SKRect frame = target.Frame;
            SKRect origin = SKRect.Create(frame.Size);
            SKMatrix matrix = Region.Match(
                Some: region => ImageFit.Mapping(region, origin).PostConcat(Placed(frame, origin, Transform)),
                None: () => Placed(frame, Source.Info.Rect, Transform));
            SKShaderTileMode vertical = Vertical.IfNone(Tile);
            SKSamplingOptions effective = !Source.IsTextureBacked && Sampling.Mipmap is not SKMipmapMode.None
                ? new SKSamplingOptions(Sampling.Filter, SKMipmapMode.None)
                : Sampling;
            return Optional(RawSamples ? Source.ToRawShader(Tile, vertical, effective, matrix) : Source.ToShader(Tile, vertical, effective, matrix));
        }
    }

    public sealed record Art(Icon Icon) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new(Timed: Icon is Icon.Art { Animated: true }, Pointing: false, [Icon]);

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Icon).Map(picture => picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect));
    }
}

public closed record GradientShape {

    // --- [SHADER]

    internal abstract SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local);

    private static SKPoint Point(SKRect frame, UnitPoint at) => new(frame.Left + frame.Width * (float)at.X, frame.Top + frame.Height * (float)at.Y);

    private static float Reach(SKRect frame, UnitPoint at) => (Vector2.Max(at.Vector, Vector2.One - at.Vector) * new Vector2(frame.Width, frame.Height)).Length();

    // --- [CASES]

    public sealed record Linear(float Angle) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local) {
            SKMatrix turn = SKMatrix.CreateRotationDegrees(Angle);
            return SKShader.CreateLinearGradient(new SKPoint(-0.5f, 0f), new SKPoint(0.5f, 0f), colors, space, positions, tile,
                SKMatrix.CreateScale(turn.MapRect(frame).Width, 1f).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(frame.MidX, frame.MidY)).PostConcat(local));
        }
    }

    public sealed record Axial(UnitLine Axis) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateLinearGradient(Point(frame, Axis.From), Point(frame, Axis.To), colors, space, positions, tile, local);
    }

    public sealed record Radial(UnitPoint Center) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateRadialGradient(Point(frame, Center), Reach(frame, Center), colors, space, positions, tile, local);
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        public float Span { get; init; } = 360f;

        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateSweepGradient(Point(frame, Center), colors, space, positions, tile, Start, Start + Span, local);
    }

    public sealed record Conical(UnitPoint From, Fraction FromRadius, UnitPoint To, Fraction ToRadius) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateTwoPointConicalGradient(Point(frame, From), (float)FromRadius * Reach(frame, From), Point(frame, To), (float)ToRadius * Reach(frame, To),
                colors, space, positions, tile, local);
    }
}

internal sealed record PaintTarget(SKRect Frame, Func<ColorValue, Option<SKColorF>> Resolve, Func<StyleLength, float> Length, Func<Icon, Option<SKPicture>> Art) {
    internal static readonly PaintTarget s_probe = new(SKRect.Create(1f, 1f), static _ => None, static _ => 0f, static _ => None);

    internal Corners Corners { get; init; } = Corners.Square;
    internal float Clock { get; init; }
    internal Option<SKPoint> Pointer { get; init; }
    internal ColorBoundary Boundary { get; init; } = ColorBoundary.Srgb;
}

internal readonly record struct PaintInputs(bool Timed, bool Pointing, Seq<Icon> Arts) {
    internal bool RequestsHeadroom { get; init; }

    internal static PaintInputs Of(Seq<PaintInputs> parts)
        => parts.Fold(default(PaintInputs), static (left, right) => new(left.Timed || right.Timed, left.Pointing || right.Pointing, left.Arts + right.Arts) {
            RequestsHeadroom = left.RequestsHeadroom || right.RequestsHeadroom,
        });
}

[SmartEnum<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class Uniform {
    private static readonly SKPoint s_away = new(float.PositiveInfinity, float.PositiveInfinity);

    public static readonly Uniform Size = new("size", static target => target.Frame.Size);
    public static readonly Uniform Clock = new("time", static target => target.Clock);
    public static readonly Uniform Radii = new("corners", static target => target.Corners.Radii);
    public static readonly Uniform Pointer = new("pointer", static target => target.Pointer.Map(at => at - target.Frame.Location).IfNone(s_away));
    public static readonly Uniform Luma = new("luma", static target => new SKPoint3(target.Boundary.Luma.X, target.Boundary.Luma.Y, target.Boundary.Luma.Z));
    public static readonly Uniform Primaries = new("primaries", static target => target.Boundary.Primaries);
    public static readonly Uniform Headroom = new("headroom", static target => target.Boundary.Headroom);

    [UseDelegateFromConstructor]
    internal partial SKRuntimeEffectUniform Value(PaintTarget target);
}

internal sealed record RuntimeEffect {

    // --- [STATE]

    private RuntimeEffect(SKRuntimeEffect program, Seq<Uniform> reads, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children,
        HashMap<string, Func<SKRuntimeEffectUniform>> uniforms, HashMap<string, SKRuntimeEffectChild> nativeChildren)
        => (Program, Reads, Colors, Lengths, Children, Uniforms, NativeChildren, Inputs) = (program, reads, colors, lengths, children, uniforms, nativeChildren,
            PaintInputs.Of(children.Values.ToSeq().Map(static child => child.Inputs)
                .Add(new(!uniforms.IsEmpty || reads.Exists(static read => read == Uniform.Clock), reads.Exists(static read => read == Uniform.Pointer), []) {
                    RequestsHeadroom = reads.Exists(static read => read == Uniform.Headroom),
                })));

    private SKRuntimeEffect Program { get; }
    private Seq<Uniform> Reads { get; }
    private HashMap<string, ColorValue> Colors { get; }
    private HashMap<string, StyleLength> Lengths { get; }
    private HashMap<string, Material> Children { get; }
    private HashMap<string, Func<SKRuntimeEffectUniform>> Uniforms { get; }
    private HashMap<string, SKRuntimeEffectChild> NativeChildren { get; }
    internal PaintInputs Inputs { get; }

    // --- [VALIDATION]

    internal static Fin<RuntimeEffect> Validated<T>(Compiler compile, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build,
        string sksl, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children,
        HashMap<string, Func<SKRuntimeEffectUniform>> uniforms, HashMap<string, SKRuntimeEffectChild> nativeChildren) where T : SKObject
        => compile(sksl, out string errors) switch {
            null => Fault.Of(PresentationReason.Refused, errors),
            var program => new RuntimeEffect(program, toSeq(program.Uniforms)
                .Choose(static name => Uniform.TryGet(name, out Uniform? read) ? Some(read) : None).Strict(), colors, lengths, children, uniforms, nativeChildren).Checked(build),
        };

    private Fin<RuntimeEffect> Checked<T>(Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) where T : SKObject {
        Seq<string> uniforms = Colors.Keys.ToSeq() + Lengths.Keys.ToSeq() + Uniforms.Keys.ToSeq();
        Seq<string> children = Children.Keys.ToSeq() + NativeChildren.Keys.ToSeq();
        Seq<string> duplicates = Duplicates(uniforms + Reads.Map(static read => read.Key)) + Duplicates(children);
        return (Absent(uniforms.Filter(name => !Program.Uniforms.Contains(name, StringComparer.Ordinal))
                    + children.Filter(name => !Program.Children.Contains(name, StringComparer.Ordinal))),
                Absent(toSeq(Program.Uniforms).Filter(name => !Uniform.TryGet(name, out _) && !uniforms.Contains(name, StringComparer.Ordinal))
                    + toSeq(Program.Children).Filter(name => !children.Contains(name, StringComparer.Ordinal))),
                Fault.Unless(duplicates.IsEmpty, PresentationReason.Refused, duplicates),
                Fault.Unless(ChildrenAvailable, PresentationReason.Refused, children))
            .Apply(static (_, _, _, _) => unit).As().Bind(_ =>
                Try.lift(() => {
                    using SKRuntimeEffectUniforms values = new(Program);
                    using SKRuntimeEffectChildren effects = new(Program);
                    using SKShader placeholder = SKShader.CreateColor(SKColors.Transparent);
                    Written(values, PaintTarget.s_probe, Colors.Keys.ToSeq().Map(static name => (name, new SKColorF())));
                    Children.Keys.ToSeq().Iter(name => effects[name] = placeholder);
                    NativeChildren.Iter((name, child) => effects[name] = child);
                    using T? result = build(Program, values, effects);
                    return result is not null;
                }).Run().MapFail(error => Fault.Of(PresentationReason.Refused, uniforms + children, inner: error))
                .Bind(matched => Fault.Unless(matched, PresentationReason.Refused, children)))
            .Map(_ => this)
            .MapFail(refused => Program.Using(_ => refused));

        static Seq<string> Duplicates(Seq<string> names) => toSeq(names.CountBy(static name => name, StringComparer.Ordinal)
            .Where(static count => count.Value > 1).Select(static count => count.Key));
    }

    private static Fin<Unit> Absent(Seq<string> names) => Fault.Unless(names.IsEmpty, PresentationReason.Missing, names);

    // --- [BINDING]

    private bool ChildrenAvailable => NativeChildren.Values.All(static child => child.Value is { } effect && effect.Handle != IntPtr.Zero);

    internal Option<T> Bound<T>(PaintTarget target, SKMatrix local, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) where T : SKObject
        => ChildrenAvailable
            ? Colors.AsIterable().ToSeq().Traverse(pair => target.Resolve(pair.Value).Map(color => (Name: pair.Key, Color: color))).As()
                .Bind(colors => Built(target, local, colors, build))
            : None;

    private Option<T> Built<T>(PaintTarget target, SKMatrix local, Seq<(string Name, SKColorF Color)> colors,
        Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) where T : SKObject {
        using SKRuntimeEffectUniforms uniforms = new(Program);
        using SKRuntimeEffectChildren children = new(Program);
        Written(uniforms, target, colors);
        NativeChildren.Iter((name, child) => children[name] = child);
        return BindChildren(Children.AsIterable().ToSeq().Map(static pair => (pair.Key, pair.Value)));

        Option<T> BindChildren(Seq<(string Key, Material Value)> bindings)
            => bindings.Head.Match(
                Some: pair => pair.Value.Shader(target).Bind(shader => shader.Using(owned => local.IsIdentity
                    ? Installed(pair.Key, owned, bindings.Tail)
                    : owned.WithLocalMatrix(local).Using(placed => Installed(pair.Key, placed, bindings.Tail)))),
                None: () => Optional(build(Program, uniforms, children)));

        Option<T> Installed(string name, SKShader shader, Seq<(string Key, Material Value)> remaining) {
            children[name] = shader;
            return BindChildren(remaining);
        }
    }

    private Unit Written(SKRuntimeEffectUniforms uniforms, PaintTarget target, Seq<(string Name, SKColorF Color)> colors) {
        Reads.Iter(uniform => uniforms[uniform.Key] = uniform.Value(target));
        colors.Iter(color => uniforms[color.Name] = color.Color);
        Uniforms.Iter((name, value) => uniforms[name] = value());
        return Lengths.Iter((name, length) => uniforms[name] = target.Length(length));
    }
}
