using System.Globalization;
using Rhino;
using Rhino.FileIO;
using Rhino.UI;
using UnitsNet;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Units;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<UnitsNet.Length>(KeyMemberName = nameof(UnitsNet.Length), KeyMemberAccessModifier = AccessModifier.Public, KeyMemberKind = MemberKind.Property)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class Resolution {
    public const int FinestPrecision = 8;

    [MethodShape]
    public static Fin<Resolution> Validated(UnitsNet.Length length) => TryCreate(length, out Resolution? resolution, out Fault<RhinoReason>? fault) ? resolution : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref UnitsNet.Length length)
        => validationError = QuantityValue.IsFinite(length.Value) && length.Value > QuantityValue.Zero ? null : Fault.Of(RhinoReason.OutOfRange, length);

    public static Fin<Resolution> Validated(DistanceDisplayMode display, int precision, LengthUnit unit)
        => (Conversions.Known(display), Fault.Unless(precision is >= 0 and <= FinestPrecision, RhinoReason.OutOfRange, precision))
            .Apply((known, _) => Of(known, precision, unit)).As();

    internal static Resolution Of(DistanceDisplayMode display, int precision, LengthUnit unit)
        => new(display switch {
            DistanceDisplayMode.Decimal => Quantities.From(QuantityValue.FromPowerOfTen(1, -precision), unit),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches =>
                Quantities.From(QuantityValue.Pow(QuantityValue.FromTerms(1, 2), precision), display is DistanceDisplayMode.Fractional ? unit : LengthUnit.Inches),
        });

    public int Precision(LengthDisplay display, LengthUnit unit)
        => display is LengthDisplay.InchesFractional or LengthDisplay.FeetAndInches
            ? Precision(DistanceDisplayMode.Fractional, LengthUnit.Inches)
            : Precision(DistanceDisplayMode.Decimal, unit);

    public int Precision(DistanceDisplayMode display, LengthUnit unit)
        => Enumerable.Sequence(0, FinestPrecision, 1).FirstOrDefault(digits => Of(display, digits, unit).Length <= Length, FinestPrecision);
}

[SmartEnum<Rhino.DocObjects.ActiveSpace>(SkipIComparable = true)]
public sealed partial class Space {
    public static readonly Space Model = new(
        Rhino.DocObjects.ActiveSpace.ModelSpace,
        static doc => Held(doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance,
            doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision),
        static settings => Held(settings.ModelUnits, settings.ModelAbsoluteTolerance, settings.ModelRelativeTolerance,
            settings.ModelAngleToleranceRadians, settings.ModelDistanceDisplayMode, settings.ModelDistanceDisplayPrecision));

    public static readonly Space Page = new(
        Rhino.DocObjects.ActiveSpace.PageSpace,
        static doc => Held(doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
            doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision),
        static settings => Held(settings.PageUnits, settings.PageAbsoluteTolerance, settings.PageRelativeTolerance,
            settings.PageAngleToleranceRadians, settings.PageDistanceDisplayMode, settings.PageDistanceDisplayPrecision));

    [UseDelegateFromConstructor]
    public partial Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Read(RhinoDoc doc);

    [UseDelegateFromConstructor]
    public partial Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Stored(File3dmSettings settings);

    private static Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Held(
        LengthUnit unit, double absolute, double relative, double angle, DistanceDisplayMode display, int precision)
        => Tolerances.Validated(absolute, relative, angle).Map(tolerances => (unit, tolerances, display, precision));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Quantities {
    extension(LengthUnit unit) {
        public Option<bool> IsCustomary => unit.IsKnownUnitSystem(out Rhino.UnitSystem system) && system is not Rhino.UnitSystem.None
            ? Some(system is Rhino.UnitSystem.Microinches or Rhino.UnitSystem.Mils or Rhino.UnitSystem.Inches or Rhino.UnitSystem.Feet
                or Rhino.UnitSystem.Yards or Rhino.UnitSystem.Miles or Rhino.UnitSystem.PrinterPoints or Rhino.UnitSystem.PrinterPicas)
            : None;
    }

    public static Fin<QuantityValue> TryExact(double value)
        => double.IsFinite(value) && QuantityValue.TryParse(value.ToString("R", CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture, out QuantityValue exact)
            ? exact
            : Fault.Of(RhinoReason.Invalid, value);

    public static QuantityValue Exact(double value) => TryExact(value).ThrowIfFail();

    public static Fin<UnitsNet.Length> TryFrom(double value, LengthUnit unit) => TryExact(value).Map(exact => From(exact, unit));
    public static UnitsNet.Length From(double value, LengthUnit unit) => TryFrom(value, unit).ThrowIfFail();
    public static UnitsNet.Length From(QuantityValue value, LengthUnit unit) => UnitsNet.Length.FromMeters(value * Meters(unit));
    public static double As(UnitsNet.Length length, LengthUnit unit) => (length.Meters / Meters(unit)).ToDouble();
    private static QuantityValue Meters(LengthUnit unit) => LengthUnit.Scale(in unit, in LengthUnit.Meters);
}
