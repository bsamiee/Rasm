using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NamedAction(Key Key, string Name);

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<InputAction> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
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
    public Seq<NamedAction> NamedActions { get; init; }
    public bool IsSecret { get; init; }
    public bool CanSelect { get; init; }

    public (Key Path, AccessRole Role, Option<Key> Native) Identity => (FullPath, Role, NativeControl);

    public Option<SKRect> VisibleFrame
        => Some(Clip.Map(clip => SKRect.Intersect(Frame, clip)).IfNone(Frame)).Filter(static frame => frame is { Width: > 0f, Height: > 0f });

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    // --- [ACTIONS]

    public bool Enabled => !Phase.Has(StyleState.Disabled);

    public bool Focusable => Enabled && Actions.Exists(static act => act != InputAction.ScrollToVisible);

    public bool Offers(InputAction act) => Enabled && Actions.Exists(act.Equals);

    public Option<InputEvent> Perform(InputAction act) => Offers(act) ? Some<InputEvent>(new InputEvent.Perform(act, new EventTarget.Element(FullPath))) : None;

    public Option<InputEvent> Perform(NamedAction action)
        => Enabled && NamedActions.Exists(action.Equals) ? Some<InputEvent>(new InputEvent.Invoke(FullPath, action.Key)) : None;

    // --- [VALUES]

    public bool Secret(Option<TextSession> entering = default)
        => IsSecret || Spoken.Text.Exists(static text => text.Secret)
            || entering.Exists(session => session.Rules.Secret && session.Field == FullPath);

    public Option<AccessValue> Value(Option<TextSession> entering = default) => Spoken.Value.Filter(_ => !Secret(entering));

    public Option<AccessRange> Range(Option<TextSession> entering = default) => Spoken.Range.Filter(_ => !Secret(entering));

    public Option<AccessRange> WritableRange(Option<TextSession> entering = default) => Range(entering).Filter(range => Enabled && range.Settable);

    public AccessibilityText Text(Option<TextSession> entering = default) => new(this, entering);

    public Option<string> Name(Option<TextSession> entering = default) => Spoken.Label || Text(entering).Content.Filter(_ => IsWritten);

    internal bool IsWritten => Role == AccessRole.Text || Role == AccessRole.Heading || Spoken.Grid.Exists(static grid => grid.IsHeader);

    public Option<string> LiveText(QuantityFormat format)
        => !Spoken.Live.Announces ? None : Accessible.Joined(Spoken.Spoken(format, Secret()).ToSeq()
            + (Secret() || Spoken.Value.IsSome || Spoken.Range.IsSome || Spoken.StatusText.IsSome ? [] : Children.Bind(child =>
                toSeq(SuperEnumerable.TraverseDepthFirst(child, static node => node.Secret() || node.Spoken.Live.Announces ? [] : node.Children))
                    .Choose(node => !node.Secret() && !node.Spoken.Live.Announces && (node.Role == AccessRole.Text || node.Role == AccessRole.Status)
                        ? node.Spoken.Spoken(format) : None))), distinct: true);

    // --- [COLLECTIONS]

    public Seq<AccessibilityNode> Items => Role.Owns.IsSome ? CollectOwned(Role, Children) : [];

    public bool Selected => Phase.Has(StyleState.Chosen) || Spoken.Collection.Exists(static collection => collection.Selected);

    public bool SelectsItems => Role.IsCollection && Role != AccessRole.Menu;

    public bool MultipleSelection => Spoken.Collection.Exists(static collection => collection.MultiSelectable);

    public bool SelectionRequired => Role == AccessRole.RadioGroup || Role == AccessRole.TabList;

    public int SelectedCount => Spoken.Collection.Bind(static collection => collection.SelectedCount).IfNone(() => Items.Filter(static item => item.Selected).Count);

    // --- [GRIDS]

    public bool HasGrid => Role == AccessRole.Grid || Spoken.Grid.Exists(static grid => grid.IsContainer);

    public int GridCount(PhysicalAxis along) => Spoken.Grid.Bind(grid => grid.Count(along)).IfNone(0);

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
