using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path { get; init; }
    internal Option<SKRect> Clip { get; init; }
    public int LogicalOrder { get; init; }
    public bool IsNative { get; init; }
    public Option<Key> NativeControl { get; init; }
    public bool IsSecret { get; init; }

    public Key FullPath => Path.IsEmpty ? Key : new Key.Path(Path);

    public Option<SKRect> VisibleFrame => Some(Clip.Map(clip => SKRect.Intersect(Frame, clip)).IfNone(Frame)).Filter(static frame => !frame.IsEmpty);

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    public bool Secret(Option<TextSession> entering)
        => IsSecret || Spoken.Text.Exists(static text => text.Secret)
            || entering.Exists(session => session.Rules.Secret && (session.Field == Key || session.Field == FullPath));

    public Option<AccessValue> Value(Option<TextSession> entering) => Spoken.Value.Filter(_ => !Secret(entering));

    public Option<AccessText> TextPattern(Option<TextSession> entering) => Spoken.Text.Filter(_ => !Secret(entering));

    public Option<AccessRange> RangePattern => Spoken.Range || AccessRange.From(Spoken.Value);

    internal bool Selected => Phase.Has(StyleState.Chosen) || Spoken.Collection.Exists(static collection => collection.Selected);
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes.Value;

    public Seq<AccessibilityNode> NativePlacements => Indexed.Natives.Value;

    public Option<AccessibilityNode> Find(Key key) => FindByPath(key) || Indexed.ByKey.Value.Find(key);

    public Option<AccessibilityNode> FindByPath(Key fullPath) => Indexed.ByPath.Value.Find(fullPath);

    public HashMap<Key, AccessibilityNode> Parents => Indexed.Parents.Value;

    internal bool Contains(Seq<Key> path) => Indexed.Paths.Value.Contains(path);

    private Index Indexed => s_indexes.GetValue(this, static tree => new Index(tree.Roots));

    private sealed class Index(Seq<AccessibilityNode> roots) {
        private readonly Seq<(AccessibilityNode Node, Option<AccessibilityNode> Parent)> _order =
            roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Parent: Option<AccessibilityNode>.None),
                static held => held.Node.Children.Map(child => (child, Some(held.Node)))))).Strict();

        internal Lazy<Seq<AccessibilityNode>> Nodes => field ??= new(() => _order.Map(static item => item.Node).Strict());

        internal Lazy<HashMap<Key, AccessibilityNode>> ByPath => field ??= new(() =>
            toHashMap(Nodes.Value.Map(static node => (node.FullPath, node)).DistinctBy(static pair => pair.FullPath)));

        internal Lazy<HashMap<Key, AccessibilityNode>> ByKey => field ??= new(() =>
            toHashMap(Nodes.Value.GroupBy(static node => node.Key)
                .Where(static group => group.Exactly(1)).Select(static group => (group.Key, group.First()))));

        internal Lazy<HashMap<Key, AccessibilityNode>> Parents => field ??= new(() =>
            toHashMap(_order.Choose(static item => item.Parent.Map(parent => (item.Node.FullPath, parent))).DistinctBy(static pair => pair.FullPath)));

        internal Lazy<Seq<AccessibilityNode>> Natives => field ??= new(() =>
            Nodes.Value.Filter(static node => node.IsNative).Strict());

        internal Lazy<HashSet<Seq<Key>>> Paths => field ??= new(() => toHashSet(Nodes.Value.Map(static node => node.Path)));
    }

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => new(map.Inert(tree.Pane) ? [] : new AccessibilityProjection(tree, open).Projected([tree.Layout], None, absorbed: false, Accessible.Derived, 0).Run().Nodes,
            tree.Layout.Cascade.Theme.Host.Format);
}
