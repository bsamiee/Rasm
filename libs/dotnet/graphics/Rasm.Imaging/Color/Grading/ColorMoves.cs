using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorMoves(Seq<ColorAnchor> Colors) : IEffect<ColorMoves> {
    public static ColorMoves Default { get; } = new([
        new ColorAnchor(new Unicolour(ColourSpace.Rgb, 1d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 0.5d, 0d)) { Reach = Some(new Vector3(0.3f, 0.15f, 0.1f)) },
    ]);

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)][Usual(0.2d, 1d)] public Fraction Share { get; init; } = Fraction.MaxValue;

    public bool Idle => Share == Fraction.MinValue || Colors.ForAll(static anchor => anchor.From.Equals(anchor.To));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, LutSpace.Of(ColorEncoding.LinearSrgb).Around(context.Encoding, new ColorTransform.Moves(Colors.Map(static anchor => anchor.Move()), (float)Share)));
}
