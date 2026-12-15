using System.Drawing;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using MathNet.Numerics.RootFinding;
using QuikGraph;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino.ApplicationSettings;
using Rhino.Runtime;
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

public sealed record ColorSetting(PropertyInfo Member) {
    public Preference<Color> Preference
        => Settings.Preference.Of(
            IO.lift(() => Member.GetValue(obj: null) is Color color ? Fin.Succ(color) : Fault.Of(RhinoReason.Mismatched, Member)),
            color => IO.lift(() => Member.SetValue(obj: null, color)),
            Some(AppSettings.Changed));

    public static ColorSetting Of(Expression<Func<Color>> member)
        => member.Body switch {
            MemberExpression { Member: PropertyInfo { GetMethod.IsStatic: true, SetMethod: not null } property } => new(property),
            var body => throw new ArgumentException($"{body} names no static color property with a setter", nameof(member)),
        };
}

public closed record ThemeKey {
    public Option<bool> Dark { get; init; }

    public sealed record Entry(Zone Zone, string Id) : ThemeKey {
        public bool Within(Func<ThemeZone, ThemeBase> element) => element(Zone.Live()).Enumerate().Any(entry => string.Equals(entry.Id, Id, StringComparison.Ordinal));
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

    internal Seq<ThemeKey> Sources
        => this switch {
            Set { Modifiers: var modifiers } => modifiers.Bind(static modifier => modifier.Sources),
            Inherit { Source: var source, Modifiers: var modifiers } => source.Cons(modifiers.Bind(static modifier => modifier.Sources)),
            Pair { Light: var light, Dark: var shade } => light.Sources + shade.Sources,
            Contrasting { Test: var test, Passing: var passing, Failing: var failing } => new ThemeKey.Ground().Cons(test.Sources + passing.Sources + failing.Sources),
        };

    internal Fin<Unicolour> Resolved(Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => (this, dark) switch {
            (Set { Value: var color, Modifiers: var modifiers }, _) => Modified(color, modifiers, value, dark, floor),
            (Inherit { Source: var source, Modifiers: var modifiers }, _) => value(source).Bind(color => Modified(color, modifiers, value, dark, floor)),
            (Pair { Dark: var shade }, true) => shade.Resolved(value, dark, floor),
            (Pair { Light: var light }, false) => light.Resolved(value, dark, floor),
            (Contrasting { Test: var test, Ratio: var ratio, Passing: var passing, Failing: var failing }, _) =>
                from tested in test.Resolved(value, dark, floor)
                from ground in value(new ThemeKey.Ground())
                from chosen in ((tested.Contrast(ground) - ratio) switch {
                    >= 0d => passing,
                    _ => failing,
                }).Resolved(value, dark, floor)
                select chosen,
        };

    private static Fin<Unicolour> Modified(Unicolour color, Seq<ColorModifier> modifiers, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => modifiers.FoldM(color, (current, modifier) => modifier.Applied(current, value, dark, floor)).As();
}

[SmartEnum]
public sealed partial class ColorChannel {
    public static readonly ColorChannel Lightness = new(static (color, delta) => new Unicolour(ColourSpace.Oklch, color.Oklch.L + delta, color.Oklch.C, color.Oklch.H, color.Alpha.A));
    public static readonly ColorChannel Chroma = new(static (color, factor) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C * factor, color.Oklch.H, color.Alpha.A));
    public static readonly ColorChannel Hue = new(static (color, degrees) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C, (color.Oklch.H + degrees) % 360d, color.Alpha.A));
    public static readonly ColorChannel Alpha = new(static (color, alpha) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C, color.Oklch.H, alpha));

    [UseDelegateFromConstructor]
    public partial Unicolour Apply(Unicolour color, double amount);
}

public closed record ColorModifier {

    // --- [CASES]

    public sealed record Adjust(ColorChannel Channel, double Amount) : ColorModifier;

    public sealed record Mix(ColorBinding Toward, double Amount) : ColorModifier;

    public sealed record Tint(Unicolour Neutral, Unicolour Accent) : ColorModifier {
        public Unicolour Of(Unicolour color)
            => (double.Abs(color.Oklch.C - Neutral.Oklch.C) - double.Abs(color.Oklch.C - Accent.Oklch.C)) switch {
                <= 0d => Toned(color, Neutral),
                _ => Toned(color, Accent),
            };

        private static Unicolour Toned(Unicolour color, Unicolour hue) => new(ColourSpace.Oklch, color.Oklch.L, hue.Oklch.C, hue.Oklch.H, color.Alpha.A);
    }

    public sealed record Legible(ThemeKey Against, double Ratio) : ColorModifier;

    // --- [RESOLUTION]

    private const double ContrastAccuracy = 1e-4;
    private const int ContrastIterations = 64;

    private static readonly Unicolour s_white = new(ColourSpace.Oklch, 1d, 0d, 0d);
    private static readonly Unicolour s_black = new(ColourSpace.Oklch, 0d, 0d, 0d);

    internal static bool IsDark(Unicolour ground) => ground.Contrast(s_white) > ground.Contrast(s_black);

    internal Seq<ThemeKey> Sources
        => this switch {
            Adjust or Tint => [],
            Mix { Toward: var toward } => toward.Sources,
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
                        double.Min(color.Oklch.L, extreme), double.Max(color.Oklch.L, extreme), ContrastAccuracy, ContrastIterations, out double root)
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
            static name => IO.lift(static () => SettingsNode.Current).Bind(node => Stored(node).Write(name)));

    private static Preference<Option<string>> Stored(SettingsNode node) => Preference.Stored<string>(new PreferenceSource.Node(node, Hidden: true), new Key.Named(nameof(RhinoTheme)));

    // --- [HOST_SETTINGS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern Color? GetPaintColorHook([UnsafeAccessorType("Rhino.UI.ThemeSettings, Rhino.UI")] object? owner, PaintColor paintColor);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_SettingId")]
    private static extern string SettingId(ThemeBase zone);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    internal static extern string Combine(ThemeBase? owner, string parentId, string childId);

    // --- [LISTING]

    private static readonly Atom<Seq<RhinoTheme>> s_listed = Atom(Seq<RhinoTheme>());

    public static IO<Seq<RhinoTheme>> Listed => s_listed.ValueIO;

    // --- [APPLICATION]

    public IO<IO<Unit>> Apply => Preference.Swap(Seq(Colored.Map(static colored => colored.Restore)) + Overrides + Seq(Current.Swap(Name)));

    public IO<Unit> Hold => Painted(Overrides + Seq(Current.Swap(Name))).Scoped();

    public static IO<Unit> Following(Seq<RhinoTheme> themes)
        => (from listed in s_listed.SwapIO(held => held + themes)
            from unlisted in Products.Released(s_listed.SwapIO(held => held.Filter(theme => !themes.Exists(added => ReferenceEquals(added, theme)))).Map(static _ => unit))
            from slot in IO.lift(static () => Ref(Option<Owned<string>>.None))
            from loaded in Selected(themes, slot)
            from followed in Current.Changed(_ => Selected(themes, slot).Scoped())
            select unit).Scoped();

    private static IO<Unit> Selected(Seq<RhinoTheme> themes, Ref<Option<Owned<string>>> slot)
        => from name in Current.Read
           from moved in unless(slot.Value.Exists(held => name.Exists(named => string.Equals(held.Value, named, StringComparison.Ordinal))),
               Products.Clear(slot) >> name.Bind(named => themes.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal)))
                   .Traverse(theme => Products.Replace(slot, theme.Painted(theme.Overrides).Map(_ => theme.Name))).As().Map(unit)).As()
           select unit;

    private IO<Unit> Painted(Seq<IO<IO<Unit>>> swaps)
        => from latest in IO.lift(static () => Ref(Option<Owned<(bool Dark, IO<Unit> Restore)>>.None))
           from colored in Products.Replace(latest, Colored)
           from held in Preference.Swap(swaps).Bind(Products.Released).Catch(error => Restored(latest) >> IO.fail<Unit>(error))
           from released in Products.Released(Restored(latest))
           from followed in Changed.Within(_ => Switched(latest))
           select unit;

    private IO<(bool Dark, IO<Unit> Restore)> Colored
        => from dark in Running
           from palette in PaletteFor(dark)
           from restore in Preference.Swap(Swaps(palette))
           select (dark, restore);

    private IO<Unit> Switched(Ref<Option<Owned<(bool Dark, IO<Unit> Restore)>>> latest)
        => from dark in Running
           from current in Current.Read
           let held = latest.Value
           from switched in when(current.Exists(named => string.Equals(named, Name, StringComparison.Ordinal)) && held.Exists(owned => owned.Value.Dark != dark),
               Restored(latest) >> Products.Replace(latest, Colored).Map(static _ => unit)).As()
           select switched;

    private static IO<Unit> Restored(Ref<Option<Owned<(bool Dark, IO<Unit> Restore)>>> latest)
        => IO.lift(() => latest.Value).Bind(static held => held.Match(Some: static owned => owned.Value.Restore, None: static () => IO.pure(unit)));

    private static Seq<IO<IO<Unit>>> Swaps(HashMap<ThemeKey, Color> palette)
        => toSeq(palette.AsIterable()).Map(static row => row.Key switch {
            ThemeKey.Entry entry => Keyed(entry).Bind(stored => stored.Swap(Some(row.Value))),
            ThemeKey.Paint paint => Moded(paint, Preference.Of(
                IO.lift(() => AppearanceSettings.GetPaintColor(paint.Member)),
                held => IO.lift(() => AppearanceSettings.SetPaintColor(paint.Member, held, forceUiUpdate: true))).Swap(row.Value)),
            ThemeKey.Widget widget => Moded(widget, Preference.Of(
                IO.lift(() => AppearanceSettings.GetWidgetColor(widget.Member)),
                held => IO.lift(() => AppearanceSettings.SetWidgetColor(widget.Member, held, forceUiUpdate: true))).Swap(row.Value)),
            ThemeKey.Setting setting => Moded(setting, setting.Member.Preference.Swap(row.Value)),
            ThemeKey.Ground ground => IO.fail<IO<Unit>>(Fault.Of(RhinoReason.Unsupported, ground)),
        });

    private static IO<IO<Unit>> Moded(ThemeKey key, IO<IO<Unit>> swap) => swap.Map(restore => Running.Bind(dark => when(key.Dark.ForAll(mode => mode == dark), restore).As()));

    private static readonly SettingsNode s_keys = SettingsNode.Application.Child("UI").Child(nameof(ThemeSettings));

    private static IO<bool> Running => IO.lift(static () => HostUtils.RunningInDarkMode);

    private static IO<Preference<Option<Color>>> Keyed(ThemeKey.Entry key)
        => Products.Scoped(() => Combine(owner: null, SettingId(key.Zone.Live()), key.Id)).Map(static name => Preference.Stored<Color>(s_keys, new Key.Named(name)));

    // --- [PALETTE]

    public IO<HashMap<ThemeKey, Color>> Palette => Running.Bind(PaletteFor);

    private IO<HashMap<ThemeKey, Color>> PaletteFor(bool dark) => Live(dark, Settings).Bind(live => IO.lift(Resolved(live.Values, live.Hooked, dark)));

    private static IO<(HashMap<ThemeKey, Color> Values, HashSet<PaintColor> Hooked)> Live(bool dark, Seq<ColorSetting> settings)
        => from hooked in Products.Scoped(static () => toHashSet(Enum.GetValues<PaintColor>().Where(static member => GetPaintColorHook(owner: null, member) is not null)))
           from values in IO.lift(() => toHashMap((
                   toSeq(Zone.Items).Bind(static zone => Entries(zone).Map(entry => (Key: (ThemeKey)new ThemeKey.Entry(zone, entry.Id), entry.Color)))
                   + (toSeq(Enum.GetValues<PaintColor>()).Map(static ThemeKey (member) => new ThemeKey.Paint(member))
                       + toSeq(Enum.GetValues<WidgetColor>()).Map(static ThemeKey (member) => new ThemeKey.Widget(member))
                       + settings.Map(static ThemeKey (setting) => new ThemeKey.Setting(setting)))
                       .Choose(static key => Shown(key).Map(color => (Key: key, Color: color))))
               .Map(row => (row.Key with { Dark = Some(dark) }, row.Color))))
           select (values, hooked);

    private static Seq<(string Id, Color Color)> Entries(Zone zone)
        => toSeq(zone.Live().Enumerate()).Choose(static entry => entry.Value is Eto.Drawing.Color color ? Some((entry.Id, Color.FromArgb(color.ToArgb()))) : None);

    private static Option<Color> Shown(ThemeKey key)
        => key switch {
            ThemeKey.Entry entry => Entries(entry.Zone).Find(held => string.Equals(held.Id, entry.Id, StringComparison.Ordinal)).Map(static held => held.Color),
            ThemeKey.Paint paint => AppearanceSettings.GetPaintColor(paint.Member),
            ThemeKey.Widget widget => AppearanceSettings.GetWidgetColor(widget.Member),
            ThemeKey.Setting setting => setting.Member.Member.GetValue(obj: null) is Color color ? Some(color) : None,
            ThemeKey.Ground => None,
        };

    private Fin<HashMap<ThemeKey, Color>> Resolved(HashMap<ThemeKey, Color> live, HashSet<PaintColor> hooked, bool dark)
        => Solved(toHashMap(toSeq(live.Keys).Choose(key => (Colors(key) || Colors(key with { Dark = None })).Map(binding => (key, binding)))), live, hooked, dark);

    private static Fin<HashMap<ThemeKey, Color>> Solved(HashMap<ThemeKey, ColorBinding> bound, HashMap<ThemeKey, Color> live, HashSet<PaintColor> hooked, bool dark)
        => toSeq(bound.Keys)
            .ToBidirectionalGraph(
                key => bound[key].Sources
                    .Map(source => source with { Dark = source.Dark || key.Dark })
                    .Filter(source => source != key && bound.ContainsKey(source))
                    .Map(source => new SEquatableEdge<ThemeKey>(key, source)),
                allowParallelEdges: false)
            .SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle))
            .Map(order => order.Rev().Fold(HashMap<ThemeKey, Fin<Unicolour>>(), (known, key) =>
                known.Add(key, Step(bound, live, hooked, dark, key, known).MapFail(error => Fault.Of(RhinoReason.Invalid, key, inner: error)))))
            .Bind(static known => toSeq(known.AsIterable()).Traverse(static row => row.Value.Map(color => (row.Key, Color: ToColor(color)))).As())
            .Map(static rows => toHashMap(rows));

    private static Fin<Unicolour> Step(
        HashMap<ThemeKey, ColorBinding> bound, HashMap<ThemeKey, Color> live, HashSet<PaintColor> hooked, bool dark, ThemeKey key, HashMap<ThemeKey, Fin<Unicolour>> known)
        => key switch {
            ThemeKey.Paint { Member: var member } when hooked.Contains(member) => Fault.Of(RhinoReason.Unsupported, member),
            ThemeKey.Entry or ThemeKey.Paint or ThemeKey.Widget or ThemeKey.Setting or ThemeKey.Ground
                => bound[key].Resolved(source => Value(live, known, source with { Dark = source.Dark || key.Dark }), dark, 0d),
        };

    private static Fin<Unicolour> Value(HashMap<ThemeKey, Color> live, HashMap<ThemeKey, Fin<Unicolour>> known, ThemeKey key)
        => known.Find(key).IfNone(() => live.Find(key).Map(ToUnicolour).ToFin(Fault.Of(RhinoReason.Missing, key)));

    // --- [RESOLUTION]

    internal static IO<HashMap<ThemeKey, Unicolour>> HostPalette
        => from dark in Running
           from live in Live(dark, s_settings)
           select toHashMap(toSeq(live.Values.AsIterable()).Map(static row => (row.Key with { Dark = None }, ToUnicolour(row.Value))));

    internal static Fin<Unicolour> Resolved(ColorBinding binding, Func<ThemeKey, Fin<Unicolour>> color, Unicolour ground, double floor)
        => binding.Resolved(
            key => key switch {
                ThemeKey.Ground => ground,
                ThemeKey.Setting => Live(key),
                ThemeKey.Entry or ThemeKey.Paint or ThemeKey.Widget => color(key with { Dark = None }),
            },
            ColorModifier.IsDark(ground),
            floor);

    internal static ThemeKey ViewportBackground { get; } = new ThemeKey.Setting(ColorSetting.Of(static () => AppearanceSettings.ViewportBackgroundColor));

    internal static IO<Color> InViewport(ColorBinding binding)
        => IO.lift(() => from ground in Live(ViewportBackground)
                         from color in Resolved(binding, Live, ground, 0d)
                         select ToColor(color));

    internal static Unicolour ToUnicolour(Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B, color.A / (double)byte.MaxValue);

    internal static Color ToColor(Unicolour color) {
        Rgb255 rgb = color.MapToRgbGamut().Rgb.Byte255;
        return Color.FromArgb(color.Alpha.A255, rgb.R, rgb.G, rgb.B);
    }

    private static Fin<Unicolour> Live(ThemeKey key) => Shown(key).Map(ToUnicolour).ToFin(Fault.Of(RhinoReason.Missing, key));

    // --- [SIGNALS]

    public static HostEvent<Unit> Changed { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static handler => ThemeSettings.ThemeChanged += handler, static handler => ThemeSettings.ThemeChanged -= handler, static react => (_, args) => react(args)).Signal
            + AppSettings.Changed;

    // --- [DERIVATION]

    public static Func<ThemeKey, Option<ColorBinding>> Tinted(Unicolour neutral, Unicolour accent)
        => key => key switch {
            ThemeKey.Entry => Some<ColorBinding>(new ColorBinding.Inherit(key, [new ColorModifier.Tint(neutral, accent)])),
            ThemeKey.Paint or ThemeKey.Widget or ThemeKey.Setting or ThemeKey.Ground => None,
        };
}
