using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Levels(
    [property: Description("Scene light that becomes black")][property: Range(-1f, 1f)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white")][property: Range(-8f, 8f)] float White = 0f) : IEffect<Levels>, IDomains<Levels> {
    public static Seq<DomainRule<Levels>> Domains { get; } = [
        DomainRule.Of(static (Levels state) => state.Black, static _ => Scale.Free.Within(-1d, 1d) with { Usual = Some((-0.2d, 0.2d)) }),
    ];

    public static Levels Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this == Default ? Option<EffectResult>.None
            : from gain in Fault.Unless(float.IsFinite(Black), ImagingReason.Range, Black).Map(_ => float.Exp2(-White))
              let offset = -Black * gain
              from finite in Fault.Unless(float.IsNormal(gain) && float.IsFinite(offset), ImagingReason.Range, White)
              select EffectResult.Graded(input,
                  new ColorTransform.Affine(Matrix4x4.CreateScale(gain) * Matrix4x4.CreateTranslation(new Vector3(offset))));
}
