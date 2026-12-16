using Rasm.Imaging.Effects;
using Xunit;

namespace Rasm.Testing;

internal static class EffectSamples {
    public static Effect<T> Entry<T>(T state, Option<EffectStage> stage = default) where T : class, IEffect<T> {
        EffectKind<T> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>(),
            candidate => stage.ForAll(value => value == candidate.Stage) && candidate.Preset.IsNone);
        return Assert.IsType<Effect<T>>(kind.First) with { Id = Guid.NewGuid(), State = state };
    }
}
