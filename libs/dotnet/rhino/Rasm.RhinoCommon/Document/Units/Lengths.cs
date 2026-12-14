using System.Globalization;
using Rhino;
using Rhino.Geometry.Intersect;
using Rhino.UI;
using UnitsNet;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Document.Units;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Tolerances {
    public double Absolute { get; }
    public double Relative { get; }
    public double Angle { get; }

    public double MeshIntersection => Absolute * Intersection.MeshIntersectionsTolerancesCoefficient;

    public static Fin<Tolerances> Validated(double absolute, double relative, double angle)
        => Fault.Unless((absolute, relative, angle) is ( > 0d and < double.PositiveInfinity, > 0d and < 1d, > 0d and <= double.Pi), RhinoReason.OutOfRange, (absolute, relative, angle))
            .Map(_ => new Tolerances(absolute, relative, angle));

    public static IO<Tolerances> Read(RhinoDoc doc, Space space) => IO.lift(() => space.Read(doc).Tolerances);

    public bool Matches(Plane left, Plane right)
        => (left.Origin - right.Origin).SquareLength <= Absolute * Absolute
        && left.XAxis.IsParallelTo(right.XAxis, Angle) is 1
        && left.YAxis.IsParallelTo(right.YAxis, Angle) is 1;
}

[ValueObject<UnitsNet.Length>(SkipFactoryMethods = true, KeyMemberName = nameof(UnitsNet.Length), KeyMemberAccessModifier = AccessModifier.Public, KeyMemberKind = MemberKind.Property)]
public sealed partial class Resolution {
    internal const int FinestPrecision = 8;

    public static Fin<Resolution> Validated(UnitsNet.Length length)
        => Fault.Unless(QuantityValue.IsFinite(length.Value) && QuantityValue.IsPositive(length.Value), RhinoReason.OutOfRange, length).Map(_ => new Resolution(length));

    public static Resolution Of(DistanceDisplayMode display, int precision, LengthUnit spaceUnit)
        => new(display switch {
            DistanceDisplayMode.Decimal => Quantities.From(QuantityValue.FromPowerOfTen(1, -precision), spaceUnit),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches => UnitsNet.Length.FromInches(QuantityValue.Pow(QuantityValue.FromTerms(1, 2), precision)),
        });

    public int Precision(LengthDisplay display, LengthUnit spaceUnit)
        => Precision(display is LengthDisplay.InchesFractional or LengthDisplay.FeetAndInches ? DistanceDisplayMode.Fractional : DistanceDisplayMode.Decimal, spaceUnit);

    public int Precision(DistanceDisplayMode display, LengthUnit spaceUnit)
        => Enumerable.Range(0, FinestPrecision).TakeWhile(digits => Of(display, digits, spaceUnit).Length > Length).Count();
}

[ComplexValueObject(SkipFactoryMethods = true, SkipToString = true)]
public sealed partial class UnitsAndTolerances {
    public LengthUnit LengthUnit { get; }
    public Tolerances Tolerances { get; }
    public DistanceDisplayMode Display { get; }
    public int Precision { get; }

    public Resolution Resolution => Resolution.Of(Display, Precision, LengthUnit);

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{LengthUnit.Symbol} {Tolerances} {Display} {Precision}");

    public static Fin<UnitsAndTolerances> Validated(LengthUnit lengthUnit, Tolerances tolerances, DistanceDisplayMode display, int precision)
        => Fault.Unless(Enum.IsDefined(display) && precision is >= 0 and <= Resolution.FinestPrecision, RhinoReason.OutOfRange, (display, precision))
            .Map(_ => new UnitsAndTolerances(lengthUnit, tolerances, display, precision));

    public IO<Unit> Write(RhinoDoc doc, Space space)
        => IO.lift(() => space.Read(doc)).Bind(held => unless(held == this,
            Commits.Undoable(doc, $"{space.Name} {nameof(UnitsAndTolerances)}", IO.pure(held), value => Assigned(doc, space, value), this)).As());

    public static IO<Unit> Adjust(RhinoDoc doc, Space space, LengthUnit units, bool scale)
        => Products.Accepted(() => doc.AdjustLengthUnits(space == Space.Model, units, scale));

    public string Format(UnitsNet.Length length, bool appendUnitSystemName)
        => Localization.FormatNumber(Quantities.As(length, LengthUnit), LengthUnit, Display, Precision, appendUnitSystemName);

    private static IO<Unit> Assigned(RhinoDoc doc, Space space, UnitsAndTolerances value)
        => unless(IO.lift(() => space.Read(doc).LengthUnit == value.LengthUnit), Adjust(doc, space, value.LengthUnit, scale: false)).As() >> IO.lift(() => space.Write(doc, value));
}

[SmartEnum]
public sealed partial class Space {
    public static readonly Space Model = new(
        nameof(Model),
        static doc => Held(doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision),
        static (doc, value) => (doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision) =
            (value.Tolerances.Absolute, value.Tolerances.Relative, value.Tolerances.Angle, value.Display, value.Precision));

    public static readonly Space Page = new(
        nameof(Page),
        static doc => Held(doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision),
        static (doc, value) => (doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision) =
            (value.Tolerances.Absolute, value.Tolerances.Relative, value.Tolerances.Angle, value.Display, value.Precision));

    private static UnitsAndTolerances Held(LengthUnit units, double absolute, double relative, double angle, DistanceDisplayMode display, int precision)
        => Tolerances.Validated(absolute, relative, angle).Bind(tolerances => UnitsAndTolerances.Validated(units, tolerances, display, precision)).ThrowIfFail();

    public string Name { get; }

    [UseDelegateFromConstructor]
    public partial UnitsAndTolerances Read(RhinoDoc doc);

    [UseDelegateFromConstructor]
    public partial void Write(RhinoDoc doc, UnitsAndTolerances value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Quantities {
    public static QuantityValue Exact(double value) => QuantityValue.FromDoubleRounded(value, 17);

    public static UnitsNet.Length From(double value, LengthUnit spaceUnit) => From(Exact(value), spaceUnit);

    public static UnitsNet.Length From(QuantityValue value, LengthUnit spaceUnit) => UnitsNet.Length.FromMeters(value * LengthUnit.Scale(in spaceUnit, in LengthUnit.Meters));

    public static double As(UnitsNet.Length length, LengthUnit spaceUnit)
        => (length.Meters * LengthUnit.Scale(in LengthUnit.Meters, in spaceUnit)).ToDouble();
}
