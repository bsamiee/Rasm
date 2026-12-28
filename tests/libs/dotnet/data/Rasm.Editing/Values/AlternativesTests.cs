using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AlternativesTests {
    private static Alternatives<ScaleCurve> Binary => new(new ScaleCurve.Log(2d));

    [Fact]
    public void ACaseChosenAgainReturnsWithTheValuesItHad()
        => Assert.Equal(new ScaleCurve.Log(2d), Binary.With(new ScaleCurve.Linear()).With(new ScaleCurve.Log()).Value);

    [Fact]
    public void ACaseGivenWithValuesOfItsOwnKeepsThose()
        => Assert.Equal(new ScaleCurve.Log(5d), Binary.With(new ScaleCurve.Linear()).With(new ScaleCurve.Log(5d)).Value);
}
