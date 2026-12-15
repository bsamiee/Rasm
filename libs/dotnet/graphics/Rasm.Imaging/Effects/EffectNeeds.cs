using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectNeeds {
    public static EffectNeeds None { get; } = new();

    public Seq<GuideRole> Guides { get; init; }
    public Seq<Guid> Lights { get; init; }
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
    public bool Time { get; init; }

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => new() {
            Guides = (left.Guides + right.Guides).Distinct(),
            Lights = (left.Lights + right.Lights).Distinct(),
            Images = (left.Images + right.Images).Distinct(),
            Luts = (left.Luts + right.Luts).Distinct(),
            Time = left.Time || right.Time,
        };
}
