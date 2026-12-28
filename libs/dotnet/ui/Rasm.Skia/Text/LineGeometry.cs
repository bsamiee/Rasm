using System.Globalization;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct LineGeometry(float Columns, float LineHeight, float Padding) {
    public static LineGeometry Measure(BuildContext context, TypeRole role, float reservedWidth = 0f, float padding = 0f) {
        SolvedType type = context.Theme.Typed(role);
        string sample = role == TypeRole.Code ? "0" : "0n";
        SKSize advance = context.Theme.Host.Fonts.Layout([sample], type.Face, context.Format.Culture).Size;
        float columns = float.IsFinite(context.Width) && context.Width > 0f && advance.Width > 0f
            ? float.Max(1f, (context.Width - reservedWidth) * sample.Length / advance.Width) : float.PositiveInfinity;
        return new(columns, float.Max(1f, advance.Height), padding);
    }

    public float Height(int units) => float.Max(1f, float.Ceiling(units / Columns)) * LineHeight + Padding;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LineNumbers {
    public static Func<Option<int>, View> Of(int count, CultureInfo culture) {
        View widest = new View.Text(count.ToString(culture)) { Style = ElementStyle.None with { Opacity = Fraction.MinValue } };
        return number => new View.Layers(widest,
            new View.Flex(PhysicalAxis.Horizontal, number.Map(at => (View)new View.Text(at.ToString(culture))).ToSeq()) { Align = UnitPoint.Trailing }.Grown());
    }
}
