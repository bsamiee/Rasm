using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry;
using Rasm.Geometry.Curves;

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

    public uint Element => Address.Element(Work);

    public static MasonryUnit Of(UnitKind kind, UnitAddress address, ArcPolygon face, Complex along) {
        Bounds box = face.Placed(Complex.Zero, Complex.Conjugate(along)).Bounds;
        return new(kind, address, face) { Along = along, Middle = along * box.Center.Planar, Size = (box.Size.X, box.Size.Y) };
    }

    public MasonryUnit Placed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return this with {
            Face = Face.Placed(origin, scaleRotation),
            Middle = origin + scaleRotation * Middle,
            Along = scaleRotation / scale * Along,
            Size = (Size.Length * scale, Size.Height * scale),
        };
    }

    public Seq<MasonryUnit> Less(ArcPolygon opening, double tolerance) => Pieces(Face.Difference(opening, tolerance));

    public Seq<MasonryUnit> Within(ArcPolygon region, double tolerance) => Pieces(Face.Intersection(region, tolerance));

    private Seq<MasonryUnit> Pieces(Seq<ArcPolygon> faces) => faces.Map((face, index) => this with { Face = face, Piece = faces.Count * Piece + index }).Strict();
}
