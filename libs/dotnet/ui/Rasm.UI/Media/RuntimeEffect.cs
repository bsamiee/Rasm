using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate SKRuntimeEffect? Compiler(string sksl, out string errors);

// --- [MODELS] --------------------------------------------------------------------------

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

    private RuntimeEffect(SKRuntimeEffect program, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children)
        => (Program, Reads, Colors, Lengths, Children) = (program, toSeq(program.Uniforms).Choose(static name => Uniform.TryGet(name, out Uniform? read) ? Some(read) : None).Strict(),
            colors, lengths, children);

    private SKRuntimeEffect Program { get; }
    private Seq<Uniform> Reads { get; }
    private HashMap<string, ColorValue> Colors { get; }
    private HashMap<string, StyleLength> Lengths { get; }
    private HashMap<string, Material> Children { get; }

    internal PaintInputs Inputs
        => PaintInputs.Of(Children.Values.ToSeq().Map(static child => child.Inputs)
            .Add(new(Reads.Exists(static read => read == Uniform.Clock), Reads.Exists(static read => read == Uniform.Pointer), [])));

    // --- [VALIDATION]

    internal static Fin<RuntimeEffect> Validated(Compiler compile, string sksl, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children)
        => compile(sksl, out string errors) switch {
            null => Fault.Of(UIReason.Refused, errors),
            var program => new RuntimeEffect(program, colors, lengths, children).Checked.MapFail(refused => program.Using(_ => refused)),
        };

    private Fin<RuntimeEffect> Checked => (Absent(Stray), Absent(Unbound), Typed).Apply((_, _, _) => this).As();

    private Seq<string> Stated => Colors.Keys.ToSeq() + Lengths.Keys.ToSeq();

    private Seq<string> Stray
        => Stated.Filter(name => !Program.Uniforms.Contains(name, StringComparer.Ordinal)) + Children.Keys.ToSeq().Filter(name => !Program.Children.Contains(name, StringComparer.Ordinal));

    private Seq<string> Unbound
        => toSeq(Program.Uniforms).Filter(name => !Uniform.TryGet(name, out _) && !Colors.ContainsKey(name) && !Lengths.ContainsKey(name))
            + toSeq(Program.Children).Filter(name => !Children.ContainsKey(name));

    private Fin<Unit> Typed
        => Try.lift(() => new SKRuntimeEffectUniforms(Program).Using(probed => Written(probed, PaintTarget.s_probe, Colors.Keys.ToSeq().Map(static name => (name, new SKColorF())))))
            .Run()
            .MapFail(error => Fault.Of(UIReason.Refused, Stated, inner: error));

    private static Fin<Unit> Absent(Seq<string> names) => Fault.Unless(names.IsEmpty, UIReason.Missing, names);

    // --- [BINDING]

    internal Option<T> Bound<T>(PaintTarget target, SKMatrix local, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build)
        => Colors.AsIterable().ToSeq().Traverse(pair => target.Resolve(pair.Value).Map(color => (Name: pair.Key, Color: color))).As().Bind(colors =>
            Released(Children.AsIterable().ToSeq().Map(pair => (Name: pair.Key, Shader: pair.Value.Shader(target).Map(shader => shader.Using(owned => owned.WithLocalMatrix(local))))).Strict(),
                shaders => Built(target, colors, shaders, build)));

    private T Built<T>(PaintTarget target, Seq<(string Name, SKColorF Color)> colors, Seq<(string Name, SKShader Shader)> shaders,
        Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, T> build) {
        using SKRuntimeEffectUniforms uniforms = new(Program);
        using SKRuntimeEffectChildren children = new(Program);
        Written(uniforms, target, colors);
        shaders.Iter(held => children[held.Name] = held.Shader);
        return build(Program, uniforms, children);
    }

    private Unit Written(SKRuntimeEffectUniforms uniforms, PaintTarget target, Seq<(string Name, SKColorF Color)> colors) {
        Reads.Iter(uniform => uniforms[uniform.Key] = uniform.Value(target));
        colors.Iter(color => uniforms[color.Name] = color.Color);
        return Lengths.Iter((name, length) => uniforms[name] = target.Length(length));
    }

    private static Option<T> Released<T>(Seq<(string Name, Option<SKShader> Shader)> made, Func<Seq<(string Name, SKShader Shader)>, T> build) {
        Option<T> built = made.Traverse(static held => held.Shader.Map(shader => (held.Name, Shader: shader))).As().Map(build);
        made.Iter(static held => held.Shader.Iter(static shader => shader.Dispose()));
        return built;
    }
}
