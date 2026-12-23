using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path {
        get;
        init {
            field = value;
            Address = Key is Key.Path path && path.Segments == value ? path : new(value);
        }
    }
    private Key.Path? Address { get; init; }
    public Key FullPath => Address ?? Key;
    internal Option<SKRect> Clip { get; init; }
    public Option<Key> NativeControl { get; init; }
    public bool IsSecret { get; init; }
    public bool CanSelect { get; init; }

    public (Key Path, AccessRole Role, Option<Key> Native) Identity => (FullPath, Role, NativeControl);

    public Option<SKRect> VisibleFrame
        => Some(Clip.Map(clip => SKRect.Intersect(Frame, clip)).IfNone(Frame)).Filter(static frame => frame is { Width: > 0f, Height: > 0f });

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    public bool Enabled => !Phase.Has(StyleState.Disabled);

    public bool Focusable => Enabled && Actions.Exists(static act => act != Act.ScrollToVisible);

    public bool Selected => Phase.Has(StyleState.Chosen) || Spoken.Collection.Exists(static collection => collection.Selected);

    // --- [VALUES]

    public Option<TextSession> ActiveText(Option<TextSession> entering)
        => Secret() ? None : entering.Filter(session => session.Field == FullPath && !session.Rules.Secret);

    public bool Secret(Option<TextSession> entering = default)
        => IsSecret || Spoken.Text.Exists(static text => text.Secret)
            || entering.Exists(session => session.Rules.Secret && session.Field == FullPath);

    public Option<AccessValue> Value(Option<TextSession> entering) => Spoken.Value.Filter(_ => !Secret(entering));

    public Option<AccessText> TextPattern(Option<TextSession> entering) => Spoken.Text.Filter(_ => !Secret(entering));

    public Option<AccessRange> RangePattern => Spoken.Range.Filter(_ => !Secret());

    public Option<string> TextContent(Option<TextSession> entering)
        => ActiveText(entering).Map(static session => session.Selection.Text)
            || Value(entering).Bind(static held => held is AccessValue.Text spoken ? Some(spoken.Value) : None);

    public (int Start, int End) SelectionRange(Option<TextSession> entering)
        => TextContent(entering).Map(text => {
            (int start, int end) = ActiveText(entering).Map(static session => session.Selection.Range)
                .IfNone(() => TextPattern(entering).Bind(static pattern => pattern.Selection).Map(static held => held.Range).IfNone((0, 0)));
            int low = int.Clamp(int.Min(start, end), 0, text.Length);
            return (low, int.Clamp(int.Max(start, end), low, text.Length));
        }).IfNone((0, 0));

    public Option<string> LiveText(QuantityFormat format)
        => !Spoken.Live.Announces ? None : Accessible.Joined(Spoken.Spoken(format, Secret()).ToSeq()
            + (Secret() || Spoken.Value.IsSome || Spoken.Range.IsSome || Spoken.StatusText.IsSome ? [] : Children.Bind(child =>
                toSeq(SuperEnumerable.TraverseDepthFirst(child, static node => node.Secret() || node.Spoken.Live.Announces ? [] : node.Children))
                    .Choose(node => !node.Secret() && !node.Spoken.Live.Announces && (node.Role == AccessRole.Text || node.Role == AccessRole.Status)
                        ? node.Spoken.Spoken(format) : None))), distinct: true);

    // --- [COLLECTIONS]

    public Seq<AccessibilityNode> Items => Role.Owns.IsSome ? CollectOwned(Role, Children) : [];

    public Seq<AccessibilityNode> GridRows => CollectOwned(AccessRole.Grid, Children).Filter(static item => item.GridRow);

    public Seq<AccessibilityNode> GridCells
        => GridRow ? CollectOwned(AccessRole.Row, Children) : CollectOwned(AccessRole.Grid, Children)
            .Bind(static item => item.GridRow ? CollectOwned(AccessRole.Row, item.Children) : Seq(item));

    public Option<AccessibilityNode> CellAt(int row, int column) {
        Seq<AccessibilityNode> rows = GridRows;
        return row < 0 || column < 0 ? None
            : GridCells.Find(cell => cell.Spoken.Grid.Exists(grid => grid.Covers(row, column)))
                || rows.Find(held => held.Spoken.Grid.Exists(grid => grid.Overlaps(PhysicalAxis.Vertical, row)))
                    .Bind(held => held.GridCells.Find(cell => cell.Spoken.Grid.Exists(grid => grid.RowIndex.IsNone && grid.Overlaps(PhysicalAxis.Horizontal, column))))
                || (rows.Exists(static held => held.Virtual || held.Spoken.Grid.Exists(static grid => grid.RowIndex.IsSome))
                    ? None : rows.At(row).Bind(held => held.GridCells.At(column)
                        .Filter(static cell => cell.Spoken.Grid.ForAll(static grid => grid.RowIndex.IsNone && grid.ColumnIndex.IsNone))));
    }

    public Seq<AccessibilityNode> GridHeaders(PhysicalAxis along) {
        Seq<AccessibilityNode> cells = GridCells;
        HashSet<Option<int>> headerRows = toHashSet(cells.Choose(static cell => cell.Spoken.Grid).GroupBy(static grid => grid.RowIndex)
            .Where(static row => row.Key.IsSome && (row.Any(static grid => grid.HeaderAxis == Some(PhysicalAxis.Horizontal))
                || row.All(static grid => (grid.IsHeader && grid.HeaderAxis != Some(PhysicalAxis.Vertical)) || grid.ColumnIndex == Some(0))))
            .Select(static row => row.Key));
        return cells.Filter(cell => cell.Spoken.Grid.Exists(grid => grid.IsHeader
            && grid.HeaderAxis.Map(axis => axis == along).IfNone(() => headerRows.Contains(grid.RowIndex) == (along == PhysicalAxis.Horizontal))));
    }

    public Seq<AccessibilityNode> HeadersFor(AccessibilityNode cell, PhysicalAxis along)
        => cell.Spoken.Grid.Bind(grid => grid.Index(along).Map(position => (Position: position, Span: grid.Span(along))))
            .Map(target => GridHeaders(along).Filter(header => header.FullPath != cell.FullPath
                && header.Spoken.Grid.Exists(grid => grid.Overlaps(along, target.Position, target.Span))))
            .IfNone([]);

    internal bool Virtual => Spoken.Collection.Exists(static set => set.VirtualKey.IsSome);

    internal bool CollectionWrapper => Role == AccessRole.ScrollArea || Role == AccessRole.Group;

    internal bool GridRow => Role.IsGridRow(Spoken.Grid);

    internal bool OwnedBy(AccessRole role)
        => role.AcceptsChild(Role) || (role == AccessRole.Grid && GridRow)
            || (!Role.Composite && Spoken.Grid.Exists(grid => grid.Index(PhysicalAxis.Horizontal).IsSome
                && (role == AccessRole.Row || (role == AccessRole.Grid && grid.Index(PhysicalAxis.Vertical).IsSome))));

    internal static Seq<AccessibilityNode> CollectOwned(AccessRole role, Seq<AccessibilityNode> children)
        => children.Bind(static child => toSeq(SuperEnumerable.TraverseDepthFirst(child,
            static node => node.CollectionWrapper ? node.Children : []))).Filter(item => item.OwnedBy(role));
}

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
