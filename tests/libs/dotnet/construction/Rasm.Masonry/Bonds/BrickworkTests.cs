using System.Numerics;
using System.Text.Json;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.Masonry.Bonds;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests.Bonds;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrickworkTests {
    private const double Tolerance = 1e-7;

    private const string Flemish = """
        {
            "kinds": [{ "name": "stretcher" }, { "name": "header", "projection": 0.01 }],
            "joints": [{ "name": "bed", "width": 0.01, "least": 0.008, "most": 0.012 }, { "name": "perpend", "width": 0.01, "least": 0.006, "most": 0.014 }],
            "divisions": [
                { "name": "wall", "axis": "up", "joint": "bed", "units": [{ "span": [0, 1], "inside": "course" }] },
                {
                    "name": "course", "axis": "along", "joint": "perpend", "advance": [0.75, 0],
                    "units": [{ "span": [1, 0], "kind": "stretcher" }, { "span": [0.5, 0], "kind": "header" }]
                }
            ]
        }
        """;

    private const string English = """
        {
            "joints": [{ "name": "bed", "width": 0.01 }, { "name": "perpend", "width": 0.01 }],
            "divisions": [
                { "name": "wall", "axis": "up", "joint": "bed", "units": [{ "span": [0, 1], "inside": "stretchers" }, { "span": [0, 1], "inside": "headers" }] },
                { "name": "stretchers", "axis": "along", "joint": "perpend", "units": [{ "span": [1, 0], "kind": "stretcher" }] },
                {
                    "name": "headers", "axis": "along", "joint": "perpend", "shift": [0.25, 0],
                    "units": [
                        { "span": [0.5, 0], "kind": "header", "laid": "first" },
                        { "span": [0.25, 0], "kind": "closer", "laid": "first" },
                        { "span": [0.5, 0], "kind": "header" }
                    ]
                }
            ]
        }
        """;

    private static Brickwork Laid(string bond) {
        using JsonDocument source = JsonDocument.Parse(bond);
        return new Brickwork(Bond.Read(source.RootElement).ThrowIfFail(), (0.215, 0.065));
    }

    [Fact]
    public void EveryFlemishHeaderStandsOverTheMiddleOfAStretcherAndKeepsItsIdentityInAnotherRegion() {
        Brickwork wall = Laid(Flemish) with { Datum = new Complex(0.03, -0.02) };
        Seq<MasonryUnit> units = wall.Over(ArcPolygon.Rectangle(-1d, -1d, 1d, 1d), Tolerance);
        Seq<MasonryUnit> headers = units.Filter(static unit => unit.Kind.Name is "header" && double.Abs(unit.Middle.Real) < 0.5 && double.Abs(unit.Middle.Imaginary) < 0.8);
        Assert.NotEmpty(headers);
        Assert.All(headers, header => {
            Assert.Equal(0.01, header.Kind.Projection);
            Expect.Close(new Complex(0.1025, 0.065), new Complex(header.Size.Length, header.Size.Height), 1e-9);
            MasonryUnit below = Assert.Single(units, unit => unit.Outline.Contains(header.Middle - new Complex(0d, 0.075)));
            Assert.Equal("stretcher", below.Kind.Name);
            Assert.Equal(header.Middle.Real, below.Middle.Real, 1e-9);
        });
        Seq<MasonryUnit> moved = wall.Over(ArcPolygon.Rectangle(-0.4, -0.4, 3d, 2d), Tolerance);
        Assert.All(headers.Filter(static unit => unit.Middle.Real > -0.2 && unit.Middle.Imaginary > -0.2), header =>
            Expect.Close(header.Middle, Assert.Single(moved, unit => unit.Element == header.Element).Middle, 1e-9));
    }

    [Fact]
    public void AStoppedEnglishWallShowsAHeaderAndACloserAtItsEndAndFillsItsFaceButForItsJoints() {
        Brickwork wall = Laid(English) with { Left = 0d, Right = 0.89, Foot = 0d, Head = 0.29 };
        Seq<MasonryUnit> units = wall.Over(ArcPolygon.Rectangle(0d, 0d, 0.89, 0.29), Tolerance);
        Assert.All(Enumerable.Range(0, 4), course => {
            Seq<MasonryUnit> row = toSeq(units.Filter(unit => unit.Address.Course == course).OrderBy(static unit => unit.Middle.Real));
            Assert.Equal(int.IsEvenInteger(course) ? "stretcher stretcher" : "header closer", string.Join(' ', row.Take(2).Map(static unit => unit.Kind.Name)));
            Assert.Equal((0.89 - (row.Count - 1) * 0.01) * 0.065, row.Sum(static unit => unit.Outline.Area), 1e-9);
        });
    }

    [Fact]
    public void JointsTakeUpTheDifferenceToAHeadWithinTheirRangeAndNoFurther() {
        Brickwork wall = Laid(Flemish) with { Foot = 0d };
        Assert.Equal(0.011, (wall with { Head = 10d * 0.076 - 0.011 }).Fitted().Joints["bed"].Width, 1e-9);
        Assert.Equal(0.01, (wall with { Head = 2d * 0.09 }).Fitted().Joints["bed"].Width, 1e-9);
    }

    [Fact]
    public void AnArchInAWallLeavesNoBrickInsideItsRingOrTheJointAroundIt() {
        RingSection ring = new(ArchShape.First(ArchType.Persian), new ArchRing(0.215, 0.215) { Count = 21, Joint = 0.004, Keystone = true });
        ArcPolygon opening = ring.Opening(0.01, floor: -0.5);
        Seq<MasonryUnit> bricks = Laid(Flemish).Over(ArcPolygon.Rectangle(-1.2, -0.4, 1.2, 1d), Tolerance).Bind(unit => unit.Less(opening, Tolerance)).Strict();
        Seq<MasonryUnit> cut = bricks.Filter(static unit => unit.Outline.Vertices.Exists(static corner => corner.IsCut)).Strict();
        Assert.NotEmpty(cut);
        Assert.All(ring.Units(-0.4), stone => Assert.DoesNotContain(bricks, brick => brick.Outline.Contains(stone.Middle)));
        Assert.All(cut, brick => Assert.False(brick.Outline.Vertices.Exists(corner => opening.Grown(-1e-4).Contains(corner.Place))));
        double face = Laid(Flemish).Over(ArcPolygon.Rectangle(-1.2, -0.4, 1.2, 1d), Tolerance).Sum(static unit => unit.Outline.Area);
        double removed = Laid(Flemish).Over(ArcPolygon.Rectangle(-1.2, -0.4, 1.2, 1d), Tolerance).Bind(unit => unit.Within(opening, Tolerance)).Sum(static unit => unit.Outline.Area);
        Assert.Equal(face, bricks.Sum(static unit => unit.Outline.Area) + removed, 1e-6);
    }
}
