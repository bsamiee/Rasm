using CsCheck;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CageLatticeTests {
    private static Box Oriented
        => new(new Plane(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis), new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));

    // --- [EVALUATION]

    [Fact]
    public void ALatticeAtRestLeavesEveryPointOfItsBoxInPlace()
        => Gen.Int[1, 3].Select(Gen.Int[0, 4], ModelGrid.Fraction, ModelGrid.Fraction, ModelGrid.Fraction).Sample(static (degree, extra, u, v, w) => {
            CageLattice lattice = CageLattice.Around(Oriented, (degree, degree + 1 + extra), (1, 2), (2, 4)).ThrowIfFail();
            Point3d sample = Oriented.PointAt(u, v, w);
            RhinoHost.PointsClose(sample, lattice.At(sample), ModelGrid.Model.Absolute);
        });

    [Fact]
    public void ARaisedMiddleControlLiftsAPointByItsBernsteinWeight()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).Sample(static (u, v, w) => {
            Vector3d up = Oriented.Plane.ZAxis;
            ControlNet net = ControlNet.Bezier([2, 1, 1], toSeq(
                from t in Enumerable.Range(0, 2)
                from s in Enumerable.Range(0, 2)
                from r in Enumerable.Range(0, 3)
                let control = Oriented.PointAt(r / 2d, s, t) + (r is 1 ? 2d : 0d) * up
                select control.ToVector3D())).ThrowIfFail();
            Point3d sample = Oriented.PointAt(u, v, w);
            RhinoHost.PointsClose(sample + 4d * u * (1d - u) * up, CageLattice.From(Oriented, net).ThrowIfFail().At(sample), ModelGrid.Model.Absolute);
        });

    // --- [EDITS]

    [Fact]
    public void ADraggedCornerControlCarriesPointsOfItsOwnSpanAlone()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).Sample(static (u, v, w) => {
            Vector3d pull = new(3d, -2d, 5d);
            CageLattice dragged = CageLattice.Around(Oriented, (2, 5), (2, 5), (1, 2)).Bind(lattice => lattice.Edited(((0, 0, 0), pull))).ThrowIfFail();
            double weight = double.Pow(double.Max(0d, 1d - 3d * u), 2d) * double.Pow(double.Max(0d, 1d - 3d * v), 2d) * (1d - w);
            Point3d sample = Oriented.PointAt(u, v, w);
            RhinoHost.PointsClose(sample + weight * pull, dragged.At(sample), ModelGrid.Model.Absolute);
        });

    [Fact]
    public void AControlOutsideTheLatticeRefusesTheWholeEditAtItsIndex() {
        CageLattice lattice = CageLattice.Around(Oriented, (1, 2), (1, 2), (1, 2)).ThrowIfFail();
        Fault<RhinoReason> fault = Expect.FailedReason(lattice.Edited(((1, 1, 1), Vector3d.XAxis), ((0, 2, 0), Vector3d.XAxis)), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    // --- [SECTIONS]

    [Theory]
    [InlineData(CageAxis.R, 0d)]
    [InlineData(CageAxis.S, 0.4)]
    [InlineData(CageAxis.T, 0.5)]
    [InlineData(CageAxis.T, 1d)]
    public async Task ASectionLiesWhereTheLatticeCarriesItsPlane(CageAxis axis, double at) {
        CageLattice lattice = CageLattice.Around(Oriented, (2, 4), (3, 5), (1, 3)).Bind(static rest => rest.Edited(
            ((1, 2, 1), new ControlPoint(rest.Control(1, 2, 1).ThrowIfFail().Location + 3d * Vector3d.YAxis, 2.5)),
            ((3, 4, 2), new Vector3d(-1d, 4d, 2d)))).ThrowIfFail();
        using NurbsSurface section = await RhinoHost.RunAsync(lattice.Section(axis, at));
        double[] steps = [0d, 0.2, 0.55, 1d];
        Assert.All(
            from u in steps
            from v in steps
            select (Expected: lattice.At(axis switch {
                CageAxis.R => Oriented.PointAt(at, u, v),
                CageAxis.S => Oriented.PointAt(u, at, v),
                CageAxis.T => Oriented.PointAt(u, v, at),
            }), Actual: section.PointAt(u, v)),
            static pair => RhinoHost.PointsClose(pair.Expected, pair.Actual, ModelGrid.Model.Absolute));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ASectionJustPastTheLatticeIsRefused(bool above) {
        CageLattice lattice = CageLattice.Around(Oriented, (1, 2), (1, 2), (1, 2)).ThrowIfFail();
        _ = await Expect.FailReasonAsync(lattice.Section(CageAxis.T, above ? double.BitIncrement(1d) : double.BitDecrement(0d)), RhinoReason.OutOfRange);
    }
}
