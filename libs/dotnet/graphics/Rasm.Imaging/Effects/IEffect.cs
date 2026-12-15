using System.Text.Json;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffect<TSelf> where TSelf : class, IEffect<TSelf> {
    public static abstract TSelf Default { get; }

    public EffectNeeds Needs => EffectNeeds.None;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context);

    public EffectContext After(float mix, EffectContext context) => context;
}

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

[SmartEnum<int>]
public sealed partial class EffectStage {
    public static readonly EffectStage SceneLight = new(0);
    public static readonly EffectStage Formation = new(1);
    public static readonly EffectStage Display = new(2);
}

[SmartEnum<string>]
public sealed partial class EffectFamily {
    public static readonly EffectFamily Grading = new(nameof(Grading));
    public static readonly EffectFamily Formation = new(nameof(Formation));
    public static readonly EffectFamily Optics = new(nameof(Optics));
    public static readonly EffectFamily Atmosphere = new(nameof(Atmosphere));
    public static readonly EffectFamily Warping = new(nameof(Warping));
    public static readonly EffectFamily Detail = new(nameof(Detail));
    public static readonly EffectFamily Film = new(nameof(Film));
    public static readonly EffectFamily Print = new(nameof(Print));
    public static readonly EffectFamily Video = new(nameof(Video));
    public static readonly EffectFamily Patterns = new(nameof(Patterns));

    private EffectFamily(string caption) : this(JsonNamingPolicy.KebabCaseLower.ConvertName(caption), caption) { }

    public string Caption { get; }
}
