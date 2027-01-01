using System.Globalization;
using System.Runtime.CompilerServices;
using Grasshopper2;
using Grasshopper2.Localisation;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasAppearanceMode { FollowRhino, Light, Dark }

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperSettings {
    private static readonly ConditionalWeakTable<Settings.Setting, object> s_preferences = [];

    // --- [CHOICES]

    public static Preference<CanvasAppearanceMode> CanvasAppearance { get; } = Choice(
        Settings.CanvasAppearance, static () => (CanvasAppearanceMode)Settings.CanvasAppearance.Value, static mode => (int)mode);
    public static Preference<Language> PrimaryLanguage { get; } = Choice(
        Settings.PrimaryUiLang, static () => Settings.PrimaryUiLanguage, static language => (int)language);

    extension(Settings.Setting setting) {
        internal HostEvent<Unit> Changes => HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler, setting.Name).Signal();
    }

    extension<T>(Settings.Setting<T> setting) where T : notnull {
        public Preference<T> Preference => (Preference<T>)s_preferences.GetValue(setting, _ => Preference.Of(
            IO.lift(() => setting.Value).OnMainThread, value => IO.lift(() => ignore(setting.Value = value)).OnMainThread,
            Some(setting.Changes), Some<Func<T, T, bool>>((left, right) => setting.ValuesEqual(left, right))));
    }

    private static Preference<T> Choice<T>(Settings.Setting<int> setting, Func<T> read, Func<T, int> write) where T : struct, Enum
        => Preference.Of(IO.lift(read).OnMainThread, value => IO.lift(() => Conversions.Known(value).Map(known => ignore(setting.Value = write(known)))).OnMainThread,
            Some(setting.Changes));

    // --- [LANGUAGE]

    extension(Language language) {
        public CultureInfo Culture => CultureInfo.GetCultureInfo(Translation.LanguageCode(language));
    }

    public static Option<Language> LanguageOf(CultureInfo culture)
        => toSeq(Translation.SupportedLanguages).Find(language =>
            string.Equals(Translation.LanguageCode(language), culture.TwoLetterISOLanguageName, StringComparison.OrdinalIgnoreCase));

    public static IO<Unit> FollowRhinoLanguage
        => IO.lift(static () => LanguageOf(LocalText.Culture).IfNone(Language.English)).Bind(PrimaryLanguage.Write).OnMainThread;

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
            => IO.lift(() => Fault.Unless(!rules.Predefined, RhinoReason.Invalid, rules.Name)
                .Bind(_ => Fault.Unless(!Settings.SandBox && rules.WithName(FileName(rules.Name)).Store(Folder(tabs)), RhinoReason.Unwritable, rules.Name))).OnMainThread;

        public IO<bool> DeleteRules(string name)
            => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(name) && !new NamedRules(name, Rules.Empty).Predefined, RhinoReason.Invalid, name)
                .Map(_ => (Root: Folder(tabs), File: FileName(name)))
                .Bind(entry => Settings.SandBox || !File.Exists(Path.Join(entry.Root.Folder, entry.File))
                    ? false
                    : Try.lift(() => entry.Root.SetText(entry.File, text: null)).Run().Map(static _ => true).MapFail(error => Fault.Of(RhinoReason.Unwritable, name, inner: error)))).OnMainThread;

        public IO<Unit> Arrange(Rules rules)
            => IO.lift(() =>
                from current in Conversions.Required(tabs.Organisation, subject: nameof(tabs.Organisation))
                from expanded in Expanded(Folder(tabs), tabs.DefaultRules ?? Rules.Empty, rules)
                from applied in Try.lift(() => { tabs.Organisation = current.Apply(expanded, static _ => Rules.Empty); }).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Declined, nameof(tabs.Organisation), inner: error))
                select unit).OnMainThread;

        // --- [LAYOUT]

        internal void ApplyLayout(string name) {
            SettingsFolder folder = Folder(tabs);
            Rules defaults = tabs.DefaultRules ?? Rules.Empty;
            NamedRules chosen = Read(folder, defaults, name).ThrowIfFail();
            Rules expanded = Expanded(folder, defaults, chosen.Rules, [chosen.Name]).ThrowIfFail();
            tabs.CurrentRuleSetName = chosen.Name;
            tabs.LoadedRules = expanded;
            tabs.ApplyLoadedRules();
            tabs.PerformTabLayout();
        }

        public IO<Unit> WithRows(int rows)
            => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows)).Bind(_ => Scopes.Changed(tabs, static control => control.RowCount, _ => rows));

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
            _ => FileName(name) is var file && File.Exists(Path.Join(folder.Folder, file))
                ? Try.lift(() => NamedRules.Load(folder, file)).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, name, inner: error))
                : Fault.Of(RhinoReason.Missing, name),
        };

    private static string FileName(string name) => name.EndsWith(NamedRules.Extension, StringComparison.OrdinalIgnoreCase) ? name : name + NamedRules.Extension;
}
