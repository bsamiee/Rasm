using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using System.Text;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Storage.Digests;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LayoutEntry(uint Number, Option<string> Name) {
    public static unsafe LayoutEntry Of(string name) {
        byte[] letters = Encoding.UTF8.GetBytes(name);
        fixed (byte* first = letters)
            return new(material_word_number((sbyte*)first, (nuint)letters.Length), name);
    }
}

public readonly record struct LayoutPlace(int Along, int Course, int Leaf = 0, uint Zone = 0u) {
    public bool SameRing(LayoutPlace other)
        => Leaf is material_leaf_voussoir && other.Leaf is material_leaf_voussoir && Zone == other.Zone && Course % ShadingTypes.field_rows_limit == other.Course % ShadingTypes.field_rows_limit;
}

public sealed record LayoutDraw(
    LayoutPlace Place,
    uint Object);

public sealed record LayoutChoice(LayoutPlace Place) {
    public Option<LayoutDraw> Drawn { get; init; }
    public Option<LayoutEntry> Lot { get; init; }

    internal material_unit_choice Parameters(uint wall) {
        LayoutDraw drawn = Drawn.IfNone(() => new LayoutDraw(Place, wall));
        material_unit_choice choice = new() { @object = drawn.Object, lot = Lot.Map(static lot => lot.Number).IfNone(0u) };
        (choice.address[0], choice.address[1], choice.address[2], choice.address[3]) = (Place.Along, Place.Course, Place.Leaf, unchecked((int)Place.Zone));
        (choice.drawn[0], choice.drawn[1], choice.drawn[2], choice.drawn[3]) = (drawn.Place.Along, drawn.Place.Course, drawn.Place.Leaf, unchecked((int)drawn.Place.Zone));
        return choice;
    }
}

public sealed record LayoutRing {
    public Option<UnitsNet.Length> Crown { get; init; }
    public Option<int> Courses { get; init; }
    public Option<UnitsNet.Length> Springing { get; init; }
    public Option<UnitsNet.Length> Width { get; init; }
    public Option<int> Voussoirs { get; init; }
    public Option<int> Headers { get; init; }
    public Option<LayoutEntry> Kind { get; init; }
    public Option<LayoutEntry> Key { get; init; }
    public Option<LayoutEntry> Springers { get; init; }
    public Option<LayoutEntry> Alternate { get; init; }
    public Option<int> Joint { get; init; }
    public bool Mortar { get; init; }
    public float Level { get; init; }
    public Option<UnitsNet.Length> Corbel { get; init; }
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

public closed record LayoutFilling {
    public sealed record Opening(UnitsNet.Length Jamb) : LayoutFilling;
    public sealed record Panel(UnitsNet.Angle Turn) : LayoutFilling;
}

public sealed record LayoutCopies(
    int Columns,
    int Rows,
    UnitsNet.Length Along,
    UnitsNet.Length Up);

public sealed record LayoutLimit(Complex Point, Complex Normal);

public sealed record LayoutZone(
    ArcChain Soffit,
    params Seq<LayoutRing> Rings) {
    public Option<UnitsNet.Length> Aim { get; init; }
    public Option<UnitsNet.Length> AimAlong { get; init; }
    public Option<UnitsNet.Length> Vault { get; init; }
    public Seq<LayoutShare> Lots { get; init; }
    public Option<LayoutEntry> Name { get; init; }
    public Option<LayoutCopies> Copies { get; init; }
    public Option<LayoutFilling> Inside { get; init; }
    public Seq<LayoutLimit> Limits { get; init; }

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

    public Fin<LayoutZone> Placed(Complex origin, Complex x, Complex y) {
        return Soffit.Placed(origin, x, Some(y)).Map(line => {
            double determinant = x.Cross(y);
            bool reverse = determinant < 0d && !line.IsClosed;
            Complex chord = Soffit.IsClosed ? Complex.One : Soffit.End - Soffit.Start;
            Complex axis = chord / Complex.Abs(chord);
            Complex along = Vector(axis);
            double span = Complex.Abs(along);
            double rise = double.Abs(determinant) / span;
            double lean = Vector(Complex.ImaginaryOne * axis).Dot(along) / span;
            double crown = Thickness(0.5d);
            double foot = Thickness(reverse ? 1d : 0d);
            return this with {
                Soffit = reverse ? line.Reversed() : line,
                Limits = Limits.Map(limit => new LayoutLimit(origin + Vector(limit.Point), -Complex.ImaginaryOne * Vector(Complex.ImaginaryOne * limit.Normal) / determinant)).Strict(),
                Rings = Rings.Map(ring => ring with {
                    Crown = ring.Crown.Map(length => length * crown),
                    Springing = (ring.Springing || ring.Crown.Filter(_ => crown != foot)).Map(length => length * foot),
                    Width = ring.Width.Map(length => length * (line.Length / Soffit.Length)),
                    Corbel = ring.Corbel.Map(length => length * rise),
                }).Strict(),
                Aim = Aim.Map(depth => depth * rise),
                AimAlong = (AimAlong || Aim.Filter(_ => lean is not 0d).Map(static _ => UnitsNet.Length.Zero))
                    .Map(shift => (shift * span - Aim.IfNone(UnitsNet.Length.Zero) * lean) * (reverse ? -1d : 1d)),
                Vault = Vault.Map(radius => radius * (radius < UnitsNet.Length.Zero ? rise : span)),
                Inside = Inside.Map<LayoutFilling>(filling => filling switch {
                    LayoutFilling.Opening { Jamb: var jamb } => new LayoutFilling.Opening(jamb * rise),
                    LayoutFilling.Panel { Turn: var turn } => new LayoutFilling.Panel(UnitsNet.Angle.FromRadians(Vector(Complex.FromPolarCoordinates(1d, turn.Radians.ToDouble())).Phase)),
                }),
                Copies = Copies.Map(copies => copies with { Along = copies.Along * Complex.Abs(x), Up = copies.Up * Complex.Abs(y) }),
            };

            double Thickness(double station) => double.Abs(determinant) / Complex.Abs(Vector(Soffit.Locate(station).Tangent));
        });

        Complex Vector(Complex at) => at.Real * x + at.Imaginary * y;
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

public sealed record LayoutCorner(uint Number,
    Option<UnitsNet.Angle> Angle = default);

public sealed record LayoutLine(MaterialAxis Axis, float Place, MaterialLanding Landing = default) {
    public MaterialRowCut Cut { get; init; }
    public Option<int> CutPieces { get; init; }
    public bool Returns { get; init; }
    public Option<int> Joint { get; init; }
    public Option<UnitsNet.Length> Least { get; init; }

    internal material_wall_line Parameters => new() {
        least = Least.Map(static length => (float)length.Meters).IfNone(0f),
        axis = Axis, place = Place, landing = Landing, cut = Cut, shared = (uint)CutPieces.IfNone(0), returns = Returns ? 1u : 0u, joint = (uint)Joint.IfNone(0),
    };
}

public sealed record LayoutEnd {
    public Option<LayoutCorner> Corner { get; init; }
    public Option<LayoutEntry> Ending { get; init; }
    public bool Returns { get; init; }

    internal material_wall_end Parameters => new() {
        corner = Corner.Map(static corner => corner.Number).IfNone(0u), angle = (float)Corner.Bind(static corner => corner.Angle).Map(static angle => angle.Radians).IfNone(0d),
        ending = Ending.Map(static ending => ending.Number).IfNone(0u), returns = Returns ? 1u : 0u,
    };
}

public sealed record LayoutWall {
    public Seq<LayoutLine> Lines { get; init; }
    public float Face { get; init; }
    public Vector3 Low { get; init; }
    public Vector3 High { get; init; }
    public Seq<ArcPolygon> Outlines { get; init; }
    public Seq<LayoutZone> Zones { get; init; }
    public LayoutEnd Left { get; init; } = new();
    public LayoutEnd Right { get; init; } = new();
    public Option<int> CutPieces { get; init; }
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

public sealed record LayoutFace(Vector3 Low, Vector3 High) {
    public Vector3 Facing { get; init; } = -Vector3.UnitZ;
}

public sealed record LayoutRequest(params Seq<LayoutFace> Faces) {
    public MaterialInstance Instance { get; init; } = new();
    public Option<int> Stage { get; init; }
    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Tile { get; init; }
    public float Stretch { get; init; } = 1f;
    public MaterialUnitState State { get; init; }
    public UnitsNet.Length Saw { get; init; } = UnitsNet.Length.Zero;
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

public sealed record LaidZone(
    uint Number,
    int Index,
    int Copy,
    Option<LayoutEntry> Name);

public sealed record MaterialPiece {
    public required uint Element { get; init; }
    public required int Part { get; init; }
    public required int Face { get; init; }
    public required LayoutPlace Place { get; init; }
    public Option<LaidZone> Zone { get; init; }
    public Option<LayoutEntry> Kind { get; init; }
    public Option<LayoutEntry> Lot { get; init; }
    public double Standing { get; init; }
    public required Complex Middle { get; init; }
    public required Complex Along { get; init; }
    public required (double Length, double Height, double Depth) Size { get; init; }
    public (double Left, double Right, double Foot, double Head) Splay { get; init; }
    public double Inset { get; init; }
    public (double Length, double Height) Covered { get; init; }
    public double Depth { get; init; }
    public Option<(double Length, double Height, double Depth)> Stock { get; init; }
    public double Projection { get; init; }
    public required ArcPolygon Outline { get; init; }
    public bool IsTraced { get; init; } = true;

    public bool IsCut => Outline.Shell.Cons(Outline.Holes).Exists(static ring => ring.Exists(static side => side.IsCut));

    public Complex Extent {
        get {
            (double along, double up) = (double.Abs(Along.Real), double.Abs(Along.Imaginary));
            return new(along * Size.Length + up * Size.Height, up * Size.Length + along * Size.Height);
        }
    }

    internal double Apart(Complex first, Complex second) {
        (Complex between, Complex reach) = ((first + second) / 2d - Middle, (second - first) / 2d);
        return double.Hypot(
            double.Max(0d, double.Abs(between.Real) - double.Abs(reach.Real) - Extent.Real / 2d),
            double.Max(0d, double.Abs(between.Imaginary) - double.Abs(reach.Imaginary) - Extent.Imaginary / 2d));
    }
}

public sealed record LayoutJoint(MaterialPiece First, MaterialPiece Second, CircularArc Line, double Width) {
    public Option<LayoutEntry> Kind { get; init; }
}

public sealed record LaidUnits(Option<LayoutEntry> Kind, Option<LayoutEntry> Lot,
    int Whole,
    int Cut,
    UnitsNet.Area Area);

public sealed record BoughtUnits(Option<LayoutEntry> Lot,
    Option<LayoutEntry> Kind,
    (UnitsNet.Length First, UnitsNet.Length Second, UnitsNet.Length Third) Size,
    int Count);

public sealed record MaterialOrder(Seq<LaidUnits> Laid, Seq<BoughtUnits> Bought,
    int Unplaced) {
    public static IO<MaterialOrder> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Units(design, request, LayoutRoom.Order).Map(static read => read.Order));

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

public sealed record MaterialPieces(Seq<MaterialPiece> Pieces, MaterialOrder Order) {
    public Seq<LaidZone> Zones { get; init; }
    public Seq<LayoutJoint> Joints { get; init; }
    public (Option<UnitsNet.Length> Width, Option<UnitsNet.Length> Height) Repeat { get; init; }
    internal LayoutRoom Room { get; init; }

    public static IO<MaterialPieces> Of(MaterialDesign design, LayoutRequest request, MaterialPieces? last = null)
        => IO.lift(() => LayoutReading.Units(design, request, last?.Room.Widened ?? LayoutRoom.Usual));

    public Option<MaterialPiece> At(Complex point) => Optional(Pieces.MinBy(piece => piece.Apart(point, point)));
    public Seq<MaterialPiece> Between(Complex first, Complex second) => Pieces.Filter(piece => piece.Apart(first, second) is 0d).Strict();
    public VectorPath Drawing(int face = 0) => new(Pieces.Filter(piece => piece.Face == face).Bind(static piece => VectorPath.Of(piece.Outline).Subpaths).Strict());

    public Seq<Seq<ArcVertex>> Edges(int face = 0)
        => Pieces.Filter(piece => piece.Face == face).Bind(static piece => piece.Outline.Shell.Cons(piece.Outline.Holes)).Bind(static ring => toSeq(Enumerable.Range(0, ring.Count)).Find(at => ring[at].IsCut).Match(
            Some: at => (ring.Skip(at + 1) + ring.Take(at + 1)).Fold((Ended: Seq<Seq<ArcVertex>>(), Open: Seq<ArcVertex>()), static (held, vertex) => vertex.IsCut
                ? (held.Ended.Add(held.Open.Add(vertex)), []) : (held.Ended, held.Open.Add(vertex))).Ended.Filter(static path => path.Count > 1),
            None: () => [ring.Add(ring[0])])).Strict();

    public Seq<Seq<ArcVertex>> Middles(int face = 0, double tolerance = 2e-4)
        => CircularArc.Joined(Joints.Filter(joint => joint.First.Face == face).Map(static joint => joint.Line), tolerance).Map(static line => Seq(new ArcVertex(line.Start, line.Bulge), new ArcVertex(line.End))).Strict();
}

public sealed record LayoutStart(
    MaterialLanding Along,
    MaterialLanding Up) {
    public required (UnitsNet.Length Left, UnitsNet.Length Right, UnitsNet.Length Foot, UnitsNet.Length Head) Ends { get; init; }
    public (Option<UnitsNet.Length> Left, Option<UnitsNet.Length> Right, Option<UnitsNet.Length> Foot, Option<UnitsNet.Length> Head) Strayed { get; init; }
    public Option<(UnitsNet.Length Length, UnitsNet.Length Height)> Narrowest { get; init; }
    public required int Cut { get; init; }
    public required int Bought { get; init; }

    public static IO<Seq<LayoutStart>> Of(MaterialDesign design, LayoutRequest request) => IO.lift(() => LayoutReading.Starts(design, request));
}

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
    private delegate Fin<T> ReadCall<T>(MaterialDesign.Held design, material_instance* instance, material_unit_request* request);

    // --- [CALLS]

    internal static Fin<MaterialPieces> Units(MaterialDesign design, LayoutRequest request, LayoutRoom room)
        => Read(design, request, (held, instance, asked) => Units(held, instance, asked, request.Instance, room));

    internal static Fin<Seq<LayoutStart>> Starts(MaterialDesign design, LayoutRequest request)
        => Read(design, request, static (held, instance, asked) => Starts(held, instance, asked, 16));

    private static Fin<T> Read<T>(MaterialDesign design, LayoutRequest request, ReadCall<T> read)
        => design.Bound.Bind(held => held.Retained(() => {
            using PinnedMemory pins = new();
            material_unit_request asked = request.Parameters(pins);
            return read(held, request.Instance.Parameters(held, pins), &asked);
        }));

    // --- [READING]

    private static Fin<MaterialPieces> Units(MaterialDesign.Held design, material_instance* instance, material_unit_request* asked, MaterialInstance model, LayoutRoom room) {
        using PinnedMemory pins = new();
        T* Rows<T>(int capacity, out T[] rows) where T : unmanaged => pins.Of<T>(rows = GC.AllocateUninitializedArray<T>(capacity));
        material_unit_list list = new() {
            units = Rows(room.Units, out material_set_unit[] units), unit_capacity = (nuint)room.Units,
            corners = Rows(room.Corners, out material_set_corner[] corners), corner_capacity = (nuint)room.Corners,
            joints = Rows(room.Joints, out material_set_joint[] joints), joint_capacity = (nuint)room.Joints,
            zones = Rows(room.Zones, out material_unit_zone[] zones), zone_capacity = (nuint)room.Zones,
            tallies = Rows(room.Tallies, out material_unit_tally[] tallies), tally_capacity = (nuint)room.Tallies,
            orders = Rows(room.Orders, out material_unit_order[] orders), order_capacity = (nuint)room.Orders,
        };
        material_unit_list* output = &list;
        Fin<Unit> called = design.Library.Called((_, error) => (design.Library.Table->design_units_read(design.Native, instance, asked, output, error), unit), nameof(LayoutRequest));
        (int unplaced, Vector2 repeat) = (checked((int)list.unplaced), list.repeat);
        LayoutRoom counted = new(checked((int)list.unit_count), checked((int)list.corner_count), checked((int)list.joint_count), checked((int)list.zone_count),
            checked((int)list.tally_count), checked((int)list.order_count));
        LayoutRoom found = room.Units > 0 ? counted : counted with { Units = 0, Corners = 0, Joints = 0, Zones = 0 };
        return called.Bind(_ => room.Holds(found) ? Read() : Units(design, instance, asked, model, found));

        MaterialPieces Read() {
            Seq<material_unit_tally> laid = Seq(tallies.AsSpan(0, found.Tallies));
            Seq<LayoutZone> areas = model.Walls.Bind(static wall => wall.Zones).Strict();
            Seq<LayoutEntry> ringKinds = areas.Bind(static area => area.Rings).Bind(static ring => Seq(ring.Kind, ring.Key, ring.Springers, ring.Alternate, ring.Band).Somes()).Strict();
            Seq<LayoutShare> shares = areas.Bind(static area => area.Lots).Strict();
            FrozenDictionary<uint, LayoutEntry> kinds = Entries(laid.Map(static tally => (tally.kind, (nint)tally.kind_name)), ringKinds + shares.Choose(static share => share.Kind));
            FrozenDictionary<uint, LayoutEntry> lots = Entries(laid.Map(static tally => (tally.lot, (nint)tally.lot_name)),
                shares.Map(static share => share.Lot) + model.Walls.Bind(static wall => wall.Choices).Choose(static choice => choice.Lot));
            Seq<material_set_joint> met = Seq(joints.AsSpan(0, found.Joints));
            FrozenDictionary<uint, LayoutEntry> named = Entries(met.Map(static joint => (joint.joint, (nint)joint.joint_name)));
            Seq<material_unit_zone> stood = Seq(zones.AsSpan(0, found.Zones));
            FrozenDictionary<uint, LayoutEntry> titles = Entries(stood.Map(static zone => (zone.named, (nint)zone.name)));
            FrozenDictionary<uint, LayoutEntry> given = areas.Choose(static zone => zone.Name)
                .DistinctBy(static name => name.Number).ToFrozenDictionary(static name => name.Number);
            Seq<LaidZone> held = stood.Map(zone => new LaidZone(zone.zone, (int)zone.place - 1, (int)zone.copy, Entry(given, zone.named) | Entry(titles, zone.named))).Strict();
            FrozenDictionary<uint, LaidZone> numbered = held.DistinctBy(static zone => zone.Number).ToFrozenDictionary(static zone => zone.Number);
            Seq<MaterialPiece> pieces = toSeq(Enumerable.Range(0, found.Units)).Map(index => Piece(units[index], corners, kinds, lots, numbered)).Strict();
            return new(pieces, new(
                laid.Map(tally => new LaidUnits(Entry(kinds, tally.kind), Entry(lots, tally.lot), (int)tally.whole, (int)tally.cut, UnitsNet.Area.FromSquareMeters(tally.area))).Strict(),
                Seq(orders.AsSpan(0, found.Orders)).Map(order => new BoughtUnits(Entry(lots, order.lot), Entry(kinds, order.kind),
                    (UnitsNet.Length.FromMeters(order.size.X), UnitsNet.Length.FromMeters(order.size.Y), UnitsNet.Length.FromMeters(order.size.Z)), (int)order.count)).Strict(),
                unplaced)) {
                Joints = met.Map(joint => new LayoutJoint(
                    pieces[(int)joint.units[0]], pieces[(int)joint.units[1]], CircularArc.Between(Planar(joint.from), Planar(joint.to), joint.bulge), joint.width) { Kind = Entry(named, joint.joint) }).Strict(),
                Zones = held, Room = found, Repeat = (Side(repeat.X), Side(repeat.Y)),
            };
        }

        static Option<UnitsNet.Length> Side(float meters) => Some(UnitsNet.Length.FromMeters(meters)).Filter(static side => side > UnitsNet.Length.Zero);
    }

    private static Fin<Seq<LayoutStart>> Starts(MaterialDesign.Held design, material_instance* instance, material_unit_request* asked, int room) {
        using PinnedMemory pins = new();
        material_unit_start[] starts = GC.AllocateUninitializedArray<material_unit_start>(room);
        return design.Library.Called((_, error) => {
            nuint count = 0;
            return (design.Library.Table->design_starts_read(design.Native, instance, asked, pins.Of<material_unit_start>(starts), (nuint)room, &count, error), int.CreateChecked(count));
        }, nameof(LayoutRequest)).Bind(found => found <= room ? Seq(starts.AsSpan(0, found)).Map(Start).Strict() : Starts(design, instance, asked, found));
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
            Seq<Seq<ArcVertex>> rings = toSeq(new ArraySegment<material_set_corner>(corners, (int)unit.first_corner, (int)unit.corner_count).GroupBy(static corner => corner.ring, static corner =>
                new ArcVertex(Planar(corner.place), corner.bulge) { IsCut = corner.sawn > 0 })).Map(static ring => toSeq(ring).Strict()).Strict();
            return new ArcPolygon(rings[0], rings.Tail);
        }
    }

    private static Complex Planar(Vector2 place) => new(place.X, place.Y);
}
