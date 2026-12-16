using System.Numerics;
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
                ProfileLine.Struck line = Assert.IsType<ProfileLine.Struck>(ArchShape.First(row.Type).Risen(row.Rise).Profile.Line);
                Assert.InRange(Complex.Abs(line.Half.Start - Strokes.Foot), 0d, RhinoMath.ZeroTolerance);
                Assert.InRange(Complex.Abs(line.Half.End - new Complex(0d, row.Rise)), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Half.Arcs.Zip(line.Half.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.All(line.Half.Arcs, arc =>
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
                ArchProfile profile = ArchShape.Create(row.Type, row.Crown, row.Lobes, 0d).Profile;
                ProfileLine.Struck line = Assert.IsType<ProfileLine.Struck>(profile.Line);
                Assert.Equal((row.Lobes + 1) / 2, line.Half.Arcs.Count);
                CircularArc enclosure = Assert.Single(profile.Arcs);
                Assert.InRange(Complex.Abs(enclosure.Start - Strokes.Foot), 0d, RhinoMath.ZeroTolerance);
                Assert.All(line.Half.Arcs.Zip(line.Half.Arcs.Tail), static pair => Assert.InRange(Complex.Abs(pair.First.End - pair.Second.Start), 0d, RhinoMath.ZeroTolerance));
                Assert.NotEqual(enclosure.Center, line.Half.Arcs[0].Center);
            });

    [Fact]
    public void CrownsAndLobesATypeLacksFallBackToItsOwn() {
        Assert.Equal((ArchCrown.Rounded, 1), ArchShape.Create(ArchType.Semicircular, ArchCrown.Pointed, 5, 0.5) switch { var shape => (shape.Crown, shape.Lobes) });
        Assert.Equal((ArchCrown.Pointed, 2), ArchShape.Create(ArchType.Multifoil, ArchCrown.Pointed, 1, 0d) switch { var shape => (shape.Crown, shape.Lobes) });
    }
}
