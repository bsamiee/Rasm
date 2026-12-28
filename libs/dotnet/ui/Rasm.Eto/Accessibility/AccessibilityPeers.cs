using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;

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

    internal static Option<T> NativeIn<T>(this AccessibilityNode node, HashMap<Key, T> controls) => node.NativeControl.Bind(controls.Find);
}
