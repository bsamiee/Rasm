using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Drafting;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.UI;
using UnitsNet;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [TYPES] ---------------------------------------------------------------------------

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

    // --- [CONVERSION]

    public Fin<DocumentUnits> In(LengthUnit unit, Option<DrawingScale> scale = default, Option<DistanceDisplayMode> display = default) {
        DrawingScale drawn = scale.IfNone(DrawingScale.Full);
        DistanceDisplayMode shown = display.IfNone(Display);
        return from measured in Fault.Unless(LengthUnit.IsNone(Length) == LengthUnit.IsNone(in unit), RhinoReason.Mismatched, (Length, unit))
               from tolerances in Tolerances.Scaled(Quantities.As(drawn.ToModel(Quantities.From(1d, Length)), unit))
               from resolution in Resolution.Validated(drawn.ToModel(Resolution.Length))
               from units in Validated(unit, tolerances, shown, resolution.Precision(shown, unit))
               select units;
    }

    // --- [STORAGE]

    public static IO<DocumentUnits> Read(RhinoDoc doc, Option<Space> space = default) => IO.lift(() => Of(space.IfNone(Space.Model).Read(doc))).OnMainThread;

    public static Fin<DocumentUnits> Of(File3dmSettings settings, Option<Space> space = default) => Of(space.IfNone(Space.Model).Stored(settings));

    private static Fin<DocumentUnits> Of(Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> held)
        => held.Bind(static row => Validated(row.Unit, row.Tolerances, row.Display, row.Precision));

    public IO<Unit> Write(RhinoDoc doc, Option<Space> space = default, bool scale = false) {
        Space target = space.IfNone(Space.Model);
        return Read(doc, target).Bind(prior => unless(prior == this, Changed(doc, target, prior, scale && prior.Length != Length)).As()).OnMainThread;
    }

    private IO<Unit> Changed(RhinoDoc doc, Space space, DocumentUnits prior, bool scale) {
        string name = space.Map(model: "Change Model Units", page: "Change Layout Units");
        Redraw redraw = scale ? new Redraw.AllViews() : new Redraw.Silent();
        return Commits.Commit(doc, name,
            from registered in UndoRecords.Register(doc, name, undo: prior.Assigned(doc, space), redo: Assigned(doc, space))
            from scaled in when(scale, EditTransaction.Recorded(Scaled(doc, space, Length), _ => Scaled(doc, space, prior.Length))).As()
            from assigned in Assigned(doc, space)
            select assigned, redraw);
    }

    private static IO<Unit> Scaled(RhinoDoc doc, Space space, LengthUnit unit)
        => IO.lift(() => {
            bool adjusted = doc.AdjustLengthUnits(space == Space.Model, unit, scale: true);
            return space.Read(doc).Bind(held => Fault.Unless(adjusted && held.Unit == unit, RhinoReason.Declined, (space, unit)));
        });

    private IO<Unit> Assigned(RhinoDoc doc, Space space)
        => IO.lift(() => {
            bool adjusted = doc.AdjustLengthUnits(space == Space.Model, Length, scale: false);
            space.Switch(
                (Document: doc, Units: this),
                model: static row => {
                    (row.Document.ModelAbsoluteTolerance, row.Document.ModelRelativeTolerance, row.Document.ModelAngleToleranceRadians) =
                        (row.Units.Tolerances.Absolute, row.Units.Tolerances.Relative, row.Units.Tolerances.Angle);
                    (row.Document.ModelDistanceDisplayMode, row.Document.ModelDistanceDisplayPrecision) = (row.Units.Display, row.Units.Precision);
                },
                page: static row => {
                    (row.Document.PageAbsoluteTolerance, row.Document.PageRelativeTolerance, row.Document.PageAngleToleranceRadians) =
                        (row.Units.Tolerances.Absolute, row.Units.Tolerances.Relative, row.Units.Tolerances.Angle);
                    (row.Document.PageDistanceDisplayMode, row.Document.PageDistanceDisplayPrecision) = (row.Units.Display, row.Units.Precision);
                });
            return Of(space.Read(doc)).Bind(held => Fault.Unless(adjusted && held == this, RhinoReason.Declined, (space, this)));
        });

    public static IO<Unit> WriteBasepoint(RhinoDoc doc, Point3d basepoint)
        => IO.lift(Fault.Unless(basepoint.IsValid, RhinoReason.Invalid, basepoint))
            .Bind(_ => UndoRecords.Write(doc, "Change Model Basepoint", IO.lift(() => doc.ModelBasepoint), value => IO.lift(() => { doc.ModelBasepoint = value; }), basepoint))
            .OnMainThread;

    // --- [TEXT]

    public string Format(UnitsNet.Length length, bool appendUnit = true, Option<int> precision = default, Option<CultureInfo> culture = default)
        => Format(Quantities.As(length, Length), appendUnit, precision, culture);

    [Description("A length in the digits and with the decimal mark of Rhino's language. The invariant culture writes plain ones, for a file or a macro to read back")]
    public string Format(double length, bool appendUnit = true, Option<int> precision = default, Option<CultureInfo> culture = default)
        => new QuantityFormat(culture.IfNone(static () => Session.Language)) {
            Written = (_, shown) => Some((Figure(shown, appendUnit, precision), Option<string>.None)),
        }.Write(new Notation.Spatial(), length);

    private string Figure(double length, bool appendUnit, Option<int> precision) {
        int digits = precision.IfNone(Precision);
        string text = double.IsFinite(length) && (Display, LengthUnit.IsNone(Length)) is (DistanceDisplayMode.Fractional, _) or (DistanceDisplayMode.FeetInches, false)
            ? Fractional(length, digits)
            : Localization.FormatNumber(length, Length, Display, digits, appendUnitSystemName: false);
        return appendUnit && Display is not DistanceDisplayMode.FeetInches && !LengthUnit.IsNone(Length)
            ? $"{text} {Length.DisplaySymbol}"
            : text;
    }

    public Fin<string> Format(double amount, Rhino.DocObjects.DimensionStyle style, int power = 1, bool alternate = false)
        => (Length.IsKnownUnitSystem(out Rhino.UnitSystem system), power) switch {
            (false, _) => Fault.Of(RhinoReason.Unsupported, Length),
            (true, 1) => Localization.FormatDistanceAndTolerance(amount, system, style, alternate),
            (true, 2) => Localization.FormatArea(amount, system, style, alternate),
            (true, 3) => Localization.FormatVolume(amount, system, style, alternate),
            (true, _) => Fault.Of(RhinoReason.OutOfRange, power),
        };

    private string Fractional(double length, int digits) {
        bool inFeet = Display is DistanceDisplayMode.FeetInches;
        BigInteger parts = BigInteger.One << int.Max(0, digits);
        BigInteger count = QuantityValue.Round((inFeet ? Quantities.From(length, Length).Inches : Quantities.Exact(length)) * parts, MidpointRounding.AwayFromZero);
        (BigInteger whole, BigInteger rest) = BigInteger.DivRem(BigInteger.Abs(count), parts);
        (BigInteger over, BigInteger under) = QuantityValue.Reduce(QuantityValue.FromTerms(rest, parts));
        (BigInteger feet, BigInteger units) = inFeet ? BigInteger.DivRem(whole, 12) : (BigInteger.Zero, whole);
        string mixed = (rest.IsZero, whole.IsZero) switch {
            (true, _) => string.Create(CultureInfo.InvariantCulture, $"{units}"),
            (false, true) => string.Create(CultureInfo.InvariantCulture, $"{over}/{under}"),
            (false, false) => string.Create(CultureInfo.InvariantCulture, $"{units} {over}/{under}"),
        };
        string text = (inFeet, feet.IsZero) switch {
            (false, _) => mixed,
            (true, true) => $"{mixed}\"",
            (true, false) => string.Create(CultureInfo.InvariantCulture, $"{feet}'-{mixed}\""),
        };
        return count.Sign < 0 ? $"-{text}" : text;
    }
}
