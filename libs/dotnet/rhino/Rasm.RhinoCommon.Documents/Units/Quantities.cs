using System.Globalization;
using Rhino;
using UnitsNet;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Quantities {
    public static Fin<QuantityValue> TryExact(double value)
        => double.IsFinite(value) && QuantityValue.TryParse(value.ToString("R", CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture, out QuantityValue exact)
            ? exact
            : Fault.Of(RhinoReason.Invalid, value);

    public static QuantityValue Exact(double value) => TryExact(value).ThrowIfFail();

    public static UnitsNet.Length From(double value, LengthUnit unit) => From(Exact(value), unit);

    public static UnitsNet.Length From(QuantityValue value, LengthUnit unit) => UnitsNet.Length.FromMeters(value * Meters(unit));

    public static double As(UnitsNet.Length length, LengthUnit unit) => (length.Meters / Meters(unit)).ToDouble();

    private static QuantityValue Meters(LengthUnit unit) => LengthUnit.Scale(in unit, in LengthUnit.Meters);
}
