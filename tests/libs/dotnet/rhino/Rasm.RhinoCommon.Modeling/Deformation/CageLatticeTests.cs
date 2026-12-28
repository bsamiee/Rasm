#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
#endif
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CageLatticeTests {
    private static readonly Seq<KnotVector> s_axes = Seq(
        KnotVector.Clamped(1, [0d, 1d]), KnotVector.Clamped(2, [0d, 1d]), KnotVector.Clamped(1, [0d, 1d / 3d, 2d / 3d, 1d])).Map(static axis => axis.ThrowIfFail()).Strict();

    [Theory]
    [InlineData(CageAxis.R, 0.19, 1)]
    [InlineData(CageAxis.S, 0.51, 2)]
    [InlineData(CageAxis.T, 0.87, 1)]
    [InlineData(CageAxis.T, 1d / 3d, 0)]
    public void InsertingAKnotOnAnyRationalCageAxisPreservesTheMapBetweenControlPoints(CageAxis axis, double knot, int times) {
        Seq<(int R, int S, int T)> controls = toSeq(
            from t in Enumerable.Range(0, 4)
            from s in Enumerable.Range(0, 3)
            from r in Enumerable.Range(0, 2)
            select (r, s, t));
        ControlNet net = ControlNet.Of(s_axes, controls.Map(static at => new Point3d(1 + 4 * at.R, 2 + 3 * at.S, 3 + 2 * at.T + at.R * at.S).ToVector3D()),
            controls.Map(static at => 1d + at.R + 2 * at.S + 3 * at.T)).ThrowIfFail();
        CageLattice cage = CageLattice.Validated(Transform.Identity, net).ThrowIfFail();
        CageLattice refined = cage.Refined((axis, knot, times)).ThrowIfFail();
        Assert.Equal(s_axes.Map((held, at) => held.Count + (at == (int)axis ? times : 0)), refined.Net.Axes.Map(static held => held.Count));
        double[] samples = [0d, 0.11, knot, 0.63, 1d];
        Assert.All(
            from u in samples
            from v in samples
            from w in samples
            select new Point3d(u, v, w),
            at => RhinoHost.PointsClose(cage.At(at), refined.At(at), RhinoMath.ZeroTolerance));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    public async Task ACageSectionSpansItsParallelogramAtEitherEndOfTheDomainAndRefusesAParameterPastIt(double end) {
        Point3d origin = new(1, 2, 3);
        Vector3d across = new(4, 0, 0);
        Vector3d along = new(2, 6, 0);
        Vector3d rise = new(0, 0, 8);
        CageLattice cage = CageLattice.AtRest(
            Transform.ChangeBasis(Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis, origin, across, along, rise), s_axes).ThrowIfFail();
        using NurbsSurface section = await RhinoHost.RunAsync(cage.Section(CageAxis.T, end));
        using AreaMassProperties? area = AreaMassProperties.Compute(section);
        Assert.Equal(Vector3d.CrossProduct(across, along).Length, Assert.IsType<AreaMassProperties>(area).Area, 1e-6);
        RhinoHost.PointsClose(origin + 0.5 * (across + along) + end * rise, section.PointAt(section.Domain(0).Mid, section.Domain(1).Mid), 1e-6);
        _ = await Expect.FailReasonAsync(cage.Section(CageAxis.T, end is 0d ? double.BitDecrement(end) : double.BitIncrement(end)), RhinoReason.OutOfRange);
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AnEditableCageDisplacesAnOrientedBoxByItsBernsteinWeights()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            Plane axes = new(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis);
            Box box = new(axes, new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));
            ControlNet net = ControlNet.Bezier([2, 1, 1], toSeq(
                from t in Enumerable.Range(0, 2)
                from s in Enumerable.Range(0, 2)
                from r in Enumerable.Range(0, 3)
                let control = box.PointAt(r / 2d, s, t) + (r is 1 ? 2d : 0d) * axes.ZAxis
                select control.ToVector3D())).ThrowIfFail();
            CageLattice cage = CageLattice.From(box, net).ThrowIfFail();
            Point3d sample = box.PointAt(u, v, w);
            Point3d expected = sample + 4d * u * (1d - u) * axes.ZAxis;
            Seq<Point3d> editable = await RhinoHost.RunAsync(RhinoHost.Bound(
                new Morph.Cage(cage).Control(ModelGrid.Model).Bind(control => new Morph.Cage(control).With(ModelGrid.Model, prepared => prepared.Points([sample])))));
            RhinoHost.PointsClose(expected, Assert.Single(editable), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(expected, cage.At(sample), ModelGrid.Model.Absolute);
        }, iter: 16);
#endif
}
