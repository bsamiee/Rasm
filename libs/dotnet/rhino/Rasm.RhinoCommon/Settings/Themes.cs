using System.Drawing;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using QuikGraph;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rhino.ApplicationSettings;
using Rhino.UI;
using Rhino.UI.Theme;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Zone {
    public static readonly Zone Frame = new(static () => ThemeSettings.Frame);
    public static readonly Zone Content = new(static () => ThemeSettings.Content);

    public Func<ThemeZone> Live { get; }
}

public sealed record ColorSetting {
    private ColorSetting(PropertyInfo member, MethodInfo getter, MethodInfo setter) {
        Member = member;
        Read = getter.CreateDelegate<Func<Color>>();
        _write = setter.CreateDelegate<Action<Color>>();
    }

    private readonly Action<Color> _write;
    public PropertyInfo Member { get; }
    internal Func<Color> Read { get; }

    public Preference<Color> Preference => Settings.Preference.Of(IO.lift(Read).OnMainThread, color => IO.lift(() => _write(color)).OnMainThread, Some(AppSettings.Changed));

    public static ColorSetting Of(Expression<Func<Color>> member)
        => member.Body switch {
            MemberExpression { Member: PropertyInfo { GetMethod: { IsStatic: true } getter, SetMethod: { IsStatic: true } setter } property } => new(property, getter, setter),
            var body => throw new ArgumentException($"{body} names no static color property with a setter", nameof(member)),
        };
}

public closed record ThemeKey {
    public Option<bool> Dark { get; init; }

    public sealed record Entry(Zone Zone, string Id) : ThemeKey {
        internal string SettingKey => $"{Zone.Map(frame: nameof(ThemeSettings.Frame), content: nameof(ThemeSettings.Content))}.{Id}";

        public bool Within(Func<ThemeZone, ThemeBase> element)
            => Optional(Zone.Live()).Exists(zone => Optional(element(zone)).Exists(held => held.Enumerate().Any(entry => string.Equals(entry.Id, Id, StringComparison.Ordinal))));
    }

    public sealed record Paint(PaintColor Member) : ThemeKey;

    public sealed record Widget(WidgetColor Member) : ThemeKey;

    public sealed record Setting(ColorSetting Member) : ThemeKey;

    public sealed record Ground : ThemeKey;
}

public closed record ColorBinding {

    // --- [CASES]

    public sealed record Set(Unicolour Value) : ColorBinding {
        public Seq<ColorModifier> Modifiers { get; init; }
    }

    public sealed record Inherit(ThemeKey Source, Seq<ColorModifier> Modifiers) : ColorBinding;

    public sealed record Pair(ColorBinding Light, ColorBinding Dark) : ColorBinding;

    public sealed record Contrasting(ColorBinding Test, double Ratio, ColorBinding Passing, ColorBinding Failing) : ColorBinding;

    // --- [COMPOSITION]

    public ColorBinding With(params Seq<ColorModifier> modifiers)
        => this switch {
            Set set => set with { Modifiers = set.Modifiers + modifiers },
            Inherit inherit => inherit with { Modifiers = inherit.Modifiers + modifiers },
            Pair { Light: var light, Dark: var shade } => new Pair(light.With(modifiers), shade.With(modifiers)),
            Contrasting contrasting => contrasting with { Passing = contrasting.Passing.With(modifiers), Failing = contrasting.Failing.With(modifiers) },
        };

    // --- [RESOLUTION]

    internal Seq<ThemeKey> Sources(bool dark)
        => this switch {
            Set { Modifiers: var modifiers } => modifiers.Bind(modifier => modifier.Sources(dark)),
            Inherit { Source: var source, Modifiers: var modifiers } => source.Cons(modifiers.Bind(modifier => modifier.Sources(dark))),
            Pair pair => (dark ? pair.Dark : pair.Light).Sources(dark),
            Contrasting { Test: var test, Passing: var passing, Failing: var failing } =>
                new ThemeKey.Ground().Cons(test.Sources(dark) + passing.Sources(dark) + failing.Sources(dark)),
        };

    internal Fin<Unicolour> Resolved(Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => this switch {
            Set { Value: var color, Modifiers: var modifiers } => Modified(color, modifiers, value, dark, floor),
            Inherit { Source: var source, Modifiers: var modifiers } => value(source).Bind(color => Modified(color, modifiers, value, dark, floor)),
            Pair pair => (dark ? pair.Dark : pair.Light).Resolved(value, dark, floor),
            Contrasting { Test: var test, Ratio: var ratio, Passing: var passing, Failing: var failing } =>
                from tested in test.Resolved(value, dark, floor)
                from ground in value(new ThemeKey.Ground())
                from chosen in (tested.Contrast(ground) >= ratio ? passing : failing).Resolved(value, dark, floor)
                select chosen,
        };

    private static Fin<Unicolour> Modified(Unicolour color, Seq<ColorModifier> modifiers, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => modifiers.FoldM(color, (current, modifier) => modifier.Applied(current, value, dark, floor)).As();
}

[SmartEnum]
public sealed partial class ColorChannel {
    public static readonly ColorChannel Lightness = new(static (color, delta) => new Unicolour(ColourSpace.Oklch, color.Oklch.L + delta, color.Oklch.C, color.Oklch.H, color.Alpha.A));
    public static readonly ColorChannel Chroma = new(static (color, factor) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C * factor, color.Oklch.H, color.Alpha.A));
    public static readonly ColorChannel Hue = new(static (color, degrees) => new Unicolour(
        ColourSpace.Oklch, color.Oklch.L, color.Oklch.C, Euclid.Modulus(color.Oklch.H + degrees, 360d), color.Alpha.A));
    public static readonly ColorChannel Alpha = new(static (color, alpha) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C, color.Oklch.H, alpha));

    [UseDelegateFromConstructor]
    public partial Unicolour Apply(Unicolour color, double amount);
}

public closed record ColorModifier {

    // --- [CASES]

    public sealed record Adjust(ColorChannel Channel, double Amount) : ColorModifier;

    public sealed record Mix(ColorBinding Toward, double Amount) : ColorModifier;

    public sealed record Tint(Unicolour Neutral, Unicolour Accent) : ColorModifier {
        public Unicolour Of(Unicolour color) {
            Oklch tone = color.Oklch;
            Oklch hue = double.Abs(tone.C - Neutral.Oklch.C) <= double.Abs(tone.C - Accent.Oklch.C) ? Neutral.Oklch : Accent.Oklch;
            return new Unicolour(ColourSpace.Oklch, tone.L, hue.C, hue.H, color.Alpha.A);
        }
    }

    public sealed record Legible(ThemeKey Against, double Ratio) : ColorModifier;

    // --- [RESOLUTION]

    private static readonly Unicolour s_white = new(ColourSpace.Oklch, 1d, 0d, 0d);
    private static readonly Unicolour s_black = new(ColourSpace.Oklch, 0d, 0d, 0d);

    internal static bool IsDark(Unicolour ground) => ground.Contrast(s_white) > ground.Contrast(s_black);

    internal Seq<ThemeKey> Sources(bool dark)
        => this switch {
            Adjust or Tint => [],
            Mix { Toward: var toward } => toward.Sources(dark),
            Legible { Against: var against } => [against],
        };

    internal Fin<Unicolour> Applied(Unicolour color, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => this switch {
            Adjust { Channel: var channel, Amount: var amount } => channel.Apply(color, amount),
            Mix { Toward: var toward, Amount: var amount } => toward.Resolved(value, dark, floor).Map(target => color.Mix(target, ColourSpace.Oklch, amount)),
            Tint tint => tint.Of(color),
            Legible { Against: var against, Ratio: var ratio } => value(against).Map(ground => Lifted(color, ground, double.Max(ratio, floor))),
        };

    private static Unicolour Lifted(Unicolour color, Unicolour against, double ratio)
        => (color.Contrast(against) - ratio) switch {
            >= 0d => color,
            _ => Lightened(color, (IsDark(against) switch {
                true => Seq(1d, 0d),
                false => Seq(0d, 1d),
            })
                .Choose(extreme => Bisection.TryFindRoot(
                        lightness => Lightened(color, lightness).Contrast(against) - ratio,
                        double.Min(color.Oklch.L, extreme), double.Max(color.Oklch.L, extreme), accuracy: 1e-4, maxIterations: 64, out double root)
                    ? Some(root)
                    : None)
                .Head
                .IfNone(() => (Lightened(color, 1d).Contrast(against) - Lightened(color, 0d).Contrast(against)) switch {
                    >= 0d => 1d,
                    _ => 0d,
                })),
        };

    private static Unicolour Lightened(Unicolour color, double lightness) => new(ColourSpace.Oklch, lightness, color.Oklch.C, color.Oklch.H, color.Alpha.A);
}

public sealed record RhinoTheme(string Name) {

    // --- [DECLARATIONS]

    private static readonly Seq<ColorSetting> s_settings = [
        ColorSetting.Of(static () => AppearanceSettings.DefaultLayerColor),
        ColorSetting.Of(static () => AppearanceSettings.SelectedObjectColor),
        ColorSetting.Of(static () => AppearanceSettings.LockedObjectColor),
        ColorSetting.Of(static () => AppearanceSettings.SelectionWindowStrokeColor),
        ColorSetting.Of(static () => AppearanceSettings.SelectionWindowFillColor),
        ColorSetting.Of(static () => AppearanceSettings.SelectionWindowCrossingStrokeColor),
        ColorSetting.Of(static () => AppearanceSettings.SelectionWindowCrossingFillColor),
        ColorSetting.Of(static () => AppearanceSettings.WorldCoordIconXAxisColor),
        ColorSetting.Of(static () => AppearanceSettings.WorldCoordIconYAxisColor),
        ColorSetting.Of(static () => AppearanceSettings.WorldCoordIconZAxisColor),
        ColorSetting.Of(static () => AppearanceSettings.TrackingColor),
        ColorSetting.Of(static () => AppearanceSettings.FeedbackColor),
        ColorSetting.Of(static () => AppearanceSettings.DefaultObjectColor),
        ColorSetting.Of(static () => AppearanceSettings.ViewportBackgroundColor),
        ColorSetting.Of(static () => AppearanceSettings.FrameBackgroundColor),
        ColorSetting.Of(static () => AppearanceSettings.CommandPromptTextColor),
        ColorSetting.Of(static () => AppearanceSettings.CommandPromptHypertextColor),
        ColorSetting.Of(static () => AppearanceSettings.CommandPromptBackgroundColor),
        ColorSetting.Of(static () => AppearanceSettings.CrosshairColor),
        ColorSetting.Of(static () => AppearanceSettings.PageviewPaperColor),
        ColorSetting.Of(static () => AppearanceSettings.CurrentLayerBackgroundColor),
        ColorSetting.Of(static () => AppearanceSettings.EditCandidateColor),
        ColorSetting.Of(static () => AppearanceSettings.GridThinLineColor),
        ColorSetting.Of(static () => AppearanceSettings.GridThickLineColor),
        ColorSetting.Of(static () => AppearanceSettings.GridXAxisLineColor),
        ColorSetting.Of(static () => AppearanceSettings.GridYAxisLineColor),
        ColorSetting.Of(static () => AppearanceSettings.GridZAxisLineColor),
        ColorSetting.Of(static () => EdgeAnalysisSettings.ShowEdgeColor),
        ColorSetting.Of(static () => DirectionAnalysisSettings.Color),
        ColorSetting.Of(static () => EndAnalysisSettings.Color),
        ColorSetting.Of(static () => SmartTrackSettings.LineColor),
        ColorSetting.Of(static () => SmartTrackSettings.TanPerpLineColor),
        ColorSetting.Of(static () => SmartTrackSettings.PointColor),
        ColorSetting.Of(static () => SmartTrackSettings.ActivePointColor),
        ColorSetting.Of(static () => SmartTrackSettings.GuideColor),
        ColorSetting.Of(static () => CursorTooltipSettings.BackgroundColor),
        ColorSetting.Of(static () => CursorTooltipSettings.TextColor),
        ColorSetting.Of(static () => ZebraAnalysisSettings.StripeColor),
        ColorSetting.Of(static () => CurvatureGraphSettings.CurveHairColor),
        ColorSetting.Of(static () => CurvatureGraphSettings.SurfaceUHairColor),
        ColorSetting.Of(static () => CurvatureGraphSettings.SurfaceVHairColor),
        ColorSetting.Of(static () => ChooseOneObjectSettings.HighlightColor),
        ColorSetting.Of(static () => SoftTransformSettings.FalloffColor),
        ColorSetting.Of(static () => GumballSettings.XAxisColor),
        ColorSetting.Of(static () => GumballSettings.YAxisColor),
        ColorSetting.Of(static () => GumballSettings.ZAxisColor),
        ColorSetting.Of(static () => GumballSettings.MenuBallColor),
    ];

    public Func<ThemeKey, Option<ColorBinding>> Colors { get; init; } = static _ => None;

    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    public Seq<ColorSetting> Settings { get; init; } = s_settings;

    public static Preference<Option<string>> Current { get; } =
        Preference.Of(
            IO.lift(static () => SettingsNode.Current).Bind(static node => Stored(node).Read),
            static name => IO.lift(static () => SettingsNode.Current).Bind(node => Stored(node).Store(name)));

    private static Preference<Option<string>> Stored(SettingsNode node) => Preference.Stored<string>(new PreferenceSource.Node(node, Hidden: true), new Key.Named(nameof(RhinoTheme)));

    // --- [HOST_SETTINGS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern Color? GetPaintColorHook([UnsafeAccessorType("Rhino.UI.ThemeSettings, Rhino.UI")] object? owner, PaintColor paintColor);

    // --- [LISTING]

    private static readonly Atom<Seq<RhinoTheme>> s_listed = Atom(Seq<RhinoTheme>());

    public static IO<Seq<RhinoTheme>> Listed => s_listed.ValueIO;

    // --- [APPLICATION]

    public IO<IO<Unit>> Apply => Preference.Swap(Palette.Bind(Swapped).Cons(Overrides.Add(Current.Swap(Name))));

    public IO<Unit> Hold => Scopes.Owned(Painted(Overrides.Add(Current.Swap(Name)))).Map(unit).Scoped();

    public static IO<Unit> Following(Seq<RhinoTheme> themes)
        => Scopes.Owned(
            from scope in IO.env
            from listed in Scopes.Acquired(
                s_listed.SwapIO(held => held + themes),
                _ => s_listed.SwapIO(held => held.Filter(theme => !themes.Exists(added => ReferenceEquals(added, theme)))).Map(unit))
            from slot in IO.lift(static () => Ref(Option<Owned<string>>.None))
            let selectTheme = Current.Read.Bind(name => Select(themes, slot, name)).Scoped(Some(scope))
            from loaded in selectTheme
            from node in IO.lift(static () => SettingsNode.Current)
            from followed in (Current.Signal + node.SavedByAnotherRhino.Signal()).Within(_ => selectTheme, Delivery.Posted)
            select unit).Map(unit).Scoped();

    private static IO<Unit> Select(Seq<RhinoTheme> themes, Ref<Option<Owned<string>>> slot, Option<string> name)
        => IO.lift(() => slot.Value.Map(static held => held.Value)).Bind(current => unless(current == name,
            Scopes.Clear(slot) >> name.Bind(named => themes.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal)))
                .Traverse(theme => Scopes.Replace(slot, theme.Painted(theme.Overrides).Map(_ => theme.Name))).As().Map(unit)).As());

    private IO<Unit> Painted(Seq<IO<IO<Unit>>> swaps)
        => from scope in IO.env
           from latest in IO.lift(static () => Ref(Option<Owned<bool>>.None))
           from dark in Appearance.DarkMode.Read
           from colored in Scopes.Replace(latest, ColorsFor(dark))
           from held in Scopes.Acquired(Preference.Swap(swaps), static restore => restore)
           from followed in Changed.PerTurn().Within(_ =>
               from mode in Appearance.DarkMode.Read
               from current in Current.Read
               from switched in when(current.Exists(named => string.Equals(named, Name, StringComparison.Ordinal)) && latest.Value.ForAll(owned => owned.Value != mode),
                   Scopes.Clear(latest) >> Scopes.Replace(latest, ColorsFor(mode)).Scoped(Some(scope)).Map(unit)).As()
               select switched, Delivery.Posted)
           select unit;

    private IO<bool> ColorsFor(bool dark) => PaletteFor(dark).Bind(static palette => Scopes.Acquired(Swapped(palette), static restore => restore)).Map(_ => dark);

    private static IO<IO<Unit>> Swapped(HashMap<ThemeKey, Color> palette)
        => Preference.Swap(toSeq(palette.AsIterable()).Map(static row => row.Key switch {
            ThemeKey.Entry entry => Preference.Stored<Color>(s_keys, new Key.Named(entry.SettingKey)).Swap(Some(row.Value)),
            ThemeKey.Paint paint => Moded(paint, Preference.Of(
                IO.lift(() => AppearanceSettings.GetPaintColor(paint.Member)).OnMainThread,
                held => IO.lift(() => AppearanceSettings.SetPaintColor(paint.Member, held, forceUiUpdate: true)).OnMainThread).Swap(row.Value)),
            ThemeKey.Widget widget => Moded(widget, Preference.Of(
                IO.lift(() => AppearanceSettings.GetWidgetColor(widget.Member)).OnMainThread,
                held => IO.lift(() => AppearanceSettings.SetWidgetColor(widget.Member, held, forceUiUpdate: true)).OnMainThread).Swap(row.Value)),
            ThemeKey.Setting setting => Moded(setting, setting.Member.Preference.Swap(row.Value)),
            ThemeKey.Ground ground => IO.fail<IO<Unit>>(Fault.Of(RhinoReason.Unsupported, ground)),
        }));

    private static IO<IO<Unit>> Moded(ThemeKey key, IO<IO<Unit>> swap) => swap.Map(restore => Appearance.DarkMode.Read.Bind(dark => when(key.Dark.ForAll(mode => mode == dark), restore).As()));

    private static readonly SettingsNode s_keys = SettingsNode.Application.Child("UI").Child(nameof(ThemeSettings));

    // --- [PALETTE]

    private static readonly Seq<PaintColor> s_paints = toSeq(Enum.GetValues<PaintColor>()).Distinct().Strict();
    private static readonly Seq<WidgetColor> s_widgets = toSeq(Enum.GetValues<WidgetColor>()).Distinct().Strict();

    public IO<HashMap<ThemeKey, Color>> Palette => Appearance.DarkMode.Read.Bind(PaletteFor).OnMainThread;

    private IO<HashMap<ThemeKey, Color>> PaletteFor(bool dark)
        => from live in IO.lift(() => toHashMap(Live(Settings).Map(row => (row.Key with { Dark = Some(dark) }, row.Color))))
           let bound = toHashMap(toSeq(live.Keys).Choose(key => (Colors(key) || Colors(key with { Dark = None })).Map(binding => (key, binding))))
           from hooked in Calls.Scoped(() => toHashSet(toSeq(bound.Keys).Choose(static key =>
               key is ThemeKey.Paint { Member: var member } && GetPaintColorHook(owner: null, member) is not null ? Some(member) : None)))
           from solved in IO.lift(Solved(bound, live, hooked, dark))
           select solved;

    private static Seq<(ThemeKey Key, Color Color)> Live(Seq<ColorSetting> settings)
        => toSeq(Zone.Items).Bind(static zone => Optional(zone.Live()).ToSeq().Bind(static live => toSeq(live.Enumerate()))
               .Choose(entry => entry.Value is Eto.Drawing.Color color ? Some((Key: (ThemeKey)new ThemeKey.Entry(zone, entry.Id), Color: Color.FromArgb(color.ToArgb()))) : None))
            + s_paints.Map(static member => (Key: (ThemeKey)new ThemeKey.Paint(member), Color: AppearanceSettings.GetPaintColor(member)))
            + s_widgets.Map(static member => (Key: (ThemeKey)new ThemeKey.Widget(member), Color: AppearanceSettings.GetWidgetColor(member)))
            + settings.Distinct().Map(static setting => (Key: (ThemeKey)new ThemeKey.Setting(setting), Color: setting.Read()));

    private static Fin<HashMap<ThemeKey, Color>> Solved(HashMap<ThemeKey, ColorBinding> bound, HashMap<ThemeKey, Color> live, HashSet<PaintColor> hooked, bool dark) {
        ThemeKey Source(ThemeKey key) => (key is ThemeKey.Ground ? ViewportBackground : key) with { Dark = key.Dark || Some(dark) };
        return toSeq(bound.Keys)
            .ToBidirectionalGraph(
                key => bound.Find(key).ToSeq().Bind(binding => binding.Sources(dark)).Map(Source)
                    .Filter(source => source != key && bound.ContainsKey(source))
                    .Map(source => new SEquatableEdge<ThemeKey>(key, source)),
                allowParallelEdges: false)
            .SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle))
            .Map(order => order.Rev().Fold(HashMap<ThemeKey, Fin<Unicolour>>(), (known, key) => known.Add(key,
                Resolve(key, known).MapFail(error => Fault.Of(RhinoReason.Invalid, key, inner: error)))))
            .Bind(static known => toSeq(known.AsIterable()).Traverse(static row => row.Value.Map(color => (row.Key, Color: ToColor(color)))).As())
            .Map(static rows => toHashMap(rows));

        Fin<Unicolour> Resolve(ThemeKey key, HashMap<ThemeKey, Fin<Unicolour>> known)
            => key is ThemeKey.Paint paint && hooked.Contains(paint.Member)
                ? Fault.Of(RhinoReason.Unsupported, paint.Member)
                : bound.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)).Bind(binding => binding.Resolved(source => Value(Source(source), known), dark, 0d));

        Fin<Unicolour> Value(ThemeKey key, HashMap<ThemeKey, Fin<Unicolour>> known) => known.Find(key).IfNone(() => live.Find(key).Map(ToUnicolour).ToFin(Fault.Of(RhinoReason.Missing, key)));
    }

    // --- [RESOLUTION]

    internal static IO<HashMap<ThemeKey, Unicolour>> HostPalette => IO.lift(static () => toHashMap(Live(s_settings).Map(static row => (row.Key, ToUnicolour(row.Color))))).OnMainThread;

    internal static Fin<Unicolour> Resolved(ColorBinding binding, Func<ThemeKey, Fin<Unicolour>> color, Unicolour ground, double floor)
        => binding.Resolved(
            key => key switch {
                ThemeKey.Ground => ground,
                ThemeKey.Setting setting => Try.lift(setting.Member.Read).Run().Map(ToUnicolour),
                ThemeKey.Entry or ThemeKey.Paint or ThemeKey.Widget => color(key with { Dark = None }),
            },
            ColorModifier.IsDark(ground),
            floor);

    internal static ThemeKey ViewportBackground { get; } = new ThemeKey.Setting(ColorSetting.Of(static () => AppearanceSettings.ViewportBackgroundColor));

    internal static Unicolour ToUnicolour(Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B, color.A / (double)byte.MaxValue);

    internal static Color ToColor(Unicolour color) {
        Rgb255 rgb = color.MapToRgbGamut().Rgb.Byte255;
        return Color.FromArgb(color.Alpha.A255, rgb.R, rgb.G, rgb.B);
    }

    // --- [SIGNALS]

    public static HostEvent<Unit> Changed { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static handler => ThemeSettings.ThemeChanged += handler, static handler => ThemeSettings.ThemeChanged -= handler,
                static react => (_, args) => react(args)).Signal()
            + AppSettings.Changed;

    // --- [DERIVATION]

    public static Func<ThemeKey, Option<ColorBinding>> Tinted(Unicolour neutral, Unicolour accent)
        => key => key switch {
            ThemeKey.Entry => Some<ColorBinding>(new ColorBinding.Inherit(key, [new ColorModifier.Tint(neutral, accent)])),
            ThemeKey.Paint or ThemeKey.Widget or ThemeKey.Setting or ThemeKey.Ground => None,
        };
}
