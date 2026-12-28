using System.ComponentModel.DataAnnotations;
using System.ComponentModel;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

[DefaultProperty(nameof(Value))]
public sealed record Varying<T>(T Value) where T : notnull {
    public Option<Coverage> Follows { get; init; }

    [Range(-1d, 1d)]
    public float Least { get; init; }

    public EffectNeeds Needs => Follows.Map(static coverage => coverage.Needs).IfNone(EffectNeeds.None);

    public Varying<TOther> Map<TOther>(Func<T, TOther> map) where TOther : notnull => new(map(Value)) { Follows = Follows, Least = Least };

    public static implicit operator Varying<T>(T value) => new(value);
}
