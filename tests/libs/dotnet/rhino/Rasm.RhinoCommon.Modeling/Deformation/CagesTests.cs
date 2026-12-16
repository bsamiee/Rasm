#if !WINDOWS
using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CagesTests {
    [Fact]
    public Task AnEditableCageDisplacesAnOrientedBoxByItsBernsteinWeights()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            Plane axes = new(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis);
            Box box = new(axes, new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));
            BezierVolume net = BezierVolume.Validated(2, 1, 1, toSeq(
                from t in Enumerable.Range(0, 2)
                from s in Enumerable.Range(0, 2)
                from r in Enumerable.Range(0, 3)
                let control = box.PointAt(r / 2d, s, t) + (r == 1 ? 2d : 0d) * axes.ZAxis
                select control.ToVector3D())).ThrowIfFail();
            CageDefinition cage = CageDefinition.From(box, net).ThrowIfFail();
            Point3d sample = box.PointAt(u, v, w);
            Point3d expected = sample + 4d * u * (1d - u) * axes.ZAxis;
            Seq<Point3d> editable = await RhinoHost.RunAsync(RhinoHost.Bound(
                from control in new CageControl.Volume(cage).Create()
                from moved in new Morph.Cage(control).Points(ModelGrid.Model, [sample])
                select moved));
            RhinoHost.PointsClose(expected, Assert.Single(editable), ModelGrid.Model.Absolute);
        }, iter: 16);
}
#endif
