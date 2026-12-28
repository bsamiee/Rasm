using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;

namespace Rasm.Metal.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectLutBaking {
    extension(EffectLut lut) {
        public IO<ColorTransform> Baked(EffectGraph graph) => MetalRenderer.Bake(lut.Space(graph.Start.Working), lut.Size, graph.Colored, graph.Start.Working, lut.Target);
    }
}
