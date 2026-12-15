using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProfilesTests {

    // --- [CATALOG]

    [Fact]
    public void FamiliesPartitionAllArchTypesAndTheirIconsExist() {
        Seq<ArchType> grouped = toSeq(ArchFamily.Items).Bind(static family => toSeq(ArchType.Items).Filter(type => type.Family == family));
        Assert.Equal(ArchType.Items.OrderBy(static type => type.Key, StringComparer.Ordinal), grouped.OrderBy(static type => type.Key, StringComparer.Ordinal));
        Assert.All(ArchFamily.Items, static family => Assert.Contains(ArchType.Items, type => type.Family == family));
        string[] resources = typeof(ArchType).Assembly.GetManifestResourceNames();
        Assert.All(grouped, type => Assert.Contains(resources, name => name.EndsWith($"{type.Key}.svg", StringComparison.Ordinal)));
    }

    [Fact]
    public void StruckHalfArchesJoinSpringingToTheRequestedCrown()
        => Assert.All(Seq<(ArchType Type, double Rise)>(
            (ArchType.Semicircular, 0.5),
            (ArchType.Segmental, 0.3),
            (ArchType.Horseshoe, 0.9),
            (ArchType.PointedHorseshoe, 0.9),
            (ArchType.Equilateral, 0.8660254037844386),
            (ArchType.Lancet, 1.2),
            (ArchType.Drop, 0.65),
            (ArchType.ThreeCenteredOgee, 0.8),
            (ArchType.ReverseOgee, 0.3),
            (ArchType.Tented, 0.8660254037844386),
            (ArchType.FourCenteredOgee, 0.8),
            (ArchType.Depressed, 0.3),
            (ArchType.Tudor, 0.4)),
            static row => {
                ArchLine.Struck line = Assert.IsType<ArchLine.Struck>(ArchShape.First(row.Type).Profile.Line(row.Rise).ThrowIfFail());
                Assert.InRange(Complex.Abs(line.Line.Start - Strokes.Springing), 0d, RhinoMath.ZeroTolerance);
                Assert.InRange(Complex.Abs(line.Line.End - new Complex(0d, row.Rise)), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Line.Arcs.Zip(line.Line.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.All(line.Line.Arcs, arc =>
                    Assert.True(double.IsFinite(arc.Circle.Radius) && arc.Circle.Radius > 0d && double.Abs(arc.Sweep) > RhinoMath.ZeroTolerance, $"{row.Type.Key}: {arc}"));
            });

    [Fact]
    public void FoiledLinesHaveHalfTheLobesPlusTheCrownAndAnIndependentEnclosure()
        => Assert.All(Seq<(ArchType Type, int Lobes, ArchCrown Crown)>(
            (ArchType.Trefoil, 3, ArchCrown.Rounded),
            (ArchType.Trefoil, 3, ArchCrown.Pointed),
            (ArchType.Cinquefoil, 5, ArchCrown.Rounded),
            (ArchType.Cinquefoil, 5, ArchCrown.Pointed),
            (ArchType.Multifoil, 7, ArchCrown.Rounded),
            (ArchType.Multifoil, 9, ArchCrown.Pointed),
            (ArchType.Multifoil, 17, ArchCrown.Rounded)),
            static row => {
                ArchShape shape = ArchShape.Validated(row.Type, row.Crown, row.Lobes).ThrowIfFail();
                ArchLine.Struck line = Assert.IsType<ArchLine.Struck>(shape.Profile.Line(shape.Profile.RiseRatios.Mid).ThrowIfFail());
                Assert.Equal((row.Lobes + 1) / 2, line.Line.Arcs.Count);
                CircularArc enclosure = Assert.Single(line.Enclosure.Arcs);
                Assert.InRange(Complex.Abs(enclosure.Start - Strokes.Springing), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Line.Arcs.Zip(line.Line.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.NotEqual(enclosure.Center, line.Line.Arcs[0].Center);
            });

    [Fact]
    public void UnsupportedCrownAndLobeCountHaveDistinctFailures() {
        Assert.Equal(ArchReason.CrownOutside, ArchShape.Validated(ArchType.Semicircular, ArchCrown.Pointed, 1).RequireFailure().Single<Fault<ArchReason>>().Reason);
        Assert.Equal(ArchReason.LobesOutside, ArchShape.Validated(ArchType.Multifoil, ArchCrown.Rounded, 8).RequireFailure().Single<Fault<ArchReason>>().Reason);
    }

    // --- [RINGS]

    [Theory]
    [InlineData(0.5)]
    [InlineData(0.501)]
    public void ConcaveEnclosureAtOrBeyondItsRadiusFailsAsRingThick(double ring) {
        ArcChain concave = ArcChain.Validated([new CircularArc(new(-0.5, 0.5), new(-0.5, 0d), double.Pi / 2d)], RhinoMath.ZeroTolerance).ThrowIfFail();
        Assert.Equal(
            ArchReason.RingThick,
            new ArchLine.Struck(concave, concave).Fits(1d, ArchBody.Validated(ring, 1d, 1, None).ThrowIfFail()).RequireFailure().Single<Fault<ArchReason>>().Reason);
    }
}
