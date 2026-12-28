using System.ComponentModel;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record GradingStyle {
    [Description("Whether light is graded in stops, in place of the codes of a picture")]
    public bool Stops => Style is GradingStyleCode.Linear;

    [Description("Levels a curve is drawn between")]
    internal (float Low, float High) Levels => Stops ? (-7f, 7f) : (0f, 1f);
}

[DefaultProperty(nameof(Master))]
public sealed partial record ToneZone;

public sealed partial record ToneZones : IEffect<ToneZones> {
    [Description("Zones that change nothing, where those of a style lie")]
    public static ToneZones Neutral(GradingStyle style)
        => style.Style switch { GradingStyleCode.Log => Log, GradingStyleCode.Linear => Linear, GradingStyleCode.Video => Video };

    public Option<ColorTransform> Graded(GradingStyle style)
        => Contrast is 1f && Seq(Blacks, Shadows, Midtones, Highlights, Whites).ForAll(static zone => (zone.Red, zone.Green, zone.Blue, zone.Master) is (1f, 1f, 1f, 1f)) ? None
            : Some(ColorTransform.Of([new ColorTransform.Tone(style, this), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))]));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Graded(GradingStyle.Linear));
}

[Description("Dim light as the eye sees it by night: colors fade as its rods take over, blue looks brighter than red, and what is left takes one cold cast")]
public sealed partial record NightSight : IEffect<NightSight> {
    public bool Idle => Share is 0f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, new ColorTransform.Night(this, context.Working));
}
