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
        static (range, value) => ((value / 2d) - (range.Low / 2d)) / ((range.High / 2d) - (range.Low / 2d)),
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

public sealed record NumberRange(double Low, double High) {
    private const double Divisions = 100d;

    public Option<double> Step { get; init; }
    public Option<double> Origin { get; init; }
    public Option<double> Rest { get; init; }
    public Option<int> Decimals { get; init; }
    public Option<string> Suffix { get; init; }

    public NumberScale Scale {
        get;
        init => field = Fault.Unless(value != NumberScale.Logarithmic || Low > 0d, RhinoReason.Invalid, (Low, High)).Map(_ => value).ThrowIfFail();
    } = NumberScale.Linear;

    internal double Anchor => Origin.IfNone(Bounded ? Low : 0d);
    internal Option<double> Increment => Step | (Bounded ? Some(Stepped(Low, 1d) - Low) : None);
    private bool Bounded => double.IsFinite(High - Low);

    public double Clamped(double value) => double.Clamp(value, Low, High);

    public double Stepped(double value, double steps)
        => Clamped(Step.Match(
            Some: step => value + (steps * step),
            None: () => Bounded ? Scale.Value(this, Scale.Fraction(this, value) + (steps / Divisions)) : value + steps));

    public double Snapped(double value)
        => Clamped(Step.Match(
            Some: step => Anchor + (Math.Round((value - Anchor) / step, MidpointRounding.ToEven) * step),
            None: () => Bounded ? Scale.Value(this, Math.Round(Scale.Fraction(this, value) * Divisions, MidpointRounding.ToEven) / Divisions) : value));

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
            var modifiers => Range.Stepped(current, (dragDistance < 0 ? 1d : dragDistance) * (up ? 1d : -1d) * (modifiers.HasFlag(Application.Instance.CommonModifier) ? 0.1d : 1d)) switch {
                var stepped => modifiers.HasFlag(Keys.Shift) ? Range.Snapped(stepped) : stepped,
            },
        };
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
