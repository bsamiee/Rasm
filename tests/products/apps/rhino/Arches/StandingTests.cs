using System.Globalization;
using System.Numerics;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Inspection;
using Arches.Walls;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StandingTests {
    private static ArchSpan Span { get; } = ArchSpan.Create(Springings.Span.Start, Springings.Span.End, -Vector3d.YAxis);
    private static Arch Semicircle => new(ArchShape.First(ArchType.Semicircular), Span);

    private static string Said(Arch arch, Fin<RingStability> solved)
        => solved.Match(
            Succ: standing => ThrustSolutions.Sentence(standing, arch).Written(new QuantityFormat(CultureInfo.InvariantCulture)),
            Fail: error => ThrustSolutions.Unavailable(arch, error));

    private static async Task<Detent> MarkedAsync(ArchState state, string name) {
        _ = await ThrustSolutions.Places(state).RunTestAsync();
        return Assert.Single(Assert.IsType<Domain<double>.Measured>(ArchParameters.Ring.Domain(state)).Scale.Detents, mark => string.Equals(mark.Name, name, StringComparison.Ordinal));
    }

    // --- [THICKNESS]

    [Fact]
    public async Task NinetyNineDryVoussoirsLoseEquilibriumAtThePublishedLeastThickness() {
        ArchState state = Springings.InMetres(Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 99 } });
        Assert.Equal(0.0568, (await MarkedAsync(state, "Thinnest that stands")).At / Span.Length, 0.0001);
        Arch thin = ArchParameters.Ring.Written(state, 0.0566 * Span.Length).ThrowIfFail().Arch;
        Arch thick = ArchParameters.Ring.Written(state, 0.057 * Span.Length).ThrowIfFail().Arch;
        RingStability departed = await ThrustSolutions.Solve(thin).RunTestAsync();
        Assert.False(departed.Stands);
        Assert.NotEmpty(departed.Line.Departures(ThrustBand.Ring));
        Assert.StartsWith("Falls", Said(thin, departed), StringComparison.Ordinal);
        RingStability edge = await ThrustSolutions.Solve(thick).RunTestAsync();
        Assert.True(edge.Stands);
        Assert.StartsWith("Stands, with the thrust close to the edge of a joint", Said(thick, edge), StringComparison.Ordinal);
        Assert.Equal(100, edge.Line.Joints.Count);
        JointThrust hinge = Optional(edge.Line.Joints.Take(50).MinBy(static joint => joint.Eccentricity)).ToFin().ThrowIfFail();
        Assert.Equal(54.5, double.RadiansToDegrees(hinge.At.Phase) - 90d, 2d);
    }

    [Fact]
    public async Task AFixedPierGivesTheSameMinimumCrownFromEitherSideOfTheFirstSpringerCut() {
        Arch neighbor = Semicircle with { Ring = new ArchRing(0.75, 2d) };
        Arcade row = new(2) { Piers = [1d], Own = [None, Some(neighbor)] };
        ArchState thin = Placed(0.2);
        ArchState thick = Placed(1d);
        Assert.True(thin.Arch.Stood[0].Ends.Right.IsNone);
        Assert.True(thick.Arch.Stood[0].Ends.Right.IsSome);
        Detent before = await MarkedAsync(thin, "Thinnest that stands");
        Detent after = await MarkedAsync(thick, "Thinnest that stands");
        Assert.Equal(before.At, after.At, 10);

        ArchState Placed(double crown) => Springings.InMetres((Semicircle with { Ring = new ArchRing(crown, 2d) }).Rowed(row).ThrowIfFail());
    }

    [Fact]
    public async Task OnlyEditingEveryArchIncludesTheBaysBesideAMovedPier() {
        Arch arch = Semicircle with { Ring = new ArchRing(1d, 2d) };
        Arch row = arch.Rowed(new Arcade(3)).Bind(static arches => arches.Shifted(0, arches.Length / 4d)).ThrowIfFail();
        ArchState state = Springings.InMetres(row);
        Detent standard = await MarkedAsync(state, "Thinnest that stands");
        Arch edited = ArchParameters.Ring.Written(state, standard.At).ThrowIfFail().Arch;
        Assert.Equal(row.Row.Own, edited.Row.Own);
        Assert.Equal(standard.At, edited.Stood[2].Ring.ToFin().ThrowIfFail().Crown);

        StateSource<ArchState> source = StateSource.Held(state);
        StateSource<ArchState> every = ArchState.EveryBay(source);
        Detent mark = await MarkedAsync(Assert.Single(await every.Read.RunTestAsync()), "Thinnest that stands");
        Assert.Equal(standard.At / row.Length, mark.At / row.Stood[0].Length, 10);
        await every.Write(new Commit<ArchState>(nameof(ArchParameters.Ring), held => ArchParameters.Ring.Written(held, mark.At))).RunTestAsync();
        Arch changed = Assert.Single(await source.Read.RunTestAsync()).Arch;
        Assert.All(changed.Stood, (bay, index) => {
            Assert.Equal(row.Stood[index].Length, bay.Length, 10);
            Assert.Equal(mark.At, bay.Ring.ToFin().ThrowIfFail().Crown);
        });
    }

    [Fact]
    public async Task TheMiddleThirdMarkCarriesTheActualKeyAndTaperInsideEveryBedsCentralThird() {
        ArchState state = Springings.InMetres(Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 13, Taper = 1.4, KeyWidth = 1.75, Keystone = true, Projection = 0.5 },
        });
        double middle = (await MarkedAsync(state, "Middle third")).At;
        Arch arch = ArchParameters.Ring.Written(state, middle).ThrowIfFail().Arch;
        RingStability standing = await ThrustSolutions.Solve(arch).RunTestAsync();
        Assert.StartsWith("Stands, with the thrust in the middle third", Said(arch, standing), StringComparison.Ordinal);
        Assert.Equal(14, standing.Line.Joints.Count);
        Assert.All(standing.Line.Joints, static joint => {
            double share = Complex.Abs(joint.At - joint.Joint.Intrados) / Complex.Abs(joint.Joint.Span);
            Assert.InRange(share, 1d / 3d - 1e-6, 2d / 3d + 1e-6);
            Assert.True(joint.Normal > 0d);
        });
        Assert.Contains(standing.Line.Joints, static joint => double.Abs(joint.Eccentricity) >= 0.33);
        Arch below = ArchParameters.Ring.Written(state, 0.99 * middle).ThrowIfFail().Arch;
        Assert.NotEmpty((await ThrustSolutions.Solve(below).RunTestAsync()).Line.Departures(ThrustBand.MiddleThird));
    }

    [Fact]
    public async Task TheLeastThicknessUnderAWallIsTheBoundaryForThatLoadAlone() {
        ArchState bare = Springings.InMetres(Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 31 } });
        ArchState loaded = Springings.InMetres(bare.Arch with { Wall = new ArchWall(9d, 2d) });
        Detent dry = await MarkedAsync(bare, "Thinnest that stands");
        Detent walled = await MarkedAsync(loaded, "Thinnest that stands");
        Assert.NotEqual(dry.At, walled.At, 4);
        Arch less = ArchParameters.Ring.Written(loaded, walled.At * 0.99).ThrowIfFail().Arch;
        Arch more = ArchParameters.Ring.Written(loaded, walled.At * 1.01).ThrowIfFail().Arch;
        Fin<RingStability> below = await Expect.RunSafeAsync(ThrustSolutions.Solve(less));
        Assert.False(below.Exists(static solution => solution.Stands));
        Assert.StartsWith("Falls", Said(less, below), StringComparison.Ordinal);
        Assert.StartsWith("Stands, with the thrust close to the edge of a joint", Said(more, await ThrustSolutions.Solve(more).RunTestAsync()), StringComparison.Ordinal);
    }

    [Fact]
    public async Task AThinHorseshoeCannotAdvertiseSupportInTheMiddleThird() {
        Arch arch = new(ArchShape.First(ArchType.Horseshoe), Span) { Ring = new ArchRing(10d / 12d, 1d) };
        Assert.False((await Expect.RunSafeAsync(ThrustSolutions.Solve(arch))).Exists(static solution => solution.Stands));
        Assert.DoesNotContain(await ThrustSolutions.Places(Springings.InMetres(arch)).RunTestAsync(), static mark => mark.Name is "Middle third");
    }

    // --- [THRUST]

    [Fact]
    public async Task AForceMarkerResolvesTheSolvedBedOnItsOwnBayAndOwner() {
        Arch arch = Semicircle with { Ring = new ArchRing(1.4d, 1d) { Count = 13, Keystone = true, KeyWidth = 1.5d } };
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        RingStability solution = await ThrustSolutions.Solve(arch).RunTestAsync();
        Guid owner = Guid.NewGuid();
        const int Bay = 2;
        int ordinal = section.Ring.Count / 2;
        Key marker = ThrustDrawing.BedKey(owner, Bay, ordinal);
        (int pickedBay, int pickedBed) = ThrustDrawing.SelectedBed(Some(marker), owner).ToFin().ThrowIfFail();
        BedThrust bed = solution.Beds.At(pickedBed).ToFin().ThrowIfFail();

        Assert.Equal(Bay, pickedBay);
        Assert.Same(solution.Line.Joints[ordinal], bed.Result);
        Expect.Close(section.Inner(section.Beds[ordinal]), bed.Result.Joint.Intrados, 1e-9);
        Expect.Close(section.Outer(section.Beds[ordinal]), bed.Result.Joint.Extrados, 1e-9);
        Assert.True(Complex.Abs(section.Sections[ordinal].Joint.Intrados - bed.Result.Joint.Intrados) > 1e-3);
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
        RigidBlockRing ring = arch.Section.ToFin().Bind(static section => section.Loaded()).ThrowIfFail();
        (Option<ThrustLine> least, Option<ThrustLine> greatest) = ring.Range(ThrustBand.MiddleThird, TestContext.Current.CancellationToken).ThrowIfFail();
        RingStability standing = await ThrustSolutions.Solve(arch).RunTestAsync();

        Assert.True(greatest.IsNone);
        Assert.Equal(ThrustBand.MiddleThird, standing.LeastWithin.ToFin().ThrowIfFail());
        Assert.Empty(standing.Line.Departures(ThrustBand.MiddleThird));
        Assert.Equal(least.ToFin().ThrowIfFail().Thrust, standing.Line.Thrust, 1e-8);
    }

    [Fact]
    public Task SimultaneousRingEditsBalanceTheWeightAndMomentOfEachSeparateArch()
        => Gen.Int[7, 24].Select(Gen.Int[7, 11]).SampleAsync(static async (pairs, percent) => {
            int count = 2 * pairs;
            Arch first = Semicircle with { Ring = new ArchRing(percent / 10d, 1d) { Count = count } };
            Arch second = first with { Ring = new ArchRing(1.5, 3d) { Count = 2 * count } };
            RingStability[] results = await Fixtures.TogetherAsync(
                () => ThrustSolutions.Solve(first).RunTestAsync().AsTask(),
                () => ThrustSolutions.Solve(second).RunTestAsync().AsTask());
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
    public async Task ATurnedOverArchCannotStandUnderDownwardGravity() {
        Arch hanging = Semicircle with { Shape = ArchShape.First(ArchType.Semicircular).Risen(-0.5), Ring = new ArchRing(1.5, 2d) };
        Fin<RingStability> unsupported = await Expect.RunSafeAsync(ThrustSolutions.Solve(hanging));
        Expect.FailedReason(unsupported, MasonryReason.Unstable);
        Assert.Equal("Falls, as nothing holds its stones together", Said(hanging, unsupported));
        Assert.Empty(await ThrustSolutions.Places(Springings.InMetres(hanging)).RunTestAsync());

        Arch shallow = new(ArchShape.First(ArchType.Segmental).Risen(-0.3), Span) { Ring = new ArchRing(0.8, 2d) };
        RingStability wedged = await ThrustSolutions.Solve(shallow).RunTestAsync();
        Assert.False(wedged.Stands);
        Assert.True(wedged.Weight > 0d);
        Assert.NotEmpty(wedged.Line.Departures(ThrustBand.Ring));
        Assert.StartsWith("Falls", Said(shallow, wedged), StringComparison.Ordinal);
    }

    // --- [WALLS]

    [Fact]
    public async Task GrowingTheWallAddsOnlyTheStripAboveTheSameLoadedRing() {
        Arch arch = Semicircle with { Ring = new ArchRing(2d, 2d) { Count = 40 }, Stilt = 1.5 };
        using Brep wall = Brep.CreateFromBox(new BoundingBox(-10d, 0d, 0d, 10d, 2d, 10d));
        Assert.IsType<Brep>(wall);
        ArchWall fit = ArchWall.Around(wall, arch, ModelGrid.Model).ToFin().ThrowIfFail();
        ArchWall taller = fit with {
            Top = fit.Top + 3d,
            CrestElevation = fit.CrestElevation.Map(static crest => crest + 3d),
            Stations = fit.Stations.Map(static station => station with { CrestElevation = station.CrestElevation + 3d }).Strict(),
        };
        double lower = (await ThrustSolutions.Solve(arch with { Wall = fit }).RunTestAsync()).Weight * 100d;
        double upper = (await ThrustSolutions.Solve(arch with { Wall = taller }).RunTestAsync()).Weight * 100d;
        double missingSectors = 49d * (double.Pi - 40d * double.SinPi(1d / 40d));
        Assert.Equal(14d * 8.5 - double.Pi * 25d / 2d, lower, missingSectors);
        Assert.Equal(14d * 3d, upper - lower, 1e-8);
    }

    [Fact]
    public async Task AWalledHorseshoeCountsOnlyUpwardSpandrelLoadWithoutFailingOverhangingFeet() {
        Arch walled = new(ArchShape.First(ArchType.Horseshoe), Span) { Ring = new ArchRing(1.5, 2d) { Count = 15 }, Wall = new ArchWall(12d, 2d) };
        RingStability solved = await ThrustSolutions.Solve(walled).RunTestAsync();
        double strip = (await ThrustSolutions.Solve(walled with { Wall = new ArchWall(15d, 2d) }).RunTestAsync()).Weight - solved.Weight;
        double width = 3d * double.Sqrt(0.5) / 2d + 0.3;
        Assert.Equal(0.3 * width, strip, 0.00005);
        Assert.Equal(16, solved.Line.Joints.Count);
        Assert.All(solved.Line.Joints, static joint => Assert.True(joint.Normal > 0d));
    }
}
