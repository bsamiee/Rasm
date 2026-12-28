using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

[DefaultProperty(nameof(Value))]
public sealed record Varying<T>(T Value) where T : notnull {
    [Description("Where the number is whole, and none keeps it even over a picture")]
    public Option<Coverage> Follows { get; init; }

    [Description("Share of the number left where coverage is 0, and below 0 it reverses")]
    [Range(-1d, 1d)]
    public float Least { get; init; }

    public EffectNeeds Needs => Follows.Map(static coverage => coverage.Needs).IfNone(EffectNeeds.None);

    public Varying<TOther> Map<TOther>(Func<T, TOther> map) where TOther : notnull => new(map(Value)) { Follows = Follows, Least = Least };

    public static implicit operator Varying<T>(T value) => new(value);
}
