using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MorphTests {

    [Fact]
    public void RetargetedPreservesC1PositionAndVelocityContinuity() {
        TimingCurve.Spring curve = new(NodaTime.Duration.FromMilliseconds(400)) { Rest = Factor.Validated(1e-4f).ThrowIfFail() };
        Morph<Fraction> initial = new(Fraction.MinValue, Fraction.MaxValue, NodaTime.Duration.Zero, curve);
        NodaTime.Duration cut = NodaTime.Duration.FromMilliseconds(120);

        float posBefore = (float)initial.At(cut);
        const double Delta = 1e-3d;
        double velBefore = ((float)initial.At(cut + NodaTime.Duration.FromSeconds(Delta)) - (float)initial.At(cut - NodaTime.Duration.FromSeconds(Delta))) / (2d * Delta);

        Morph<Fraction> retargeted = initial.Retargeted(Fraction.MinValue, cut, curve);
        float posAfter = (float)retargeted.At(cut);
        double velAfter = ((float)retargeted.At(cut + NodaTime.Duration.FromSeconds(Delta)) - posAfter) / Delta;

        Assert.Equal(posBefore, posAfter, precision: 4);
        Assert.InRange(double.Abs(velAfter - velBefore), 0d, 0.25d);
    }
}
