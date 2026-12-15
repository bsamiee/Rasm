using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WhiteBalance(Temperature White) : IEffect<WhiteBalance>, IDomains<WhiteBalance> {
    public static WhiteBalance Default { get; } = new(new Unicolour(Configuration.Default, Configuration.Default.Xyz.WhitePoint.Chromaticity).Temperature);

    public static Seq<DomainRule<WhiteBalance>> Domains { get; } = [
        DomainRule.Of(
            (WhiteBalance state) => state.White.Cct,
            static _ => new Scale(new Quantity.Unit(UnitsNet.Units.TemperatureUnit.Kelvin)) { Curve = new ScaleCurve.Log() }.Within(1000d, 40000d)),
        DomainRule.Of((WhiteBalance state) => state.White.Duv, static _ => new Scale(new Quantity.Number(Places: 4)).Within(-0.05d, 0.05d)),
    ];

    public static WhiteBalance Of(Illuminant illuminant) => new(new Unicolour(Configuration.Default, illuminant.GetWhitePoint(Observer.Degree2).Chromaticity).Temperature);

    public static Fin<WhiteBalance> Neutral(Vector3 light, Gamut working) => working.Temperature(light).Map(static white => new WhiteBalance(white));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this == Default ? None : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Affine(context.Working.Adapting(White.WhitePoint))));
}
