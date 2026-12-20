using Grasshopper2;
using Grasshopper2.UI;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Workspace;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuShortcut(string Menu, Option<string> SubMenu, string Text, Eto.Forms.Keys Shortcut, Eto.Forms.MenuItem Item) {
    public string Key => SubMenu.Match(Some: sub => $"{Menu}/{sub}/{Text}", None: () => $"{Menu}/{Text}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RibbonTabs {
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
            .Bind(_ => Read(ResolveFolder(tabs), tabs.DefaultRules ?? Rules.Empty, name))).OnMainThread;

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
        => IO.lift(() =>
            from current in Conversions.Required(tabs.Organisation, subject: nameof(TabControl.Organisation))
            from expanded in Expand(ResolveFolder(tabs), tabs.DefaultRules ?? Rules.Empty, rules)
            from applied in Try.lift(() => { tabs.Organisation = current.Apply(expanded, static _ => Rules.Empty); }).Run()
                .MapFail(error => Fault.Of(RhinoReason.Declined, nameof(TabControl.Organisation), inner: error))
            select unit).OnMainThread;

    public static IO<Unit> ReloadRules(TabControl tabs, Option<string> ruleSetName = default)
        => IO.lift(() => {
            string name = ruleSetName.IfNone(static () => Editor.InitialLayout);
            Rules fallback = tabs.DefaultRules ?? Rules.Empty;
            return string.IsNullOrWhiteSpace(name) ? fallback
                : Read(ResolveFolder(tabs), fallback, name).Map(static entry => entry.Rules).IfFail(fallback);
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
        => Scopes.Acquired(DrawMarker(tabs, itemId), _ => ClearMarker(tabs));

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
        => Shortcuts(menu, overrides, static (item, shortcut) => IO.lift(() => { item.Shortcut = shortcut; }));

    public static IO<Unit> ApplyMenuShortcuts(EditorMainMenu menu, Map<string, Eto.Forms.Keys> overrides)
        => Shortcuts(menu, overrides, static (item, shortcut) => Scopes.Changed(() => item.Shortcut, value => item.Shortcut = value, shortcut)).Map(unit);

    // --- [INTERNAL]

    private static IO<int> Shortcuts(EditorMainMenu menu, Map<string, Eto.Forms.Keys> overrides, Func<Eto.Forms.MenuItem, Eto.Forms.Keys, IO<Unit>> apply)
        => ShortcutItems(menu).Bind(items => items.Choose(entry => (overrides.Find(entry.Key) || overrides.Find(entry.Text))
            .Map(shortcut => apply(entry.Item, shortcut))).MapM(identity).Map(static applied => applied.Count).OnMainThread);

    internal static SettingsFolder ResolveFolder(TabControl? tabs) => tabs?.SettingsFolder ?? new SettingsFolder("ComponentTabs");

    internal static Fin<Rules> Expand(SettingsFolder folder, Rules defaults, Rules rules, Seq<string> parents = default) {
        Fin<Seq<Rule>> Select(Rule rule) {
            string name = rule.Argument;
            return rule.Kind != RuleKind.Cite ? FinSucc(Seq(rule))
                : parents.Exists(parent => StringComparer.OrdinalIgnoreCase.Equals(RuleFileName(parent), RuleFileName(name)))
                    ? Fault.Of(RhinoReason.Invalid, string.Join(" → ", parents.Add(name)))
                    : Read(folder, defaults, name).Bind(next => Expand(folder, defaults, next.Rules, parents.Add(name)))
                        .Map(static expanded => toSeq(expanded.All));
        }

        return rules.CiteCount is 0 ? FinSucc(rules)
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
