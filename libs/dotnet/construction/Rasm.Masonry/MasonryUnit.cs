using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnitKind(string Name, double Projection = 0d) {
    public static UnitKind Voussoir { get; } = new("Voussoir");
    public static UnitKind Key { get; } = new("Keystone");
    public static UnitKind Jamb { get; } = new("Jamb stone");
    public static UnitKind Springer { get; } = new("Springer");
    public static UnitKind Strip { get; } = new("Strip brick");
    public static UnitKind Mortar { get; } = new("Mortar");
    public static UnitKind Chequer { get; } = new("Chequer brick");
    public static UnitKind Screen { get; } = new("Screen brick");
    public static UnitKind Cover { get; } = new("Cover brick");
    public static UnitKind Dentil { get; } = new("Dentil brick");
    public static UnitKind Hood { get; } = new("Hood brick");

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

    public Option<double> Depth { get; init; }
    public uint Work { get; init; }
    public int Piece { get; init; }
    public int IntradosSides { get; init; }

    public uint Element => Address.Element(Work);

    [JsonIgnore]
    public Seq<Joint> Beds => IntradosSides is 0 ? [] : [
        new Joint(Face.Shell[0].Position, Face.Shell[^1].Position),
        new Joint(Face.Shell[IntradosSides].Position, Face.Shell[IntradosSides + 1].Position),
    ];

    [JsonIgnore]
    public (double Intrados, double Extrados) Lengths => IntradosSides is 0 ? (0d, 0d) : Edges.BiMap(ArcPolygon.Length, ArcPolygon.Length);

    internal (Seq<ArcVertex> Intrados, Seq<ArcVertex> Extrados) Edges => (Face.Shell.Take(IntradosSides + 1).Strict(), Face.Shell.Skip(IntradosSides + 1).Strict());

    private static Bounds Aligned(ArcPolygon face, Complex along) => face.Placed(Complex.Zero, Complex.Conjugate(along)).Bounds;

    public bool IsFullSize(double tolerance) {
        Bounds box = Aligned(Face, Along);
        return double.Max(double.Abs(box.Size.X - Size.Length), double.Abs(box.Size.Y - Size.Height)) <= tolerance;
    }

    public static MasonryUnit Of(UnitKind kind, UnitAddress address, ArcPolygon face, Complex along) {
        Bounds box = Aligned(face, along);
        return new(kind, address, face) { Along = along, Middle = along * box.Center.Planar, Size = (box.Size.X, box.Size.Y) };
    }

    internal static MasonryUnit Of(UnitKind kind, UnitAddress address, Seq<ArcVertex> intrados, Seq<ArcVertex> extrados) {
        (Complex start, Complex end) = (extrados[^1].Position - intrados[0].Position, extrados[0].Position - intrados[^1].Position);
        Complex between = start / Complex.Abs(start) + end / Complex.Abs(end);
        Complex along = Complex.Abs(between) > Opposed ? between : Complex.ImaginaryOne * (intrados[^1].Position - intrados[0].Position);
        return Of(kind, address, new ArcPolygon((intrados + extrados).Strict()), along / Complex.Abs(along)) with { IntradosSides = intrados.Count - 1 };
    }

    // --- [RING_STONES]

    public (Seq<Complex> Intrados, Seq<Complex> Extrados) Outlines(double tolerance)
        => Edges.BiMap(inner => ArcPolygon.Flattened(inner, tolerance), outer => ArcPolygon.Flattened(outer, tolerance).Rev().Strict());

    internal MasonryUnit Whole() {
        Seq<Joint> beds = Beds;
        (Joint start, Joint end) = (beds[0], beds[1]);
        double low = double.Max(Along.Dot(start.Intrados), Along.Dot(end.Intrados));
        double high = double.Min(Along.Dot(start.Extrados), Along.Dot(end.Extrados));
        return Of(Kind, Address, [Corner(start, low), Corner(end, low)], [Corner(end, high), Corner(start, high)]);

        ArcVertex Corner(Joint bed, double along) => new(bed.Intrados + Along * (along - Along.Dot(bed.Intrados)));
    }

    // --- [PLACEMENT]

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

    public static Seq<(MasonryUnit Unit, int Count)> Schedule(Seq<MasonryUnit> units, double tolerance)
        => toSeq(units.Fold(Lst<(MasonryUnit Unit, Seq<double> Measures, int Count)>.Empty, (held, unit) => {
            Seq<double> measures = (Seq(unit.Size.Length, unit.Size.Height, unit.Depth.IfNone(0d)) + toSeq(unit.Face.Rings.Flatten().Map(static side => side.Length).Order())).Strict();
            return toSeq(held.Index()).Find(pair => pair.Item.Unit.Kind.Is(unit.Kind) && pair.Item.Measures.Count == measures.Count
                    && pair.Item.Measures.Zip(measures).ForAll(size => double.Abs(size.First - size.Second) <= tolerance))
                .Match(Some: pair => held.SetItem(pair.Index, pair.Item with { Count = pair.Item.Count + 1 }), None: () => held.Add((unit, measures, 1)));
        }).Select(static row => (row.Unit, row.Count))).Strict();
}

[ValueObject<int>(KeyMemberName = nameof(Count), KeyMemberAccessModifier = AccessModifier.Public, KeyMemberKind = MemberKind.Property)]
public sealed partial class WallCourses {
    public static (double First, WallCourses Courses) Between((double Start, double End) extent, double pitch, double datum = 0d) {
        double first = double.Floor(Index(extent.Start));
        return (double.FusedMultiplyAdd(first, pitch, datum), Create(int.CreateChecked(double.Ceiling(Index(extent.End)) - first)));

        double Index(double level) {
            double position = (level - datum) / pitch;
            double nearest = double.Round(position, MidpointRounding.ToEven);
            return position.AlmostEqualRelative(nearest) || level.AlmostEqualNumbersBetween(double.FusedMultiplyAdd(nearest, pitch, datum), 1) ? nearest : position;
        }
    }

    public Seq<double> Levels(double first, double pitch)
        => toSeq(Enumerable.Sequence(0, Count, 1)).Map(index => double.FusedMultiplyAdd(index, pitch, first));
}

public sealed record MasonryOpening(ArcPolygon Outline) {
    public double Span { get; init; }
    public RingEnds Ends { get; init; } = new();
    public Option<ArcPolygon> Back { get; init; }
    public double Depth { get; init; }
    public Seq<MasonryUnit> Units { get; init; }
}
