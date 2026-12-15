using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffect<TSelf> where TSelf : class, IEffect<TSelf> {
    public static abstract TSelf Default { get; }

    public EffectNeeds Needs => EffectNeeds.None;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context);

    public EffectContext After(float mix, EffectContext context) => context;
}
