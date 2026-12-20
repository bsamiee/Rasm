using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Skia.Styling;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RoleStyle {

    // --- [DEFAULTS]

    private static readonly ColorValue s_inherited = new ColorValue.Current(Channel.Text);
    private static readonly Shape s_rounded = new Shape.Rounded();
    private static readonly ConditionalWeakTable<RoleStyle, FastConcurrentLru<(ColorValue Ink, Option<ColorValue> Data), Option<SKColorF>>> s_inks = [];

    // --- [CONSTRUCTION]

    internal RoleStyle(SolvedTheme theme, PaneColors colors, StyleSheet sheet, StyleRole role, HashSet<StyleState> stated, Option<RoleStyle> enclosing, Option<Angle> tint,
        Option<MotionLevel> motion, Option<TypeRole> type) {
        (Solved, Colors, Role, Enclosing) = (theme, colors, role, enclosing);
        Accent = (tint || enclosing.Map(static held => held.Accent)).IfNone(() => Angle.FromDegrees(theme.Theme.Palette.Accent.Oklch.H));
        MotionLevel inherited = enclosing.Map(static over => over.Motion).IfNone(theme.Motion);
        Motion = motion.Map(level => level.Lower(inherited)).IfNone(inherited);
        States = stated
            .Union(enclosing.Map(static held => held.States.Filter(static state => state.Inherited)).IfNone([]))
            .Union(theme.Host.Choices.Map(static choice => choice.Map(
                moreContrast: StyleState.MoreContrast,
                lessTransparency: StyleState.LessTransparency,
                lessMotion: StyleState.LessMotion,
                withoutColor: StyleState.WithoutColor)))
            .Union(colors.Dark ? HashSet(StyleState.Dark) : HashSet<StyleState>())
            .Union(Motion == MotionLevel.Full ? HashSet<StyleState>() : HashSet(StyleState.LessMotion));
        ViewStyle row = Monoid.combine(role.Lineage.Rev().Choose(sheet.Styles.Find));
        bool under = enclosing.Exists(static held => held.Faded);
        HashSet<StyleState> fading = toHashSet(Seq(StyleState.Disabled, StyleState.Muted).Filter(state => States.Contains(state)
            && (state != StyleState.Muted || !States.Contains(StyleState.MoreContrast)) && (under || !row.States.ContainsKey(state))));
        bool dims = !under && !fading.IsEmpty;
        Faded = under || dims;
        Phase = Phase.Of(States);
        Shown = Phase.Of(States.Except(fading));
        Seq<StyleState> ranked = toSeq(StyleState.Items).Filter(Shown.Has).Strict();
        ViewStyle combined = Monoid.combine(toSeq(SuperEnumerable.TraverseBreadthFirst(row, style => ranked.Choose(style.States.Find).AsEnumerable())));
        Cascaded = States.Contains(StyleState.LessTransparency)
            ? combined with { Backdrop = combined.Backdrop.Map(static Backdrop (_) => new Backdrop.Solid()) }
            : combined;
        Opacity = (dims ? (float)theme.Theme.Palette.Faint : 1f) * (float)Cascaded.Opacity.IfNone(Fraction.MaxValue);
        Fills = Cascaded.Fills.IfNone([]).Map(fill => fill switch {
            Material.Solid { Color: ColorValue.Fixed fixedColor } when States.Contains(StyleState.LessTransparency)
                && (float)fixedColor.Alpha > 0f && fixedColor.Color.Alpha.A > 0d
                => new Material.Solid(fixedColor with { Alpha = Fraction.MaxValue, Color = fixedColor.Color.WithAlpha(1d) }),
            _ => fill,
        }).Strict();
        Strokes = Cascaded.Strokes.IfNone([]);
        Lengths = toHashMap(toSeq(StyleLength.Items).Map(length => (length, Measured(length))));
        Face = enclosing.Map(static held => held.Face).IfNone(TextFace.Empty).Combine(Cascaded.Face);
        Type = ((type || Cascaded.Type).Map(theme.Typed) || enclosing.Map(static held => held.Type)).IfNone(() => theme.Typed(TypeRole.Body));
        Solid = Fills.Choose(Painted).Head;
        HalfStroke = Strokes.IsEmpty ? 0f : this[StyleLength.Stroke] / 2f;
        FilterInputs = PaintInputs.Of(Filters.Map(static filter => filter.Inputs));
        BackdropInputs = PaintInputs.Of(Backdrop.Map(static held => held.Effects).IfNone([]).Map(static filter => filter.Inputs));
        Inputs = PaintInputs.Of(Fills.Map(static fill => fill.Inputs)
            + [FilterInputs, BackdropInputs, new(Strokes.Exists(static stroke => stroke.Timed), Pointing: false, [])]);
        Overhang = float.Max(HalfStroke, Shadow.Outset(Shadows));
    }

    // --- [RESOLVED]

    internal StyleRole Role { get; }
    internal Option<RoleStyle> Enclosing { get; }
    internal HashSet<StyleState> States { get; }
    internal Phase Phase { get; }
    internal ViewStyle Cascaded { get; }
    internal SolvedType Type { get; }
    internal TextFace Face { get; }
    internal Option<TimingCurve> Transition => (Cascaded.Transition || Solved.Timing.For(Role)).Filter(_ => Motion != MotionLevel.None)
        .Map(curve => Motion == MotionLevel.Full || !curve.Animates ? curve : Solved.Timing.Fade);
    internal TimingCurve StateTransition(TimingCurve fallback) => Transition.IfNone(() => Motion == MotionLevel.None ? new TimingCurve.Instant() : fallback);
    internal MotionLevel Motion { get; }
    internal float Opacity { get; }
    internal float Overhang { get; }
    internal float HalfStroke { get; }
    private bool Faded { get; }
    private Phase Shown { get; }
    private SolvedTheme Solved { get; }
    private PaneColors Colors { get; }
    private Angle Accent { get; }
    private HashMap<StyleLength, Option<float>> Lengths { get; }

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
    internal PaintInputs FilterInputs { get; }
    internal PaintInputs BackdropInputs { get; }

    // --- [LENGTHS]

    internal float this[StyleLength length] => Lengths[length].IfNone(0f);

    internal Option<float> Resolved(StyleLength length) => Lengths[length];

    private Option<float> Measured(StyleLength length)
        => Cascaded.Lengths.Find(length).Map(Scaled)
            || Enclosing.Filter(_ => length.Inherited).Map(held => held[length])
            || (length == StyleLength.Extent && Shape.Weighted ? Measured(StyleLength.Icon) : None)
            || length.Default.Map(Scaled);

    private float Scaled(Metric length)
        => Solved.Points(length) * (length, States.Contains(StyleState.Compact)) switch {
            (Metric.Gaps or Metric.Controls or Metric.Icons, true) => (float)Solved.Theme.Metrics.Compact,
            (Metric.Gaps or Metric.Controls or Metric.Icons or Metric.Stems or Metric.Points, _) => 1f,
        };

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value) => Color(value, None);

    internal Option<SKColorF> Color(ColorValue value, Option<ColorValue> data)
        => s_inks.GetValue(this, static _ => new FastConcurrentLru<(ColorValue, Option<ColorValue>), Option<SKColorF>>(capacity: 64))
            .GetOrAdd((value, data), static (input, style) => style.Color(input.Ink, input.Data, []), this);

    private Option<SKColorF> Color(ColorValue value, Option<ColorValue> data, Seq<ColorValue> path)
        => path.Exists(held => ReferenceEquals(held, value)) ? None : ResolvedColor(value, data, value.Cons(path));

    private Option<SKColorF> ResolvedColor(ColorValue value, Option<ColorValue> data, Seq<ColorValue> path)
        => (value switch {
            ColorValue.Fixed { Color: var color } => Some(color.Mapped(Solved.Theme.Palette.Gamut)),
            ColorValue.Ground => Some(Colors.Ground.ToSKColorF().WithAlpha((float)Colors.Opacity)),
            ColorValue.Ink { Level: var level } => Some(Colors.Inked(level).ToSKColorF()),
            ColorValue.Fill { Tone: var tone } => Some(Colors.Fill(tone.IfNone(Shown.Tone)).ToSKColorF()),
            ColorValue.Hue hue => Some(hue.Of.Resolved(Colors, Solved.Theme.Palette, Accent).ToSKColorF()),
            ColorValue.Current current => CurrentColor(current.Channel, current.State, data, path),
            ColorValue.Data => data.Bind(color => Color(color, None, path)),
            ColorValue.Mixed mixed => from start in Color(mixed.From, data, path)
                                      from end in Color(mixed.To, data, path)
                                      select start.ToUnicolour().Mix(end.ToUnicolour(), mixed.Space, (float)mixed.Amount, mixed.Turn).Mapped(Solved.Theme.Palette.Gamut),
            ColorValue.Contrasting contrasting
                => Color(contrasting.Over, data, path).Bind(over => toSeq(contrasting.Candidates.Choose(candidate => Color(candidate, data, path))
                    .MaxItemsBy(candidate => candidate.Contrast(over))).Head),
            ColorValue.Relative relative => Color(relative.From, data, path).Map(origin => relative.Shifted(origin.ToUnicolour()).Mapped(Solved.Theme.Palette.Gamut)),
        } || value.Fallback.Bind(fallback => Color(fallback, data, path))
            || (value is ColorValue.Current { Channel: var channel } && channel == Channel.Text ? Some(Colors.Inked(Type.Ink).ToSKColorF()) : None))
            .Map(color => color.WithAlpha(color.Alpha * (float)value.Alpha));

    private Option<SKColorF> CurrentColor(Channel channel, Option<StyleState> state, Option<ColorValue> data, Seq<ColorValue> path)
        => channel.Switch(state.Bind(Cascaded.States.Find).Map(Cascaded.Combine).IfNone(Cascaded),
                fill: static held => held.Fills.IfNone([]).Choose(Painted),
                stroke: static held => held.Strokes.IfNone([]).Map(static stroke => stroke.Color),
                text: static held => held.Text.ToSeq())
            .Choose(candidate => Color(candidate, data, path)).Head
            || Enclosing.Filter(_ => channel.Inherited).Bind(enclosing => enclosing.CurrentColor(channel, None, data, []));

    private static Option<ColorValue> Painted(Material fill)
        => fill switch {
            Material.Solid { Color: var color } => Some(color),
            Material.Gradient or Material.Drawn or Material.Hatch or Material.Skin or Material.Noise or Material.Image or Material.Art => None,
        };
}

internal sealed record Cascade(SolvedTheme Theme, PaneColors Colors, StyleSheet Sheet, RoleStyle Enclosing, SKColorF Background) {
    private const int CacheCapacity = 512;

    private readonly FastConcurrentLru<(StyleRole Role, HashSet<StyleState> States, Option<Angle> Tint, Option<MotionLevel> Motion, Option<TypeRole> Type),
        RoleStyle> _resolved = new(CacheCapacity);
    private readonly FastConcurrentLru<(Option<StyleRole> Role, HashSet<StyleState> States, bool Inherits, bool Backs, Option<Angle> Tint, Option<MotionLevel> Motion,
        Option<TypeRole> Type), Cascade> _entered = new(CacheCapacity);

    private Cascade(Cascade original)
        => (Theme, Colors, Sheet, Enclosing, Background, _resolved, _entered)
            = (original.Theme, original.Colors, original.Sheet, original.Enclosing, original.Background, new(CacheCapacity), new(CacheCapacity));

    public bool Equals([NotNullWhen(true)] Cascade? other)
        => ReferenceEquals(this, other)
            || (other is not null && Background == other.Background && Theme == other.Theme && Colors == other.Colors && Enclosing == other.Enclosing && Sheet == other.Sheet);

    public override int GetHashCode() => HashCode.Combine(Background, Enclosing.Role, Theme.Host.Format.Culture, Theme.Host.Choices.Count, Theme.Motion, Colors.Ground);

    internal static Cascade Root(SolvedTheme theme, PaneColors colors, Tier tier) {
        StyleSheet sheet = theme.Sheet;
        return new(theme, colors, sheet, new RoleStyle(theme, colors, sheet, tier.Role, [], None, None, None, None), colors.Ground.ToSKColorF().WithAlpha((float)colors.Opacity));
    }

    internal RoleStyle Resolve(StyleRole role, HashSet<StyleState> states) => Resolved(role, states, None, None, None);

    internal Cascade Entered(View node)
        => (Sheeted: node.Style.Rules.Styles.IsEmpty ? this : this with { Sheet = Sheet.Combine(node.Style.Rules) },
            Key: (node.Style.Role, node.Style.States, Inherits: node.InheritsStates, Backs: node.AcceptsBackground, node.Style.Tint, node.Style.Motion,
                Type: node.Case<View.Text>().Bind(static text => text.Role))) switch {
                    (var sheeted, { Type.IsNone: true }) when node.Style is { Role.IsNone: true, States.IsEmpty: true, Tint.IsNone: true, Motion.IsNone: true } => sheeted,
                    (var sheeted, var key) => sheeted._entered.GetOrAdd(key, static (entry, scope) => (entry.Role.IsSome, entry.Backs,
                            scope.Resolved(entry.Role.IfNone(scope.Enclosing.Role), entry.Inherits ? entry.States.Union(scope.Enclosing.States) : entry.States, entry.Tint, entry.Motion,
                                entry.Type)) switch {
                                    (false, _, var style) => scope with { Enclosing = style },
                                    (true, var backs, var style) => scope with {
                                        Sheet = style.Cascaded.Within switch {
                                            { IsEmpty: true } => scope.Sheet,
                                            var within => scope.Sheet.Combine(new StyleSheet(within)),
                                        },
                                        Enclosing = style,
                                        Background = backs
                                            ? style.Solid.Bind(style.Color).Map(color => color.ToUnicolour().Blend(scope.Background.ToUnicolour(), BlendMode.Normal).ToSKColorF())
                                                .IfNone(scope.Background)
                                            : scope.Background,
                                    },
                                }, sheeted),
                };

    private RoleStyle Resolved(StyleRole role, HashSet<StyleState> states, Option<Angle> tint, Option<MotionLevel> motion, Option<TypeRole> type)
        => _resolved.GetOrAdd((role, states, tint, motion, type),
            static (key, scope) => new RoleStyle(scope.Theme, scope.Colors, scope.Sheet, key.Role, key.States, scope.Enclosing, key.Tint, key.Motion, key.Type), this);
}
