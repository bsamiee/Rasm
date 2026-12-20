using System.Diagnostics.CodeAnalysis;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Styling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StyleState {
    public static readonly StyleState Rest = new();
    public static readonly StyleState Hovered = new();
    public static readonly StyleState Pressed = new();
    public static readonly StyleState Dragged = new();
    public static readonly StyleState Disabled = new();
    public static readonly StyleState Muted = new();

    public static readonly StyleState Chosen = new();
    public static readonly StyleState Changed = new();
    public static readonly StyleState Mixed = new();
    public static readonly StyleState Busy = new();
    public static readonly StyleState Refused = new();
    public static readonly StyleState Focused = new();
    public static readonly StyleState FocusWithin = new();
    public static readonly StyleState HoverWithin = new();
    public static readonly StyleState Inactive = new();

    public static readonly StyleState Highlighted = new();
    public static readonly StyleState Primary = new();
    public static readonly StyleState Destructive = new();
    public static readonly StyleState Pending = new();
    public static readonly StyleState Descending = new();
    public static readonly StyleState Good = new();
    public static readonly StyleState Warning = new();
    public static readonly StyleState Borderless = new();
    public static readonly StyleState Compact = new();

    public static readonly StyleState Dark = new();
    public static readonly StyleState MoreContrast = new();
    public static readonly StyleState LessTransparency = new();
    public static readonly StyleState LessMotion = new();
    public static readonly StyleState WithoutColor = new();

    public bool Tone => this == Rest || this == Hovered || this == Pressed || this == Dragged || this == Disabled;
    internal bool Inherited => this == Disabled || this == Muted || this == Borderless || this == Compact;
}

public sealed record Phase(StyleState Tone, HashSet<StyleState> Marks) {
    public static Phase Of(HashSet<StyleState> states)
        => new(toSeq(StyleState.Items).Filter(state => state.Tone && states.Contains(state)).Last.IfNone(StyleState.Rest), states.Filter(static state => !state.Tone));

    public bool Has(StyleState state) => Tone == state || Marks.Contains(state);
}

public enum Clipping { None, Content }

public enum StackingOrder { Forward, Reverse }

public sealed record ViewStyle : Monoid<ViewStyle> {
    public static ViewStyle Empty { get; } = new();

    public static ViewStyle Unpainted { get; } = new() { Fills = Seq<Material>(), Strokes = Seq<Stroke>() };

    [SetsRequiredMembers]
    public ViewStyle() { }

    private ViewStyle(Unit _) { }

    public required Option<Clipping> Clip { get; init; }
    public required Option<StackingOrder> Order { get; init; }
    public required Option<Seq<Material>> Fills { get; init; }
    public required Option<Seq<Stroke>> Strokes { get; init; }
    public required Option<ColorValue> Text { get; init; }
    public required Option<TypeRole> Type { get; init; }
    public required TextFace Face { get; init; } = TextFace.Empty;
    public required Option<Seq<Shadow>> Shadows { get; init; }
    public required Option<Seq<Filter>> Filters { get; init; }
    public required Option<Seq<ColorValue>> Palette { get; init; }
    public required Option<ColorRamp> Scale { get; init; }
    public required Option<Shape> Shape { get; init; }
    public required Option<CornerCurve> Curve { get; init; }
    public required Option<Backdrop> Backdrop { get; init; }
    public required Option<SKBlender> Blend { get; init; }
    public required Option<TimingCurve> Transition { get; init; }
    public required Option<float> Turn { get; init; }
    public required Option<Fraction> Opacity { get; init; }
    public required Option<Factor> Aspect { get; init; }
    public required HashMap<StyleLength, Metric> Lengths { get; init; }
    public required HashMap<StyleState, ViewStyle> States { get; init; }
    public required HashMap<StyleRole, ViewStyle> Within { get; init; }

    public ViewStyle Combine(ViewStyle rhs)
        => new(unit) {
            Clip = rhs.Clip | Clip,
            Order = rhs.Order | Order,
            Fills = rhs.Fills | Fills,
            Strokes = rhs.Strokes | Strokes,
            Text = rhs.Text | Text,
            Type = rhs.Type | Type,
            Face = Face.Combine(rhs.Face),
            Shadows = rhs.Shadows | Shadows,
            Filters = rhs.Filters | Filters,
            Palette = rhs.Palette | Palette,
            Scale = rhs.Scale | Scale,
            Shape = rhs.Shape | Shape,
            Curve = rhs.Curve | Curve,
            Backdrop = rhs.Backdrop | Backdrop,
            Blend = rhs.Blend | Blend,
            Transition = rhs.Transition | Transition,
            Turn = rhs.Turn | Turn,
            Opacity = rhs.Opacity | Opacity,
            Aspect = rhs.Aspect | Aspect,
            Lengths = Lengths.Union(rhs.Lengths, Merge: static (_, _, over) => over),
            States = States.Union(rhs.States, Merge: static (_, under, over) => under.Combine(over)),
            Within = Within.Union(rhs.Within, Merge: static (_, under, over) => under.Combine(over)),
        };
}

[SmartEnum]
public sealed partial class StyleLength {
    public static readonly StyleLength Extent = new(inherited: false, @default: None);
    public static readonly StyleLength Measure = new(inherited: false, @default: None);
    public static readonly StyleLength Reach = new(inherited: false, @default: None);
    public static readonly StyleLength Inset = new(inherited: false, @default: None);
    public static readonly StyleLength Gap = new(inherited: false, @default: None);
    public static readonly StyleLength Radius = new(inherited: false, @default: None);
    public static readonly StyleLength Stroke = new(inherited: false, @default: new Metric.Stems(1f));
    public static readonly StyleLength Icon = new(inherited: true, @default: new Metric.Icons(1f));
    public static readonly StyleLength Spacing = new(inherited: false, @default: new Metric.Controls(4f / 3f));
    public static readonly StyleLength Slop = new(inherited: false, @default: new Metric.Gaps(Styling.Gap.Row));
    public static readonly StyleLength EdgeFade = new(inherited: false, @default: None);

    internal bool Inherited { get; }

    public Option<Metric> Default { get; }
}

[SmartEnum]
public sealed partial class Channel {
    public static readonly Channel Fill = new();
    public static readonly Channel Stroke = new();
    public static readonly Channel Text = new();

    internal bool Inherited => this == Text;
}
