using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutlineSolidTests {
    private static readonly ArcPolygon s_plate = new(ArcPolygon.Rectangle(-2d, -1.5d, 2d, 1.5d).Shell, [[new(new(-1d, 0d), 1d), new(new(1d, 0d), 1d)]]);

    [Fact]
    public Task APlateKeepsItsRoundHoleThroughEitherSignedDepthAndWidensWithIt()
        => Gen.Int[1, 10].Select(Gen.Bool, Gen.Int[0, 5]).SampleAsync(static async (depth, negative, tenths) => {
            Plane frame = new(new Point3d(6d, -4d, 7d), Vector3d.YAxis, Vector3d.ZAxis);
            double through = negative ? -depth : depth;
            double widened = 1d + tenths / 10d;
            OutlineSolid straight = new(frame, new Interval(0d, through)) { Scale = 2d };
            using Brep solid = await RhinoHost.RunAsync((tenths is 0 ? straight : straight with {
                Drafted = Some<Func<ArcPolygon, double, ArcPolygon>>((outline, distance) => outline.Placed(0d, double.Lerp(1d, widened, distance / through))),
            }).Run(ModelGrid.Model, s_plate));
            Assert.True(solid.IsValidWithLog(out string log), log);
            Assert.True(solid.IsSolid);
            Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
            Assert.Equal(4d * (12d - double.Pi) * depth * (1d + widened + widened * widened) / 3d, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            Assert.False(solid.IsPointInside(frame.PointAt(0d, 0d, through / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
            Assert.True(solid.IsPointInside(frame.PointAt(3.5d, 2.5d, through / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
        }, iter: 24);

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
    public async Task ADraftThatLosesAHoleIsRefused()
        => _ = await Expect.FailReasonAsync(new OutlineSolid(Plane.WorldXY, new Interval(0d, 1d)) {
            Drafted = Some<Func<ArcPolygon, double, ArcPolygon>>(static (outline, _) => new ArcPolygon(outline.Shell)),
        }.Run(ModelGrid.Model, s_plate), RhinoReason.Mismatched);
}
