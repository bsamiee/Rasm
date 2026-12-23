using System.Globalization;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;
using UnitsNet;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LengthText(double Value, LengthUnit Units, string Text, LengthValue.StringFormat Format, uint LocaleId = 0u) {
    public static IO<LengthText> From(double length, LengthUnit units, LengthValue.StringFormat format = LengthValue.StringFormat.CleanDecimal, Option<uint> localeId = default)
        => IO.lift(() => (
                Fault.Unless(RhinoMath.IsValidDouble(length) && !LengthUnit.IsUnset(in units), RhinoReason.Invalid, (length, units)),
                Conversions.Known(format))
            .Apply(static (_, known) => known).As())
            .Bind(known => use(Calls.Of(() => LengthValue.Create(length, units, known, localeId.IfNone(0u))))
                .Map(static created => new LengthText(created.Length(), created.Units, created.LengthString, created.LengthStringFormat, created.ContextLocaleId))
                .Bracket());

    public static IO<LengthText> Parse(string text, Option<Rhino.Input.StringParserSettings> settings = default)
        => IO.lift(() => settings.Match(
            Some: parsing => ParseWith(text, parsing),
            None: () => {
                using Rhino.Input.StringParserSettings defaults = Rhino.Input.StringParserSettings.DefaultParseSettings;
                return ParseWith(text, defaults);
            }));

    private static Fin<LengthText> ParseWith(string text, Rhino.Input.StringParserSettings settings) {
        using LengthValue parsed = LengthValue.Create(text, settings, out bool parsedAll);
        return parsedAll && !parsed.IsUnset()
            ? new LengthText(parsed.Length(), parsed.Units, parsed.LengthString, parsed.LengthStringFormat, parsed.ContextLocaleId)
            : Fault.Of(RhinoReason.Unreadable, text);
    }

    public IO<LengthText> ConvertTo(LengthUnit target)
        => IO.lift(() => Fault.Unless(!LengthUnit.IsUnset(in target), RhinoReason.Invalid, target))
            .Bind(_ => (from source in use(Calls.Of(() => LengthValue.Create(Value, Units, Format, LocaleId)))
                        from converted in use(Calls.Of(() => source.ChangeUnits(target)))
                        select new LengthText(converted.Length(), converted.Units, converted.LengthString, converted.LengthStringFormat, converted.ContextLocaleId)).Bracket());
}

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

    public int Precision(DistanceDisplayMode display, LengthUnit spaceUnit) {
        LengthUnit referenceUnit = display is DistanceDisplayMode.FeetInches ? LengthUnit.Inches : spaceUnit;
        double value = Quantities.As(Length, referenceUnit);
        int estimate = !double.IsFinite(value) || value <= 0d ? FinestPrecision : display switch {
            DistanceDisplayMode.Decimal => (int)Math.Ceiling(-Math.Log10(value)),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches => (int)Math.Ceiling(-Math.Log2(value)),
        };
        int clamped = int.Clamp(estimate, 0, FinestPrecision);
        return clamped > 0 && Of(display, clamped - 1, spaceUnit).Length <= Length
            ? Enumerable.Sequence(clamped - 1, 0, -1).FirstOrDefault(digits => digits is 0 || Of(display, digits - 1, spaceUnit).Length > Length)
            : Enumerable.Sequence(clamped, FinestPrecision, 1).FirstOrDefault(digits => Of(display, digits, spaceUnit).Length <= Length, FinestPrecision);
    }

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
            (Fault.Unless(!LengthUnit.IsUnset(in length), RhinoReason.Invalid, length),
                Conversions.Known(display),
                Fault.Unless(precision is >= 0 and <= Resolution.FinestPrecision, RhinoReason.OutOfRange, precision))
                .Apply(static (_, _, _) => unit).As(),
            RhinoReason.Invalid);

    public static IO<DocumentUnits> Read(RhinoDoc doc, Option<Space> space = default) => IO.lift(() => space.IfNone(Space.Model).Read(doc)).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, Option<Space> space = default, bool scale = false, bool recordUndo = true) {
        Space target = space.IfNone(Space.Model);
        return IO.lift(() => target.Read(doc)).Bind(prior => unless(prior == this, Changed(doc, target, prior, scale, recordUndo)).As()).OnMainThread;
    }

    private IO<Unit> Changed(RhinoDoc doc, Space space, DocumentUnits prior, bool scale, bool recordUndo) {
        string description = $"{space.Name} {nameof(DocumentUnits)}";
        IO<Unit> apply =
            from registered in when(recordUndo, UndoRecords.Register(doc, description, prior.Assigned(doc, space), Assigned(doc, space))).As()
            from adjusted in when(scale && prior.Length != Length, Calls.Accepted(() => doc.AdjustLengthUnits(space == Space.Model, Length, scale: true))).As()
            from assigned in Assigned(doc, space)
            select assigned;
        return recordUndo
            ? Commits.Commit(doc, description, apply, new Redraw.Silent()).Map(static committed => committed.Value)
            : apply;
    }

    public static IO<Point3d> ReadBasepoint(RhinoDoc doc) => IO.lift(() => doc.ModelBasepoint).OnMainThread;

    public static IO<Unit> WriteBasepoint(RhinoDoc doc, Point3d basepoint)
        => IO.lift(Fault.Unless(basepoint.IsValid, RhinoReason.Invalid, basepoint))
            .Bind(_ => UndoRecords.Write(doc, nameof(RhinoDoc.ModelBasepoint), ReadBasepoint(doc),
                value => IO.lift(() => { doc.ModelBasepoint = value; }), basepoint))
            .OnMainThread;

    public string Format(UnitsNet.Length length, bool appendUnit = true, Option<int> precision = default) => Format(Quantities.As(length, Length), appendUnit, precision);

    public string Format(double length, bool appendUnit = true, Option<int> precision = default) {
        string text = Localization.FormatNumber(length, Length, Display, precision.IfNone(Precision), appendUnitSystemName: false);
        return appendUnit && Display is not DistanceDisplayMode.FeetInches && !LengthUnit.IsNone(Length)
            ? $"{text} {Length.DisplaySymbol}"
            : text;
    }

    public Fin<string> FormatArea(double area, Rhino.DocObjects.DimensionStyle style, bool alternate = false)
        => Length.IsKnownUnitSystem(out Rhino.UnitSystem system)
            ? Localization.FormatArea(area, system, style, alternate)
            : Fault.Of(RhinoReason.Unsupported, Length);

    public Fin<string> FormatVolume(double volume, Rhino.DocObjects.DimensionStyle style, bool alternate = false)
        => Length.IsKnownUnitSystem(out Rhino.UnitSystem system)
            ? Localization.FormatVolume(volume, system, style, alternate)
            : Fault.Of(RhinoReason.Unsupported, Length);

    public Fin<string> FormatDistanceAndTolerance(double distance, Rhino.DocObjects.DimensionStyle style, bool alternate = false)
        => Length.IsKnownUnitSystem(out Rhino.UnitSystem system)
            ? Localization.FormatDistanceAndTolerance(distance, system, style, alternate)
            : Fault.Of(RhinoReason.Unsupported, Length);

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
    public static Fin<QuantityValue> TryExact(double value)
        => double.IsFinite(value)
            ? Try.lift(() => QuantityValue.FromDoubleRounded(value, 17)).Run().MapFail(error => Fault.Of(RhinoReason.OutOfRange, value, inner: error))
            : Fault.Of(RhinoReason.Invalid, value);

    public static QuantityValue Exact(double value) => TryExact(value).ThrowIfFail();

    public static UnitsNet.Length From(double value, LengthUnit spaceUnit) => From(Exact(value), spaceUnit);

    public static UnitsNet.Length From(QuantityValue value, LengthUnit spaceUnit) => UnitsNet.Length.FromMeters(value * LengthUnit.Scale(in spaceUnit, in LengthUnit.Meters));

    public static double As(UnitsNet.Length length, LengthUnit spaceUnit) => (length.Meters * LengthUnit.Scale(in LengthUnit.Meters, in spaceUnit)).ToDouble();
}
