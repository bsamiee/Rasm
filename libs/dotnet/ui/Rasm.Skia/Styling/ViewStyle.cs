using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextPaint : Monoid<TextPaint> {
    public static TextPaint Empty { get; } = new();

    public Option<ColorValue> Background { get; init; }
    [Description("Shadows of the letters. A spread without an offset is a halo")]
    public Option<Seq<Shadow>> Shadows { get; init; }
    [Description("Draws the letters as their outline alone")]
    public Option<Stroke> Outline { get; init; }
    public HashMap<ushort, ColorValue> Palette { get; init; }

    public TextPaint Combine(TextPaint rhs)
        => new() {
            Background = rhs.Background | Background,
            Shadows = rhs.Shadows | Shadows,
            Outline = rhs.Outline | Outline,
            Palette = Palette.Union(rhs.Palette, static (_, _, over) => over),
        };
}

[SmartEnum]
public sealed partial class StyleState {
    public static readonly StyleState Rest = new() { Tone = true };
    public static readonly StyleState Hovered = new() { Tone = true };
    public static readonly StyleState Pressed = new() { Tone = true };
    public static readonly StyleState Dragged = new() { Tone = true };
    public static readonly StyleState Disabled = new() { Tone = true, Inherited = true };
    public static readonly StyleState Muted = new() { Inherited = true };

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
    public static readonly StyleState Borderless = new() { Inherited = true };
    public static readonly StyleState Compact = new() { Inherited = true };

    public static readonly StyleState Dark = new();
    public static readonly StyleState MoreContrast = new();
    public static readonly StyleState LessTransparency = new();
    public static readonly StyleState LessMotion = new();
    public static readonly StyleState WithoutColor = new();

    [IgnoreMember]
    public bool Tone { get; private init; }

    [IgnoreMember]
    internal bool Inherited { get; private init; }
}

public sealed record Phase(StyleState Tone, HashSet<StyleState> Marks) {
    private static readonly Seq<StyleState> s_ranked = [.. StyleState.Items];
    private static readonly Seq<StyleState> s_tones = s_ranked.Filter(static state => state.Tone).Rev().Strict();

    public static Phase Of(HashSet<StyleState> states)
        => new(s_tones.Find(states.Contains).IfNone(StyleState.Rest), states.Filter(static state => !state.Tone));

    internal Seq<StyleState> Matching => s_ranked.Filter(Has);

    public bool Has(StyleState state) => Tone == state || Marks.Contains(state);

    internal Phase With(StyleState state)
        => state.Tone ? this with { Tone = state } : this with { Marks = Marks.TryAdd(state) };
}

public sealed record ViewStyle : Monoid<ViewStyle> {
    public static ViewStyle Empty { get; } = new();

    public static ViewStyle Unpainted { get; } = new() { Fills = Seq<Paint>(), Strokes = Seq<Stroke>() };

    public static ViewStyle Contrasting(ColorValue fill)
        => new() { Fills = Seq<Paint>(new Paint.Solid(fill)), Text = new ColorValue.Contrasting(fill, [new ColorValue.Ground(), new ColorValue.Ink(Ink.Strong)]) };

    public Option<bool> Clips { get; init; }
    public Option<bool> StacksReversed { get; init; }
    public Option<Seq<Paint>> Fills { get; init; }
    public Option<Seq<Stroke>> Strokes { get; init; }
    public Option<ColorValue> Text { get; init; }
    public Option<TypeRole> Type { get; init; }
    public TextStyle TextStyle { get; init; } = TextStyle.Empty;
    public TextPaint TextPaint { get; init; } = TextPaint.Empty;
    public Option<Seq<Shadow>> Shadows { get; init; }
    public Option<Seq<FilterEffect>> Filters { get; init; }
    public Option<Seq<ColorValue>> Palette { get; init; }
    public Option<ColorRamp> Scale { get; init; }
    public Option<Shape> Shape { get; init; }
    public Option<CornerCurve> Curve { get; init; }
    public Option<Backdrop> Backdrop { get; init; }
    public Option<SKBlender> Blend { get; init; }
    public Option<TimingCurve> Transition { get; init; }
    public Option<float> Turn { get; init; }
    public Option<Fraction> Opacity { get; init; }
    public Option<Factor> Aspect { get; init; }
    public HashMap<LengthProperty, StyleLength> Lengths { get; init; }
    public HashMap<StyleState, ViewStyle> States { get; init; }
    public HashMap<StyleRole, ViewStyle> Within { get; init; }

    internal (ViewStyle Style, HashSet<StyleState> Matched) For(Phase phase) {
        Seq<StyleState> matching = phase.Matching.Strict();
        return States.IsEmpty || matching.IsEmpty ? (this, []) : SuperEnumerable.TraverseBreadthFirst(
            (Row: this, State: Option<StyleState>.None),
            branch => matching.Choose(state => branch.Row.States.Find(state).Map(row => (Row: row, State: Some(state)))).AsEnumerable())
            .Aggregate((Style: Empty, Matched: HashSet<StyleState>()), static (result, branch) =>
                (result.Style.Combine(branch.Row), branch.State.Fold(result.Matched, static (marks, state) => marks.TryAdd(state))));
    }

    public ViewStyle Combine(ViewStyle rhs)
        => ReferenceEquals(rhs, Empty) ? this
            : ReferenceEquals(this, Empty) ? rhs
            : new() {
                Clips = rhs.Clips | Clips,
                StacksReversed = rhs.StacksReversed | StacksReversed,
                Fills = rhs.Fills | Fills,
                Strokes = rhs.Strokes | Strokes,
                Text = rhs.Text | Text,
                Type = rhs.Type | Type,
                TextStyle = TextStyle.Combine(rhs.TextStyle),
                TextPaint = TextPaint.Combine(rhs.TextPaint),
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
public sealed partial class LengthProperty {
    public static readonly LengthProperty Extent = new(inherited: false, @default: None);
    public static readonly LengthProperty Measure = new(inherited: false, @default: None);
    public static readonly LengthProperty Reach = new(inherited: false, @default: None);
    public static readonly LengthProperty Inset = new(inherited: false, @default: None);
    public static readonly LengthProperty Gap = new(inherited: false, @default: None);
    public static readonly LengthProperty Radius = new(inherited: false, @default: None);
    public static readonly LengthProperty Stroke = new(inherited: false, @default: new StyleLength { Stems = 1f });
    public static readonly LengthProperty Icon = new(inherited: true, @default: new StyleLength { Icons = 1f });
    public static readonly LengthProperty Spacing = new(inherited: false, @default: new StyleLength { Controls = 4f / 3f });
    public static readonly LengthProperty Slop = new(inherited: false, @default: new StyleLength { Gaps = [(Styling.Gap.Row, 1f)] });
    public static readonly LengthProperty EdgeFade = new(inherited: false, @default: None);

    internal bool Inherited { get; }

    public Option<StyleLength> Default { get; }
}

[SmartEnum]
public sealed partial class ContextColor {
    public static readonly ContextColor Fill = new(static style => style.Fills.IfNone([]).Choose(static fill => fill.Plain));
    public static readonly ContextColor Stroke = new(static style => style.Strokes.IfNone([]).Choose(static stroke => stroke.Paint.Plain));
    public static readonly ContextColor Text = new(static style => style.Text.ToSeq());

    [UseDelegateFromConstructor]
    internal partial Seq<ColorValue> Colors(ViewStyle style);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BoundStates {
    private static readonly View s_blank = new View.Layers { Style = new(StyleRole.Checkmark) { States = [StyleState.Mixed] } };

    extension(Bound) {
        public static View Blank => s_blank;
    }

    extension(Bound bound) {
        public HashSet<StyleState> States
            => toHashSet(Seq((Holds: bound.Changed, State: StyleState.Changed), (Holds: bound.Mixed, State: StyleState.Mixed), (Holds: bound.Refused.IsSome, State: StyleState.Refused))
                .Filter(static mark => mark.Holds)
                .Map(static mark => mark.State));
    }
}
