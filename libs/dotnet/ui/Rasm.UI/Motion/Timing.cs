using Rasm.UI.Editing;
using Rasm.UI.Layout;

namespace Rasm.UI.Motion;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Timing {
    private static readonly TimingCurve s_cut = new TimingCurve.Instant();

    public TimingCurve Tone { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(140), Easing.EaseOut);
    public TimingCurve Fade { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220), Easing.EaseOut);
    public TimingCurve Move { get; init; } = new TimingCurve.Spring(NodaTime.Duration.FromMilliseconds(360)) { Bounce = 0.1f };
    public TimingCurve Hue { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(600), Easing.EaseInOut);
    public TimingCurve Throw { get; init; } = new TimingCurve.Decay(NodaTime.Duration.FromMilliseconds(320));

    public Timing At(MotionLevel level)
        => level.Switch(
            this,
            full: static timing => timing,
            less: static timing => timing with { Move = timing.Fade, Throw = timing.Fade },
            none: static _ => new Timing { Tone = s_cut, Fade = s_cut, Move = s_cut, Hue = s_cut, Throw = s_cut });
}

[SmartEnum<int>]
public sealed partial class MotionLevel {
    public static readonly MotionLevel Full = new(2), Less = new(1), None = new(0);
}

public closed record Entrance {
    public sealed record Cut : Entrance;

    public sealed record Fade : Entrance;

    public sealed record Slide(Side From) : Entrance;

    public sealed record Grow(Key Out) : Entrance;
}
