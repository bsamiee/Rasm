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
        static (range, value) => (value - range.Low) / (range.High - range.Low),
        static (range, fraction) => range.Low + (fraction * (range.High - range.Low)));

    public static readonly NumberScale Logarithmic = new(
        static (range, value) => Math.Log(value / range.Low) / Math.Log(range.High / range.Low),
        static (range, fraction) => range.Low * Math.Pow(range.High / range.Low, fraction));

    [UseDelegateFromConstructor]
    public partial double Fraction(NumberRange range, double value);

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
    public NumberScale Scale { get; init; } = NumberScale.Linear;

    public double Clamped(double value) => double.Clamp(value, Low, High);

    public double Stepped(double value, double steps)
        => Clamped(Step.Match(
            Some: step => value + (steps * step),
            None: () => Scale.Value(this, Scale.Fraction(this, value) + (steps / Divisions))));

    public double Snapped(double value)
        => Clamped(Step.Match(
            Some: step => Origin.IfNone(Low) switch {
                var origin => origin + (Math.Round((value - origin) / step, MidpointRounding.ToEven) * step),
            },
            None: () => Scale.Value(this, Math.Round(Scale.Fraction(this, value) * Divisions, MidpointRounding.ToEven) / Divisions)));

    internal void Applied(NumericUpDownWithUnitParsing field) {
        (field.MinValue, field.MaxValue, field.Suffix) = (Low, High, Conversions.Unset(Suffix.Map(static suffix => $" {suffix}")));
        Step.Iter(step => field.Increment = step);
        Decimals.Iter(decimals => (field.DecimalPlaces, field.MaximumDecimalPlaces) = (decimals, decimals));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ScaledField : NumericUpDownWithUnitParsing {
    private readonly NumberRange _range;

    internal ScaledField(NumberRange range) {
        _range = range;
        range.Applied(this);
    }

    protected override double UpdateValueForStepWheelOrDrag(double current, bool up, int dragDistance = -1)
        => (Keyboard.Modifiers & (Keys.Shift | Application.Instance.CommonModifier)) switch {
            Keys.None when _range.Step.IsSome => base.UpdateValueForStepWheelOrDrag(current, up, dragDistance),
            var modifiers => _range.Stepped(current, (dragDistance < 0 ? 1d : dragDistance) * (up ? 1d : -1d) * (modifiers.HasFlag(Application.Instance.CommonModifier) ? 0.1d : 1d)) switch {
                var stepped => modifiers.HasFlag(Keys.Shift) ? _range.Snapped(stepped) : stepped,
            },
        };
}

internal sealed class DocumentUnits : ViewModel;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NumberFields {

    // --- [SCALARS]

    public static IO<(NumericUpDownWithUnitParsing Control, Func<Option<double>, IO<Unit>> Show)> Scalar(NumberRange range, Func<Edit<double>, IO<Unit>> edited)
        => from field in use(() => Values.Fielded(new ScaledField(range)))
           from digits in Values.Digits(field)
           from show in Values.Bound(field, Values.Numeric(field), Values.Stepping, None, None, edited)
           select (Control: (NumericUpDownWithUnitParsing)field, Show: show);

    // --- [DISTANCES]

    public static IO<Unit> Measured(NumericUpDownWithUnitParsing field, RhinoDoc doc, Space space)
        => from units in IO.lift(static () => new DocumentUnits())
           from bound in IO.lift(() => {
               field.DataContext = units;
               space.Switch((Field: field, Units: units), model: static held => held.Field.UseViewModelUnits(held.Units), page: static held => held.Field.UseViewPageUnits(held.Units));
               units.UnitsDistanceDisplayAndPrecisionFromDoc(doc);
           })
           from followed in Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber)
               .Attach(_ => IO.lift(() => units.UnitsDistanceDisplayAndPrecisionFromDoc(doc)).OnUiThread())
           select unit;
}
