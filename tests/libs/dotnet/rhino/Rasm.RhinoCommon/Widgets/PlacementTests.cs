using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlacementTests {
    private static Bound<T> Held<T>(string name, T value) where T : notnull => new(new Key.Named(name), name, Some(value), static _ => unitIO);

    // --- [MOTIONS]

    [Fact]
    public void TwoAxisMotionsComposeInFrameOrderAndLeaveTheSkippedScaleAxisAlone()
        => ModelGrid.Frame.Select(ModelGrid.Point).Sample(static (frame, point) => {
            Interval angles = new(0.4d, -0.7d);
            Interval factors = new(3d, 6d);
            Point3d Placed(PartMotion motion) => motion.Placed(ScalarScope.Still).ThrowIfFail() * point;
            Transform turn = Transform.Rotation(angles.T0, frame.XAxis, frame.Origin) * Transform.Rotation(angles.T1, frame.ZAxis, frame.Origin);

            RhinoHost.PointsClose(turn * point, Placed(new PartMotion.Rotate(Held(nameof(angles), angles), frame) { Axes = Axes.ZX }), RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(Transform.Scale(frame, factors.T0, 1d, factors.T1) * point,
                Placed(new PartMotion.Scale(Held(nameof(factors), factors), frame, Axes.ZX)), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void APlaneDragTurnsAroundItsOwnAxesAndScalesFromTheStatedPivot()
        => ModelGrid.Frame.Sample(static frame => {
            Plane pose = frame with { Origin = frame.PointAt(2d, 4d, 5d) };
            Bound<Plane> bound = Held(nameof(pose), pose);
            Plane Moved(PartMotion motion, Point3d start, Point3d end) => motion.Moved(ScalarScope.Still, start, end).Bind(values => BoundComponents.With(pose, values)).ThrowIfFail();
            Point3d scaled = frame.Origin + 2d * (pose.Origin - frame.Origin);
            Plane moved = Moved(new PartMotion.Scale(bound, frame, Axes.XYZ), pose.Origin, scaled);

            RhinoHost.PointsClose(scaled, moved.Origin, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(scaled + pose.XAxis, moved.PointAt(1d, 0d), RhinoMath.SqrtEpsilon);
            Point3d start = pose.PointAt(0d, 1d);
            Point3d end = Transform.Rotation(0.5d, pose.XAxis, pose.Origin) * start;
            Assert.All(Seq(Axes.XY, Axes.XYZ), axes => {
                Plane turned = Moved(new PartMotion.Rotate(bound, frame) { Axes = axes }, start, end);

                RhinoHost.PointsClose(pose.Origin, turned.Origin, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(end, turned.PointAt(0d, 1d), RhinoMath.SqrtEpsilon);
            });
        });

    [Fact]
    public void APlaneTurnsAboutAPivotAwayFromItsOriginAndStaysPutUntilItIsTurned()
        => ModelGrid.Frame.Sample(static frame => {
            Point3d pivot = frame.PointAt(2d, 1d);
            PartMotion turn = new PartMotion.Rotate(Held(nameof(frame), frame), frame) { Origin = Some<ScalarPoint>(pivot) };
            Plane turned = turn.Moved(ScalarScope.Still, pivot + frame.XAxis, pivot + frame.YAxis).Bind(values => BoundComponents.With(frame, values)).ThrowIfFail();

            RhinoHost.PointsClose(frame.Origin, turn.Placed(ScalarScope.Still).ThrowIfFail() * frame.Origin, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(frame.PointAt(3d, -1d), turned.Origin, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(turned.Origin + frame.YAxis, turned.PointAt(1d, 0d), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void AShareOfTheTravelReadsTheSameValueBackWithoutAnUpperLimit() {
        Bound<double> length = Held(nameof(length), 3d) with { Domain = new Domain<double>.Measured(Scale.Length.Above(0d)) };
        PartMotion half = new PartMotion.Translate(length, Plane.WorldXY, Axes.X).Times(0.5d);

        RhinoHost.PointsClose(new Point3d(1.5d, 0d, 0d), half.Placed(ScalarScope.Still).ThrowIfFail() * Point3d.Origin, RhinoMath.SqrtEpsilon);
        Assert.Equal(5d, Assert.Single(half.Moved(ScalarScope.Still, Point3d.Origin, new Point3d(1d, 0d, 0d)).ThrowIfFail()), RhinoMath.SqrtEpsilon);
    }

    // --- [COORDINATES]

    [Fact]
    public void APolarOffsetFollowsTheLocalAxesAsTheViewportPointSizeChanges()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Fraction).Sample(static (frame, radius, share) => {
            ScalarScope scope = ScalarScope.Still with { PointSize = radius };
            double angle = share * double.Tau;
            ScalarPoint marker = ScalarPoint.Polar(frame, Scalar.PointSize, angle);
            Point3d expected = new Circle(frame, radius).PointAt(angle);

            RhinoHost.PointsClose(expected, marker.Value(scope), RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(frame.Origin + 2d * (expected - frame.Origin), marker.Value(scope with { PointSize = 2d * radius }), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void AnAreaOnASideSheetTracesItsFourCornersFromTheTopLeftOfTheSheet() {
        UnitRect area = new(new UnitPoint(Fraction.Clamped(0.25f), Fraction.Clamped(0.5f)), new UnitPoint(Fraction.Clamped(0.75f), Fraction.Clamped(1f)));
        Rectangle3d sheet = new(Plane.WorldYZ, new Interval(0d, 4d), new Interval(0d, 2d));
        Primitive.Path outline = Assert.IsType<Primitive.Path>(Assert.Single(sheet.Area(Held(nameof(area), area)).Parts[0].Primitives));

        Assert.True(outline.Closed);
        Assert.Equal(Some(area.Low), sheet.CoordinatesAt(sheet.PointAt(area.Low)));
        Assert.Equal(Some(area.High), sheet.CoordinatesAt(sheet.PointAt(area.High)));
        Assert.Equal(Seq(new Point3d(0d, 1d, 1d), new Point3d(0d, 3d, 1d), new Point3d(0d, 3d, 0d), new Point3d(0d, 1d, 0d)),
            outline.Through.Map(static corner => corner.Value(ScalarScope.Still)));
    }

    // --- [BOUND_VALUES]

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
        Readout readout = Held(nameof(Readout), "East wall");
        Assert.Equal(new ReadoutRun.Text("East wall"), Assert.Single(readout.Runs));
    }

    [Fact]
    public void IsHoldsOnlyForTheOfferedItemTheBoundCurrentlyPicks() {
        Bound<string> choice = Held(nameof(choice), "second") with { Domain = new Domain<string>.Offered(Seq("first", "second")) };
        Assert.Equal(Seq(0d, 1d, 0d), Seq("first", "second", "absent").Map(item => choice.Is(item).Value(ScalarScope.Still)));
    }
}
