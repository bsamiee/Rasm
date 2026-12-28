using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShapesTests {
    [Fact]
    public async Task RequiringOneCurveReleasesEveryDisconnectedPieceAndReportsTheActualCount() {
        using LineCurve first = new(Point3d.Origin, new Point3d(3, 4, 0));
        using LineCurve second = new(new Point3d(20, 1, 0), new Point3d(23, 5, 0));
        using Shapes<Curve> joined = await RhinoHost.RunAsync(new CurveCombination.Joined().Run(ModelGrid.Model, [first, second]));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(joined.Only, RhinoReason.Mismatched);
        Assert.Equal(2, Assert.IsType<int>(fault.Subject));
        Assert.Collection(joined.Values, static piece => Assert.True(piece.Disposed), static piece => Assert.True(piece.Disposed));
        Assert.Equal(10d, first.GetLength() + second.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AskingForTheWholeOfAPartialResultReleasesWhatWasMadeAndNamesTheRefusedInput() {
        LineCurve made = new(Point3d.Origin, new Point3d(3, 4, 0));
        using Shapes<Curve> tried = new(made) { Refused = [(Seq(3), Fault.Of(RhinoReason.Declined, nameof(made)))] };
        Assert.Equal(Some(3), (await Expect.FailReasonAsync(tried.Whole, RhinoReason.Declined)).Index);
        Assert.True(made.Disposed);
    }

    [Fact]
    public async Task TheOnlyPieceOfAPartialResultIsNotHandedOverAsIfNothingWereMissing() {
        LineCurve made = new(Point3d.Origin, new Point3d(3, 4, 0));
        using Shapes<Curve> tried = new(made) { Refused = [(Seq(3), Fault.Of(RhinoReason.Declined, nameof(made)))] };
        Assert.Equal(Some(3), (await Expect.FailReasonAsync(tried.Only, RhinoReason.Declined)).Index);
        Assert.True(made.Disposed);
    }
}
