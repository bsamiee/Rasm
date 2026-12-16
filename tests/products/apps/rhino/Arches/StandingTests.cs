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

public sealed class StandingTests {
    private static readonly Arch s_halfCircle = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail());

    [Fact]
    public void NinetyNineDryVoussoirsLoseEquilibriumAtThePublishedLeastThickness() {
        Arch arch = s_halfCircle with { Ring = new ArchRing(1d, 2d) { Count = 99 } };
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
        JointThrust hinge = edge.Line.Joints.Take(50).MinBy(static joint => joint.Eccentricity);
        Assert.Equal(54.5, double.RadiansToDegrees(hinge.At.Phase) - 90d, 2d);
    }

    [Fact]
    public void TheMiddleThirdMarkCarriesTheActualKeyAndTaperInsideEveryBedsCentralThird() {
        ArchState state = new(s_halfCircle with {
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
    }

    [Fact]
    public Task SimultaneousRingEditsBalanceTheWeightAndMomentOfEachSeparateArch()
        => Gen.Select(Gen.Int[13, 49], Gen.Int[7, 11]).SampleAsync(static async (count, percent) => {
            ArchShape shape = s_halfCircle.Shape;
            Arch first = new(shape, s_halfCircle.Span) { Ring = new ArchRing(percent / 10d, 1d) { Count = count } };
            Arch second = first with { Ring = new ArchRing(1.5, 3d) { Count = 2 * count } };
            CancellationToken token = TestContext.Current.CancellationToken;
            Standing[] results = await Task.WhenAll(
                Task.Run(() => Standing.Of(first).ToFin().ThrowIfFail(), token),
                Task.Run(() => Standing.Of(second).ToFin().ThrowIfFail(), token));
            Assert.All(results, (solved, index) => {
                (int stones, double radius) = index is 0 ? (count, 0.5 + percent / 100d) : (2 * count, 0.65);
                double weight = double.Pi * (radius * radius - 0.25) / 2d;
                double tolerance = weight * 0.0002;
                Seq<JointThrust> beds = solved.Line.Joints;
                Assert.Equal(stones + 1, beds.Count);
                Assert.Equal(weight, solved.Weight, tolerance);
                Assert.True(solved.Push > 0d);
                Assert.All(beds, (bed, at) => {
                    double share = (double)at / stones;
                    double moment = (radius * radius * radius - 0.125) * double.SinPi(share) / 3d;
                    Assert.InRange(Complex.Abs(bed.At), 0.5 - 1e-8, radius + 1e-8);
                    Assert.Equal(weight * (0.5 - share), bed.Force.Imaginary, tolerance);
                    Assert.Equal(weight * solved.Push, bed.Force.Real, tolerance);
                    Assert.Equal(beds[0].At.Real * weight / 2d + moment, (Complex.Conjugate(bed.At) * bed.Force).Imaginary, tolerance);
                });
            });
        }, iter: 6);
}
