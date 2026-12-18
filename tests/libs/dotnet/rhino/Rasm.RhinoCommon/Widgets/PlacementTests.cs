using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

public sealed class PlacementTests {
    private static readonly ScalarScope s_scope = new(static (_, _) => throw new InvalidOperationException(),
        static (_, _) => throw new InvalidOperationException(), static (_, _) => false, default, 1d);

    [Fact]
    public void APolarOffsetFollowsTheLocalAxesAsTheViewportPointSizeChanges()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Fraction).Sample(static (frame, radius, share) => {
            ScalarScope scope = s_scope with { PointSize = radius };
            double angle = share * Math.Tau;
            ScalarPoint marker = ScalarPoint.Polar(frame, Scalar.PointSize, angle);
            Transform rotation = Transform.Rotation(angle, frame.ZAxis, frame.Origin);
            Point3d expected = rotation * (frame.Origin + radius * frame.XAxis);

            RhinoHost.PointsClose(expected, marker.Value(scope), RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(frame.Origin + 2d * (expected - frame.Origin), marker.Value(scope with { PointSize = 2d * radius }), RhinoMath.SqrtEpsilon);
        });

    [Theory]
    [InlineData(2)]
    [InlineData(4)]
    public void APointEditRefusesMissingAndSurplusCoordinatesBeforeWritingAnyComponent(int count)
        => Expect.FailedReason(BoundComponents.With(Point3d.Origin, toSeq(Enumerable.Range(1, count).Select(static value => (double)value))), RhinoReason.Mismatched);

    [Theory]
    [InlineData(-1d)]
    [InlineData(1.6d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.MaxValue)]
    public void AnIndexedEditRefusesAPickOutsideTheOfferedItems(double pick) => Expect.FailedReason(BoundComponents.With(value: false, Seq(pick)), RhinoReason.OutOfRange);

    [Fact]
    public void AnIndexedEditTakesTheOfferedItemNearestThePick()
        => Assert.Equal([false, false, true], Seq(0.4d, 0.5d, 0.6d).Map(static pick => BoundComponents.With(value: true, Seq(pick)).ThrowIfFail()));

    [Fact]
    public void AStringWithoutOfferedChoicesKeepsItsTextInAReadout() {
        Readout readout = new Bound<string>(new Key.Named(nameof(Readout)), nameof(Readout), Some("East wall"), static _ => unitIO);
        Assert.Equal(new ReadoutRun.Text("East wall"), Assert.Single(readout.Runs));
    }

    [Fact]
    public void IsHoldsOnlyForTheOfferedItemTheBoundCurrentlyPicks() {
        Bound<string> choice = new(new Key.Named(nameof(choice)), nameof(choice), Some("second"), static _ => unitIO) {
            Domain = new Domain<string>.Offered(Seq("first", "second")),
        };
        ScalarScope scope = s_scope with { Component = static (_, _) => 1d };

        Assert.Equal(Seq(0d, 1d, 0d), Seq("first", "second", "absent").Map(item => choice.Is(item).Value(scope)));
    }

    [Fact]
    public void AnAreaOnASideSheetTracesItsFourCornersFromTheTopLeftOfTheSheet() {
        UnitRect area = new(new UnitPoint(Fraction.Clamped(0.25f), Fraction.Clamped(0.5f)), new UnitPoint(Fraction.Clamped(0.75f), Fraction.Clamped(1f)));
        Seq<double> components = BoundComponents.Of(area).ThrowIfFail();
        Bound<UnitRect> bound = new(new Key.Named(nameof(area)), nameof(area), Some(area), static _ => unitIO);
        ScalarScope scope = s_scope with { Component = (_, index) => components[index] };
        Rectangle3d sheet = new(Plane.WorldYZ, new Interval(0d, 4d), new Interval(0d, 2d));
        Primitive.Path outline = Assert.IsType<Primitive.Path>(Assert.Single(sheet.Area(bound).Parts[0].Primitives));

        Assert.True(outline.Closed);
        Assert.Equal(Seq(new Point3d(0d, 1d, 1d), new Point3d(0d, 3d, 1d), new Point3d(0d, 3d, 0d), new Point3d(0d, 1d, 0d)),
            outline.Through.Map(corner => corner.Value(scope)));
    }
}
