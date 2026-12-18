using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Rhino.Geometry.Morphs;
using Xunit;

namespace Arches.Tests;

internal static class Springings {
    internal static ArchSpan Span { get; } = ArchSpan.Create(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis);
    internal static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);
}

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
        Expect.FailedReason(Arch.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, 1d, 1d, -1d)), ArchReason.JambsCross);
    }

    [Fact]
    public void ChangingDepthOrJambsReusesTheCachedRingSection() {
        Arch initial = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) };
        Arch deeper = initial.Deepened(4d).ThrowIfFail();
        Arch splayed = initial with { Ring = initial.Ring.Map(static ring => ring with { LeftJamb = 0.2, RightJamb = -0.1 }) };
        Assert.Same(initial.Section.ToFin().ThrowIfFail(), deeper.Section.ToFin().ThrowIfFail());
        Assert.Same(initial.Section.ToFin().ThrowIfFail(), splayed.Section.ToFin().ThrowIfFail());
    }

    [Theory]
    [InlineData(0d, 1d, 1d)]
    [InlineData(1d, 0d, 1d)]
    [InlineData(1d, 1d, 0d)]
    public void ATransformThatFlattensAStoneInAnyDirectionIsRefused(double along, double up, double through) {
        Arch arch = new(ArchShape.First(ArchType.Segmental), Springings.Span) {
            Ring = new ArchRing(1d, 2d),
        };
        Expect.FailedReason(Arch.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, along, up, through)), ArchReason.Degenerate);
    }

    [Fact]
    public void ReflectingAScaledArchExchangesFrontAndBackWithoutTurningTheCrownOrScalingStoneCounts()
        => Gen.Int[2, 5].Select(Gen.Int[1, 3], Gen.Int[2, 7], ModelGrid.Offset).Sample(static (along, up, through, offset) => {
            ArchSpan span = ArchSpan.Validated(new(-3d, 1d, 4d), new(9d, 1d, 4d), Vector3d.ZAxis).ThrowIfFail();
            Arch arch = new(ArchShape.First(ArchType.Segmental).Risen(-0.25), span) {
                Stilt = 0.7, Ring = new ArchRing(1d, 2d) { Count = 7, KeyWidth = 1.4, KeyProjection = 0.2, Joint = 0.015 },
            };
            Transform motion = Transform.Translation(offset) * Transform.Scale(Plane.WorldXY, along, up, -through);
            Arch moved = Arch.Definition.Transformed(arch, motion).ThrowIfFail();
            ArchRing ring = moved.Ring.ToFin().ThrowIfFail();
            RhinoHost.PointsClose(motion * new Point3d(-3d, 1d, 2d), moved.Span.Start, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * new Point3d(9d, 1d, 2d), moved.Span.End, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(motion * new Point3d(3d, -2.7, 4d), moved.Top + moved.Inward * ring.Depth, ModelGrid.Model.Absolute);
            Assert.Equal(up, ring.Crown, 1e-9);
            Assert.Equal(0.2 * up, ring.KeyProjection, 1e-9);
            Assert.Equal(0.015 * along, ring.Joint, 1e-9);
            Assert.Equal((7, 1.4), (ring.Count, ring.KeyWidth));
        }, iter: 48);

    [Fact]
    public void AFlippedCenteredPlacementUsesTheFullTypedSpanAndCapsStoneDepthInMetres()
        => ModelGrid.Point.Select(Gen.Int[1, 12], Gen.OneOf(1d, 0.001, 0.0254)).Sample(static (pick, metres, conversion) => {
            Placing placing = Placing.First(ArchFamily.Circular) with {
                BothSides = true,
                Flip = true,
                Stones = true,
                Plane = ArchPlane.CPlane,
                Metres = conversion,
                Ground = Some(new ArchGround(pick, Plane.WorldYZ, -Vector3d.XAxis)),
            };
            Arch placed = ArchGuides.BothFeet.Written(placing.Begun.ThrowIfFail(), metres).ThrowIfFail().Arch;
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
                Ring = new ArchRing(0.3, 0.5) { Foot = 0.45, Joint = 0.014 }, Stilt = 1.2,
            };
            ArchState state = ArchGuides.Span.Written(new ArchState(arch, [], 1d), length).ThrowIfFail();
            Assert.Equal(span.Start, state.Arch.Span.Start);
            RhinoHost.PointsClose(new(1d, 2d + length / 2d, 4.2 + length * 0.4), state.Arch.Top, ModelGrid.Model.Absolute);
            Assert.Equal(arch.Ring, state.Arch.Ring);
            Assert.Equal(0.9, state.Pier, 1e-9);
        }, iter: 24);

    [Fact]
    public void AStretchAlongTheOpeningMovesTheFeetButLeavesTheMasonryAndCrownHeightAlone() {
        Arch arch = new(ArchShape.First(ArchType.Parabolic), Springings.Span) { Stilt = 1d, Ring = new ArchRing(0.5, 2d) };
        using StretchSpaceMorph stretch = new(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d), 16d) { Tolerance = ModelGrid.Model.Absolute };
        Arch moved = Arch.Definition.Morphed.ToFin().ThrowIfFail()(arch, stretch).ThrowIfFail();
        RhinoHost.PointsClose(new(-5d, 0d, 0d), moved.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(11d, 0d, 0d), moved.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(3d, 6d, 0d), moved.Top, ModelGrid.Model.Absolute);
        Assert.Equal(arch.Ring, moved.Ring);
    }

    [Fact]
    public void FacingTakesThePickedPlaneEvenInTopViewAndPointsTheStonesAwayFromTheEye() {
        ArchGround ground = new(Point3d.Origin, Plane.WorldXY, new Vector3d(-1d, 0d, -4d)) { Face = new Plane(Point3d.Origin, -Vector3d.YAxis, Vector3d.ZAxis) };
        Placing placing = Placing.First(ArchFamily.Circular) with { Ground = ground, Stones = true };
        Arch arch = ArchGuides.Span.Written(placing.Begun.ThrowIfFail(), 4d).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, 4d, 0d), arch.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(0d, 2d, 2d), arch.Top, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(-0.8, 2d, 2d), arch.Top + arch.Inward * arch.Ring.ToFin().ThrowIfFail().Depth, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void RepeatingInAnotherUnitSystemScalesStoneSizesButKeepsMortarInPhysicalUnits() {
        Placing first = Placing.First(ArchFamily.Circular) with { Stones = true, Metres = 0.001 };
        Arch prior = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(Point3d.Origin, new(10000d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = new ArchRing(700d, 2500d) { Joint = 12d, Foot = 980d, Count = 7 },
        };
        Placing again = first.Remembered(prior) with {
            Ground = Some(new ArchGround(Point3d.Origin, Plane.WorldXY, -Vector3d.ZAxis)),
            Metres = 1d,
        };
        ArchRing stone = ArchGuides.Span.Written(again.Begun.ThrowIfFail(), 8d).ThrowIfFail().Stone;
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
            ArchRow row = new(bays) { Pier = Some(1d), Rail = ArchRail.Of(rail).ThrowIfFail() };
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
        ArchRow overflow = new(4) { Pier = Some(2d), Rail = ArchRail.Of(shortRail).ThrowIfFail() };
        Expect.FailedReason(Springings.Semicircle.Rowed(overflow), ArchReason.CurveShort);

        ArchRail rail = ArchRail.Of(shortRail).ThrowIfFail();
        Assert.Equal(6d, rail.Span(0d, 1).ThrowIfFail(), 1e-12);
        Assert.Equal(2.5, rail.Span(1d, 2).ThrowIfFail(), 1e-12);
        Expect.FailedReason(rail.Span(1d, 0), ArchReason.NoArch);
        Expect.FailedReason(rail.Bays(1d, 1d, int.MaxValue), ArchReason.CurveShort);
    }
}
