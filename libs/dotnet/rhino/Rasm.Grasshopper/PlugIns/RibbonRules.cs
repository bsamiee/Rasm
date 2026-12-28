using Grasshopper2;
using Grasshopper2.UI.TabbedPanel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
