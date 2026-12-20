using System.Collections.Generic;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Media;

internal sealed class RuntimeEffect<T> where T : SKObject {
    internal delegate SKRuntimeEffect? Compile(string sksl, out string errors);

    private static readonly PaintTarget s_probe = new(SKRect.Create(1f, 1f), static _ => new SKColorF(), static _ => 0f, static _ => None);
    private static readonly SKPoint s_away = new(float.PositiveInfinity, float.PositiveInfinity);
    private static readonly HashMap<string, (Func<PaintTarget, SKRuntimeEffectUniform> Read, PaintInputs Inputs)> s_platform = [
        ("size", (static target => target.Frame.Size, default)),
        ("time", (static target => target.Clock, new(Timed: true, Pointing: false, []))),
        ("corners", (static target => target.Corners.Radii, default)),
        ("pointer", (static target => target.Pointer.Map(at => at - target.Frame.Location).IfNone(s_away), new(Timed: false, Pointing: true, []))),
        ("luma", (static target => new SKPoint3(target.Boundary.Luma.X, target.Boundary.Luma.Y, target.Boundary.Luma.Z), default)),
        ("primaries", (static target => target.Boundary.Primaries, default)),
        ("headroom", (static target => target.Boundary.Headroom, new PaintInputs { RequestsHeadroom = true })),
    ];

    private readonly SKRuntimeEffect _program;
    private readonly Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, SKMatrix, T?> _build;
    private readonly Seq<(string Name, Func<PaintTarget, SKRuntimeEffectUniforms, bool> Write)> _uniforms;
    private readonly HashMap<string, Material> _materials;
    private readonly HashMap<string, SKRuntimeEffectChild> _native;

    private RuntimeEffect(SKRuntimeEffect program, Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, SKMatrix, T?> build,
        HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children,
        HashMap<string, Func<SKRuntimeEffectUniform>> uniforms, HashMap<string, SKRuntimeEffectChild> nativeChildren) {
        (_program, _build, _materials, _native) = (program, build, children, nativeChildren);
        Seq<(string Name, Func<PaintTarget, SKRuntimeEffectUniform> Read, PaintInputs Inputs)> platform = toSeq(program.Uniforms)
            .Choose(static name => s_platform.Find(name).Map(binding => (name, binding.Read, binding.Inputs))).Strict();
        _uniforms = [
            .. platform.Map(static binding => (binding.Name, fun((PaintTarget at, SKRuntimeEffectUniforms target) => Written(target, binding.Name, binding.Read(at))))),
            .. colors.AsIterable().ToSeq().Map(static pair => (pair.Key, fun((PaintTarget at, SKRuntimeEffectUniforms target) =>
                at.Resolve(pair.Value).Exists(color => Written(target, pair.Key, color))))),
            .. lengths.AsIterable().ToSeq().Map(static pair => (pair.Key, fun((PaintTarget at, SKRuntimeEffectUniforms target) => Written(target, pair.Key, at.Length(pair.Value))))),
            .. uniforms.AsIterable().ToSeq().Map(static pair => (pair.Key, fun((PaintTarget _, SKRuntimeEffectUniforms target) => Written(target, pair.Key, pair.Value())))),
        ];
        Inputs = PaintInputs.Of(platform.Map(static binding => binding.Inputs)
            + children.Values.ToSeq().Map(static child => child.Inputs).Add(new PaintInputs { Timed = !uniforms.IsEmpty }));
    }

    internal PaintInputs Inputs { get; }

    internal static Fin<RuntimeEffect<T>> Validated(Compile compile,
        Func<SKRuntimeEffect, SKRuntimeEffectUniforms, SKRuntimeEffectChildren, SKMatrix, T?> build,
        string sksl, HashMap<string, ColorValue> colors, HashMap<string, StyleLength> lengths, HashMap<string, Material> children,
        HashMap<string, Func<SKRuntimeEffectUniform>> uniforms, HashMap<string, SKRuntimeEffectChild> nativeChildren)
        => compile(sksl, out string errors) switch {
            null => Fault.Of(SkiaReason.Refused, errors),
            var program => new RuntimeEffect<T>(program, build, colors, lengths, children, uniforms, nativeChildren).Checked(),
        };

    private Fin<RuntimeEffect<T>> Checked() {
        Seq<string> uniforms = _uniforms.Map(static uniform => uniform.Name);
        Seq<string> children = _materials.Keys.ToSeq() + _native.Keys.ToSeq();
        return (Bindings(_program.Uniforms, uniforms), Bindings(_program.Children, children),
                Fault.Unless(NativeAvailable, SkiaReason.Refused, children))
            .Apply(static (_, _, _) => unit).As()
            .Bind(_ => Try.lift(() => Bound(None, SKMatrix.Identity).Exists(static sample => sample.Using(static _ => true))).Run()
                .MapFail(error => Fault.Of(SkiaReason.Refused, uniforms + children, inner: error))
                .Bind(bound => Fault.Unless(bound, SkiaReason.Refused, children)))
            .Map(_ => this)
            .MapFail(refused => _program.Using(_ => refused));
    }

    private static Fin<Unit> Bindings(IReadOnlyList<string> expected, Seq<string> supplied) {
        Seq<string> absent = toSeq(expected.Except(supplied, StringComparer.Ordinal).Concat(supplied.Except(expected, StringComparer.Ordinal))).Strict();
        Seq<string> repeated = toSeq(supplied.CountBy(static name => name, StringComparer.Ordinal)
            .Where(static count => count.Value > 1).Select(static count => count.Key)).Strict();
        return (Fault.Unless(absent.IsEmpty, SkiaReason.Missing, absent), Fault.Unless(repeated.IsEmpty, SkiaReason.Refused, repeated))
            .Apply(static (_, _) => unit).As();
    }

    private bool NativeAvailable => _native.Values.All(static child => child.Value is { Handle: not 0 });

    internal Option<T> Bound(Option<PaintTarget> target, SKMatrix local)
        => NativeAvailable && local.TryInvert(out SKMatrix inverse) ? Applied(target, local, inverse) : None;

    private Option<T> Applied(Option<PaintTarget> target, SKMatrix local, SKMatrix inverse) {
        using SKRuntimeEffectUniforms uniforms = new(_program);
        using SKRuntimeEffectChildren children = new(_program);
        using ResourceLease owned = new();
        PaintTarget values = target.IfNone(s_probe);
        _native.Iter((name, child) => children[name] = child);
        return _uniforms.ForAll(binding => binding.Write(values, uniforms))
            && _materials.ForAll((name, material) => target.Match(
                Some: material.Shader,
                None: static () => Some(SKShader.CreateColor(SKColors.Transparent))).Exists(shader => Attached(name, shader)))
            ? Optional(_build(_program, uniforms, children, local))
            : None;

        bool Attached(string name, SKShader shader) {
            SKShader placed = inverse.IsIdentity ? shader : shader.Using(value => value.WithLocalMatrix(inverse));
            owned.Pin(placed);
            children[name] = placed;
            return true;
        }
    }

    private static bool Written(SKRuntimeEffectUniforms uniforms, string name, SKRuntimeEffectUniform value) {
        uniforms[name] = value;
        return true;
    }
}
