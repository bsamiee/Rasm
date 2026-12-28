using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepCombinationTests {
    [Fact]
    public async Task AnInvalidSheetIsRefusedByItsPositionWhileItsNeighborsJoin() {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(4, 9), new Interval(0, 3));
        using Brep first = left.ToBrep();
        Assert.NotNull(first);
        using Brep broken = left.ToBrep();
        Assert.NotNull(broken);
        using Brep last = right.ToBrep();
        Assert.NotNull(last);
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValid);
        using Partial<Shapes<Brep>> joined = await RhinoHost.RunAsync(BrepCombination.Joined.Attempt(ModelGrid.Model, [first, broken, last]));
        Assert.Equal(27d, Assert.Single(joined.Made.Values).GetArea(), 24d * ModelGrid.Model.Absolute);
        Assert.Equal(Seq(0, 2), toSeq(Assert.Single(joined.Made.Sources).Order()));
        Assert.Equal(1, Assert.Single(joined.Refused).Source);
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(BrepCombination.Joined.Run(ModelGrid.Model, [first, broken, last]), RhinoReason.Invalid)).Index);
    }
}
