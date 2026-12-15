using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ChannelMixer(Vector3 Red, Vector3 Green, Vector3 Blue) : IEffect<ChannelMixer>, IDomains<ChannelMixer> {
    public static ChannelMixer Default { get; } = new(Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ);

    public static Seq<DomainRule<ChannelMixer>> Domains { get; } =
        Seq<Expression<Func<ChannelMixer, Vector3>>>(state => state.Red, state => state.Green, state => state.Blue)
            .Bind(static row => Seq(nameof(Vector3.X), nameof(Vector3.Y), nameof(Vector3.Z))
                .Map(channel => DomainRule.Of(
                    Expression.Lambda<Func<ChannelMixer, float>>(Expression.Field(row.Body, channel), row.Parameters), static _ => Scale.Free.Within(-2d, 2d))));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this == Default ? None
            : Some<PixelPass>(new PixelPass.Point(
                input, new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(Red, rgb), Vector3.Dot(Green, rgb), Vector3.Dot(Blue, rgb))))));
}
