using System.Globalization;
using System.Runtime.CompilerServices;
using Grasshopper2;
using Grasshopper2.Localisation;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasAppearanceMode {
    FollowRhino = 0,
    Light = 1,
    Dark = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperSettings {

    // --- [CHOICES]

    extension<T>(Settings.Setting<T> setting) where T : notnull {
        public Preference<T> Preference => setting.Stated(identity, static value => Fin.Succ(value));

        private Preference<TOut> Stated<TOut>(Func<T, TOut> to, Func<TOut, Fin<T>> from) where TOut : notnull
            => Preference.Of(
                IO.lift(() => to(setting.Value)),
                value => IO.lift(() => from(value).Map(held => ignore(setting.Value = held))),
                Some(HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));
    }

    public static Preference<CanvasAppearanceMode> CanvasAppearance { get; } = Choice<CanvasAppearanceMode>(Settings.CanvasAppearance);

    public static Preference<Language> Language { get; } = Choice<Language>(Settings.PrimaryUiLang);

    private static Preference<T> Choice<T>(Settings.Setting<int> setting) where T : struct, Enum
        => setting.Stated(
            static stored => Unsafe.BitCast<int, T>(stored) is var held && Enum.IsDefined(held) ? held : Enum.GetValues<T>()[0],
            static value => Conversions.Known(value).Map(static known => Unsafe.BitCast<T, int>(known)));

    // --- [LANGUAGE]

    extension(Language language) {
        public CultureInfo Culture => CultureInfo.GetCultureInfo(Translation.LanguageCode(language));
    }

    public static Option<Language> LanguageOf(CultureInfo culture)
        => toSeq(Translation.SupportedLanguages).Find(language =>
            string.Equals(Translation.LanguageCode(language), culture.TwoLetterISOLanguageName, StringComparison.OrdinalIgnoreCase));

    public static IO<Unit> FollowRhinoLanguage
        => IO.lift(static () => LanguageOf(LocalText.Culture).IfNone(Grasshopper2.Localisation.Language.English))
            .Bind(static wanted => Language.Read.Bind(held => unless(held == wanted, Language.Write(wanted)).As())).OnMainThread;

    // --- [EVENTS]

    public static HostEvent<bool> SandBoxChanged { get; } =
        HostEvent.Of(static handler => Settings.SandBoxChanged += handler, static handler => Settings.SandBoxChanged -= handler).Choose(static _ => Some(Settings.SandBox));

    public static HostEvent<bool> DarkModeChanged { get; } = Followed(static () => Settings.DarkMode,
        static handler => Settings.DarkModeChanged += handler, static handler => Settings.DarkModeChanged -= handler, nameof(Settings.DarkModeChanged));

    public static HostEvent<bool> CanvasDarkModeChanged { get; } = Followed(static () => Settings.CanvasDarkMode,
        static handler => Settings.CanvasDarkModeChanged += handler, static handler => Settings.CanvasDarkModeChanged -= handler, nameof(Settings.CanvasDarkModeChanged));

    private static HostEvent<bool> Followed(Func<bool> read, Action<EventHandler> add, Action<EventHandler> remove, string label)
        => new(label, deliver => IO.lift(() => ignore(read())).OnMainThread
            >> HostEvent.Of(add, remove, label).Choose(_ => Some(read())).Subscribe(deliver));
}

public static class RibbonRules {
    extension(TabControl tabs) {

        // --- [RULE_SETS]

        public IO<NamedRules> LoadRules(string name) => IO.lift(() => Read(Folder(tabs), tabs.DefaultRules ?? Rules.Empty, name)).OnMainThread;

        public IO<Unit> SaveRules(NamedRules rules)
            => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(rules.Name) && !rules.Predefined, RhinoReason.Invalid, rules.Name)
                .Bind(_ => Fault.Unless(rules.WithName(FileName(rules.Name)).Store(Folder(tabs)), RhinoReason.Unwritable, rules.Name))).OnMainThread;

        public IO<bool> DeleteRules(string name)
            => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(name) && !new NamedRules(name, Rules.Empty).Predefined, RhinoReason.Invalid, name)
                .Map(_ => Path.Join(Folder(tabs).Folder, FileName(name)))
                .Bind(path => Settings.SandBox || !File.Exists(path)
                    ? false
                    : Try.lift(() => File.Delete(path)).Run().Map(static _ => true).MapFail(error => Fault.Of(RhinoReason.Unwritable, name, inner: error)))).OnMainThread;

        public IO<Unit> Arrange(Rules rules)
            => IO.lift(() =>
                from current in Conversions.Required(tabs.Organisation, subject: nameof(tabs.Organisation))
                from expanded in Expanded(Folder(tabs), tabs.DefaultRules ?? Rules.Empty, rules)
                from applied in Try.lift(() => { tabs.Organisation = current.Apply(expanded, static _ => Rules.Empty); }).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Declined, nameof(tabs.Organisation), inner: error))
                select unit).OnMainThread;

        // --- [LAYOUT]

        public IO<Unit> WithRows(int rows)
            => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows)).Bind(_ => Scopes.Changed(() => tabs.RowCount, count => tabs.RowCount = count, rows));

        public IO<Unit> WithMarker(Guid item)
            => Scopes.Acquired(IO.lift(() => tabs.DrawMarker(item)).OnMainThread, _ => IO.lift(tabs.ClearMarker).OnMainThread);
    }

    internal static SettingsFolder Folder(TabControl? tabs) => tabs?.SettingsFolder ?? new SettingsFolder("ComponentTabs");

    internal static Fin<Rules> Expanded(SettingsFolder folder, Rules defaults, Rules rules, Seq<string> parents = default) {
        Fin<Seq<Rule>> Select(Rule rule)
            => rule.Kind is not RuleKind.Cite ? Seq(rule)
                : parents.Exists(parent => StringComparer.OrdinalIgnoreCase.Equals(FileName(parent), FileName(rule.Argument)))
                    ? Fault.Of(RhinoReason.Circular, string.Join(" → ", parents.Add(rule.Argument)))
                    : Read(folder, defaults, rule.Argument).Bind(next => Expanded(folder, defaults, next.Rules, parents.Add(rule.Argument)))
                        .Map(static expanded => toSeq(expanded.All));

        return rules.CiteCount is 0 ? rules
            : toSeq(rules.All).Traverse(Select).As().Map(static groups => Rules.Empty.Add([.. groups.Flatten()]));
    }

    private static Fin<NamedRules> Read(SettingsFolder folder, Rules defaults, string name)
        => name switch {
            _ when string.IsNullOrWhiteSpace(name) => Fault.Of(RhinoReason.Invalid, name),
            _ when StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.DefaultRules) => new NamedRules(name, defaults),
            _ when StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.NothingRules) => new NamedRules(name, Rules.Empty),
            _ => Try.lift(() => Optional(folder.GetText(FileName(name))).ToFin(Fault.Of(RhinoReason.Missing, name)).Map(_ => NamedRules.Load(folder, FileName(name)))).Run()
                .MapFail(error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error),
        };

    private static string FileName(string name) => name.EndsWith(NamedRules.Extension, StringComparison.OrdinalIgnoreCase) ? name : name + NamedRules.Extension;
}
