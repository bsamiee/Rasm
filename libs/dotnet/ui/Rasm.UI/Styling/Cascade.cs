using System.Collections.Concurrent;
using System.Diagnostics.CodeAnalysis;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RoleStyle {

    // --- [DEFAULTS]

    private static readonly ColorValue s_inherited = new ColorValue.Current(Channel.Text);
    private static readonly Shape s_rounded = new Shape.Rounded();

    // --- [CONSTRUCTION]

    internal RoleStyle(SolvedTheme theme, PaneColors colors, StyleSheet sheet, StyleRole role, HashSet<StyleState> stated, Option<RoleStyle> enclosing, Option<Hue> tint) {
        (Solved, Colors, Role, Enclosing) = (theme, colors, role, enclosing);
        Tint = tint || enclosing.Bind(static held => held.Tint);
        States = stated
            .Union(enclosing.Map(static held => held.States.Filter(static state => state.Inherited)).IfNone([]))
            .Union(theme.Host.Choices.Map(static choice => choice.Map(
                moreContrast: StyleState.MoreContrast,
                lessTransparency: StyleState.LessTransparency,
                lessMotion: StyleState.LessMotion,
                withoutColor: StyleState.WithoutColor)))
            .Union(theme.Dark ? HashSet(StyleState.Dark) : HashSet<StyleState>());
        ViewStyle row = role.Lineage.Rev().Choose(sheet.Styles.Find).Fold(ViewStyle.Empty, static (held, over) => held.Combine(over));
        bool under = enclosing.Exists(static held => held.States.Contains(StyleState.Disabled) && !held.Phase.Has(StyleState.Disabled));
        bool dims = !under && States.Contains(StyleState.Disabled) && !row.States.ContainsKey(StyleState.Disabled);
        Opacity = dims ? (float)theme.Theme.Palette.Faint : 1f;
        Phase = Phase.Of(under || dims ? States.Remove(StyleState.Disabled) : States);
        Seq<StyleState> ranked = toSeq(StyleState.Items).Filter(Phase.Has).Strict();
        Seq<ViewStyle> applied = ranked.Choose(row.States.Find).Strict();
        ViewStyle combined = (applied + applied.Bind(outer => ranked.Choose(outer.States.Find))).Fold(row, static (held, over) => held.Combine(over));
        Cascaded = States.Contains(StyleState.LessTransparency)
            ? combined with { Fills = combined.Fills.Map(static fills => fills.Map(Opaque).Strict()), Backdrop = combined.Backdrop.Map(static Styling.Backdrop (_) => new Styling.Backdrop.Solid()) }
            : combined;
        Fills = Cascaded.Fills.IfNone([]);
        Strokes = Cascaded.Strokes.IfNone([]);
        Lengths = toHashMap(toSeq(StyleLength.Items).Map(length => (length, Measured(length))));
        Face = enclosing.Map(static held => held.Face).IfNone(TextFace.Empty).Combine(Cascaded.Face);
        Type = (Cascaded.Type.Map(held => theme[held]) || enclosing.Map(static held => held.Type)).IfNone(() => theme[TypeRole.Body]);
        Solid = Fills.Choose(Painted).Head;
        HalfStroke = Strokes.IsEmpty ? 0f : this[StyleLength.Stroke] / 2f;
        Inputs = PaintInputs.Of((Fills.Map(static fill => fill.Inputs) + Filters.Map(static filter => filter.Inputs)).Add(new(Strokes.Exists(static stroke => stroke.Timed), Pointing: false, [])));
        Overhang = float.Max(HalfStroke, Shadow.Outset(Shadows)) + Filter.Outset(Filters);
    }

    // --- [RESOLVED]

    internal StyleRole Role { get; }
    internal Option<RoleStyle> Enclosing { get; }
    internal HashSet<StyleState> States { get; }
    internal Option<Hue> Tint { get; }
    internal Phase Phase { get; }
    internal ViewStyle Cascaded { get; }
    internal SolvedType Type { get; }
    internal TextFace Face { get; }
    internal Option<TimingCurve> Transition => Cascaded.Transition;
    internal float Opacity { get; }
    internal float Overhang { get; }
    internal float HalfStroke { get; }
    private SolvedTheme Solved { get; }
    private PaneColors Colors { get; }
    private HashMap<StyleLength, float> Lengths { get; }

    // --- [CHANNELS]

    internal Seq<Material> Fills { get; }
    internal Seq<Stroke> Strokes { get; }
    internal ColorValue Text => Cascaded.Text.IfNone(s_inherited);
    internal Seq<Shadow> Shadows => Cascaded.Shadows.IfNone([]);
    internal Seq<Filter> Filters => Cascaded.Filters.IfNone([]);
    internal Shape Shape => Cascaded.Shape.IfNone(s_rounded);
    internal CornerCurve Curve => Cascaded.Curve.IfNone(Solved.Theme.Rounding.Curve);
    internal Option<Backdrop> Backdrop => Cascaded.Backdrop;
    internal Option<ColorValue> Solid { get; }
    internal PaintInputs Inputs { get; }

    // --- [LENGTHS]

    internal float this[StyleLength length] => Lengths[length];

    private float Measured(StyleLength length)
        => (Cascaded.Lengths.Find(length).Map(Scaled)
            || Enclosing.Filter(_ => length.Inherited).Map(held => held[length])
            || (length == StyleLength.Radius ? Some(Cornered()) : None)
            || (length == StyleLength.Extent && Shape.Weighted ? Some(Measured(StyleLength.Icon)) : None)
            || length.Default(Solved.Theme.Metrics).Map(Scaled)).IfNone(0f);

    private float Cornered()
        => Enclosing.Match(
            Some: held => float.Min(float.Max(held[StyleLength.Radius] - held[StyleLength.Inset], 0f), Solved.Theme.Rounding.Most),
            None: () => float.Min(Scaled(new Length.Controls(Solved.Theme.Rounding.Share)) + Measured(StyleLength.Inset), Solved.Theme.Rounding.Most));

    private float Scaled(Length length)
        => Solved[length] * length switch {
            Length.Gaps or Length.Controls when States.Contains(StyleState.Compact) => (float)Solved.Theme.Metrics.Compact,
            Length.Gaps or Length.Controls or Length.Stems or Length.Points => 1f,
        };

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value)
        => (value switch {
            ColorValue.Fixed { Color: var color } => Some(color.Mapped(Solved.Theme.Palette.Gamut)),
            ColorValue.Ground => Some(Colors.Ground.ToSKColorF().WithAlpha((float)Colors.Opacity)),
            ColorValue.Ink { Level: var level } => Some(Colors[level].ToSKColorF()),
            ColorValue.Fill { Tone: var tone } => Some(Colors.Fill(tone.IfNone(Phase.Tone)).ToSKColorF()),
            ColorValue.Hue { Of: var hue } => Some(Colors[Hued(hue)].ToSKColorF()),
            ColorValue.Current current => Channeled(current),
            ColorValue.Data => None,
            ColorValue.Mixed mixed => from start in Color(mixed.From)
                                      from end in Color(mixed.To)
                                      select start.ToUnicolour().Mix(end.ToUnicolour(), mixed.Space, (float)mixed.Amount, mixed.Hue).Mapped(Solved.Theme.Palette.Gamut),
            ColorValue.Contrasting contrasting => Color(contrasting.Over).Bind(over => toSeq(contrasting.Candidates.Choose(Color).OrderByDescending(candidate => candidate.Contrast(over))).Head),
            ColorValue.Relative relative => Color(relative.From).Map(origin => relative.Shifted(origin).Mapped(Solved.Theme.Palette.Gamut)),
        } || value.Fallback.Bind(Color))
            .Map(color => color.WithAlpha(color.Alpha * (float)value.Alpha));

    private Hue Hued(PaletteHue hue)
        => hue.Map(
            accent: Tint.IfNone(new Hue(Solved.Theme.Palette.Accent.Oklch.H)),
            changed: Solved.Theme.Palette.Changed.IfNone(Tint.IfNone(new Hue(Solved.Theme.Palette.Accent.Oklch.H))),
            good: Solved.Theme.Palette.Good,
            warning: Solved.Theme.Palette.Warning,
            failed: Solved.Theme.Palette.Failed);

    private Option<SKColorF> Channeled(ColorValue.Current current) {
        ViewStyle held = current.State.Bind(Cascaded.States.Find).Map(Cascaded.Combine).IfNone(Cascaded);
        return current.Channel.Map(
                fill: held.Fills.IfNone([]).Choose(Painted),
                stroke: held.Strokes.IfNone([]).Map(static stroke => stroke.Color),
                text: held.Text.ToSeq())
            .Filter(static color => color is not ColorValue.Current)
            .Head
            .Bind(Color)
            || (current.Channel.Inherited ? Enclosing.Bind(enclosing => enclosing.Color(current with { State = None })) : None);
    }

    private static Option<ColorValue> Painted(Material fill)
        => fill switch {
            Material.Solid { Color: var color } => Some(color),
            Material.Gradient or Material.Drawn or Material.Hatch or Material.Skin or Material.Noise or Material.Image or Material.Art => None,
        };

    private static Material Opaque(Material fill)
        => fill switch {
            Material.Solid solid => solid with { Color = solid.Color with { Alpha = Fraction.MaxValue } },
            Material.Gradient or Material.Drawn or Material.Hatch or Material.Skin or Material.Noise or Material.Image or Material.Art => fill,
        };
}

internal sealed record Cascade(SolvedTheme Theme, PaneColors Colors, StyleSheet Sheet, RoleStyle Enclosing, SKColorF Background) {
    private readonly ConcurrentDictionary<(StyleRole Role, HashSet<StyleState> States), RoleStyle> _resolved = new();
    private readonly ConcurrentDictionary<(Option<StyleRole> Role, HashSet<StyleState> States, bool Inherits, bool Backs, Option<Hue> Tint), Cascade> _entered = new();

    private Cascade(Cascade original)
        => (Theme, Colors, Sheet, Enclosing, Background, _resolved, _entered) = (original.Theme, original.Colors, original.Sheet, original.Enclosing, original.Background, new(), new());

    public bool Equals([NotNullWhen(true)] Cascade? other)
        => ReferenceEquals(this, other)
            || (other is not null && Background == other.Background && Theme == other.Theme && Colors == other.Colors && Enclosing == other.Enclosing && Sheet == other.Sheet);

    public override int GetHashCode() => HashCode.Combine(Background, Enclosing.Role);

    internal static Cascade Root(SolvedTheme theme, PaneColors colors, Tier tier) {
        StyleSheet sheet = StyleSheet.Base
            .Combine(new StyleSheet(toHashMap(toSeq(Tier.Items).Map(held => (held.Role, new ViewStyle { Lengths = [(StyleLength.Inset, theme[held].Inset)] })))))
            .Combine(theme.Theme.Rules);
        return new(theme, colors, sheet, new RoleStyle(theme, colors, sheet, tier.Role, [], None, None), colors.Ground.ToSKColorF().WithAlpha((float)colors.Opacity));
    }

    internal RoleStyle Resolve(StyleRole role, HashSet<StyleState> states)
        => _resolved.GetOrAdd((role, states), static (key, held) => new RoleStyle(held.Theme, held.Colors, held.Sheet, key.Role, key.States, held.Enclosing, None), this);

    internal Cascade Entered(View node) {
        Cascade sheeted = node.Style.Rules.Styles.IsEmpty ? this : this with { Sheet = Sheet.Combine(node.Style.Rules) };
        return node.Style.Role.IsNone && node.Style.States.IsEmpty && node.Style.Tint.IsNone ? sheeted : sheeted._entered.GetOrAdd(
            (node.Style.Role, node.Style.States, node.InheritsStates, node.AcceptsBackground, node.Style.Tint), static (key, held) => {
                StyleRole role = key.Role.IfNone(held.Enclosing.Role);
                HashSet<StyleState> states = key.Inherits ? key.States.Union(held.Enclosing.States) : key.States;
                RoleStyle style = key.Tint.IsNone ? held.Resolve(role, states) : new RoleStyle(held.Theme, held.Colors, held.Sheet, role, states, held.Enclosing, key.Tint);
                return held with {
                    Sheet = key.Role.Map(_ => style.Cascaded.Within).Filter(static within => !within.IsEmpty).Map(within => held.Sheet.Combine(new StyleSheet(within))).IfNone(held.Sheet),
                    Enclosing = style,
                    Background = key.Role.Filter(_ => key.Backs).Bind(_ => style.Solid).Bind(style.Color)
                        .Map(color => color.ToUnicolour().Over(held.Background.ToUnicolour()).ToSKColorF()).IfNone(held.Background),
                };
            }, sheeted);
    }
}
