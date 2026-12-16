using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Xunit;

namespace Arches.Tests;

public sealed class ArchTests {
    [Fact]
    public void ASpanNeedsDistinctFeetAndANormalAcrossTheBaseline()
        => Gen.Select(ModelGrid.Point, Gen.Int[1, 30]).Sample(static (start, size) => {
            Vector3d axis = new(2d * size, -size, 2d * size);
            Expect.FailedReason(ArchSpan.Validated(start, start, axis), ArchReason.Degenerate);
            Expect.FailedReason(ArchSpan.Validated(Point3d.Origin, Point3d.Origin + axis, -axis), ArchReason.Degenerate);
            Expect.FailedReason(ArchSpan.Validated(start, start + axis, Vector3d.Zero), ArchReason.Degenerate);
        }, iter: 24);

    [Theory]
    [InlineData(0d, 1d, 1d)]
    [InlineData(1d, 0d, 1d)]
    [InlineData(1d, 1d, 0d)]
    public void ATransformThatFlattensAStoneInAnyDirectionIsRefused(double along, double up, double through) {
        Arch arch = new(ArchShape.First(ArchType.Segmental), ArchSpan.Validated(Point3d.Origin, new(10d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) {
            Ring = new ArchRing(1d, 2d),
        };
        Expect.FailedReason(Arch.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, along, up, through)), ArchReason.Degenerate);
    }

    [Fact]
    public void ReflectingAScaledArchExchangesFrontAndBackWithoutTurningTheCrownOrScalingStoneCounts()
        => Gen.Select(Gen.Int[2, 5], Gen.Int[1, 3], Gen.Int[2, 7], ModelGrid.Offset).Sample(static (along, up, through, offset) => {
            ArchSpan span = ArchSpan.Validated(new(-3d, 1d, 4d), new(9d, 1d, 4d), Vector3d.ZAxis).ThrowIfFail();
            Arch arch = new(ArchShape.First(ArchType.Segmental).Risen(-0.25), span) {
                Stilt = 0.7, Ring = new ArchRing(1d, 2d) { Count = 7, KeyWidth = 1.4, KeyProjection = 0.2, Joint = 0.015 },
            };
            Transform motion = Transform.Translation(offset) * Transform.Scale(Plane.WorldXY, along, up, -through);
            Arch moved = Arch.Definition.Transformed(arch, motion).ThrowIfFail();
            ArchRing ring = moved.Ring.ToFin().ThrowIfFail();
            Assert.InRange(moved.Span.Start.DistanceTo(motion * new Point3d(-3d, 1d, 2d)), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(moved.Span.End.DistanceTo(motion * new Point3d(9d, 1d, 2d)), 0d, ModelGrid.Model.Absolute);
            Assert.InRange((moved.Top + moved.Inward * ring.Depth).DistanceTo(motion * new Point3d(3d, -2.7, 4d)), 0d, ModelGrid.Model.Absolute);
            Assert.Equal(up, ring.Crown, 1e-9);
            Assert.Equal(0.2 * up, ring.KeyProjection, 1e-9);
            Assert.Equal(0.015 * along, ring.Joint, 1e-9);
            Assert.Equal((7, 1.4), (ring.Count, ring.KeyWidth));
        }, iter: 48);

    [Fact]
    public void AFlippedCenteredPlacementUsesTheFullTypedSpanAndCapsStoneDepthInMetres()
        => Gen.Select(ModelGrid.Point, Gen.Int[1, 12], Gen.OneOf(1d, 0.001, 0.0254)).Sample(static (pick, metres, conversion) => {
            Placing placing = Placing.First(ArchFamily.Circular) with {
                BothSides = true, Flip = true, Stones = true, Plane = ArchPlane.CPlane, Metres = conversion,
                Ground = Some(new ArchGround(pick, Plane.WorldYZ, -Vector3d.XAxis)),
            };
            Arch placed = ArchParts.BothFeet.Written(placing.Begun.ThrowIfFail(), metres).ThrowIfFail().Arch;
            double half = metres / (2d * conversion);
            Assert.InRange(placed.Span.Start.DistanceTo(pick - Vector3d.YAxis * half), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(placed.Span.End.DistanceTo(pick + Vector3d.YAxis * half), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(placed.Top.DistanceTo(pick - Vector3d.ZAxis * half), 0d, ModelGrid.Model.Absolute);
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
            ArchState state = ArchParts.Span.Written(new ArchState(arch, [], 1d), length).ThrowIfFail();
            Assert.Equal(span.Start, state.Arch.Span.Start);
            Assert.InRange(state.Arch.Top.DistanceTo(new(1d, 2d + length / 2d, 4.2 + length * 0.4)), 0d, ModelGrid.Model.Absolute);
            Assert.Equal(arch.Ring, state.Arch.Ring);
            Assert.Equal(0.9, state.Pier, 1e-9);
        }, iter: 24);

    [Fact]
    public void CurvedArcadesReachTheLastStationWithEveryBayUpright()
        => Gen.Select(Gen.Int[3, 8], Gen.Int[10, 30]).Sample(static (bays, radius) => {
            using ArcCurve rail = new(new Arc(Plane.WorldXY, radius, double.Pi));
            Arch arch = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(Point3d.Origin, new(5d, 0d, 0d), -Vector3d.YAxis).ThrowIfFail()) {
                Ring = new ArchRing(0.25, 0.5),
            };
            Arch fitted = arch.Rowed(new ArchRow(bays) { Pier = Some(1d), Rail = ArchRail.Of(rail).ThrowIfFail() }).ThrowIfFail();
            Seq<Plane> frames = fitted.Row.Frames(fitted).ThrowIfFail();
            Assert.Equal(bays, frames.Count);
            Assert.All(frames, (frame, index) => {
                double station = index * (double.Pi + 1d / radius) / bays;
                Point3d foot = new(radius * double.Cos(station), radius * double.Sin(station), 0d);
                Assert.InRange(frame.PointAt(-fitted.Length / 2d, 0d).DistanceTo(foot), 0d, ModelGrid.Model.Absolute);
                Assert.InRange((frame.YAxis - Vector3d.ZAxis).Length, 0d, 1e-9);
            });
            Assert.InRange(frames[^1].PointAt(fitted.Length / 2d, 0d).DistanceTo(new(-radius, 0d, 0d)), 0d, ModelGrid.Model.Absolute);
        }, iter: 16);
}
