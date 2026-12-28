using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Inspection;
using Arches.Walls;
using CsCheck;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StandingTests {
    private static ArchSpan Span { get; } = ArchSpan.Create(Springings.Span.Start, Springings.Span.End, -Vector3d.YAxis);

    private static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);

    private static Task<Fin<RingStability>> SolvedAsync(Arch arch) => Expect.RunSafeAsync(ThrustSolutions.Solve(arch));

    // --- [THICKNESS]

    private static async Task<double> MarkedAsync(Arch arch, string name)
        => Assert.Single(await ThrustSolutions.Places(new ArchState(arch, [], 1d)).RunAsync(TestContext.Current.CancellationToken),
            mark => string.Equals(mark.Name, name, StringComparison.Ordinal)).At;

    private static async Task<string> SaidAsync(Arch arch, double crown) {
        Arch sized = ArchParameters.Ring.Written(new ArchState(arch, [], 1d), crown).ThrowIfFail().Arch;
        return ThrustSolutions.Sentence(sized, (await SolvedAsync(sized)).ToOption());
    }

    [Fact]
    public async Task ADryHalfRingThinsToTheThicknessMilankovitchFoundForItsRadius() {
        const double OfRadius = 0.1075;
        Assert.Equal(OfRadius / (2d - OfRadius), await MarkedAsync(Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 99 } }, "Thinnest that stands") / Span.Length, 0.0001);
    }

    public static TheoryData<ArchRing, double, string, string, string> Marks
        => new() {
            { new ArchRing(1d, 2d) { Count = 99 }, 0d, "Thinnest that stands", "Cannot stand alone", "Barely stands, line at its edge" },
            { new ArchRing(1d, 2d) { Count = 31 }, 9d, "Thinnest that stands", "No compression line in the loaded ring", "Barely stands, line at its edge" },
            { new ArchRing(1d, 2d) { Count = 13, Taper = 1.4, KeyWidth = 1.75, Keystone = true, Projection = 0.5 }, 0d,
                "Middle third", "Stands, line outside the middle third", "Stands, line in the middle third" },
        };

    [Theory]
    [MemberData(nameof(Marks), DisableDiscoveryEnumeration = true)]
    public async Task AMarkIsTheThicknessWhereWhatTheRingSaysOfItselfChanges(ArchRing ring, double wall, string mark, string below, string above) {
        Arch arch = Semicircle with { Ring = ring, Wall = Conversions.Present(wall > 0d, new ArchWall(wall, 2d)) };
        double at = await MarkedAsync(arch, mark);
        Assert.Equal((below, above), (await SaidAsync(arch, 0.99 * at), await SaidAsync(arch, 1.01 * at)));
    }

    // --- [THRUST]

    [Fact]
    public Task TwoRingsSolvedTogetherEachStateTheirOwnWeightAndPush()
        => Gen.Int[7, 24].Select(Gen.Int[7, 11]).SampleAsync(static async (pairs, percent) => {
            Seq<(int Count, double Crown)> rings = [(2 * pairs, percent / 100d), (4 * pairs, 0.15)];
            RingStability[] solved = await Fixtures.TogetherAsync([.. rings.Map<Func<Task<RingStability>>>(static ring => async () =>
                (await SolvedAsync(Semicircle with { Ring = new ArchRing(10d * ring.Crown, 1d) { Count = ring.Count } })).ThrowIfFail())]);
            Assert.All(solved, (ring, index) => {
                double radius = 0.5 + rings[index].Crown;
                double weight = double.Pi * (radius * radius - 0.25) / 2d;
                double halfMoment = (radius * radius * radius - 0.125) / 3d;
                Seq<JointThrust> beds = ring.Line.Joints;
                double push = (-beds[0].At.Real * weight / 2d - halfMoment) / beds[rings[index].Count / 2].At.Imaginary;
                Assert.Equal(weight, ring.Weight, weight * 0.0002);
                Assert.Equal(push / weight, ring.Push, 0.0002);
            });
        }, iter: 6);

    [Fact]
    public async Task AFlatArchStandsInTheMiddleThirdThoughNothingBoundsItsGreatestPush() {
        RingStability standing = (await SolvedAsync(new Arch(ArchShape.First(ArchType.Flat), Span) { Ring = new ArchRing(1d, 2.5) })).ThrowIfFail();
        Assert.Equal(Some(ThrustBand.MiddleThird), standing.LeastWithin);
        Assert.True(standing.PushRange.ToFin().ThrowIfFail().Greatest.IsNone);
        Assert.Empty(standing.Line.Departures(ThrustBand.MiddleThird));
    }

    [Fact]
    public async Task ATurnedOverArchCannotStandUnderDownwardGravity() {
        Arch hanging = Semicircle with { Shape = ArchShape.First(ArchType.Semicircular).Risen(-0.5), Ring = new ArchRing(1.5, 2d) };
        Arch shallow = new(ArchShape.First(ArchType.Segmental).Risen(-0.3), Span) { Ring = new ArchRing(0.8, 2d) };
        await Assert.AllAsync(Seq(hanging, shallow), static async arch =>
            Assert.Equal("Cannot stand alone", ThrustSolutions.Sentence(arch, (await SolvedAsync(arch)).ToOption())));
        Assert.Empty(await ThrustSolutions.Places(new ArchState(hanging, [], 1d)).RunAsync(TestContext.Current.CancellationToken));
    }

    // --- [WALLS]

    [Fact]
    public async Task GrowingTheWallAddsOnlyTheStripAboveTheSameLoadedRing() {
        Arch arch = Semicircle with { Ring = new ArchRing(2d, 2d) { Count = 40 }, Stilt = 1.5 };
        using Brep wall = Brep.CreateFromBox(new BoundingBox(-10d, 0d, 0d, 10d, 2d, 10d));
        ArchWall fit = WallFit.Around(wall, arch, ModelGrid.Model).ToFin().ThrowIfFail();
        ArchWall taller = fit with { Stations = fit.Stations.Map(static station => station with { CrestElevation = station.CrestElevation + 3d }).Strict() };
        double lower = (await SolvedAsync(arch with { Wall = fit })).ThrowIfFail().Weight * 100d;
        double upper = (await SolvedAsync(arch with { Wall = taller })).ThrowIfFail().Weight * 100d;
        double missingSectors = 49d * (double.Pi - 40d * double.SinPi(1d / 40d));
        Assert.Equal(14d * 8.5 - double.Pi * 25d / 2d, lower, missingSectors);
        Assert.Equal(14d * 3d, upper - lower, 1e-8);
    }

    [Fact]
    public async Task AWalledHorseshoeCarriesTheWallOverItsWidestPartThoughItsFeetOverhang() {
        Arch walled = new(ArchShape.First(ArchType.Horseshoe), Span) { Ring = new ArchRing(1.5, 2d) { Count = 15 }, Wall = new ArchWall(12d, 2d) };
        RingStability solved = (await SolvedAsync(walled)).ThrowIfFail();
        double strip = (await SolvedAsync(walled with { Wall = new ArchWall(15d, 2d) })).ThrowIfFail().Weight - solved.Weight;
        Assert.Equal(0.3 * (3d * double.Sqrt(0.5) / 2d + 0.3), strip, 0.00005);
        Assert.All(solved.Line.Joints, static joint => Assert.True(joint.Normal > 0d));
    }
}
