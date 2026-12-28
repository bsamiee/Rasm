using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Layouts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Layouts;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed unsafe class MaterialPiecesTests {
    private static readonly LayoutRequest s_wall = new(new LayoutFace(Vector3.Zero, new Vector3(4f, 3f, 0.1f)));

    [Fact]
    public void AWallThatGrewBetweenTwoCallsIsListedWhole() {
        Listing small = new() { Units = [Unit(1u)] };
        Listing grown = new() { Units = [.. Enumerable.Range(1, 40).Select(static element => Unit((uint)element))], Tallies = [.. Enumerable.Repeat(new material_unit_tally { whole = 1u }, 5)] };
        int calls = 0;

        MaterialPieces read = LayoutReading.Units(s_wall, (asked, list) => (++calls is 1 ? small with { Counted = 8 } : grown).Answered(list), new LayoutRoom(4, 4, 4, 1, 1)).ThrowIfFail();

        Assert.Equal(Enumerable.Range(1, 40).Select(static element => (uint)element), read.Pieces.Map(static piece => piece.Element));
        Assert.Equal(5, read.Order.Laid.Count);
    }

    [Fact]
    public void AUnitItsDrawingShapesStandsAsARectangleTurnedAlongIt() {
        Listing listing = new() { Units = [Unit(1u) with { middle = new Vector2(2f, 1f), along = Vector2.UnitY, size = new Vector2(0.4f, 0.1f) }] };

        MaterialPiece piece = LayoutReading.Units(s_wall, (_, list) => listing.Answered(list), LayoutRoom.Usual).ThrowIfFail().Pieces[0];

        Assert.False(piece.IsTraced);
        Assert.False(piece.IsCut);
        Expect.Close(new Complex(1.95, 0.8), piece.Outline.Bounds.Min.Planar, 1e-6);
        Expect.Close(new Complex(2.05, 1.2), piece.Outline.Bounds.Max.Planar, 1e-6);
    }

    [Fact]
    public void AWallHandsItsOutlineAndEachOpeningOverInArcsOfHalfATurnAtMost() {
        LayoutWall wall = new() {
            Outlines = [new ArcPolygon(ArcPolygon.Rectangle(0d, 0d, 4d, 3d).Shell, [[new(new(1d, 1d)), new(new(1d, 1d) + Complex.ImaginaryOne), new(new(2d, 1d))], [new(new(3d, 2d), -2.414213562373095), new(new(2.5, 2.5))]])],
        };
        using PinnedMemory pins = new();

        material_unit_object row = wall.Parameters(pins);
        material_set_corner[] edges = new ReadOnlySpan<material_set_corner>(row.edges.first, (int)row.edges.count).ToArray();

        Assert.Equal([0, 0, 0, 0, 1, 1, 1, 2, 2, 2], edges.Select(static corner => (int)corner.ring));
        Assert.All(edges, static corner => Assert.InRange(corner.bulge, -1f, 1f));
        Expect.Close(new Vector2(2.5f, 2f) - new Vector2(0.5f / float.Sqrt(2f)), edges[8].place, 1e-5);
    }

    // --- [FIXTURES]

    private sealed record Listing {
        public material_set_unit[] Units { get; init; } = [];
        public material_unit_tally[] Tallies { get; init; } = [];
        public int Counted { get; init; }

        public Fin<Unit> Answered(material_unit_list* list) {
            Units.AsSpan(0, int.Min(Units.Length, (int)list->unit_capacity)).CopyTo(new Span<material_set_unit>(list->units, (int)list->unit_capacity));
            Tallies.AsSpan(0, int.Min(Tallies.Length, (int)list->tally_capacity)).CopyTo(new Span<material_unit_tally>(list->tallies, (int)list->tally_capacity));
            (list->unit_count, list->tally_count) = ((nuint)int.Max(Counted, Units.Length), (nuint)Tallies.Length);
            return unit;
        }
    }

    private static material_set_unit Unit(uint element) => new() { element = element, along = Vector2.UnitX, size = Vector2.One };
}
