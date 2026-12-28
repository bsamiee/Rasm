using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Text;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Designs;
using Rasm.Storage.Digests;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WALLS]

[Description("Kind, lot or joint of a layout, with the number its name stands for")]
public sealed record LayoutEntry(uint Number, Option<string> Name) {
    [Description("The kind or lot a design calls by this name, for a drawing that names what no wall has listed")]
    public static unsafe LayoutEntry Of(string name) {
        byte[] letters = Encoding.UTF8.GetBytes(name);
        fixed (byte* first = letters)
            return new(material_word_number((sbyte*)first, (nuint)letters.Length), name);
    }
}

[Description("Place of a unit: along its course, course from the level line up, and leaf into the wall. A voussoir has leaf -1")]
public readonly record struct LayoutPlace(int Along, int Course, int Leaf = 0,
    [property: Description("Number of the zone and the copy it was laid in, as a listed piece states it, to be handed on whole. 0 for the wall around, and a panel counts its places afresh")] uint Zone = 0u);

[Description("Draw of one unit, which decides its lot, its color, its wear and the pack it came out of")]
public sealed record LayoutDraw(
    [property: Description("Place of that unit on its wall")] LayoutPlace Place,
    [property: Description("Object it was drawn for")] uint Object);

[Description("Unit a wall keeps, or takes from another place")]
public sealed record LayoutChoice(LayoutPlace Place) {
    [Description("Draw of the unit that lies here. Omit to leave the place its own")]
    public Option<LayoutDraw> Drawn { get; init; }

    [Description("Lot it comes from, as a listed piece names it. Omit to leave it to the draw")]
    public Option<LayoutEntry> Lot { get; init; }

    internal unsafe material_unit_choice Parameters(uint wall) {
        LayoutDraw drawn = Drawn.IfNone(() => new LayoutDraw(Place, wall));
        material_unit_choice choice = new() { @object = drawn.Object, lot = Lot.Map(static lot => lot.Number).IfNone(0u) };
        (choice.address[0], choice.address[1], choice.address[2], choice.address[3]) = (Place.Along, Place.Course, Place.Leaf, unchecked((int)Place.Zone));
        (choice.drawn[0], choice.drawn[1], choice.drawn[2], choice.drawn[3]) = (drawn.Place.Along, drawn.Place.Course, drawn.Place.Leaf, unchecked((int)drawn.Place.Zone));
        return choice;
    }
}

[Description("Ring of voussoirs on a soffit. What is omitted follows the units of the wall")]
public sealed record LayoutRing {
    [Description("Thickness at the crown. Omit for that of its courses")]
    public Option<UnitsNet.Length> Crown { get; init; }

    [Description("Courses of the wall it is deep where no thickness is given, so that the back of a flat arch lies on a bed joint. Omit for the length of a unit with its joint")]
    public Option<int> Courses { get; init; }

    [Description("Thickness at the springing. Omit for that at the crown")]
    public Option<UnitsNet.Length> Springing { get; init; }

    [Description("Width of a voussoir with its joint, halfway through the ring. Omit for the height of a unit")]
    public Option<UnitsNet.Length> Width { get; init; }

    [Description("Omit for the odd count nearest to the width, so that a key stands at the crown")]
    public Option<int> Voussoirs { get; init; }

    [Description("Headers it is deep where it is bonded: voussoirs with a stretcher at the soffit take turns with those that have a header there. Omit for one brick through")]
    public Option<int> Headers { get; init; }

    [Description("Kind its voussoirs are, as a glaze or a kiln finds it")]
    public Option<LayoutEntry> Kind { get; init; }

    [Description("Kind its key is, where an odd count leaves one. Omit for that of the others")]
    public Option<LayoutEntry> Key { get; init; }

    [Description("Kind its first and last voussoir are. Omit for that of the others")]
    public Option<LayoutEntry> Springers { get; init; }

    [Description("Kind every second voussoir is, counted from the left foot. Omit for that of the others")]
    public Option<LayoutEntry> Alternate { get; init; }

    [Description("Joint between its voussoirs, by its place among the joints of the bond, from 1. Omit for that of the wall")]
    public Option<int> Joint { get; init; }

    [Description("Fill the ring with the mortar of the wall")]
    public bool Mortar { get; init; }

    [Description("Share of the soffit from each foot with level beds")]
    public float Level { get; init; }

    [Description("Distance each voussoir stands proud of the previous one, as the rise of one tread")]
    public Option<UnitsNet.Length> Corbel { get; init; }

    [Description("Gores of a dome, with one brick of the band at the start of each. Omit for plain rings")]
    public Option<int> Gores { get; init; }
    public Option<LayoutEntry> Band { get; init; }

    internal material_ring Parameters {
        get {
            return new() {
                crown = Meters(Crown), courses = (uint)Courses.IfNone(0), springing = Meters(Springing), unit = Meters(Width),
                voussoirs = (uint)Voussoirs.IfNone(0), headers = (uint)Headers.IfNone(0), joint = (uint)Joint.IfNone(0),
                kind = Number(Kind), key = Number(Key), springers = Number(Springers), alternate = Number(Alternate),
                mortar = Mortar ? 1u : 0u, level = Level, corbel = Meters(Corbel), gores = (uint)Gores.IfNone(0), band = Number(Band),
            };

            static uint Number(Option<LayoutEntry> entry) => entry.Map(static held => held.Number).IfNone(0u);

            static float Meters(Option<UnitsNet.Length> length) => length.Map(static held => (float)held.Meters).IfNone(0f);
        }
    }
}

[Description("What stands inside a soffit in place of the wall as it runs on")]
public closed record LayoutFilling {
    [Description("Opening, with the height of its jambs below the springing. Any height opens a soffit that closes")]
    public sealed record Opening(UnitsNet.Length Jamb) : LayoutFilling;

    [Description("Courses of the wall laid afresh from the first corner of a soffit that closes and turned by the angle, as brick tumbled in to a rake")]
    public sealed record Panel(UnitsNet.Angle Turn) : LayoutFilling;
}

[Description("Copies of a zone in rows, as from window to window and from storey to storey, the first where the soffit lies")]
public sealed record LayoutCopies(
    [property: Description("Copies beside each other")] int Columns,
    [property: Description("Rows above each other")] int Rows,
    [property: Description("Distance from one to the next beside it")] UnitsNet.Length Along,
    [property: Description("Distance from one to the next above it")] UnitsNet.Length Up);

[Description("Line that ends a zone at a point on the wall in meters. The normal faces away from the part kept")]
public sealed record LayoutLimit(Complex Point, Complex Normal);

[Description("Opening under an arch, a ring inlaid in the wall, or a panel. The units around it are cut to the back of its last ring")]
public sealed record LayoutZone(
    [property: Description("Curve of the soffit on the wall, in meters with y up. An open one runs from the left springing to the right")] ArcChain Soffit,
    [property: Description("Rings on the soffit, from the inside out")] params Seq<LayoutRing> Rings) {
    [Description("Depth below the middle of its springing line that every bed aims at, as in a flat arch: 0.866 of the span for skewbacks of 60 degrees. Omit for beds square to the soffit")]
    public Option<UnitsNet.Length> Aim { get; init; }

    [Description("Distance from midspan along the chord to the target of the beds, positive toward its end")]
    public Option<UnitsNet.Length> AimAlong { get; init; }

    [Description("Panel radius along the courses when positive, across them when negative. Omit for a flat face")]
    public Option<UnitsNet.Length> Vault { get; init; }

    [Description("Lots replacing those of whole units with their centers inside the zone, without cutting them")]
    public Seq<LayoutShare> Lots { get; init; }

    [Description("Name its units are drawn and chosen by, so that they stay as they are when other zones come or go. Two zones of one name count as one, those of the design included. Omit for its place among them")]
    public Option<LayoutEntry> Name { get; init; }

    [Description("Omit for one alone")]
    public Option<LayoutCopies> Copies { get; init; }

    [Description("Omit to let the wall run on inside the soffit")]
    public Option<LayoutFilling> Inside { get; init; }

    public Seq<LayoutLimit> Limits { get; init; }

    [Description("The zone where another plane has it: its origin there, and its axes as long as a meter of it. A plane seen from behind mirrors it. Copies keep to the axes of the wall")]
    public Fin<LayoutZone> Placed(Complex origin, Complex x, Complex y) {
        (double scale, bool mirrored) = (Complex.Abs(x), x.Cross(y) < 0d);
        return (mirrored ? Soffit.Mirrored(Complex.Zero, Complex.One) : Fin.Succ(Soffit)).Bind(line => line.Placed(origin, x)).Map(line => this with {
            Soffit = mirrored && !line.IsClosed ? line.Reversed() : line,
            Limits = Limits.Map(limit => new LayoutLimit(origin + limit.Point.Real * x + limit.Point.Imaginary * y, limit.Normal.Real * x + limit.Normal.Imaginary * y)).Strict(),
            Rings = Rings.Map(ring => ring with { Crown = Sized(ring.Crown), Springing = Sized(ring.Springing), Width = Sized(ring.Width), Corbel = Sized(ring.Corbel) }).Strict(),
            Aim = Sized(Aim),
            AimAlong = AimAlong.Map(length => length * (mirrored && !line.IsClosed ? -scale : scale)),
            Vault = Sized(Vault),
            Inside = Inside.Map<LayoutFilling>(filling => filling switch {
                LayoutFilling.Opening { Jamb: var jamb } => new LayoutFilling.Opening(jamb * scale),
                LayoutFilling.Panel { Turn: var turn } => new LayoutFilling.Panel(UnitsNet.Angle.FromRadians(x.Phase) + (mirrored ? -turn : turn)),
            }),
            Copies = Copies.Map(copies => copies with { Along = copies.Along * scale, Up = copies.Up * scale }),
        });

        Option<UnitsNet.Length> Sized(Option<UnitsNet.Length> length) => length.Map(held => held * scale);
    }

    [Description("One number for all of it, to tell whether a wall needs forming again")]
    public UInt128 Digest {
        get {
            return ContentKeys.Of(nameof(LayoutZone), hash => Sized(Sized(Sized(hash, Aim), AimAlong), Vault).Optional(Name, Named)
                .Rows(Lots, static (rows, share) => Named(rows, share.Lot).Number(share.Share).Optional(share.Kind, Named))
                .Flag(Soffit.IsClosed).Rows(Soffit.Vertices, static (rows, corner) => rows.Number(corner.Position.Real).Number(corner.Position.Imaginary).Number(corner.Bulge))
                .Rows(Rings, static (rows, ring) => Sized(Sized(Sized(Sized(rows, ring.Crown), ring.Springing), ring.Width), ring.Corbel).Integer(ring.Courses.IfNone(0)).Integer(ring.Voussoirs.IfNone(0))
                    .Integer(ring.Headers.IfNone(0)).Integer(ring.Joint.IfNone(0)).Optional(ring.Kind, Named).Optional(ring.Key, Named).Optional(ring.Springers, Named).Optional(ring.Alternate, Named)
                    .Flag(ring.Mortar).Number(ring.Level).Integer(ring.Gores.IfNone(0)).Optional(ring.Band, Named))
                .Rows(Limits, static (rows, limit) => rows.Number(limit.Point.Real).Number(limit.Point.Imaginary).Number(limit.Normal.Real).Number(limit.Normal.Imaginary))
                .Optional(Inside, static (rows, filling) => filling switch {
                    LayoutFilling.Opening { Jamb: var jamb } => rows.Flag(value: true).Number(jamb.Meters.ToDouble()),
                    LayoutFilling.Panel { Turn: var turn } => rows.Flag(value: false).Number(turn.Radians.ToDouble()),
                })
                .Optional(Copies, static (rows, copies) => rows.Integer(copies.Columns).Integer(copies.Rows).Number(copies.Along.Meters.ToDouble()).Number(copies.Up.Meters.ToDouble())));

            static XxHash128 Sized(XxHash128 hash, Option<UnitsNet.Length> length) => hash.Optional(length, static (rows, held) => rows.Number(held.Meters.ToDouble()));

            static XxHash128 Named(XxHash128 hash, LayoutEntry entry) => hash.Integer(entry.Number);
        }
    }

    internal unsafe material_zone Parameters(PinnedMemory pins) {
        ArcChain soffit = Soffit.SignedArea.Exists(static area => area > 0d) ? Soffit.Reversed() : Soffit;
        (double jamb, Option<double> turn) = Inside.Match(
            Some: static filling => filling switch {
                LayoutFilling.Opening { Jamb: var height } => ((double)height.Meters, Option<double>.None),
                LayoutFilling.Panel { Turn: var angle } => (0d, Some((double)angle.Radians)),
            },
            None: static () => (0d, Option<double>.None));
        (Complex middle, Complex across) = soffit.IsClosed
            ? (soffit.Start, Complex.FromPolarCoordinates(1d, turn.IfNone(0d))) : ((soffit.Start + soffit.End) / 2d, soffit.End - soffit.Start);
        material_curve_corner[] curve = [.. soffit.Vertices.Map(vertex => vertex with { Position = (vertex.Position - middle) / across })
            .Map(static vertex => new material_curve_corner { place = new((float)vertex.Position.Real, (float)vertex.Position.Imaginary), bulge = (float)vertex.Bulge })];
        material_ring[] rings = [.. Rings.Map(static ring => ring.Parameters)];
        material_lot[] lots = [.. Lots.Map(static share => new material_lot {
            name = share.Lot.Number, kind = share.Kind.Map(static entry => entry.Number).IfNone(0u), share = (float)share.Share,
        })];
        material_zone_limit[] limits = [.. Limits.Map(limit => new material_zone_limit {
            point = new((float)(limit.Point.Real - middle.Real), (float)(limit.Point.Imaginary - middle.Imaginary)),
            normal = new((float)(limit.Normal.Real / limit.Normal.Magnitude), (float)(limit.Normal.Imaginary / limit.Normal.Magnitude)),
        })];
        return new() {
            curve = new() { first = pins.Of<material_curve_corner>(curve), count = (uint)curve.Length },
            rings = new() { first = pins.Of<material_ring>(rings), count = (uint)rings.Length },
            lots = new() { first = pins.Of<material_lot>(lots), count = (uint)lots.Length },
            limits = new() { first = pins.Of<material_zone_limit>(limits), count = (uint)limits.Length },
            place = new((float)middle.Real, (float)middle.Imaginary), span = (float)Complex.Abs(across), turn = (float)across.Phase,
            jamb = (float)jamb, closed = soffit.IsClosed ? 1u : 0u, panel = turn.IsSome ? 1u : 0u,
            vault = Vault.Map(static radius => (float)radius.Meters).IfNone(0f),
            aim_along = AimAlong.Map(length => (float)(length.Meters / Complex.Abs(across))).IfNone(0f),
            aim = Aim.Map(depth => (float)(depth.Meters / Complex.Abs(across))).IfNone(0f),
            name = Name.Map(static name => name.Number).IfNone(0u),
            step = Copies.Map(static copies => new Vector2((float)copies.Along.Meters, (float)copies.Up.Meters)).IfNone(Vector2.Zero),
            columns = (uint)Copies.Map(static copies => copies.Columns).IfNone(0), rows = (uint)Copies.Map(static copies => copies.Rows).IfNone(0),
        };
    }
}

[Description("Corner where two walls meet. A quoin is one brick on both faces where the two ends state the same number")]
public sealed record LayoutCorner(uint Number,
    [property: Description("Angle between the two walls. Omit for a square corner")] Option<UnitsNet.Angle> Angle = default);

[Description("A plumb or level line the courses are set out from, in meters on the wall")]
public sealed record LayoutLine(MaterialAxis Axis, float Place, MaterialLanding Landing = default) {
    public MaterialRowCut Cut { get; init; }
    public Option<int> CutPieces { get; init; }
    public bool Returns { get; init; }

    [Description("Entry of the movement joint in the bond, counted from one. Omit to carry the bond across the line where the wall continues")]
    public Option<int> Joint { get; init; }

    [Description("Smallest unit this line parts at a fold. Omit to part every tile")]
    public Option<UnitsNet.Length> Least { get; init; }

    internal material_wall_line Parameters => new() {
        least = Least.Map(static length => (float)length.Meters).IfNone(0f),
        axis = Axis, place = Place, landing = Landing, cut = Cut, shared = (uint)CutPieces.IfNone(0), returns = Returns ? 1u : 0u, joint = (uint)Joint.IfNone(0),
    };
}

[Description("End of the rows of a wall")]
public sealed record LayoutEnd {
    [Description("Omit where the wall stops")]
    public Option<LayoutCorner> Corner { get; init; }

    [Description("Ending of the bond its rows take there, as squint. Omit for the units they lay first and last")]
    public Option<LayoutEntry> Ending { get; init; }

    [Description("Begins each course there as the next one of its height and kind: at both ends of the second of two walls that meet, at one end alone for reversed bond")]
    public bool Returns { get; init; }

    internal material_wall_end Parameters => new() {
        corner = Corner.Map(static corner => corner.Number).IfNone(0u), angle = (float)Corner.Bind(static corner => corner.Angle).Map(static angle => angle.Radians).IfNone(0d),
        ending = Ending.Map(static ending => ending.Number).IfNone(0u), returns = Returns ? 1u : 0u,
    };
}

[Description("""
    What belongs to one wall and not to the design: where its rows start and end, and the units it keeps. Points are in meters, y up and z into the wall.
    A bake, a preview and a drawing that take the same wall lay the same units
    """)]
public sealed record LayoutWall {
    public Seq<LayoutLine> Lines { get; init; }

    [Description("Depth at the face of the wall in meters")]
    public float Face { get; init; }

    [Description("Lower left corner at its face")]
    public Vector3 Low { get; init; }

    [Description("Upper right corner at its back. An axis where the two corners are equal runs on")]
    public Vector3 High { get; init; }

    [Description("""
        Outline of each of its faces with the openings in it, in meters on the wall. Omit for the whole box.
        Faces that meet at a corner stand side by side as the bond runs on, and overlap by what a unit shows on both. It is cut at each face and ordered once.
        In a bake, outlines that overlap are one face
        """)]
    public Seq<ArcPolygon> Outlines { get; init; }

    [Description("Openings of this wall with an arch over them, and rings laid into it, beside those of the design")]
    public Seq<LayoutZone> Zones { get; init; }

    public LayoutEnd Left { get; init; } = new();
    public LayoutEnd Right { get; init; } = new();

    [Description("Fewest pieces a cut is shared over, as three alike in the middle of a pier. Omit for as few as the narrowest piece allows")]
    public Option<int> CutPieces { get; init; }

    [Description("Number of the object the draws of the units start from")]
    public uint Object { get; init; }

    public Seq<LayoutChoice> Choices { get; init; }

    internal unsafe material_unit_object Parameters(PinnedMemory pins) {
        material_wall_line[] lines = [.. Lines.Map(static line => line.Parameters)];
        material_unit_choice[] choices = [.. Choices.Map(choice => choice.Parameters(Object))];
        material_set_corner[] edges = [.. Outlines.Bind(static outline => outline.Shell.Cons(outline.Holes)).Map(static (ring, index) => Edges(ring, checked((ushort)index))).Flatten()];
        material_zone[] zones = [.. Zones.Map(zone => zone.Parameters(pins))];
        return new() {
            lines = new() { first = pins.Of<material_wall_line>(lines), count = (uint)lines.Length },
            face = Face, low = Low, high = High, @object = Object,
            choices = new() { first = pins.Of<material_unit_choice>(choices), count = (uint)choices.Length },
            edges = new() { first = pins.Of<material_set_corner>(edges), count = (uint)edges.Length },
            zones = new() { first = pins.Of<material_zone>(zones), count = (uint)zones.Length },
            left = Left.Parameters, right = Right.Parameters, shared = (uint)CutPieces.IfNone(0),
        };
    }

    private static Seq<material_set_corner> Edges(Seq<ArcVertex> ring, ushort number) {
        return ring.Zip(ring.Tail + ring.Take(1), Halved).Flatten().Map(vertex => new material_set_corner {
            place = new((float)vertex.Position.Real, (float)vertex.Position.Imaginary), bulge = (float)vertex.Bulge, ring = number,
        }).Strict();

        static Seq<ArcVertex> Halved(ArcVertex start, ArcVertex end) {
            double half = double.Tan(double.Atan(start.Bulge) / 2d);
            return double.Abs(start.Bulge) <= 1d ? [start]
                : [start with { Bulge = half }, new(start.Position + (end.Position - start.Position) * (1d - Complex.ImaginaryOne * start.Bulge) / 2d, half)];
        }
    }
}

// --- [REQUESTS]

[Description("Face to list, as a box in meters: x runs right along the wall, y up, and z into it from its face")]
public sealed record LayoutFace(Vector3 Low, Vector3 High) {
    [Description("Direction the face looks out: along x for a return, along y for a sill or a head")]
    public Vector3 Facing { get; init; } = -Vector3.UnitZ;
}

[Description("Faces on which to list the bricks, tiles or stones a design lays. None for the whole face of the wall, or for one repeat of the design where no wall is given")]
public sealed record LayoutRequest(params Seq<LayoutFace> Faces) {
    [Description("The wall, as the bake or scene that shows it takes it")]
    public MaterialInstance Instance { get; init; } = new();

    [Description("Stage of the design that lays them, counted from 1. Omit for the one whose units the finished surface shows")]
    public Option<int> Stage { get; init; }

    [Description("Sides of the tile whose bake lays the units, which closes their joints over it. Omit for units laid at their own spacing")]
    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Tile { get; init; }

    [Description("Largest share by which that bake may change a spacing, as its domain states")]
    public float Stretch { get; init; } = 1f;

    [Description("As set out, or as fired and laid with shrinkage, shifts, turns and wandering edges. Joint widths follow the gaps and the order stays the same")]
    public MaterialUnitState State { get; init; }

    [Description("Width a saw cut takes where several parts come out of one unit")]
    public UnitsNet.Length Saw { get; init; } = UnitsNet.Length.Zero;

    [Description("Where joints on adjoining surfaces meet the first face. Measure up the wall on the left and right, along it at the foot and head")]
    public Seq<(MaterialWallEdge Edge, UnitsNet.Length Place)> Beyond { get; init; }

    internal unsafe material_unit_request Parameters(PinnedMemory pins) => new() {
        regions = pins.Of<material_unit_region>(Faces.Map(static face => new material_unit_region { low = face.Low, high = face.High, facing = face.Facing }).ToArray()),
        region_count = (nuint)Faces.Count,
        node = (nuint)Stage.IfNone(0),
        tile = Tile.Map(static tile => new Vector2((float)tile.Width.Meters, (float)tile.Height.Meters)).IfNone(Vector2.Zero),
        stretch = Stretch,
        state = State,
        saw = (float)Saw.Meters,
        beyond = pins.Of<material_unit_crossing>(Beyond.Map(static joint => new material_unit_crossing { edge = joint.Edge, place = (float)joint.Place.Meters }).ToArray()),
        beyond_count = (nuint)Beyond.Count,
    };
}

// --- [ANSWERS]

[Description("One copy of a zone on the face of a wall")]
public sealed record LaidZone(
    [property: Description("Number its units state in their place")] uint Number,
    [property: Description("Its place among the zones of the design and then those of the wall, from 0")] int Index,
    [property: Description("Copies of it before this one, along the wall and then up it")] int Copy,
    Option<LayoutEntry> Name);

[Description("""
    One brick, tile or stone on one face, or one part a cut left of it. Lengths are in meters.
    On the wall itself x runs right and y up. On a return the first axis runs into the wall, on a sill or a head the second does
    """)]
public sealed record MaterialPiece {
    [Description("Shared by every part and every face of one unit. Units given one and the same draw share it too, and differ by their place")]
    public required uint Element { get; init; }

    [Description("Number of the part where a cut divided the unit, 0 for the first")]
    public required int Part { get; init; }

    [Description("Index of the face in the request")]
    public required int Face { get; init; }

    public required LayoutPlace Place { get; init; }

    [Description("None for the wall around the zones")]
    public Option<LaidZone> Zone { get; init; }

    public Option<LayoutEntry> Kind { get; init; }
    public Option<LayoutEntry> Lot { get; init; }

    [Description("Place of the unit within its batch, as from the bottom of a kiln at -0.5 to its top at 0.5")]
    public double Standing { get; init; }

    [Description("Middle of the whole unit it came from")]
    public required Complex Middle { get; init; }

    [Description("Direction of the length of that unit, the longer side of a voussoir")]
    public required Complex Along { get; init; }

    [Description("Sides of that unit. Its depth is 0 where the design states none")]
    public required (double Length, double Height, double Depth) Size { get; init; }

    [Description("Meters each side extends outward at the back from its place at the face, negative where it draws in. Left to right follows Along, foot to head a quarter turn counterclockwise")]
    public (double Left, double Right, double Foot, double Head) Splay { get; init; }

    [Description("Meters from the wall origin into the face to the start of this piece")]
    public double Inset { get; init; }

    [Description("Further length and height in meters hidden under the courses above")]
    public (double Length, double Height) Covered { get; init; }

    [Description("Distance it reaches in from its face, less than the unit where it was split behind it")]
    public double Depth { get; init; }

    [Description("Sides of the unit it is sawn from, as the yard sells it. None for one bought in its own size")]
    public Option<(double Length, double Height, double Depth)> Stock { get; init; }

    [Description("Distance its face stands out from the wall, below 0 where it is set back")]
    public double Projection { get; init; }

    [Description("Outline on the face with the holes in it. A side a saw made is marked as cut")]
    public required ArcPolygon Outline { get; init; }

    [Description("False where a drawing shapes the unit. The outline is then a rectangle of its size")]
    public bool IsTraced { get; init; } = true;

    public bool IsCut => Outline.Shell.Cons(Outline.Holes).Exists(static ring => ring.Exists(static side => side.IsCut));

    [Description("Width and height the whole unit takes on its face, however it is turned")]
    public Complex Extent {
        get {
            (double along, double up) = (double.Abs(Along.Real), double.Abs(Along.Imaginary));
            return new(along * Size.Length + up * Size.Height, up * Size.Length + along * Size.Height);
        }
    }

    [Description("Distance of a box with these two corners from the unit, 0 where they touch")]
    internal double Apart(Complex first, Complex second) {
        (Complex between, Complex reach) = ((first + second) / 2d - Middle, (second - first) / 2d);
        return double.Hypot(
            double.Max(0d, double.Abs(between.Real) - double.Abs(reach.Real) - Extent.Real / 2d),
            double.Max(0d, double.Abs(between.Imaginary) - double.Abs(reach.Imaginary) - Extent.Imaginary / 2d));
    }
}

[Description("""
    Middle of the joint between two pieces, in meters on their face. Lines meet where joints cross, and a bed ends where the piece above or below it does.
    None stands at an edge of the wall. Across the border of one repeat the second piece stands a repeat further on, so one piece can be on both sides
    """)]
public sealed record LayoutJoint(MaterialPiece First, MaterialPiece Second, CircularArc Line, [property: Description("0 where the two pieces touch")] double Width) {
    [Description("As bed or perpend. None where the design names none")]
    public Option<LayoutEntry> Kind { get; init; }
}

[Description("Units of one kind and lot on the faces. One seen on several faces counts once")]
public sealed record LaidUnits(Option<LayoutEntry> Kind, Option<LayoutEntry> Lot,
    [property: Description("Units no edge or opening cuts")] int Whole,
    [property: Description("Parts that edges and openings cut")] int Cut,
    [property: Description("Area on every face, joints and holes left out")] UnitsNet.Area Area);

[Description("Whole units to buy of one lot and size, breakage left out. A king closer takes a whole brick. Other cut parts share a unit where they fit with a saw cut between them")]
public sealed record BoughtUnits(Option<LayoutEntry> Lot,
    [property: Description("Kind bought as itself, for its size or a molded face, as a bullnose. None for the plain unit that the other kinds are sawn from")] Option<LayoutEntry> Kind,
    [property: Description("Sides, the longest first")] (UnitsNet.Length First, UnitsNet.Length Second, UnitsNet.Length Third) Size,
    int Count);

[Description("What a wall takes: the units laid on it, and those to buy for them")]
public sealed record MaterialOrder(Seq<LaidUnits> Laid, Seq<BoughtUnits> Bought,
    [property: Description("Kept or exchanged units whose place lies on none of the faces")] int Unplaced) {
    public static IO<MaterialOrder> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Units(design, request, LayoutRoom.Order).Map(static read => read.Order));

    [Description("Counts laid and requested, in mix order. Kinds with their own lots are counted separately and all other kinds share the remaining lots")]
    public static Fin<Seq<(int Laid, int Asked)>> Held(Seq<MaterialOrder> orders, Seq<LayoutShare> mix) {
        Seq<uint> kinds = mix.Map(static row => row.Kind.Map(static kind => kind.Number).IfNone(0u)).Strict();
        Seq<LaidUnits> units = orders.Bind(static order => order.Laid).Strict();
        return from present in Fault.Unless(!mix.IsEmpty, MaterialReason.Missing, nameof(mix))
               from counted in toSeq(kinds.Distinct()).Traverse(Counted).As()
               select toSeq(counted.Flatten().OrderBy(static row => row.Index)).Map(static row => (row.Laid, row.Asked)).Strict();

        Fin<Seq<(int Index, int Laid, int Asked)>> Counted(uint kind) {
            Seq<int> entries = toSeq(Range(0, mix.Count)).Filter(index => kinds[index] == kind).Strict();
            Seq<LaidUnits> served = units.Filter(row => row.Kind.Map(static held => held.Number).Filter(number => kinds.Exists(candidate => candidate == number)).IfNone(0u) == kind).Strict();
            Seq<int> laid = entries.Map(index => served.Filter(row => row.Lot.Exists(lot => lot.Number == mix[index].Lot.Number)).Sum(static row => row.Whole + row.Cut)).Strict();
            int total = laid.Sum(identity);
            return from shares in Shares.Of(entries.Map(index => mix[index].Share).Strict())
                   from asked in shares.Apportioned(total, requireEveryShare: false)
                   select entries.Map((index, at) => (Index: index, Laid: laid[at], Asked: asked[at])).Strict();
        }
    }

    [Description("""
        Weights to draw the lots of one wall by, relative to the shares of the design. Each kind with a mix of its own draws from that mix alone.
        Off is the most units a lot is away from its count in its mix. A unit that keeps its lot counts toward it
        """)]
    public static IO<(Seq<LayoutLot> Lots, int Off)> Weighed(MaterialDesign design, Seq<LayoutRequest> faces, Seq<LayoutShare> mix, int rounds = 40) {
        return IO.lift(() => Drawn(mix.Map(static lot => new LayoutLot(lot.Lot, 1d) { Kind = lot.Kind }).Strict(), None, rounds));

        Fin<(Seq<LayoutLot> Lots, int Off)> Drawn(Seq<LayoutLot> lots, Option<(Seq<LayoutLot> Lots, int Off)> best, int left)
            => from read in faces.Traverse(face => LayoutReading.Units(design, face with { Instance = face.Instance with { Lots = lots } }, LayoutRoom.Order)).As()
               from found in Held(read.Map(static held => held.Order).Strict(), mix)
               let off = found.Fold(0, static (most, row) => int.Max(most, int.Abs(row.Laid - row.Asked)))
               let kept = best.Filter(held => held.Off <= off).IfNone((lots, off))
               from settled in left <= 1 || kept.Off is 0 ? Fin.Succ(kept)
                   : Drawn(lots.Zip(found, static (lot, row) => row is (0, 0) ? lot : lot with { Weight = lot.Weight * row.Asked / double.Max(row.Laid, 0.5d) }).Strict(), Some(kept), left - 1)
               select settled;
    }
}

[Description("Every piece of a layout on some faces, with the order for them. Both come from one reading, so a drawing and an order agree")]
public sealed record MaterialPieces(Seq<MaterialPiece> Pieces, MaterialOrder Order) {
    [Description("Each copy of each zone, in the order they are laid")]
    public Seq<LaidZone> Zones { get; init; }

    [Description("Each joint between two pieces, once")]
    public Seq<LayoutJoint> Joints { get; init; }

    [Description("Width and height after which the units come round again, none along a side where they never do")]
    public (Option<UnitsNet.Length> Width, Option<UnitsNet.Length> Height) Repeat { get; init; }

    internal LayoutRoom Room { get; init; }

    [Description("Lists the pieces without compiling the design. The last answer sets the room for this one, so a wall that is dragged is read in one call")]
    public static IO<MaterialPieces> Of(MaterialDesign design, LayoutRequest request, MaterialPieces? last = null)
        => IO.lift(() => LayoutReading.Units(design, request, last?.Room.Widened ?? LayoutRoom.Usual));

    [Description("Piece nearest a point in meters, so a point in a joint gives the unit beside it")]
    public Option<MaterialPiece> At(Complex point) => Optional(Pieces.MinBy(piece => piece.Apart(point, point)));

    [Description("Pieces that a box with these two corners touches")]
    public Seq<MaterialPiece> Between(Complex first, Complex second) => Pieces.Filter(piece => piece.Apart(first, second) is 0d).Strict();

    [Description("Pieces of one face as closed curves, in meters. The space between two of them is a joint")]
    public VectorPath Drawing(int face = 0) => new(Pieces.Filter(piece => piece.Face == face).Bind(static piece => VectorPath.Of(piece.Outline).Subpaths).Strict());

    [Description("Sides of the pieces of one face that no saw made, as open paths in meters. A joint lies between two of them. Around a piece nobody cut the path ends where it began")]
    public Seq<Seq<ArcVertex>> Edges(int face = 0)
        => Pieces.Filter(piece => piece.Face == face).Bind(static piece => piece.Outline.Shell.Cons(piece.Outline.Holes)).Bind(static ring => toSeq(Enumerable.Range(0, ring.Count)).Find(at => ring[at].IsCut).Match(
            Some: at => (ring.Skip(at + 1) + ring.Take(at + 1)).Fold((Ended: Seq<Seq<ArcVertex>>(), Open: Seq<ArcVertex>()), static (held, vertex) => vertex.IsCut
                ? (held.Ended.Add(held.Open.Add(vertex)), []) : (held.Ended, held.Open.Add(vertex))).Ended.Filter(static path => path.Count > 1),
            None: () => [ring.Add(ring[0])])).Strict();

    [Description("Joints of one face as the lines through their middles, in meters, a bed as one line past the perpends that meet it. A drawing at a small scale and a hatch show a joint so. The tolerance is how far parts of one line may lie from it")]
    public Seq<Seq<ArcVertex>> Middles(int face = 0, double tolerance = 2e-4)
        => CircularArc.Joined(Joints.Filter(joint => joint.First.Face == face).Map(static joint => joint.Line), tolerance).Map(static line => Seq(new ArcVertex(line.Start, line.Bulge), new ArcVertex(line.End))).Strict();
}

[Description("One way to start the rows of a wall, with the cuts it makes on the first face and the units it takes on all of them. A wall takes it by its two landings")]
public sealed record LayoutStart(
    [property: Description("What stands on the plumb line")] MaterialLanding Along,
    [property: Description("What lies on the level line")] MaterialLanding Up) {
    [Description("Least length left at each end of a course, and least height at the foot and the head")]
    public required (UnitsNet.Length Left, UnitsNet.Length Right, UnitsNet.Length Foot, UnitsNet.Length Head) Ends { get; init; }

    [Description("Greatest distance from an adjoining joint to the nearest joint on this edge. Zero when all meet or none was given, absent when none ends here")]
    public (Option<UnitsNet.Length> Left, Option<UnitsNet.Length> Right, Option<UnitsNet.Length> Foot, Option<UnitsNet.Length> Head) Strayed { get; init; }

    [Description("Least length and height among the cut parts, openings included. None where nothing is cut")]
    public Option<(UnitsNet.Length Length, UnitsNet.Length Height)> Narrowest { get; init; }

    public required int Cut { get; init; }

    [Description("Whole units to buy")]
    public required int Bought { get; init; }

    [Description("Every way the rows of a wall can start. The request has to name one")]
    public static IO<Seq<LayoutStart>> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Starts(design, request));
}

// --- [ROOM]

[Description("Rows a reading has storage for. None for units asks for the order alone")]
internal readonly record struct LayoutRoom(int Units, int Corners, int Joints, int Zones, int Tallies, int Orders) {
    internal static LayoutRoom Order { get; } = new(0, 0, 0, 0, 64, 64);

    internal static LayoutRoom Usual { get; } = Order with { Units = 4096, Corners = 4 * 4096, Joints = 4 * 4096, Zones = 64 };

    internal LayoutRoom Widened => new(int.Max(Usual.Units, Units + Units / 8), int.Max(Usual.Corners, Corners + Corners / 8), int.Max(Usual.Joints, Joints + Joints / 8),
        int.Max(Usual.Zones, Zones), int.Max(Usual.Tallies, Tallies), int.Max(Usual.Orders, Orders));

    internal bool Holds(LayoutRoom needed)
        => needed.Units <= Units && needed.Corners <= Corners && needed.Joints <= Joints && needed.Zones <= Zones && needed.Tallies <= Tallies && needed.Orders <= Orders;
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
                (held.Library.Table->design_units_read(held.Native, instance, asked, list, error), unit), nameof(LayoutRequest)), room);
        }));

    internal static Fin<Seq<LayoutStart>> Starts(MaterialDesign design, LayoutRequest request)
        => design.Bound.Bind(held => held.Retained(() => {
            using PinnedMemory pins = new();
            material_instance* instance = request.Instance.Parameters(held, pins);
            return Starts(request, (asked, starts, capacity, count) => held.Library.Called((_, error) =>
                (held.Library.Table->design_starts_read(held.Native, instance, asked, starts, capacity, count, error), unit), nameof(LayoutRequest)));
        }));

    // --- [READING]

    internal static Fin<MaterialPieces> Units(LayoutRequest request, UnitCall call, LayoutRoom room) {
        using PinnedMemory pins = new();
        material_unit_request asked = request.Parameters(pins);
        material_set_unit[] units = GC.AllocateUninitializedArray<material_set_unit>(room.Units);
        material_set_corner[] corners = GC.AllocateUninitializedArray<material_set_corner>(room.Corners);
        material_set_joint[] joints = GC.AllocateUninitializedArray<material_set_joint>(room.Joints);
        material_unit_zone[] zones = GC.AllocateUninitializedArray<material_unit_zone>(room.Zones);
        material_unit_tally[] tallies = GC.AllocateUninitializedArray<material_unit_tally>(room.Tallies);
        material_unit_order[] orders = GC.AllocateUninitializedArray<material_unit_order>(room.Orders);
        material_unit_list list = new() {
            units = pins.Of<material_set_unit>(units), unit_capacity = (nuint)room.Units,
            corners = pins.Of<material_set_corner>(corners), corner_capacity = (nuint)room.Corners,
            joints = pins.Of<material_set_joint>(joints), joint_capacity = (nuint)room.Joints,
            zones = pins.Of<material_unit_zone>(zones), zone_capacity = (nuint)room.Zones,
            tallies = pins.Of<material_unit_tally>(tallies), tally_capacity = (nuint)room.Tallies,
            orders = pins.Of<material_unit_order>(orders), order_capacity = (nuint)room.Orders,
        };
        Fin<Unit> called = call(&asked, &list);
        (int unplaced, Vector2 repeat) = (checked((int)list.unplaced), list.repeat);
        LayoutRoom counted = new(checked((int)list.unit_count), checked((int)list.corner_count), checked((int)list.joint_count), checked((int)list.zone_count),
            checked((int)list.tally_count), checked((int)list.order_count));
        LayoutRoom found = room.Units > 0 ? counted : counted with { Units = 0, Corners = 0, Joints = 0, Zones = 0 };
        return called.Bind(_ => room.Holds(found) ? Fin.Succ(Read()) : Units(request, call, found));

        MaterialPieces Read() {
            Seq<material_unit_tally> laid = toSeq(tallies).Take(found.Tallies).Strict();
            Seq<LayoutZone> areas = request.Instance.Walls.Bind(static wall => wall.Zones).Strict();
            Seq<LayoutEntry> ringKinds = areas.Bind(static area => area.Rings).Bind(static ring => Seq(ring.Kind, ring.Key, ring.Springers, ring.Alternate, ring.Band).Somes()).Strict();
            Seq<LayoutShare> shares = areas.Bind(static area => area.Lots).Strict();
            FrozenDictionary<uint, LayoutEntry> kinds = Entries(laid.Map(static tally => (tally.kind, (nint)tally.kind_name)), ringKinds + shares.Choose(static share => share.Kind));
            FrozenDictionary<uint, LayoutEntry> lots = Entries(laid.Map(static tally => (tally.lot, (nint)tally.lot_name)),
                shares.Map(static share => share.Lot) + request.Instance.Walls.Bind(static wall => wall.Choices).Choose(static choice => choice.Lot));
            Seq<material_set_joint> met = toSeq(joints).Take(found.Joints).Strict();
            FrozenDictionary<uint, LayoutEntry> named = Entries(met.Map(static joint => (joint.joint, (nint)joint.joint_name)));
            Seq<material_unit_zone> stood = toSeq(zones).Take(found.Zones).Strict();
            FrozenDictionary<uint, LayoutEntry> titles = Entries(stood.Map(static zone => (zone.named, (nint)zone.name)));
            FrozenDictionary<uint, LayoutEntry> given = areas.Choose(static zone => zone.Name)
                .DistinctBy(static name => name.Number).ToFrozenDictionary(static name => name.Number);
            Seq<LaidZone> held = stood.Map(zone => new LaidZone(zone.zone, (int)zone.place - 1, (int)zone.copy, Entry(given, zone.named) | Entry(titles, zone.named))).Strict();
            FrozenDictionary<uint, LaidZone> numbered = held.DistinctBy(static zone => zone.Number).ToFrozenDictionary(static zone => zone.Number);
            Seq<MaterialPiece> pieces = toSeq(Enumerable.Range(0, found.Units)).Map(index => Piece(units[index], corners, kinds, lots, numbered)).Strict();
            return new(pieces, new(
                laid.Map(tally => new LaidUnits(Entry(kinds, tally.kind), Entry(lots, tally.lot), (int)tally.whole, (int)tally.cut, UnitsNet.Area.FromSquareMeters(tally.area))).Strict(),
                toSeq(orders).Take(found.Orders).Map(order => new BoughtUnits(Entry(lots, order.lot), Entry(kinds, order.kind),
                    (UnitsNet.Length.FromMeters(order.size.X), UnitsNet.Length.FromMeters(order.size.Y), UnitsNet.Length.FromMeters(order.size.Z)), (int)order.count)).Strict(),
                unplaced)) {
                Joints = met.Map(joint => new LayoutJoint(
                    pieces[(int)joint.units[0]], pieces[(int)joint.units[1]], CircularArc.Between(Planar(joint.from), Planar(joint.to), joint.bulge), joint.width) { Kind = Entry(named, joint.joint) }).Strict(),
                Zones = held, Room = found, Repeat = (Side(repeat.X), Side(repeat.Y)),
            };
        }

        static Option<UnitsNet.Length> Side(float meters) => Some(UnitsNet.Length.FromMeters(meters)).Filter(static side => side > UnitsNet.Length.Zero);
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

    private static FrozenDictionary<uint, LayoutEntry> Entries(Seq<(uint Number, nint Name)> rows, Seq<LayoutEntry> supplied = default)
        => (supplied.Filter(static entry => entry.Name.IsSome) + rows.Filter(static row => row.Number > 0u)
            .Map(static row => new LayoutEntry(row.Number, row.Name is 0 ? None : Some(MaterialLibrary.Text((sbyte*)row.Name)))))
            .DistinctBy(static entry => entry.Number).ToFrozenDictionary(static entry => entry.Number);

    private static Option<LayoutEntry> Entry(FrozenDictionary<uint, LayoutEntry> entries, uint number) => Optional(entries.GetValueOrDefault(number));

    private static LayoutStart Start(material_unit_start start) => new(start.along, start.up) {
        Ends = (UnitsNet.Length.FromMeters(start.ends.X), UnitsNet.Length.FromMeters(start.ends.Y), UnitsNet.Length.FromMeters(start.ends.Z), UnitsNet.Length.FromMeters(start.ends.W)),
        Strayed = (Distance(start.strayed.X), Distance(start.strayed.Y), Distance(start.strayed.Z), Distance(start.strayed.W)),
        Narrowest = start.cut > 0u ? Some((UnitsNet.Length.FromMeters(start.narrowest.X), UnitsNet.Length.FromMeters(start.narrowest.Y))) : None,
        Cut = (int)start.cut,
        Bought = (int)start.ordered,
    };

    private static Option<UnitsNet.Length> Distance(float meters) => float.IsFinite(meters) ? Some(UnitsNet.Length.FromMeters(meters)) : None;

    private static MaterialPiece Piece(material_set_unit unit, material_set_corner[] corners, FrozenDictionary<uint, LayoutEntry> kinds, FrozenDictionary<uint, LayoutEntry> lots,
        FrozenDictionary<uint, LaidZone> zones) {
        (Complex middle, Complex along) = (Planar(unit.middle), Planar(unit.along));
        bool traced = unit.corner_count > 0u;
        return new() {
            Element = unit.element, Part = (int)unit.piece, Face = (int)unit.region,
            Place = new(unit.address[0], unit.address[1], unit.address[2], unit.zone), Zone = Optional(zones.GetValueOrDefault(unit.zone)),
            Kind = Entry(kinds, unit.kind), Lot = Entry(lots, unit.lot), Standing = unit.standing,
            Middle = middle, Along = along, Size = (unit.size.X, unit.size.Y, unit.depth), Depth = unit.piece_depth, Projection = unit.projection,
            Inset = unit.inset, Covered = (unit.covered.X, unit.covered.Y),
            Splay = (unit.splay.X, unit.splay.Y, unit.splay.Z, unit.splay.W),
            Stock = unit.stock.X > 0f ? Some(((double)unit.stock.X, (double)unit.stock.Y, (double)unit.stock.Z)) : None,
            Outline = traced ? Traced() : ArcPolygon.Rectangle(-unit.size.X / 2d, -unit.size.Y / 2d, unit.size.X / 2d, unit.size.Y / 2d).Placed(middle, along),
            IsTraced = traced,
        };

        ArcPolygon Traced() {
            Seq<Seq<ArcVertex>> rings = toSeq(corners.AsSpan((int)unit.first_corner, (int)unit.corner_count).ToArray().GroupBy(static corner => corner.ring, static corner =>
                new ArcVertex(Planar(corner.place), corner.bulge) { IsCut = corner.sawn > 0 })).Map(static ring => toSeq(ring).Strict()).Strict();
            return new ArcPolygon(rings[0], rings.Tail);
        }
    }

    private static Complex Planar(Vector2 place) => new(place.X, place.Y);
}
