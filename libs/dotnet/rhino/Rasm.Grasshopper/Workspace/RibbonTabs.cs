using Eto.Forms;
using Grasshopper2;
using Grasshopper2.UI;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Workspace;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuShortcut(Seq<MenuItem> Parents, MenuItem Item) {
    public Keys Shortcut => Item.Shortcut;
    public Option<string> Text => Conversions.Present(Item.Text);
    public Option<string> Key => Parents.Add(Item).Traverse(static member => Conversions.Present(member.Text))
        .As().Map(static names => string.Join("/", names));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RibbonTabs {
    // --- [RULESETS]

    public static IO<SettingsFolder> SettingsFolder(Grasshopper2.UI.TabbedPanel.TabControl tabs)
        => IO.lift(() => ResolveFolder(tabs)).OnMainThread;

    public static IO<Option<SettingsFile>> SettingsFile(Grasshopper2.UI.TabbedPanel.TabControl tabs)
        => IO.lift(() => Optional(tabs.SettingsFile)).OnMainThread;

    public static IO<Seq<string>> DefinedLayouts()
        => IO.lift(static () => toSeq(Editor.DefinedLayouts).Strict()).OnMainThread;

    public static IO<string> InitialLayout()
        => IO.lift(static () => Editor.InitialLayout).OnMainThread;

    public static IO<Seq<string>> ListRuleSets(Grasshopper2.UI.TabbedPanel.TabControl tabs)
        => IO.lift(() => toSeq(ResolveFolder(tabs).FileNames("*" + NamedRules.Extension)).Strict()).OnMainThread;

    public static IO<NamedRules> LoadRuleSet(Grasshopper2.UI.TabbedPanel.TabControl tabs, string name)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, name)
            .Bind(_ => Read(ResolveFolder(tabs), tabs.DefaultRules ?? Rules.Empty, name))).OnMainThread;

    public static IO<Unit> SaveRuleSet(Grasshopper2.UI.TabbedPanel.TabControl tabs, NamedRules rules)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(rules.Name) && !rules.Predefined, RhinoReason.Invalid, rules.Name)
            .Bind(_ => Settings.SandBox
                ? unit
                : Fault.Unless(rules.WithName(RuleFileName(rules.Name)).Store(ResolveFolder(tabs)), RhinoReason.Declined, rules.Name))).OnMainThread;

    public static IO<bool> DeleteRuleSet(Grasshopper2.UI.TabbedPanel.TabControl tabs, string name)
        => IO.lift(() => Fault.Unless(
                !string.IsNullOrWhiteSpace(name)
                && !StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.DefaultRules)
                && !StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.NothingRules),
                RhinoReason.Invalid,
                name)
            .Bind(_ => {
                string filePath = Path.Join(ResolveFolder(tabs).Folder, RuleFileName(name));
                return Settings.SandBox || !File.Exists(filePath)
                    ? false
                    : Try.lift(() => {
                        File.Delete(filePath);
                        return true;
                    }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, name, inner: error));
            })).OnMainThread;

    public static IO<Unit> ApplyRules(Grasshopper2.UI.TabbedPanel.TabControl tabs, Rules rules)
        => IO.lift(() =>
            from current in Conversions.Required(tabs.Organisation, subject: nameof(Grasshopper2.UI.TabbedPanel.TabControl.Organisation))
            from expanded in Expand(ResolveFolder(tabs), tabs.DefaultRules ?? Rules.Empty, rules)
            from applied in Try.lift(() => { tabs.Organisation = current.Apply(expanded, static _ => Rules.Empty); }).Run()
                .MapFail(error => Fault.Of(RhinoReason.Declined, nameof(Grasshopper2.UI.TabbedPanel.TabControl.Organisation), inner: error))
            select unit).OnMainThread;

    public static IO<Unit> ReloadRules(Grasshopper2.UI.TabbedPanel.TabControl tabs, Option<string> ruleSetName = default)
        => IO.lift(() => {
            string name = ruleSetName.IfNone(static () => Editor.InitialLayout);
            Rules fallback = tabs.DefaultRules ?? Rules.Empty;
            return string.IsNullOrWhiteSpace(name) ? fallback
                : Read(ResolveFolder(tabs), fallback, name).Map(static entry => entry.Rules).IfFail(fallback);
        }).OnMainThread.Bind(rules => ApplyRules(tabs, rules));

    public static IO<Unit> RegisterSoftReload(
        Func<Option<Grasshopper2.UI.TabbedPanel.TabControl>> resolveTabs,
        Option<string> ruleSetName = default,
        string name = "gh2.ribbon.tabs")
        => PlugInReload.RegisterSoft(new SoftReloadStep(
            name,
            IO.lift(resolveTabs).OnMainThread
                .Bind(tabs => tabs.Traverse(control => ReloadRules(control, ruleSetName)).As())
                .Map(unit)));

    public static IO<Unit> RegisterEditorSoftReload(Option<string> ruleSetName = default, string name = "gh2.ribbon.tabs")
        => RegisterSoftReload(static () => Optional(Editor.Instance?.Tabs), ruleSetName, name);

    // --- [LAYOUT]

    public static IO<int> RowCount(Grasshopper2.UI.TabbedPanel.TabControl tabs) => IO.lift(() => tabs.RowCount).OnMainThread;

    public static IO<Unit> SetRowCount(Grasshopper2.UI.TabbedPanel.TabControl tabs, int rows)
        => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows)
            .Map(_ => fun(() => { tabs.RowCount = rows; })())).OnMainThread;

    public static IO<Unit> WithRowCount(Grasshopper2.UI.TabbedPanel.TabControl tabs, int rows)
        => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows))
            .Bind(_ => Scopes.Changed(() => tabs.RowCount, count => tabs.RowCount = count, rows));

    public static IO<bool> CanDrawMarker(Grasshopper2.UI.TabbedPanel.TabControl tabs, Guid itemId) => IO.lift(() => tabs.CanDrawMarker(itemId)).OnMainThread;

    public static IO<Unit> DrawMarker(Grasshopper2.UI.TabbedPanel.TabControl tabs, Guid itemId) => IO.lift(() => { tabs.DrawMarker(itemId); }).OnMainThread;

    public static IO<Unit> ClearMarker(Grasshopper2.UI.TabbedPanel.TabControl tabs) => IO.lift(tabs.ClearMarker).OnMainThread;

    public static IO<Unit> WithMarker(Grasshopper2.UI.TabbedPanel.TabControl tabs, Guid itemId)
        => Scopes.Acquired(DrawMarker(tabs, itemId), _ => ClearMarker(tabs));

    public static IO<Unit> Configure(Grasshopper2.UI.TabbedPanel.TabControl tabs, Action<Grasshopper2.UI.TabbedPanel.TabControl> configure)
        => IO.lift(() => { configure(tabs); }).OnMainThread;

    // --- [SHORTCUTS]

    public static IO<EditorMainMenu> MainMenu(Editor editor)
        => IO.lift(() => Conversions.Cast<EditorMainMenu>(editor.Menu)).OnMainThread;

    public static IO<Seq<MenuShortcut>> ShortcutItems(EditorMainMenu menu)
        => IO.lift(() => {
            static Seq<MenuShortcut> Walk(Seq<MenuItem> parents, MenuItemCollection items)
                => toSeq(items).Bind(item => item switch {
                    ISubmenu { Items.Count: > 0 } branch => Walk(parents.Add(item), branch.Items),
                    SeparatorMenuItem => [],
                    _ => Seq(new MenuShortcut(parents, item)),
                }).Strict();

            return Walk([], menu.Items);
        }).OnMainThread;

    public static IO<int> SetMenuShortcuts(EditorMainMenu menu, Map<string, Keys> overrides)
        => Shortcuts(menu, overrides).Bind(items => SetMenuShortcuts(menu, items));

    public static IO<Unit> ApplyMenuShortcuts(EditorMainMenu menu, Map<string, Keys> overrides)
        => Shortcuts(menu, overrides).Bind(items => ApplyMenuShortcuts(menu, items));

    public static IO<int> SetMenuShortcuts(EditorMainMenu menu, HashMap<MenuItem, Keys> overrides)
        => ShortcutItems(menu).Map(items => items.Filter(entry => overrides.ContainsKey(entry.Item))
            .Map(entry => entry.Item.Shortcut = overrides[entry.Item]).Strict().Count).OnMainThread;

    public static IO<Unit> ApplyMenuShortcuts(EditorMainMenu menu, HashMap<MenuItem, Keys> overrides)
        => ShortcutItems(menu).Bind(items => items.Choose(entry => overrides.Find(entry.Item)
            .Map(shortcut => Scopes.Changed(() => entry.Item.Shortcut, value => entry.Item.Shortcut = value, shortcut)))
            .IterM(identity)).OnMainThread;

    // --- [INTERNAL]

    private static IO<HashMap<MenuItem, Keys>> Shortcuts(EditorMainMenu menu, Map<string, Keys> overrides)
        => ShortcutItems(menu).Map(items => {
            HashMap<string, MenuItem> unique = toHashMap(items.Bind(entry => (entry.Key.ToSeq() + entry.Text.ToSeq()).Distinct()
                .Map(name => (Name: name, entry.Item))).GroupBy(static entry => entry.Name, StringComparer.Ordinal)
                .Where(static group => group.Count() == 1).Select(static group => (group.Key, group.Single().Item)));
            return toHashMap(items.Choose(entry => (entry.Key.Filter(name => unique.ContainsKey(name)).Bind(overrides.Find)
                || entry.Text.Filter(name => unique.ContainsKey(name)).Bind(overrides.Find)).Map(shortcut => (entry.Item, shortcut))));
        }).OnMainThread;

    internal static SettingsFolder ResolveFolder(Grasshopper2.UI.TabbedPanel.TabControl? tabs) => tabs?.SettingsFolder ?? new SettingsFolder("ComponentTabs");

    internal static Fin<Rules> Expand(SettingsFolder folder, Rules defaults, Rules rules, Seq<string> parents = default) {
        Fin<Seq<Rule>> Select(Rule rule) {
            string name = rule.Argument;
            return rule.Kind is not RuleKind.Cite ? Seq(rule)
                : parents.Exists(parent => StringComparer.OrdinalIgnoreCase.Equals(RuleFileName(parent), RuleFileName(name)))
                    ? Fault.Of(RhinoReason.Invalid, string.Join(" → ", parents.Add(name)))
                    : Read(folder, defaults, name).Bind(next => Expand(folder, defaults, next.Rules, parents.Add(name)))
                        .Map(static expanded => toSeq(expanded.All));
        }

        return rules.CiteCount is 0 ? rules
            : toSeq(rules.All).Traverse(Select).As().Map(static groups => Rules.Empty.Add([.. groups.Bind(static group => group)]));
    }

    private static Fin<NamedRules> Read(SettingsFolder folder, Rules defaults, string name)
        => Try.lift(() => StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.DefaultRules) ? new NamedRules(name, defaults)
            : StringComparer.OrdinalIgnoreCase.Equals(name, NamedRules.NothingRules) ? new NamedRules(name, Rules.Empty)
            : NamedRules.Load(folder, RuleFileName(name))).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, name, inner: error));

    private static string RuleFileName(string name)
        => name.EndsWith(NamedRules.Extension, StringComparison.OrdinalIgnoreCase)
            ? name
            : name + NamedRules.Extension;
}
