using System.Globalization;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;
using UnitsNet;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<UnitsNet.Length>(KeyMemberName = nameof(UnitsNet.Length), KeyMemberAccessModifier = AccessModifier.Public, KeyMemberKind = MemberKind.Property)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class Resolution {
    internal const int FinestPrecision = 8;

    [MethodShape]
    public static Fin<Resolution> Validated(UnitsNet.Length length) => TryCreate(length, out Resolution? resolution, out Fault<RhinoReason>? fault) ? resolution : fault;

    public static Resolution Of(DistanceDisplayMode display, int precision, LengthUnit spaceUnit)
        => new(display switch {
            DistanceDisplayMode.Decimal => Quantities.From(QuantityValue.FromPowerOfTen(1, -precision), spaceUnit),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches =>
                Quantities.From(QuantityValue.Pow(QuantityValue.FromTerms(1, 2), precision), display is DistanceDisplayMode.Fractional ? spaceUnit : LengthUnit.Inches),
        });

    public int Precision(LengthDisplay display, LengthUnit spaceUnit)
        => display is LengthDisplay.InchesFractional or LengthDisplay.FeetAndInches
            ? Precision(DistanceDisplayMode.Fractional, LengthUnit.Inches)
            : Precision(DistanceDisplayMode.Decimal, spaceUnit);

    public int Precision(DistanceDisplayMode display, LengthUnit spaceUnit) => Enumerable.Range(0, FinestPrecision).TakeWhile(digits => Of(display, digits, spaceUnit).Length > Length).Count();

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref UnitsNet.Length length)
        => validationError = QuantityValue.IsFinite(length.Value) && length.Value > QuantityValue.Zero ? null : Fault.Of(RhinoReason.OutOfRange, length);
}

[ComplexValueObject(SkipToString = true)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class DocumentUnits {
    public LengthUnit Length { get; }
    public Tolerances Tolerances { get; }
    public DistanceDisplayMode Display { get; }
    public int Precision { get; }

    public Resolution Resolution => Resolution.Of(Display, Precision, Length);

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Length.Symbol} {Tolerances} {Display} {Precision}");

    [MethodShape]
    public static Fin<DocumentUnits> Validated(LengthUnit length, Tolerances tolerances, DistanceDisplayMode display, int precision)
        => TryCreate(length, tolerances, display, precision, out DocumentUnits? units, out Fault<RhinoReason>? fault) ? units : fault.Inner.IfNone(fault);

    static partial void ValidateFactoryArguments(
        ref Fault<RhinoReason>? validationError, ref LengthUnit length, ref Tolerances tolerances, ref DistanceDisplayMode display, ref int precision)
        => validationError = Fault.Rejection(
            (Conversions.Known(display), Fault.Unless(precision is >= 0 and <= Resolution.FinestPrecision, RhinoReason.OutOfRange, precision))
                .Apply(static (_, _) => unit).As(),
            RhinoReason.Invalid);

    public static IO<DocumentUnits> Read(RhinoDoc doc, Option<Space> space = default) => IO.lift(() => space.IfNone(Space.Model).Read(doc)).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, Option<Space> space = default, bool scale = false) {
        Space target = space.IfNone(Space.Model);
        return IO.lift(() => target.Read(doc)).Bind(prior => unless(prior == this, Changed(doc, target, prior, scale)).As()).OnMainThread;
    }

    private IO<Unit> Changed(RhinoDoc doc, Space space, DocumentUnits prior, bool scale)
        => from registered in UndoRecords.Register(doc, $"{space.Name} {nameof(DocumentUnits)}", prior.Assigned(doc, space), Assigned(doc, space))
           from adjusted in when(scale && prior.Length != Length, Calls.Accepted(() => doc.AdjustLengthUnits(space == Space.Model, Length, scale: true))).As()
           from assigned in Assigned(doc, space)
           select assigned;

    public string Format(UnitsNet.Length length, bool appendUnit = true, Option<int> precision = default) => Format(Quantities.As(length, Length), appendUnit, precision);

    public string Format(double length, bool appendUnit = true, Option<int> precision = default) {
        string text = Localization.FormatNumber(length, Length, Display, precision.IfNone(Precision), appendUnitSystemName: false);
        return appendUnit && Display is not DistanceDisplayMode.FeetInches && !LengthUnit.IsNone(Length)
            ? string.Concat(text, " ", Length.DisplaySymbol)
            : text;
    }

    private IO<Unit> Assigned(RhinoDoc doc, Space space)
        => IO.lift(() => {
            bool model = space == Space.Model;
            return Fault.Unless((model ? doc.ModelUnits : doc.PageUnits) == Length || doc.AdjustLengthUnits(model, Length, scale: false), RhinoReason.Declined, (space, Length));
        }).Bind(_ => IO.lift(() => space.Write(doc, this)));
}

[SmartEnum]
public sealed partial class Space {
    public static readonly Space Model = new(
        nameof(Model),
        static doc => Held(doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance,
            doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision),
        static (doc, value)
            => (doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision) =
            (value.Tolerances.Absolute, value.Tolerances.Relative, value.Tolerances.Angle, value.Display, value.Precision));

    public static readonly Space Page = new(
        nameof(Page),
        static doc => Held(doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
            doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision),
        static (doc, value)
            => (doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision) =
            (value.Tolerances.Absolute, value.Tolerances.Relative, value.Tolerances.Angle, value.Display, value.Precision));

    private static Fin<DocumentUnits> Held(LengthUnit units, double absolute, double relative, double angle, DistanceDisplayMode display, int precision)
        => Tolerances.Validated(absolute, relative, angle).Bind(tolerances => DocumentUnits.Validated(units, tolerances, display, precision));

    public string Name { get; }

    [UseDelegateFromConstructor]
    public partial Fin<DocumentUnits> Read(RhinoDoc doc);

    [UseDelegateFromConstructor]
    public partial void Write(RhinoDoc doc, DocumentUnits value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Quantities {
    public static QuantityValue Exact(double value) => QuantityValue.FromDoubleRounded(value, 17);

    public static UnitsNet.Length From(double value, LengthUnit spaceUnit) => From(Exact(value), spaceUnit);

    public static UnitsNet.Length From(QuantityValue value, LengthUnit spaceUnit) => UnitsNet.Length.FromMeters(value * LengthUnit.Scale(in spaceUnit, in LengthUnit.Meters));

    public static double As(UnitsNet.Length length, LengthUnit spaceUnit) => (length.Meters * LengthUnit.Scale(in LengthUnit.Meters, in spaceUnit)).ToDouble();
}
