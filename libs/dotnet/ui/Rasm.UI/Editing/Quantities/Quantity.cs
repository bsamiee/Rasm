using UnitsNet.Units;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Quantity {
    public sealed record Number(int Places = 2) : Quantity {
        public string Suffix { get; init; } = "";
    }

    public sealed record Length(int Dimension = 1) : Quantity;

    public sealed record Angle(AngleUnit Unit = AngleUnit.Degree) : Quantity;

    public sealed record Time(NodaTime.Duration Smallest) : Quantity;

    public sealed record Unit(Enum Of) : Quantity;
}
