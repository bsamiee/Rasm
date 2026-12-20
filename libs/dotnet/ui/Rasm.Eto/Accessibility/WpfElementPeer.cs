using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfElementPeer(WpfAccessibility.Surface surface, AccessibilityNode node)
    : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider,
    ISelectionProvider, ISelectionItemProvider, IScrollProvider, IScrollItemProvider,
    IGridProvider, IGridItemProvider, ITableProvider, ITableItemProvider,
    ITextProvider, IItemContainerProvider, IVirtualizedItemProvider {

    // --- [STATE]

    private readonly WpfAccessibility.Surface _surface = surface;
    private AccessibilityNode _prior = node;
    private bool _childrenDirty;
    private bool _geometryDirty;

    private bool Exclusive => Node.Role == AccessRole.RadioGroup || Node.Role == AccessRole.TabList;

    internal AccessibilityNode Node { get; private set; } = node;

    internal WpfElementPeer Updated(AccessibilityNode next) {
        _childrenDirty = Node.Children.Map(static child => child.FullPath) != next.Children.Map(static child => child.FullPath);
        _geometryDirty = Node.Frame != next.Frame || Node.VisibleFrame != next.VisibleFrame;
        (_prior, Node) = (Node, next);
        return this;
    }

    internal Unit RefreshIfChanged() {
        if (_childrenDirty) ResetChildrenCache();
        if (_childrenDirty || _geometryDirty) InvalidatePeer();
        (_childrenDirty, _geometryDirty) = (false, false);
        return unit;
    }

    // --- [CHANGES]

    internal Unit Changed(ElementChange change, AccessChangeKind details) {
        bool allValue = details is AccessChangeKind.None && change == ElementChange.Value;
        bool allSelection = details is AccessChangeKind.None && change == ElementChange.Selection;

        const AccessChangeKind ValueChange = AccessChangeKind.Value | AccessChangeKind.Text;
        const AccessChangeKind RangeChange = AccessChangeKind.Value | AccessChangeKind.Range;
        ChangedProperty(AccessChangeKind.Label, AutomationElementIdentifiers.NameProperty, NameOf);
        ChangedProperty(AccessChangeKind.Help, AutomationElementIdentifiers.HelpTextProperty, static held => held.Spoken.Help.ValueUnsafe());
        ChangedProperty(AccessChangeKind.Validation | AccessChangeKind.Live, AutomationElementIdentifiers.ItemStatusProperty, static held => held.TextStatus().ValueUnsafe());
        ChangedProperty(AccessChangeKind.Validation, AutomationElementIdentifiers.IsRequiredForFormProperty, static held => RequiredOf(held));
        ChangedProperty(ValueChange, ValuePatternIdentifiers.ValueProperty, Texted);
        ChangedProperty(RangeChange, RangeValuePatternIdentifiers.ValueProperty, static held => held.RangePattern.Map(static range => range.Value).IfNone(double.NaN));
        ChangedProperty(RangeChange | AccessChangeKind.Enabled, RangeValuePatternIdentifiers.IsReadOnlyProperty, static held => !RangeWritable(held));
        ChangedProperty(ValueChange | AccessChangeKind.Enabled, ValuePatternIdentifiers.IsReadOnlyProperty, held => !TextWritable(held));
        ChangedProperty(AccessChangeKind.Value, TogglePatternIdentifiers.ToggleStateProperty, static held => Toggled(held));
        ChangedProperty(AccessChangeKind.Expanded, ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, static held => Expansion(held));
        ChangedProperty(AccessChangeKind.Enabled, AutomationElementIdentifiers.IsEnabledProperty, static held => !held.Phase.Has(StyleState.Disabled));
        ChangedProperty(AccessChangeKind.Grid, GridPatternIdentifiers.RowCountProperty, static held => RowCountOf(held));
        ChangedProperty(AccessChangeKind.Grid, GridPatternIdentifiers.ColumnCountProperty, static held => ColumnCountOf(held));

        if (details.HasFlag(AccessChangeKind.Text) && ListenerExists(AutomationEvents.TextPatternOnTextChanged))
            RaiseAutomationEvent(AutomationEvents.TextPatternOnTextChanged);

        if (details.HasFlag(AccessChangeKind.Live) && Node.Spoken.Live.Announces && ListenerExists(AutomationEvents.LiveRegionChanged))
            RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);

        if (allSelection || details.HasFlag(AccessChangeKind.Selection)) {
            if (Node.TextPattern(_surface.Entering).IsSome && ListenerExists(AutomationEvents.TextPatternOnTextSelectionChanged))
                RaiseAutomationEvent(AutomationEvents.TextPatternOnTextSelectionChanged);
            Node.Children.Choose(child => _surface.Peer(child.FullPath))
                .Map(static child => (Peer: child, Before: child._prior.IsSelected, After: child.Node.IsSelected))
                .Filter(static row => row.Before != row.After)
                .Iter(static row => row.Peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, row.Before, row.After));
            if (ListenerExists(AutomationEvents.SelectionPatternOnInvalidated))
                RaiseAutomationEvent(AutomationEvents.SelectionPatternOnInvalidated);
        }

        if (details.Includes(AccessChangeKind.Structure | AccessChangeKind.Geometry | AccessChangeKind.Role)) {
            ResetChildrenCache();
            InvalidatePeer();
        }

        return unit;

        void ChangedProperty(AccessChangeKind changes, AutomationProperty property, Func<AccessibilityNode, object?> read) {
            if (!details.Includes(changes) && !(allValue && changes is not AccessChangeKind.Grid)) return;
            object? before = read(_prior);
            object? after = read(Node);
            if (!Equals(before, after)) RaisePropertyChangedEvent(property, before, after);
        }
    }

    // --- [ELEMENT]

    protected override string? GetAcceleratorKeyCore() => Node.Accelerator.ValueUnsafe();

    protected override string GetAccessKeyCore() => "";

    protected override AutomationControlType GetAutomationControlTypeCore() => WpfAccessibility.RolePattern(Node.Role).Control;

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

    protected override string GetItemStatusCore() => string.Join(' ', Node.TextStatus().ToSeq());

    protected override string GetItemTypeCore() => "";

    protected override AutomationPeer? GetLabeledByCore() => Node.Spoken.LabelledBy.Bind(_surface.AnyPeer).ValueUnsafe();

    protected override string? GetNameCore() => NameOf(Node);

    protected override AutomationOrientation GetOrientationCore()
        => Node.Spoken.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical))
            .IfNone(AutomationOrientation.None);

    protected override AutomationLiveSetting GetLiveSettingCore()
        => Node.Spoken.Live.Map(inherited: AutomationLiveSetting.Off, polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive);

    protected override AutomationPeer GetPeerFromPointCore(Point point)
        => _surface.HitNodes(Node.Children, point).IfNone(() =>
            Node.VisibleFrame.Map(_surface.Screened).Exists(rect => rect.Contains(point)) ? this : base.GetPeerFromPointCore(point));

    protected override int GetPositionInSetCore()
        => Node.Spoken.Collection.Bind(static collection => collection.PositionInSet).IfNone(-1);

    protected override int GetSizeOfSetCore()
        => Node.Spoken.Collection.Bind(static collection => collection.SetSize).IfNone(-1);

    protected override bool HasKeyboardFocusCore() => Node.Phase.Has(StyleState.Focused);

    protected override bool IsContentElementCore() => true;

    protected override bool IsControlElementCore() => true;

    protected override bool IsDialogCore() => Node.Role == AccessRole.Dialog;

    protected override bool IsEnabledCore() => !Node.Phase.Has(StyleState.Disabled);

    protected override bool IsKeyboardFocusableCore() => !Node.Phase.Has(StyleState.Disabled) && !Node.Actions.IsEmpty;

    protected override bool IsOffscreenCore() => !_surface.IsVisible || Node.VisibleFrame.IsNone;

    protected override bool IsPasswordCore() => Node.Secret(_surface.Entering);

    protected override bool IsRequiredForFormCore() => RequiredOf(Node);

    protected override void SetFocusCore() => ignore(_surface.Focused(Node.FullPath));

    public override object? GetPattern(PatternInterface patternInterface) {
        Option<PatternInterface> implied = WpfAccessibility.RolePattern(Node.Role).Pattern;
        bool supported = patternInterface switch {
            PatternInterface.Invoke => implied.IsNone && Node.Actions.Exists(static act => act == Act.Press || act == Act.Confirm),
            PatternInterface.RangeValue => implied != Some(PatternInterface.Scroll) && Node.RangePattern.IsSome,
            PatternInterface.Scroll => implied == Some(PatternInterface.Scroll) && Node.RangePattern.IsSome,
            PatternInterface.ScrollItem => Node.Actions.Exists(static act => act == Act.ScrollToVisible) || _surface.HasScrollAncestor(Node.FullPath),
            PatternInterface.Value => Node.Value(_surface.Entering).Exists(static value => value is not AccessValue.Ranged)
                || Node.TextPattern(_surface.Entering).IsSome,
            PatternInterface.Text => Node.TextPattern(_surface.Entering).IsSome && !Node.Secret(_surface.Entering),
            PatternInterface.ExpandCollapse => Node.Spoken.Expanded.IsSome,
            PatternInterface.Grid => Node.Role == AccessRole.Grid || Node.Spoken.Grid.Exists(static grid => grid.RowCount.IsSome || grid.ColumnCount.IsSome),
            PatternInterface.Table => Node.Role == AccessRole.Grid,
            PatternInterface.GridItem => IsGridCell && _surface.GridOf(Node.FullPath).IsSome,
            PatternInterface.TableItem => IsGridCell && _surface.GridOf(Node.FullPath).IsSome,
            PatternInterface.ItemContainer => Node.IsCollection,
            PatternInterface.VirtualizedItem => Node.Spoken.Collection.Exists(static collection => collection.Virtualized),
            _ => implied == Some(patternInterface),
        };
        return supported ? this : null;
    }

    private bool IsGridCell => Node.Role == AccessRole.GridCell || Node.Spoken.Grid.Exists(static grid => grid.RowIndex.IsSome && grid.ColumnIndex.IsSome);

    // --- [INVOKE_TOGGLE_RANGE_VALUE]

    void IInvokeProvider.Invoke() {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        ignore(Sent(Node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.Confirm, KeyModifiers.None));
    }

    ToggleState IToggleProvider.ToggleState => Toggled(Node);

    void IToggleProvider.Toggle() {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        ignore(Sent(Act.Press, KeyModifiers.None));
    }

    double IRangeValueProvider.Value => Node.RangePattern.Map(static range => range.Value).IfNone(double.NaN);

    double IRangeValueProvider.Minimum => Node.RangePattern.Map(static range => range.Min).IfNone(double.NaN);

    double IRangeValueProvider.Maximum => Node.RangePattern.Map(static range => range.Max).IfNone(double.NaN);

    double IRangeValueProvider.SmallChange => Node.RangePattern.Bind(static range => range.SmallStep).IfNone(double.NaN);

    double IRangeValueProvider.LargeChange => Node.RangePattern.Bind(static range => range.LargeStep).IfNone(double.NaN);

    bool IRangeValueProvider.IsReadOnly => !RangeWritable(Node);

    void IRangeValueProvider.SetValue(double value) {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        AccessRange range = Node.RangePattern.Filter(static held => held.Settable)
            .IfNone(static () => throw new InvalidOperationException(nameof(IRangeValueProvider.IsReadOnly)));
        if (!double.IsFinite(value) || value < range.Min || value > range.Max) throw new ArgumentOutOfRangeException(nameof(value));
        ignore(_surface.Requested(new InputEvent.Assign(Node.FullPath, value)));
    }

    string IValueProvider.Value => Texted(Node) ?? throw new InvalidOperationException(nameof(IsPasswordCore));

    bool IValueProvider.IsReadOnly => !TextWritable(Node);

    void IValueProvider.SetValue(string value) {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        if (!TextWritable(Node)) throw new InvalidOperationException($"{Node.FullPath} takes no typed value");
        ignore(_surface.Requested(new InputEvent.Assign(Node.FullPath, value)));
    }

    // --- [EXPAND_SELECTION_SCROLL]

    ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(Node);

    void IExpandCollapseProvider.Expand() => Expanded(wanted: true);

    void IExpandCollapseProvider.Collapse() => Expanded(wanted: false);

    IRawElementProviderSimple[] ISelectionProvider.GetSelection()
        => [.. Node.Children.Filter(static child => child.IsSelected).Choose(child => _surface.Peer(child.FullPath)).Map(ProviderFromPeer)];

    bool ISelectionProvider.CanSelectMultiple => Node.Spoken.Collection.Map(static collection => collection.MultiSelectable).IfNone(!Exclusive);

    bool ISelectionProvider.IsSelectionRequired => Exclusive;

    bool ISelectionItemProvider.IsSelected => Node.IsSelected;

    IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer => _surface.Container(Node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

    void ISelectionItemProvider.Select() {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        ignore(Node.IsSelected || Sent(Act.Press, KeyModifiers.None));
    }

    void ISelectionItemProvider.AddToSelection() {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        ignore(Node.IsSelected || Sent(Act.Press, KeyModifiers.Primary));
    }

    void ISelectionItemProvider.RemoveFromSelection() {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        ignore(!Node.IsSelected || Sent(Act.Press, KeyModifiers.Primary));
    }

    bool IScrollProvider.HorizontallyScrollable => Along(PhysicalAxis.Horizontal).IsSome;

    bool IScrollProvider.VerticallyScrollable => Along(PhysicalAxis.Vertical).IsSome;

    double IScrollProvider.HorizontalScrollPercent => Percent(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalScrollPercent => Percent(PhysicalAxis.Vertical);

    double IScrollProvider.HorizontalViewSize => Viewed(PhysicalAxis.Horizontal);

    double IScrollProvider.VerticalViewSize => Viewed(PhysicalAxis.Vertical);

    void IScrollProvider.Scroll(ScrollAmount horizontalAmount, ScrollAmount verticalAmount)
        => ignore(Node.Spoken.Orientation.Bind(along => along.Map(horizontal: horizontalAmount, vertical: verticalAmount) switch {
            ScrollAmount.SmallIncrement => Some(along.Map(horizontal: Act.Right, vertical: Act.Down)),
            ScrollAmount.LargeIncrement => Some(along.Map(horizontal: Act.Right, vertical: Act.PageDown)),
            ScrollAmount.SmallDecrement => Some(along.Map(horizontal: Act.Left, vertical: Act.Up)),
            ScrollAmount.LargeDecrement => Some(along.Map(horizontal: Act.Left, vertical: Act.PageUp)),
            ScrollAmount.NoAmount => Option<Act>.None,
        }).Map(act => Sent(act, KeyModifiers.None)));

    void IScrollProvider.SetScrollPercent(double horizontalPercent, double verticalPercent) {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        if (!ScrollPercent(horizontalPercent)) throw new ArgumentOutOfRangeException(nameof(horizontalPercent));
        if (!ScrollPercent(verticalPercent)) throw new ArgumentOutOfRangeException(nameof(verticalPercent));
        PhysicalAxis axis = Node.Spoken.Orientation.Filter(along => Along(along).IsSome)
            .IfNone(static () => throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent)));
        if (axis.Map(horizontal: verticalPercent, vertical: horizontalPercent) != ScrollPatternIdentifiers.NoScroll)
            throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent));

        double wanted = axis.Map(horizontal: horizontalPercent, vertical: verticalPercent);
        if (wanted != ScrollPatternIdentifiers.NoScroll)
            ignore(_surface.Requested(new InputEvent.ScrollPosition(Node.FullPath, Fraction.Clamped((float)(wanted / 100d)))));

        static bool ScrollPercent(double percent) => percent is ScrollPatternIdentifiers.NoScroll or (>= 0d and <= 100d);
    }

    void IScrollItemProvider.ScrollIntoView() => ignore(Sent(Act.ScrollToVisible, KeyModifiers.None));

    // --- [GRID_AND_TABLE]

    int IGridProvider.RowCount => RowCountOf(Node);

    int IGridProvider.ColumnCount => ColumnCountOf(Node);

    IRawElementProviderSimple? IGridProvider.GetItem(int row, int column) {
        ArgumentOutOfRangeException.ThrowIfNegative(row);
        ArgumentOutOfRangeException.ThrowIfNegative(column);
        return Node.Cell(row, column).Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();
    }

    int IGridItemProvider.Row => Node.Spoken.Grid.Bind(static grid => grid.RowIndex).IfNone(0);

    int IGridItemProvider.Column => Node.Spoken.Grid.Bind(static grid => grid.ColumnIndex).IfNone(0);

    int IGridItemProvider.RowSpan => Node.Spoken.Grid.Map(static grid => int.Max(1, grid.RowSpan)).IfNone(1);

    int IGridItemProvider.ColumnSpan => Node.Spoken.Grid.Map(static grid => int.Max(1, grid.ColumnSpan)).IfNone(1);

    IRawElementProviderSimple? IGridItemProvider.ContainingGrid => _surface.GridOf(Node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

    RowOrColumnMajor ITableProvider.RowOrColumnMajor => RowOrColumnMajor.RowMajor;

    IRawElementProviderSimple[] ITableProvider.GetColumnHeaders()
        => [.. Node.Headers(static grid => grid.RowIndex).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

    IRawElementProviderSimple[] ITableProvider.GetRowHeaders()
        => [.. Node.Headers(static grid => grid.ColumnIndex).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

    IRawElementProviderSimple[] ITableItemProvider.GetColumnHeaderItems()
        => _surface.GridOf(Node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
            .. grid.Node.Headers(static grid => grid.RowIndex)
                .Filter(cell => cell.Spoken.Grid.Bind(static held => held.ColumnIndex) == Node.Spoken.Grid.Bind(static held => held.ColumnIndex))
                .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
        ]).IfNone([]);

    IRawElementProviderSimple[] ITableItemProvider.GetRowHeaderItems()
        => _surface.GridOf(Node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
            .. grid.Node.Headers(static grid => grid.ColumnIndex)
                .Filter(cell => cell.Spoken.Grid.Bind(static held => held.RowIndex) == Node.Spoken.Grid.Bind(static held => held.RowIndex))
                .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
        ]).IfNone([]);

    // --- [TEXT]

    SupportedTextSelection ITextProvider.SupportedTextSelection => SupportedTextSelection.Single;

    ITextRangeProvider ITextProvider.DocumentRange => new WpfTextRange(this, 0, TextContent?.Length ?? 0);

    ITextRangeProvider[] ITextProvider.GetSelection() {
        (int start, int end) = TextSelectionRange;
        return [new WpfTextRange(this, start, end)];
    }

    ITextRangeProvider[] ITextProvider.GetVisibleRanges() {
        Seq<(int Start, int End)> ranges = Node.VisibleFrame.Map(frame => ActiveSession
            .Map(session => session.VisibleText(frame)).IfNone(() => [(0, TextContent?.Length ?? 0)])).IfNone([]);
        return ranges.IsEmpty ? [new WpfTextRange(this, 0, 0)] : [.. ranges.Map(range => new WpfTextRange(this, range.Start, range.End))];
    }

    ITextRangeProvider ITextProvider.RangeFromChild(IRawElementProviderSimple childElement) {
        int offset = (from child in Optional(PeerFromProvider(childElement) as WpfElementPeer)
                      from geometry in ActiveSession.Bind(static session => session.Geometry)
                      select geometry.HitTest(child.Node.Frame.Location).Offset).IfNone(0);
        return new WpfTextRange(this, offset, offset);
    }

    ITextRangeProvider ITextProvider.RangeFromPoint(Point screenLocation) {
        int offset = (from local in _surface.LocalFromScreen(screenLocation)
                      from session in ActiveSession
                      from geo in session.Geometry
                      let hit = geo.HitTest(local)
                      select int.Clamp(hit.Offset, 0, TextContent?.Length ?? 0)).IfNone(0);
        return new WpfTextRange(this, offset, offset);
    }

    internal Option<TextSession> ActiveSession => Node.SessionFor(_surface.Entering);

    internal string? TextContent
        => Node.Secret(_surface.Entering)
            ? null
            : ActiveSession.Map(static session => session.Selection.Text).ValueUnsafe() ?? Texted(Node);

    internal (int Start, int End) TextSelectionRange {
        get {
            if (Node.Secret(_surface.Entering)) return (0, 0);
            int length = TextContent?.Length ?? 0;
            (int start, int end) = ActiveSession.Map(static session => session.Selection.Range)
                .IfNone(() => Node.TextPattern(_surface.Entering).Bind(static text => text.Selection).IfNone((0, 0)));
            int low = int.Clamp(start, 0, length);
            return (low, int.Clamp(end, low, length));
        }
    }

    internal Rect ScreenedTextRect(SKRect paneRect) => _surface.Screened(paneRect);

    internal IRawElementProviderSimple Provider => ProviderFromPeer(this);

    internal bool IsTextReadOnly => !TextWritable(Node);

    internal void SelectText(int start, int end)
        => ignore(_surface.Requested(new InputEvent.SelectText(Node.FullPath, start, end)));

    internal void ShowText() => ignore(Sent(Act.ScrollToVisible, KeyModifiers.None));

    // --- [VIRTUALIZATION]

    IRawElementProviderSimple? IItemContainerProvider.FindItemByProperty(IRawElementProviderSimple? startAfter, int propertyId, object? value) {
        Option<AutomationPeer> anchor = Optional(startAfter).Bind(provider => Optional(PeerFromProvider(provider)));
        Seq<AccessibilityNode> candidates = anchor.Match(
            Some: peer => toSeq(Node.Children.AsEnumerable().SkipWhile(child => _surface.PeerForNode(child).ForAll(found => !ReferenceEquals(found, peer))).Skip(1)),
            None: () => Node.Children);
        return candidates.Find(child => propertyId switch {
            0 => true,
            var id when id == AutomationElementIdentifiers.AutomationIdProperty.Id && value is string expected
                => string.Equals(child.FullPath.ToString(), expected, StringComparison.Ordinal)
                    || string.Equals(child.Key.ToString(), expected, StringComparison.Ordinal),
            var id when id == AutomationElementIdentifiers.NameProperty.Id && value is string expected
                => string.Equals(NameOf(child), expected, StringComparison.Ordinal),
            _ => false,
        })
            .Bind(_surface.PeerForNode)
            .Map(ProviderFromPeer)
            .ValueUnsafe();
    }

    void IVirtualizedItemProvider.Realize() {
        Key target = Node.Spoken.Collection.Bind(static collection => collection.VirtualKey).IfNone(Node.FullPath);
        ignore(_surface.Requested(new InputEvent.Perform(Act.ScrollToVisible, new Target.Element(target))));
        ignore(_surface.Focused(target));
    }

    // --- [READS]

    private void Expanded(bool wanted) {
        if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
        Node.Spoken.Expanded.Filter(open => open != wanted)
            .Iter(_ => ignore(Sent(Node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.ShowMenu, KeyModifiers.None)));
    }

    private bool Sent(Act act, KeyModifiers modifiers) => _surface.Sent(Node.FullPath, act, modifiers);

    private static bool RangeWritable(AccessibilityNode held) => !held.Phase.Has(StyleState.Disabled) && held.RangePattern.Exists(static range => range.Settable);

    private bool TextWritable(AccessibilityNode held)
        => !held.Phase.Has(StyleState.Disabled) && !held.Secret(_surface.Entering)
            && held.TextPattern(_surface.Entering).Exists(static text => text.Editable && !text.ReadOnly);

    private string? Texted(AccessibilityNode held)
        => held.Secret(_surface.Entering)
            ? null
            : held.Value(_surface.Entering).Map(value => value.Spoken(_surface.Format)).ValueUnsafe();

    private string? NameOf(AccessibilityNode held) => held.Spoken.Label.ValueUnsafe() ?? (held.Role == AccessRole.Text ? Texted(held) : null);

    private static bool RequiredOf(AccessibilityNode held) => held.Spoken.Validation.Exists(static validation => validation.Required);

    private static int RowCountOf(AccessibilityNode held)
        => held.Spoken.Grid.Bind(static grid => grid.RowCount)
            .IfNone(() => held.Rows.Count);

    private static int ColumnCountOf(AccessibilityNode held)
        => held.Spoken.Grid.Bind(static grid => grid.ColumnCount)
            .IfNone(() => held.Rows.Head.Map(static row => row.Children.Count).IfNone(0));

    private Option<AccessRange> Along(PhysicalAxis axis) => Node.Spoken.Orientation.Filter(held => held == axis).Bind(_ => Node.RangePattern);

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
        => (held.Phase.Has(StyleState.Chosen), held.Phase.Has(StyleState.Mixed)) switch {
            (true, _) => ToggleState.On,
            (false, true) => ToggleState.Indeterminate,
            (false, false) => ToggleState.Off,
        };

    private static ExpandCollapseState Expansion(AccessibilityNode held)
        => held.Spoken.Expanded.Map(static open => open ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed).IfNone(ExpandCollapseState.LeafNode);
}
