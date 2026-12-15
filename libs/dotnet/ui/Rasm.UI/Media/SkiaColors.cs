using Rasm.UI.Rendering;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaColors {
    private static readonly SKRuntimeColorFilterBuilder s_tint = SKRuntimeEffect.BuildColorFilter("""
        layout(color) uniform half4 tint;
        half4 main(half4 drawn) {
            return half4(tint.rgb, 1.0) * (tint.a * drawn.a);
        }
        """);

    extension(SKColorF color) {
        internal Unicolour ToUnicolour() => new(ColourSpace.Rgb, color.Red, color.Green, color.Blue, color.Alpha);

        internal double Contrast(SKColorF ground) {
            Unicolour opaque = ground.WithAlpha(1f).ToUnicolour();
            return color.ToUnicolour().Blend(opaque, BlendMode.Normal).Contrast(opaque);
        }

        internal SKColorFilter Tinting() => new SKRuntimeEffectUniforms(s_tint.Effect) { ["tint"] = color }.Using(static uniforms => s_tint.Effect.ToColorFilter(uniforms));
    }
}
