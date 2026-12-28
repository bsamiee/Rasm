using System.ComponentModel;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using QuikGraph;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.ApplicationSettings;
using Rhino.UI;
using Rhino.UI.Theme;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ThemeKey {
    public sealed record Entry(string Id) : ThemeKey {
        public bool Within(Func<ThemeZone, ThemeBase> element)
            => Zones.Exists(zone => Optional(element(zone.Live)).Exists(held => held.Enumerate().Any(entry => string.Equals($"{zone.Name}.{entry.Id}", Id, StringComparison.Ordinal))));
    }

    public sealed record Paint(PaintColor Member) : ThemeKey;

    public sealed record Widget(WidgetColor Member) : ThemeKey;

    public sealed record Setting : ThemeKey {
        private readonly Action<System.Drawing.Color> _write;

        private Setting(PropertyInfo member, MethodInfo getter, MethodInfo setter) {
            Member = member;
            Read = getter.CreateDelegate<Func<System.Drawing.Color>>();
            _write = setter.CreateDelegate<Action<System.Drawing.Color>>();
        }

        public PropertyInfo Member { get; }

        internal Func<System.Drawing.Color> Read { get; }

        public Preference<System.Drawing.Color> Preference => AppSettings.Setting(Read, _write);

        internal static Option<Setting> Find(MemberInfo? member)
            => member is PropertyInfo { GetMethod: { IsStatic: true } getter, SetMethod: { IsStatic: true } setter } property && property.PropertyType == typeof(System.Drawing.Color)
                ? Some(new Setting(property, getter, setter))
                : None;
    }

    public sealed record Ground : ThemeKey;

    internal static Seq<(string Name, ThemeZone Live)> Zones => [(nameof(ThemeSettings.Frame), ThemeSettings.Frame), (nameof(ThemeSettings.Content), ThemeSettings.Content)];

    public static Setting Of(Expression<Func<System.Drawing.Color>> member)
        => Setting.Find((member.Body as MemberExpression)?.Member).ToFin(Fault.Of(RhinoReason.Unsupported, $"{member.Body}")).ThrowIfFail();
}

public closed record ColorBinding {
    public sealed record Set(Unicolour Value) : ColorBinding;

    public sealed record Inherit(ThemeKey Source) : ColorBinding;

    public sealed record Pair(ColorBinding Light, ColorBinding Dark) : ColorBinding;

    public sealed record Contrasting(ColorBinding Test, double Ratio, ColorBinding Passing, ColorBinding Failing) : ColorBinding;

    public Seq<ColorModifier> Modifiers { get; init; }

    public static ColorBinding Ground { get; } = new Inherit(new ThemeKey.Ground());

    public static implicit operator ColorBinding(Unicolour value) => new Set(value);

    public static implicit operator ColorBinding(ThemeKey source) => new Inherit(source);

    public ColorBinding With(params Seq<ColorModifier> modifiers) => this with { Modifiers = Modifiers + modifiers };

    public Fin<Unicolour> Resolved(HashMap<ThemeKey, Unicolour> palette, Option<Unicolour> ground = default, double floor = 0d)
        => (ground || palette.Find(RhinoTheme.ViewportBackground)).ToFin(Fault.Of(RhinoReason.Missing, RhinoTheme.ViewportBackground)).Bind(under => Resolved(
            key => key switch {
                ThemeKey.Ground => under,
                ThemeKey.Setting setting => Try.lift(setting.Read).Run().Map(RhinoTheme.ToUnicolour),
                ThemeKey.Entry or ThemeKey.Paint or ThemeKey.Widget => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)),
            },
            ColorModifier.IsDark(under),
            floor));

    internal Seq<ThemeKey> Sources(bool dark)
        => (this switch {
            Set => Seq<ThemeKey>(),
            Inherit { Source: var source } => Seq(source),
            Pair pair => (dark ? pair.Dark : pair.Light).Sources(dark),
            Contrasting { Test: var test, Passing: var passing, Failing: var failing } =>
                new ThemeKey.Ground().Cons(test.Sources(dark) + passing.Sources(dark) + failing.Sources(dark)),
        }) + Modifiers.Bind(modifier => modifier.Sources(dark));

    internal Fin<Unicolour> Resolved(Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => (this switch {
            Set { Value: var color } => Fin.Succ(color),
            Inherit { Source: var source } => value(source),
            Pair pair => (dark ? pair.Dark : pair.Light).Resolved(value, dark, floor),
            Contrasting { Test: var test, Ratio: var ratio, Passing: var passing, Failing: var failing } =>
                from tested in test.Resolved(value, dark, floor)
                from ground in value(new ThemeKey.Ground())
                from chosen in (tested.Contrast(ground) >= ratio ? passing : failing).Resolved(value, dark, floor)
                select chosen,
        }).Bind(color => Modifiers.FoldM(color, (current, modifier) => modifier.Applied(current, value, dark, floor)).As());
}

public closed record ColorModifier {
    public sealed record Adjust : ColorModifier {
        public double Lightness { get; init; }
        public double Chroma { get; init; } = 1d;
        public double Hue { get; init; }
        public Option<double> Alpha { get; init; }
    }

    public sealed record Mix(ColorBinding Toward, double Amount) : ColorModifier;

    public sealed record Tint(Unicolour Neutral, Unicolour Accent) : ColorModifier {
        public Unicolour Of(Unicolour color) {
            Oklch tone = color.Oklch;
            Oklch hue = double.Abs(tone.C - Neutral.Oklch.C) <= double.Abs(tone.C - Accent.Oklch.C) ? Neutral.Oklch : Accent.Oklch;
            return new Unicolour(ColourSpace.Oklch, tone.L, hue.C, hue.H, color.Alpha.A);
        }
    }

    public sealed record Legible(double Ratio) : ColorModifier {
        public ThemeKey Against { get; init; } = new ThemeKey.Ground();
    }

    private static readonly Unicolour s_white = new(ColourSpace.Oklch, 1d, 0d, 0d);
    private static readonly Unicolour s_black = new(ColourSpace.Oklch, 0d, 0d, 0d);

    public static bool IsDark(Unicolour ground) => ground.Contrast(s_white) > ground.Contrast(s_black);

    internal Seq<ThemeKey> Sources(bool dark)
        => this switch {
            Adjust or Tint => [],
            Mix { Toward: var toward } => toward.Sources(dark),
            Legible { Against: var against } => [against],
        };

    internal Fin<Unicolour> Applied(Unicolour color, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => this switch {
            Adjust adjust => new Unicolour(ColourSpace.Oklch, color.Oklch.L + adjust.Lightness, color.Oklch.C * adjust.Chroma,
                Euclid.Modulus(color.Oklch.H + adjust.Hue, 360d), adjust.Alpha.IfNone(color.Alpha.A)),
            Mix { Toward: var toward, Amount: var amount } => toward.Resolved(value, dark, floor).Map(target => color.Mix(target, ColourSpace.Oklch, amount)),
            Tint tint => tint.Of(color),
            Legible { Against: var against, Ratio: var ratio } => value(against).Map(ground => Lifted(color, ground, double.Max(ratio, floor))),
        };

    private static Unicolour Lifted(Unicolour color, Unicolour against, double ratio)
        => color.Contrast(against) >= ratio ? color : Lightened(color, (IsDark(against) ? Seq(1d, 0d) : Seq(0d, 1d))
            .Choose(extreme => Bisection.TryFindRoot(
                    lightness => Lightened(color, lightness).Contrast(against) - ratio,
                    double.Min(color.Oklch.L, extreme), double.Max(color.Oklch.L, extreme), accuracy: 1e-4, maxIterations: 64, out double root)
                ? Some(root)
                : None)
            .Head
            .IfNone(() => Lightened(color, 1d).Contrast(against) >= Lightened(color, 0d).Contrast(against) ? 1d : 0d));

    private static Unicolour Lightened(Unicolour color, double lightness) => new(ColourSpace.Oklch, lightness, color.Oklch.C, color.Oklch.H, color.Alpha.A);
}

public sealed record RhinoTheme(string Name) {
    private static readonly Seq<ThemeKey.Setting> s_settings = toSeq(typeof(AppearanceSettings).Assembly.GetExportedTypes()
        .Where(static type => string.Equals(type.Namespace, typeof(AppearanceSettings).Namespace, StringComparison.Ordinal))
        .SelectMany(static type => type.GetProperties(BindingFlags.Public | BindingFlags.Static))).Choose(ThemeKey.Setting.Find).Strict();

    public Func<ThemeKey, Option<ColorBinding>> Colors { get; init; } = static _ => None;

    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    public Seq<ThemeKey.Setting> Settings { get; init; } = s_settings;

    public static Preference<Option<string>> Current { get; } =
        Preference.Of(
            IO.lift(static () => SettingsNode.Current).Bind(static node => Stored(node).Read),
            static name => IO.lift(static () => SettingsNode.Current).Bind(node => Stored(node).Store(name)));

    private static Preference<Option<string>> Stored(SettingsNode node) => Preference.Stored<string>(node with { Hidden = true }, new Key.Named(nameof(RhinoTheme)));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern System.Drawing.Color? GetPaintColorHook([UnsafeAccessorType("Rhino.UI.ThemeSettings, Rhino.UI")] object? owner, PaintColor paintColor);

    // --- [LISTING]

    private static readonly Atom<Seq<(object Owner, Seq<RhinoTheme> Themes)>> s_listed = Atom(Seq<(object Owner, Seq<RhinoTheme> Themes)>());

    [Description("Themes the plug-ins of this Rhino follow, by name")]
    public static Seq<RhinoTheme> Listed => toSeq(s_listed.Value.Bind(static owner => owner.Themes).DistinctBy(static theme => theme.Name, StringComparer.Ordinal)).Strict();

    [Description("The theme worn, where a plug-in lists it")]
    public static Preference<Option<RhinoTheme>> Chosen { get; } = Preference.Of(
        IO.lift(static () => Listed).Bind(static listed => listed.IsEmpty ? IO.pure(Option<RhinoTheme>.None)
            : Current.Read.Map(name => name.Bind(named => listed.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal))))),
        static choice => IO.lift(() => Fault.Unless(choice.ForAll(static theme => Listed.Exists(listed => listed == theme)), RhinoReason.Missing, choice))
            .Bind(_ => Current.Write(choice.Map(static theme => theme.Name))),
        Some(Current.Signal));

    // --- [APPLICATION]

    public IO<IO<Unit>> Apply => Preference.Swap(Appearance.DarkMode.Read.Bind(dark => PaletteFor(dark).Bind(palette => Swapped(palette, dark))).Cons(Overrides.Add(Current.Swap(Name))));

    public IO<Unit> Hold => Scopes.Owned(Painted(Overrides.Add(Current.Swap(Name)))).Map(unit).Scoped();

    public static IO<Unit> Following(Seq<RhinoTheme> themes)
        => Scopes.Owned(
            from scope in IO.env
            let owner = new object()
            from listed in Scopes.Acquired(s_listed.SwapIO(held => held.Add((owner, themes))),
                _ => s_listed.SwapIO(held => held.Filter(row => !ReferenceEquals(row.Owner, owner)).Strict()).Map(unit))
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

    private IO<bool> ColorsFor(bool dark) => PaletteFor(dark).Bind(palette => Scopes.Acquired(Swapped(palette, dark), static restore => restore)).Map(_ => dark);

    private static IO<IO<Unit>> Swapped(HashMap<ThemeKey, System.Drawing.Color> palette, bool dark)
        => Preference.Swap(toSeq(palette.AsIterable()).Map(row => row.Key switch {
            ThemeKey.Entry entry => Preference.Stored<System.Drawing.Color>(s_keys, new Key.Named(entry.Id)).Swap(Some(row.Value)),
            ThemeKey.Paint paint => Moded(dark, AppSettings.Setting(
                () => AppearanceSettings.GetPaintColor(paint.Member), held => AppearanceSettings.SetPaintColor(paint.Member, held, forceUiUpdate: true)).Swap(row.Value)),
            ThemeKey.Widget widget => Moded(dark, AppSettings.Setting(
                () => AppearanceSettings.GetWidgetColor(widget.Member), held => AppearanceSettings.SetWidgetColor(widget.Member, held, forceUiUpdate: true)).Swap(row.Value)),
            ThemeKey.Setting setting => Moded(dark, setting.Preference.Swap(row.Value)),
            ThemeKey.Ground ground => IO.fail<IO<Unit>>(Fault.Of(RhinoReason.Unsupported, ground)),
        }));

    private static IO<IO<Unit>> Moded(bool dark, IO<IO<Unit>> swap) => swap.Map(restore => Appearance.DarkMode.Read.Bind(live => when(live == dark, restore).As()));

    private static readonly SettingsNode s_keys = SettingsNode.Application.Child("UI").Child(nameof(ThemeSettings));

    // --- [PALETTE]

    private static readonly Seq<PaintColor> s_paints = toSeq(Enum.GetValues<PaintColor>()).Distinct().Strict();
    private static readonly Seq<WidgetColor> s_widgets = toSeq(Enum.GetValues<WidgetColor>()).Distinct().Strict();

    public IO<HashMap<ThemeKey, System.Drawing.Color>> Palette => Appearance.DarkMode.Read.Bind(PaletteFor);

    private IO<HashMap<ThemeKey, System.Drawing.Color>> PaletteFor(bool dark)
        => (from live in IO.lift(() => toHashMap(Live(Settings)))
            let bound = toHashMap(toSeq(live.Keys).Choose(key => Colors(key).Map(binding => (key, binding))))
            from hooked in Calls.Scoped(() => toHashSet(toSeq(bound.Keys).Choose(static key =>
                key is ThemeKey.Paint { Member: var member } && GetPaintColorHook(owner: null, member) is not null ? Some(member) : None)))
            from solved in IO.lift(Solved(bound, live, hooked, dark))
            select solved).OnMainThread;

    private static Seq<(ThemeKey Key, System.Drawing.Color Color)> Live(Seq<ThemeKey.Setting> settings)
        => ThemeKey.Zones.Bind(static zone => toSeq(zone.Live.Enumerate())
               .Choose(entry => entry.Value is Color color
                   ? Some((Key: (ThemeKey)new ThemeKey.Entry($"{zone.Name}.{entry.Id}"), Color: System.Drawing.Color.FromArgb(color.ToArgb())))
                   : None))
            + s_paints.Map(static member => (Key: (ThemeKey)new ThemeKey.Paint(member), Color: AppearanceSettings.GetPaintColor(member)))
            + s_widgets.Map(static member => (Key: (ThemeKey)new ThemeKey.Widget(member), Color: AppearanceSettings.GetWidgetColor(member)))
            + settings.Distinct().Map(static setting => (Key: (ThemeKey)setting, Color: setting.Read()));

    private static Fin<HashMap<ThemeKey, System.Drawing.Color>> Solved(
        HashMap<ThemeKey, ColorBinding> bound, HashMap<ThemeKey, System.Drawing.Color> live, HashSet<PaintColor> hooked, bool dark) {
        static ThemeKey Source(ThemeKey key) => key is ThemeKey.Ground ? ViewportBackground : key;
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

    public static IO<HashMap<ThemeKey, Unicolour>> HostPalette => IO.lift(static () => toHashMap(Live(s_settings).Map(static row => (row.Key, ToUnicolour(row.Color))))).OnMainThread;

    public static ThemeKey ViewportBackground { get; } = ThemeKey.Of(static () => AppearanceSettings.ViewportBackgroundColor);

    public static Unicolour ToUnicolour(System.Drawing.Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B, color.A / (double)byte.MaxValue);

    public static Unicolour ToUnicolour(Rhino.Display.Color4f color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    public static Rhino.Display.Color4f ToColor4f(Unicolour color) => new((float)color.Rgb.R, (float)color.Rgb.G, (float)color.Rgb.B, (float)color.Alpha.A);

    public static System.Drawing.Color ToColor(Unicolour color) {
        Rgb255 rgb = color.MapToRgbGamut().Rgb.Byte255;
        return System.Drawing.Color.FromArgb(color.Alpha.A255, rgb.R, rgb.G, rgb.B);
    }

    public static Func<ThemeKey, Option<ColorBinding>> Tinted(Unicolour neutral, Unicolour accent)
        => key => key switch {
            ThemeKey.Entry => Some<ColorBinding>(new ColorBinding.Inherit(key) { Modifiers = [new ColorModifier.Tint(neutral, accent)] }),
            ThemeKey.Paint or ThemeKey.Widget or ThemeKey.Setting or ThemeKey.Ground => None,
        };

    // --- [SIGNALS]

    public static HostEvent<Unit> Changed { get; } =
        HostEvent.Of(static handler => ThemeSettings.ThemeChanged += handler, static handler => ThemeSettings.ThemeChanged -= handler)
            + AppSettings.Changed;
}
