using SkiaSharp;

namespace Rasm.Skia.Rendering;

internal static class Layering {
    internal static int Enter(SKCanvas canvas, SKRect hint, SKPaint? paint, SKCanvasSaveLayerRecFlags flags) {
        return flags switch {
            SKCanvasSaveLayerRecFlags.None when Finite(hint) => canvas.SaveLayer(hint, paint),
            SKCanvasSaveLayerRecFlags.None => canvas.SaveLayer(paint),
            _ => Recorded(),
        };

        int Recorded() {
            SKCanvasSaveLayerRec layer = new() { Paint = paint, Flags = flags };
            int depth = canvas.SaveLayer(in layer);
            GC.KeepAlive(paint);
            return depth;
        }
    }

    internal static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom);
}
