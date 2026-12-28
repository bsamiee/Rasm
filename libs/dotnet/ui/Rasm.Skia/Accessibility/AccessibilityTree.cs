using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private sealed record Index(Seq<AccessibilityNode> Nodes, Lazy<HashMap<Key, AccessibilityNode>> ByPath, Lazy<ILookup<Key, AccessibilityNode>> ByKey,
        Lazy<HashMap<Key, AccessibilityNode>> Parents, Lazy<HashMap<Key, Seq<AccessibilityNode>>> Titles);

    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => new(map.Inert(tree.Pane) ? [] : new AccessibilityProjection(tree, open).Project(),
            tree.Layout.Cascade.Theme.Host.Format);

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes;

    public Option<AccessibilityNode> Find(Key key) => FindByPath(key) || Optional(Indexed.ByKey.Value[key].TrySingle());

    public Option<AccessibilityNode> FindByPath(Key fullPath) => Indexed.ByPath.Value.Find(fullPath);

    public Option<AccessibilityNode> ParentOf(Key key) => Find(key).Bind(node => Indexed.Parents.Value.Find(node.FullPath));

    public Seq<AccessibilityNode> Ancestors(Key key)
        => Find(key).Map(start => toSeq(LanguageExt.List.unfold((At: start.FullPath, Seen: HashSet(start.FullPath)),
            state => Indexed.Parents.Value.Find(state.At)
                .Filter(parent => !state.Seen.Contains(parent.FullPath))
                .Map(parent => (parent, (parent.FullPath, state.Seen.TryAdd(parent.FullPath)))))).Strict()).IfNone([]);

    public Option<AccessibilityNode> SelectionOwner(Key key)
        => Find(key).Bind(item => Ancestors(item.FullPath).Find(owner => owner.SelectsItems && owner.Items.Exists(held => held.FullPath == item.FullPath)));

    public Option<InputEvent> Select(Key key, SelectionChange change)
        => Find(key).Filter(item => item.CanSelect && SelectionOwner(item.FullPath).ForAll(owner =>
                change == SelectionChange.Include ? item.Selected || owner.Properties.MultiSelectable || owner.SelectedCount is 0
                    : change != SelectionChange.Exclude || !item.Selected || !owner.SelectionRequired || owner.SelectedCount > 1))
            .Map<InputEvent>(item => new InputEvent.Assign(item.FullPath, change));

    public Seq<AccessibilityNode> TitledBy(Key key) => Find(key).Bind(node => Indexed.Titles.Value.Find(node.FullPath)).IfNone([]);

    public Option<AccessibilityNode> HitTest(SKPoint point, Option<Key> root = default, Func<AccessibilityNode, bool>? eligible = null)
        => root.Match(key => Find(key).ToSeq(), () => Roots.Rev())
            .Choose(start => toSeq(SuperEnumerable.TraverseDepthFirst((Node: start, Hit: false), entry => {
                bool contains = !entry.Hit && entry.Node.VisibleFrame.Exists(frame => frame.Contains(point));
                Seq<(AccessibilityNode Node, bool Hit)> children = entry.Hit || (!contains && entry.Node.Role == AccessibilityRole.ScrollArea)
                    ? [] : entry.Node.Children.Rev().Map(static child => (Node: child, Hit: false));
                return contains ? children.Add((entry.Node, true)) : children;
            })).Find(entry => entry.Hit && (eligible?.Invoke(entry.Node) ?? true)).Map(static entry => entry.Node)).Head;

    internal bool Contains(Seq<Key> path) => FindByPath(new Key.Path(path)).IsSome;

    private Index Indexed => s_indexes.GetValue(this, static tree => {
        Seq<(AccessibilityNode Node, Option<AccessibilityNode> Parent)> order = tree.Roots.Bind(static root =>
            toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Parent: Option<AccessibilityNode>.None),
                static held => held.Node.Children.Map(child => (child, Some(held.Node)))))).Strict();
        Seq<AccessibilityNode> nodes = order.Map(static entry => entry.Node).Strict();
        Lazy<HashMap<Key, AccessibilityNode>> byPath = new(() => toHashMap(nodes.Map(static node => (node.FullPath, node)).DistinctBy(static pair => pair.FullPath)));
        Lazy<ILookup<Key, AccessibilityNode>> byKey = new(() => nodes.Bind(static node =>
            Seq(node.Path.Last.Filter(key => key != node.Key), Some(node.Key).Filter(key => key != node.FullPath)).Somes().Map(key => (Key: key, Node: node)))
            .ToLookup(static entry => entry.Key, static entry => entry.Node));
        return new(nodes, byPath, byKey,
            Parents: new(() => toHashMap(order.Choose(static entry => entry.Parent.Map(parent => (entry.Node.FullPath, parent))).DistinctBy(static pair => pair.FullPath))),
            Titles: new(() => toHashMap(nodes.Choose(node => node.Properties.LabelledBy.Bind(key => byPath.Value.Find(key) || Optional(byKey.Value[key].TrySingle()))
                .Map(label => (Label: label.FullPath, Node: node))).GroupBy(static held => held.Label, static held => held.Node)
                .Select(static group => (group.Key, toSeq(group).Strict())))));
    });
}

public sealed record AccessibilityPeers<TPeer, TControl>(AccessibilityTree Tree) where TPeer : class where TControl : class {
    public static AccessibilityPeers<TPeer, TControl> Empty { get; } = new(AccessibilityTree.Empty);

    public HashMap<Key, TPeer> Peers { get; private init; }
    public HashMap<Key, TControl> Controls { get; private init; }

    public Option<TControl> Control(AccessibilityNode node) => node.NativeControl.Bind(Controls.Find);

    public Option<AccessibilityNode> Current(Key path, TPeer peer)
        => Peers.Find(path).Filter(held => ReferenceEquals(held, peer)).Bind(_ => Tree.FindByPath(path));

    [Description("Keeps the peer of each element that is still there. The same value comes back where neither the tree nor a control changed")]
    public (AccessibilityPeers<TPeer, TControl> Next, Seq<TPeer> Retired) Reconciled(
        AccessibilityTree tree, HashMap<Key, TControl> controls, Func<TControl, bool> speaks, Func<Key, TPeer> create) {
        return ReferenceEquals(Tree, tree) && Controls.Count == controls.Count
            && controls.ForAll((key, control) => Controls.Find(key).Exists(prior => ReferenceEquals(prior, control))) ? (this, []) : Replaced();

        (AccessibilityPeers<TPeer, TControl>, Seq<TPeer>) Replaced() {
            HashMap<Key, TPeer> peers = toHashMap(tree.Flattened.Filter(node => !node.NativeControl.Bind(controls.Find).Exists(speaks)).DistinctBy(static node => node.FullPath)
                .Select(node => (node.FullPath, Tree.FindByPath(node.FullPath).Filter(prior => prior.Identity == node.Identity)
                    .Bind(prior => Peers.Find(prior.FullPath)).IfNone(() => create(node.FullPath)))));
            return (new(tree) { Controls = controls, Peers = peers }, toSeq(Peers.AsIterable())
                .Filter(held => peers.Find(held.Key).ForAll(kept => !ReferenceEquals(kept, held.Value))).Map(static held => held.Value).Strict());
        }
    }
}
