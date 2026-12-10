using System.Numerics;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ConstructionsTests {

    // --- [CATALOG]

    [Fact]
    public void FamiliesPartitionTheHistoricalCatalogAndEachTypeHasAToolbarIcon() {
        Seq<Arch> grouped = toSeq(ArchFamily.Items).Bind(static family => family.Types);
        Assert.Equal(grouped.Count, grouped.Distinct().Count);
        Assert.Equal(Arch.Items.OrderBy(static type => type.Key, StringComparer.Ordinal), grouped.OrderBy(static type => type.Key, StringComparer.Ordinal));
        string[] resources = typeof(Arch).Assembly.GetManifestResourceNames();
        Assert.All(grouped, type => Assert.Contains(resources, name => name.EndsWith($"{type.Key}.svg", StringComparison.Ordinal)));
    }

    [Fact]
    public void StruckHalfArchesJoinSpringingToTheRequestedCrown() =>
        Assert.All(Seq<(Arch Arch, double Rise)>(
            (Arch.Semicircular, 0.5),
            (Arch.Segmental, 0.3),
            (Arch.Horseshoe, 0.9),
            (Arch.PointedHorseshoe, 0.9),
            (Arch.Equilateral, 0.8660254037844386),
            (Arch.Lancet, 1.2),
            (Arch.Drop, 0.65),
            (Arch.ThreeCenteredOgee, 0.8),
            (Arch.ReverseOgee, 0.3),
            (Arch.Tented, 0.8660254037844386),
            (Arch.FourCenteredOgee, 0.8),
            (Arch.Depressed, 0.3),
            (Arch.Tudor, 0.4)),
            static row => {
                ArchChoice choice = ArchChoice.First(row.Arch);
                Intrados.Struck line = Assert.IsType<Intrados.Struck>(choice.Construction.Drawn(row.Rise));
                Assert.InRange(Complex.Abs(line.Arcs[0].Start - new Complex(-0.5, 0d)), 0d, RhinoMath.ZeroTolerance);
                Assert.InRange(Complex.Abs(line.Arcs[^1].End - new Complex(0d, row.Rise)), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Arcs.Zip(line.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.All(line.Arcs, arc => Assert.True(double.IsFinite(arc.Radius) && arc.Radius > 0d && double.Abs(arc.Sweep) > RhinoMath.ZeroTolerance, $"{row.Arch.Key}: {arc}"));
            });

    [Fact]
    public void FoiledIntradosHasHalfTheLobesPlusTheCrownAndAnIndependentEnclosure() =>
        Assert.All(Seq<(Arch Arch, int Lobes, ArchCrown Crown)>(
            (Arch.Trefoil, 3, ArchCrown.Rounded),
            (Arch.Trefoil, 3, ArchCrown.Pointed),
            (Arch.Cinquefoil, 5, ArchCrown.Rounded),
            (Arch.Cinquefoil, 5, ArchCrown.Pointed),
            (Arch.Multifoil, 7, ArchCrown.Rounded),
            (Arch.Multifoil, 9, ArchCrown.Pointed),
            (Arch.Multifoil, 17, ArchCrown.Rounded)),
            static row => {
                ArchChoice choice = ArchChoice.Validated(row.Arch, row.Crown, row.Lobes).ThrowIfFail();
                Intrados.Struck line = Assert.IsType<Intrados.Struck>(choice.Construction.Drawn(choice.Construction.RiseRatios.Mid));
                Assert.Equal((row.Lobes + 1) / 2, line.Arcs.Count);
                ArchArc enclosure = Assert.Single(line.Enclosure);
                Assert.InRange(Complex.Abs(enclosure.Start - new Complex(-0.5, 0d)), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Arcs.Zip(line.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.NotEqual(enclosure.Center, line.Arcs[0].Center);
            });

    [Fact]
    public void UnsupportedCrownAndLobeCountHaveDistinctFailures() {
        Assert.Equal(ArchReason.CrownOutside, Expect<Fault<ArchReason>>.Failed(ArchChoice.Validated(Arch.Semicircular, ArchCrown.Pointed, 1)).Reason);
        Assert.Equal(ArchReason.LobesOutside, Expect<Fault<ArchReason>>.Failed(ArchChoice.Validated(Arch.Multifoil, ArchCrown.Rounded, 8)).Reason);
    }

    // --- [OFFSETS]

    [Fact]
    public void ConvexOffsetIncreasesRadiusAndSpringingDistance() {
        ArchArc arc = new(Complex.Zero, new(-0.5, 0d), -Math.PI / 2d);
        ArchArc offset = Assert.Single(ArchArc.Offset([arc], 0.1).ThrowIfFail());
        Assert.Equal(0.6, offset.Radius, RhinoMath.ZeroTolerance);
        Assert.InRange(Complex.Abs(offset.Start - new Complex(-0.6, 0d)), 0d, RhinoMath.ZeroTolerance);
        Assert.InRange(Complex.Abs(offset.End - new Complex(0d, 0.6)), 0d, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public void ConcaveOffsetShrinksTheCircleAndRoundsTheCrownJoint() {
        ArchArc arc = new(new(-0.5, 0.5), new(-0.5, 0d), Math.PI / 2d);
        Seq<ArchArc> offset = ArchArc.Offset([arc], 0.1).ThrowIfFail();
        Assert.Equal(2, offset.Count);
        Assert.Equal(0.4, offset[0].Radius, RhinoMath.ZeroTolerance);
        Assert.Equal(0.1, offset[1].Radius, RhinoMath.ZeroTolerance);
        Assert.InRange(Complex.Abs(offset[0].End - new Complex(-0.1, 0.5)), 0d, RhinoMath.ZeroTolerance);
        Assert.InRange(Complex.Abs(offset[0].End - offset[1].Start), 0d, RhinoMath.ZeroTolerance);
        Assert.InRange(Complex.Abs(offset[1].End - new Complex(0d, 0.6)), 0d, RhinoMath.ZeroTolerance);
    }

    [Theory]
    [InlineData(0.5)]
    [InlineData(0.501)]
    public void ConcaveOffsetAtOrBeyondItsRadiusFailsAsRingThick(double distance) =>
        Assert.Equal(ArchReason.RingThick, Expect<Fault<ArchReason>>.Failed(ArchArc.Offset([new(new(-0.5, 0.5), new(-0.5, 0d), Math.PI / 2d)], distance)).Reason);
}
