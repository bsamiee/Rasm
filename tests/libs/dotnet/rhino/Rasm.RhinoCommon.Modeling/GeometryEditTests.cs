using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeometryEditTests {
    [Fact]
    public async Task ARejectedDomainRollsBackAnEarlierReversalAndIdentifiesTheFailingStep() {
        using PolyCurve path = new();
        Assert.True(path.Append(new Line(Point3d.Origin, new Point3d(4, 0, 0))));
        Assert.True(path.Append(new Line(new Point3d(4, 0, 0), new Point3d(4, 6, 0))));
        Interval original = path.Domain;
        Recipe<Curve> edit = new(new CurveEdit.Reverse(), new CurveEdit.Reparameterize(new Interval(5, 1)));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(edit.Run(ModelGrid.Model, path), RhinoReason.Declined);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(original, path.Domain);
        Assert.Equal(Point3d.Origin, path.PointAtStart);
        Assert.Equal(new Point3d(4, 6, 0), path.PointAtEnd);
        Assert.Equal(new Point3d(4, 0, 0), path.PointAt(path.SegmentDomain(1).T0));
    }

    [Fact]
    public Task CurveEditsComposeInOrderAndLeaveTheBorrowedCurveAliveEvenWhenTheyCancelOut()
        => Gen.Int[0, 2].Array[0, 9].Select(ModelGrid.Point, ModelGrid.Size).SampleAsync(static async (steps, origin, width) => {
            using LineCurve source = new(origin, origin + width * Vector3d.XAxis);
            Transform turn = Transform.Rotation(double.Pi / 2d, Vector3d.ZAxis, Point3d.Origin);
            Transform slide = Transform.Translation(7, -2, 3);
            GeometryEdit<Curve>[] edits = [new CurveEdit.Reverse(), new Transformed<Curve>(turn), new Transformed<Curve>(slide)];
            Recipe<Curve> recipe = new(toSeq(steps.Select(index => edits[index])));
            Point3d Expected(Point3d point)
                => steps.Aggregate(point, static (at, step) => step switch {
                    1 => new Point3d(-at.Y, at.X, at.Z),
                    2 => new Point3d(at.X + 7d, at.Y - 2d, at.Z + 3d),
                    _ => at,
                });
            bool reversed = int.IsOddInteger(steps.Count(static step => step is 0));
            Point3d end = origin + width * Vector3d.XAxis;
            using (Curve result = await RhinoHost.RunAsync(recipe.Run(ModelGrid.Model, source).Bind(static made => made.Only))) {
                RhinoHost.PointsClose(Expected(reversed ? end : origin), result.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(Expected(reversed ? origin : end), result.PointAtEnd, ModelGrid.Model.Absolute);
                Assert.True(result.Reverse());
            }

            Assert.Equal(origin, source.PointAtStart);
            Assert.Equal(end, source.PointAtEnd);
        });
}
