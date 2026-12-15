using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<Bound<AxisRange>> Filter { get; init; }

    internal Option<ColorValue> Threshold(float value) => Ramp.Valued(Axis.Fraction(value));

    internal static DataSeries Series(Option<ColorAxis> color, uint ordinal, Option<ColorValue> fixedColor, Option<double> value)
        => new(ordinal) { Color = fixedColor, Value = value.Map(held => color.Map(axis => (double)axis.Axis.Fraction((float)held)).IfNone(held)) };

    internal static bool Shows(Option<ColorAxis> color, Option<double> value)
        => color.ForAll(axis => value.ForAll(held => axis.Filter.Bind(static filter => filter.Value).ForAll(range => axis.Axis.Contains(range, (float)held))));

    internal static StyleSheet Sheet(Option<ColorAxis> color)
        => color.Map(static axis => new StyleSheet(HashMap((StyleRole.Series, ViewStyle.Empty with { Scale = axis.Ramp })))).IfNone(StyleSheet.Empty);
}
