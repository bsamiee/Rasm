using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Automation.Text;
using Eto.Forms;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static class WpfAccessibility {

    // --- [TABLES]

    private static (AutomationControlType Control, Option<PatternInterface> Pattern) Rowed(AccessRole role)
        => role.Map<(AutomationControlType Control, Option<PatternInterface> Pattern)>(
            text: (AutomationControlType.Text, None), image: (AutomationControlType.Image, None), heading: (AutomationControlType.Text, None),
            link: (AutomationControlType.Hyperlink, None), button: (AutomationControlType.Button, None), menuButton: (AutomationControlType.Button, None),
            popUpButton: (AutomationControlType.ComboBox, None), disclosure: (AutomationControlType.Button, None),
            checkBox: (AutomationControlType.CheckBox, PatternInterface.Toggle), @switch: (AutomationControlType.Button, PatternInterface.Toggle),
            radio: (AutomationControlType.RadioButton, PatternInterface.SelectionItem), tab: (AutomationControlType.TabItem, PatternInterface.SelectionItem),
            listItem: (AutomationControlType.ListItem, PatternInterface.SelectionItem), treeItem: (AutomationControlType.TreeItem, PatternInterface.SelectionItem),
            gridCell: (AutomationControlType.DataItem, PatternInterface.SelectionItem), menuItem: (AutomationControlType.MenuItem, None),
            slider: (AutomationControlType.Slider, None), handle: (AutomationControlType.Thumb, None), separator: (AutomationControlType.Separator, None),
            textBox: (AutomationControlType.Edit, None), progressBar: (AutomationControlType.ProgressBar, None), group: (AutomationControlType.Group, None),
            scrollArea: (AutomationControlType.Pane, PatternInterface.Scroll), status: (AutomationControlType.Group, None),
            dialog: (AutomationControlType.Pane, None), popover: (AutomationControlType.Pane, None), tooltip: (AutomationControlType.ToolTip, None),
            toolbar: (AutomationControlType.ToolBar, None), radioGroup: (AutomationControlType.Group, PatternInterface.Selection),
            tabList: (AutomationControlType.Tab, PatternInterface.Selection), list: (AutomationControlType.List, PatternInterface.Selection),
            tree: (AutomationControlType.Tree, PatternInterface.Selection), row: (AutomationControlType.DataItem, PatternInterface.SelectionItem),
            grid: (AutomationControlType.DataGrid, PatternInterface.Selection), menu: (AutomationControlType.Menu, None));

    // --- [PROVIDER]

    internal static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashMap<Key, Control>, Unit> Spoke, Action Released)> Provided(
        PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused)
        => Optional(layout.ControlObject as System.Windows.Controls.Panel)
            .Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashMap<Key, Control>, Unit> Spoke, Action Released)>(panel => {
                Surface surface = new(sent, focused) { IsHitTestVisible = false, Focusable = false };
                ignore(panel.Children.Add(surface));
                return (surface.Spoke, () => {
                    surface.Cleared();
                    panel.Children.Remove(surface);
                }
                );
            });

    // --- [SURFACE]

    private sealed class Surface(Func<InputEvent, bool> sent, Func<Unit> focused) : FrameworkElement {
        private AccessibilityTree _tree = AccessibilityTree.Empty;
        private HashMap<Key, AccessibilityNode> _parents;
        private HashMap<Key, NodePeer> _byPath;
        private HashMap<Key, NodePeer> _byKey;
        private HashMap<Key, Control> _placed;

        internal Option<TextSession> Entering { get; private set; }

        internal QuantityFormat Format => _tree.Format;

        internal Unit Cleared() {
            (_tree, _parents, _byPath, _byKey, _placed, Entering) = (AccessibilityTree.Empty, [], [], [], [], None);
            return unit;
        }

        internal Unit Spoke(SKRect seat, AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashMap<Key, Control> placed) {
            System.Windows.Controls.Canvas.SetLeft(this, seat.Left);
            System.Windows.Controls.Canvas.SetTop(this, seat.Top);
            (Width, Height) = (seat.Width, seat.Height);
            Seq<AccessibilityNode> flattened = tree.Flattened.Strict();
            HashMap<Key, AccessibilityNode> parents = toHashMap(flattened.Bind(static node => node.Children.Map(child => (child.FullPath, node))));
            HashMap<Key, NodePeer> keptByPath = toHashMap(flattened
                .Filter(node => !IsNativePlaced(node, placed))
                .DistinctBy(static node => node.FullPath)
                .Select(node => (
                    node.FullPath,
                    _byPath.Find(node.FullPath).Filter(peer => peer.Matches(node.Role))
                        .Map(peer => peer.Updated(node))
                        .IfNone(() => new NodePeer(this, node)))));
            HashMap<Key, NodePeer> keptByKey = toHashMap(flattened
                .Filter(node => keptByPath.ContainsKey(node.FullPath))
                .DistinctBy(static node => node.Key)
                .Select(node => (node.Key, keptByPath[node.FullPath])));
            bool structureChanged = _tree.Roots.Map(static root => root.FullPath) != tree.Roots.Map(static root => root.FullPath)
                || _placed.Count != placed.Count
                || placed.Exists((key, _) => !_placed.ContainsKey(key));
            (_tree, _parents, _byPath, _byKey, _placed, Entering) = (tree, parents, keptByPath, keptByKey, placed, entering);
            if (structureChanged) Optional(UIElementAutomationPeer.FromElement(this)).Iter(static peer => peer.ResetChildrenCache());
            keptByPath.Iter(static (_, peer) => peer.RefreshIfChanged());
            return notices.Iter(notice => ignore(Posted(notice)));
        }

        internal bool Sent(Key key, Act act, KeyModifiers modifiers) => sent(new InputEvent.Perform(act, new Target.Element(key)) { Modifiers = modifiers });

        internal Unit Focused(Key key) {
            ignore(focused());
            return ignore(sent(new InputEvent.FocusRequested(key)));
        }

        internal bool Requested(InputEvent input) => sent(input);

        internal System.Collections.Generic.List<AutomationPeer> Children(Seq<AccessibilityNode> nodes)
            => [.. nodes.Choose(PeerForNode)];

        internal System.Collections.Generic.List<AutomationPeer> Roots => Children(_tree.Roots);

        internal Option<AutomationPeer> PeerForNode(AccessibilityNode node)
            => NativePeer(node) || _byPath.Find(node.FullPath).Map(static AutomationPeer (peer) => peer);

        internal Option<NodePeer> Peer(Key key) => _byPath.Find(key) || _byKey.Find(key);

        internal Option<AutomationPeer> AnyPeer(Key key)
            => Peer(key).Map(static AutomationPeer (peer) => peer)
                || _tree.Find(key).Bind(NativePeer);

        internal Option<NodePeer> Container(Key path)
            => _parents.Find(path).Bind(parent => Rowed(parent.Role).Pattern == Some(PatternInterface.Selection)
                ? _byPath.Find(parent.FullPath)
                : Container(parent.FullPath));

        internal Option<NodePeer> GridOf(Key path)
            => _parents.Find(path).Bind(parent => parent.Role == AccessRole.Grid
                ? _byPath.Find(parent.FullPath)
                : GridOf(parent.FullPath));

        internal bool HasScrollAncestor(Key path)
            => _parents.Find(path).Exists(parent => parent.Role == AccessRole.ScrollArea || HasScrollAncestor(parent.FullPath));

        internal Option<AutomationPeer> HitPeer(Point screenPoint)
            => HitNodes(_tree.Roots, screenPoint);

        internal Option<AutomationPeer> HitNodes(Seq<AccessibilityNode> nodes, Point screenPoint)
            => nodes.Rev().Filter(node => node.VisibleFrame.Map(Screened).Exists(rect => !rect.IsEmpty && rect.Contains(screenPoint)))
                .Choose(node => HitNodes(node.Children, screenPoint) || PeerForNode(node)).Head;

        internal Rect Screened(SKRect frame)
            => PresentationSource.FromVisual(this) switch {
                null => Rect.Empty,
                _ => new Rect(PointToScreen(new Point(frame.Left, frame.Top)), PointToScreen(new Point(frame.Right, frame.Bottom))),
            };

        internal Option<SKPoint> LocalFromScreen(Point screenPoint)
            => PresentationSource.FromVisual(this) switch {
                null => None,
                _ => Some(PointFromScreen(screenPoint)).Map(static point => new SKPoint((float)point.X, (float)point.Y)),
            };

        protected override AutomationPeer OnCreateAutomationPeer() => new SurfacePeer(this);

        private static bool IsNativePlaced(AccessibilityNode node, HashMap<Key, Control> placed)
            => node.IsNative && (node.NativeControl.Exists(placed.ContainsKey) || placed.ContainsKey(node.Key));

        private Option<AutomationPeer> NativePeer(AccessibilityNode node)
            => (node.NativeControl.Bind(_placed.Find) || _placed.Find(node.Key).Filter(_ => node.IsNative))
                .Bind(static control => Optional(control.ControlObject as UIElement))
                .Bind(static element => Optional(UIElementAutomationPeer.CreatePeerForElement(element)));

        private Unit Posted(AccessibilityNotice notice)
            => notice switch {
                AccessibilityNotice.Announced announced => Raised(announced.Element, AutomationEvents.Notification, peer => peer.RaiseNotificationEvent(
                    AutomationNotificationKind.Other,
                    announced.Live.Interrupts ? AutomationNotificationProcessing.ImportantMostRecent : AutomationNotificationProcessing.MostRecent,
                    announced.Text,
                    nameof(AccessibilityNotice.Announced))),
                AccessibilityNotice.Changed changed => Peer(changed.Element).Iter(peer => ignore(peer.Changed(changed.Change, changed.Details))),
                AccessibilityNotice.FocusChanged focus => Raised(focus.Element, AutomationEvents.AutomationFocusChanged,
                    static peer => peer.RaiseAutomationEvent(AutomationEvents.AutomationFocusChanged)),
                AccessibilityNotice.LayoutChanged layout => Raised(layout.Element, AutomationEvents.StructureChanged, static peer => {
                    peer.ResetChildrenCache();
                    peer.InvalidatePeer();
                    peer.RaiseAutomationEvent(AutomationEvents.StructureChanged);
                }),
                AccessibilityNotice.Detent(_, _) => unit,
            };

        private Unit Raised(Option<Key> element, AutomationEvents raised, Action<AutomationPeer> raise)
            => AutomationPeer.ListenerExists(raised) switch {
                true => (element.Bind(AnyPeer) || Optional(UIElementAutomationPeer.CreatePeerForElement(this))).Iter(raise),
                false => unit,
            };
    }

    // --- [PEERS]

    private sealed class SurfacePeer : FrameworkElementAutomationPeer {
        private readonly Surface _surface;

        internal SurfacePeer(Surface surface) : base(surface) => _surface = surface;

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Roots;

        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Pane;

        protected override string GetClassNameCore() => nameof(Surface);

        protected override AutomationPeer GetPeerFromPointCore(Point point)
            => _surface.HitPeer(point).IfNone(() => base.GetPeerFromPointCore(point));
    }

    private sealed class NodePeer(Surface surface, AccessibilityNode node)
        : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider,
        ISelectionProvider, ISelectionItemProvider, IScrollProvider, IScrollItemProvider,
        IGridProvider, IGridItemProvider, ITableProvider, ITableItemProvider,
        ITextProvider, IItemContainerProvider, IVirtualizedItemProvider {

        // --- [STATE]

        private readonly Surface _surface = surface;
        private readonly AccessRole _role = node.Role;
        private AccessibilityNode _prior = node;
        private bool _childrenDirty;
        private bool _geometryDirty;

        private bool Exclusive => Node.Role == AccessRole.RadioGroup || Node.Role == AccessRole.TabList;

        internal AccessibilityNode Node { get; private set; } = node;

        internal bool Matches(AccessRole role) => _role == role;

        internal NodePeer Updated(AccessibilityNode next) {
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

            Seq<(bool Emit, AutomationProperty Property, object? Before, object? After)> properties = Seq<(bool Emit, AutomationProperty Property, object? Before, object? After)>(
                (allValue || details.HasFlag(AccessChangeKind.Label),
                    AutomationElementIdentifiers.NameProperty, NameOf(_prior), NameOf(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Help),
                    AutomationElementIdentifiers.HelpTextProperty, _prior.Spoken.Help.ValueUnsafe(), Node.Spoken.Help.ValueUnsafe()),
                (allValue || details.HasFlag(AccessChangeKind.Validation) || details.HasFlag(AccessChangeKind.Live),
                    AutomationElementIdentifiers.ItemStatusProperty, StatusOf(_prior), StatusOf(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Validation),
                    AutomationElementIdentifiers.IsRequiredForFormProperty, RequiredOf(_prior), RequiredOf(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Value) || details.HasFlag(AccessChangeKind.Text),
                    ValuePatternIdentifiers.ValueProperty, Texted(_prior), Texted(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Value) || details.HasFlag(AccessChangeKind.Range),
                    RangeValuePatternIdentifiers.ValueProperty, _prior.RangePattern.Map(static range => range.Value).IfNone(double.NaN),
                    Node.RangePattern.Map(static range => range.Value).IfNone(double.NaN)),
                (allValue || details.HasFlag(AccessChangeKind.Value) || details.HasFlag(AccessChangeKind.Range) || details.HasFlag(AccessChangeKind.Enabled),
                    RangeValuePatternIdentifiers.IsReadOnlyProperty, !RangeWritable(_prior), !RangeWritable(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Value) || details.HasFlag(AccessChangeKind.Text) || details.HasFlag(AccessChangeKind.Enabled),
                    ValuePatternIdentifiers.IsReadOnlyProperty, !TextWritable(_prior), !TextWritable(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Value),
                    TogglePatternIdentifiers.ToggleStateProperty, Toggled(_prior), Toggled(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Expanded),
                    ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, Expansion(_prior), Expansion(Node)),
                (allValue || details.HasFlag(AccessChangeKind.Enabled),
                    AutomationElementIdentifiers.IsEnabledProperty, !_prior.Phase.Has(StyleState.Disabled), !Node.Phase.Has(StyleState.Disabled)),
                (details.HasFlag(AccessChangeKind.Grid),
                    GridPatternIdentifiers.RowCountProperty, RowCountOf(_prior), RowCountOf(Node)),
                (details.HasFlag(AccessChangeKind.Grid),
                    GridPatternIdentifiers.ColumnCountProperty, ColumnCountOf(_prior), ColumnCountOf(Node)));
            properties.Filter(static row => row.Emit && !Equals(row.Before, row.After))
                .Iter(row => RaisePropertyChangedEvent(row.Property, row.Before, row.After));

            if (details.HasFlag(AccessChangeKind.Text) && ListenerExists(AutomationEvents.TextPatternOnTextChanged))
                RaiseAutomationEvent(AutomationEvents.TextPatternOnTextChanged);

            if (details.HasFlag(AccessChangeKind.Live) && Node.Spoken.Live.Announces && ListenerExists(AutomationEvents.LiveRegionChanged))
                RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);

            if (allSelection || details.HasFlag(AccessChangeKind.Selection)) {
                if (Node.TextPattern(_surface.Entering).IsSome && ListenerExists(AutomationEvents.TextPatternOnTextSelectionChanged))
                    RaiseAutomationEvent(AutomationEvents.TextPatternOnTextSelectionChanged);
                Node.Children.Choose(child => _surface.Peer(child.FullPath))
                    .Map(static child => (Peer: child, Before: SelectedOf(child._prior), After: SelectedOf(child.Node)))
                    .Filter(static row => row.Before != row.After)
                    .Iter(static row => row.Peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, row.Before, row.After));
                if (ListenerExists(AutomationEvents.SelectionPatternOnInvalidated))
                    RaiseAutomationEvent(AutomationEvents.SelectionPatternOnInvalidated);
            }

            if (details.HasFlag(AccessChangeKind.Structure) || details.HasFlag(AccessChangeKind.Geometry) || details.HasFlag(AccessChangeKind.Role)) {
                ResetChildrenCache();
                InvalidatePeer();
            }

            return unit;
        }

        // --- [ELEMENT]

        protected override string? GetAcceleratorKeyCore() => Node.Accelerator.ValueUnsafe();

        protected override string GetAccessKeyCore() => "";

        protected override AutomationControlType GetAutomationControlTypeCore() => Rowed(Node.Role).Control;

        protected override string GetAutomationIdCore() => Node.FullPath.ToString();

        protected override Rect GetBoundingRectangleCore() => _surface.Screened(Node.Frame);

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(Node.Children);

        protected override string GetClassNameCore() => nameof(NodePeer);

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

        protected override string GetItemStatusCore() => StatusOf(Node);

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
            Option<PatternInterface> implied = Rowed(Node.Role).Pattern;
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
                PatternInterface.ItemContainer => IsContainerRole(Node.Role),
                PatternInterface.VirtualizedItem => Node.Spoken.Collection.Exists(static collection => collection.Virtualized),
                _ => implied == Some(patternInterface),
            };
            return supported ? this : null;
        }

        private bool IsGridCell => Node.Role == AccessRole.GridCell || Node.Spoken.Grid.Exists(static grid => grid.RowIndex.IsSome && grid.ColumnIndex.IsSome);

        private static bool IsContainerRole(AccessRole role)
            => role == AccessRole.List || role == AccessRole.Tree || role == AccessRole.Grid
                || role == AccessRole.TabList || role == AccessRole.RadioGroup || role == AccessRole.Menu;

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
            => [.. Node.Children.Filter(SelectedOf).Choose(child => _surface.Peer(child.FullPath)).Map(ProviderFromPeer)];

        bool ISelectionProvider.CanSelectMultiple => Node.Spoken.Collection.Map(static collection => collection.MultiSelectable).IfNone(!Exclusive);

        bool ISelectionProvider.IsSelectionRequired => Exclusive;

        bool ISelectionItemProvider.IsSelected => SelectedOf(Node);

        IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer => _surface.Container(Node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

        void ISelectionItemProvider.Select() {
            if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(SelectedOf(Node) || Sent(Act.Press, KeyModifiers.None));
        }

        void ISelectionItemProvider.AddToSelection() {
            if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(SelectedOf(Node) || Sent(Act.Press, KeyModifiers.Primary));
        }

        void ISelectionItemProvider.RemoveFromSelection() {
            if (Node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(!SelectedOf(Node) || Sent(Act.Press, KeyModifiers.Primary));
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
            return CellNode(row, column).Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();
        }

        int IGridItemProvider.Row => Node.Spoken.Grid.Bind(static grid => grid.RowIndex).IfNone(0);

        int IGridItemProvider.Column => Node.Spoken.Grid.Bind(static grid => grid.ColumnIndex).IfNone(0);

        int IGridItemProvider.RowSpan => Node.Spoken.Grid.Map(static grid => int.Max(1, grid.RowSpan)).IfNone(1);

        int IGridItemProvider.ColumnSpan => Node.Spoken.Grid.Map(static grid => int.Max(1, grid.ColumnSpan)).IfNone(1);

        IRawElementProviderSimple? IGridItemProvider.ContainingGrid => _surface.GridOf(Node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

        RowOrColumnMajor ITableProvider.RowOrColumnMajor => RowOrColumnMajor.RowMajor;

        IRawElementProviderSimple[] ITableProvider.GetColumnHeaders()
            => [.. HeaderCells(column: true).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

        IRawElementProviderSimple[] ITableProvider.GetRowHeaders()
            => [.. HeaderCells(column: false).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

        IRawElementProviderSimple[] ITableItemProvider.GetColumnHeaderItems()
            => _surface.GridOf(Node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
                .. grid.HeaderCells(column: true)
                    .Filter(cell => cell.Spoken.Grid.Bind(static held => held.ColumnIndex) == Node.Spoken.Grid.Bind(static held => held.ColumnIndex))
                    .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
            ]).IfNone([]);

        IRawElementProviderSimple[] ITableItemProvider.GetRowHeaderItems()
            => _surface.GridOf(Node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
                .. grid.HeaderCells(column: false)
                    .Filter(cell => cell.Spoken.Grid.Bind(static held => held.RowIndex) == Node.Spoken.Grid.Bind(static held => held.RowIndex))
                    .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
            ]).IfNone([]);

        private Option<AccessibilityNode> CellNode(int row, int column)
            => Node.Children.Filter(static child => child.Role == AccessRole.Row).At(row)
                .Bind(held => held.Children.At(column))
                || Node.Children.Bind(static child => child.Role == AccessRole.Row ? child.Children : Seq(child))
                    .Find(cell => cell.Spoken.Grid.Exists(grid => grid.RowIndex == Some(row) && grid.ColumnIndex == Some(column)));

        private Seq<AccessibilityNode> HeaderCells(bool column)
            => Node.Children.Bind(static child => child.Role == AccessRole.Row ? child.Children : Seq(child))
                .Filter(cell => cell.Spoken.Grid.Exists(grid => grid.IsHeader && (column ? grid.RowIndex == Some(0) : grid.ColumnIndex == Some(0))))
                .Strict();

        // --- [TEXT]

        SupportedTextSelection ITextProvider.SupportedTextSelection => SupportedTextSelection.Single;

        ITextRangeProvider ITextProvider.DocumentRange => new TextRangePeer(this, 0, TextContent?.Length ?? 0);

        ITextRangeProvider[] ITextProvider.GetSelection() {
            (int start, int end) = TextSelectionRange;
            return [new TextRangePeer(this, start, end)];
        }

        ITextRangeProvider[] ITextProvider.GetVisibleRanges() => [new TextRangePeer(this, 0, TextContent?.Length ?? 0)];

        ITextRangeProvider ITextProvider.RangeFromChild(IRawElementProviderSimple childElement) => new TextRangePeer(this, 0, TextContent?.Length ?? 0);

        ITextRangeProvider ITextProvider.RangeFromPoint(Point screenLocation) {
            int offset = (from local in _surface.LocalFromScreen(screenLocation)
                          from session in ActiveSession
                          from geo in session.Geometry
                          let hit = geo.HitTest(local)
                          select int.Clamp(hit.Offset, 0, TextContent?.Length ?? 0)).IfNone(0);
            return new TextRangePeer(this, offset, offset);
        }

        internal Option<TextSession> ActiveSession => _surface.Entering.Filter(session => session.Field == Node.FullPath || session.Field == Node.Key);

        private string? TextContent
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

        private static string StatusOf(AccessibilityNode held) {
            Seq<string> parts = toSeq(Seq(
                    held.Spoken.StatusText,
                    held.Spoken.Validation.Filter(static validation => validation.Invalid).Bind(static validation => validation.Message))
                .Somes()
                .Filter(static part => !string.IsNullOrWhiteSpace(part))
                .AsEnumerable()
                .Distinct(StringComparer.Ordinal))
                .Strict();
            return parts.IsEmpty ? "" : string.Join(' ', parts);
        }

        private static bool RequiredOf(AccessibilityNode held) => held.Spoken.Validation.Exists(static validation => validation.Required);

        private static bool SelectedOf(AccessibilityNode held)
            => held.Phase.Has(StyleState.Chosen) || held.Spoken.Collection.Exists(static collection => collection.Selected);

        private static int RowCountOf(AccessibilityNode held)
            => held.Spoken.Grid.Bind(static grid => grid.RowCount)
                .IfNone(() => held.Children.Count(static child => child.Role == AccessRole.Row));

        private static int ColumnCountOf(AccessibilityNode held)
            => held.Spoken.Grid.Bind(static grid => grid.ColumnCount)
                .IfNone(() => held.Children.Find(static child => child.Role == AccessRole.Row).Map(static row => row.Children.Count).IfNone(0));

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

        // --- [TEXT_RANGE]

        private sealed class TextRangePeer(NodePeer owner, int start, int end) : ITextRangeProvider {
            private int _start = start;
            private int _end = end;

            private void Clamp() {
                int length = owner.TextContent?.Length ?? 0;
                _start = int.Clamp(_start, 0, length);
                _end = int.Clamp(_end, _start, length);
            }

            public ITextRangeProvider Clone() {
                Clamp();
                return new TextRangePeer(owner, _start, _end);
            }

            public bool Compare(ITextRangeProvider range)
                => range is TextRangePeer other && ReferenceEquals(other.Owner, owner) && ClampedPair() == other.ClampedPair();

            private NodePeer Owner => owner;

            private (int Start, int End) ClampedPair() {
                Clamp();
                return (_start, _end);
            }

            public int CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint)
                => targetRange is TextRangePeer other && ReferenceEquals(other.Owner, owner)
                    ? Offset(endpoint).CompareTo(other.Offset(targetEndpoint))
                    : throw new ArgumentException("Range belongs to a different text provider.", nameof(targetRange));

            public void ExpandToEnclosingUnit(TextUnit unit) {
                Clamp();
                int length = owner.TextContent?.Length ?? 0;
                (_start, _end) = unit switch {
                    TextUnit.Character => (_start, int.Min(length, _start + 1)),
                    TextUnit.Word => owner.ActiveSession.Bind(static s => s.Geometry).Map(geo => geo.WordRange(_start)).IfNone(() => (0, length)),
                    TextUnit.Line => owner.ActiveSession.Bind(static s => s.Geometry).Map(geo => geo.LineRange(_start)).IfNone(() => (0, length)),
                    TextUnit.Paragraph or TextUnit.Page or TextUnit.Document or TextUnit.Format => (0, length),
                };
            }

            public ITextRangeProvider? FindAttribute(int attribute, object value, bool backward) => null;

            public ITextRangeProvider? FindText(string text, bool backward, bool ignoreCase) {
                Clamp();
                if (string.IsNullOrEmpty(text)) return null;
                ReadOnlySpan<char> slice = owner.TextContent.AsSpan(_start, _end - _start);
                StringComparison comparison = ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
                int found = backward ? slice.LastIndexOf(text, comparison) : slice.IndexOf(text, comparison);
                return found >= 0 ? new TextRangePeer(owner, _start + found, _start + found + text.Length) : null;
            }

            public object GetAttributeValue(int attribute)
                => attribute == TextPatternIdentifiers.IsReadOnlyAttribute.Id
                    ? !owner.TextWritable(owner.Node)
                    : AutomationElementIdentifiers.NotSupported;

            public double[] GetBoundingRectangles() {
                Clamp();
                Seq<Rect> rects = owner.ActiveSession.Match(
                    Some: session => session.Geometry.Map(geo => geo.SelectionRects(_start, _end)).IfNone([session.Bounds(_start, _end)])
                        .Map(owner.ScreenedTextRect).Filter(static rect => !rect.IsEmpty),
                    None: () => Seq(owner.ScreenedTextRect(owner.Node.Frame)).Filter(static rect => !rect.IsEmpty));
                return [.. rects.Bind(static rect => Seq(rect.Left, rect.Top, rect.Width, rect.Height))];
            }

            public IRawElementProviderSimple[] GetChildren() => [];

            public IRawElementProviderSimple GetEnclosingElement() => owner.ProviderFromPeer(owner);

            public string GetText(int maxLength) {
                Clamp();
                ReadOnlySpan<char> slice = owner.TextContent.AsSpan(_start, _end - _start);
                return (maxLength >= 0 && slice.Length > maxLength ? slice[..maxLength] : slice).ToString();
            }

            public int Move(TextUnit unit, int count) {
                Clamp();
                if (count is 0) return 0;
                (int next, int moved) = Step(unit, count, _start);
                (_start, _end) = (next, next);
                return moved;
            }

            public int MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count) {
                Clamp();
                if (count is 0) return 0;
                (int next, int moved) = Step(unit, count, Offset(endpoint));
                MoveEndpoint(endpoint, next);
                return moved;
            }

            public void MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint) {
                if (targetRange is not TextRangePeer other || !ReferenceEquals(other.Owner, owner))
                    throw new ArgumentException("Range belongs to a different text provider.", nameof(targetRange));
                Clamp();
                MoveEndpoint(endpoint, other.Offset(targetEndpoint));
            }

            private int Offset(TextPatternRangeEndpoint endpoint) {
                Clamp();
                return endpoint switch {
                    TextPatternRangeEndpoint.Start => _start,
                    TextPatternRangeEndpoint.End => _end,
                };
            }

            private void MoveEndpoint(TextPatternRangeEndpoint endpoint, int target)
                => (_start, _end) = endpoint switch {
                    TextPatternRangeEndpoint.Start => (target, int.Max(target, _end)),
                    TextPatternRangeEndpoint.End => (int.Min(_start, target), target),
                };

            public void Select() {
                Clamp();
                ignore(owner._surface.Focused(owner.Node.FullPath));
            }

            public void AddToSelection() => Select();

            public void RemoveFromSelection() { }

            public void ScrollIntoView(bool alignToTop) => ignore(owner.Sent(Act.ScrollToVisible, KeyModifiers.None));

            private (int Next, int Moved) Step(TextUnit unit, int count, int origin) {
                int length = owner.TextContent?.Length ?? 0;
                return unit switch {
                    TextUnit.Document or TextUnit.Page or TextUnit.Paragraph or TextUnit.Format => StepDocument(length, origin, count),
                    TextUnit.Character => StepChars(length, origin, count),
                    TextUnit.Word => StepUnit(length, origin, count, static (geo, at) => geo.WordRange(at)),
                    TextUnit.Line => StepUnit(length, origin, count, static (geo, at) => geo.LineRange(at)),
                };
            }

            private static (int Next, int Moved) StepDocument(int length, int origin, int count) {
                int next = count > 0 ? length : 0;
                return (next, int.Sign(next - origin));
            }

            private static (int Next, int Moved) StepChars(int length, int origin, int count) {
                int next = (int)long.Clamp((long)origin + count, 0, length);
                return (next, next - origin);
            }

            private (int Next, int Moved) StepUnit(int length, int origin, int count, Func<TextGeometry, int, (int Start, int End)> bounds)
                => owner.ActiveSession.Bind(static s => s.Geometry).Match(
                    Some: geo => {
                        long steps = long.Abs(count);
                        int direction = count > 0 ? 1 : -1;
                        int current = origin;
                        int moved = 0;
                        for (int i = 0; i < steps; i++) {
                            int probe = direction > 0 ? current : int.Max(0, current - 1);
                            (int start, int end) = bounds(geo, probe);
                            int next = direction > 0
                                ? end > current ? end : int.Min(length, current + 1)
                                : start < current ? start : int.Max(0, current - 1);
                            if (next == current) break;
                            current = next;
                            moved += direction;
                        }

                        return (current, moved);
                    },
                    None: () => StepDocument(length, origin, count));
        }
    }
}
