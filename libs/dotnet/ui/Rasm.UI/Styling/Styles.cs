using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewStyle : Monoid<ViewStyle> {
    public static ViewStyle Empty { get; } = new();

    public static ViewStyle Unpainted { get; } = new() { Fills = Seq<Material>(), Strokes = Seq<Stroke>() };

    public Option<Seq<Material>> Fills { get; init; }
    public Option<Seq<Stroke>> Strokes { get; init; }
    public Option<ColorValue> Text { get; init; }
    public TextFace Face { get; init; } = TextFace.Empty;
    public Option<Seq<Shadow>> Shadows { get; init; }
    public Option<Seq<Filter>> Filters { get; init; }
    public Option<Seq<ColorValue>> Palette { get; init; }
    public Option<ColorRamp> Scale { get; init; }
    public Option<Shape> Shape { get; init; }
    public HashMap<Interaction, ColorValue> StateLayers { get; init; }
    public Option<SKBlender> Blend { get; init; }
    public Option<TimingCurve> Transition { get; init; }
    public HashMap<StyleState, ViewStyle> States { get; init; }
    public HashMap<StyleRole, ViewStyle> Within { get; init; }
    public HashMap<Metric, float> Metrics { get; init; }

    public ViewStyle Combine(ViewStyle rhs) =>
        new() {
            Fills = rhs.Fills | Fills,
            Strokes = rhs.Strokes | Strokes,
            Text = rhs.Text | Text,
            Face = Face.Combine(rhs.Face),
            Shadows = rhs.Shadows | Shadows,
            Filters = rhs.Filters | Filters,
            Palette = rhs.Palette | Palette,
            Scale = rhs.Scale | Scale,
            Shape = rhs.Shape | Shape,
            StateLayers = StateLayers.Union(rhs.StateLayers, Merge: static (_, _, over) => over),
            Blend = rhs.Blend | Blend,
            Transition = rhs.Transition | Transition,
            States = States.Union(rhs.States, Merge: static (_, under, over) => under.Combine(over)),
            Within = Within.Union(rhs.Within, Merge: static (_, under, over) => under.Combine(over)),
            Metrics = Metrics.Union(rhs.Metrics, Merge: static (_, _, over) => over),
        };
}
