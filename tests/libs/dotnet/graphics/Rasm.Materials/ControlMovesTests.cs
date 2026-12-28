using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ControlMovesTests {
    private const double Part = 1d / 20d;

    private static readonly MaterialParameter.Number s_share = new() {
        Name = "share", Title = "Share", Offset = 0, Lanes = 1, Scalar = parameter_scalar.float32, Least = 0d, Most = 1d, UsualLeast = 0d, UsualMost = 1d,
    };

    public static TheoryData<double, double, double, double> Numbers => new() {
        { 1d, 0d, 1d, 0.95 },
        { 0d, 0d, 1d, 0.05 },
        { 0.39, 0.2, 0.4, 0.38 },
        { 0.21, 0.2, 0.4, 0.22 },
    };

    [Theory]
    [MemberData(nameof(Numbers))]
    public void ANumberMovesATwentiethOfItsUsualRangeToTheSideWithMoreRoom(double value, double low, double high, double expected) {
        (Seq<Seq<double>> values, double times) = Moved(s_share with { UsualLeast = low, UsualMost = high }, [value]);

        Assert.Equal(expected, values[0][0], 1e-12);
        Assert.Equal(20d, times, 1e-12);
    }

    [Fact]
    public void PointsOfACurveMoveToOneSideAndTheOneAtTheLimitStays()
        => Assert.Equal(Seq(Seq(0.05), Seq(0.25), Seq(1d)), Moved(s_share, [0d], [0.2], [1d]).Values.Map(static lanes => lanes.Map(static lane => double.Round(lane, 12))));

    [Fact]
    public void CountsDrawsAndChoicesTakeTheirNextValue() {
        MaterialParameter.Number count = s_share with { Scalar = parameter_scalar.uint32, Most = 4_096d, UsualLeast = 1d, UsualMost = 8d };
        MaterialParameter.Choice laid = Choice(0L, 1L, 2L);

        Assert.Equal((2d, 1d), Single(count, 1d));
        Assert.Equal((7d, 1d), Single(count, 8d));
        Assert.Equal((1d, 1d), Single(count with { Seed = true }, 0d));
        Assert.Equal((1d, 1d), Single(laid, 0d));
        Assert.Equal((0d, 1d), Single(laid, 2d));
        Assert.Equal((5d, 1d), Single(Choice(1L, 4L) with { Flags = true }, 1d));
        Assert.True(Choice(0L).Moved([[0d]], Part).IsNone);
    }

    [Fact]
    public void WhiteDarkensAndBlackLightensByATwentiethOfOklabLightness() {
        MaterialParameter.Color color = new() { Name = "color", Title = "Color", Offset = 0, Lanes = 3, Scalar = parameter_scalar.float32, Least = 0d, Most = 1d };
        double darker = double.Pow(0.95, 3d);
        double lighter = double.Pow(0.05, 3d);

        Assert.All(Moved(color, [1d, 1d, 1d]).Values[0], lane => Assert.Equal(darker, lane, 1e-4));
        Assert.All(Moved(color, [0d, 0d, 0d]).Values[0], lane => Assert.Equal(lighter, lane, 1e-6));
    }

    // --- [FIXTURES]

    private static MaterialParameter.Choice Choice(params Seq<long> values)
        => new("laid", values.Map(static value => new MaterialCase($"case {value}", $"Case {value}", value)).Strict()) {
            Name = "laid", Title = "Laid", Offset = 0, Lanes = 1, Scalar = parameter_scalar.uint32,
        };

    private static (Seq<Seq<double>> Values, double Times) Moved(MaterialParameter.Valued parameter, params Seq<Seq<double>> held)
        => parameter.Moved(held, Part).IfNone(static () => throw new InvalidOperationException(nameof(ControlMoves.Moved)));

    private static (double Value, double Times) Single(MaterialParameter.Valued parameter, double value) => Moved(parameter, [value]) switch { var (values, times) => (values[0][0], times) };
}
