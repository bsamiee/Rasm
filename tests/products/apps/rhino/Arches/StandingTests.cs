using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Rasm.Geometry;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Xunit;

namespace Arches.Tests;

public sealed class StandingTests(Springings feet) {
    [Fact]
    public void NinetyNineDryVoussoirsLoseEquilibriumAtThePublishedLeastThickness() {
        Arch arch = feet.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 99 } };
        ArchState state = new(arch, [], 1d);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParts.Ring.Domain(state)).Scale;
        Landmark least = Assert.Single(scale.Landmarks, static mark => mark.Name == "Thinnest that stands");
        Assert.Equal(0.0568, least.At / arch.Length, 0.0001);
        Arch thin = ArchParts.Ring.Written(state, 0.0566 * arch.Length).ThrowIfFail().Arch;
        Arch thick = ArchParts.Ring.Written(state, 0.057 * arch.Length).ThrowIfFail().Arch;
        Assert.True(Standing.Of(thin).IsNone);
        Standing edge = Standing.Of(thick).ToFin().ThrowIfFail();
        Assert.Equal(Stability.Edge, edge.Stability);
        Assert.Equal(100, edge.Line.Joints.Count);
        JointThrust hinge = Optional(edge.Line.Joints.Take(50).MinBy(static joint => joint.Eccentricity)).ToFin().ThrowIfFail();
        Assert.Equal(54.5, double.RadiansToDegrees(hinge.At.Phase) - 90d, 2d);
    }

    [Fact]
    public void TheMiddleThirdMarkCarriesTheActualKeyAndTaperInsideEveryBedsCentralThird() {
        ArchState state = new(feet.Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 13, Taper = 1.4, KeyWidth = 1.75, KeyProjection = 0.5 },
        }, [], 1d);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParts.Ring.Domain(state)).Scale;
        Landmark middle = Assert.Single(scale.Landmarks, static mark => mark.Name == "Middle third");
        Arch arch = ArchParts.Ring.Written(state, middle.At).ThrowIfFail().Arch;
        Standing standing = Standing.Of(arch).ToFin().ThrowIfFail();
        Assert.Equal(Stability.MiddleThird, standing.Stability);
        Assert.Equal(14, standing.Line.Joints.Count);
        Assert.All(standing.Line.Joints, static joint => {
            double share = Complex.Abs(joint.At - joint.Joint.Intrados) / Complex.Abs(joint.Joint.Span);
            Assert.InRange(share, 1d / 3d - 1e-6, 2d / 3d + 1e-6);
            Assert.True(joint.Normal > 0d);
        });
        Assert.Contains(standing.Line.Joints, static joint => double.Abs(joint.Eccentricity) >= 0.33);
        Arch below = ArchParts.Ring.Written(state, 0.99 * middle.At).ThrowIfFail().Arch;
        Assert.False(Standing.Of(below).Exists(static solution => solution.Stability == Stability.MiddleThird));
    }

    [Fact]
    public Task SimultaneousRingEditsBalanceTheWeightAndMomentOfEachSeparateArch()
        => Gen.Select(Gen.Int[7, 24], Gen.Int[7, 11]).SampleAsync(async (pairs, percent) => {
            int count = 2 * pairs;
            Arch first = feet.Semicircle with { Ring = new ArchRing(percent / 10d, 1d) { Count = count } };
            Arch second = first with { Ring = new ArchRing(1.5, 3d) { Count = 2 * count } };
            Standing[] results = await Fixtures.TogetherAsync(
                () => Task.FromResult(Standing.Of(first).ToFin().ThrowIfFail()),
                () => Task.FromResult(Standing.Of(second).ToFin().ThrowIfFail()));
            Assert.All(results, (solved, index) => {
                (int stones, double radius) = index is 0 ? (count, 0.5 + percent / 100d) : (2 * count, 0.65);
                double weight = double.Pi * (radius * radius - 0.25) / 2d;
                double tolerance = weight * 0.0002;
                Seq<JointThrust> beds = solved.Line.Joints;
                Assert.Equal(stones + 1, beds.Count);
                double halfMoment = (radius * radius * radius - 0.125) / 3d;
                double reaction = (-beds[0].At.Real * weight / 2d - halfMoment) / beds[stones / 2].At.Imaginary;
                Assert.True(reaction > 0d);
                Assert.Equal(reaction / weight, solved.Push, 0.0002);
                Assert.Equal(weight, solved.Weight, tolerance);
                Assert.All(beds, (bed, at) => {
                    double share = (double)at / stones;
                    double moment = halfMoment * double.SinPi(share);
                    Assert.InRange(Complex.Abs(bed.At), 0.5 - 1e-8, radius + 1e-8);
                    Assert.Equal(weight * (0.5 - share), bed.Force.Imaginary, tolerance);
                    Assert.Equal(reaction, bed.Force.Real, tolerance);
                    Assert.Equal(0d, (bed.At * Complex.FromPolarCoordinates(1d, double.Pi * share)).Imaginary, 1e-8);
                    Assert.Equal(beds[0].At.Real * weight / 2d + moment, (Complex.Conjugate(bed.At) * bed.Force).Imaginary, tolerance);
                });
            });
        }, iter: 6);

    [Fact]
    public void TheLeastThicknessUnderAWallIsTheBoundaryForThatLoadAlone() {
        Arch arch = feet.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 31 }, Wall = Some(new ArchWall(9d, 2d)) };
        ArchState loaded = new(arch, [], 1d);
        ArchState bare = new(arch with { Wall = None }, [], 1d);
        Landmark dry = Assert.Single(Standing.Places(bare), static mark => mark.Name == "Thinnest that stands");
        Landmark walled = Assert.Single(Standing.Places(loaded), static mark => mark.Name == "Thinnest that stands");
        Assert.NotEqual(dry.At, walled.At, 4);
        Arch less = ArchParts.Ring.Written(loaded, walled.At * 0.99).ThrowIfFail().Arch;
        Arch more = ArchParts.Ring.Written(loaded, walled.At * 1.01).ThrowIfFail().Arch;
        Assert.True(Standing.Of(less).IsNone);
        Assert.Equal(Stability.Edge, Standing.Of(more).ToFin().ThrowIfFail().Stability);
    }

    [Fact]
    public void GrowingTheWallAddsOnlyTheStripAboveTheSameLoadedRing() {
        Arch arch = feet.Semicircle with { Ring = new ArchRing(2d, 2d) { Count = 40 }, Stilt = 1.5 };
        using Brep wall = Brep.CreateFromBox(new BoundingBox(-10d, 0d, -2d, 10d, 10d, 0d));
        Arch loaded = arch with { Wall = Some(WallOpening.Around(wall, arch)) };
        Arch taller = arch with { Wall = Some(new ArchWall(13d, 2d)) };
        double lower = Standing.Of(loaded).ToFin().ThrowIfFail().Weight * 100d;
        double upper = Standing.Of(taller).ToFin().ThrowIfFail().Weight * 100d;
        double missingSectors = 49d * (double.Pi - 40d * double.SinPi(1d / 40d));
        Assert.Equal(14d * 8.5 - double.Pi * 25d / 2d, lower, missingSectors);
        Assert.Equal(14d * 3d, upper - lower, 1e-8);
    }

    [Fact]
    public void AThinHorseshoeCannotAdvertiseSupportInTheMiddleThird() {
        Arch arch = new(ArchShape.First(ArchType.Horseshoe), feet.Span) { Ring = new ArchRing(10d / 12d, 1d) };
        Assert.True(Standing.Of(arch).IsNone);
        Assert.DoesNotContain(Standing.Places(new ArchState(arch, [], 1d)), static mark => mark.Name == "Middle third");
    }
}
