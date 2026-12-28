using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AlternativesTests {
    private static Alternatives<ScaleCurve> Binary => Alternatives.Of<ScaleCurve>(new ScaleCurve.Log(2d)).ThrowIfFail();

    [Fact]
    public void ACaseChosenAgainReturnsWithTheValuesItHad()
        => Assert.Equal(new ScaleCurve.Log(2d), Binary.With(new ScaleCurve.Linear()).Bind(static held => held.With(new ScaleCurve.Log())).ThrowIfFail().Value);

    [Fact]
    public void ACaseGivenWithValuesOfItsOwnKeepsThose()
        => Assert.Equal(new ScaleCurve.Log(5d), Binary.With(new ScaleCurve.Linear()).Bind(static held => held.With(new ScaleCurve.Log(5d))).ThrowIfFail().Value);
}
