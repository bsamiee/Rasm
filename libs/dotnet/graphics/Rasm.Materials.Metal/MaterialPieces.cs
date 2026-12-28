using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Geometry.Paths;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WALLS]

[Description("Kind or lot of a layout. A kind is numbered by its place in the design's list, from 1, and a lot by its name")]
public sealed record LayoutEntry(uint Number, Option<string> Name);

[Description("Place of a unit: along its course, course from the level line up, and leaf into the wall")]
public readonly record struct LayoutPlace(int Along, int Course, int Leaf = 0);

[Description("Unit a wall keeps, or takes from another place")]
public sealed record LayoutChoice(LayoutPlace Place) {
    [Description("Place whose unit lies here. Omit to keep its own")]
    public Option<LayoutPlace> Taken { get; init; }

    [Description("Object that unit was drawn for")]
    public uint Object { get; init; }

    [Description("Lot it comes from, as a listed piece names it. Omit to leave it to the draw")]
    public Option<LayoutEntry> Lot { get; init; }

    internal unsafe material_unit_choice Parameters {
        get {
            LayoutPlace taken = Taken.IfNone(Place);
            material_unit_choice choice = new() { @object = Object, lot = Lot.Map(static lot => lot.Number).IfNone(0u) };
            (choice.address[0], choice.address[1], choice.address[2]) = (Place.Along, Place.Course, Place.Leaf);
            (choice.drawn[0], choice.drawn[1], choice.drawn[2]) = (taken.Along, taken.Course, taken.Leaf);
            return choice;
        }
    }
}

[Description("""
    What belongs to one wall and not to the design: where its rows start and end, and the units it keeps. Points are in meters, y up and z into the wall.
    A bake, a preview and a drawing that take the same wall lay the same units
    """)]
public sealed record LayoutWall {
    [Description("Point where the plumb line, the level line and the face of the wall meet")]
    public Vector3 Origin { get; init; }

    [Description("Lower left corner at its face")]
    public Vector3 Low { get; init; }

    [Description("Upper right corner at its back. An axis where the two corners are equal runs on")]
    public Vector3 High { get; init; }

    [Description("What stands on the plumb line")]
    public material_landing Along { get; init; }

    [Description("What lies on the level line")]
    public material_landing Up { get; init; }

    [Description("Number of the object the draws of the units start from")]
    public uint Object { get; init; }

    public Seq<LayoutChoice> Choices { get; init; }

    internal unsafe material_unit_object Parameters(PinnedMemory pins) => new() {
        origin = Origin, low = Low, high = High, along = Along, up = Up, @object = Object,
        choices = new() { first = pins.Of<material_unit_choice>(Choices.Map(static choice => choice.Parameters).ToArray()), count = (uint)Choices.Count },
    };
}

// --- [REQUESTS]

[Description("Face to list, as a box in meters: x runs right along the wall, y up, and z into it from its face")]
public sealed record LayoutFace(Vector3 Low, Vector3 High) {
    [Description("Direction the face looks out: along x for a return, along y for a sill or a head")]
    public Vector3 Facing { get; init; } = -Vector3.UnitZ;
}

[Description("Faces on which to list the bricks, tiles or stones a design lays, none for the whole face of the wall")]
public sealed record LayoutRequest(params Seq<LayoutFace> Faces) {
    [Description("The wall, as the bake or scene that shows it takes it")]
    public MaterialInstance Instance { get; init; } = new();

    [Description("Stage of the design that lays them, counted from 1. Omit for the one whose units the finished surface shows")]
    public Option<int> Stage { get; init; }

    [Description("As drawn, with every side straight. Units as fired and laid are not listed yet")]
    public material_unit_state State { get; init; }

    [Description("Width a saw cut takes where several parts come out of one unit")]
    public UnitsNet.Length Saw { get; init; } = UnitsNet.Length.Zero;

    internal unsafe material_unit_request Parameters(PinnedMemory pins) => new() {
        regions = pins.Of<material_unit_region>(Faces.Map(static face => new material_unit_region { low = face.Low, high = face.High, facing = face.Facing }).ToArray()),
        region_count = (nuint)Faces.Count,
        node = (nuint)Stage.IfNone(0),
        state = State,
        saw = (float)Saw.Meters,
    };
}

// --- [ANSWERS]

[Description("""
    One brick, tile or stone on one face, or one part a cut left of it. Lengths are in meters.
    On the wall itself x runs right and y up. On a return the first axis runs into the wall, on a sill or a head the second does
    """)]
public sealed record MaterialPiece {
    [Description("Shared by every part and every face of one unit")]
    public required uint Element { get; init; }

    [Description("Number of the part where a cut divided the unit, 0 for the first")]
    public required int Part { get; init; }

    [Description("Index of the face in the request")]
    public required int Face { get; init; }

    public required LayoutPlace Place { get; init; }
    public Option<LayoutEntry> Kind { get; init; }
    public Option<LayoutEntry> Lot { get; init; }

    [Description("Middle of the whole unit it came from")]
    public required Complex Middle { get; init; }

    [Description("Direction of the length of that unit, radial for a voussoir")]
    public required Complex Along { get; init; }

    [Description("Sides of that unit. Its depth is 0 where the design states none")]
    public required (double Length, double Height, double Depth) Size { get; init; }

    [Description("Distance it reaches in from its face, less than the unit where it was split behind it")]
    public double Depth { get; init; }

    [Description("Sides of the unit it is sawn from, as the yard sells it. None for one bought in its own size")]
    public Option<(double Length, double Height, double Depth)> Stock { get; init; }

    [Description("Distance its face stands out from the wall, below 0 where it is set back")]
    public double Projection { get; init; }

    [Description("Sides of the outline counterclockwise, then of each hole clockwise, every side from where the one before it ends. A sawn side is one a cut made")]
    public required Seq<Seq<(Complex Start, VectorSegment Segment, bool Sawn)>> Rings { get; init; }

    [Description("False where a drawing shapes the unit. The outline is then a rectangle of its size")]
    public bool IsTraced { get; init; } = true;

    public bool IsCut => Rings.Exists(static ring => ring.Exists(static side => side.Sawn));

    [Description("The outline and its holes as closed curves, arcs kept as arcs")]
    public VectorPath Outline => new(Rings.Map(static ring => new VectorSubpath(ring[0].Start, ring.Map(static side => side.Segment).Strict(), Closed: true)).Strict());
}

[Description("Units of one kind and lot on the faces. One seen on several faces counts once")]
public sealed record LaidUnits(Option<LayoutEntry> Kind, Option<LayoutEntry> Lot,
    [property: Description("Units no edge or opening cuts")] int Whole,
    [property: Description("Parts that edges and openings cut")] int Cut,
    [property: Description("Area on every face, joints and holes left out")] UnitsNet.Area Area);

[Description("Whole units to buy of one lot and size, breakage left out. Several cut parts come out of one unit where they fit with a saw cut between them")]
public sealed record BoughtUnits(Option<LayoutEntry> Lot,
    [property: Description("None for the unit that several kinds are sawn from")] Option<LayoutEntry> Kind,
    [property: Description("Sides, the longest first")] (UnitsNet.Length First, UnitsNet.Length Second, UnitsNet.Length Third) Size,
    int Count);

[Description("What a wall takes: the units laid on it, and those to buy for them")]
public sealed record MaterialOrder(Seq<LaidUnits> Laid, Seq<BoughtUnits> Bought,
    [property: Description("Kept or exchanged units whose place lies on none of the faces")] int Unplaced) {
    public static IO<MaterialOrder> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Units(design, request, LayoutRoom.Order).Map(static read => read.Order));
}

[Description("Every piece of a layout on some faces, with the order for them. Both come from one reading, so a drawing and an order agree")]
public sealed record MaterialPieces(Seq<MaterialPiece> Pieces, MaterialOrder Order) {
    internal LayoutRoom Room { get; init; }

    [Description("Lists the pieces without compiling the design. The last answer sets the room for this one, so a wall that is dragged is read in one call")]
    public static IO<MaterialPieces> Of(MaterialDesign design, LayoutRequest request, MaterialPieces? last = null)
        => IO.lift(() => LayoutReading.Units(design, request, last?.Room.Widened ?? LayoutRoom.Usual));

    [Description("Pieces of one face as closed curves, in meters. The space between two of them is a joint")]
    public VectorPath Drawing(int face = 0) => new(Pieces.Filter(piece => piece.Face == face).Bind(static piece => piece.Outline.Subpaths).Strict());
}

[Description("One way to start the rows of a wall, with the cuts it makes on the first face and the units it takes on all of them. A wall takes it by its two landings")]
public sealed record LayoutStart(
    [property: Description("What stands on the plumb line")] material_landing Along,
    [property: Description("What lies on the level line")] material_landing Up) {
    [Description("Least length left at each end of a course, and least height at the foot and the head")]
    public required (UnitsNet.Length Left, UnitsNet.Length Right, UnitsNet.Length Foot, UnitsNet.Length Head) Ends { get; init; }

    [Description("Least length and height among the cut parts, openings included. None where nothing is cut")]
    public Option<(UnitsNet.Length Length, UnitsNet.Length Height)> Narrowest { get; init; }

    public required int Cut { get; init; }

    [Description("Whole units to buy")]
    public required int Bought { get; init; }

    [Description("Every way the rows of a wall can start. The request has to name one")]
    public static IO<Seq<LayoutStart>> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Starts(design, request));
}

// --- [ROOM]

[Description("Rows a reading has storage for. None for units and corners asks for the order alone")]
internal readonly record struct LayoutRoom(int Units, int Corners, int Tallies, int Orders) {
    internal static LayoutRoom Order { get; } = new(0, 0, 64, 64);

    internal static LayoutRoom Usual { get; } = Order with { Units = 4096, Corners = 4 * 4096 };

    internal LayoutRoom Widened => new(int.Max(Usual.Units, Units + Units / 8), int.Max(Usual.Corners, Corners + Corners / 8), int.Max(Usual.Tallies, Tallies), int.Max(Usual.Orders, Orders));

    internal bool Holds(LayoutRoom needed) => needed.Units <= Units && needed.Corners <= Corners && needed.Tallies <= Tallies && needed.Orders <= Orders;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class LayoutReading {
    internal delegate Fin<Unit> UnitCall(material_unit_request* request, material_unit_list* list);

    internal delegate Fin<Unit> StartCall(material_unit_request* request, material_unit_start* starts, nuint capacity, nuint* count);

    // --- [CALLS]

    internal static Fin<MaterialPieces> Units(MaterialDesign design, LayoutRequest request, LayoutRoom room)
        => design.Bound.Bind(held => held.Retained(() => {
            using PinnedMemory pins = new();
            material_instance* instance = request.Instance.Parameters(held, pins);
            return Units(request, (asked, list) => held.Library.Called((_, error) =>
                (MaterialLibrary.Table->design_units_read(held.Native, instance, asked, list, error), unit), nameof(LayoutRequest)), room);
        }));

    internal static Fin<Seq<LayoutStart>> Starts(MaterialDesign design, LayoutRequest request)
        => design.Bound.Bind(held => held.Retained(() => {
            using PinnedMemory pins = new();
            material_instance* instance = request.Instance.Parameters(held, pins);
            return Starts(request, (asked, starts, capacity, count) => held.Library.Called((_, error) =>
                (MaterialLibrary.Table->design_starts_read(held.Native, instance, asked, starts, capacity, count, error), unit), nameof(LayoutRequest)));
        }));

    // --- [READING]

    internal static Fin<MaterialPieces> Units(LayoutRequest request, UnitCall call, LayoutRoom room) {
        using PinnedMemory pins = new();
        material_unit_request asked = request.Parameters(pins);
        material_set_unit[] units = GC.AllocateUninitializedArray<material_set_unit>(room.Units);
        material_set_corner[] corners = GC.AllocateUninitializedArray<material_set_corner>(room.Corners);
        material_unit_tally[] tallies = GC.AllocateUninitializedArray<material_unit_tally>(room.Tallies);
        material_unit_order[] orders = GC.AllocateUninitializedArray<material_unit_order>(room.Orders);
        material_unit_list list = new() {
            units = pins.Of<material_set_unit>(units), unit_capacity = (nuint)room.Units,
            corners = pins.Of<material_set_corner>(corners), corner_capacity = (nuint)room.Corners,
            tallies = pins.Of<material_unit_tally>(tallies), tally_capacity = (nuint)room.Tallies,
            orders = pins.Of<material_unit_order>(orders), order_capacity = (nuint)room.Orders,
        };
        Fin<Unit> called = call(&asked, &list);
        int unplaced = checked((int)list.unplaced);
        LayoutRoom found = new(
            room.Units > 0 ? checked((int)list.unit_count) : 0, room.Units > 0 ? checked((int)list.corner_count) : 0, checked((int)list.tally_count), checked((int)list.order_count));
        return called.Bind(_ => room.Holds(found) ? Fin.Succ(Read()) : Units(request, call, found));

        MaterialPieces Read() {
            Seq<material_unit_tally> laid = toSeq(tallies).Take(found.Tallies).Strict();
            FrozenDictionary<uint, LayoutEntry> kinds = Entries(laid.Map(static tally => (tally.kind, (nint)tally.kind_name)));
            FrozenDictionary<uint, LayoutEntry> lots = Entries(laid.Map(static tally => (tally.lot, (nint)tally.lot_name)));
            return new(toSeq(Enumerable.Range(0, found.Units)).Map(index => Piece(units[index], corners, kinds, lots)), new(
                laid.Map(tally => new LaidUnits(Entry(kinds, tally.kind), Entry(lots, tally.lot), (int)tally.whole, (int)tally.cut, UnitsNet.Area.FromSquareMeters(tally.area))).Strict(),
                toSeq(orders).Take(found.Orders).Map(order => new BoughtUnits(Entry(lots, order.lot), Entry(kinds, order.kind),
                    (UnitsNet.Length.FromMeters(order.size.X), UnitsNet.Length.FromMeters(order.size.Y), UnitsNet.Length.FromMeters(order.size.Z)), (int)order.count)).Strict(),
                unplaced)) { Room = found };
        }
    }

    internal static Fin<Seq<LayoutStart>> Starts(LayoutRequest request, StartCall call, int room = 16) {
        using PinnedMemory pins = new();
        material_unit_request asked = request.Parameters(pins);
        material_unit_start[] starts = GC.AllocateUninitializedArray<material_unit_start>(room);
        nuint count = 0;
        Fin<Unit> called = call(&asked, pins.Of<material_unit_start>(starts), (nuint)room, &count);
        int found = checked((int)count);
        return called.Bind(_ => found <= room ? Fin.Succ(toSeq(starts).Take(found).Map(Start).Strict()) : Starts(request, call, found));
    }

    // --- [ROWS]

    private static FrozenDictionary<uint, LayoutEntry> Entries(Seq<(uint Number, nint Name)> rows)
        => rows.Filter(static row => row.Number > 0u).DistinctBy(static row => row.Number)
            .ToFrozenDictionary(static row => row.Number, static row => new LayoutEntry(row.Number, row.Name is 0 ? None : Some(MaterialLibrary.Text((sbyte*)row.Name))));

    private static Option<LayoutEntry> Entry(FrozenDictionary<uint, LayoutEntry> entries, uint number) => Optional(entries.GetValueOrDefault(number));

    private static LayoutStart Start(material_unit_start start) => new(start.along, start.up) {
        Ends = (UnitsNet.Length.FromMeters(start.ends.X), UnitsNet.Length.FromMeters(start.ends.Y), UnitsNet.Length.FromMeters(start.ends.Z), UnitsNet.Length.FromMeters(start.ends.W)),
        Narrowest = start.cut > 0u ? Some((UnitsNet.Length.FromMeters(start.narrowest.X), UnitsNet.Length.FromMeters(start.narrowest.Y))) : None,
        Cut = (int)start.cut,
        Bought = (int)start.ordered,
    };

    private static MaterialPiece Piece(material_set_unit unit, material_set_corner[] corners, FrozenDictionary<uint, LayoutEntry> kinds, FrozenDictionary<uint, LayoutEntry> lots) {
        (Complex middle, Complex along) = (Planar(unit.middle), Planar(unit.along));
        bool traced = unit.corner_count > 0u;
        Seq<(ushort Ring, Complex Place, double Bulge, bool Sawn)> stated = traced
            ? toSeq(corners.AsSpan((int)unit.first_corner, (int)unit.corner_count).ToArray()).Map(static corner => (corner.ring, Planar(corner.place), (double)corner.bulge, corner.sawn > 0)).Strict()
            : Seq(new Complex(-0.5d, -0.5d), new Complex(0.5d, -0.5d), new Complex(0.5d, 0.5d), new Complex(-0.5d, 0.5d))
                .Map(corner => ((ushort)0, middle + along * new Complex(corner.Real * unit.size.X, corner.Imaginary * unit.size.Y), 0d, false)).Strict();
        return new() {
            Element = unit.element, Part = (int)unit.piece, Face = (int)unit.region,
            Place = new(unit.address[0], unit.address[1], unit.address[2]),
            Kind = Entry(kinds, unit.kind), Lot = Entry(lots, unit.lot),
            Middle = middle, Along = along, Size = (unit.size.X, unit.size.Y, unit.depth), Depth = unit.piece_depth, Projection = unit.projection,
            Stock = unit.stock.X > 0f ? Some(((double)unit.stock.X, (double)unit.stock.Y, (double)unit.stock.Z)) : None,
            Rings = toSeq(stated.GroupBy(static corner => corner.Ring)).Map(static ring => Closed(toSeq(ring).Strict())).Strict(),
            IsTraced = traced,
        };

        static Seq<(Complex Start, VectorSegment Segment, bool Sawn)> Closed(Seq<(ushort Ring, Complex Place, double Bulge, bool Sawn)> ring)
            => ring.Zip(ring.Tail + ring.Head.ToSeq()).Map(static side => (side.First.Place, Side(side.First.Place, side.Second.Place, side.First.Bulge), side.First.Sawn)).Strict();
    }

    private static VectorSegment Side(Complex from, Complex to, double bulge) {
        double radius = Complex.Abs(to - from) * (1d + bulge * bulge) / (4d * double.Abs(bulge));
        return bulge is 0d ? new VectorSegment.Line(to) : new VectorSegment.Arc(radius, radius, 0d, Large: double.Abs(bulge) > 1d, Sweep: bulge > 0d, to);
    }

    private static Complex Planar(Vector2 place) => new(place.X, place.Y);
}
