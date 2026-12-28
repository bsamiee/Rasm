using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AxialAberration : IEffect<AxialAberration>, IDomains<AxialAberration> {
    public static Seq<DomainRule<AxialAberration>> Domains { get; } = [
        DomainRule.Of(static (AxialAberration state) => state.Radius.Value, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static AxialAberration Default { get; } = new();

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(20d));
    public Iris Aperture { get; init; } = Defocus.Default.Aperture;
    [Range(0d, 1d)] public float Red { get; init; } = 0.5f;
    [Range(0d, 1d)] public float Green { get; init; }
    [Range(0d, 1d)] public float Blue { get; init; } = 1f;

    bool IEffect<AxialAberration>.Idle => (float)Radius.Value is 0f || Aperture.Obstruction is 1f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Varied(input, Radius)
            .Bind(radius => Bokeh.Uniform(input, context.Extent, new BokehShape(Aperture), radius, WrapMode.Clamp, new Vector4(Red, Green, Blue, 0f)))
            .Map(static pass => Some<EffectResult>(pass));
}
