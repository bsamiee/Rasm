using System.Numerics;
using CsCheck;
using Rasm.Masonry.Arches;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests.Arches;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingUnitsTests {
    [Fact]
    public void EachVoussoirIsOneCounterclockwiseAnnularSectorBetweenItsJointsNumberedFromTheCrown()
        => Gen.Int[2, 40].Select(Gen.Int[1, 40], Gen.OneOf(0d, 0.004d)).Sample(static (count, percent, joint) => {
            double outer = 0.5 + percent / 100d;
            RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(outer - 0.5, 0.2) { Count = count, Joint = joint });
            Seq<MasonryUnit> units = section.Units();
            Assert.Equal(count, units.Count);
            Assert.Equal(count, units.Map(static unit => unit.Element).Distinct().Count);
            Assert.All(units, (unit, stone) => {
                double angle = double.Pi / count - ((stone is 0 ? 0d : 1d) + (stone == count - 1 ? 0d : 1d)) * joint;
                Assert.Equal(4, unit.Outline.Corners.Count);
                Assert.Equal((outer * outer - 0.25) * angle / 2d, unit.Outline.Area, 1e-9);
                Assert.Equal(stone - count / 2, unit.Address.Place);
                Assert.True(unit.Outline.Contains(Complex.FromPolarCoordinates((0.5 + outer) / 2d, double.Pi * (1d - (stone + 0.5) / count))));
            });
        }, iter: 64);

    [Fact]
    public void ABrickAcrossTheBackOfARingKeepsTheClayOutsideOneWallJoint() {
        RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(0.1, 0.2));
        const double Reach = 0.5 + 0.1 + 0.01;
        UnitOutline cut = Assert.Single(UnitOutline.Rectangle(0d, 0d, 1d, 1d).Less(section.Opening(0.01), 1e-7));
        Assert.Equal(1d - double.Pi * Reach * Reach / 4d, cut.Area, 1e-9);
        UnitCorner sawn = Assert.Single(cut.Corners, static corner => corner.Sawn);
        Expect.Close(new Complex(0d, Reach), sawn.Place, 1e-9);
        Assert.Equal(-double.Tan(double.Pi / 8d), sawn.Bulge, 1e-9);
    }
}
