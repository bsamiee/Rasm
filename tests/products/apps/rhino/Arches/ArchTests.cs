using Arches.Modeling;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Walls;
using CsCheck;
using Rasm.Masonry.Arches;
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
    public void ASpanNeedsDistinctFeetAndANormalAcrossTheBaseline()
        => ModelGrid.Point.Select(Gen.Int[1, 30]).Sample(static (start, size) => {
            Vector3d axis = new(2d * size, -size, 2d * size);
            Expect.FailedReason(ArchSpan.Validated(start, start, axis), ArchReason.Degenerate);
            Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, Point3d.Origin + axis, -axis), ArchReason.Degenerate);
            Expect.FailedReason(ArchSpan.Validated(start, start + axis, Vector3d.Zero), ArchReason.Degenerate);
        }, iter: 24);

    [Fact]
    public void TinyNearlyParallelOrUnsetSpansAndNonPositiveReachesAreRefused() {
        Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, new(1e-13, 0d, 0d), Vector3d.ZAxis), ArchReason.Degenerate);
        Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, new(10d, 0d, 0d), new(1d, 0d, 1e-13)), ArchReason.Degenerate);
        Expect.FailedReason(ArchSpan.Validated(Point3d.Unset, new(10d, 0d, 0d), Vector3d.ZAxis), ArchReason.Degenerate);
        Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, new(10d, 0d, 0d), Vector3d.Unset), ArchReason.Degenerate);
        Expect.FailedReason(Springings.Span.Reaching(0d), ArchReason.Degenerate);
        Expect.FailedReason(Springings.Span.Reaching(-5d), ArchReason.Degenerate);
        Expect.FailedReason(Springings.Semicircle.Deepened(0d), ArchReason.DepthClosed);
    }

    [Fact]
    public void ReflectingAnArchWhoseInwardJambsCrossAtTheBackIsRefused() {
        Arch arch = Springings.Semicircle with {
            Ring = new ArchRing(1d, 6d) { LeftJamb = -double.Pi / 4d, RightJamb = -double.Pi / 4d },
        };
        Expect.FailedReason(ArchObjects.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, 1d, 1d, -1d)), ArchReason.JambsCross);
    }

    [Fact]
    public void ChangingDepthOrJambsReusesTheCachedRingSection() {
        Arch initial = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) };
        Arch deeper = initial.Deepened(4d).ThrowIfFail();
        Arch splayed = initial with { Ring = initial.Ring.Map(static ring => ring with { LeftJamb = 0.2, RightJamb = -0.1 }) };
        RingSection face = initial.Section.ToFin().ThrowIfFail();
        Assert.Same(face, deeper.Section.ToFin().ThrowIfFail());
        Assert.Same(face, splayed.Section.ToFin().ThrowIfFail());
        Assert.Equal(0.6, face.Outer(1d).Imaginary, 1e-12);
        Arch taller = initial with { Ring = new ArchRing(2d, 2d) };
        Assert.Equal(0.7, taller.Section.ToFin().ThrowIfFail().Outer(1d).Imaginary, 1e-12);
    }

    [Theory]
    [InlineData(0d, 1d, 1d)]
    [InlineData(1d, 0d, 1d)]
    [InlineData(1d, 1d, 0d)]
    public void ATransformThatFlattensAStoneInAnyDirectionIsRefused(double along, double up, double through) {
        Arch arch = new(ArchShape.First(ArchType.Segmental), Springings.Span) {
            Ring = new ArchRing(1d, 2d),
        };
        Expect.FailedReason(ArchObjects.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, along, up, through)), ArchReason.Degenerate);
    }

    [Fact]
    public void ReflectingAScaledRingKeepsTheMappedSpringingsAndPlacesTheDepthOnTheMappedSide()
        => Gen.Int[2, 5].Select(Gen.Int[2, 7], ModelGrid.Offset).Sample(static (across, through, offset) => {
            ArchSpan span = ArchSpan.Validated(new(-3d, 1d, 4d), new(9d, 1d, 4d), Vector3d.ZAxis).ThrowIfFail();
            ArchRing original = new(1d, 2d) { Count = 7, KeyWidth = 1.4, Keystone = true, Projection = 0.2, Joint = 0.015, LeftJamb = 0.15 };
            Arch arch = new(ArchShape.First(ArchType.Segmental).Risen(-0.25), span) {
                Stilt = 0.7, Ring = original, Wall = new ArchWall(6d, 2d) { Source = Guid.NewGuid() },
            };
            Transform motion = Transform.Translation(offset) * Transform.Scale(Plane.WorldXY, across, across, -through);
            Arch moved = ArchObjects.Definition.Transformed(arch, motion).ThrowIfFail();
            ArchRing ring = moved.Ring.ToFin().ThrowIfFail();
            RhinoHost.PointsClose(motion * arch.Span.Start, moved.Span.Start, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * arch.Span.End, moved.Span.End, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * arch.AtDepth(original.Depth)(arch.Top), moved.AtDepth(ring.Depth)(moved.Top), ModelGrid.Model.Absolute);
            Assert.Equal(across, ring.Crown, 1e-9);
            Assert.Equal(0.2 * across, ring.KeyProjection, 1e-9);
            Assert.Equal(0.015 * across, ring.Joint, 1e-9);
            Assert.Equal((7, 1.4), (ring.Count, ring.KeyWidth));
            Assert.True(moved.Wall.IsNone);
        }, iter: 48);

    [Fact]
    public void InPlaneStretchRefusesCircularMasonryAndKeepsAnExactEllipticalSoffit() {
        Arch outline = Springings.Semicircle;
        Arch masonry = outline with { Ring = new ArchRing(1d, 2d) };
        Transform stretch = Transform.Scale(Plane.WorldXY, 2d, 3d, 1d);
        Expect.FailedReason(ArchObjects.Definition.Transformed(masonry, stretch), ArchReason.ShapeChanged);

        Arch transformed = ArchObjects.Definition.Transformed(outline, stretch).ThrowIfFail();
        Assert.Equal(ArchType.Elliptical, transformed.Shape.Type);
        RhinoHost.PointsClose(stretch * outline.Span.Start, transformed.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * outline.Top, transformed.Top, ModelGrid.Model.Absolute);
        Expect.FailedReason(ArchObjects.Definition.Transformed(outline,
            Transform.Shear(Plane.WorldXY, Vector3d.XAxis, Vector3d.XAxis + Vector3d.YAxis, Vector3d.ZAxis)), ArchReason.ShapeChanged);
    }

    [Fact]
    public void AFlippedCenteredPlacementUsesTheFullTypedSpanAndCapsStoneDepthInMetres()
        => ModelGrid.Point.Select(Gen.Int[1, 12], Gen.OneOf(1d, 0.001, 0.0254)).Sample(static (pick, metres, conversion) => {
            PlacementSession placing = PlacementSession.First(ArchType.Semicircular) with {
                BothSides = true,
                Flip = true,
                Stones = true,
                Plane = ArchPlane.CPlane,
                Metres = conversion,
                Site = new PlacementSite.Springing(new ArchGround(pick,
                    new ViewFrame(new ViewportTarget.Active(), Plane.WorldYZ) { Direction = -Vector3d.XAxis }, None)),
            };
            Arch placed = ArchParameters.BothFeet.Written(placing.Begun.ThrowIfFail(), metres).ThrowIfFail().Arch;
            double half = metres / (2d * conversion);
            RhinoHost.PointsClose(pick - Vector3d.YAxis * half, placed.Span.Start, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(pick + Vector3d.YAxis * half, placed.Span.End, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(pick - Vector3d.ZAxis * half, placed.Top, ModelGrid.Model.Absolute);
            ArchRing ring = placed.Ring.ToFin().ThrowIfFail();
            Assert.Equal(metres / 12d, ring.Crown * conversion, 1e-9);
            Assert.Equal(double.Min(0.8, metres / 4d), ring.Depth * conversion, 1e-9);
        }, iter: 48);

    [Fact]
    public void PullingOneSpringingKeepsTheOppositeFootAndTheStoneSizesWhileScalingOnlyTheRise()
        => Gen.Int[4, 20].Sample(static length => {
            ArchSpan span = ArchSpan.Validated(new(1d, 2d, 3d), new(1d, 12d, 3d), Vector3d.XAxis).ThrowIfFail();
            Arch arch = new(ArchShape.First(ArchType.Parabolic).Risen(0.4), span) {
                Ring = new ArchRing(0.3, 0.5) { Taper = 1.5, Joint = 0.014 }, Stilt = 1.2,
            };
            ArchState state = ArchParameters.Span.Written(new ArchState(arch, [], 1d), length).ThrowIfFail();
            Assert.Equal(span.Start, state.Arch.Span.Start);
            RhinoHost.PointsClose(new(1d, 2d + length / 2d, 4.2 + length * 0.4), state.Arch.Top, ModelGrid.Model.Absolute);
            Assert.Equal(arch.Ring, state.Arch.Ring);
            Assert.Equal(0.9, state.Pier, 1e-9);
        }, iter: 24);

    [Fact]
    public void AnAffineStretchKeepsAParabolicSoffitButADeviationFromAffineHasNoParameterTransport() {
        Arch arch = new(ArchShape.First(ArchType.Parabolic), Springings.Span) { Stilt = 1d };
        Transform stretch = Transform.Scale(Plane.WorldXY, 2d, 1d, 1d);
        Arch moved = ArchObjects.Definition.Transformed(arch, stretch).ThrowIfFail();
        RhinoHost.PointsClose(stretch * arch.Span.Start, moved.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Span.End, moved.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Top, moved.Top, ModelGrid.Model.Absolute);
        Assert.True(ArchObjects.Definition.Morphed.IsNone);
    }

    [Fact]
    public void FacingTakesThePickedPlaneEvenInTopViewAndPointsTheStonesAwayFromTheEye() {
        Plane face = new(Point3d.Origin, -Vector3d.YAxis, Vector3d.ZAxis);
        ViewFrame view = new(new ViewportTarget.Active(), Plane.WorldXY) { Direction = new Vector3d(-1d, 0d, -4d) };
        ArchGround ground = new(Point3d.Origin, view, Some((face.Origin, face)));
        PlacementSession placing = PlacementSession.First(ArchType.Semicircular) with { Site = new PlacementSite.Springing(ground), Stones = true };
        Arch arch = ArchParameters.Span.Written(placing.Begun.ThrowIfFail(), 4d).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, 4d, 0d), arch.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(0d, 2d, 2d), arch.Top, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(-0.8, 2d, 2d), arch.Top + arch.Inward * arch.Ring.ToFin().ThrowIfFail().Depth, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void FlatPlacementKeepsTheMinimumCrownInMetresButHonorsARepeatedCustomThickness() {
        PlacementSession placing = PlacementSession.First(ArchType.Flat) with { Stones = true, Metres = 0.001 };
        Arch arch = new(ArchShape.First(ArchType.Flat), Springings.Span.Reaching(1200d).ThrowIfFail());
        Assert.Equal(220d, placing.Proportioned(arch).State.Ring, 1e-9);
        PlacementSession repeat = placing.Remembered(arch with { Ring = new ArchRing(120d, 300d) });
        Assert.Equal(120d, repeat.Proportioned(arch).State.Ring, 1e-9);
    }

    [Fact]
    public void RepeatingInAnotherUnitSystemScalesStoneSizesButKeepsMortarInPhysicalUnits() {
        PlacementSession first = PlacementSession.First(ArchType.Semicircular) with { Stones = true, Metres = 0.001 };
        Arch prior = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(Point3d.Origin, new(10000d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = new ArchRing(700d, 2500d) { Joint = 12d, Taper = 1.4, Count = 7 },
        };
        PlacementSession again = first.Remembered(prior) with {
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin,
                new ViewFrame(new ViewportTarget.Active(), Plane.WorldXY) { Direction = -Vector3d.ZAxis }, None)),
            Metres = 1d,
        };
        ArchRing stone = ArchParameters.Span.Written(again.Begun.ThrowIfFail(), 8d).ThrowIfFail().Stone;
        Assert.Equal(0.56, stone.Crown, 1e-9);
        Assert.Equal(0.784, stone.Foot, 1e-9);
        Assert.Equal(2d, stone.Depth, 1e-9);
        Assert.Equal(0.012, stone.Joint, 1e-12);
        Assert.Equal(7, stone.Count);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(-1d)]
    public void CircularArcadesFitBothFeetOfEveryBayAndPreserveWhichSideTheCrownIsOn(double side)
        => Gen.Int[3, 8].Select(Gen.Int[10, 30]).Sample((bays, radius) => {
            using ArcCurve rail = new(new Arc(Plane.WorldXY, radius, double.Pi));
            Arch arch = new(ArchShape.First(ArchType.Semicircular).Risen(side / 2d), ArchSpan.Create(Point3d.Origin, new(5d, 0d, 0d), -Vector3d.YAxis)) {
                Ring = new ArchRing(0.25, 0.5),
            };
            Arcade row = new(bays) { Piers = [1d], Rail = ArcadeRail.Of(rail).ThrowIfFail() };
            Arch fitted = arch.Rowed(row).ThrowIfFail();
            double pier = 2d * double.Asin(0.5 / radius);
            double sweep = (double.Pi - (bays - 1) * pier) / bays;
            Seq<Arch> placed = fitted.Stood;
            Assert.Equal(bays, placed.Count);
            Assert.All(placed, (bay, index) => {
                double start = index * (sweep + pier);
                RhinoHost.PointsClose(new(radius * double.Cos(start), radius * double.Sin(start), 0d), bay.Span.Start, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new(radius * double.Cos(start + sweep), radius * double.Sin(start + sweep), 0d), bay.Span.End, ModelGrid.Model.Absolute);
                Assert.Equal(side * radius * double.Sin(sweep / 2d), bay.Top.Z, ModelGrid.Model.Absolute);
            });
        }, iter: 8);

    [Fact]
    public void ARowRefusesARailConsumedEntirelyByItsPiersAndFitsStraightRailsExactly() {
        using LineCurve shortRail = new(Point3d.Origin, new Point3d(6d, 0d, 0d));
        ArcadeRail rail = ArcadeRail.Of(shortRail).ThrowIfFail();
        Expect.FailedReason(Springings.Semicircle.Rowed(new Arcade(4) { Piers = [2d], Rail = rail }), ArchReason.CurveShort);
        Assert.Equal(6d, rail.Span([None], []).ThrowIfFail(), 1e-12);
        Assert.Equal(2.5, rail.Span([None, None], [1d]).ThrowIfFail(), 1e-12);
        Assert.Equal(1.5, rail.Span([None, Some(2d), None], [0.25, 0.75]).ThrowIfFail(), 1e-12);
    }

    [Fact]
    public void ARowStopsAtTheMostArchesItsProfileAndStonesAllow() {
        ArchState state = new(Springings.Semicircle, [], 1d);
        (int stopped, Option<Error> refusal) = ArchParameters.Bays.Domain(state).Nearest(int.MaxValue);
        Assert.Equal(state.Arch.RowCapacity, stopped);
        Assert.Equal(ArchReason.TooManyBays, Assert.Single(refusal.ToSeq()).Single<Fault<ArchReason>>().Reason.ToFin().ThrowIfFail());
        Expect.FailedReason(state.Arch.Rowed(state.Arch.Row with { Bays = stopped + 1 }), ArchReason.TooManyBays);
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
