using System.Linq.Expressions;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Effect(Guid Id, EffectKind Kind) : IDomains<Effect> {
    public static Seq<DomainRule<Effect>> Domains { get; } = [DomainRule.Of((Effect effect) => effect.Mix, static _ => Scale.Percent)];

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;

    public bool Runs => On && Mix is not 0f;
    internal float Mixed => Kind.Mixes ? Mix : 1f;

    public abstract EffectNeeds Needs { get; }

    public abstract TResult Read<TResult>(EffectReader<TResult> reader);
}

public abstract record EffectReader<TResult> {
    public abstract TResult Read<T>(Effect<T> effect) where T : class, IEffect<T>;
}

public sealed record Effect<T>(Guid Id, EffectKind<T> Of, T State) : Effect(Id, Of) where T : class, IEffect<T> {
    public override EffectNeeds Needs => State.Needs;

    public override TResult Read<TResult>(EffectReader<TResult> reader) => reader.Read(this);

    public static Property<Effect, TValue> Setting<TValue>(Expression<Func<T, TValue>> member) where TValue : notnull
        => Property.Of(member).Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => effect is Effect<T> held ? Fin.Succ<Effect>(held with { State = state }) : Fault.Of(ImagingReason.Mismatch, effect.Kind.Id));
}
