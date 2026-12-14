using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using MathNet.Numerics.RootFinding;
using QuikGraph;
using Rasm.RhinoCommon.Blocks;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;
using Rhino.UI.Theme;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Zone {
    public static readonly Zone Frame = new(static () => ThemeSettings.Frame);
    public static readonly Zone Content = new(static () => ThemeSettings.Content);

    public Func<ThemeZone> Live { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ThemeKey {
    public Option<bool> Dark { get; init; }

    public sealed record Entry(Zone Zone, string Id) : ThemeKey {
        public bool Within(Func<ThemeZone, ThemeBase> element)
            => element(Zone.Live()).Enumerate().Any(entry => string.Equals(entry.Id, Id, StringComparison.Ordinal));
    }

    public sealed record Paint(PaintColor Member) : ThemeKey;

    public sealed record Widget(WidgetColor Member) : ThemeKey;

    public sealed record Setting(Type Owner, string Member) : ThemeKey;

    public sealed record Ground : ThemeKey;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ColorBinding {

    // --- [CASES]

    public sealed record Set(Unicolour Value) : ColorBinding {
        public Seq<ColorModifier> Modifiers { get; init; }
    }

    public sealed record Inherit(ThemeKey Source, Seq<ColorModifier> Modifiers) : ColorBinding;

    public sealed record Pair(ColorBinding Light, ColorBinding Dark) : ColorBinding;

    public sealed record Contrasting(ColorBinding Test, double Ratio, ColorBinding Passing, ColorBinding Failing) : ColorBinding;

    // --- [COMPOSITION]

    public ColorBinding With(params Seq<ColorModifier> modifiers)
        => Switch<Seq<ColorModifier>, ColorBinding>(
            modifiers,
            set: static (added, set) => set with { Modifiers = set.Modifiers + added },
            inherit: static (added, inherit) => inherit with { Modifiers = inherit.Modifiers + added },
            pair: static (added, pair) => new Pair(pair.Light.With(added), pair.Dark.With(added)),
            contrasting: static (added, contrasting) => contrasting with { Passing = contrasting.Passing.With(added), Failing = contrasting.Failing.With(added) });

    // --- [RESOLUTION]

    internal Seq<ThemeKey> Sources
        => Switch(
            set: static set => set.Modifiers.Bind(static modifier => modifier.Sources),
            inherit: static inherit => inherit.Source.Cons(inherit.Modifiers.Bind(static modifier => modifier.Sources)),
            pair: static pair => pair.Light.Sources + pair.Dark.Sources,
            contrasting: static contrasting => new ThemeKey.Ground().Cons(contrasting.Test.Sources + contrasting.Passing.Sources + contrasting.Failing.Sources));

    internal Fin<Unicolour> Resolved(Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => Switch(
            (Value: value, Dark: dark, Floor: floor),
            set: static (state, set) => Modified(set.Value, set.Modifiers, state.Value, state.Dark, state.Floor),
            inherit: static (state, inherit) => state.Value(inherit.Source).Bind(color => Modified(color, inherit.Modifiers, state.Value, state.Dark, state.Floor)),
            pair: static (state, pair) => (state.Dark ? pair.Dark : pair.Light).Resolved(state.Value, state.Dark, state.Floor),
            contrasting: static (state, contrasting) =>
                from test in contrasting.Test.Resolved(state.Value, state.Dark, state.Floor)
                from ground in state.Value(new ThemeKey.Ground())
                from chosen in (test.Contrast(ground) >= contrasting.Ratio ? contrasting.Passing : contrasting.Failing).Resolved(state.Value, state.Dark, state.Floor)
                select chosen);

    private static Fin<Unicolour> Modified(Unicolour color, Seq<ColorModifier> modifiers, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => modifiers.FoldM(color, (current, modifier) => modifier.Applied(current, value, dark, floor)).As();
}

[SmartEnum]
public sealed partial class ColorChannel {
    public static readonly ColorChannel Lightness = new(static (color, delta) => Oklch(color, (lightness, chroma, hue) => (lightness + delta, chroma, hue)));
    public static readonly ColorChannel Chroma = new(static (color, factor) => Oklch(color, (lightness, chroma, hue) => (lightness, chroma * factor, hue)));
    public static readonly ColorChannel Hue = new(static (color, degrees) => Oklch(color, (lightness, chroma, hue) => (lightness, chroma, (hue + degrees) % 360d)));
    public static readonly ColorChannel Alpha = new(static (color, alpha) => new Unicolour(ColourSpace.Oklch, color.Oklch.L, color.Oklch.C, color.Oklch.H, alpha));

    [UseDelegateFromConstructor]
    public partial Unicolour Apply(Unicolour color, double amount);

    private static Unicolour Oklch(Unicolour color, Func<double, double, double, (double L, double C, double H)> change)
        => change(color.Oklch.L, color.Oklch.C, color.Oklch.H) switch {
            var (lightness, chroma, hue) => new Unicolour(ColourSpace.Oklch, lightness, chroma, hue, color.Alpha.A),
        };
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ColorModifier {

    // --- [CASES]

    public sealed record Adjust(ColorChannel Channel, double Amount) : ColorModifier;

    public sealed record Mix(ColorBinding Toward, double Amount) : ColorModifier;

    public sealed record Tint(Unicolour Neutral, Unicolour Accent) : ColorModifier;

    public sealed record Legible(ThemeKey Against, double Ratio) : ColorModifier;

    // --- [RESOLUTION]

    private const double ContrastAccuracy = 1e-4;
    private const int ContrastIterations = 64;

    private static readonly Unicolour s_white = new(ColourSpace.Oklch, 1d, 0d, 0d);
    private static readonly Unicolour s_black = new(ColourSpace.Oklch, 0d, 0d, 0d);

    internal static bool IsDark(Unicolour ground) => ground.Contrast(s_white) > ground.Contrast(s_black);

    internal Seq<ThemeKey> Sources
        => Switch(
            adjust: static _ => Seq<ThemeKey>(),
            mix: static mix => mix.Toward.Sources,
            tint: static _ => Seq<ThemeKey>(),
            legible: static legible => Seq(legible.Against));

    internal Fin<Unicolour> Applied(Unicolour color, Func<ThemeKey, Fin<Unicolour>> value, bool dark, double floor)
        => Switch(
            (Color: color, Value: value, Dark: dark, Floor: floor),
            adjust: static (state, adjust) => adjust.Channel.Apply(state.Color, adjust.Amount),
            mix: static (state, mix) => mix.Toward.Resolved(state.Value, state.Dark, state.Floor).Map(toward => state.Color.Mix(toward, ColourSpace.Oklch, mix.Amount)),
            tint: static (state, tint) => (Math.Abs(state.Color.Oklch.C - tint.Neutral.Oklch.C) <= Math.Abs(state.Color.Oklch.C - tint.Accent.Oklch.C) ? tint.Neutral : tint.Accent) switch {
                var hue => new Unicolour(ColourSpace.Oklch, state.Color.Oklch.L, hue.Oklch.C, hue.Oklch.H, state.Color.Alpha.A),
            },
            legible: static (state, legible) => state.Value(legible.Against).Map(against => Lifted(state.Color, against, Math.Max(legible.Ratio, state.Floor))));

    private static Unicolour Lifted(Unicolour color, Unicolour against, double ratio)
        => color.Contrast(against) >= ratio
            ? color
            : Lightened(color, (IsDark(against) ? Seq(1d, 0d) : Seq(0d, 1d))
                .Choose(extreme => Bisection.TryFindRoot(lightness => Lightened(color, lightness).Contrast(against) - ratio, Math.Min(color.Oklch.L, extreme), Math.Max(color.Oklch.L, extreme), ContrastAccuracy, ContrastIterations, out double root)
                    ? Some(root)
                    : None)
                .Head
                .IfNone(() => Lightened(color, 1d).Contrast(against) >= Lightened(color, 0d).Contrast(against) ? 1d : 0d));

    private static Unicolour Lightened(Unicolour color, double lightness)
        => new(ColourSpace.Oklch, lightness, color.Oklch.C, color.Oklch.H, color.Alpha.A);
}

public sealed record RhinoTheme(string Name) {

    // --- [DECLARATIONS]

    public Func<ThemeKey, Option<ColorBinding>> Colors { get; init; } = static _ => None;

    public Seq<IO<IO<Unit>>> Overrides { get; init; }

    private static readonly Memo<Preference<Option<string>>> s_stored = memo(static () => Preference.Setting(SettingsNode.Current, nameof(RhinoTheme), hidden: true));

    public static Preference<Option<string>> Current { get; } =
        Preference.Of(IO.lift(static () => s_stored.Value).Bind(static stored => stored.Read), static name => IO.lift(static () => s_stored.Value).Bind(stored => stored.Write(name)));

    // --- [HOST_SETTINGS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern Color? GetPaintColorHook([UnsafeAccessorType("Rhino.UI.ThemeSettings, Rhino.UI")] object? owner, PaintColor paintColor);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_SettingId")]
    private static extern string SettingId(ThemeBase zone);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    internal static extern string Combine(ThemeBase? owner, string parentId, string childId);

    // --- [APPLICATION]

    public IO<IO<Unit>> Apply
        => from restore in Preference.Swap(Seq(Colored.Map(static colored => colored.Restore)) + Overrides + Seq(Current.Swap(Name)))
           from flushed in Flush
           select restore >> Flush;

    public IO<Unit> Hold => Painted(Overrides + Seq(Current.Swap(Name))).Scoped();

    public static IO<Unit> Following(Seq<RhinoTheme> themes)
        => (from slot in IO.lift(static () => Ref(Option<Owned<string>>.None))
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
           from released in Products.Released(Restored(latest) >> Flush)
           from flushed in Flush
           from followed in s_themeChanged.Attach(_ => Switched(latest))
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
               Restored(latest) >> Products.Replace(latest, Colored).Map(static _ => unit) >> Flush).As()
           select switched;

    private static IO<Unit> Restored(Ref<Option<Owned<(bool Dark, IO<Unit> Restore)>>> latest)
        => IO.lift(() => latest.Value).Bind(static held => held.Match(Some: static owned => owned.Value.Restore, None: static () => IO.pure(unit)));

    private static IO<Unit> Flush => IO.lift(static () => PlugIn.FlushSettingsSavedQueue());

    private static Seq<IO<IO<Unit>>> Swaps(HashMap<ThemeKey, Color> palette)
        => toSeq(palette.AsIterable()).Map(static row => row.Key.Switch(
            row.Value,
            entry: static (color, key) => Keyed(key).Swap(Some(color)),
            paint: static (color, key) => Moded(key, Preference.Property(() => AppearanceSettings.GetPaintColor(key.Member), held => AppearanceSettings.SetPaintColor(key.Member, held, forceUiUpdate: true)).Swap(color)),
            widget: static (color, key) => Moded(key, Preference.Property(() => AppearanceSettings.GetWidgetColor(key.Member), held => AppearanceSettings.SetWidgetColor(key.Member, held, forceUiUpdate: true)).Swap(color)),
            setting: static (color, key) => s_settingColors.Value.TryGetValue((key.Owner, key.Member), out (Func<Color> Read, Action<Color> Write) member)
                ? Moded(key, Preference.Property(member.Read, member.Write).Swap(color))
                : IO.fail<IO<Unit>>(Fault.Of(RhinoReason.Missing, key)),
            ground: static (_, key) => IO.fail<IO<Unit>>(Fault.Of(RhinoReason.Unsupported, key))));

    private static readonly Memo<FrozenDictionary<(Type Owner, string Name), (Func<Color> Read, Action<Color> Write)>> s_settingColors = memo(static () =>
        toSeq(typeof(AppearanceSettings).Assembly.GetExportedTypes())
            .Filter(static type => type is { IsAbstract: true, IsSealed: true } && string.Equals(type.Namespace, typeof(AppearanceSettings).Namespace, StringComparison.Ordinal))
            .Bind(static type => toSeq(type.GetProperties(BindingFlags.Public | BindingFlags.Static)))
            .Choose(static member => member is { GetMethod: { } getter, SetMethod: { } setter, DeclaringType: { } owner } && member.PropertyType == typeof(Color)
                ? Some((Key: (owner, member.Name), Value: (getter.CreateDelegate<Func<Color>>(), setter.CreateDelegate<Action<Color>>())))
                : None)
            .ToFrozenDictionary(static row => row.Key, static row => row.Value));

    private static IO<IO<Unit>> Moded(ThemeKey key, IO<IO<Unit>> swap)
        => swap.Map(restore => Running.Bind(dark => when(key.Dark.ForAll(mode => mode == dark), restore).As()));

    private static readonly SettingsNode s_keys = SettingsNode.Application.Child("UI").Child("ThemeSettings");

    private static IO<bool> Running => IO.lift(static () => HostUtils.RunningInDarkMode);

    private static Preference<Option<Color>> Keyed(ThemeKey.Entry key)
        => IO.lift(() => Combine(owner: null, SettingId(key.Zone.Live()), key.Id)) switch {
            var setting => Preference.Of(
                from name in setting
                from found in s_keys.Existing
                select found.Bind(node => Conversions.Present(node.TryGetColor(name, out Color held), held)),
                color =>
                    from name in setting
                    from node in s_keys.Created
                    from written in IO.lift(() => node.SetColor(name, color.ToNullable()))
                    select written,
                Some(s_themeChanged)),
        };

    // --- [PALETTE]

    public IO<HashMap<ThemeKey, Color>> Palette => Running.Bind(PaletteFor);

    private IO<HashMap<ThemeKey, Color>> PaletteFor(bool dark)
        => Live(dark).Bind(live => IO.lift(Resolved(live.Values, live.Hooked, dark)));

    private static IO<(HashMap<ThemeKey, Color> Values, HashSet<PaintColor> Hooked)> Live(bool dark)
        => from entries in IO.lift(() => (
            from zone in toSeq(Zone.Items)
            from entry in toSeq(zone.Live().Enumerate())
            where entry.Value is Eto.Drawing.Color
            select (Key: (ThemeKey)new ThemeKey.Entry(zone, entry.Id) { Dark = Some(dark) }, Color: Color.FromArgb(((Eto.Drawing.Color)entry.Value).ToArgb()))).Strict())
           from paints in Products.Scoped(static () => toSeq(Enum.GetValues<PaintColor>())
               .Map(static member => (Member: member, Hooked: GetPaintColorHook(owner: null, member) is not null, Color: AppearanceSettings.GetPaintColor(member))).Strict())
           from widgets in IO.lift(() => toSeq(Enum.GetValues<WidgetColor>())
               .Map(member => (Key: (ThemeKey)new ThemeKey.Widget(member) { Dark = Some(dark) }, Color: AppearanceSettings.GetWidgetColor(member))).Strict())
           from settings in IO.lift(() => toSeq(s_settingColors.Value)
               .Map(member => (Key: (ThemeKey)new ThemeKey.Setting(member.Key.Owner, member.Key.Name) { Dark = Some(dark) }, Color: member.Value.Read())).Strict())
           select (
               toHashMap(entries + paints.Map(paint => (Key: (ThemeKey)new ThemeKey.Paint(paint.Member) { Dark = Some(dark) }, paint.Color)) + widgets + settings),
               toHashSet(paints.Filter(static paint => paint.Hooked).Map(static paint => paint.Member)));

    private Fin<HashMap<ThemeKey, Color>> Resolved(HashMap<ThemeKey, Color> live, HashSet<PaintColor> hooked, bool dark) {
        HashMap<ThemeKey, ColorBinding> bound = toHashMap(toSeq(live.Keys).Choose(key => (Colors(key) || Colors(key with { Dark = None })).Map(binding => (key, binding))));

        Fin<Unicolour> Value(ThemeKey key, HashMap<ThemeKey, Fin<Unicolour>> known)
            => known.Find(key).IfNone(() => live.Find(key).Map(ToUnicolour).ToFin(Fault.Of(RhinoReason.Missing, key)));

        Fin<Unicolour> Resolve(ThemeKey key, HashMap<ThemeKey, Fin<Unicolour>> known)
            => key is ThemeKey.Paint { Member: var member } && hooked.Contains(member)
                ? Fault.Of(RhinoReason.Unsupported, member)
                : bound[key].Resolved(source => Value(source with { Dark = source.Dark || key.Dark }, known), dark, 0d);

        return toSeq(bound.Keys)
            .ToBidirectionalGraph(
                key => bound[key].Sources
                    .Map(source => source with { Dark = source.Dark || key.Dark })
                    .Filter(source => source != key && bound.ContainsKey(source))
                    .Map(source => new SEquatableEdge<ThemeKey>(key, source)),
                allowParallelEdges: false)
            .Condensed.SourceFirst
            .Map(order => order.Rev().Fold(HashMap<ThemeKey, Fin<Unicolour>>(), (known, key) =>
                known.Add(key, Resolve(key, known).MapFail(error => Fault.Of(RhinoReason.Invalid, key, inner: error)))))
            .Bind(static known => toSeq(known.AsIterable()).Traverse(static row => row.Value.Map(color => (row.Key, Color: ToColor(color)))).As())
            .Map(static rows => toHashMap(rows));
    }

    // --- [RESOLUTION]

    internal static IO<HashMap<ThemeKey, Unicolour>> HostPalette
        => from dark in Running
           from live in Live(dark)
           select toHashMap(toSeq(live.Values.AsIterable()).Map(static row => (row.Key with { Dark = None }, ToUnicolour(row.Value))));

    internal static Fin<Unicolour> Resolved(ColorBinding binding, HashMap<ThemeKey, Unicolour> palette, Unicolour ground, double floor)
        => binding.Resolved(key => key is ThemeKey.Ground ? ground : palette.Find(key with { Dark = None }).ToFin(Fault.Of(RhinoReason.Missing, key)), ColorModifier.IsDark(ground), floor);

    internal static ThemeKey ViewportBackground { get; } = new ThemeKey.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.ViewportBackgroundColor));

    internal static IO<Color> InViewport(ColorBinding binding)
        => IO.lift(() =>
            from ground in Shown(ViewportBackground)
            from color in binding.Resolved(key => key is ThemeKey.Ground ? ground : Shown(key), ColorModifier.IsDark(ground), 0d)
            select ToColor(color));

    private static Fin<Unicolour> Shown(ThemeKey key)
        => key.Switch(
            entry: static key => toSeq(key.Zone.Live().Enumerate()).Find(entry => string.Equals(entry.Id, key.Id, StringComparison.Ordinal))
                .Bind(static entry => entry.Value is Eto.Drawing.Color color ? Some(Color.FromArgb(color.ToArgb())) : None),
            paint: static key => Some(AppearanceSettings.GetPaintColor(key.Member)),
            widget: static key => Some(AppearanceSettings.GetWidgetColor(key.Member)),
            setting: static key => s_settingColors.Value.TryGetValue((key.Owner, key.Member), out (Func<Color> Read, Action<Color> Write) member) ? Some(member.Read()) : None,
            ground: static _ => Option<Color>.None)
            .Map(ToUnicolour).ToFin(Fault.Of(RhinoReason.Missing, key));

    internal static Unicolour ToUnicolour(Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B, color.A / (double)byte.MaxValue);

    internal static Color ToColor(Unicolour color)
        => color.MapToRgbGamut().Rgb.Byte255 switch {
            var rgb => Color.FromArgb(color.Alpha.A255, rgb.R, rgb.G, rgb.B),
        };

    // --- [SIGNALS]

    internal static readonly HostEvent<Unit> s_themeChanged =
        Subscriptions.On<EventHandler, EventArgs>(static h => ThemeSettings.ThemeChanged += h, static h => ThemeSettings.ThemeChanged -= h, static handler => handler.Invoke).Signal;

    public static IO<Unit> Changed(Func<bool, IO<Unit>> react) => HostTheme.Changed.Attach(_ => Running.Bind(react));

    // --- [DERIVATION]

    public static Func<ThemeKey, Option<ColorBinding>> Tinted(Unicolour neutral, Unicolour accent)
        => key => key is ThemeKey.Entry ? Some<ColorBinding>(new ColorBinding.Inherit(key, [new ColorModifier.Tint(neutral, accent)])) : None;
}
