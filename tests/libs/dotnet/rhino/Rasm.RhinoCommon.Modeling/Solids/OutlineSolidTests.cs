using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutlineSolidTests {
    [Fact]
    public Task ADoorwayHasOneFaceForItsJambsAndHeadWhicheverCornerIsGivenFirst()
        => Gen.Int[0, 3].Select(Gen.Bool).SampleAsync(static async (first, widened) => {
            Seq<ArcVertex> corners = [new(new(1d, 1d), 1d), new(new(-1d, 1d)), new(new(-1d, -1d)), new(new(1d, -1d))];
            using Brep solid = await RhinoHost.RunAsync(new OutlineSolid(Plane.WorldXY, new Interval(0d, 3d)) {
                Drafted = widened ? Some<Func<ArcPolygon, double, ArcPolygon>>(static (outline, distance) => outline.Placed(0d, 1d + distance / 10d)) : None,
            }.Run(ModelGrid.Model, new ArcPolygon((corners.Skip(first) + corners.Take(first)).Strict())));
            Assert.True(solid.IsSolid);
            Assert.Equal(4, solid.Faces.Count);
        }, iter: 16);

    [Fact]
    public async Task ADraftThatLosesAHoleIsRefused() {
        ArcPolygon plate = new(ArcPolygon.Rectangle(-2d, -1.5d, 2d, 1.5d).Shell, [[new(new(-1d, 0d), 1d), new(new(1d, 0d), 1d)]]);
        OutlineSolid drafted = new(Plane.WorldXY, new Interval(0d, 1d)) {
            Drafted = Some<Func<ArcPolygon, double, ArcPolygon>>(static (outline, _) => new ArcPolygon(outline.Shell)),
        };
        _ = await Expect.FailReasonAsync(drafted.Run(ModelGrid.Model, plate), RhinoReason.Mismatched);
    }
}
