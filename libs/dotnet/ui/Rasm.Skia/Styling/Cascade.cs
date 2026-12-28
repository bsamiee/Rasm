using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Typography;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RoleStyle {
    private static readonly ColorValue s_inherited = new ColorValue.Current(ContextColor.Text);
    private static readonly Shape s_rounded = new Shape.Rounded();
    private static readonly ConditionalWeakTable<RoleStyle, FastConcurrentLru<(ColorValue Ink, Option<ColorValue> Data), Option<(Unicolour Pigment, Lazy<SKColorF> Color)>>> s_inks = [];

    private readonly int _hash;

    internal StyleRole Role { get; }
    internal Option<RoleStyle> Enclosing { get; }
    internal HashSet<StyleState> States { get; }
    internal Phase Phase { get; }
    internal ViewStyle Cascaded { get; }
    internal SolvedType Type { get; }
    internal TextFace Face { get; }
    internal TextPaint TextPaint { get; }
    internal MotionLevel Motion { get; }
    internal float Opacity { get; }
    internal float Overhang { get; }
    internal float HalfStroke { get; }
    internal float StrokeOffset { get; }
    private bool Faded { get; }
    private Phase Shown { get; }
    private ViewStyle Basis { get; }
    internal SKColorF Background { get; }
    internal PaneColors Colors { get; }
    private PaneColors Beneath { get; }
    private SolvedTheme Solved { get; }
    private Option<Angle> Accent { get; }
    private HashMap<LengthProperty, Metric> Lengths { get; }

    internal Option<ColorValue> Solid { get; }
    internal PaintInputs Inputs { get; }
    internal PaintInputs FilterInputs { get; }
    internal PaintInputs BackdropInputs { get; }

    internal RoleStyle(SolvedTheme theme, PaneColors colors, PaneColors beneath, StyleSheet sheet, StyleRole role, HashSet<StyleState> stated, Option<RoleStyle> enclosing,
        Option<Angle> tint, Option<MotionLevel> motion, Option<TypeRole> type, SKColorF background, bool ownsRole = true) {
        (Solved, Colors, Beneath, Role, Enclosing, Background, Basis) = (theme, colors, beneath, role, enclosing, background, sheet.Resolve(role));
        Accent = tint.Filter(static angle => double.IsFinite(angle.Degrees)) || enclosing.Bind(static held => held.Accent);
        MotionLevel inherited = enclosing.Map(static over => over.Motion).IfNone(theme.Motion);
        Motion = inherited.Lower(motion.IfNone(MotionLevel.Full)).Lower(stated.Contains(StyleState.LessMotion) ? MotionLevel.Less : MotionLevel.Full);
        States = stated
            .Union(enclosing.Map(static held => held.States.Filter(static state => state.Inherited)).IfNone([]))
            .Union(theme.Host.Choices.Map(static choice => choice.Map(
                moreContrast: StyleState.MoreContrast,
                lessTransparency: StyleState.LessTransparency,
                lessMotion: StyleState.LessMotion,
                withoutColor: StyleState.WithoutColor)))
            .Union(colors.Dark ? HashSet(StyleState.Dark) : HashSet<StyleState>())
            .Union(Motion == MotionLevel.Full ? HashSet<StyleState>() : HashSet(StyleState.LessMotion));
        Phase = Phase.Of(States);
        (ViewStyle active, HashSet<StyleState> matched) = Basis.For(Phase);
        bool disabled = Phase.Tone == StyleState.Disabled && !matched.Contains(StyleState.Disabled);
        bool muted = Phase.Has(StyleState.Muted) && !Phase.Has(StyleState.MoreContrast) && !matched.Contains(StyleState.Muted);
        bool under = enclosing.Exists(static held => held.Faded);
        bool dims = !under && (disabled || muted);
        Faded = under || dims;
        Shown = disabled ? Phase.With(StyleState.Rest) : Phase;
        Cascaded = Accessible(disabled ? Basis.For(Shown).Style : active);
        Opacity = (dims ? (float)theme.Theme.ColorScheme.Faint : 1f)
            * (float)(ownsRole || !enclosing.Exists(held => held.Cascaded.Opacity == Cascaded.Opacity) ? Cascaded.Opacity.IfNone(Fraction.MaxValue) : Fraction.MaxValue);
        Lengths = enclosing.Map(static held => held.Lengths.Filter(static (length, _) => length.Inherited)).IfNone([])
            .Union(Cascaded.Lengths, Merge: static (_, _, over) => over);
        Face = enclosing.Map(static held => held.Face).IfNone(TextFace.Empty).Combine(Cascaded.Face);
        TextPaint = enclosing.Map(static held => held.TextPaint).IfNone(TextPaint.Empty).Combine(Cascaded.TextPaint);
        Type = ((type || Cascaded.Type).Map(theme.Typed) || enclosing.Map(static held => held.Type)).IfNone(() => theme.Typed(TypeRole.Body));
        Solid = ContextColor.Fill.Colors(Cascaded).Head;
        HalfStroke = Strokes.IsEmpty ? 0f : this[LengthProperty.Stroke] / 2f;
        FilterInputs = PaintInputs.Of(Filters.Map(static filter => filter.Inputs));
        BackdropInputs = PaintInputs.Of(Backdrop.Map(static held => held.Effects).IfNone([]).Map(static filter => filter.Inputs));
        PaintInputs inputs = PaintInputs.Of(Fills.Map(static fill => fill.Inputs)
            + [FilterInputs, BackdropInputs, new(Strokes.Exists(static stroke => stroke.Timed), Pointing: false, [])]);
        Inputs = inputs with { Timed = inputs.Timed && Motion == MotionLevel.Full };
        StrokeOffset = role == StyleRole.FocusRing ? this[LengthProperty.Gap] + HalfStroke : -HalfStroke;
        Overhang = float.Max(Shadow.Outset(Shadows), Strokes.Map(stroke => {
            using SKPaint paint = new() {
                Style = SKPaintStyle.Stroke, StrokeWidth = this[LengthProperty.Stroke], StrokeCap = stroke.Cap, StrokeJoin = stroke.Join, StrokeMiter = stroke.MiterLimit,
            };
            return stroke.Patterns.Add([]).Map(pattern => {
                using SKPathEffect? effect = PathEffect.Compose(pattern, paint.StrokeWidth, clock: 0f).ValueUnsafe();
                paint.PathEffect = effect;
                return paint.GetFastBounds(SKRect.Empty, out SKRect reach)
                    ? float.Max(float.Max(-reach.Left, reach.Right), float.Max(-reach.Top, reach.Bottom)) : HalfStroke;
            }).Max(HalfStroke) + float.Max(0f, StrokeOffset);
        }).Max(0f));
        _hash = HashCode.Combine(role, Phase.Tone, Phase.Marks.Count, Accent, Motion, Opacity, Type, background);
    }

    public bool Equals([NotNullWhen(true)] RoleStyle? other)
        => ReferenceEquals(this, other)
            || (other is not null && _hash == other._hash && ReferenceEquals(Role, other.Role)
                && Faded == other.Faded && Motion == other.Motion && Accent == other.Accent && Opacity.CompareTo(other.Opacity) is 0
                && Shown == other.Shown && States == other.States && Type == other.Type && Face == other.Face && TextPaint == other.TextPaint
                && Basis == other.Basis && Background == other.Background && Colors == other.Colors && Beneath == other.Beneath
                && Solved == other.Solved && Enclosing == other.Enclosing);

    public override int GetHashCode() => _hash;

    internal Option<TimingCurve> Transition => (Cascaded.Transition || Solved.Timing.For(Role)).Filter(_ => Motion != MotionLevel.None)
        .Map(curve => Motion == MotionLevel.Less && curve.Animates ? Solved.Timing.Fade.Reduced() : curve);

    // --- [CHANNELS]

    internal Seq<Paint> Fills => Cascaded.Fills.IfNone([]);
    internal Seq<Stroke> Strokes => Cascaded.Strokes.IfNone([]);
    internal ColorValue Text => Cascaded.Text.IfNone(s_inherited);
    internal Seq<Shadow> Shadows => Cascaded.Shadows.IfNone([]);
    internal Seq<Filter> Filters => Cascaded.Filters.IfNone([]);
    internal Shape Shape => Cascaded.Shape.IfNone(s_rounded);
    internal CornerCurve Curve => Cascaded.Curve.IfNone(Solved.Theme.Rounding.Curve);
    internal bool Covers => Shape is Shape.Rounded or Shape.Capsule
        || (Shape is Shape.Placed { Inner: Shape.Rounded or Shape.Capsule, Unit: var unit } && unit.Contains(SKRect.Create(1f, 1f)));
    internal Option<Backdrop> Backdrop => Cascaded.Backdrop;

    private ViewStyle Accessible(ViewStyle style)
        => Phase.Has(StyleState.LessTransparency) ? style with {
            Backdrop = style.Backdrop.Map(static Backdrop (_) => new Backdrop.Solid()),
            Fills = style.Fills.Map(static fills => fills.Map(static Paint (fill) => fill switch {
                Paint.Solid { Color: ColorValue.Fixed fixedColor } when (float)fixedColor.Alpha is > 0f && fixedColor.Color.Alpha.A is > 0d
                    => new Paint.Solid(fixedColor with { Alpha = Fraction.MaxValue, Color = fixedColor.Color.WithAlpha(1d) }),
                Paint.Solid { Color: ColorValue.Ground ground } when (float)ground.Alpha is > 0f => new Paint.Solid(ground with { Alpha = Fraction.MaxValue }),
                _ => fill,
            }).Strict()),
        } : style;

    // --- [LENGTHS]

    internal float this[LengthProperty length] => Resolved(length).IfNone(0f);

    internal Option<float> Resolved(LengthProperty length)
        => (Lengths.Find(length)
            || (length == LengthProperty.Extent && Shape.Weighted ? Lengths.Find(LengthProperty.Icon) || LengthProperty.Icon.Default : None)
            || length.Default)
            .Map(metric => Solved.Points(metric) * (Phase.Has(StyleState.Compact) && metric is Metric.Gaps or Metric.Controls or Metric.Icons
                ? (float)Solved.Theme.Metrics.Compact : 1f));

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value) => Color(value, None);

    internal Option<SKColorF> Color(ColorValue value, Option<ColorValue> data)
        => Resolved(value, data).Map(static held => held.Color.Value);

    internal Option<Unicolour> Pigment(ColorValue value, Option<ColorValue> data = default)
        => Resolved(value, data).Map(static held => held.Pigment);

    private Option<(Unicolour Pigment, Lazy<SKColorF> Color)> Resolved(ColorValue value, Option<ColorValue> data)
        => s_inks.GetValue(this, static _ => new(capacity: 64)).GetOrAdd((value, data), static (input, style) =>
            style.Pigment(input.Ink, input.Data, [], style.Shown).Map(pigment => (pigment, new Lazy<SKColorF>(() => pigment.Mapped(style.Solved.Theme.ColorScheme.Gamut)))), this);

    private Option<Unicolour> Pigment(ColorValue value, Option<ColorValue> data, Seq<ColorValue> path, Phase phase) {
        Seq<ColorValue> next = value.Cons(path);
        return path.Exists(held => held == value) ? None : value.Resolved(
            candidate => Pigment(candidate, data, next, phase),
            Context,
            over => over.Blend(Background.ToUnicolour(over.Configuration).WithAlpha(1d), BlendMode.Normal),
            value is ColorValue.Current { Of: var source } && source == ContextColor.Text ? Some(Beneath.Inked(Type.Ink)) : None);

        Option<Unicolour> Context(ColorValue source) => source switch {
            ColorValue.Ground => Some(Colors.Ground.WithAlpha(phase.Has(StyleState.LessTransparency) ? 1d : (float)Colors.Opacity)),
            ColorValue.Ink { Level: var level } => Some(Colors.Inked(level)),
            ColorValue.Fill { Tone: var tone } => Some(Colors.Fill(tone.IfNone(phase.Tone))),
            ColorValue.Hue hue => Some(hue.Of.Resolved(Colors, Solved.Theme.ColorScheme, Accent)),
            ColorValue.Current current => CurrentColor(current.Of, current.State, data, next, phase),
            ColorValue.Data => data.Bind(color => Pigment(color, None, next, phase)),
            ColorValue.Fixed or ColorValue.Mixed or ColorValue.Contrasting or ColorValue.Relative => None,
        };
    }

    private Option<Unicolour> CurrentColor(ContextColor source, Option<StyleState> state, Option<ColorValue> data, Seq<ColorValue> path, Phase phase) {
        Phase active = state.Fold(phase, static (held, mark) => held.With(mark));
        return source.Colors(active == Shown ? Cascaded : Accessible(Basis.For(active).Style))
            .Choose(candidate => Pigment(candidate, data, path, active)).Head
            || Enclosing.Filter(_ => source == ContextColor.Text).Bind(enclosing => enclosing.CurrentColor(source, state, data, [], enclosing.Shown));
    }
}

internal sealed record Cascade(SolvedTheme Theme, PaneColors Colors, StyleSheet Sheet, RoleStyle Enclosing, SKColorF Background) {
    private const int RootCapacity = 64;
    private const int ScopeCapacity = 1024;

    private static readonly ConditionalWeakTable<SolvedTheme, FastConcurrentLru<(PaneColors Colors, Tier Tier), Cascade>> s_roots = [];
    private static readonly ConditionalWeakTable<SolvedTheme, FastConcurrentLru<(Cascade Scope, Option<StyleRole> Role, HashSet<StyleState> States, Option<Fraction> Surface,
        Option<Angle> Tint, Option<MotionLevel> Motion, Option<TypeRole> Type), Cascade>> s_entered = [];

    internal static Cascade Root(SolvedTheme theme, PaneColors colors, Tier tier)
        => s_roots.GetValue(theme, static _ => new(RootCapacity)).GetOrAdd((colors, tier), static (key, solved) => {
            SKColorF background = key.Colors.Ground.ToSKColorF().WithAlpha((float)key.Colors.Opacity);
            return new(solved, key.Colors, solved.Sheet, new(solved, key.Colors, key.Colors, solved.Sheet, key.Tier.Role, [], None, None, None, None, background), background);
        }, theme);

    public bool Equals([NotNullWhen(true)] Cascade? other)
        => ReferenceEquals(this, other)
            || (other is not null && Background == other.Background && Enclosing == other.Enclosing && Colors == other.Colors && Sheet == other.Sheet && Theme == other.Theme);

    public override int GetHashCode() => HashCode.Combine(Background, Enclosing, Colors.Ground, Sheet.Styles.Count);

    internal RoleStyle Resolve(StyleRole role, HashSet<StyleState> states)
        => Entered(Some(role).Filter(named => named != Enclosing.Role), states, None, None, None, None).Enclosing;

    internal Cascade Entered(View node) {
        ElementStyle style = node.Style;
        StyleSheet sheet = Sheet.Combine(style.Rules);
        Cascade scope = ReferenceEquals(Sheet, sheet) ? this : this with { Sheet = sheet };
        Option<TypeRole> type = node.Case<View.Text>().Bind(static text => text.Role);
        return style is { Role.IsNone: true, States.IsEmpty: true, Tint.IsNone: true, Motion.IsNone: true } && type.IsNone ? scope : scope.Entered(
            style.Role, node.InheritsStates ? style.States.Union(Enclosing.States) : style.States,
            style.Role.IsSome && node.AcceptsBackground ? Some(style.Opacity) : None, style.Tint, style.Motion, type);
    }

    private Cascade Entered(Option<StyleRole> role, HashSet<StyleState> states, Option<Fraction> surface, Option<Angle> tint, Option<MotionLevel> motion, Option<TypeRole> type)
        => s_entered.GetValue(Theme, static _ => new(ScopeCapacity)).GetOrAdd((this, role, states, surface, tint, motion, type), static entry => {
            Cascade scope = entry.Scope;
            (PaneColors own, SKColorF ground) = entry.Role.IsSome ? (scope.Colors, scope.Background) : (scope.Enclosing.Colors, scope.Enclosing.Background);
            RoleStyle style = new(scope.Theme, own, scope.Colors, scope.Sheet, entry.Role.IfNone(scope.Enclosing.Role), entry.States, scope.Enclosing,
                entry.Tint, entry.Motion, entry.Type, ground, entry.Role.IsSome);
            HashMap<StyleRole, ViewStyle> within = style.Cascaded.Within;
            Configuration gamut = scope.Theme.Theme.ColorScheme.Gamut;
            (PaneColors colors, SKColorF background) = entry.Surface.Filter(_ => style.Covers)
                .Map(amount => ContextColor.Fill.Colors(style.Cascaded).Choose(style.Color).Map(pigment => pigment.WithAlpha(pigment.Alpha * (float)amount * style.Opacity).ToUnicolour(gamut)))
                .IfNone([])
                .Fold((scope.Colors, scope.Background), (under, fill)
                    => (under.Colors.On(fill), fill.Blend(under.Background.ToUnicolour(gamut), BlendMode.Normal).ToSKColorF()));
            return scope with {
                Colors = colors,
                Sheet = within.IsEmpty || (entry.Role.IsNone && within == scope.Enclosing.Cascaded.Within) ? scope.Sheet : scope.Sheet.Combine(new StyleSheet(within)),
                Enclosing = style,
                Background = background,
            };
        });
}
