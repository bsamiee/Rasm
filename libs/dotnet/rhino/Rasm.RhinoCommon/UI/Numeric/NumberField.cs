using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Numeric;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class NumberScale {
    public static readonly NumberScale Linear = new(
        static (range, value) => (value / 2d - range.Low / 2d) / (range.High / 2d - range.Low / 2d),
        static (range, fraction) => double.Lerp(range.Low, range.High, fraction));

    public static readonly NumberScale Logarithmic = new(
        static (range, value) => Math.Log(value / range.Low) / Math.Log(range.High / range.Low),
        static (range, fraction) => range.Low * Math.Pow(range.High / range.Low, fraction));

    public double Fraction(NumberRange range, double value) => range.High > range.Low ? Placed(range, value) : 0d;

    [UseDelegateFromConstructor]
    private partial double Placed(NumberRange range, double value);

    [UseDelegateFromConstructor]
    public partial double Value(NumberRange range, double fraction);
}

public sealed record NumberRange {
    private const double Divisions = 100d;

    public NumberRange(double low, double high) => (Low, High) = Spanned(low, high, NumberScale.Linear).ThrowIfFail();

    private NumberRange(NumberRange range, double low, double high) : this(range) => (Low, High) = Spanned(low, high, range.Scale).ThrowIfFail();

    public double Low { get; }
    public double High { get; }

    public Option<double> Step {
        get;
        init => field = value.Traverse(static step => Fault.Unless(double.IsFinite(step) && step > 0d, RhinoReason.OutOfRange, step).Map(_ => step)).As().ThrowIfFail();
    }

    public Option<double> Origin { get; init => field = Finite(value); }

    public Option<double> Rest { get; init => field = Finite(value); }

    public Option<int> Decimals {
        get;
        init => field = value.Traverse(static decimals => Fault.Unless(decimals >= 0, RhinoReason.OutOfRange, decimals).Map(_ => decimals)).As().ThrowIfFail();
    }

    public Option<string> Suffix { get; init; }

    public NumberScale Scale {
        get;
        init => field = Spanned(Low, High, value).Map(_ => value).ThrowIfFail();
    } = NumberScale.Linear;

    public NumberRange Within(double low, double high) => new(this, low, high);

    private static Option<double> Finite(Option<double> value)
        => value.Traverse(static held => Fault.Unless(double.IsFinite(held), RhinoReason.OutOfRange, held).Map(_ => held)).As().ThrowIfFail();

    private static Fin<(double Low, double High)> Spanned(double low, double high, NumberScale scale)
        => Fault.Unless(low <= high && low < double.PositiveInfinity && high > double.NegativeInfinity && (scale != NumberScale.Logarithmic || low > 0d), RhinoReason.Invalid, (low, high)).Map(_ => (low, high));

    internal double Anchor => Origin.IfNone(Bounded ? Low : 0d);

    internal Option<double> Increment
        => Scale == NumberScale.Logarithmic ? Some(Stepped(Low, 1d) / Low)
        : Step | (Bounded ? Some(Stepped(Low, 1d) - Low) : None);

    internal int Precision
        => Decimals.IfNone(() => Stepped(Low, 1d) - Low is > 0d and var step ? int.Max(0, int.CreateSaturating(Math.Ceiling(-Math.Log10(step)))) : 0);

    internal Seq<double> Stops
        => Step.Map(step => (Step: step, First: Anchor + Math.Ceiling((Low - Anchor) / step - RhinoMath.SqrtEpsilon) * step))
            .Map(row => (row.Step, row.First, Count: Math.Floor((High - row.First) / row.Step + RhinoMath.SqrtEpsilon) + 1d))
            .Filter(static row => row.Count is > 0d and <= int.MaxValue)
            .Map(row => toSeq(Enumerable.Range(0, (int)row.Count)).Map(at => Clamped(row.First + at * row.Step)).Strict())
            .IfNone([]);

    internal bool Bounded => double.IsFinite(High - Low);

    public double Clamped(double value) => double.Clamp(value, Low, High);

    public double Stepped(double value, double steps)
        => Clamped(Step.Match(
            Some: step => value + steps * step,
            None: () => Bounded ? Scale.Value(this, Scale.Fraction(this, value) + steps / Divisions) : value + steps));

    public double Snapped(double value)
        => Clamped(Step.Match(
            Some: step => Anchor + Math.Round((value - Anchor) / step, MidpointRounding.ToEven) * step,
            None: () => Bounded ? Scale.Value(this, Math.Round(Scale.Fraction(this, value) * Divisions, MidpointRounding.ToEven) / Divisions) : value));

    internal double Placed(double value) => Step.IsSome ? Snapped(value) : Clamped(value);

    internal void Applied(NumericUpDownWithUnitParsing field) {
        (field.MinValue, field.MaxValue, field.Suffix) = (Low, High, Conversions.Unset(Suffix.Map(static suffix => $" {suffix}")));
        Step.Iter(step => field.Increment = step);
        Decimals.Iter(decimals => (field.DecimalPlaces, field.MaximumDecimalPlaces) = (decimals, decimals));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ScaledField : NumericUpDownWithUnitParsing {
    internal ScaledField(NumberRange range) {
        Range = range;
        range.Applied(this);
    }

    public NumberRange Range { get; private set; }

    internal IO<Unit> Ranged(NumberRange range)
        => unless(Range == range, IO.lift(() => {
            Range = range;
            range.Applied(this);
        })).As();

    protected override double UpdateValueForStepWheelOrDrag(double current, bool up, int dragDistance = -1)
        => (Keyboard.Modifiers & (Keys.Shift | Application.Instance.CommonModifier)) switch {
            Keys.None when Range.Step.IsSome => base.UpdateValueForStepWheelOrDrag(current, up, dragDistance),
            var modifiers when modifiers.HasFlag(Keys.Shift) => Range.Snapped(Moved(current, up, dragDistance, modifiers)),
            var modifiers => Moved(current, up, dragDistance, modifiers),
        };

    private double Moved(double current, bool up, int dragDistance, Keys modifiers)
        => Range.Stepped(current, (dragDistance < 0 ? 1d : dragDistance) * (up ? 1d : -1d) * (modifiers.HasFlag(Application.Instance.CommonModifier) ? 0.1d : 1d));
}

internal sealed class DocumentUnits : ViewModel;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NumberFields {

    // --- [SCALARS]

    public static IO<(ScaledField Control, Func<Option<double>, IO<Unit>> Show)> Scalar(NumberRange range, Func<Edit<double>, IO<Unit>> edited)
        => from field in use(() => Values.Fielded(new ScaledField(range)))
           from digits in Values.Digits(field)
           from show in Values.Bound(field, Values.Numeric(field), Values.Stepping, None, edited)
           select (Control: field, Show: show);

    // --- [DISTANCES]

    public static IO<Unit> Measured(RhinoDoc doc, Space space, params Seq<NumericUpDownWithUnitParsing> fields)
        => from units in IO.lift(static () => new DocumentUnits())
           from bound in IO.lift(() => {
               fields.Iter(field => {
                   field.DataContext = units;
                   space.Switch((Field: field, Units: units), model: static held => held.Field.UseViewModelUnits(held.Units), page: static held => held.Field.UseViewPageUnits(held.Units));
               });
               units.UnitsDistanceDisplayAndPrecisionFromDoc(doc);
           })
           from followed in Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber)
               .Attach(_ => IO.lift(() => units.UnitsDistanceDisplayAndPrecisionFromDoc(doc)).OnUiThread())
           select unit;
}
