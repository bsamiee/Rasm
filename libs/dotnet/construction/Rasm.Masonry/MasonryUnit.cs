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
    public static UnitKind Voussoir { get; } = new("voussoir");
    public static UnitKind Key { get; } = new("key");
    public static UnitKind Jamb { get; } = new("jamb");
}

public readonly record struct UnitAddress(int Place, int Course, int Layer = 0) {
    public uint Element(uint work) => uint.Max(1u, XxHash32.HashToUInt32(MemoryMarshal.AsBytes([work, unchecked((uint)Place), unchecked((uint)Course), unchecked((uint)Layer)])));
}

public sealed record MasonryUnit(UnitKind Kind, UnitAddress Address, ArcPolygon Face) {
    public required Complex Middle { get; init; }
    public required Complex Along { get; init; }
    public required (double Length, double Height) Size { get; init; }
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
        Complex along = start / Complex.Abs(start) + end / Complex.Abs(end);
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

    [Description("The whole brick that fits between the beds")]
    internal MasonryUnit Whole() {
        (Joint start, Joint end) = (Beds[0], Beds[1]);
        Complex reach = Along * double.Min(Along.Dot(start.Span), Along.Dot(end.Span));
        return Of(Kind, Address, [new(start.Intrados), new(end.Intrados)], [new(end.Intrados + reach), new(start.Intrados + reach)]);
    }

    // --- [PLACEMENT]

    public MasonryUnit Placed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return this with {
            Kind = Kind with { Projection = Kind.Projection * scale },
            Face = Face.Placed(origin, scaleRotation),
            Middle = origin + scaleRotation * Middle,
            Along = scaleRotation / scale * Along,
            Size = (Size.Length * scale, Size.Height * scale),
        };
    }

    [Description("What an opening leaves of the unit, each part numbered and all of one identity")]
    public Seq<MasonryUnit> Less(ArcPolygon opening, double tolerance) {
        Seq<ArcPolygon> faces = Face.Difference(opening, tolerance);
        return faces.Map((face, index) => this with { Face = face, Piece = faces.Count * Piece + index, IntradosSides = 0 }).Strict();
    }
}

[Description("Opening in the face of a wall and the units that line it, as they were set out. Lengths are meters, in the plane of the face with y up")]
public sealed record MasonryOpening(
    [property: Description("What the bricks of the wall are cut to. The joint around it belongs to the wall")] ArcPolygon Outline) {
    [Description("Outline at the depth of the lining, where the jambs splay")]
    public Option<ArcPolygon> Back { get; init; }

    [Description("How far the lining reaches into the wall, 0 where nothing lines the opening")]
    public double Depth { get; init; }

    public Seq<MasonryUnit> Units { get; init; }
}
