using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;

namespace Rasm.Eto.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record AccessibilityPeers<TPeer>(AccessibilityTree Tree, HashMap<Key, TPeer> Peers) where TPeer : class {
    internal static AccessibilityPeers<TPeer> Empty { get; } = new(AccessibilityTree.Empty, []);

    internal Option<TPeer> Find(Key key) => Tree.Find(key).Bind(node => Peers.Find(node.FullPath));

    internal Option<AccessibilityNode> Current(Key path, TPeer peer)
        => Peers.Find(path).Filter(held => ReferenceEquals(held, peer)).Bind(_ => Tree.FindByPath(path));

    internal AccessibilityPeers<TPeer> Reconcile(AccessibilityTree tree, Func<AccessibilityNode, bool> native, Func<AccessibilityNode, TPeer> create)
        => new(tree, toHashMap(tree.Flattened.Filter(node => !native(node)).DistinctBy(static node => node.FullPath)
            .Select(node => (node.FullPath, Tree.FindByPath(node.FullPath).Filter(prior => prior.Identity == node.Identity)
                .Bind(prior => Peers.Find(prior.FullPath)).IfNone(() => create(node))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AccessibilityNodes {
    internal static bool Includes(this AccessChangeKind change, AccessChangeKind choices) => (change & choices) is not AccessChangeKind.None;

    internal static bool PlacementsChanged<T>(this HashMap<Key, T> previous, HashMap<Key, T> next) where T : class
        => previous.Count != next.Count || next.Exists((key, child) => previous.Find(key).ForAll(prior => !ReferenceEquals(prior, child)));

    internal static Seq<(Key Path, AccessRole Role, Option<Key> Native)> ChildIdentities(this Seq<AccessibilityNode> nodes)
        => nodes.Map(static node => node.Identity);

    internal static Option<AccessibilityNode> SelectionOwner(this AccessibilityTree tree, Key path)
        => tree.Ancestors(path).Find(owner => owner.SelectsItems && owner.Items.Exists(item => item.FullPath == path));

    extension(AccessibilityNode node) {
        internal Option<T> NativeIn<T>(HashMap<Key, T> controls)
            => node.NativeControl.Bind(controls.Find);

        internal bool Offers(Act act) => node.Enabled && node.Actions.Exists(act.Equals);

        internal Option<AccessRange> RangeFor(Option<TextSession> entering) => node.Secret(entering) ? None : node.RangePattern;

        internal Option<AccessRange> WritableRange(Option<TextSession> entering)
            => node.Enabled ? node.RangeFor(entering).Filter(static range => range.Settable) : None;

        internal bool HasGrid => node.Role == AccessRole.Grid || node.Spoken.Grid.Exists(static grid => grid.RowCount.IsSome || grid.ColumnCount.IsSome);

        internal bool SelectsItems => node.Role.IsCollection && node.Role != AccessRole.Menu;
        internal bool MultipleSelection => node.Spoken.Collection.Exists(static collection => collection.MultiSelectable);
        internal bool SelectionRequired => node.Role == AccessRole.RadioGroup || node.Role == AccessRole.TabList;
        internal int SelectedCount => node.Spoken.Collection.Bind(static collection => collection.SelectedCount)
            .IfNone(() => node.Items.Filter(static item => item.Selected).Count);

        internal int GridCount(PhysicalAxis axis)
            => node.Spoken.Grid.Bind(grid => axis.Map(horizontal: grid.ColumnCount, vertical: grid.RowCount))
                .IfNone(() => {
                    Seq<AccessibilityNode> rows = node.GridRows;
                    bool vertical = axis == PhysicalAxis.Vertical;
                    int realized = vertical ? rows.Count : rows.Map(static row => row.GridCells.Count).DefaultIfEmpty(0).Max();
                    return int.Max(realized, (vertical ? rows + node.GridCells : node.GridCells)
                        .Choose(cell => cell.Spoken.Grid.Bind(grid => grid.End(axis)))
                        .DefaultIfEmpty(0).Max());
                });

        internal bool Perform(Act act, Func<InputEvent, bool> send)
            => node.Offers(act) && send(new InputEvent.Perform(act, new Target.Element(node.FullPath)));
    }
}
