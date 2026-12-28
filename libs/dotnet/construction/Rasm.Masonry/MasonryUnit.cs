using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;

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

public sealed record MasonryUnit(UnitKind Kind, UnitAddress Address, UnitOutline Outline) {
    public required Complex Middle { get; init; }
    public required Complex Along { get; init; }
    public required (double Length, double Height) Size { get; init; }
    public uint Work { get; init; }
    public int Piece { get; init; }

    public uint Element => Address.Element(Work);

    public static MasonryUnit Of(UnitKind kind, UnitAddress address, UnitOutline outline, Complex along) {
        (Complex low, Complex high) = outline.Placed(Complex.Zero, Complex.Conjugate(along)).Bounds;
        return new(kind, address, outline) { Along = along, Middle = along * ((low + high) / 2d), Size = (high.Real - low.Real, high.Imaginary - low.Imaginary) };
    }

    public MasonryUnit Placed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return this with {
            Outline = Outline.Placed(origin, scaleRotation),
            Middle = origin + scaleRotation * Middle,
            Along = scaleRotation / scale * Along,
            Size = (Size.Length * scale, Size.Height * scale),
        };
    }

    public Seq<MasonryUnit> Less(UnitOutline opening, double tolerance) => Pieces(Outline.Less(opening, tolerance));

    public Seq<MasonryUnit> Within(UnitOutline region, double tolerance) => Pieces(Outline.Within(region, tolerance));

    private Seq<MasonryUnit> Pieces(Seq<UnitOutline> pieces)
        => pieces is [var only] ? [this with { Outline = only }] : pieces.Map((piece, index) => this with { Outline = piece, Piece = pieces.Count * Piece + index }).Strict();
}
