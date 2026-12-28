using Rhino;
using Rhino.UI;
using UnitsNet;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<UnitsNet.Length>(KeyMemberName = nameof(UnitsNet.Length), KeyMemberAccessModifier = AccessModifier.Public, KeyMemberKind = MemberKind.Property)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class Resolution {
    public const int FinestPrecision = 8;

    [MethodShape]
    public static Fin<Resolution> Validated(UnitsNet.Length length) => TryCreate(length, out Resolution? resolution, out Fault<RhinoReason>? fault) ? resolution : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref UnitsNet.Length length)
        => validationError = QuantityValue.IsFinite(length.Value) && length.Value > QuantityValue.Zero ? null : Fault.Of(RhinoReason.OutOfRange, length);

    public static Resolution Of(DistanceDisplayMode display, int precision, LengthUnit unit)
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
