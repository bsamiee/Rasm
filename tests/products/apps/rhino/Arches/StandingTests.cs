using System.Numerics;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Inspection;
using Arches.Walls;
using CsCheck;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Arches;
using Rasm.Masonry.Stability;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StandingTests {
    private static ArchSpan Span { get; } = ArchSpan.Create(Springings.Span.Start, Springings.Span.End, -Vector3d.YAxis);

    private static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);

    [Fact]
    public async Task AForceMarkerResolvesTheSolvedBedOnItsOwnBayAndOwner() {
        Arch arch = Semicircle with { Ring = new ArchRing(1.4d, 1d) { Count = 13, Keystone = true, KeyWidth = 1.5d } };
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        RingStability solution = (await SolvedAsync(arch)).ThrowIfFail();
        Guid owner = Guid.NewGuid();
        const int Bay = 2;
        int ordinal = section.Ring.Count / 2;
        Key marker = ThrustDrawing.BedKey(owner, Bay, ordinal);
        (int pickedBay, int pickedBed) = ThrustDrawing.SelectedBed(Some(marker), owner).ToFin().ThrowIfFail();
        BedThrust bed = solution.Beds.At(pickedBed).ToFin().ThrowIfFail();

        Assert.Equal(Bay, pickedBay);
        Assert.Same(solution.Line.Joints[ordinal], bed.Result);
        Assert.Equal(section.Across(section.Beds[ordinal]), bed.Result.Joint);
        Assert.NotEqual(section.Sections[ordinal], bed.Result.Joint);
        Assert.True(ThrustDrawing.SelectedBed(Some(marker), Guid.NewGuid()).IsNone);
        Assert.True(solution.Beds.At(section.Beds.Count).IsNone);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(0.3048d)]
    public async Task AFlatArchReportsTheLeastThrustInTheMiddleThirdEvenWhenTheUpperBoundIsUnbounded(double metres) {
        ArchShape shape = ArchShape.First(ArchType.Flat);
        ArchSpan span = Span.Reaching(4d / metres).ThrowIfFail();
        Arch arch = new(shape, span) { Ring = RingProportions.Of(shape.Type).Sized(span.Length, metres) };
        CancellationToken token = TestContext.Current.CancellationToken;
        MasonryRing ring = arch.Section.ToFin().Bind(section => RingStability.Loaded(section, None, new Complex(0d, -1d), token)).ThrowIfFail();
        (Option<ThrustLine> least, Option<ThrustLine> greatest) = ring.Range(token, ThrustBand.MiddleThird).ThrowIfFail();
        RingStability standing = (await SolvedAsync(arch)).ThrowIfFail();

        Assert.True(greatest.IsNone);
        Assert.Equal(ThrustBand.MiddleThird, standing.LeastWithin.ToFin().ThrowIfFail());
        Assert.Empty(standing.Line.Departures(ThrustBand.MiddleThird));
        Assert.Equal(least.ToFin().ThrowIfFail().Thrust, standing.Line.Thrust, 1e-8);
    }

    [Fact]
    public async Task NinetyNineDryVoussoirsLoseEquilibriumAtThePublishedLeastThickness() {
        Arch arch = Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 99 } };
        ArchState state = new(arch, [], 1d);
        _ = await ThrustSolutions.Places(state).RunAsync(TestContext.Current.CancellationToken);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParameters.Ring.Domain(state)).Scale;
        Landmark least = Assert.Single(scale.Landmarks, static mark => mark.Name is "Thinnest that stands");
        Assert.Equal(0.0568, least.At / arch.Length, 0.0001);
        Arch thin = ArchParameters.Ring.Written(state, 0.0566 * arch.Length).ThrowIfFail().Arch;
        Arch thick = ArchParameters.Ring.Written(state, 0.057 * arch.Length).ThrowIfFail().Arch;
        RingStability departed = (await SolvedAsync(thin)).ThrowIfFail();
        Assert.False(departed.Stands);
        Assert.NotEmpty(departed.Line.Departures(ThrustBand.Ring));
        Assert.Equal("Cannot stand alone", ThrustSolutions.Sentence(thin, departed));
        RingStability edge = (await SolvedAsync(thick)).ThrowIfFail();
        Assert.True(edge.Stands);
        Assert.Equal("Barely stands, line at its edge", ThrustSolutions.Sentence(thick, edge));
        Assert.Equal(100, edge.Line.Joints.Count);
        JointThrust hinge = Optional(edge.Line.Joints.Take(50).MinBy(static joint => joint.Eccentricity)).ToFin().ThrowIfFail();
        Assert.Equal(54.5, double.RadiansToDegrees(hinge.At.Phase) - 90d, 2d);
    }

    [Fact]
    public async Task TheMiddleThirdMarkCarriesTheActualKeyAndTaperInsideEveryBedsCentralThird() {
        ArchState state = new(Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 13, Taper = 1.4, KeyWidth = 1.75, Keystone = true, Projection = 0.5 },
        }, [], 1d);
        _ = await ThrustSolutions.Places(state).RunAsync(TestContext.Current.CancellationToken);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParameters.Ring.Domain(state)).Scale;
        Landmark middle = Assert.Single(scale.Landmarks, static mark => mark.Name is "Middle third");
        Arch arch = ArchParameters.Ring.Written(state, middle.At).ThrowIfFail().Arch;
        RingStability standing = (await SolvedAsync(arch)).ThrowIfFail();
        Assert.Equal("Stands, line in the middle third", ThrustSolutions.Sentence(arch, standing));
        Assert.Equal(14, standing.Line.Joints.Count);
        Assert.All(standing.Line.Joints, static joint => {
            double share = Complex.Abs(joint.At - joint.Joint.Intrados) / Complex.Abs(joint.Joint.Span);
            Assert.InRange(share, 1d / 3d - 1e-6, 2d / 3d + 1e-6);
            Assert.True(joint.Normal > 0d);
        });
        Assert.Contains(standing.Line.Joints, static joint => double.Abs(joint.Eccentricity) >= 0.33);
        Arch below = ArchParameters.Ring.Written(state, 0.99 * middle.At).ThrowIfFail().Arch;
        Assert.NotEmpty((await SolvedAsync(below)).ThrowIfFail().Line.Departures(ThrustBand.MiddleThird));
    }

    [Fact]
    public Task SimultaneousRingEditsBalanceTheWeightAndMomentOfEachSeparateArch()
        => Gen.Int[7, 24].Select(Gen.Int[7, 11]).SampleAsync(async (pairs, percent) => {
            int count = 2 * pairs;
            Arch first = Semicircle with { Ring = new ArchRing(percent / 10d, 1d) { Count = count } };
            Arch second = first with { Ring = new ArchRing(1.5, 3d) { Count = 2 * count } };
            RingStability[] results = await Fixtures.TogetherAsync(
                async () => (await SolvedAsync(first)).ThrowIfFail(),
                async () => (await SolvedAsync(second)).ThrowIfFail());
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
    public async Task TheLeastThicknessUnderAWallIsTheBoundaryForThatLoadAlone() {
        Arch arch = Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 31 }, Wall = Some(new ArchWall(9d, 2d)) };
        ArchState loaded = new(arch, [], 1d);
        ArchState bare = new(arch with { Wall = None }, [], 1d);
        CancellationToken token = TestContext.Current.CancellationToken;
        Landmark dry = Assert.Single(await ThrustSolutions.Places(bare).RunAsync(token), static mark => mark.Name is "Thinnest that stands");
        Landmark walled = Assert.Single(await ThrustSolutions.Places(loaded).RunAsync(token), static mark => mark.Name is "Thinnest that stands");
        Assert.NotEqual(dry.At, walled.At, 4);
        Arch less = ArchParameters.Ring.Written(loaded, walled.At * 0.99).ThrowIfFail().Arch;
        Arch more = ArchParameters.Ring.Written(loaded, walled.At * 1.01).ThrowIfFail().Arch;
        Option<RingStability> below = (await SolvedAsync(less)).ToOption();
        Assert.False(below.Exists(static solution => solution.Stands));
        Assert.Equal("No compression line in the loaded ring", ThrustSolutions.Sentence(less, below));
        Assert.Equal("Barely stands, line at its edge", ThrustSolutions.Sentence(more, (await SolvedAsync(more)).ToOption()));
    }

    [Fact]
    public async Task GrowingTheWallAddsOnlyTheStripAboveTheSameLoadedRing() {
        Arch arch = Semicircle with { Ring = new ArchRing(2d, 2d) { Count = 40 }, Stilt = 1.5 };
        using Brep wall = Brep.CreateFromBox(new BoundingBox(-10d, 0d, 0d, 10d, 2d, 10d));
        Assert.NotNull(wall);
        ArchWall fit = WallFit.Around(wall, arch, ModelGrid.Model).ToFin().ThrowIfFail();
        Arch loaded = arch with { Wall = Some(fit) };
        Arch taller = arch with {
            Wall = Some(fit with {
                Top = fit.Top + 3d,
                CrestElevation = fit.CrestElevation.Map(static crest => crest + 3d),
                Stations = fit.Stations.Map(static station => station with { CrestElevation = station.CrestElevation + 3d }).Strict(),
            })
        };
        double lower = (await SolvedAsync(loaded)).ThrowIfFail().Weight * 100d;
        double upper = (await SolvedAsync(taller)).ThrowIfFail().Weight * 100d;
        double missingSectors = 49d * (double.Pi - 40d * double.SinPi(1d / 40d));
        Assert.Equal(14d * 8.5 - double.Pi * 25d / 2d, lower, missingSectors);
        Assert.Equal(14d * 3d, upper - lower, 1e-8);
    }

    [Fact]
    public async Task AThinHorseshoeCannotAdvertiseSupportInTheMiddleThird() {
        Arch arch = new(ArchShape.First(ArchType.Horseshoe), Span) { Ring = new ArchRing(10d / 12d, 1d) };
        Assert.False((await SolvedAsync(arch)).ToOption().Exists(static solution => solution.Stands));
        Assert.DoesNotContain(await ThrustSolutions.Places(new ArchState(arch, [], 1d)).RunAsync(TestContext.Current.CancellationToken), static mark => mark.Name is "Middle third");
    }

    [Fact]
    public async Task ATurnedOverArchCannotStandUnderDownwardGravity() {
        Arch hanging = Semicircle with { Shape = ArchShape.First(ArchType.Semicircular).Risen(-0.5), Ring = new ArchRing(1.5, 2d) };
        Option<RingStability> impossible = (await SolvedAsync(hanging)).ToOption();
        Assert.True(impossible.IsNone);
        Assert.Equal("Cannot stand alone", ThrustSolutions.Sentence(hanging, impossible));
        Assert.Empty(await ThrustSolutions.Places(new ArchState(hanging, [], 1d)).RunAsync(TestContext.Current.CancellationToken));

        Arch shallow = new(ArchShape.First(ArchType.Segmental).Risen(-0.3), Span) { Ring = new ArchRing(0.8, 2d) };
        RingStability wedged = (await SolvedAsync(shallow)).ThrowIfFail();
        Assert.False(wedged.Stands);
        Assert.True(wedged.Weight > 0d);
        Assert.NotEmpty(wedged.Line.Departures(ThrustBand.Ring));
        Assert.Equal("Cannot stand alone", ThrustSolutions.Sentence(shallow, wedged));
    }

    [Fact]
    public async Task AWalledHorseshoeCountsOnlyUpwardSpandrelLoadWithoutFailingOverhangingFeet() {
        Arch walled = new(ArchShape.First(ArchType.Horseshoe), Span) {
            Ring = new ArchRing(1.5, 2d) { Count = 15 },
            Wall = Some(new ArchWall(12d, 2d)),
        };
        RingStability solved = (await SolvedAsync(walled)).ThrowIfFail();
        Arch taller = walled with { Wall = Some(new ArchWall(15d, 2d)) };
        double strip = (await SolvedAsync(taller)).ThrowIfFail().Weight - solved.Weight;
        double width = 3d * double.Sqrt(0.5) / 2d + 0.3;
        Assert.Equal(0.3 * width, strip, 0.00005);
        Assert.Equal(16, solved.Line.Joints.Count);
        Assert.All(solved.Line.Joints, static joint => Assert.True(joint.Normal > 0d));
    }

    private static Task<Fin<RingStability>> SolvedAsync(Arch arch) => Expect.RunSafeAsync(ThrustSolutions.Solve(arch));
}
