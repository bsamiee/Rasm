using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Xunit;

namespace Arches.Tests;

internal static class Springings {
    internal static ArchSpan Span { get; } = ArchSpan.Create(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis);
    internal static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);
}

public sealed class ArchTests {
    [Fact]
    public void FailureMessagesCanDistinguishTheCrownSizesOfOtherwiseIdenticalArches() {
        Arch thin = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) };
        Arch thick = thin with { Ring = new ArchRing(2d, 2d) };
        Assert.NotEqual(thin.ToString(), thick.ToString(), StringComparer.Ordinal);
    }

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
        Expect.FailedReason(Arch.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, along, up, through)), ArchReason.Degenerate);
    }

    [Fact]
    public void ReflectingAScaledRingKeepsTheMappedSpringingsAndPlacesTheDepthOnTheMappedSide()
        => Gen.Int[2, 5].Select(Gen.Int[2, 7], ModelGrid.Offset).Sample(static (across, through, offset) => {
            ArchSpan span = ArchSpan.Validated(new(-3d, 1d, 4d), new(9d, 1d, 4d), Vector3d.ZAxis).ThrowIfFail();
            ArchRing original = new(1d, 2d) { Count = 7, KeyWidth = 1.4, KeyProjection = 0.2, Joint = 0.015, LeftJamb = 0.15 };
            Arch arch = new(ArchShape.First(ArchType.Segmental).Risen(-0.25), span) {
                Stilt = 0.7, Ring = original, Wall = new ArchWall(6d, 2d) { Source = Guid.NewGuid() },
            };
            Transform motion = Transform.Translation(offset) * Transform.Scale(Plane.WorldXY, across, across, -through);
            Arch moved = Arch.Definition.Transformed(arch, motion).ThrowIfFail();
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
        Expect.FailedReason(Arch.Definition.Transformed(masonry, stretch), ArchReason.ShapeChanged);

        Arch transformed = Arch.Definition.Transformed(outline, stretch).ThrowIfFail();
        Assert.Equal(ArchType.Elliptical, transformed.Shape.Type);
        RhinoHost.PointsClose(stretch * outline.Span.Start, transformed.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * outline.Top, transformed.Top, ModelGrid.Model.Absolute);
        Expect.FailedReason(Arch.Definition.Transformed(outline,
            Transform.Shear(Plane.WorldXY, Vector3d.XAxis, Vector3d.XAxis + Vector3d.YAxis, Vector3d.ZAxis)), ArchReason.ShapeChanged);
    }

    [Fact]
    public void AFlippedCenteredPlacementUsesTheFullTypedSpanAndCapsStoneDepthInMetres()
        => ModelGrid.Point.Select(Gen.Int[1, 12], Gen.OneOf(1d, 0.001, 0.0254)).Sample(static (pick, metres, conversion) => {
            Placing placing = Placing.First(ArchFamily.Circular) with {
                BothSides = true,
                Flip = true,
                Stones = true,
                Plane = ArchPlane.CPlane,
                Metres = conversion,
                Site = new PlacementSite.Springing(new ArchGround(pick,
                    new ViewFrame(new ViewportTarget.Active(), Plane.WorldYZ) { Direction = -Vector3d.XAxis }, None)),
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
    public void AnAffineStretchKeepsAParabolicSoffitButADeviationFromAffineHasNoParameterTransport() {
        Arch arch = new(ArchShape.First(ArchType.Parabolic), Springings.Span) { Stilt = 1d };
        Transform stretch = Transform.Scale(Plane.WorldXY, 2d, 1d, 1d);
        Arch moved = Arch.Definition.Transformed(arch, stretch).ThrowIfFail();
        RhinoHost.PointsClose(stretch * arch.Span.Start, moved.Span.Start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Span.End, moved.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(stretch * arch.Top, moved.Top, ModelGrid.Model.Absolute);
        Assert.True(Arch.Definition.Morphed.IsNone);
    }

    [Fact]
    public void FacingTakesThePickedPlaneEvenInTopViewAndPointsTheStonesAwayFromTheEye() {
        Plane face = new(Point3d.Origin, -Vector3d.YAxis, Vector3d.ZAxis);
        ViewFrame view = new(new ViewportTarget.Active(), Plane.WorldXY) { Direction = new Vector3d(-1d, 0d, -4d) };
        ArchGround ground = new(Point3d.Origin, view, Some((face.Origin, face)));
        Placing placing = Placing.First(ArchFamily.Circular) with { Site = new PlacementSite.Springing(ground), Stones = true };
        Arch arch = ArchGuides.Span.Written(placing.Begun.ThrowIfFail(), 4d).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, 4d, 0d), arch.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(0d, 2d, 2d), arch.Top, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(-0.8, 2d, 2d), arch.Top + arch.Inward * arch.Ring.ToFin().ThrowIfFail().Depth, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void FlatPlacementKeepsTheMinimumCrownInMetresButHonorsARepeatedCustomThickness() {
        Placing placing = Placing.First(ArchFamily.Flat) with { Stones = true, Metres = 0.001 };
        Arch arch = new(ArchShape.First(ArchType.Flat), Springings.Span.Reaching(1200d).ThrowIfFail());
        Assert.Equal(220d, placing.Proportioned(arch).State.Ring, 1e-9);
        Placing repeat = placing.Remembered(arch with { Ring = new ArchRing(120d, 300d) });
        Assert.Equal(120d, repeat.Proportioned(arch).State.Ring, 1e-9);
    }

    [Fact]
    public void RepeatingInAnotherUnitSystemScalesStoneSizesButKeepsMortarInPhysicalUnits() {
        Placing first = Placing.First(ArchFamily.Circular) with { Stones = true, Metres = 0.001 };
        Arch prior = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(Point3d.Origin, new(10000d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = new ArchRing(700d, 2500d) { Joint = 12d, Foot = 980d, Count = 7 },
        };
        Placing again = first.Remembered(prior) with {
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin,
                new ViewFrame(new ViewportTarget.Active(), Plane.WorldXY) { Direction = -Vector3d.ZAxis }, None)),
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
        ArchRail rail = ArchRail.Of(shortRail).ThrowIfFail();
        Expect.FailedReason(Springings.Semicircle.Rowed(new ArchRow(4) { Pier = Some(2d), Rail = rail }), ArchReason.CurveShort);
        Assert.Equal(6d, ArchRail.Division.On(rail, 0d, 1).ThrowIfFail().Span().ThrowIfFail(), 1e-12);
        Assert.Equal(2.5, ArchRail.Division.On(rail, 1d, 2).ThrowIfFail().Span().ThrowIfFail(), 1e-12);
        Expect.FailedReason(ArchRail.Division.On(rail, 1d, 0), ArchReason.NoArch);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    public void TheLastBayMustFitBothFeetInTheStationSequenceEvenOnAStraightRail(double pier) {
        int capacity = pier is 0d ? System.Array.MaxLength - 1 : System.Array.MaxLength / 2;
        using LineCurve line = new(Point3d.Origin, new Point3d(capacity + (capacity - 1d) * pier, 0d, 0d));
        ArchRail rail = ArchRail.Of(line).ThrowIfFail();
        Assert.Equal(1d, ArchRail.Division.On(rail, pier, capacity).ThrowIfFail().Span().ThrowIfFail());
        Expect.FailedReason(ArchRail.Division.On(rail, pier, capacity + 1), ArchReason.CurveShort);
        ArchState state = new(Springings.Semicircle with { Row = new ArchRow { Rail = rail, Pier = Some(pier) } }, [], 1d);
        (int stopped, Option<Error> refusal) = ArchGuides.Bays.Domain(state).Nearest(int.MaxValue);
        Assert.Equal(state.Arch.RowCapacity, stopped);
        Assert.Equal(ArchReason.TooManyBays, Assert.Single(refusal.ToSeq()).Single<Fault<ArchReason>>().Reason.ToFin().ThrowIfFail());
        Expect.FailedReason(state.Arch.Rowed(state.Arch.Row with { Bays = stopped + 1 }), ArchReason.TooManyBays);
    }
}
