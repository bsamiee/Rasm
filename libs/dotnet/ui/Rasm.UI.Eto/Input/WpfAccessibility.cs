using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Automation.Text;
using Eto.Forms;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Input;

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
                });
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
                .Filter(node => !IsNativePlaced(node, placed))
                .DistinctBy(static node => node.Key)
                .Choose(node => keptByPath.Find(node.FullPath).Map(peer => (node.Key, peer))));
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
            => nodes.Rev().Choose(node => {
                Option<Rect> visible = node.VisibleFrame.Map(Screened).Filter(static rect => !rect.IsEmpty);
                if (!visible.Exists(rect => rect.Contains(screenPoint))) return Option<AutomationPeer>.None;
                return HitNodes(node.Children, screenPoint) || PeerForNode(node);
            }).Head;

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
        private AccessibilityNode _node = node;
        private AccessibilityNode _prior = node;
        private bool _childrenDirty;
        private bool _geometryDirty;

        private bool Exclusive => _node.Role == AccessRole.RadioGroup || _node.Role == AccessRole.TabList;

        internal AccessibilityNode Node => _node;

        internal bool Matches(AccessRole role) => _role == role;

        internal NodePeer Updated(AccessibilityNode next) {
            _childrenDirty = _node.Children.Map(static child => child.FullPath) != next.Children.Map(static child => child.FullPath);
            _geometryDirty = _node.Frame != next.Frame || _node.VisibleFrame != next.VisibleFrame;
            (_prior, _node) = (_node, next);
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
                (allValue || (details & AccessChangeKind.Label) is not AccessChangeKind.None,
                    AutomationElementIdentifiers.NameProperty, NameOf(_prior), NameOf(_node)),
                (allValue || (details & AccessChangeKind.Help) is not AccessChangeKind.None,
                    AutomationElementIdentifiers.HelpTextProperty, _prior.Spoken.Help.ValueUnsafe(), _node.Spoken.Help.ValueUnsafe()),
                (allValue || (details & (AccessChangeKind.Validation | AccessChangeKind.Live)) is not AccessChangeKind.None,
                    AutomationElementIdentifiers.ItemStatusProperty, StatusOf(_prior), StatusOf(_node)),
                (allValue || (details & AccessChangeKind.Validation) is not AccessChangeKind.None,
                    AutomationElementIdentifiers.IsRequiredForFormProperty, RequiredOf(_prior), RequiredOf(_node)),
                (allValue || (details & (AccessChangeKind.Value | AccessChangeKind.Text)) is not AccessChangeKind.None,
                    ValuePatternIdentifiers.ValueProperty, Texted(_prior), Texted(_node)),
                (allValue || (details & (AccessChangeKind.Value | AccessChangeKind.Range)) is not AccessChangeKind.None,
                    RangeValuePatternIdentifiers.ValueProperty, Ranged(_prior).Map(static range => range.Value).IfNone(double.NaN),
                    Ranged(_node).Map(static range => range.Value).IfNone(double.NaN)),
                (allValue || (details & (AccessChangeKind.Value | AccessChangeKind.Range | AccessChangeKind.Enabled)) is not AccessChangeKind.None,
                    RangeValuePatternIdentifiers.IsReadOnlyProperty, !RangeWritable(_prior), !RangeWritable(_node)),
                (allValue || (details & (AccessChangeKind.Value | AccessChangeKind.Text | AccessChangeKind.Enabled)) is not AccessChangeKind.None,
                    ValuePatternIdentifiers.IsReadOnlyProperty, !TextWritable(_prior), !TextWritable(_node)),
                (allValue || (details & AccessChangeKind.Value) is not AccessChangeKind.None,
                    TogglePatternIdentifiers.ToggleStateProperty, Toggled(_prior), Toggled(_node)),
                (allValue || (details & AccessChangeKind.Expanded) is not AccessChangeKind.None,
                    ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, Expansion(_prior), Expansion(_node)),
                (allValue || (details & AccessChangeKind.Enabled) is not AccessChangeKind.None,
                    AutomationElementIdentifiers.IsEnabledProperty, !_prior.Phase.Has(StyleState.Disabled), !_node.Phase.Has(StyleState.Disabled)),
                ((details & AccessChangeKind.Grid) is not AccessChangeKind.None,
                    GridPatternIdentifiers.RowCountProperty, RowCountOf(_prior), RowCountOf(_node)),
                ((details & AccessChangeKind.Grid) is not AccessChangeKind.None,
                    GridPatternIdentifiers.ColumnCountProperty, ColumnCountOf(_prior), ColumnCountOf(_node)));
            properties.Filter(static row => row.Emit && !Equals(row.Before, row.After))
                .Iter(row => RaisePropertyChangedEvent(row.Property, row.Before, row.After));

            if ((details & AccessChangeKind.Text) is not AccessChangeKind.None && ListenerExists(AutomationEvents.TextPatternOnTextChanged))
                RaiseAutomationEvent(AutomationEvents.TextPatternOnTextChanged);

            if ((details & AccessChangeKind.Live) is not AccessChangeKind.None && _node.Spoken.Live.Announces && ListenerExists(AutomationEvents.LiveRegionChanged))
                RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);

            if (allSelection || (details & AccessChangeKind.Selection) is not AccessChangeKind.None) {
                if (_node.TextPattern(_surface.Entering).IsSome && ListenerExists(AutomationEvents.TextPatternOnTextSelectionChanged))
                    RaiseAutomationEvent(AutomationEvents.TextPatternOnTextSelectionChanged);
                _node.Children.Choose(child => _surface.Peer(child.FullPath))
                    .Map(static child => (Peer: child, Before: SelectedOf(child._prior), After: SelectedOf(child._node)))
                    .Filter(static row => row.Before != row.After)
                    .Iter(static row => row.Peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, row.Before, row.After));
                if (ListenerExists(AutomationEvents.SelectionPatternOnInvalidated))
                    RaiseAutomationEvent(AutomationEvents.SelectionPatternOnInvalidated);
            }

            if ((details & (AccessChangeKind.Structure | AccessChangeKind.Geometry | AccessChangeKind.Role)) is not AccessChangeKind.None) {
                ResetChildrenCache();
                InvalidatePeer();
            }

            return unit;
        }

        // --- [ELEMENT]

        protected override string? GetAcceleratorKeyCore() => _node.Accelerator.ValueUnsafe();

        protected override string GetAccessKeyCore() => "";

        protected override AutomationControlType GetAutomationControlTypeCore() => Rowed(_node.Role).Control;

        protected override string GetAutomationIdCore() => _node.FullPath.ToString();

        protected override Rect GetBoundingRectangleCore() => _surface.Screened(_node.Frame);

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(_node.Children);

        protected override string GetClassNameCore() => nameof(NodePeer);

        protected override Point GetClickablePointCore()
            => _node.VisibleFrame.Map(_surface.Screened).IfNone(Rect.Empty) switch {
                { IsEmpty: true } => new Point(double.NaN, double.NaN),
                var bounds => new Point(bounds.Left + bounds.Width / 2d, bounds.Top + bounds.Height / 2d),
            };

        protected override System.Collections.Generic.List<AutomationPeer> GetControlledPeersCore()
            => [.. _node.Spoken.Relations.ToSeq().Bind(static relations => relations.Controls.ToSeq() + relations.Owns).Choose(_surface.AnyPeer)];

        protected override AutomationHeadingLevel GetHeadingLevelCore()
            => _node.Role == AccessRole.Heading
                ? (AutomationHeadingLevel)int.Clamp(_node.Spoken.Collection.Bind(static collection => collection.Level).IfNone(1), 1, 9)
                : AutomationHeadingLevel.None;

        protected override string? GetHelpTextCore() => _node.Spoken.Help.ValueUnsafe();

        protected override string GetItemStatusCore() => StatusOf(_node);

        protected override string GetItemTypeCore() => "";

        protected override AutomationPeer? GetLabeledByCore() => _node.Spoken.LabelledBy.Bind(_surface.AnyPeer).ValueUnsafe();

        protected override string? GetNameCore() => NameOf(_node);

        protected override AutomationOrientation GetOrientationCore()
            => _node.Spoken.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical))
                .IfNone(AutomationOrientation.None);

        protected override AutomationLiveSetting GetLiveSettingCore()
            => _node.Spoken.Live.Map(inherited: AutomationLiveSetting.Off, polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive);

        protected override AutomationPeer GetPeerFromPointCore(Point point)
            => _surface.HitNodes(_node.Children, point).IfNone(() =>
                _node.VisibleFrame.Map(_surface.Screened).Exists(rect => rect.Contains(point)) ? this : base.GetPeerFromPointCore(point));

        protected override int GetPositionInSetCore()
            => _node.Spoken.Collection.Bind(static collection => collection.PositionInSet).IfNone(-1);

        protected override int GetSizeOfSetCore()
            => _node.Spoken.Collection.Bind(static collection => collection.SetSize).IfNone(-1);

        protected override bool HasKeyboardFocusCore() => _node.Phase.Has(StyleState.Focused);

        protected override bool IsContentElementCore() => true;

        protected override bool IsControlElementCore() => true;

        protected override bool IsDialogCore() => _node.Role == AccessRole.Dialog;

        protected override bool IsEnabledCore() => !_node.Phase.Has(StyleState.Disabled);

        protected override bool IsKeyboardFocusableCore() => !_node.Phase.Has(StyleState.Disabled) && !_node.Actions.IsEmpty;

        protected override bool IsOffscreenCore() => !_surface.IsVisible || _node.VisibleFrame.IsNone;

        protected override bool IsPasswordCore() => _node.Secret(_surface.Entering);

        protected override bool IsRequiredForFormCore() => RequiredOf(_node);

        protected override void SetFocusCore() => ignore(_surface.Focused(_node.FullPath));

        public override object? GetPattern(PatternInterface patternInterface) {
            Option<PatternInterface> implied = Rowed(_node.Role).Pattern;
            bool supported = patternInterface switch {
                PatternInterface.Invoke => implied.IsNone && _node.Actions.Exists(static act => act == Act.Press || act == Act.Confirm),
                PatternInterface.RangeValue => implied != Some(PatternInterface.Scroll) && Ranged(_node).IsSome,
                PatternInterface.Scroll => implied == Some(PatternInterface.Scroll) && Ranged(_node).IsSome,
                PatternInterface.ScrollItem => _node.Actions.Exists(static act => act == Act.ScrollToVisible) || _surface.HasScrollAncestor(_node.FullPath),
                PatternInterface.Value => _node.Value(_surface.Entering).Exists(static value => value is not AccessValue.Ranged)
                    || _node.TextPattern(_surface.Entering).IsSome,
                PatternInterface.Text => _node.TextPattern(_surface.Entering).IsSome && !_node.Secret(_surface.Entering),
                PatternInterface.ExpandCollapse => _node.Spoken.Expanded.IsSome,
                PatternInterface.Grid => _node.Role == AccessRole.Grid || _node.Spoken.Grid.Exists(static grid => grid.RowCount.IsSome || grid.ColumnCount.IsSome),
                PatternInterface.Table => _node.Role == AccessRole.Grid,
                PatternInterface.GridItem => IsGridCell && _surface.GridOf(_node.FullPath).IsSome,
                PatternInterface.TableItem => IsGridCell && _surface.GridOf(_node.FullPath).IsSome,
                PatternInterface.ItemContainer => IsContainerRole(_node.Role),
                PatternInterface.VirtualizedItem => _node.Spoken.Collection.Exists(static collection => collection.Virtualized),
                _ => implied == Some(patternInterface),
            };
            return supported ? this : null;
        }

        private bool IsGridCell => _node.Role == AccessRole.GridCell || _node.Spoken.Grid.Exists(static grid => grid.RowIndex.IsSome && grid.ColumnIndex.IsSome);

        private static bool IsContainerRole(AccessRole role)
            => role == AccessRole.List || role == AccessRole.Tree || role == AccessRole.Grid
                || role == AccessRole.TabList || role == AccessRole.RadioGroup || role == AccessRole.Menu;

        // --- [INVOKE_TOGGLE_RANGE_VALUE]

        void IInvokeProvider.Invoke() {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(Sent(_node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.Confirm, KeyModifiers.None));
        }

        ToggleState IToggleProvider.ToggleState => Toggled(_node);

        void IToggleProvider.Toggle() {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(Sent(Act.Press, KeyModifiers.None));
        }

        double IRangeValueProvider.Value => Ranged(_node).Map(static range => range.Value).IfNone(double.NaN);

        double IRangeValueProvider.Minimum => Ranged(_node).Map(static range => range.Min).IfNone(double.NaN);

        double IRangeValueProvider.Maximum => Ranged(_node).Map(static range => range.Max).IfNone(double.NaN);

        double IRangeValueProvider.SmallChange => Ranged(_node).Bind(static range => range.SmallStep).IfNone(double.NaN);

        double IRangeValueProvider.LargeChange => Ranged(_node).Bind(static range => range.LargeStep).IfNone(double.NaN);

        bool IRangeValueProvider.IsReadOnly => !RangeWritable(_node);

        void IRangeValueProvider.SetValue(double value) {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            AccessRange range = Ranged(_node).Filter(static held => held.Settable)
                .IfNone(static () => throw new InvalidOperationException(nameof(IRangeValueProvider.IsReadOnly)));
            if (!double.IsFinite(value) || value < range.Min || value > range.Max) throw new ArgumentOutOfRangeException(nameof(value));
            ignore(_surface.Requested(new InputEvent.Assign(_node.FullPath, value)));
        }

        string IValueProvider.Value => Texted(_node) ?? throw new InvalidOperationException(nameof(IsPasswordCore));

        bool IValueProvider.IsReadOnly => !TextWritable(_node);

        void IValueProvider.SetValue(string value) {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            if (!TextWritable(_node)) throw new InvalidOperationException($"{_node.FullPath} takes no typed value");
            ignore(_surface.Requested(new InputEvent.Assign(_node.FullPath, value ?? "")));
        }

        // --- [EXPAND_SELECTION_SCROLL]

        ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(_node);

        void IExpandCollapseProvider.Expand() => Expanded(wanted: true);

        void IExpandCollapseProvider.Collapse() => Expanded(wanted: false);

        IRawElementProviderSimple[] ISelectionProvider.GetSelection()
            => [.. _node.Children.Filter(SelectedOf).Choose(child => _surface.Peer(child.FullPath)).Map(ProviderFromPeer)];

        bool ISelectionProvider.CanSelectMultiple => _node.Spoken.Collection.Map(static collection => collection.MultiSelectable).IfNone(!Exclusive);

        bool ISelectionProvider.IsSelectionRequired => Exclusive;

        bool ISelectionItemProvider.IsSelected => SelectedOf(_node);

        IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer => _surface.Container(_node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

        void ISelectionItemProvider.Select() {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(SelectedOf(_node) || Sent(Act.Press, KeyModifiers.None));
        }

        void ISelectionItemProvider.AddToSelection() {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(SelectedOf(_node) || Sent(Act.Press, KeyModifiers.Primary));
        }

        void ISelectionItemProvider.RemoveFromSelection() {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            ignore(!SelectedOf(_node) || Sent(Act.Press, KeyModifiers.Primary));
        }

        bool IScrollProvider.HorizontallyScrollable => Along(PhysicalAxis.Horizontal).IsSome;

        bool IScrollProvider.VerticallyScrollable => Along(PhysicalAxis.Vertical).IsSome;

        double IScrollProvider.HorizontalScrollPercent => Percent(PhysicalAxis.Horizontal);

        double IScrollProvider.VerticalScrollPercent => Percent(PhysicalAxis.Vertical);

        double IScrollProvider.HorizontalViewSize => Viewed(PhysicalAxis.Horizontal);

        double IScrollProvider.VerticalViewSize => Viewed(PhysicalAxis.Vertical);

        void IScrollProvider.Scroll(ScrollAmount horizontalAmount, ScrollAmount verticalAmount)
            => ignore(_node.Spoken.Orientation.Bind(along => along.Map(horizontal: horizontalAmount, vertical: verticalAmount) switch {
                ScrollAmount.SmallIncrement => Some(along.Map(horizontal: Act.Right, vertical: Act.Down)),
                ScrollAmount.LargeIncrement => Some(along.Map(horizontal: Act.Right, vertical: Act.PageDown)),
                ScrollAmount.SmallDecrement => Some(along.Map(horizontal: Act.Left, vertical: Act.Up)),
                ScrollAmount.LargeDecrement => Some(along.Map(horizontal: Act.Left, vertical: Act.PageUp)),
                ScrollAmount.NoAmount => Option<Act>.None,
            }).Map(act => Sent(act, KeyModifiers.None)));

        void IScrollProvider.SetScrollPercent(double horizontalPercent, double verticalPercent) {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            if (!ScrollPercent(horizontalPercent)) throw new ArgumentOutOfRangeException(nameof(horizontalPercent));
            if (!ScrollPercent(verticalPercent)) throw new ArgumentOutOfRangeException(nameof(verticalPercent));
            PhysicalAxis axis = _node.Spoken.Orientation.Filter(along => Along(along).IsSome)
                .IfNone(static () => throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent)));
            if (axis.Map(horizontal: verticalPercent, vertical: horizontalPercent) != ScrollPatternIdentifiers.NoScroll)
                throw new InvalidOperationException(nameof(IScrollProvider.SetScrollPercent));

            double wanted = axis.Map(horizontal: horizontalPercent, vertical: verticalPercent);
            if (wanted != ScrollPatternIdentifiers.NoScroll)
                ignore(_surface.Requested(new InputEvent.ScrollPosition(_node.FullPath, Fraction.Clamped((float)(wanted / 100d)))));

            static bool ScrollPercent(double percent) => percent is ScrollPatternIdentifiers.NoScroll or (>= 0d and <= 100d);
        }

        void IScrollItemProvider.ScrollIntoView() => ignore(Sent(Act.ScrollToVisible, KeyModifiers.None));

        // --- [GRID_AND_TABLE]

        int IGridProvider.RowCount => RowCountOf(_node);

        int IGridProvider.ColumnCount => ColumnCountOf(_node);

        IRawElementProviderSimple? IGridProvider.GetItem(int row, int column) {
            if (row < 0 || column < 0) throw new ArgumentOutOfRangeException(row < 0 ? nameof(row) : nameof(column));
            return CellNode(row, column).Bind(_surface.PeerForNode).Map(ProviderFromPeer).ValueUnsafe();
        }

        int IGridItemProvider.Row => _node.Spoken.Grid.Bind(static grid => grid.RowIndex).IfNone(0);

        int IGridItemProvider.Column => _node.Spoken.Grid.Bind(static grid => grid.ColumnIndex).IfNone(0);

        int IGridItemProvider.RowSpan => _node.Spoken.Grid.Map(static grid => int.Max(1, grid.RowSpan)).IfNone(1);

        int IGridItemProvider.ColumnSpan => _node.Spoken.Grid.Map(static grid => int.Max(1, grid.ColumnSpan)).IfNone(1);

        IRawElementProviderSimple? IGridItemProvider.ContainingGrid => _surface.GridOf(_node.FullPath).Map(ProviderFromPeer).ValueUnsafe();

        RowOrColumnMajor ITableProvider.RowOrColumnMajor => RowOrColumnMajor.RowMajor;

        IRawElementProviderSimple[] ITableProvider.GetColumnHeaders()
            => [.. HeaderCells(column: true).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

        IRawElementProviderSimple[] ITableProvider.GetRowHeaders()
            => [.. HeaderCells(column: false).Choose(_surface.PeerForNode).Map(ProviderFromPeer)];

        IRawElementProviderSimple[] ITableItemProvider.GetColumnHeaderItems()
            => _surface.GridOf(_node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
                .. grid.HeaderCells(column: true)
                    .Filter(cell => cell.Spoken.Grid.Bind(static held => held.ColumnIndex) == _node.Spoken.Grid.Bind(static held => held.ColumnIndex))
                    .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
            ]).IfNone([]);

        IRawElementProviderSimple[] ITableItemProvider.GetRowHeaderItems()
            => _surface.GridOf(_node.FullPath).Map<IRawElementProviderSimple[]>(grid => [
                .. grid.HeaderCells(column: false)
                    .Filter(cell => cell.Spoken.Grid.Bind(static held => held.RowIndex) == _node.Spoken.Grid.Bind(static held => held.RowIndex))
                    .Choose(_surface.PeerForNode).Map(ProviderFromPeer),
            ]).IfNone([]);

        private Option<AccessibilityNode> CellNode(int row, int column)
            => _node.Children.Filter(static child => child.Role == AccessRole.Row).At(row)
                .Bind(held => held.Children.At(column))
                || _node.Children.Bind(static child => child.Role == AccessRole.Row ? child.Children : Seq(child))
                    .Find(cell => cell.Spoken.Grid.Exists(grid => grid.RowIndex == Some(row) && grid.ColumnIndex == Some(column)));

        private Seq<AccessibilityNode> HeaderCells(bool column)
            => _node.Children.Bind(static child => child.Role == AccessRole.Row ? child.Children : Seq(child))
                .Filter(cell => cell.Spoken.Grid.Exists(grid => grid.IsHeader && (column ? grid.RowIndex == Some(0) : grid.ColumnIndex == Some(0))))
                .Strict();

        // --- [TEXT]

        SupportedTextSelection ITextProvider.SupportedTextSelection => SupportedTextSelection.Single;

        ITextRangeProvider ITextProvider.DocumentRange => new TextRangePeer(this, 0, TextContent.Length);

        ITextRangeProvider[] ITextProvider.GetSelection() {
            (int start, int end) = TextSelectionRange;
            return [new TextRangePeer(this, start, end)];
        }

        ITextRangeProvider[] ITextProvider.GetVisibleRanges() => [new TextRangePeer(this, 0, TextContent.Length)];

        ITextRangeProvider ITextProvider.RangeFromChild(IRawElementProviderSimple childElement) => new TextRangePeer(this, 0, TextContent.Length);

        ITextRangeProvider ITextProvider.RangeFromPoint(Point screenLocation) {
            int offset = (from local in _surface.LocalFromScreen(screenLocation)
                          from session in ActiveSession
                          from geo in session.Geometry
                          let hit = geo.HitTest(local)
                          select int.Clamp(hit.Offset, 0, TextContent.Length)).IfNone(0);
            return new TextRangePeer(this, offset, offset);
        }

        internal Option<TextSession> ActiveSession => _surface.Entering.Filter(session => session.Field == _node.FullPath || session.Field == _node.Key);

        internal string TextContent
            => _node.Secret(_surface.Entering)
                ? ""
                : ActiveSession.Map(static session => session.Selection.Text)
                    .IfNone(() => Texted(_node) ?? "");

        internal (int Start, int End) TextSelectionRange {
            get {
                if (_node.Secret(_surface.Entering)) return (0, 0);
                int length = TextContent.Length;
                (int start, int end) = ActiveSession.Map(static session => session.Selection.Range)
                    .IfNone(() => _node.TextPattern(_surface.Entering).Bind(static text => text.Selection).IfNone((0, 0)));
                int low = int.Clamp(start, 0, length);
                return (low, int.Clamp(end, low, length));
            }
        }

        internal IRawElementProviderSimple SelfProvider => ProviderFromPeer(this);

        internal Rect ScreenedTextRect(SKRect paneRect) => _surface.Screened(paneRect);

        // --- [VIRTUALIZATION]

        IRawElementProviderSimple? IItemContainerProvider.FindItemByProperty(IRawElementProviderSimple? startAfter, int propertyId, object? value) {
            Option<AutomationPeer> anchor = Optional(startAfter).Bind(provider => Optional(PeerFromProvider(provider)));
            Seq<AccessibilityNode> candidates = anchor.Match(
                Some: peer => toSeq(_node.Children.AsEnumerable().SkipWhile(child => _surface.PeerForNode(child).ForAll(found => !ReferenceEquals(found, peer))).Skip(1)),
                None: () => _node.Children);
            return candidates.Find(child => MatchesProperty(child, propertyId, value))
                .Bind(_surface.PeerForNode)
                .Map(ProviderFromPeer)
                .ValueUnsafe();
        }

        void IVirtualizedItemProvider.Realize() {
            Key target = _node.Spoken.Collection.Bind(static collection => collection.VirtualKey).IfNone(_node.FullPath);
            ignore(_surface.Requested(new InputEvent.Perform(Act.ScrollToVisible, new Target.Element(target))));
            ignore(_surface.Focused(target));
        }

        private bool MatchesProperty(AccessibilityNode candidate, int propertyId, object? value)
            => propertyId switch {
                0 => true,
                var id when id == AutomationElementIdentifiers.AutomationIdProperty.Id && value is string expected
                    => string.Equals(candidate.FullPath.ToString(), expected, StringComparison.Ordinal)
                        || string.Equals(candidate.Key.ToString(), expected, StringComparison.Ordinal),
                var id when id == AutomationElementIdentifiers.NameProperty.Id && value is string expected
                    => string.Equals(NameOf(candidate), expected, StringComparison.Ordinal),
                _ => false,
            };

        // --- [READS]

        private void Expanded(bool wanted) {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            _node.Spoken.Expanded.Filter(open => open != wanted)
                .Iter(_ => ignore(Sent(_node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.ShowMenu, KeyModifiers.None)));
        }

        private bool Sent(Act act, KeyModifiers modifiers) => _surface.Sent(_node.FullPath, act, modifiers);

        private Option<AccessRange> Ranged(AccessibilityNode held) => held.RangePattern;

        private bool RangeWritable(AccessibilityNode held) => !held.Phase.Has(StyleState.Disabled) && Ranged(held).Exists(static range => range.Settable);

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

        private Option<AccessRange> Along(PhysicalAxis axis) => _node.Spoken.Orientation.Filter(held => held == axis).Bind(_ => Ranged(_node));

        private double Percent(PhysicalAxis axis)
            => Along(axis).Map(static range => (range.Max - range.Min) switch {
                > 0d and var span => (range.Value - range.Min) / span * 100d,
                _ => 0d,
            }).IfNone(ScrollPatternIdentifiers.NoScroll);

        private double Viewed(PhysicalAxis axis)
            => Along(axis).Map(range => (double)axis.Map(horizontal: _node.Frame.Width, vertical: _node.Frame.Height) switch {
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

            private string Text => owner.TextContent;

            private void Clamp() {
                int length = Text.Length;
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

            public int CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint) {
                if (targetRange is not TextRangePeer other || !ReferenceEquals(other.Owner, owner))
                    throw new ArgumentException("Range belongs to a different text provider.", nameof(targetRange));
                Clamp();
                other.Clamp();
                int left = endpoint is TextPatternRangeEndpoint.Start ? _start : _end;
                int right = targetEndpoint is TextPatternRangeEndpoint.Start ? other._start : other._end;
                return left.CompareTo(right);
            }

            public void ExpandToEnclosingUnit(TextUnit unit) {
                Clamp();
                string text = Text;
                (_start, _end) = unit switch {
                    TextUnit.Character => (_start, int.Min(text.Length, _start + 1)),
                    TextUnit.Word => owner.ActiveSession.Bind(static s => s.Geometry).Map(geo => geo.WordRange(_start)).IfNone(() => (0, text.Length)),
                    TextUnit.Line => owner.ActiveSession.Bind(static s => s.Geometry).Map(geo => geo.LineRange(_start)).IfNone(() => (0, text.Length)),
                    TextUnit.Paragraph or TextUnit.Page or TextUnit.Document or TextUnit.Format => (0, text.Length),
                };
            }

            public ITextRangeProvider? FindAttribute(int attribute, object value, bool backward) => null;

            public ITextRangeProvider? FindText(string text, bool backward, bool ignoreCase) {
                Clamp();
                if (string.IsNullOrEmpty(text)) return null;
                string slice = Text[_start.._end];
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

            public IRawElementProviderSimple GetEnclosingElement() => owner.SelfProvider;

            public string GetText(int maxLength) {
                Clamp();
                string slice = Text[_start.._end];
                return maxLength >= 0 && slice.Length > maxLength ? slice[..maxLength] : slice;
            }

            public int Move(TextUnit unit, int count) {
                Clamp();
                if (count is 0) return 0;
                int moved = Step(unit, count, movingStart: true);
                _end = _start;
                return moved;
            }

            public int MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count) {
                Clamp();
                if (count is 0) return 0;
                int moved = Step(unit, count, movingStart: endpoint is TextPatternRangeEndpoint.Start);
                if (_start > _end) {
                    if (endpoint is TextPatternRangeEndpoint.Start) _end = _start;
                    else _start = _end;
                }

                return moved;
            }

            public void MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint) {
                if (targetRange is not TextRangePeer other || !ReferenceEquals(other.Owner, owner))
                    throw new ArgumentException("Range belongs to a different text provider.", nameof(targetRange));
                Clamp();
                other.Clamp();
                int target = targetEndpoint is TextPatternRangeEndpoint.Start ? other._start : other._end;
                if (endpoint is TextPatternRangeEndpoint.Start) {
                    _start = target;
                    if (_start > _end) _end = _start;
                } else {
                    _end = target;
                    if (_end < _start) _start = _end;
                }
            }

            public void Select() {
                Clamp();
                ignore(owner._surface.Focused(owner.Node.FullPath));
            }

            public void AddToSelection() => Select();

            public void RemoveFromSelection() { }

            public void ScrollIntoView(bool alignToTop) => ignore(owner.Sent(Act.ScrollToVisible, KeyModifiers.None));

            private int Step(TextUnit unit, int count, bool movingStart) {
                string text = Text;
                int origin = movingStart ? _start : _end;
                (int next, int moved) = unit switch {
                    TextUnit.Document or TextUnit.Page or TextUnit.Paragraph or TextUnit.Format
                        => (count > 0 ? text.Length : 0, (count > 0 ? text.Length : 0) == origin ? 0 : count > 0 ? 1 : -1),
                    TextUnit.Character => StepChars(text.Length, origin, count),
                    TextUnit.Word => StepUnit(text, origin, count, static (geo, at) => geo.WordRange(at)),
                    TextUnit.Line => StepUnit(text, origin, count, static (geo, at) => geo.LineRange(at)),
                };
                if (movingStart) _start = next;
                else _end = next;
                return moved;
            }

            private static (int Next, int Moved) StepChars(int length, int origin, int count) {
                int next = int.Clamp(origin + count, 0, length);
                return (next, next - origin);
            }

            private (int Next, int Moved) StepUnit(string text, int origin, int count, Func<TextGeometry, int, (int Start, int End)> bounds)
                => owner.ActiveSession.Bind(static s => s.Geometry).Match(
                    Some: geo => {
                        int steps = int.Abs(count);
                        int direction = count > 0 ? 1 : -1;
                        int current = origin;
                        int moved = 0;
                        for (int i = 0; i < steps; i++) {
                            int probe = direction > 0 ? current : int.Max(0, current - 1);
                            (int start, int end) = bounds(geo, probe);
                            int next = direction > 0
                                ? end > current ? end : int.Min(text.Length, current + 1)
                                : start < current ? start : int.Max(0, current - 1);
                            if (next == current) break;
                            current = next;
                            moved += direction;
                        }

                        return (current, moved);
                    },
                    None: () => (count > 0 ? text.Length : 0, (count > 0 ? text.Length : 0) == origin ? 0 : count > 0 ? 1 : -1));
        }
    }
}
