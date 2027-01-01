using System.Diagnostics.CodeAnalysis;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union AccessibilityAction(InputAction, Key, double, string, TextSelection, SelectionChange);

public sealed record AccessibilityNode(Key Key, AccessibilityProperties Properties, Seq<InputAction> Actions, ViewPhase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal sealed record Placement(Seq<Key> Path, NodePlace Place, SKRect Frame, int Layer) {
        internal Key.Path Address { get; } = new(Path);
        internal Option<TextGeometry> Geometry { get; init; }
        internal Option<OutlineKey> Shape { get; init; }
        internal Option<(Figure Figure, float HalfStroke, float Icon)> Mark { get; init; }
        internal Seq<SKRect> Runs { get; init; }
        internal SKRect Clip { get; } = Place.Transform.MapRect(SKRect.Intersect(Frame, Place.Clip));

        internal bool Contains(SKPoint point)
            => Place.Unclipped(point) && Place.Local(point).Exists(local => Mark.Match(
                Some: mark => Place.Plot.Exists(plot => mark.Figure.Hits(plot, local, 0f, mark.HalfStroke, mark.Icon)),
                None: () => Runs.IsEmpty ? Shape.Map(key => Outline.Covers(key, local - Frame.Location)).IfNone(() => Frame.Contains(local))
                    : Runs.Exists(run => run.Contains(local))));

        public bool Equals([NotNullWhen(true)] Placement? other) => other is not null && Path == other.Path && Clip == other.Clip && Layer == other.Layer;
        public override int GetHashCode() => HashCode.Combine(Path, Clip, Layer);
    }

    internal Option<Placement> Placed { get; init; }
    internal Seq<Key> Path => Placed.Map(static held => held.Path).IfNone([]);
    public Option<Key> NativeControl { get; init; }
    public Seq<(Key Command, string Name)> NamedActions { get; init; }
    public bool HasText { get; init; }
    public bool CanSelect { get; init; }
    public bool Virtualized { get; init; }

    public Key FullPath => Placed.Map<Key>(static held => held.Address).IfNone(Key);
    public AccessibilityRole Role => Properties.Role.IfNone(AccessibilityRole.Group);
    internal (Key Path, AccessibilityRole Role, Option<Key> Native) Identity => (FullPath, Role, NativeControl);

    public Option<SKRect> VisibleFrame
        => Some(Placed.Map(held => SKRect.Intersect(Frame, held.Clip)).IfNone(Frame)).Filter(static frame => frame is { Width: > 0f, Height: > 0f });

    public static bool SameElements(Seq<AccessibilityNode> left, Seq<AccessibilityNode> right)
        => left.Map(static node => node.Identity) == right.Map(static node => node.Identity);

    // --- [ACTIONS]

    public bool Enabled => !Phase.Has(StyleState.Disabled);
    public bool Focusable => Enabled && Actions.Exists(static act => act != InputAction.ScrollToVisible);

    public bool Offers(InputAction act) => act == InputAction.Focus ? Focusable : Enabled && Actions.Exists(act.Equals);

    public Option<InputEvent> Act(AccessibilityAction action)
        => Enabled && (action switch {
            InputAction act => Offers(act),
            Key command => NamedActions.Exists(named => named.Command == command),
            double => WritableRange.IsSome,
            string => Text().Writable,
            TextSelection => Text().Navigable,
            SelectionChange => CanSelect,
            null => false,
        }) ? Some<InputEvent>(new InputEvent.Act(FullPath, action)) : None;

    // --- [VALUES]

    public Option<AccessibilityRange> WritableRange => Properties.Range.Filter(range => Enabled && range.Settable);
    public Option<bool> Checked => Phase.Has(StyleState.Mixed) ? None : Some(Selected);

    internal Option<string> StatusAlone
        => Properties.StatusText.Filter(text => Role == AccessibilityRole.Status && Properties is { Secret: false, Value.IsNone: true, Range.IsNone: true } && Properties.Label != Some(text));

    internal bool IsWritten => Role == AccessibilityRole.Text || Role == AccessibilityRole.Heading || Properties.Grid.Exists(static grid => grid.IsHeader);
    private bool Quiet => !Properties.Secret && Properties.Live.IsNone;

    public NavigableText Text(Option<TextSession> entering = default) => new(this, entering);
    public Option<string> Name(Option<TextSession> entering = default) => Properties.Label || Text(entering).Content.Filter(_ => IsWritten || StatusAlone.IsSome);

    internal Option<string> LiveText(QuantityFormat format)
        => Properties.Live.IsNone ? None : AccessibilityProperties.Joined([
            .. Properties.Spoken(format).ToSeq(),
            .. Properties.Secret || Properties.Value.IsSome || Properties.Range.IsSome || Properties.StatusText.IsSome ? [] : Children.Bind(child =>
                toSeq(SuperEnumerable.TraverseDepthFirst(child, static node => node.Quiet ? node.Children : []))
                    .Filter(static node => node.Quiet && (node.Role == AccessibilityRole.Text || node.Role == AccessibilityRole.Status)).Choose(node => node.Properties.Spoken(format))),
        ], distinct: true);

    // --- [COLLECTIONS]

    public Seq<AccessibilityNode> Items => Role.Owns.IsSome ? CollectOwned(Role, Children) : [];
    public bool Selected => Phase.Has(StyleState.Chosen) || Properties.Selected;
    public bool SelectsItems => Role.IsCollection && Role != AccessibilityRole.Menu;
    public bool SelectionRequired => Role == AccessibilityRole.RadioGroup || Role == AccessibilityRole.TabList;
    public int SelectedCount => Properties.SelectedCount.IfNone(() => Items.Filter(static item => item.Selected).Count);

    // --- [GRIDS]

    public bool HasGrid => Role == AccessibilityRole.Grid || Properties.Grid.Exists(static grid => grid.IsContainer);
    public Seq<AccessibilityNode> GridRows => CollectOwned(AccessibilityRole.Grid, Children).Filter(static item => item.GridRow);

    public Seq<AccessibilityNode> GridCells
        => GridRow ? CollectOwned(AccessibilityRole.Row, Children) : CollectOwned(AccessibilityRole.Grid, Children)
            .Bind(static item => item.GridRow ? CollectOwned(AccessibilityRole.Row, item.Children) : Seq(item));

    internal bool CollectionWrapper => Role == AccessibilityRole.ScrollArea || Role == AccessibilityRole.Group;
    internal bool GridRow => Role.IsGridRow(Properties.Grid);

    public int GridCount(PhysicalAxis along) => Properties.Grid.Bind(grid => grid.Count(along)).IfNone(0);

    public Option<AccessibilityNode> CellAt(int row, int column) {
        Seq<AccessibilityNode> rows = GridRows;
        return row < 0 || column < 0 ? None
            : GridCells.Find(cell => cell.Properties.Grid.Exists(grid => grid.Covers(row, column)))
                || rows.Find(held => held.Properties.Grid.Exists(grid => grid.Overlaps(PhysicalAxis.Vertical, row)))
                    .Bind(held => held.GridCells.Find(cell => cell.Properties.Grid.Exists(grid => grid.RowIndex.IsNone && grid.Overlaps(PhysicalAxis.Horizontal, column))))
                || (rows.Exists(static held => held.Virtualized || held.Properties.Grid.Exists(static grid => grid.RowIndex.IsSome))
                    ? None : rows.At(row).Bind(held => held.GridCells.At(column)
                        .Filter(static cell => cell.Properties.Grid.ForAll(static grid => grid.RowIndex.IsNone && grid.ColumnIndex.IsNone))));
    }

    public Seq<AccessibilityNode> GridHeaders(PhysicalAxis along) {
        Seq<AccessibilityNode> cells = GridCells;
        HashSet<Option<int>> headerRows = toHashSet(cells.Choose(static cell => cell.Properties.Grid).GroupBy(static grid => grid.RowIndex)
            .Where(static row => row.Key.IsSome && (row.Any(static grid => grid.HeaderAxis == Some(PhysicalAxis.Horizontal))
                || row.All(static grid => (grid.IsHeader && grid.HeaderAxis != Some(PhysicalAxis.Vertical)) || grid.ColumnIndex == Some(0))))
            .Select(static row => row.Key));
        return cells.Filter(cell => cell.Properties.Grid.Exists(grid => grid.IsHeader
            && grid.HeaderAxis.Map(axis => axis == along).IfNone(() => headerRows.Contains(grid.RowIndex) == (along == PhysicalAxis.Horizontal))));
    }

    public Seq<AccessibilityNode> HeadersFor(AccessibilityNode cell, PhysicalAxis along)
        => cell.Properties.Grid.Bind(grid => grid.Index(along).Map(position => (Position: position, Span: grid.Span(along))))
            .Map(target => GridHeaders(along).Filter(header => header.FullPath != cell.FullPath
                && header.Properties.Grid.Exists(grid => grid.Overlaps(along, target.Position, target.Span))))
            .IfNone([]);

    internal bool OwnedBy(AccessibilityRole role)
        => role.AcceptsChild(Role) || (role == AccessibilityRole.Grid && GridRow)
            || (!Role.Composite && Properties.Grid.Exists(grid => grid.Index(PhysicalAxis.Horizontal).IsSome
                && (role == AccessibilityRole.Row || (role == AccessibilityRole.Grid && grid.Index(PhysicalAxis.Vertical).IsSome))));

    internal static Seq<AccessibilityNode> CollectOwned(AccessibilityRole role, Seq<AccessibilityNode> children)
        => children.Bind(static child => toSeq(SuperEnumerable.TraverseDepthFirst(child,
            static node => node.CollectionWrapper ? node.Children : []))).Filter(item => item.OwnedBy(role));
}
