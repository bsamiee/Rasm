using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ControlMovesTests {
    private static readonly MaterialParameter.Number s_share = new() {
        Name = "share", Title = "Share", Offset = 0, Lanes = 1, Scalar = parameter_scalar.float32, Least = 0d, Most = 1d, UsualLeast = 0d, UsualMost = 1d,
    };

    [Fact]
    public void ANumberOrACurveMovesATwentiethOfItsUsualRangeToTheSideWithMoreRoomAndStaysInsideItsLimits() {
        MaterialParameter.Number narrow = s_share with { UsualLeast = 0.2, UsualMost = 0.4 };

        Assert.Equal([0.95], Moved(s_share, 1d));
        Assert.Equal([0.22], Moved(narrow, 0.21));
        Assert.Equal([0.38], Moved(narrow, 0.39));
        Assert.Equal([0.05, 0.25, 1d], Moved(s_share, 0d, 0.2, 1d));
    }

    [Fact]
    public void ACountADrawAChoiceAndASetOfFlagsTakeTheirNextValueAndNoneWhereThereIsNoOther() {
        MaterialParameter.Number count = s_share with { Scalar = parameter_scalar.uint32, Most = 4_096d, UsualLeast = 1d, UsualMost = 8d };

        Assert.Equal([2d], Moved(count, 1d));
        Assert.Equal([7d], Moved(count, 8d));
        Assert.Equal([1d], Moved(count with { Seed = true }, 0d));
        Assert.Equal([1d], Moved(Choice(0L, 1L, 2L), 0d));
        Assert.Equal([0d], Moved(Choice(0L, 1L, 2L), 2d));
        Assert.Equal([5d], Moved(Choice(1L, 4L) with { Flags = true }, 1d));
        Assert.Empty(Moved(Choice(0L), 0d));
    }

    // --- [FIXTURES]

    private static MaterialParameter.Choice Choice(params Seq<long> values)
        => new("laid", values.Map(static value => new MaterialCase($"case {value}", $"Case {value}", value)).Strict()) {
            Name = "laid", Title = "Laid", Offset = 0, Lanes = 1, Scalar = parameter_scalar.uint32,
        };

    private static Seq<double> Moved(MaterialParameter.Valued parameter, params Seq<double> points)
        => parameter.Moved(points.Map(static point => Seq(point)).Strict(), 1d / 20d)
            .Map(static found => found.Values.Map(static lanes => double.Round(lanes[0], 12)).Strict()).IfNone([]);
}
