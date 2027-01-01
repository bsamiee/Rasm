using System.Collections.Generic;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct EffectUniform(string Name, Func<PaintTarget, SKRuntimeEffectUniform> Read, PaintInputs Inputs = default);

internal sealed class RuntimeEffect<T>(SKRuntimeEffect program, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, SKMatrix, T?> build,
    Seq<EffectUniform> uniforms, HashMap<string, Paint> paints, HashMap<string, SKRuntimeEffectChild> native) where T : SKObject {
    internal delegate SKRuntimeEffect? Compile(string sksl, out string errors);

    private static readonly Func<(Compile Compile, string Source), Fin<SKRuntimeEffect>> s_programs = memo(static Fin<SKRuntimeEffect> ((Compile Compile, string Source) shader)
        => shader.Compile(shader.Source, out string errors) is SKRuntimeEffect compiled ? compiled : Fault.Of(SkiaReason.Refused, errors));
    private static readonly PaintTarget s_probe = new(SKRect.Create(1f, 1f), static _ => new SKColorF(), static _ => 0f, static _ => None);
    private static readonly SKPoint s_away = new(float.PositiveInfinity, float.PositiveInfinity);

    private static readonly Seq<EffectUniform> s_platform = [
        new("size", static target => target.Frame.Size),
        new("time", static target => target.Clock, new() { Timed = true }),
        new("corners", static target => (float[])[target.Corners.TopLeft, target.Corners.TopRight, target.Corners.BottomRight, target.Corners.BottomLeft]),
        new("pointer", static target => target.Pointer.Map(at => at - target.Frame.Location).IfNone(s_away), new() { Pointing = true }),
        new("luma", static target => new SKPoint3(target.Boundary.Luma.X, target.Boundary.Luma.Y, target.Boundary.Luma.Z)),
        new("primaries", static target => target.Boundary.Primaries.Span),
        new("headroom", static target => target.Boundary.Headroom, new() { RequestsHeadroom = true }),
    ];

    internal PaintInputs Inputs { get; } = PaintInputs.Of(uniforms.Map(static uniform => uniform.Inputs) + paints.Values.ToSeq().Map(static paint => paint.Inputs));

    internal static Fin<RuntimeEffect<T>> Validated(Compile compile, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, SKMatrix, T?> build,
        string sksl, HashMap<string, ColorValue> colors, HashMap<string, LengthProperty> lengths, HashMap<string, Paint> children,
        HashMap<string, Func<SKRuntimeEffectUniform>> uniforms, HashMap<string, SKRuntimeEffectChild> nativeChildren)
        => s_programs((compile, sksl)).Bind(program => new RuntimeEffect<T>(program, build, [
                .. s_platform.Filter(uniform => program.Uniforms.Contains(uniform.Name, StringComparer.Ordinal)),
                .. colors.AsIterable().Map(static pair => new EffectUniform(pair.Key, target => target.Resolve(pair.Value).ToNullable() is SKColorF color
                    ? color : SKRuntimeEffectUniform.Empty)),
                .. lengths.AsIterable().Map(static pair => new EffectUniform(pair.Key, target => target.Length(pair.Value))),
                .. uniforms.AsIterable().Map(static pair => new EffectUniform(pair.Key, _ => pair.Value(), new() { Timed = true })),
            ], children, nativeChildren).Checked());

    internal Option<T> Bound(Option<PaintTarget> target, SKMatrix local) {
        if (!native.Values.All(static child => child.Value is { Handle: not 0 }) || !local.TryInvert(out SKMatrix inverse))
            return None;

        using SKRuntimeEffectUniforms values = new(program);
        using SKRuntimeEffectChildren children = new(program);
        using ResourceLease? owned = paints.IsEmpty ? null : new();
        PaintTarget shown = target.IfNone(s_probe);
        native.Iter((name, child) => children[name] = child);
        return uniforms.ForAll(Written) && paints.ForAll((name, paint) => target.Match(
                Some: paint.Shader,
                None: static () => Some(SKShader.CreateColor(SKColors.Transparent))).Exists(shader => Attached(name, shader)))
            ? Optional(build(program, values, children, local))
            : None;

        bool Written(EffectUniform uniform) {
            SKRuntimeEffectUniform read = uniform.Read(shown);
            if (read.IsEmpty)
                return false;
            values[uniform.Name] = read;
            return true;
        }

        bool Attached(string name, SKShader shader)
            => Paint.Placed(shader, inverse)
                .Exists(placed => {
                    owned?.Pin(placed);
                    children[name] = placed;
                    return true;
                });
    }

    private Fin<RuntimeEffect<T>> Checked() {
        Seq<string> values = uniforms.Map(static uniform => uniform.Name);
        Seq<string> children = paints.Keys.ToSeq() + native.Keys.ToSeq();
        return (Bindings(program.Uniforms, values), Bindings(program.Children, children)).Apply(static (_, _) => unit).As()
            .Bind(_ => Try.lift(() => Bound(None, SKMatrix.Identity).Exists(static sample => sample.Using(static _ => true))).Run()
                .MapFail(error => Fault.Of(SkiaReason.Refused, values + children, inner: error))
                .Bind(bound => Fault.Unless(bound, SkiaReason.Refused, children)))
            .Map(_ => this);
    }

    private static Fin<Unit> Bindings(IReadOnlyList<string> expected, Seq<string> supplied) {
        Seq<string> absent = toHashSet(expected).SymmetricExcept(toHashSet(supplied)).ToSeq();
        Seq<string> repeated = toSeq(supplied.CountBy(static name => name, StringComparer.Ordinal)
            .Where(static count => count.Value > 1).Select(static count => count.Key)).Strict();
        return (Fault.Unless(absent.IsEmpty, SkiaReason.Missing, absent), Fault.Unless(repeated.IsEmpty, SkiaReason.Refused, repeated))
            .Apply(static (_, _) => unit).As();
    }
}
