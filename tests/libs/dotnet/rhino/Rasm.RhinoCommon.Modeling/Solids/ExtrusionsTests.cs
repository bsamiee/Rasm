using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProfileExtrusionTests {
    [Fact]
    public Task AProfileHoleStaysOpenThroughEitherSignedExtrusion()
        => Gen.Int[1, 10].Select(Gen.Bool).SampleAsync(static async (rise, negative) => {
            Plane plane = new(new Point3d(6, -4, 7), Vector3d.YAxis, Vector3d.ZAxis);
            using PolylineCurve outer = new(new Rectangle3d(plane, new Interval(0, 4), new Interval(0, 3)).ToPolyline());
            using PolylineCurve inner = new(new Rectangle3d(plane, new Interval(2, 3), new Interval(0.5, 2.5)).ToPolyline());
            double height = negative ? -rise : rise;
            using Extrusion extruded = await RhinoHost.RunAsync(new ProfileExtrusion(plane, height) { Nested = true }
                .Single(ModelGrid.Model, [outer, inner]));
            using Brep solid = extruded.ToBrep();
            Assert.NotNull(solid);
            BoundingBox bounds = solid.GetBoundingBox(accurate: true);
            Assert.True(solid.IsSolid);
            Assert.Equal(10d * rise, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(plane.Origin.X + height / 2d, bounds.Center.X, ModelGrid.Model.Absolute);
            Assert.Equal(rise, bounds.Diagonal.X, ModelGrid.Model.Absolute);
            Assert.False(solid.IsPointInside(plane.PointAt(2.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
            Assert.True(solid.IsPointInside(plane.PointAt(0.5d, 1.5d, height / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
        }, iter: 24);
}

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
