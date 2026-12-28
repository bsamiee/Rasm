using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnitKind(string Name, double Projection = 0d) {
    public static UnitKind Voussoir { get; } = new("Voussoir");
    public static UnitKind Key { get; } = new("Keystone");
    public static UnitKind Jamb { get; } = new("Jamb stone");

    [Description("The stone at the foot two neighbors share over a pier")]
    public static UnitKind Springer { get; } = new("Springer");

    public static UnitKind Strip { get; } = new("Strip brick");

    [Description("A lip between rough rings and the wall behind them")]
    public static UnitKind Mortar { get; } = new("Mortar");

    [Description("A brick end with a hole on each side")]
    public static UnitKind Chequer { get; } = new("Chequer brick");

    [Description("A brick laid level across the opening")]
    public static UnitKind Screen { get; } = new("Screen brick");

    [Description("A flat brick along the back of a ring")]
    public static UnitKind Cover { get; } = new("Cover brick");

    [Description("A brick of a ring in which every second one stands out")]
    public static UnitKind Dentil { get; } = new("Dentil brick");

    [Description("A brick along the back of a ring that stands out over what is below it")]
    public static UnitKind Hood { get; } = new("Hood brick");

    [Description("The same kind of unit, regardless of how far it projects")]
    public bool Is(UnitKind kind) => string.Equals(Name, kind.Name, StringComparison.Ordinal);
}

public readonly record struct UnitAddress(int Place, int Course, int Layer = 0) {
    public uint Element(uint work) => uint.Max(1u, XxHash32.HashToUInt32(MemoryMarshal.AsBytes([work, unchecked((uint)Place), unchecked((uint)Course), unchecked((uint)Layer)])));
}

public sealed record MasonryUnit(UnitKind Kind, UnitAddress Address, ArcPolygon Face) {
    private const double Opposed = 1e-9;

    public required Complex Middle { get; init; }
    public required Complex Along { get; init; }
    public required (double Length, double Height) Size { get; init; }

    [Description("How far it reaches into the wall, as far as what it belongs to where none is stated")]
    public Option<double> Depth { get; init; }

    public uint Work { get; init; }
    public int Piece { get; init; }

    [Description("How many sides of the face, from its first corner, are the intrados of a stone of a ring. 0 for any other unit and for a stone that was cut")]
    public int IntradosSides { get; init; }

    public uint Element => Address.Element(Work);

    public static MasonryUnit Of(UnitKind kind, UnitAddress address, ArcPolygon face, Complex along) {
        Bounds box = face.Placed(Complex.Zero, Complex.Conjugate(along)).Bounds;
        return new(kind, address, face) { Along = along, Middle = along * box.Center.Planar, Size = (box.Size.X, box.Size.Y) };
    }

    internal static MasonryUnit Of(UnitKind kind, UnitAddress address, Seq<ArcVertex> intrados, Seq<ArcVertex> extrados) {
        (Complex start, Complex end) = (extrados[^1].Position - intrados[0].Position, extrados[0].Position - intrados[^1].Position);
        Complex between = start / Complex.Abs(start) + end / Complex.Abs(end);
        Complex along = Complex.Abs(between) > Opposed ? between : Complex.ImaginaryOne * (intrados[^1].Position - intrados[0].Position);
        return Of(kind, address, new ArcPolygon((intrados + extrados).Strict()), along / Complex.Abs(along)) with { IntradosSides = intrados.Count - 1 };
    }

    // --- [RING_STONES]

    internal (Seq<ArcVertex> Intrados, Seq<ArcVertex> Extrados) Edges => (Face.Shell.Take(IntradosSides + 1).Strict(), Face.Shell.Skip(IntradosSides + 1).Strict());

    [JsonIgnore]
    [Description("The two beds of a stone of a ring from the left, none for any other unit")]
    public Seq<Joint> Beds => IntradosSides is 0 ? [] : [
        new Joint(Face.Shell[0].Position, Face.Shell[^1].Position),
        new Joint(Face.Shell[IntradosSides].Position, Face.Shell[IntradosSides + 1].Position),
    ];

    [JsonIgnore]
    [Description("Lengths of the two edges of a stone of a ring, 0 for any other unit")]
    public (double Intrados, double Extrados) Lengths => IntradosSides is 0 ? (0d, 0d) : (ArcPolygon.Length(Edges.Intrados), ArcPolygon.Length(Edges.Extrados));

    [Description("The two edges of a stone of a ring from the left, as lines that leave them by no more than the tolerance")]
    public (Seq<Complex> Intrados, Seq<Complex> Extrados) Outlines(double tolerance)
        => (ArcPolygon.Flattened(Edges.Intrados, tolerance), ArcPolygon.Flattened(Edges.Extrados, tolerance).Rev().Strict());

    [Description("The whole brick that fits between the beds and stays clear of the opening")]
    internal MasonryUnit Whole() {
        (Joint start, Joint end) = (Beds[0], Beds[1]);
        double low = double.Max(Along.Dot(start.Intrados), Along.Dot(end.Intrados));
        double high = double.Min(Along.Dot(start.Extrados), Along.Dot(end.Extrados));
        return Of(Kind, Address, [Corner(start, low), Corner(end, low)], [Corner(end, high), Corner(start, high)]);

        ArcVertex Corner(Joint bed, double along) => new(bed.Intrados + Along * (along - Along.Dot(bed.Intrados)));
    }

    // --- [PLACEMENT]

    [Description("Front and back in the wall's units, measured into the wall. A stone set for a deeper wall comes forward as far as the face")]
    public (double Front, double Back) Through(double depth, double scale = 1d) {
        double front = -Kind.Projection * scale;
        double rear = Depth.Map(value => value * scale).IfNone(depth);
        return (double.Max(double.Min(front, 0d), front - double.Max(0d, rear - depth)), double.Min(rear, depth));
    }

    public MasonryUnit Placed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return this with {
            Kind = Kind with { Projection = Kind.Projection * scale },
            Face = Face.Placed(origin, scaleRotation),
            Middle = origin + scaleRotation * Middle,
            Along = scaleRotation / scale * Along,
            Size = (Size.Length * scale, Size.Height * scale),
            Depth = Depth.Map(depth => depth * scale),
        };
    }

    [Description("What an opening leaves of the unit, each part numbered and all of one identity. A stone of a ring that keeps its whole intrados stays one, its beds as long as they are left")]
    public Seq<MasonryUnit> Less(ArcPolygon opening, double tolerance) {
        Seq<ArcPolygon> faces = Face.Difference(opening, tolerance);
        return faces.Map((face, index) => Left(face) with { Piece = faces.Count * Piece + index }).Strict();

        MasonryUnit Left(ArcPolygon face)
            => (IntradosSides is 0 ? None : toSeq(Range(0, face.Shell.Count)).Find(first => toSeq(Range(0, IntradosSides + 1)).ForAll(corner =>
                    Complex.Abs(face.Shell[(first + corner) % face.Shell.Count].Position - Face.Shell[corner].Position) <= tolerance))).Match(
                Some: first => this with { Face = new ArcPolygon((face.Shell.Skip(first) + face.Shell.Take(first)).Strict(), face.Holes) },
                None: () => this with { Face = face, IntradosSides = 0 });
    }

    // --- [MAKING]

    [Description("Units a maker cuts alike, as the first of them and how many there are. Turned over a unit stays the same, so both halves of an arch count together")]
    public static Seq<(MasonryUnit Unit, int Count)> Schedule(Seq<MasonryUnit> units, double tolerance)
        => units.Fold(Seq<(MasonryUnit Unit, Seq<double> Measures, int Count)>(), (held, unit) => {
            Seq<double> measures = (Seq(unit.Size.Length, unit.Size.Height, unit.Depth.IfNone(0d)) + toSeq(unit.Face.Rings.Flatten().Map(static side => side.Length).Order())).Strict();
            return toSeq(Range(0, held.Count)).Find(at => held[at] is var row && row.Unit.Kind.Is(unit.Kind)
                    && row.Measures.Count == measures.Count && row.Measures.Zip(measures).ForAll(pair => double.Abs(pair.First - pair.Second) <= tolerance))
                .Match(Some: at => held.Map((row, index) => index == at ? row with { Count = row.Count + 1 } : row).Strict(), None: () => held.Add((unit, measures, 1)));
        }).Map(static row => (row.Unit, row.Count)).Strict();
}

[Description("Opening in the face of a wall and the units that line it, as they were set out. Lengths are meters, in the plane of the face with y up")]
public sealed record MasonryOpening(
    [property: Description("What the bricks of the wall are cut to. The joint around it belongs to the wall")] ArcPolygon Outline) {
    [Description("Clear span between the two springings")]
    public double Span { get; init; }

    [Description("Where the ring ends over each pier, measured out from the springing")]
    public RingEnds Ends { get; init; } = new();

    [Description("Outline at the depth of the lining, where the jambs splay")]
    public Option<ArcPolygon> Back { get; init; }

    [Description("How far the lining reaches into the wall, 0 where nothing lines the opening")]
    public double Depth { get; init; }

    public Seq<MasonryUnit> Units { get; init; }
}
