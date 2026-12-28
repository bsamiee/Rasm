using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SheetBounds(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) {
    public UnitsNet.Length Width => Right - Left;
    public UnitsNet.Length Height => Top - Bottom;
    public (UnitsNet.Length X, UnitsNet.Length Y) Center => (Left / 2 + Right / 2, Bottom / 2 + Top / 2);
    public Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Outline => [(Left, Bottom), (Right, Bottom), (Right, Top), (Left, Top), (Left, Bottom)];

    public SheetBounds Inset(UnitsNet.Length margin) => new(Left + margin, Bottom + margin, Right - margin, Top - margin);
    public SheetBounds Moved(UnitsNet.Length x, UnitsNet.Length y) => new(Left + x, Bottom + y, Right + x, Top + y);

    public bool Contains(UnitsNet.Length x, UnitsNet.Length y) => x >= Left && x <= Right && y >= Bottom && y <= Top;

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
    internal static bool Positive(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length > UnitsNet.Length.Zero;
}
