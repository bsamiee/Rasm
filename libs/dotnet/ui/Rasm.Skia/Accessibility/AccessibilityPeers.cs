using Rasm.Editing;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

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
