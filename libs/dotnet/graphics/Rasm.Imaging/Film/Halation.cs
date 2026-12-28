using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Halation(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 0.65f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.15f)
    : IEffect<Halation>, IDomains<Halation> {
    public static Seq<DomainRule<Halation>> Domains { get; } = [
        DomainRule.Of(static (Halation state) => state.Radius, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static Halation Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(64d * 0.2d));
    [Range(0d, 1d)] public float Strength { get; init; } = 0.24f;
    [Description("Red layer reach as a share of the radius")][Range(0d, 1d)] public float Red { get; init; } = 1f;
    [Description("Green layer reach as a share of the radius")][Range(0d, 1d)] public float Green { get; init; } = 0.35f;
    [Description("Blue layer reach as a share of the radius")][Range(0d, 1d)] public float Blue { get; init; }
    public Unicolour Color { get; init; } = new(ColourSpace.RgbLinear, 1d);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    bool IEffect<Halation>.Idle => (float)Radius is 0f || Strength is 0f || (Red, Green, Blue) is (0f, 0f, 0f);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(
               Threshold is >= 0f and < float.PositiveInfinity && Knee is >= 0f and < float.PositiveInfinity && Strength is >= 0f and <= 1f
               && Red is >= 0f and <= 1f && Green is >= 0f and <= 1f && Blue is >= 0f and <= 1f,
               ImagingReason.Range, (Threshold, Knee, Strength, Red, Green, Blue))
           from masks in From.Masks(input, context)
           let bright = Glare.Bright(input, Threshold, Knee, masks)
           let tint = Strength * context.Working.Linear(Color).AsVector3()
           let sigma = Radius.Pixels(context.Canvas) / 3d
           let grouped = Seq((Reach: Red, Channel: Vector3.UnitX), (Reach: Green, Channel: Vector3.UnitY), (Reach: Blue, Channel: Vector3.UnitZ))
               .Filter(static layer => layer.Reach > 0f)
               .Fold(Map<float, Vector3>(), static (held, layer) => held.AddOrUpdate(layer.Reach, existing => existing + layer.Channel, layer.Channel))
           select grouped.Fold(Option<Picture>.None, (sum, reach, channel) => {
               Picture layer = new Picture.Point(
                   new Picture.Filtered(bright, new ImageFilter.Gaussian(sigma * reach, WrapMode.Clamp)),
                   new ColorTransform.Affine(Matrix4x4.CreateScale(reach * tint * channel)));
               return Some(sum.Match(Some: held => BlendingMode.Normal.Composite(held, layer, 1f, [], AlphaComposition.Plus), None: () => layer));
           }).Map(static EffectResult (light) => new EffectResult.Light(light));
}
