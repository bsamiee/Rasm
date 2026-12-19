using Grasshopper2;
using Grasshopper2.UI;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.Grasshopper.Workspace;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuShortcut(string Menu, Option<string> SubMenu, string Text, Eto.Forms.Keys Shortcut, Eto.Forms.MenuItem Item) {
    public string Key => SubMenu.Match(Some: sub => $"{Menu}/{sub}/{Text}", None: () => $"{Menu}/{Text}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RibbonTabs {
    private const string DefaultTabFolder = "ComponentTabs";

    // --- [RULESETS]

    public static IO<SettingsFolder> SettingsFolder(TabControl tabs)
        => IO.lift(() => ResolveFolder(tabs)).OnMainThread;

    public static IO<Option<SettingsFile>> SettingsFile(TabControl tabs)
        => IO.lift(() => Optional(tabs.SettingsFile)).OnMainThread;

    public static IO<Seq<string>> DefinedLayouts()
        => IO.lift(static () => toSeq(Editor.DefinedLayouts).Strict()).OnMainThread;

    public static IO<string> InitialLayout()
        => IO.lift(static () => Editor.InitialLayout).OnMainThread;

    public static IO<Seq<string>> ListRuleSets(TabControl tabs)
        => IO.lift(() => toSeq(ResolveFolder(tabs).FileNames("*" + NamedRules.Extension)).Strict()).OnMainThread;

    public static IO<NamedRules> LoadRuleSet(TabControl tabs, string name)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, name)
            .Bind(_ => Try.lift(() => NamedRules.Load(ResolveFolder(tabs), RuleFileName(name))).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, name, inner: error)))).OnMainThread;

    public static IO<Unit> SaveRuleSet(TabControl tabs, NamedRules rules)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(rules.Name) && !rules.Predefined, RhinoReason.Invalid, rules.Name)
            .Bind(_ => Settings.SandBox
                ? unit
                : Fault.Unless(rules.WithName(RuleFileName(rules.Name)).Store(ResolveFolder(tabs)), RhinoReason.Declined, rules.Name))).OnMainThread;

    public static IO<bool> DeleteRuleSet(TabControl tabs, string name)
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

    public static IO<Unit> ApplyRules(TabControl tabs, Rules rules)
        => IO.lift(() => Optional(tabs.Organisation).ToFin(Fault.Of(RhinoReason.Missing, nameof(TabControl.Organisation)))
            .Bind(organisation => {
                SettingsFolder folder = ResolveFolder(tabs);
                Rules fallback = Optional(tabs.DefaultRules).IfNone(static () => Rules.Empty);
                return Try.lift(() => {
                    tabs.Organisation = organisation.Apply(rules, cited => StringComparer.OrdinalIgnoreCase.Equals(cited, NamedRules.DefaultRules)
                        ? fallback
                        : Try.lift(() => NamedRules.Load(folder, RuleFileName(cited)).Rules).Run().IfFail(Rules.Empty));
                }).Run().MapFail(error => Fault.Of(RhinoReason.Declined, nameof(TabControl.Organisation), inner: error));
            })).OnMainThread;

    public static IO<Unit> ReloadRules(TabControl tabs, Option<string> ruleSetName = default)
        => IO.lift(() => {
            SettingsFolder folder = ResolveFolder(tabs);
            string requested = ruleSetName.IfNone(static () => Editor.InitialLayout);
            Rules fallback = Optional(tabs.DefaultRules).IfNone(static () => Rules.Empty);
            return string.IsNullOrWhiteSpace(requested)
                || StringComparer.OrdinalIgnoreCase.Equals(requested, NamedRules.DefaultRules)
                ? fallback
                : StringComparer.OrdinalIgnoreCase.Equals(requested, NamedRules.NothingRules)
                    ? Rules.Empty
                    : Try.lift(() => NamedRules.Load(folder, RuleFileName(requested)).Rules).Run().IfFail(fallback);
        }).OnMainThread.Bind(rules => ApplyRules(tabs, rules));

    public static IO<Unit> RegisterSoftReload(
        Func<Option<TabControl>> resolveTabs,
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

    public static IO<int> RowCount(TabControl tabs) => IO.lift(() => tabs.RowCount).OnMainThread;

    public static IO<Unit> SetRowCount(TabControl tabs, int rows)
        => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows)
            .Map(_ => fun(() => { tabs.RowCount = rows; })())).OnMainThread;

    public static IO<Unit> WithRowCount(TabControl tabs, int rows)
        => IO.lift(() => Fault.Unless(rows > 0, RhinoReason.OutOfRange, rows))
            .Bind(_ => Scopes.Changed(() => tabs.RowCount, count => tabs.RowCount = count, rows));

    public static IO<bool> CanDrawMarker(TabControl tabs, Guid itemId) => IO.lift(() => tabs.CanDrawMarker(itemId)).OnMainThread;

    public static IO<Unit> DrawMarker(TabControl tabs, Guid itemId) => IO.lift(() => { tabs.DrawMarker(itemId); }).OnMainThread;

    public static IO<Unit> ClearMarker(TabControl tabs) => IO.lift(() => { tabs.ClearMarker(); }).OnMainThread;

    public static IO<Unit> WithMarker(TabControl tabs, Guid itemId)
        => Scopes.Acquired(
                IO.lift(() => { tabs.DrawMarker(itemId); }).OnMainThread,
                _ => ClearMarker(tabs))
            .Map(unit);

    public static IO<Unit> Configure(TabControl tabs, Action<TabControl> configure)
        => IO.lift(() => { configure(tabs); }).OnMainThread;

    // --- [SHORTCUTS]

    public static IO<EditorMainMenu> MainMenu(Editor editor)
        => IO.lift(() => Conversions.Cast<EditorMainMenu>(editor.Menu)).OnMainThread;

    public static IO<Seq<MenuShortcut>> ShortcutItems(EditorMainMenu menu)
        => IO.lift(() => {
            static Seq<MenuShortcut> Walk(string topMenu, Option<string> subMenu, Eto.Forms.MenuItemCollection items)
                => toSeq(items).Bind(item => item switch {
                    Eto.Forms.ISubmenu { Items.Count: > 0 } branch => Walk(
                        topMenu,
                        subMenu.Match(Some: parent => Some($"{parent}/{item.Text}"), None: () => Some(item.Text ?? "")),
                        branch.Items),
                    Eto.Forms.SeparatorMenuItem => Seq<MenuShortcut>(),
                    _ => Seq(new MenuShortcut(topMenu, subMenu, item.Text ?? "", item.Shortcut, item)),
                }).Strict();

            return toSeq(menu.Items).Bind(top => top is Eto.Forms.ISubmenu branch
                ? Walk(top.Text ?? "", None, branch.Items)
                : Seq<MenuShortcut>()).Strict();
        }).OnMainThread;

    public static IO<int> SetMenuShortcuts(EditorMainMenu menu, Map<string, Eto.Forms.Keys> overrides)
        => ShortcutItems(menu).Bind(items => IO.lift(() => {
            Seq<(Eto.Forms.MenuItem Item, Eto.Forms.Keys Shortcut)> targets = items
                .Choose(entry => (overrides.Find(entry.Key) || overrides.Find(entry.Text)).Map(shortcut => (entry.Item, shortcut)))
                .Strict();
            _ = targets.Iter(static pair => { pair.Item.Shortcut = pair.Shortcut; });
            return targets.Count;
        }).OnMainThread);

    public static IO<Unit> ApplyMenuShortcuts(EditorMainMenu menu, Map<string, Eto.Forms.Keys> overrides)
        => Scopes.Acquired(
                ShortcutItems(menu).Bind(items => IO.lift(() => {
                    Seq<(Eto.Forms.MenuItem Item, Eto.Forms.Keys Prior, Eto.Forms.Keys Next)> changes = items
                        .Choose(entry => (overrides.Find(entry.Key) || overrides.Find(entry.Text))
                            .Map(shortcut => (entry.Item, entry.Shortcut, shortcut)))
                        .Strict();
                    _ = changes.Iter(static change => { change.Item.Shortcut = change.Next; });
                    return changes;
                }).OnMainThread),
                static changes => IO.lift(() => {
                    _ = changes.Iter(static change => { change.Item.Shortcut = change.Prior; });
                }).OnMainThread)
            .Map(unit);

    // --- [INTERNAL]

    private static SettingsFolder ResolveFolder(TabControl tabs)
        => Optional(tabs.SettingsFolder).IfNone(static () => new SettingsFolder(DefaultTabFolder));

    private static string RuleFileName(string name)
        => name.EndsWith(NamedRules.Extension, StringComparison.OrdinalIgnoreCase)
            ? name
            : name + NamedRules.Extension;
}
