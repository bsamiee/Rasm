using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using CsCheck;
using Rasm.Masonry;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Xunit;

namespace Arches.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class Springings {
    internal static ArchSpan Span { get; } = ArchSpan.Create(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis);
    internal static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchTests {
    [Fact]
    public void ASpanWithoutTwoFeetApartAndANormalAcrossThemIsRefused() {
        Seq<(Point3d End, Vector3d Normal)> refused = [
            (new(1e-13, 0d, 0d), Vector3d.ZAxis), (new(10d, 0d, 0d), new(1d, 0d, 1e-13)), (new(10d, 0d, 0d), Vector3d.Zero),
            (Point3d.Unset, Vector3d.ZAxis), (new(10d, 0d, 0d), Vector3d.Unset),
        ];
        Assert.All(refused, static span => Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, span.End, span.Normal), ArchReason.Degenerate));
    }

    // --- [TRANSFORMS]

    [Fact]
    public void AMotionThatFlattensAnArchOrBendsItsStonesIsRefused() {
        Arch stones = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) };
        Seq<(Arch Arch, Transform Motion, ArchReason Reason)> refused = [
            (stones, Transform.Scale(Plane.WorldXY, 0d, 1d, 1d), ArchReason.Degenerate),
            (stones, Transform.Scale(Plane.WorldXY, 1d, 0d, 1d), ArchReason.Degenerate),
            (stones, Transform.Scale(Plane.WorldXY, 1d, 1d, 0d), ArchReason.Degenerate),
            (stones, Transform.Scale(Plane.WorldXY, 2d, 3d, 1d), ArchReason.ShapeChanged),
            (Springings.Semicircle, Transform.Shear(Plane.WorldXY, Vector3d.XAxis, Vector3d.XAxis + Vector3d.YAxis, Vector3d.ZAxis), ArchReason.ShapeChanged),
        ];
        Assert.All(refused, static row => Expect.FailedReason(ArchObjects.Definition.Transformed(row.Arch, row.Motion), row.Reason));
    }

    [Theory]
    [InlineData(nameof(ArchType.Semicircular), nameof(ArchType.Elliptical))]
    [InlineData(nameof(ArchType.Parabolic), nameof(ArchType.Parabolic))]
    public void AnUnevenStretchTurnsAHalfCircleIntoAnEllipseAndKeepsAParabola(string type, string stretched) {
        Arch arch = new(ArchShape.First(ArchType.Get(type)), Springings.Span) { Stilt = 1d };
        Transform stretch = Transform.Scale(Plane.WorldXY, 2d, 3d, 1d);
        Arch moved = ArchObjects.Definition.Transformed(arch, stretch).ThrowIfFail();
        Assert.Equal(ArchType.Get(stretched), moved.Shape.Type);
        RhinoHost.PointsClose(stretch * arch.Span.Start, moved.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Span.End, moved.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Top, moved.Top, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void ReflectingAScaledRingKeepsTheMappedSpringingsAndPlacesTheDepthOnTheMappedSide()
        => Gen.Int[2, 5].Select(Gen.Int[2, 7], ModelGrid.Offset).Sample(static (across, through, offset) => {
            ArchRing original = new(1d, 2d) { Count = 7, KeyWidth = 1.4, Keystone = true, Projection = 0.2, Joint = 0.015, LeftJamb = 0.15 };
            Arch arch = new(ArchShape.First(ArchType.Segmental).Risen(-0.25), ArchSpan.Create(new(-3d, 1d, 4d), new(9d, 1d, 4d), Vector3d.ZAxis)) { Stilt = 0.7, Ring = original };
            Transform motion = Transform.Translation(offset) * Transform.Scale(Plane.WorldXY, across, across, -through);
            Arch moved = ArchObjects.Definition.Transformed(arch, motion).ThrowIfFail();
            ArchRing ring = moved.Ring.ToFin().ThrowIfFail();
            RhinoHost.PointsClose(motion * arch.Span.Start, moved.Span.Start, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * arch.Span.End, moved.Span.End, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * arch.AtDepth(original.Depth)(arch.Top), moved.AtDepth(ring.Depth)(moved.Top), ModelGrid.Model.Absolute);
            Assert.Equal(across, ring.Crown, 1e-9);
            Assert.Equal(0.015 * across, ring.Joint, 1e-9);
            Assert.Equal((7, 1.4), (ring.Count, ring.KeyWidth));
        }, iter: 48);

    // --- [PLACEMENT]

    [Fact]
    public void AFlippedCenteredPlacementUsesTheFullTypedSpanAndCapsStoneDepthInMetres()
        => ModelGrid.Point.Select(Gen.Int[1, 12], Gen.OneOf(1d, 0.001, 0.0254)).Sample(static (pick, metres, conversion) => {
            PlacementSession placing = PlacementSession.First(ArchType.Semicircular) with {
                BothSides = true,
                Flip = true,
                Stones = true,
                Plane = ArchPlane.CPlane,
                Metres = conversion,
                Site = new PlacementSite.Springing(new ArchGround(pick, new ViewFrame(new ViewportTarget.Active(), Plane.WorldYZ) { Direction = -Vector3d.XAxis }, None)),
            };
            Arch placed = ArchParameters.BothFeet.Written(placing.Begun.ThrowIfFail(), metres).ThrowIfFail().Arch;
            double half = metres / (2d * conversion);
            RhinoHost.PointsClose(pick - Vector3d.YAxis * half, placed.Span.Start, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(pick + Vector3d.YAxis * half, placed.Span.End, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(pick - Vector3d.ZAxis * half, placed.Top, ModelGrid.Model.Absolute);
            Assert.Equal(double.Min(0.8, metres / 4d), placed.Ring.ToFin().ThrowIfFail().Depth * conversion, 1e-9);
        }, iter: 48);

    [Fact]
    public void FacingTakesThePickedPlaneEvenInTopViewAndPointsTheStonesAwayFromTheEye() {
        Plane face = new(Point3d.Origin, -Vector3d.YAxis, Vector3d.ZAxis);
        ViewFrame view = new(new ViewportTarget.Active(), Plane.WorldXY) { Direction = new Vector3d(-1d, 0d, -4d) };
        PlacementSession placing = PlacementSession.First(ArchType.Semicircular) with {
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin, view, Some((face.Origin, face)))),
            Stones = true,
        };
        Arch arch = ArchParameters.Span.Written(placing.Begun.ThrowIfFail(), 4d).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, 4d, 0d), arch.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(0d, 2d, 2d), arch.Top, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(-1d, 2d, 2d), arch.Top + arch.Inward, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void AFlatArchKeepsItsLeastThicknessInMetresUnlessTheLastOneWasThinner() {
        PlacementSession placing = PlacementSession.First(ArchType.Flat) with { Stones = true, Metres = 0.001 };
        Arch arch = new(ArchShape.First(ArchType.Flat), Springings.Span.Reaching(1200d).ThrowIfFail());
        Assert.Equal(220d, placing.Proportioned(arch).State.Ring, 1e-9);
        Assert.Equal(120d, placing.Remembered(arch with { Ring = new ArchRing(120d, 300d) }).Proportioned(arch).State.Ring, 1e-9);
    }

    [Fact]
    public void RepeatingInAnotherUnitSystemScalesStoneSizesButKeepsMortarInPhysicalUnits() {
        Arch prior = new(ArchShape.First(ArchType.Semicircular), Springings.Span.Reaching(10_000d).ThrowIfFail()) {
            Ring = new ArchRing(700d, 2500d) { Joint = 12d, Taper = 1.4, Count = 7 },
        };
        PlacementSession again = (PlacementSession.First(ArchType.Semicircular) with { Stones = true, Metres = 0.001 }).Remembered(prior) with {
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin, ArchGround.Coordinates, None)),
            Metres = 1d,
        };
        ArchRing stone = ArchParameters.Span.Written(again.Begun.ThrowIfFail(), 8d).ThrowIfFail().Stone;
        Assert.Equal((0.56, 0.784, 2d, 0.012, 7), (double.Round(stone.Crown, 9), double.Round(stone.Foot, 9), double.Round(stone.Depth, 9), double.Round(stone.Joint, 9), stone.Count));
    }

    // --- [ROWS]

    [Theory]
    [InlineData(1d)]
    [InlineData(-1d)]
    public void CircularArcadesFitBothFeetOfEveryBayAndPreserveWhichSideTheCrownIsOn(double side)
        => Gen.Int[3, 8].Select(Gen.Int[10, 30]).Sample((bays, radius) => {
            using ArcCurve rail = new(new Arc(Plane.WorldXY, radius, double.Pi));
            Arch arch = new(ArchShape.First(ArchType.Semicircular).Risen(side / 2d), ArchSpan.Create(Point3d.Origin, new(5d, 0d, 0d), -Vector3d.YAxis)) {
                Ring = new ArchRing(0.25, 0.5),
            };
            Seq<Arch> placed = arch.Rowed(new Arcade(bays) { Piers = [1d], Rail = ArcadeRail.Of(rail).ThrowIfFail() }).ThrowIfFail().Stood;
            double pier = 2d * double.Asin(0.5 / radius);
            double sweep = (double.Pi - (bays - 1) * pier) / bays;
            Assert.Equal(bays, placed.Count);
            Assert.All(placed, (bay, index) => {
                double start = index * (sweep + pier);
                RhinoHost.PointsClose(new(radius * double.Cos(start), radius * double.Sin(start), 0d), bay.Span.Start, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new(radius * double.Cos(start + sweep), radius * double.Sin(start + sweep), 0d), bay.Span.End, ModelGrid.Model.Absolute);
                Assert.Equal(side * radius * double.Sin(sweep / 2d), bay.Top.Z, ModelGrid.Model.Absolute);
            });
        }, iter: 8);

    [Fact]
    public void ARowSharesTheRoomItsPiersLeaveOnTheRailAndIsRefusedWithoutAnyOrWithTooManyArches() {
        using LineCurve guide = new(Point3d.Origin, new Point3d(6d, 0d, 0d));
        ArcadeRail rail = ArcadeRail.Of(guide).ThrowIfFail();
        Assert.Equal(6d, rail.Span([None], []).ThrowIfFail(), 1e-12);
        Assert.Equal(1.5, rail.Span([None, Some(2d), None], [0.25, 0.75]).ThrowIfFail(), 1e-12);
        Expect.FailedReason(Springings.Semicircle.Rowed(new Arcade(4) { Piers = [2d], Rail = rail }), ArchReason.CurveShort);
        Expect.FailedReason(Springings.Semicircle.Rowed(new Arcade(int.MaxValue)), ArchReason.TooManyBays);
    }

    [Fact]
    public void UnequalPiersRepeatAlongTheRowAndAnAlteredArchKeepsItsFormUntilItIsMatchedAgain() {
        Arch row = Springings.Semicircle.Rowed(new Arcade(4) { Piers = [1d, 3d] }).ThrowIfFail();
        Assert.Equal([-5d, 6d, 19d, 30d], row.Stood.Map(static bay => bay.Span.Start.X));

        Arch altered = row.Varied(1, static bay => bay.Span.Reaching(6d).Map(span => bay with { Span = span, Shape = ArchShape.First(ArchType.Segmental) })).ThrowIfFail();
        Assert.Equal([-5d, 6d, 15d, 26d], altered.Stood.Map(static bay => bay.Span.Start.X));

        ArchState lancets = new ArchState(altered, [], 1d).Shaped(ArchShape.First(ArchType.Lancet)).ThrowIfFail();
        Assert.Equal([ArchType.Lancet, ArchType.Segmental, ArchType.Lancet, ArchType.Lancet], lancets.Arch.Stood.Map(static bay => bay.Shape.Type));
        Assert.True(altered.Matched(1).ThrowIfFail().Coincides(row, ModelGrid.Model.Absolute));
    }

    [Fact]
    public void AlteringTheFirstArchLeavesTheRestOfTheRowWhereItStands() {
        Arch row = Springings.Semicircle.Rowed(new Arcade(3) { Piers = [2d] }).ThrowIfFail();
        Arch altered = row.Varied(0, static bay => bay.Span.Reaching(4d).Map(span => bay with { Span = span })).ThrowIfFail();
        Assert.Equal([4d, 10d, 10d], altered.Stood.Map(static bay => bay.Length));
        Assert.Equal([1d, 7d, 19d], altered.Stood.Map(static bay => bay.Span.Start.X));
    }
}
