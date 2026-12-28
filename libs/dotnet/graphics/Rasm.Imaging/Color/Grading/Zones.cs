using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GradingStyle {
    private const float LinearShift = -0.000157849851665374f;

    public static readonly GradingStyle Log = new("log", low: 0f, high: 1f, saturationScale: 4f, encoding: None);
    public static readonly GradingStyle Linear = new(
        "linear", low: -7f, high: 7f, saturationScale: 1.4f,
        encoding: Some(LogCurve.Of(2f, Vector3.One, new(-float.Log2(Metering.MiddleGray + LinearShift)), Vector3.One, new(LinearShift), new(0.0041318374739483946f))));
    public static readonly GradingStyle Video = new("video", low: 0f, high: 1f, saturationScale: 1.25f, encoding: None);

    internal float Low { get; }
    internal float High { get; }
    public float SaturationScale { get; }
    public Option<LogCurve> Encoding { get; }
}

[Description("Gains of one zone of light, with the place it starts at and how far it runs, in the numbers of a style")]
[DefaultProperty(nameof(Master))]
public sealed record GradingRgbmsw(
    [property: Range(0.01f, 1.99f)] float Red, [property: Range(0.01f, 1.99f)] float Green, [property: Range(0.01f, 1.99f)] float Blue, [property: Range(0.01f, 1.99f)] float Master,
    [property: Range(-10f, 10f)] float Start, [property: Range(-10f, 10f)] float Width) {
    internal GradingRgbmsw(float start, float width) : this(1f, 1f, 1f, 1f, start, width) { }
}

public sealed record ToneZones(
    GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites,
    [property: Range(0.01f, 1.99f), Usual(0.5d, 1.5d)] float SContrast = 1f) : IEffect<ToneZones> {
    public static ToneZones Default { get; } = Neutral(GradingStyle.Linear);

    public static ToneZones Neutral(GradingStyle style)
        => style.Switch(
            log: static () => new ToneZones(new(0.4f, 0.4f), new(0.5f, 0f), new(0.4f, 0.6f), new(0.3f, 1f), new(0.4f, 0.5f)),
            linear: static () => new ToneZones(new(0f, 4f), new(2f, -7f), new(0f, 8f), new(-2f, 9f), new(0f, 8f)),
            video: static () => new ToneZones(new(0.4f, 0.4f), new(0.6f, 0f), new(0.4f, 0.7f), new(0.2f, 1f), new(0.5f, 0.5f)));

    public Option<ColorTransform> Graded(GradingStyle style)
        => SContrast is 1f && Seq(Blacks, Shadows, Midtones, Highlights, Whites).ForAll(static zone => (zone.Red, zone.Green, zone.Blue, zone.Master) is (1f, 1f, 1f, 1f)) ? None
            : Some(ColorTransform.Of([new ColorTransform.Tone(style, this), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))]));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Graded(GradingStyle.Linear));
}
