using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfElementPeer(WpfAccessibility.Surface surface, Key path)
    : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider,
    ISelectionProvider, ISelectionItemProvider, IScrollProvider, IScrollItemProvider,
    IGridProvider, IGridItemProvider, ITableProvider, ITableItemProvider,
    ITextProvider, IItemContainerProvider, IVirtualizedItemProvider {

    // --- [STATE]

    private readonly WpfAccessibility.Surface _surface = surface;
    private Option<AccessibilityNode> Current => _surface.Current(path, this);
    internal AccessibilityNode Node => Current.ValueUnsafe() ?? throw new ElementNotAvailableException();

    internal Unit Revised(AccessibilityNode prior, bool placementChanged) {
        AccessibilityNode next = Node;
        bool childrenChanged = placementChanged || prior.Children.ChildIdentities() != next.Children.ChildIdentities();
        bool geometryChanged = prior.Frame != next.Frame || prior.VisibleFrame != next.VisibleFrame;
        if (childrenChanged) ResetChildrenCache();
        if (childrenChanged || geometryChanged) InvalidatePeer();
        return unit;
    }

    // --- [CHANGES]

    internal Unit Changed(AccessibilityNode prior, QuantityFormat priorFormat, AccessChangeKind details) {
        Option<TextSession> entering = _surface.Entering;
        QuantityFormat format = _surface.Tree.Format;

        const AccessChangeKind ValueChange = AccessChangeKind.Value | AccessChangeKind.Text;
        const AccessChangeKind RangeChange = AccessChangeKind.Value | AccessChangeKind.Range;
        ChangedProperty(AccessChangeKind.Label | AccessChangeKind.Value, AutomationElementIdentifiers.NameProperty, NameOf);
        ChangedProperty(AccessChangeKind.Help, AutomationElementIdentifiers.HelpTextProperty, static held => held.Spoken.Help.ValueUnsafe());
        ChangedProperty(AccessChangeKind.Validation | AccessChangeKind.Live, AutomationElementIdentifiers.ItemStatusProperty, static held => held.Spoken.Status().ValueUnsafe());
        ChangedProperty(AccessChangeKind.Validation, AutomationElementIdentifiers.IsRequiredForFormProperty, static held => RequiredOf(held));
        if (!Node.Secret(entering) && !prior.Secret(entering)) {
            ChangedProperty(ValueChange, ValuePatternIdentifiers.ValueProperty,
                held => new AccessibilityText(held, entering).Value(format).ValueUnsafe(),
                held => new AccessibilityText(held, None).Value(priorFormat).ValueUnsafe());
            ChangedProperty(RangeChange, RangeValuePatternIdentifiers.ValueProperty, static held => held.RangePattern.Map(static range => range.Value).IfNone(double.NaN));
        }

        ChangedProperty(RangeChange | AccessChangeKind.Enabled, RangeValuePatternIdentifiers.IsReadOnlyProperty,
            held => held.WritableRange(entering).IsNone);
        ChangedProperty(ValueChange | AccessChangeKind.Enabled, ValuePatternIdentifiers.IsReadOnlyProperty, held => !new AccessibilityText(held, entering).Writable);
        if (Node.Role.Toggleable)
            ChangedProperty(AccessChangeKind.Value, TogglePatternIdentifiers.ToggleStateProperty, static held => Toggled(held));
        if (Node.Role.Selectable) {
            ChangedProperty(AccessChangeKind.Collection | AccessChangeKind.Selection, AutomationElementIdentifiers.IsSelectionItemPatternAvailableProperty,
                held => (held.CanSelect || held.Selected) && SelectionOwner.IsSome);
            ChangedProperty(AccessChangeKind.Value | AccessChangeKind.Selection, SelectionItemPatternIdentifiers.IsSelectedProperty, static held => held.Selected);
            if (prior.Selected != Node.Selected) SelectionOwner.Iter(owner => {
                AutomationEvents selected = Node.Selected
                    ? owner.MultipleSelection && owner.SelectedCount > 1
                        ? AutomationEvents.SelectionItemPatternOnElementAddedToSelection : AutomationEvents.SelectionItemPatternOnElementSelected
                    : AutomationEvents.SelectionItemPatternOnElementRemovedFromSelection;
                if (ListenerExists(selected)) RaiseAutomationEvent(selected);
            });
        }

        ChangedProperty(AccessChangeKind.Expanded, ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, static held => Expansion(held));
        ChangedProperty(AccessChangeKind.Enabled, AutomationElementIdentifiers.IsEnabledProperty, static held => held.Enabled);
        ChangedProperty(AccessChangeKind.Grid, GridPatternIdentifiers.RowCountProperty, static held => held.GridCount(PhysicalAxis.Vertical));
        ChangedProperty(AccessChangeKind.Grid, GridPatternIdentifiers.ColumnCountProperty, static held => held.GridCount(PhysicalAxis.Horizontal));
        if (Node.SelectsItems)
            ChangedProperty(AccessChangeKind.Collection, SelectionPatternIdentifiers.CanSelectMultipleProperty, static held => held.MultipleSelection);

        if (details.Includes(AccessChangeKind.Text) && Text.Supported && ListenerExists(AutomationEvents.TextPatternOnTextChanged))
            RaiseAutomationEvent(AutomationEvents.TextPatternOnTextChanged);

        if (details.Includes(AccessChangeKind.Live) && Node.Spoken.Live.Announces && ListenerExists(AutomationEvents.LiveRegionChanged))
            RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);

        if (details.HasFlag(AccessChangeKind.Selection)) {
            if (Text.Supported && ListenerExists(AutomationEvents.TextPatternOnTextSelectionChanged))
                RaiseAutomationEvent(AutomationEvents.TextPatternOnTextSelectionChanged);
            if (Node.SelectsItems && ListenerExists(AutomationEvents.SelectionPatternOnInvalidated))
                RaiseAutomationEvent(AutomationEvents.SelectionPatternOnInvalidated);
        }

        return unit;

        void ChangedProperty(AccessChangeKind changes, AutomationProperty property, Func<AccessibilityNode, object?> read, Func<AccessibilityNode, object?>? previous = null) {
            if (!details.Includes(changes)) return;
            object? before = (previous ?? read)(prior);
            object? after = read(Node);
            if (!Equals(before, after)) RaisePropertyChangedEvent(property, before, after);
        }
    }

    // --- [ELEMENT]

    protected override string? GetAcceleratorKeyCore() => Node.Accelerator.ValueUnsafe();

    protected override string GetAccessKeyCore() => "";

    protected override AutomationControlType GetAutomationControlTypeCore()
        => Node.Spoken.Grid.Exists(static grid => grid.IsHeader) ? AutomationControlType.HeaderItem : Node.Role.Map(
            text: AutomationControlType.Text, image: AutomationControlType.Image, heading: AutomationControlType.Text,
            link: AutomationControlType.Hyperlink, button: AutomationControlType.Button, menuButton: AutomationControlType.Button,
            popUpButton: AutomationControlType.ComboBox, disclosure: AutomationControlType.Button,
            checkBox: AutomationControlType.CheckBox, @switch: AutomationControlType.Button,
            radio: AutomationControlType.RadioButton, tab: AutomationControlType.TabItem,
            listItem: AutomationControlType.ListItem, treeItem: AutomationControlType.TreeItem,
            gridCell: AutomationControlType.DataItem, menuItem: AutomationControlType.MenuItem,
            slider: AutomationControlType.Slider, handle: AutomationControlType.Thumb, separator: AutomationControlType.Separator,
            textBox: AutomationControlType.Edit, progressBar: AutomationControlType.ProgressBar, group: AutomationControlType.Group,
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
        => [.. Node.Spoken.Relations.ToSeq().Bind(static relations => relations.Controls.ToSeq() + relations.Owns).Choose(_surface.AnyPeer)];

    protected override AutomationHeadingLevel GetHeadingLevelCore()
        => Node.Role == AccessRole.Heading
            ? (AutomationHeadingLevel)int.Clamp(Node.Spoken.Collection.Bind(static collection => collection.Level).IfNone(1), 1, 9)
            : AutomationHeadingLevel.None;

    protected override string? GetHelpTextCore() => Node.Spoken.Help.ValueUnsafe();

    protected override string GetItemStatusCore() => WpfAccessibility.RequiredText(Node.Spoken.Status().ValueUnsafe());

    protected override string GetItemTypeCore() => "";

    protected override AutomationPeer? GetLabeledByCore() => Node.Spoken.LabelledBy.Bind(_surface.AnyPeer).ValueUnsafe();

    protected override string? GetNameCore() => NameOf(Node);

    protected override AutomationOrientation GetOrientationCore()
        => Node.Spoken.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical))
            .IfNone(AutomationOrientation.None);

    protected override AutomationLiveSetting GetLiveSettingCore()
        => Node.Spoken.Live.Map(inherited: AutomationLiveSetting.Off, polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive);

    protected override AutomationPeer? GetPeerFromPointCore(Point point) => _surface.HitPeer(point, Some(Node.FullPath)).ValueUnsafe();

    protected override int GetPositionInSetCore()
        => Node.Spoken.Collection.Bind(static collection => collection.PositionInSet).IfNone(-1);

    protected override int GetSizeOfSetCore()
        => Node.Spoken.Collection.Bind(static collection => collection.SetSize).IfNone(-1);

    protected override bool HasKeyboardFocusCore() => Node.Phase.Has(StyleState.Focused);

    protected override bool IsContentElementCore() => true;

    protected override bool IsControlElementCore() => true;

    protected override bool IsDialogCore() => Node.Role == AccessRole.Dialog;

    protected override bool IsEnabledCore() => Node.Enabled;

    protected override bool IsKeyboardFocusableCore() => Node.Focusable;

    protected override bool IsOffscreenCore() => !_surface.IsVisible || Node.VisibleFrame.IsNone;

    protected override bool IsPasswordCore() => Text.Secret;

    protected override bool IsRequiredForFormCore() => RequiredOf(Node);

    protected override void SetFocusCore() => ignore(Node.Focusable && Send(new InputEvent.FocusRequested(Node.FullPath)));

    public override object? GetPattern(PatternInterface patternInterface)
        => (patternInterface switch {
            PatternInterface.Invoke => !Node.Role.Toggleable && Activation.IsSome,
            PatternInterface.Toggle => Node.Role.Toggleable && Node.Offers(Act.Press),
            PatternInterface.RangeValue => Node.Role != AccessRole.ScrollArea && Range.IsSome,
            PatternInterface.Scroll => Node.Role == AccessRole.ScrollArea && Node.Spoken.Orientation.IsSome && Range.IsSome,
            PatternInterface.ScrollItem => CanScrollIntoView,
            PatternInterface.Value => Text is var text && (text.Supported || text.Content.IsSome
                || Node.Value(_surface.Entering).Exists(static value => value is not AccessValue.Ranged)),
            PatternInterface.Text => Text.Supported,
            PatternInterface.ExpandCollapse => Node.Spoken.Expanded.IsSome && (ExpandAction(wanted: true) || ExpandAction(wanted: false)).IsSome,
            PatternInterface.Selection => Node.SelectsItems,
            PatternInterface.SelectionItem => SelectionItem,
            PatternInterface.Grid or PatternInterface.Table => Node.HasGrid,
            PatternInterface.GridItem or PatternInterface.TableItem => GridOwner.IsSome,
            PatternInterface.ItemContainer => Node.Role.IsCollection,
            PatternInterface.VirtualizedItem => Node.Spoken.Collection.Exists(static collection => collection.VirtualKey.IsSome),
            _ => false,
        }) ? this : null;

    private Option<Act> Activation => (Node.CanSelect && SelectionItem ? Seq(Act.Confirm) : Seq(Act.Press, Act.Confirm)).Find(Node.Offers);

    private Option<AccessRange> Range => Node.RangeFor(_surface.Entering);

    // --- [INVOKE_TOGGLE_RANGE_VALUE]

    void IInvokeProvider.Invoke() => Acted(Activation.IfNone(static () => throw new InvalidOperationException(nameof(IInvokeProvider.Invoke))));

    ToggleState IToggleProvider.ToggleState => Toggled(Node);

    void IToggleProvider.Toggle() => Acted(Act.Press);

    double IRangeValueProvider.Value => Range.Map(static range => range.Value).IfNone(double.NaN);

    double IRangeValueProvider.Minimum => Range.Map(static range => range.Min).IfNone(double.NaN);

    double IRangeValueProvider.Maximum => Range.Map(static range => range.Max).IfNone(double.NaN);

    double IRangeValueProvider.SmallChange => Range.Bind(static range => range.SmallStep).IfNone(double.NaN);

    double IRangeValueProvider.LargeChange => Range.Bind(static range => range.LargeStep).IfNone(double.NaN);

    bool IRangeValueProvider.IsReadOnly => Node.WritableRange(_surface.Entering).IsNone;

    void IRangeValueProvider.SetValue(double value) {
        RequireEnabled();
        AccessRange range = Node.WritableRange(_surface.Entering)
            .IfNone(static () => throw new InvalidOperationException(nameof(IRangeValueProvider.IsReadOnly)));
        if (!range.Accepts(value)) throw new ArgumentOutOfRangeException(nameof(value));
        ignore(Send(new InputEvent.Assign(Node.FullPath, value)));
    }

    string IValueProvider.Value {
        get {
            AccessibilityText text = Text;
            return text.Secret ? throw new InvalidOperationException(nameof(IsPasswordCore))
                : WpfAccessibility.RequiredText(text.Value(_surface.Tree.Format).ValueUnsafe());
        }
    }

    bool IValueProvider.IsReadOnly => !Text.Writable;

    void IValueProvider.SetValue(string value) {
        RequireEnabled();
        if (!Text.Writable) throw new InvalidOperationException(nameof(IValueProvider.IsReadOnly));
        ignore(Send(new InputEvent.Assign(Node.FullPath, value)));
    }

    // --- [EXPAND_SELECTION_SCROLL]

    ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(Node);

    void IExpandCollapseProvider.Expand() => Expanded(wanted: true);

    void IExpandCollapseProvider.Collapse() => Expanded(wanted: false);

    IRawElementProviderSimple[] ISelectionProvider.GetSelection() => Providers(Node.Items.Filter(static child => child.Selected));

    bool ISelectionProvider.CanSelectMultiple => Node.MultipleSelection;

    bool ISelectionProvider.IsSelectionRequired => Node.SelectionRequired;

    bool ISelectionItemProvider.IsSelected => Node.Selected;

    IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer
        => SelectionOwner.Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();

    void ISelectionItemProvider.Select() => SelectItem(SelectionChange.Replace);

    void ISelectionItemProvider.AddToSelection() => SelectItem(SelectionChange.Include);

    void ISelectionItemProvider.RemoveFromSelection() => SelectItem(SelectionChange.Exclude);

    private void SelectItem(SelectionChange change) {
        RequireEnabled();
        if (!Node.CanSelect) throw new InvalidOperationException(nameof(ISelectionItemProvider));
        AccessibilityNode owner = SelectionOwner.IfNone(static () => throw new InvalidOperationException(nameof(ISelectionItemProvider.SelectionContainer)));
        if ((change == SelectionChange.Include && Node.Selected) || (change == SelectionChange.Exclude && !Node.Selected)) return;
        if ((change == SelectionChange.Include && !owner.MultipleSelection && owner.SelectedCount > 0)
            || (change == SelectionChange.Exclude && owner.SelectionRequired && owner.SelectedCount <= 1))
            throw new InvalidOperationException(nameof(ISelectionItemProvider));
        ignore(Send(new InputEvent.Assign(path, change)));
    }

    private bool SelectionItem => Node.Role.Selectable && (Node.CanSelect || Node.Selected) && SelectionOwner.IsSome;

    private Option<AccessibilityNode> SelectionOwner => _surface.Tree.SelectionOwner(path);

    bool IScrollProvider.HorizontallyScrollable => Along(PhysicalAxis.Horizontal).IsSome;

    bool IScrollProvider.VerticallyScrollable => Along(PhysicalAxis.Vertical).IsSome;

    double IScrollProvider.HorizontalScrollPercent => Percent(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalScrollPercent => Percent(PhysicalAxis.Vertical);

    double IScrollProvider.HorizontalViewSize => Viewed(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalViewSize => Viewed(PhysicalAxis.Vertical);

    void IScrollProvider.Scroll(ScrollAmount horizontalAmount, ScrollAmount verticalAmount) {
        RequireEnabled();
        PhysicalAxis axis = Node.Spoken.Orientation.Filter(along => Along(along).IsSome)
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

        Option<Act> action = amount switch {
            ScrollAmount.SmallIncrement => Some(axis.Map(horizontal: Act.Right, vertical: Act.Down)),
            ScrollAmount.LargeIncrement => Some(Act.PageDown),
            ScrollAmount.SmallDecrement => Some(axis.Map(horizontal: Act.Left, vertical: Act.Up)),
            ScrollAmount.LargeDecrement => Some(Act.PageUp),
            ScrollAmount.NoAmount => Option<Act>.None,
        };
        ignore(action.Exists(act => Node.Perform(act, Send)));
    }

    void IScrollProvider.SetScrollPercent(double horizontalPercent, double verticalPercent) {
        RequireEnabled();
        if (!ScrollPercent(horizontalPercent)) throw new ArgumentOutOfRangeException(nameof(horizontalPercent));
        if (!ScrollPercent(verticalPercent)) throw new ArgumentOutOfRangeException(nameof(verticalPercent));
        PhysicalAxis axis = Node.Spoken.Orientation.Filter(along => Along(along).IsSome)
            .IfNone(static () => throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent)));
        if (axis.Map(horizontal: verticalPercent, vertical: horizontalPercent) != ScrollPatternIdentifiers.NoScroll)
            throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent));

        double wanted = axis.Map(horizontal: horizontalPercent, vertical: verticalPercent);
        if (wanted != ScrollPatternIdentifiers.NoScroll)
            ignore(Send(new InputEvent.ScrollPosition(Node.FullPath, Fraction.Clamped((float)(wanted / 100d)))));

        static bool ScrollPercent(double percent) => percent is ScrollPatternIdentifiers.NoScroll or (>= 0d and <= 100d);
    }

    void IScrollItemProvider.ScrollIntoView() => ShowText();

    private bool CanScrollIntoView => Node.Enabled && (Node.Offers(Act.ScrollToVisible) || ScrollAncestor.IsSome);

    private Option<(AccessibilityNode Node, PhysicalAxis Axis, AccessRange Range)> ScrollAncestor
        => (from ancestor in _surface.Tree.Ancestors(path)
            where ancestor.Role == AccessRole.ScrollArea
            from axis in ancestor.Spoken.Orientation.ToSeq()
            from range in ancestor.WritableRange(_surface.Entering).ToSeq()
            select (ancestor, axis, range)).Head;

    // --- [GRID_AND_TABLE]

    int IGridProvider.RowCount => Node.GridCount(PhysicalAxis.Vertical);

    int IGridProvider.ColumnCount => Node.GridCount(PhysicalAxis.Horizontal);

    IRawElementProviderSimple? IGridProvider.GetItem(int row, int column) {
        ArgumentOutOfRangeException.ThrowIfNegative(row);
        ArgumentOutOfRangeException.ThrowIfNegative(column);
        return Node.CellAt(row, column).Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();
    }

    int IGridItemProvider.Row => Node.Spoken.Grid.Bind(static grid => grid.Index(PhysicalAxis.Vertical)).IfNone(0);

    int IGridItemProvider.Column => Node.Spoken.Grid.Bind(static grid => grid.Index(PhysicalAxis.Horizontal)).IfNone(0);

    int IGridItemProvider.RowSpan => Node.Spoken.Grid.Map(static grid => grid.Span(PhysicalAxis.Vertical)).IfNone(1);

    int IGridItemProvider.ColumnSpan => Node.Spoken.Grid.Map(static grid => grid.Span(PhysicalAxis.Horizontal)).IfNone(1);

    IRawElementProviderSimple? IGridItemProvider.ContainingGrid => GridOwner.Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();

    RowOrColumnMajor ITableProvider.RowOrColumnMajor => RowOrColumnMajor.RowMajor;

    IRawElementProviderSimple[] ITableProvider.GetColumnHeaders() => Providers(Node.GridHeaders(PhysicalAxis.Horizontal));

    IRawElementProviderSimple[] ITableProvider.GetRowHeaders() => Providers(Node.GridHeaders(PhysicalAxis.Vertical));

    IRawElementProviderSimple[] ITableItemProvider.GetColumnHeaderItems() => Headers(PhysicalAxis.Horizontal);

    IRawElementProviderSimple[] ITableItemProvider.GetRowHeaderItems() => Headers(PhysicalAxis.Vertical);

    private Option<AccessibilityNode> GridOwner
        => Node.Spoken.Grid.Exists(static grid => grid.Index(PhysicalAxis.Horizontal).IsSome && grid.Index(PhysicalAxis.Vertical).IsSome)
            ? _surface.Tree.Ancestors(Node.FullPath).Find(parent => parent.HasGrid && parent.GridCells.Exists(cell => cell.FullPath == Node.FullPath)) : None;

    private IRawElementProviderSimple[] Headers(PhysicalAxis axis) => Providers(GridOwner.ToSeq().Bind(grid => grid.HeadersFor(Node, axis)));

    private IRawElementProviderSimple[] Providers(Seq<AccessibilityNode> nodes) => [.. nodes.Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

    // --- [TEXT]

    SupportedTextSelection ITextProvider.SupportedTextSelection => Text.Selectable ? SupportedTextSelection.Single : SupportedTextSelection.None;

    ITextRangeProvider ITextProvider.DocumentRange {
        get {
            AccessibilityText text = Text;
            return TextRange(text, (0, text.Length));
        }
    }

    ITextRangeProvider[] ITextProvider.GetSelection() {
        AccessibilityText text = Text;
        return text.Selectable ? [TextRange(text, text.Selection)] : [];
    }

    ITextRangeProvider[] ITextProvider.GetVisibleRanges() {
        AccessibilityText text = Text;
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
        AccessibilityText text = Text;
        Option<TextPointHit> hit = from point in local
                                   from geometry in text.Geometry
                                   select geometry.HitTest(point);
        int offset = hit.Map(held => int.Clamp(held.Offset, 0, text.Length)).IfNone(0);
        return TextRange(text, (offset, offset), hit.Map(static held => held.Affinity));
    }

    private WpfTextRange TextRange(AccessibilityText text, (int Start, int End) range, Option<CaretAffinity> affinity = default)
        => new(this, range.Start, range.End, text.Session.Map(static session => new WeakReference<TextSession>(session)), affinity || text.Affinity);

    internal AccessibilityText Text => new(Node, _surface.Entering);

    internal Rect ScreenedTextRect(SKRect paneRect) => _surface.Screened(paneRect);

    internal IRawElementProviderSimple Provider => ProviderFromPeer(this);

    internal void SelectText((int Start, int End) span, Option<WeakReference<TextSession>> observed, Option<CaretAffinity> affinity) {
        AccessibilityText text = Text;
        bool current = text.Session.Match(
            Some: session => observed.Exists(snapshot => snapshot.TryGetTarget(out TextSession? prior) && ReferenceEquals(prior, session)),
            None: () => observed.IsNone);
        ignore(Send(text.Select(span, affinity).Filter(_ => current).IfNone(static () => throw new InvalidOperationException(nameof(ITextRangeProvider.Select)))));
    }

    internal void ShowText() => ignore(CanScrollIntoView && Send(new InputEvent.Perform(Act.ScrollToVisible, new Target.Element(path))));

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
                => string.Equals(NameOf(child), expected, StringComparison.Ordinal),
            _ => false,
        })
            .Bind(_surface.PeerForNode)
            .Map(ProviderFromPeer)
            .ValueUnsafe();
    }

    void IVirtualizedItemProvider.Realize()
        => ignore(Node.Spoken.Collection.Bind(static collection => collection.VirtualKey)
            .Exists(target => _surface.Send(new InputEvent.Perform(Act.ScrollToVisible, new Target.Element(target)))));

    // --- [READS]

    private void Expanded(bool wanted) {
        RequireEnabled();
        Node.Spoken.Expanded.Filter(open => open != wanted)
            .Iter(_ => Acted(ExpandAction(wanted).IfNone(static () => throw new InvalidOperationException(nameof(IExpandCollapseProvider)))));
    }

    private Option<Act> ExpandAction(bool wanted)
        => Node.Role == AccessRole.MenuItem
            ? Some(_surface.Tree.Format.Culture.TextInfo.IsRightToLeft == wanted ? Act.Left : Act.Right).Filter(Node.Offers)
            : Node.Role == AccessRole.TreeItem ? None : Activation || Seq(Act.ShowMenu).Find(Node.Offers);

    private void Acted(Act act) {
        RequireEnabled();
        if (!Node.Offers(act)) throw new InvalidOperationException(act.Name);
        ignore(Node.Perform(act, Send));
    }

    private void RequireEnabled() {
        if (!Node.Enabled) throw new ElementNotEnabledException();
    }

    private bool Send(InputEvent input) => Current.IsSome && _surface.Send(input);

    private string? NameOf(AccessibilityNode held)
        => (held.Spoken.Label || new AccessibilityText(held, _surface.Entering).Content.Filter(_ => held.Role == AccessRole.Text || held.Role == AccessRole.Heading
            || held.Spoken.Grid.Exists(static grid => grid.IsHeader))).ValueUnsafe();

    private static bool RequiredOf(AccessibilityNode held) => held.Spoken.Validation.Exists(static validation => validation.Required);

    private Option<AccessRange> Along(PhysicalAxis axis) => Node.Spoken.Orientation.Filter(held => held == axis).Bind(_ => Range);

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

    private static ToggleState Toggled(AccessibilityNode held)
        => (held.Selected, held.Phase.Has(StyleState.Mixed)) switch {
            (_, true) => ToggleState.Indeterminate,
            (true, false) => ToggleState.On,
            (false, false) => ToggleState.Off,
        };

    private static ExpandCollapseState Expansion(AccessibilityNode held)
        => held.Spoken.Expanded.Map(static open => open ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed).IfNone(ExpandCollapseState.LeafNode);
}
