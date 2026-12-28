using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Displacement {
    [Description("Share of the picture from which the displacement is measured")]
    public Vector2 Center { get; init; } = new(0.5f);
    public Sampler Sampler { get; init; }

    private protected Displacement(WrapMode wrap) => Sampler = new(Sampling.Linear, wrap, wrap);

    public virtual bool Idle => false;

    public EffectNeeds Needs => Idle ? EffectNeeds.None : Moving.Map(static clock => clock.Needs).IfNone(EffectNeeds.None);

    internal virtual Sampler Reading => Sampler;

    private protected virtual Option<EffectClock> Moving => None;

    private protected virtual int Variation => 0;

    private protected virtual Fin<Unit> Admitted => unit;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Idle ? Option<EffectResult>.None
            : Admitted.Map(_ => Some<EffectResult>(new EffectResult.Movement(
                new CoordinateMap.Displaced(this, context.Extent, Moving.Map(clock => clock.At(context).Held.TotalSeconds).IfNone(0d), context.Seeded(Variation)))));
}
