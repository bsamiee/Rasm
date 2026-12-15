using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EffectLutBaking {
    extension(EffectLut lut) {
        public IO<ColorTransform> Baked(EffectGraph graph) => PassEncoder.Bake(lut.Space(graph.Start.Working), lut.Size, graph.Colored, graph.Start.Working, lut.Target);
    }
}
