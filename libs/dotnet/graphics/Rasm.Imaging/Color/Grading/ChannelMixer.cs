using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChannelMixer(Vector3 Red, Vector3 Green, Vector3 Blue, Vector3 Offset = default, bool PreserveLuminance = false)
    : IEffect<ChannelMixer>, IDomains<ChannelMixer> {
    public static ChannelMixer Default { get; } = new(Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ);

    public static Fin<ChannelMixer> Balanced(Vector3 darkest, Vector3 brightest, Gamut working)
        => from spread in Fault.Unless(Vector3.GreaterThanAll(brightest, darkest) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(brightest - darkest)), ImagingReason.Degenerate, (darkest, brightest))
           let ends = (Low: Vector3.Dot(working.Luminance, darkest), High: Vector3.Dot(working.Luminance, brightest))
           let gain = new Vector3(ends.High - ends.Low) / (brightest - darkest)
           select new ChannelMixer(gain.X * Vector3.UnitX, gain.Y * Vector3.UnitY, gain.Z * Vector3.UnitZ, new Vector3(ends.Low) - gain * darkest);

    public static Seq<DomainRule<ChannelMixer>> Domains { get; } =
        Seq<Expression<Func<ChannelMixer, Vector3>>>(static state => state.Red, static state => state.Green, static state => state.Blue, static state => state.Offset)
            .Bind(static row => DomainRule.Each(
                row, static _ => Scale.Free.Within(-2d, 2d), static channel => channel.X, static channel => channel.Y, static channel => channel.Z));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Vector3 weights = context.Working.Luminance;
        Vector3 correction = PreserveLuminance ? weights - (Red * weights.X + Green * weights.Y + Blue * weights.Z) : Vector3.Zero;
        Vector3 offset = PreserveLuminance ? Offset - new Vector3(Vector3.Dot(weights, Offset)) : Offset;
        return this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(
            Gamut.Columns(rgb => new Vector3(Vector3.Dot(Red, rgb), Vector3.Dot(Green, rgb), Vector3.Dot(Blue, rgb)) + new Vector3(Vector3.Dot(correction, rgb)))
            * Matrix4x4.CreateTranslation(offset)));
    }
}
