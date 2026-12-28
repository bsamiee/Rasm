using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShapesTests {
    [Fact]
    public async Task RequiringOneCurveReleasesEveryPieceAndReportsTheActualCount() {
        LineCurve first = new(Point3d.Origin, new Point3d(3, 4, 0));
        LineCurve second = new(new Point3d(20, 1, 0), new Point3d(23, 5, 0));
        using Shapes<Curve> pieces = new(first, second);
        Assert.Equal(2, (await Expect.FailReasonAsync(pieces.Only, RhinoReason.Mismatched)).Subject);
        Assert.True(first.Disposed && second.Disposed);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APartialResultIsNeverHandedOverAsIfNothingWereMissing(bool single) {
        LineCurve made = new(Point3d.Origin, new Point3d(3, 4, 0));
        using Shapes<Curve> tried = new(made) { Refused = [(Seq(3), Fault.Of(RhinoReason.Declined, nameof(made)))] };
        Assert.Equal(Some(3), (await Expect.FailReasonAsync(single ? tried.Only.Map(unit) : tried.Whole.Map(unit), RhinoReason.Declined)).Index);
        Assert.True(made.Disposed);
    }
}
