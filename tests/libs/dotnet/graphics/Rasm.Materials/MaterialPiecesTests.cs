using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Layouts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed unsafe class MaterialPiecesTests {
    private static readonly LayoutRequest s_wall = new(new LayoutFace(Vector3.Zero, new Vector3(4f, 3f, 0.1f)));

    [Fact]
    public void AnArchedStoneWithAnArchedHoleKeepsEachArcWhereItLies() {
        const float threeQuarters = 2.41421356f;
        Listing listing = new() {
            Units = [Unit(corners: (0, 2), element: 1u), Unit(corners: (2, 4), element: 2u)],
            Corners = [
                Corner(1f, 0f, bulge: threeQuarters), Corner(0f, -1f),
                Corner(9f, 0f), Corner(11f, 0f, bulge: 1f), Corner(9.8f, 0.4f, bulge: -1f, ring: 1), Corner(10.2f, 0.4f, ring: 1),
            ],
        };

        Seq<MaterialPiece> pieces = Listed(listing, LayoutRoom.Usual).Pieces;

        Box((new(-1d, -1d), new(1d, 1d)), pieces[0].Outline);
        Box((new(9d, 0d), new(11d, 1d)), pieces[1].Outline);
        Box((new(9.8, 0.4), new(10.2, 0.6)), new ArcPolygon(Assert.Single(pieces[1].Outline.Holes)));
    }

    [Fact]
    public void AWallThatGrewBetweenTwoCallsIsListedWhole() {
        Listing small = new() { Units = [Unit(corners: (0, 0), element: 1u)] };
        Listing grown = new() { Units = [.. Enumerable.Range(1, 40).Select(static element => Unit(corners: (0, 0), (uint)element))], Tallies = [.. Enumerable.Repeat(new material_unit_tally { whole = 1u }, 5)] };
        int calls = 0;

        MaterialPieces read = LayoutReading.Units(s_wall, (asked, list) => (++calls is 1 ? small with { Counted = 8 } : grown).Answered(list), new LayoutRoom(4, 4, 1, 1)).ThrowIfFail();

        Assert.Equal(Enumerable.Range(1, 40).Select(static element => (uint)element), read.Pieces.Map(static piece => piece.Element));
        Assert.Equal(5, read.Order.Laid.Count);
    }

    [Fact]
    public void AnOrderAsksForNoOutlinesAndNamesItsLots() {
        using PinnedText red = new("red");
        Listing listing = new() {
            Units = [Unit(corners: (0, 0), element: 1u)],
            Tallies = [new() { kind = 2u, lot = 77u, lot_name = red.Address, whole = 2_400u, cut = 260u, area = 31.5f }],
            Orders = [new() { lot = 77u, lot_name = red.Address, count = 2_592u, size = new Vector3(0.215f, 0.1025f, 0.065f) }],
        };

        MaterialPieces read = Listed(listing, LayoutRoom.Order);

        Assert.Empty(read.Pieces);
        BoughtUnits bought = Assert.Single(read.Order.Bought);
        Assert.Equal((Some(new LayoutEntry(77u, "red")), Option<LayoutEntry>.None, 2_592), (bought.Lot, bought.Kind, bought.Count));
        LaidUnits laid = Assert.Single(read.Order.Laid);
        Assert.Equal((Some(new LayoutEntry(2u, None)), 2_400, 260), (laid.Kind, laid.Whole, laid.Cut));
    }

    [Fact]
    public void AUnitItsDrawingShapesStandsAsARectangleTurnedAlongIt() {
        Listing listing = new() { Units = [Unit(corners: (0, 0), element: 1u) with { middle = new Vector2(2f, 1f), along = Vector2.UnitY, size = new Vector2(0.4f, 0.1f) }] };

        MaterialPiece piece = Listed(listing, LayoutRoom.Usual).Pieces[0];

        Assert.False(piece.IsTraced);
        Assert.False(piece.IsCut);
        Box((new(1.95, 0.8), new(2.05, 1.2)), piece.Outline);
    }

    [Fact]
    public void EveryPartOfACutUnitSaysWhichSideTheSawMade() {
        Listing listing = new() {
            Units = [Unit(corners: (0, 3), element: 5u), Unit(corners: (3, 3), element: 5u) with { piece = 1u }],
            Corners = [Corner(0f, 0f), Corner(1f, 0f, sawn: true), Corner(0f, 1f), Corner(1f, 0f), Corner(1f, 1f), Corner(0f, 1f, sawn: true)],
        };

        Seq<MaterialPiece> parts = Listed(listing, LayoutRoom.Usual).Pieces;

        Assert.All(parts, static part => Assert.True(part.IsCut));
        Assert.Equal([(5u, 0, new Complex(1d, 0d)), (5u, 1, new Complex(0d, 1d))],
            parts.Map(static part => (part.Element, part.Part, part.Outline.Shell.Filter(static side => side.IsCut)[0].Position)));
    }

    [Fact]
    public void AWallHandsItsOutlineAndEachOpeningOverInArcsOfHalfATurnAtMost() {
        LayoutWall wall = new() {
            Outline = new ArcPolygon(ArcPolygon.Rectangle(0d, 0d, 4d, 3d).Shell, [[new(new(1d, 1d)), new(new(1d, 1d) + Complex.ImaginaryOne), new(new(2d, 1d))], [new(new(3d, 2d), -2.414213562373095), new(new(2.5, 2.5))]]),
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
        public material_set_corner[] Corners { get; init; } = [];
        public material_unit_tally[] Tallies { get; init; } = [];
        public material_unit_order[] Orders { get; init; } = [];
        public int Counted { get; init; }

        public Fin<Unit> Answered(material_unit_list* list) {
            Units.AsSpan(0, int.Min(Units.Length, (int)list->unit_capacity)).CopyTo(new Span<material_set_unit>(list->units, (int)list->unit_capacity));
            Corners.AsSpan(0, int.Min(Corners.Length, (int)list->corner_capacity)).CopyTo(new Span<material_set_corner>(list->corners, (int)list->corner_capacity));
            Tallies.AsSpan(0, int.Min(Tallies.Length, (int)list->tally_capacity)).CopyTo(new Span<material_unit_tally>(list->tallies, (int)list->tally_capacity));
            Orders.AsSpan(0, int.Min(Orders.Length, (int)list->order_capacity)).CopyTo(new Span<material_unit_order>(list->orders, (int)list->order_capacity));
            (list->unit_count, list->corner_count) = ((nuint)int.Max(Counted, Units.Length), (nuint)Corners.Length);
            (list->tally_count, list->order_count) = ((nuint)Tallies.Length, (nuint)Orders.Length);
            return unit;
        }
    }

    private sealed class PinnedText(string text) : IDisposable {
        private readonly nint _text = Marshal.StringToCoTaskMemUTF8(text);

        public sbyte* Address => (sbyte*)_text;

        public void Dispose() => Marshal.FreeCoTaskMem(_text);
    }

    private static MaterialPieces Listed(Listing listing, LayoutRoom room) => LayoutReading.Units(s_wall, (_, list) => listing.Answered(list), room).ThrowIfFail();

    private static material_set_unit Unit((int First, int Count) corners, uint element)
        => new() { first_corner = (uint)corners.First, corner_count = (uint)corners.Count, element = element, along = Vector2.UnitX, size = Vector2.One };

    private static material_set_corner Corner(float x, float y, float bulge = 0f, ushort ring = 0, bool sawn = false)
        => new() { place = new Vector2(x, y), bulge = bulge, ring = ring, sawn = (ushort)(sawn ? 1 : 0) };

    private static void Box((Complex Low, Complex High) expected, ArcPolygon outline) {
        Bounds box = outline.Bounds;
        Expect.Close(expected.Low, box.Min.Planar, 1e-6);
        Expect.Close(expected.High, box.Max.Planar, 1e-6);
    }
}
