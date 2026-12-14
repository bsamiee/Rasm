using System.Diagnostics.CodeAnalysis;
using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RoleStyle {

    // --- [DEFAULTS]

    private static readonly HashMap<Metric, float> s_defaulted = toHashMap(Metric.Items.Select(static metric => (metric, metric.Default)));
    private static readonly Seq<Material> s_nativeFills = [new Material.Solid(new ColorValue.Current(Channel.Fill))];
    private static readonly Seq<Stroke> s_nativeStrokes = [new Stroke(new ColorValue.Current(Channel.Stroke))];
    private static readonly ColorValue s_nativeText = new ColorValue.Current(Channel.Text);
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();
    private static readonly Shape s_roundedShape = new Shape.Rounded();

    // --- [CONSTRUCTION]

    internal RoleStyle(Theme theme, StyleSheet sheet, StyleRole role, HashSet<StyleState> stated, Option<RoleStyle> enclosing) {
        (Role, Enclosing) = (role, enclosing);
        States = stated.Union(enclosing.Map(static held => held.States.Filter(static state => state.Inherited)).IfNone([])).Union(theme.States);
        ViewStyle row = sheet.Styles.Find(role).IfNone(ViewStyle.Empty);
        bool dims = enclosing.ForAll(static held => !held.Dimmed) && States.Contains(StyleState.Disabled)
            && !row.States.ContainsKey(StyleState.Disabled) && !toSeq(Channel.Items).Exists(channel => theme.Chrome.ContainsKey(new Token(role, channel) { State = StyleState.Disabled }));
        Dimmed = dims || enclosing.Exists(static held => held.Dimmed);
        Opacity = dims ? (theme.DisabledOpacity(static color => color.RgbLinear.Triplet), theme.DisabledOpacity(static color => color.Rgb.Triplet)) : (1f, 1f);
        Shown = Dimmed ? States.Remove(StyleState.Disabled) : States;
        Seq<StyleState> ranked = toSeq(StyleState.Items).Filter(Shown.Contains).Strict();
        Precedence = ranked.Rev().Map(static state => Some(state)).Add(None).Strict();
        ViewStyle combined = ranked.Choose(row.States.Find).Fold(row, static (held, over) => held.Combine(over));
        Cascaded = States.Contains(StyleState.ReduceTransparency) ? combined with { Fills = combined.Fills.Map(static fills => fills.Map(static fill => fill.Opaque).Strict()) } : combined;
        float compact = States.Contains(StyleState.Compact) ? 0.8f : 1f;
        HashMap<Metric, float> scaled = s_defaulted.Union(Cascaded.Metrics, Merge: static (_, _, over) => over).Map((metric, value) =>
            enclosing.Filter(_ => metric.Inherited && !Cascaded.Metrics.ContainsKey(metric)).Map(held => held.Metrics[metric]).IfNone(() => value * metric.Scale(theme, compact)));
        Shape = Cascaded.Shape.IfNone(s_roundedShape);
        Metrics = Shape is Shape.Icon && !Cascaded.Metrics.ContainsKey(Metric.Extent) ? scaled.SetItem(Metric.Extent, scaled[Metric.Icon]) : scaled;
        Face = enclosing.Map(static held => held.Face).IfNone(TextFace.Empty).Combine(Cascaded.Face);
        Transition = Cascaded.Transition.IfNone(s_instant);
        UnderGlass = enclosing.Exists(static held => held.UnderGlass || held.Glass.IsSome);
        Fills = Cascaded.Fills.IfNone(s_nativeFills).Filter(fill => !UnderGlass || fill is not Material.Glass).Strict();
        Glass = Fills.Choose(static fill => fill.SwitchPartially(@default: static _ => None, glass: static glass => Some(glass))).Head;
        Solid = Fills.Choose(static fill => fill.BaseColor).Head;
        Strokes = Cascaded.Strokes.IfNone(s_nativeStrokes);
        HalfStroke = Strokes.IsEmpty ? 0f : Metrics[Metric.Stroke] / 2f;
        Shadows = Cascaded.Shadows.IfNone([]);
        Filters = Cascaded.Filters.IfNone([]);
        Timed = Fills.Exists(static fill => fill.Timed) || Strokes.Exists(static stroke => stroke.Timed) || Filters.Exists(static filter => filter.Timed);
        Pointing = Fills.Exists(static fill => fill.Pointing) || Filters.Exists(static filter => filter.Pointing);
        Overhang = float.Max(float.Max(HalfStroke, Glass.Map(static _ => Material.Glass.Band(1f)).IfNone(0f)), Shadow.Outset(Shadows)) + Filter.Outset(Filters);
    }

    // --- [RESOLVED]

    internal StyleRole Role { get; }
    internal Option<RoleStyle> Enclosing { get; }
    internal HashSet<StyleState> States { get; }
    internal HashSet<StyleState> Shown { get; }
    internal Seq<Option<StyleState>> Precedence { get; }
    internal ViewStyle Cascaded { get; }
    internal HashMap<Metric, float> Metrics { get; }
    internal TextFace Face { get; }
    internal TimingCurve Transition { get; }
    internal bool Dimmed { get; }
    internal (float Linear, float Encoded) Opacity { get; }
    internal float Overhang { get; }
    private bool UnderGlass { get; }

    // --- [CHANNELS]

    internal Seq<Material> Fills { get; }
    internal Seq<Stroke> Strokes { get; }
    internal ColorValue Text => Cascaded.Text.IfNone(s_nativeText);
    internal Seq<Shadow> Shadows { get; }
    internal Seq<Filter> Filters { get; }
    internal Shape Shape { get; }
    internal Option<ColorValue> Solid { get; }
    internal Option<Material.Glass> Glass { get; }
    internal bool Timed { get; }
    internal bool Pointing { get; }
    internal float HalfStroke { get; }
}

internal sealed record Cascade(Theme Theme, StyleSheet Sheet, RoleStyle Enclosing, SKColorF Background) {
    private readonly Memoized _memo = new();

    private Cascade(Cascade original) => (Theme, Sheet, Enclosing, Background, _memo) = (original.Theme, original.Sheet, original.Enclosing, original.Background, new Memoized());

    public bool Equals([NotNullWhen(true)] Cascade? other)
        => ReferenceEquals(this, other) || (other is not null && Background == other.Background && Theme == other.Theme && Enclosing == other.Enclosing && Sheet == other.Sheet);

    public override int GetHashCode() => HashCode.Combine(Background, Enclosing.Role);

    internal static Cascade Root(Theme theme, StyleSheet sheet, StyleRole root) => new(theme, sheet, new RoleStyle(theme, sheet, root, [], None), theme.Background);

    internal RoleStyle Resolve(StyleRole role, HashSet<StyleState> states) => _memo.Resolved.FindOrAdd((role, states), () => new RoleStyle(Theme, Sheet, role, states, Enclosing));

    internal Cascade Entered(View node)
        => (node.Sheet.Styles.IsEmpty, node.Role.IsNone && node.States.IsEmpty) switch {
            (true, true) => this,
            (false, true) => this with { Sheet = Sheet.Combine(node.Sheet) },
            (true, false) => _memo.Entered.FindOrAdd((node.Role, node.States, node.Inherits, node.AcceptsBackground), () => Under(node)),
            (false, false) => (this with { Sheet = Sheet.Combine(node.Sheet) }).Under(node),
        };

    private Cascade Under(View node) {
        RoleStyle style = Resolve(node.Role.IfNone(Enclosing.Role), node.Role.IsNone || node.Inherits ? node.States.Union(Enclosing.States) : node.States);
        return node.Role.Match(
            Some: _ => this with {
                Sheet = style.Cascaded.Within.IsEmpty ? Sheet : Sheet.Combine(new StyleSheet(style.Cascaded.Within)),
                Enclosing = style,
                Background = style.Solid.Filter(_ => node.AcceptsBackground).Bind(value => Theme.Color(value, style))
                    .Map(color => color.Alpha < 1f ? color.ToUnicolour().Blend(Background.ToUnicolour(), BlendMode.Normal).ToSKColorF() : color).IfNone(Background),
            },
            None: () => this with { Enclosing = style });
    }

    private sealed class Memoized {
        internal AtomHashMap<(StyleRole Role, HashSet<StyleState> States), RoleStyle> Resolved { get; } = AtomHashMap<(StyleRole Role, HashSet<StyleState> States), RoleStyle>();
        internal AtomHashMap<(Option<StyleRole> Role, HashSet<StyleState> States, bool Inherits, bool Backs), Cascade> Entered { get; } = AtomHashMap<(Option<StyleRole> Role, HashSet<StyleState> States, bool Inherits, bool Backs), Cascade>();
    }
}
