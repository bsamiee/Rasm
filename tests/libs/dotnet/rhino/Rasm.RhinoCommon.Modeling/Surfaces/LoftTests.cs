using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LoftTests {

    // --- [SECTIONS]

    [Fact]
    public Task ASlopingStraightLoftHasTheAreaOfItsTrapezoid()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (bottom, top, rise, run) => {
            using LineCurve first = new(Point3d.Origin, new Point3d(bottom, 0, 0));
            using LineCurve second = new(new Point3d(0, run, rise), new Point3d(top, run, rise));
            using Brep loft = await RhinoHost.RunAsync(new Loft.Sections { Type = LoftType.Straight }
                .Run(ModelGrid.Model, [first, second]).Bind(static made => made.Only));
            double slant = double.Hypot(run, rise);
            double perimeter = bottom + top + slant + double.Hypot(slant, top - bottom);
            Assert.Equal((bottom + top) * slant / 2d, loft.GetArea(), perimeter * ModelGrid.Model.Absolute);
        }, iter: 20);

    [Fact]
    public Task ARefitSolidLoftStartedAwayFromRhinosThreadEnclosesItsFrustum()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (bottom, top, height) => {
            Assert.False(RhinoApp.IsOnMainThread);
            using ArcCurve lower = new(new Circle(Plane.WorldXY, bottom));
            using ArcCurve upper = new(new Circle(new Plane(new Point3d(0, 0, height), Vector3d.ZAxis), top));
            Loft.Sections loft = new() { Type = LoftType.Straight, Solid = true, Fit = new CurveRebuild.Refit(ModelGrid.Model.Absolute) };
            using Shapes<Brep> made = await RhinoHost.RunAsync(loft.Run(ModelGrid.Model, [lower, upper]));
            Brep solid = Assert.Single(made.Values);
            Assert.True(solid.IsSolid);
            double surface = double.Pi * ((bottom + top) * double.Hypot(height, top - bottom) + bottom * bottom + top * top);
            Assert.Equal(double.Pi * height * (bottom * bottom + bottom * top + top * top) / 3d, double.Abs(solid.GetVolume()), surface * ModelGrid.Model.Absolute);
        }, iter: 8);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task EitherLoftEndRefusesAnUnknownTangencyDirection(bool atStart) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep face = surface.ToBrep() ?? throw NotNullException.ForNullValue();
        BrepTrim trim = face.Trims[0];
        BrepEdge edge = Assert.IsType<BrepEdge>(trim.Edge);
        using LineCurve other = new(edge.PointAtStart + 3d * Vector3d.ZAxis, edge.PointAtEnd + 3d * Vector3d.ZAxis);
        LoftEnd.Tangent tangent = new(trim) { Direction = (EdgeTangentMode)int.MaxValue };
        Loft.Sections loft = atStart ? new() { Start = tangent } : new() { End = tangent };
        Seq<Curve> sections = atStart ? [edge, other] : [other, edge];
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(loft.Run(ModelGrid.Model, sections), RhinoReason.Unsupported);
        Assert.Equal(tangent.Direction, Assert.IsType<EdgeTangentMode>(fault.Subject));
    }

    // --- [RULED_LOFTS]

    [Fact]
    public async Task ARuledLoftRefusesAThirdSection() {
        using LineCurve first = new(Point3d.Origin, new Point3d(2, 0, 0));
        using LineCurve second = new(new Point3d(0, 1, 0), new Point3d(2, 1, 0));
        using LineCurve third = new(new Point3d(0, 2, 1), new Point3d(2, 2, 1));
        _ = await Expect.FailReasonAsync(new Loft.Ruled().Run(ModelGrid.Model, [first, second, third]), RhinoReason.Mismatched);
    }
}
