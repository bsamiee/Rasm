using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Eto.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfElementPeer(WpfAccessibility.Surface surface, Key path)
    : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider,
    ISelectionProvider, ISelectionItemProvider, IScrollProvider, IScrollItemProvider,
    IGridProvider, IGridItemProvider, ITableProvider, ITableItemProvider,
    ITextProvider, IItemContainerProvider, IVirtualizedItemProvider {
    private readonly WpfAccessibility.Surface _surface = surface;
    private Option<AccessibilityNode> Current => _surface.Current(path, this);
    internal AccessibilityNode Node => Current.ValueUnsafe() ?? throw new ElementNotAvailableException();

    internal NavigableText Text => Node.Text(_surface.Entering);

    // --- [CHANGES]

    internal Unit Revised(AccessibilityNode prior, bool placementChanged) {
        AccessibilityNode next = Node;
        bool childrenChanged = placementChanged || !AccessibilityNode.SameElements(prior.Children, next.Children);
        bool geometryChanged = prior.Frame != next.Frame || prior.VisibleFrame != next.VisibleFrame;
        if (childrenChanged) ResetChildrenCache();
        if (childrenChanged || geometryChanged) InvalidatePeer();
        return unit;
    }

    internal Unit Changed(AccessibilityNode prior, QuantityFormat priorFormat, AccessibilityChangeKind details) {
        Option<TextSession> entering = _surface.Entering;
        QuantityFormat format = _surface.Tree.Format;
        const AccessibilityChangeKind Words = AccessibilityChangeKind.Value | AccessibilityChangeKind.Text | AccessibilityChangeKind.Range | AccessibilityChangeKind.Live;
        ChangedProperty(AccessibilityChangeKind.Label | AccessibilityChangeKind.Value | AccessibilityChangeKind.Live, AutomationElementIdentifiers.NameProperty, held => held.Name(entering).ValueUnsafe());
        ChangedProperty(AccessibilityChangeKind.Help | AccessibilityChangeKind.Validation, AutomationElementIdentifiers.HelpTextProperty, static held => held.Properties.Description.ValueUnsafe());
        ChangedProperty(AccessibilityChangeKind.Validation | AccessibilityChangeKind.Live, AutomationElementIdentifiers.ItemStatusProperty, static held => held.Properties.Status.ValueUnsafe());
        ChangedProperty(AccessibilityChangeKind.Validation, AutomationElementIdentifiers.IsRequiredForFormProperty, static held => held.Properties.Required);
        if (!Node.Properties.Secret && !prior.Properties.Secret) {
            ChangedProperty(Words, ValuePatternIdentifiers.ValueProperty,
                held => held.Text(entering).Spoken(format).ValueUnsafe(),
                held => held.Text().Spoken(priorFormat).ValueUnsafe());
            ChangedProperty(AccessibilityChangeKind.Range, RangeValuePatternIdentifiers.ValueProperty, static held => held.Properties.Range.Map(static range => range.Value).IfNone(double.NaN));
        }

        ChangedProperty(AccessibilityChangeKind.Range | AccessibilityChangeKind.Enabled, RangeValuePatternIdentifiers.IsReadOnlyProperty, static held => held.WritableRange.IsNone);
        ChangedProperty(Words | AccessibilityChangeKind.Enabled, ValuePatternIdentifiers.IsReadOnlyProperty, held => !held.Text(entering).Writable);
        if (Node.Role.Toggleable)
            ChangedProperty(AccessibilityChangeKind.Value, TogglePatternIdentifiers.ToggleStateProperty, static held => Toggled(held));
        if (Node.Role.Selectable) {
            ChangedProperty(AccessibilityChangeKind.Collection | AccessibilityChangeKind.Selection, AutomationElementIdentifiers.IsSelectionItemPatternAvailableProperty,
                held => (held.CanSelect || held.Selected) && SelectionOwner.IsSome);
            ChangedProperty(AccessibilityChangeKind.Value | AccessibilityChangeKind.Selection, SelectionItemPatternIdentifiers.IsSelectedProperty, static held => held.Selected);
            if (prior.Selected != Node.Selected) SelectionOwner.Iter(owner => Raised(raises: true, Node.Selected
                ? owner.Properties.MultiSelectable && owner.SelectedCount > 1
                    ? AutomationEvents.SelectionItemPatternOnElementAddedToSelection : AutomationEvents.SelectionItemPatternOnElementSelected
                : AutomationEvents.SelectionItemPatternOnElementRemovedFromSelection));
        }

        ChangedProperty(AccessibilityChangeKind.Expanded, ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, static held => Expansion(held));
        ChangedProperty(AccessibilityChangeKind.Enabled, AutomationElementIdentifiers.IsEnabledProperty, static held => held.Enabled);
        ChangedProperty(AccessibilityChangeKind.Grid, GridPatternIdentifiers.RowCountProperty, static held => held.GridCount(PhysicalAxis.Vertical));
        ChangedProperty(AccessibilityChangeKind.Grid, GridPatternIdentifiers.ColumnCountProperty, static held => held.GridCount(PhysicalAxis.Horizontal));
        if (Node.SelectsItems)
            ChangedProperty(AccessibilityChangeKind.Collection, SelectionPatternIdentifiers.CanSelectMultipleProperty, static held => held.Properties.MultiSelectable);

        Raised(details.HasFlag(AccessibilityChangeKind.Text) && Readable, AutomationEvents.TextPatternOnTextChanged);
        Raised(details.HasFlag(AccessibilityChangeKind.Selection) && Readable, AutomationEvents.TextPatternOnTextSelectionChanged);
        Raised(details.HasFlag(AccessibilityChangeKind.Selection) && Node.SelectsItems, AutomationEvents.SelectionPatternOnInvalidated);
        return unit;

        void Raised(bool raises, AutomationEvents raised) {
            if (raises && ListenerExists(raised)) RaiseAutomationEvent(raised);
        }

        void ChangedProperty(AccessibilityChangeKind changes, AutomationProperty property, Func<AccessibilityNode, object?> read, Func<AccessibilityNode, object?>? previous = null) {
            if ((details & changes) is AccessibilityChangeKind.None) return;
            object? before = (previous ?? read)(prior);
            object? after = read(Node);
            if (!Equals(before, after)) RaisePropertyChangedEvent(property, before, after);
        }
    }

    // --- [ELEMENT]

    protected override string? GetAcceleratorKeyCore() => Node.Properties.Shortcut.Map(static shortcut => shortcut.Spelled).ValueUnsafe();

    protected override string GetAccessKeyCore() => "";

    protected override AutomationControlType GetAutomationControlTypeCore()
        => Node.Properties.Grid.Exists(static grid => grid.IsHeader) ? AutomationControlType.HeaderItem : Node.Role.Map(
            text: AutomationControlType.Text, image: AutomationControlType.Image, heading: AutomationControlType.Text,
            link: AutomationControlType.Hyperlink, button: AutomationControlType.Button, menuButton: AutomationControlType.Button,
            popUpButton: AutomationControlType.ComboBox, disclosure: AutomationControlType.Button,
            checkBox: AutomationControlType.CheckBox, @switch: AutomationControlType.Button,
            radio: AutomationControlType.RadioButton, tab: AutomationControlType.TabItem,
            listItem: AutomationControlType.ListItem, treeItem: AutomationControlType.TreeItem,
            gridCell: AutomationControlType.DataItem, menuItem: AutomationControlType.MenuItem,
            slider: AutomationControlType.Slider, handle: AutomationControlType.Thumb, separator: AutomationControlType.Separator,
            textBox: AutomationControlType.Edit, comboBox: AutomationControlType.ComboBox, progressBar: AutomationControlType.ProgressBar, group: AutomationControlType.Group,
            scrollArea: AutomationControlType.Pane, status: AutomationControlType.Group, dialog: AutomationControlType.Pane,
            popover: AutomationControlType.Pane, tooltip: AutomationControlType.ToolTip, toolbar: AutomationControlType.ToolBar,
            radioGroup: AutomationControlType.Group, tabList: AutomationControlType.Tab, list: AutomationControlType.List,
            tree: AutomationControlType.Tree, row: AutomationControlType.DataItem, grid: AutomationControlType.DataGrid, menu: AutomationControlType.Menu);

    protected override string GetAutomationIdCore() => Node.FullPath.ToString();

    protected override Rect GetBoundingRectangleCore() => _surface.Screened(Node.Frame);

    protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(Node.Children);

    protected override string GetClassNameCore() => nameof(WpfElementPeer);

    protected override Point GetClickablePointCore()
        => Node.VisibleFrame.Map(_surface.Screened).IfNone(Rect.Empty) switch {
            { IsEmpty: true } => new Point(double.NaN, double.NaN),
            var bounds => new Point(bounds.Left + bounds.Width / 2d, bounds.Top + bounds.Height / 2d),
        };

    protected override System.Collections.Generic.List<AutomationPeer> GetControlledPeersCore()
        => [.. (Node.Properties.Controls.ToSeq() + Node.Properties.Owns).Choose(_surface.AnyPeer)];

    protected override AutomationHeadingLevel GetHeadingLevelCore()
        => Node.Role == AccessibilityRole.Heading
            ? (AutomationHeadingLevel)int.Clamp(Node.Properties.Level.IfNone(1), 1, 9)
            : AutomationHeadingLevel.None;

    protected override string? GetHelpTextCore() => Node.Properties.Description.ValueUnsafe();

    protected override string GetItemStatusCore() => Node.Properties.Status.IfNone("");

    protected override string GetItemTypeCore() => "";

    protected override AutomationPeer? GetLabeledByCore() => Node.Properties.LabelledBy.Bind(_surface.AnyPeer).ValueUnsafe();

    protected override string? GetNameCore() => Node.Name(_surface.Entering).ValueUnsafe();

    protected override AutomationOrientation GetOrientationCore()
        => Node.Properties.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical))
            .IfNone(AutomationOrientation.None);

    protected override AutomationLiveSetting GetLiveSettingCore()
        => Node.Properties.Live.Map(static live => live.Map(polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive)).IfNone(AutomationLiveSetting.Off);

    protected override AutomationPeer? GetPeerFromPointCore(Point point) => _surface.HitPeer(point, Some(Node.FullPath)).ValueUnsafe();

    protected override int GetPositionInSetCore() => Node.Properties.PositionInSet.IfNone(-1);

    protected override int GetSizeOfSetCore() => Node.Properties.SetSize.IfNone(-1);

    protected override bool HasKeyboardFocusCore() => Node.Phase.Has(StyleState.Focused);

    protected override bool IsContentElementCore() => true;

    protected override bool IsControlElementCore() => true;

    protected override bool IsDialogCore() => Node.Role == AccessibilityRole.Dialog;

    protected override bool IsEnabledCore() => Node.Enabled;

    protected override bool IsKeyboardFocusableCore() => Node.Focusable;

    protected override bool IsOffscreenCore() => !_surface.IsVisible || Node.VisibleFrame.IsNone;

    protected override bool IsPasswordCore() => Node.Properties.Secret;

    protected override bool IsRequiredForFormCore() => Node.Properties.Required;

    protected override void SetFocusCore() => ignore(Node.Focus.Exists(Send));

    public override object? GetPattern(PatternInterface patternInterface)
        => (patternInterface switch {
            PatternInterface.Invoke => !Node.Role.Toggleable && Activation.IsSome,
            PatternInterface.Toggle => Node.Role.Toggleable && Node.Offers(InputAction.Press),
            PatternInterface.RangeValue => Node.Role != AccessibilityRole.ScrollArea && Range.IsSome,
            PatternInterface.Scroll => Node.Role == AccessibilityRole.ScrollArea && Node.Properties.Orientation.IsSome && Range.IsSome,
            PatternInterface.ScrollItem => CanScrollIntoView,
            PatternInterface.Value => Text is var text && (text.Navigable || (text.Content || Node.Properties.Value).Exists(said => Node.Name(_surface.Entering) != Some(said))),
            PatternInterface.Text => Readable,
            PatternInterface.ExpandCollapse => Node.Properties.Expanded.IsSome && (ExpandAction(wanted: true) || ExpandAction(wanted: false)).IsSome,
            PatternInterface.Selection => Node.SelectsItems,
            PatternInterface.SelectionItem => SelectionItem,
            PatternInterface.Grid or PatternInterface.Table => Node.HasGrid,
            PatternInterface.GridItem or PatternInterface.TableItem => GridOwner.IsSome,
            PatternInterface.ItemContainer => Node.Role.IsCollection,
            PatternInterface.VirtualizedItem => Node.Virtualized,
            _ => false,
        }) ? this : null;

    private Option<InputAction> Activation
        => (Node.CanSelect && SelectionItem ? Seq(InputAction.Confirm, InputAction.ShowMenu) : Seq(InputAction.Press, InputAction.Confirm, InputAction.ShowMenu)).Find(Node.Offers);

    private Option<AccessibilityRange> Range => Node.Properties.Range;

    private bool Readable => Text is var text && (text.Navigable || text.Content.IsSome);

    // --- [CONTROLS]

    void IInvokeProvider.Invoke() => Acted(Activation.IfNone(static () => throw new InvalidOperationException(nameof(IInvokeProvider.Invoke))));

    ToggleState IToggleProvider.ToggleState => Toggled(Node);

    void IToggleProvider.Toggle() => Acted(InputAction.Press);

    double IRangeValueProvider.Value => Range.Map(static range => range.Value).IfNone(double.NaN);

    double IRangeValueProvider.Minimum => Range.Map(static range => range.Min).IfNone(double.NaN);

    double IRangeValueProvider.Maximum => Range.Map(static range => range.Max).IfNone(double.NaN);

    double IRangeValueProvider.SmallChange => Range.Bind(static range => range.SmallStep).IfNone(double.NaN);

    double IRangeValueProvider.LargeChange => Range.Bind(static range => range.LargeStep).IfNone(double.NaN);

    bool IRangeValueProvider.IsReadOnly => Node.WritableRange.IsNone;

    void IRangeValueProvider.SetValue(double value) {
        RequireEnabled();
        ignore(Send(Node.Assign(value).IfNone(static () => throw new InvalidOperationException(nameof(IRangeValueProvider.IsReadOnly)))));
        if (!Range.Exists(range => range.Accepts(value))) throw new ArgumentOutOfRangeException(nameof(value));
    }

    string IValueProvider.Value
        => Node.Properties.Secret ? throw new InvalidOperationException(nameof(IsPasswordCore)) : Text.Spoken(_surface.Tree.Format).IfNone("");

    bool IValueProvider.IsReadOnly => !Text.Writable;

    void IValueProvider.SetValue(string value) {
        RequireEnabled();
        ignore(Send(Text.Assign(value).IfNone(static () => throw new InvalidOperationException(nameof(IValueProvider.IsReadOnly)))));
    }

    ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(Node);

    void IExpandCollapseProvider.Expand() => Expanded(wanted: true);

    void IExpandCollapseProvider.Collapse() => Expanded(wanted: false);

    private void Expanded(bool wanted) {
        RequireEnabled();
        Node.Properties.Expanded.Filter(open => open != wanted)
            .Iter(_ => Acted(ExpandAction(wanted).IfNone(static () => throw new InvalidOperationException(nameof(IExpandCollapseProvider)))));
    }

    private Option<InputAction> ExpandAction(bool wanted)
        => Node.Role == AccessibilityRole.MenuItem
            ? Some(_surface.Tree.Format.Culture.TextInfo.IsRightToLeft == wanted ? InputAction.Left : InputAction.Right).Filter(Node.Offers)
            : Node.Role == AccessibilityRole.TreeItem ? None : Activation;

    private static ToggleState Toggled(AccessibilityNode held)
        => held.Checked.Map(static on => on ? ToggleState.On : ToggleState.Off).IfNone(ToggleState.Indeterminate);

    private static ExpandCollapseState Expansion(AccessibilityNode held)
        => held.Properties.Expanded.Map(static open => open ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed).IfNone(ExpandCollapseState.LeafNode);

    // --- [SELECTION]

    IRawElementProviderSimple[] ISelectionProvider.GetSelection() => Providers(Node.Items.Filter(static child => child.Selected));

    bool ISelectionProvider.CanSelectMultiple => Node.Properties.MultiSelectable;

    bool ISelectionProvider.IsSelectionRequired => Node.SelectionRequired;

    bool ISelectionItemProvider.IsSelected => Node.Selected;

    IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer
        => SelectionOwner.Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();

    void ISelectionItemProvider.Select() => SelectItem(SelectionChange.Replace);

    void ISelectionItemProvider.AddToSelection() => SelectItem(SelectionChange.Include);

    void ISelectionItemProvider.RemoveFromSelection() => SelectItem(SelectionChange.Exclude);

    private void SelectItem(SelectionChange change) {
        RequireEnabled();
        if (!_surface.Tree.CanSelect(path, change)) throw new InvalidOperationException(nameof(ISelectionItemProvider));
        ignore(_surface.Tree.Select(path, change).Exists(Send));
    }

    private bool SelectionItem => Node.Role.Selectable && (Node.CanSelect || Node.Selected) && SelectionOwner.IsSome;

    private Option<AccessibilityNode> SelectionOwner => _surface.Tree.SelectionOwner(path);

    // --- [SCROLLING]

    bool IScrollProvider.HorizontallyScrollable => Along(PhysicalAxis.Horizontal).IsSome;

    bool IScrollProvider.VerticallyScrollable => Along(PhysicalAxis.Vertical).IsSome;

    double IScrollProvider.HorizontalScrollPercent => Percent(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalScrollPercent => Percent(PhysicalAxis.Vertical);

    double IScrollProvider.HorizontalViewSize => Viewed(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalViewSize => Viewed(PhysicalAxis.Vertical);

    void IScrollProvider.Scroll(ScrollAmount horizontalAmount, ScrollAmount verticalAmount) {
        RequireEnabled();
        PhysicalAxis axis = Node.Properties.Orientation.Filter(along => Along(along).IsSome)
            .IfNone(static () => throw new InvalidOperationException(nameof(IScrollProvider.Scroll)));
        if (axis.Map(horizontal: verticalAmount, vertical: horizontalAmount) is not ScrollAmount.NoAmount)
            throw new InvalidOperationException(nameof(IScrollProvider.Scroll));
        ScrollAmount amount = axis.Map(horizontal: horizontalAmount, vertical: verticalAmount);
        if (axis == PhysicalAxis.Horizontal && amount is ScrollAmount.LargeIncrement or ScrollAmount.LargeDecrement) {
            Along(axis).Bind(range => range.LargeStep.Map(step =>
                double.Clamp(range.Value + (amount is ScrollAmount.LargeIncrement ? step : -step), range.Min, range.Max)))
                .Iter(value => ignore(Send(new InputEvent.Assign(path, value))));
            return;
        }

        Option<InputAction> action = amount switch {
            ScrollAmount.SmallIncrement => Some(axis.Map(horizontal: InputAction.Right, vertical: InputAction.Down)),
            ScrollAmount.LargeIncrement => Some(InputAction.PageDown),
            ScrollAmount.SmallDecrement => Some(axis.Map(horizontal: InputAction.Left, vertical: InputAction.Up)),
            ScrollAmount.LargeDecrement => Some(InputAction.PageUp),
            ScrollAmount.NoAmount => Option<InputAction>.None,
        };
        ignore(action.Bind(Node.Perform).Exists(Send));
    }

    void IScrollProvider.SetScrollPercent(double horizontalPercent, double verticalPercent) {
        RequireEnabled();
        if (!ScrollPercent(horizontalPercent)) throw new ArgumentOutOfRangeException(nameof(horizontalPercent));
        if (!ScrollPercent(verticalPercent)) throw new ArgumentOutOfRangeException(nameof(verticalPercent));
        PhysicalAxis axis = Node.Properties.Orientation.Filter(along => Along(along).IsSome)
            .IfNone(static () => throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent)));
        if (axis.Map(horizontal: verticalPercent, vertical: horizontalPercent) != ScrollPatternIdentifiers.NoScroll)
            throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent));

        double wanted = axis.Map(horizontal: horizontalPercent, vertical: verticalPercent);
        if (wanted != ScrollPatternIdentifiers.NoScroll)
            ignore(Send(new InputEvent.ScrollPosition(Node.FullPath, Fraction.Clamped((float)(wanted / 100d)))));

        static bool ScrollPercent(double percent) => percent is ScrollPatternIdentifiers.NoScroll or (>= 0d and <= 100d);
    }

    void IScrollItemProvider.ScrollIntoView() => ShowText();

    private bool CanScrollIntoView => Node.Enabled && (Node.Offers(InputAction.ScrollToVisible) || ScrollAncestor.IsSome);

    private Option<(AccessibilityNode Node, PhysicalAxis Axis, AccessibilityRange Range)> ScrollAncestor
        => (from ancestor in _surface.Tree.Ancestors(path)
            where ancestor.Role == AccessibilityRole.ScrollArea
            from axis in ancestor.Properties.Orientation.ToSeq()
            from range in ancestor.WritableRange.ToSeq()
            select (ancestor, axis, range)).Head;

    private Option<AccessibilityRange> Along(PhysicalAxis axis) => Node.Properties.Orientation.Filter(held => held == axis).Bind(_ => Range);

    private double Percent(PhysicalAxis axis)
        => Along(axis).Map(static range => (range.Max - range.Min) switch {
            > 0d and var span => (range.Value - range.Min) / span * 100d,
            _ => 0d,
        }).IfNone(ScrollPatternIdentifiers.NoScroll);

    private double Viewed(PhysicalAxis axis)
        => Along(axis).Map(range => (double)axis.Map(horizontal: Node.Frame.Width, vertical: Node.Frame.Height) switch {
            > 0d and var view => view / (view + range.Max - range.Min) * 100d,
            _ => 100d,
        }).IfNone(100d);

    // --- [TABLES]

    int IGridProvider.RowCount => Node.GridCount(PhysicalAxis.Vertical);

    int IGridProvider.ColumnCount => Node.GridCount(PhysicalAxis.Horizontal);

    IRawElementProviderSimple? IGridProvider.GetItem(int row, int column) {
        ArgumentOutOfRangeException.ThrowIfNegative(row);
        ArgumentOutOfRangeException.ThrowIfNegative(column);
        return Node.CellAt(row, column).Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();
    }

    int IGridItemProvider.Row => Node.Properties.Grid.Bind(static grid => grid.Index(PhysicalAxis.Vertical)).IfNone(0);

    int IGridItemProvider.Column => Node.Properties.Grid.Bind(static grid => grid.Index(PhysicalAxis.Horizontal)).IfNone(0);

    int IGridItemProvider.RowSpan => Node.Properties.Grid.Map(static grid => grid.Span(PhysicalAxis.Vertical)).IfNone(1);

    int IGridItemProvider.ColumnSpan => Node.Properties.Grid.Map(static grid => grid.Span(PhysicalAxis.Horizontal)).IfNone(1);

    IRawElementProviderSimple? IGridItemProvider.ContainingGrid => GridOwner.Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();

    RowOrColumnMajor ITableProvider.RowOrColumnMajor => RowOrColumnMajor.RowMajor;

    IRawElementProviderSimple[] ITableProvider.GetColumnHeaders() => Providers(Node.GridHeaders(PhysicalAxis.Horizontal));

    IRawElementProviderSimple[] ITableProvider.GetRowHeaders() => Providers(Node.GridHeaders(PhysicalAxis.Vertical));

    IRawElementProviderSimple[] ITableItemProvider.GetColumnHeaderItems() => Headers(PhysicalAxis.Horizontal);

    IRawElementProviderSimple[] ITableItemProvider.GetRowHeaderItems() => Headers(PhysicalAxis.Vertical);

    private Option<AccessibilityNode> GridOwner
        => Node.Properties.Grid.Exists(static grid => grid.Index(PhysicalAxis.Horizontal).IsSome && grid.Index(PhysicalAxis.Vertical).IsSome)
            ? _surface.Tree.Ancestors(Node.FullPath).Find(parent => parent.HasGrid && parent.GridCells.Exists(cell => cell.FullPath == Node.FullPath)) : None;

    private IRawElementProviderSimple[] Headers(PhysicalAxis axis) => Providers(GridOwner.ToSeq().Bind(grid => grid.HeadersFor(Node, axis)));

    private IRawElementProviderSimple[] Providers(Seq<AccessibilityNode> nodes) => [.. nodes.Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

    // --- [TEXT]

    SupportedTextSelection ITextProvider.SupportedTextSelection => Text.Selectable ? SupportedTextSelection.Single : SupportedTextSelection.None;

    ITextRangeProvider ITextProvider.DocumentRange {
        get {
            NavigableText text = Text;
            return TextRange(text, (0, text.Length));
        }
    }

    ITextRangeProvider[] ITextProvider.GetSelection() {
        NavigableText text = Text;
        return text.Selectable ? [TextRange(text, text.SelectedRange)] : [];
    }

    ITextRangeProvider[] ITextProvider.GetVisibleRanges() {
        NavigableText text = Text;
        return [.. text.VisibleRanges.Map(range => TextRange(text, range))];
    }

    ITextRangeProvider ITextProvider.RangeFromChild(IRawElementProviderSimple childElement)
        => PointRange(PeerFromProvider(childElement) is WpfElementPeer child
            ? child.Current.Filter(node => _surface.Tree.Ancestors(node.FullPath).Exists(ancestor => ancestor.FullPath == path))
                .Map(static node => node.Frame.Location)
            : None);

    ITextRangeProvider ITextProvider.RangeFromPoint(Point screenLocation) {
        Option<SKPoint> at = _surface.LocalFromScreen(screenLocation).Filter(Node.Frame.Contains);
        return at.IsSome ? PointRange(at) : throw new ArgumentException(nameof(ITextProvider.RangeFromPoint), nameof(screenLocation));
    }

    private WpfTextRange PointRange(Option<SKPoint> local) {
        NavigableText text = Text;
        Option<TextCaret> caret = from point in local
                                  from geometry in text.Geometry
                                  from at in geometry.CaretAt(point)
                                  select at;
        int offset = caret.Map(held => int.Clamp(held.Offset, 0, text.Length)).IfNone(0);
        return TextRange(text, (offset, offset), caret.Map(static held => held.Affinity));
    }

    private WpfTextRange TextRange(NavigableText text, (int Start, int End) range, Option<CaretAffinity> affinity = default)
        => new(this, range.Start, range.End, text.Session.Map(static session => new WeakReference<TextSession>(session)), affinity || text.Selection.Map(static held => held.Affinity));

    internal Rect ScreenedTextRect(SKRect paneRect) => _surface.Screened(paneRect);

    internal IRawElementProviderSimple Provider => ProviderFromPeer(this);

    internal void SelectText((int Start, int End) span, Option<WeakReference<TextSession>> observed, Option<CaretAffinity> affinity) {
        NavigableText text = Text;
        bool current = text.Session.Match(
            Some: session => observed.Exists(snapshot => snapshot.TryGetTarget(out TextSession? prior) && ReferenceEquals(prior, session)),
            None: () => observed.IsNone);
        ignore(Send(text.Select(span, affinity).Filter(_ => current).IfNone(static () => throw new InvalidOperationException(nameof(ITextRangeProvider.Select)))));
    }

    internal void ShowText() => ignore(CanScrollIntoView && Send(new InputEvent.Perform(InputAction.ScrollToVisible, new EventTarget.Element(path))));

    internal void ShowText((int Start, int End) span, Option<CaretAffinity> affinity, bool alignToTop) {
        Seq<SKRect> rects = Text.Rectangles(span, affinity);
        Option<InputEvent> scrolled = from scroll in ScrollAncestor
                                      from viewport in scroll.Node.VisibleFrame
                                      from first in rects.Head
                                      let bounds = rects.Tail.Fold(first, SKRect.Union)
                                      let delta = scroll.Axis.Map(
                                          horizontal: alignToTop ? bounds.Left - viewport.Left : bounds.Right - viewport.Right,
                                          vertical: alignToTop ? bounds.Top - viewport.Top : bounds.Bottom - viewport.Bottom)
                                      let offset = double.Clamp(scroll.Range.Value + delta, scroll.Range.Min, scroll.Range.Max)
                                      select (InputEvent)new InputEvent.Assign(scroll.Node.FullPath, offset);
        scrolled.Match(Some: input => ignore(Send(input)), None: ShowText);
    }

    // --- [VIRTUALIZATION]

    IRawElementProviderSimple? IItemContainerProvider.FindItemByProperty(IRawElementProviderSimple? startAfter, int propertyId, object? value) {
        Seq<AccessibilityNode> items = Node.Items;
        AutomationPeer? anchor = startAfter is null ? null : PeerFromProvider(startAfter);
        Seq<AccessibilityNode> candidates = startAfter is null ? items : anchor is null ? []
            : toSeq(items.AsEnumerable().SkipWhile(child => _surface.PeerForNode(child).ForAll(found => !ReferenceEquals(found, anchor))).Skip(1));
        return candidates.Find(child => propertyId switch {
            0 => true,
            var id when id == AutomationElementIdentifiers.AutomationIdProperty.Id && value is string expected
                => string.Equals(child.FullPath.ToString(), expected, StringComparison.Ordinal),
            var id when id == AutomationElementIdentifiers.NameProperty.Id && value is string expected
                => child.Name(_surface.Entering) == Some(expected),
            _ => false,
        })
            .Bind(_surface.PeerForNode)
            .Map(ProviderFromPeer)
            .ValueUnsafe();
    }

    void IVirtualizedItemProvider.Realize()
        => ignore(Node.Virtualized && Send(new InputEvent.Perform(InputAction.ScrollToVisible, new EventTarget.Element(Node.FullPath))));

    // --- [ACTIONS]

    private void Acted(InputAction act) {
        RequireEnabled();
        ignore(Send(Node.Perform(act).IfNone(() => throw new InvalidOperationException(act.Name))));
    }

    private void RequireEnabled() {
        if (!Node.Enabled) throw new ElementNotEnabledException();
    }

    private bool Send(InputEvent input) => Current.IsSome && _surface.Send(input);
}
