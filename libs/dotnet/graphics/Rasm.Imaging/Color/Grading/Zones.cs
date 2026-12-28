using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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

public sealed record GradingRgbmsw(float Red, float Green, float Blue, float Master, float Start, float Width) {
    internal GradingRgbmsw(float start, float width) : this(1f, 1f, 1f, 1f, start, width) { }
}

public sealed record GradingTone(GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites, float SContrast = 1f) {
    public static GradingTone Neutral(GradingStyle style)
        => style.Switch(
            log: static () => new GradingTone(new(0.4f, 0.4f), new(0.5f, 0f), new(0.4f, 0.6f), new(0.3f, 1f), new(0.4f, 0.5f)),
            linear: static () => new GradingTone(new(0f, 4f), new(2f, -7f), new(0f, 8f), new(-2f, 9f), new(0f, 8f)),
            video: static () => new GradingTone(new(0.4f, 0.4f), new(0.6f, 0f), new(0.4f, 0.7f), new(0.2f, 1f), new(0.5f, 0.5f)));

    public Option<ColorTransform> Graded(GradingStyle style)
        => SContrast is 1f && Seq(Blacks, Shadows, Midtones, Highlights, Whites).ForAll(static zone => (zone.Red, zone.Green, zone.Blue, zone.Master) is (1f, 1f, 1f, 1f)) ? None
            : Some(ColorTransform.Of([new ColorTransform.Tone(style, this), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))]));
}

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } = [
        .. Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                static state => state.Zones.Blacks, static state => state.Zones.Shadows, static state => state.Zones.Midtones,
                static state => state.Zones.Highlights, static state => state.Zones.Whites)
            .Bind(static zone =>
                DomainRule.Each(zone, static _ => Scale.Free.Within(0.01d, 1.99d),
                    static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)
                + DomainRule.Each(zone, static _ => Scale.Free.Within(-10d, 10d), static channel => channel.Start, static channel => channel.Width)),
        DomainRule.Of(static (ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d) with { Usual = Some((0.5d, 1.5d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Zones.Graded(GradingStyle.Linear));
}
