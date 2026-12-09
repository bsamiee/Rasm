using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Typography;
using SkiaSharp;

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
        HashSet<StyleState> states = stated.Union(enclosing.Map(static held => held.States.Filter(static state => state.Inherited)).IfNone([])).Union(theme.States);
        ViewStyle row = sheet.Styles.Find(role).IfNone(ViewStyle.Empty);
        bool dimmed = enclosing.Exists(static held => held.Dimmed) || (states.Contains(StyleState.Disabled)
            && !row.States.ContainsKey(StyleState.Disabled) && !toSeq(Channel.Items).Exists(channel => theme.Chrome.ContainsKey(new Token(role, channel) { State = StyleState.Disabled })));
        HashSet<StyleState> shown = dimmed ? states.Remove(StyleState.Disabled) : states;
        ViewStyle combined = toSeq(StyleState.Items).Filter(shown.Contains).Choose(row.States.Find).Fold(row, static (held, over) => held.Combine(over));
        ViewStyle cascaded = states.Contains(StyleState.ReduceTransparency) ? combined with { Fills = combined.Fills.Map(static fills => fills.Map(static fill => fill.Opaque)) } : combined;
        (Role, Enclosing, States, Shown, Cascaded) = (role, enclosing, states, shown, cascaded);
        float compact = states.Contains(StyleState.Compact) ? 0.8f : 1f;
        HashMap<Metric, float> scaled = s_defaulted.Union(cascaded.Metrics, Merge: static (_, _, over) => over).Map((metric, value) =>
            metric.Inherited && !cascaded.Metrics.ContainsKey(metric) ? enclosing.Map(held => held.Metrics[metric]).IfNone(value * metric.Scale(theme, compact)) : value * metric.Scale(theme, compact));
        Metrics = cascaded.Shape.Exists(static shape => shape is Shape.Icon) && !cascaded.Metrics.ContainsKey(Metric.Extent) ? scaled.SetItem(Metric.Extent, scaled[Metric.Icon]) : scaled;
        Face = enclosing.Map(static held => held.Face).IfNone(TextFace.Empty).Combine(cascaded.Face);
        Transition = cascaded.Transition.IfNone(s_instant);
        Dimmed = dimmed;
        UnderGlass = enclosing.Exists(static held => held.UnderGlass || held.Glass.IsSome);
        Overhang = float.Max(float.Max(HalfStroke, Glass.Map(static _ => Material.Glass.Band(1f)).IfNone(0f)), Shadow.s_outset(Shadows)) + Filter.s_outset(Filters);
    }

    // --- [RESOLVED]

    internal StyleRole Role { get; }
    internal Option<RoleStyle> Enclosing { get; }
    internal HashSet<StyleState> States { get; }
    internal HashSet<StyleState> Shown { get; }
    internal ViewStyle Cascaded { get; }
    internal HashMap<Metric, float> Metrics { get; }
    internal TextFace Face { get; }
    internal TimingCurve Transition { get; }
    internal bool Dimmed { get; }
    internal bool UnderGlass { get; }
    internal float Overhang { get; }

    // --- [CHANNELS]

    internal Seq<Material> Fills => UnderGlass ? Painted.Filter(static fill => fill is not Material.Glass) : Painted;
    internal Seq<Stroke> Strokes => Cascaded.Strokes.IfNone(s_nativeStrokes);
    internal ColorValue Text => Cascaded.Text.IfNone(s_nativeText);
    internal Seq<Shadow> Shadows => Cascaded.Shadows.IfNone([]);
    internal Seq<Filter> Filters => Cascaded.Filters.IfNone([]);
    internal Shape Shape => Cascaded.Shape.IfNone(s_roundedShape);
    internal Option<ColorValue> Solid => Fills.Choose(static fill => fill.BaseColor).Head;

    internal Option<Material.Glass> Glass => Fills.Choose(static fill => fill is Material.Glass glass ? Some(glass) : None).Head;

    internal bool Timed => Fills.Exists(static fill => fill.Timed) || Strokes.Exists(static stroke => stroke.Timed) || Filters.Exists(static filter => filter.Timed);

    internal bool Pointing => Fills.Exists(static fill => fill.Pointing) || Filters.Exists(static filter => filter.Pointing);

    internal float HalfStroke => Strokes.IsEmpty ? 0f : Metrics[Metric.Stroke] / 2f;

    private Seq<Material> Painted => Cascaded.Fills.IfNone(s_nativeFills);
}

internal sealed record Cascade(Theme Theme, StyleSheet Sheet, RoleStyle Enclosing, SKColorF Background) {
    internal static Cascade Root(Theme theme, StyleSheet sheet, StyleRole root) => new(theme, sheet, new RoleStyle(theme, sheet, root, [], None), theme.Background);

    internal RoleStyle Resolve(StyleRole role, HashSet<StyleState> states) => new(Theme, Sheet, role, states, Enclosing);
}
