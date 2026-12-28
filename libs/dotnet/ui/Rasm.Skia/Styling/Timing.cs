using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Timing {
    public TimingCurve Tone { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(140), Easing.EaseOut);
    public TimingCurve Fade { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220), Easing.EaseOut);
    public TimingCurve Move { get; init; } = new TimingCurve.Spring(NodaTime.Duration.FromMilliseconds(360)) { Bounce = Bounce.Create(0.1f) };
    public TimingCurve Hue { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(600), Easing.EaseInOut);
    public TimingCurve Throw { get; init; } = new TimingCurve.Decay(NodaTime.Duration.FromMilliseconds(320));
    public HashMap<StyleRole, TimingCurve> Roles { get; init; }

    public Option<TimingCurve> For(StyleRole role) => role.Lineage.Choose(Roles.Find).Head;

    public TimingCurve For(StyleRole role, TimingCurve fallback) => For(role).IfNone(fallback);

    public Timing At(MotionLevel level)
        => level.Switch(
            this,
            full: static timing => timing,
            less: static timing => timing.Reduced(timing.Tone.Reduced(), timing.Fade.Reduced(), timing.Hue.Reduced()),
            none: static timing => timing.Reduced(TimingCurve.Instant, TimingCurve.Instant, TimingCurve.Instant));

    private Timing Reduced(TimingCurve tone, TimingCurve fade, TimingCurve hue)
        => this with { Tone = tone, Fade = fade, Move = fade, Hue = hue, Throw = fade, Roles = Roles.Map(curve => curve.Animates ? fade : TimingCurve.Instant) };
}

[SmartEnum<int>]
public sealed partial class MotionLevel {
    public static readonly MotionLevel Full = new(2);
    public static readonly MotionLevel Less = new(1);
    public static readonly MotionLevel None = new(0);

    internal MotionLevel Lower(MotionLevel other) => Get(int.Min(Key, other.Key));
}

public closed record Entrance {
    public sealed record Cut : Entrance;

    public sealed record Fade : Entrance;

    public sealed record Slide(Side From) : Entrance;

    public sealed record Grow(Key Out) : Entrance;
}
