using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WhiteBalance(Wacton.Unicolour.Temperature White) : IEffect<WhiteBalance>, IDomains<WhiteBalance> {
    public static WhiteBalance Default { get; } = new(Configuration.Default.Xyz.WhitePoint.Temperature);

    public static Seq<DomainRule<WhiteBalance>> Domains { get; } = [
        DomainRule.Of(
            static (WhiteBalance state) => state.White.Cct,
            static _ => new Scale(new Notation.Physical(UnitsNet.Units.TemperatureUnit.Kelvin)) { Curve = new ScaleCurve.Log(), Usual = Some((2500d, 10500d)) }.Within(1d, 40000d)),
        DomainRule.Of(static (WhiteBalance state) => state.White.Duv, static _ => Scale.Free.Within(-0.05d, 0.05d) with { Step = 0.0001d }),
    ];

    public static Seq<EffectLook<WhiteBalance>> Looks { get; } =
        StandardObserver.Illuminants.Map(static illuminant => new EffectLook<WhiteBalance>(illuminant.Name, Of(illuminant)));

    public static WhiteBalance Of(Illuminant illuminant) => new(illuminant.GetWhitePoint(Observer.Degree2).Temperature);

    public static Fin<WhiteBalance> Neutral(Vector3 light, Gamut working) => working.Temperature(light).Map(static white => new WhiteBalance(white));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(context.Working.Adapting(White.WhitePoint)));
}
