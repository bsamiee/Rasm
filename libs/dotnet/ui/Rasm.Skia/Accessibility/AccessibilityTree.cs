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
                change == SelectionChange.Include ? item.Selected || owner.MultipleSelection || owner.SelectedCount is 0
                    : change != SelectionChange.Exclude || !item.Selected || !owner.SelectionRequired || owner.SelectedCount > 1))
            .Map<InputEvent>(item => new InputEvent.Assign(item.FullPath, change));

    public Seq<AccessibilityNode> TitledBy(Key key) => Find(key).Bind(node => Indexed.Titles.Value.Find(node.FullPath)).IfNone([]);

    public Option<AccessibilityNode> HitTest(SKPoint point, Option<Key> root = default, Func<AccessibilityNode, bool>? eligible = null)
        => root.Match(key => Find(key).ToSeq(), () => Roots.Rev())
            .Choose(start => toSeq(SuperEnumerable.TraverseDepthFirst((Node: start, Hit: false), entry => {
                bool contains = !entry.Hit && entry.Node.VisibleFrame.Exists(frame => frame.Contains(point));
                Seq<(AccessibilityNode Node, bool Hit)> children = entry.Hit || (!contains && entry.Node.Role == AccessRole.ScrollArea)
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
            Titles: new(() => toHashMap(nodes.Choose(node => node.Spoken.LabelledBy.Bind(key => byPath.Value.Find(key) || Optional(byKey.Value[key].TrySingle()))
                .Map(label => (Label: label.FullPath, Node: node))).GroupBy(static held => held.Label, static held => held.Node)
                .Select(static group => (group.Key, toSeq(group).Strict())))));
    });
}

public sealed record AccessibilityPeers<TPeer>(AccessibilityTree Tree, HashMap<Key, TPeer> Peers) where TPeer : class {
    public static AccessibilityPeers<TPeer> Empty { get; } = new(AccessibilityTree.Empty, []);

    public Option<TPeer> Find(Key key) => Tree.Find(key).Bind(node => Peers.Find(node.FullPath));

    public Option<AccessibilityNode> Current(Key path, TPeer peer)
        => Peers.Find(path).Filter(held => ReferenceEquals(held, peer)).Bind(_ => Tree.FindByPath(path));

    public (AccessibilityPeers<TPeer> Next, Seq<TPeer> Retired) Reconciled(AccessibilityTree tree, Func<AccessibilityNode, bool> native, Func<AccessibilityNode, TPeer> create) {
        AccessibilityPeers<TPeer> next = new(tree, toHashMap(tree.Flattened.Filter(node => !native(node)).DistinctBy(static node => node.FullPath)
            .Select(node => (node.FullPath, Tree.FindByPath(node.FullPath).Filter(prior => prior.Identity == node.Identity)
                .Bind(prior => Peers.Find(prior.FullPath)).IfNone(() => create(node))))));
        return (next, toSeq(Peers.AsIterable()).Filter(held => next.Peers.Find(held.Key).ForAll(kept => !ReferenceEquals(kept, held.Value)))
            .Map(static held => held.Value).Strict());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AccessibilityPeers {
    extension(AccessibilityNode node) {
        public Option<T> NativeIn<T>(HashMap<Key, T> controls) => node.NativeControl.Bind(controls.Find);
    }

    extension(Seq<AccessibilityNode> nodes) {
        public Seq<(Key Path, AccessRole Role, Option<Key> Native)> Identities => nodes.Map(static node => node.Identity);
    }

    extension(AccessChangeKind change) {
        public bool HasAny(AccessChangeKind choices) => (change & choices) is not AccessChangeKind.None;
    }

    extension<T>(HashMap<Key, T> placed) where T : class {
        public bool SamePlacements(HashMap<Key, T> next)
            => placed.Count == next.Count && next.ForAll((key, control) => placed.Find(key).Exists(prior => ReferenceEquals(prior, control)));
    }
}
