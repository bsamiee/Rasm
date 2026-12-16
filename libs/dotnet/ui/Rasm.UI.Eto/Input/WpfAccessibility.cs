using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

public static class WpfAccessibility {

    // --- [TABLES]

    internal static (int Control, Option<int> Pattern) Rowed(AccessRole role)
        => role.Map<(int Control, Option<int> Pattern)>(
            text: ((int)AutomationControlType.Text, None), image: ((int)AutomationControlType.Image, None), heading: ((int)AutomationControlType.Text, None),
            link: ((int)AutomationControlType.Hyperlink, None), button: ((int)AutomationControlType.Button, None), menuButton: ((int)AutomationControlType.Button, None),
            popUpButton: ((int)AutomationControlType.ComboBox, None), disclosure: ((int)AutomationControlType.Button, None),
            checkBox: ((int)AutomationControlType.CheckBox, (int)PatternInterface.Toggle), @switch: ((int)AutomationControlType.Button, (int)PatternInterface.Toggle),
            radio: ((int)AutomationControlType.RadioButton, (int)PatternInterface.SelectionItem), tab: ((int)AutomationControlType.TabItem, (int)PatternInterface.SelectionItem),
            listItem: ((int)AutomationControlType.ListItem, (int)PatternInterface.SelectionItem), treeItem: ((int)AutomationControlType.TreeItem, (int)PatternInterface.SelectionItem),
            gridCell: ((int)AutomationControlType.DataItem, (int)PatternInterface.SelectionItem), menuItem: ((int)AutomationControlType.MenuItem, None),
            slider: ((int)AutomationControlType.Slider, None), handle: ((int)AutomationControlType.Thumb, None), separator: ((int)AutomationControlType.Separator, None),
            textBox: ((int)AutomationControlType.Edit, None), progressBar: ((int)AutomationControlType.ProgressBar, None), group: ((int)AutomationControlType.Group, None),
            scrollArea: ((int)AutomationControlType.Pane, (int)PatternInterface.Scroll), status: ((int)AutomationControlType.Group, None),
            dialog: ((int)AutomationControlType.Pane, None), popover: ((int)AutomationControlType.Pane, None), tooltip: ((int)AutomationControlType.ToolTip, None),
            toolbar: ((int)AutomationControlType.ToolBar, None), radioGroup: ((int)AutomationControlType.Group, (int)PatternInterface.Selection),
            tabList: ((int)AutomationControlType.Tab, (int)PatternInterface.Selection), list: ((int)AutomationControlType.List, (int)PatternInterface.Selection),
            tree: ((int)AutomationControlType.Tree, (int)PatternInterface.Selection), row: ((int)AutomationControlType.DataItem, (int)PatternInterface.SelectionItem),
            grid: ((int)AutomationControlType.DataGrid, (int)PatternInterface.Selection), menu: ((int)AutomationControlType.Menu, None));

    internal static Seq<int> Patterned(AccessibilityNode node) {
        Option<int> implied = Rowed(node.Role).Pattern;
        bool ranged = node.Spoken.Value.Bind(static value => value.Range).IsSome;
        return (implied.Filter(pattern => pattern != (int)PatternInterface.Scroll || ranged).ToSeq()
                + Seq(
                        (Pattern: (int)PatternInterface.Invoke, Held: implied.IsNone && node.Actions.Exists(static act => act == Act.Press || act == Act.Confirm)),
                        (Pattern: (int)PatternInterface.RangeValue, Held: ranged && implied != Some((int)PatternInterface.Scroll)),
                        (Pattern: (int)PatternInterface.Value, Held: node.Spoken.Value.Exists(static value => value.Range.IsNone)),
                        (Pattern: (int)PatternInterface.ExpandCollapse, Held: node.Spoken.Expanded.IsSome))
                    .Filter(static row => row.Held)
                    .Map(static row => row.Pattern))
            .Strict();
    }

    internal static bool Exclusive(AccessRole role) => role == AccessRole.RadioGroup || role == AccessRole.TabList;

    // --- [PROVIDER]

    [SupportedOSPlatform("windows")]
    public static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashSet<Key>, Unit> Spoke, Func<Unit> Released)> Provided(global::Eto.Forms.PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused)
        => Optional(layout.ControlObject as System.Windows.Controls.Panel).Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashSet<Key>, Unit> Spoke, Func<Unit> Released)>(panel => {
            Surface surface = new(sent, focused) { IsHitTestVisible = false, Focusable = false };
            ignore(panel.Children.Add(surface));
            return (surface.Spoke, fun(() => panel.Children.Remove(surface)));
        });

    // --- [SURFACE]

    [SupportedOSPlatform("windows")]
    private sealed class Surface(Func<InputEvent, bool> sent, Func<Unit> focused) : FrameworkElement {
        private AccessibilityTree _tree = AccessibilityTree.Empty;
        private HashMap<Key, AccessibilityNode> _parents;
        private HashMap<Key, NodePeer> _peers;
        private HashSet<Key> _placed;

        internal Option<TextSession> Entering { get; private set; }

        internal QuantityFormat Format => _tree.Format;

        internal Unit Spoke(SKRect seat, AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashSet<Key> placed) {
            System.Windows.Controls.Canvas.SetLeft(this, seat.Left);
            System.Windows.Controls.Canvas.SetTop(this, seat.Top);
            (Width, Height) = (seat.Width, seat.Height);
            HashMap<Key, NodePeer> kept = toHashMap(tree.Flattened.Map(node => (node.Key, _peers.Find(node.Key).Map(peer => peer.Updated(node)).IfNone(() => new NodePeer(this, node)))));
            (_tree, _parents, _peers, _placed, Entering) = (tree, tree.Parents, kept, placed, entering);
            return notices.Iter(notice => ignore(Posted(notice)));
        }

        internal bool Sent(Key key, Act act, KeyModifiers modifiers) => sent(new InputEvent.Perform(act, new Target.Element(key)) { Modifiers = modifiers });

        internal Unit Focused() => focused();

        internal System.Collections.Generic.List<AutomationPeer> Children(Seq<AccessibilityNode> nodes)
            => [.. nodes.Filter(node => !_placed.Contains(node.Key)).Choose(node => _peers.Find(node.Key)).Map(static AutomationPeer (peer) => peer)];

        internal System.Collections.Generic.List<AutomationPeer> Roots => Children(_tree.Roots);

        internal Option<NodePeer> Peer(Key key) => _peers.Find(key);

        internal Option<NodePeer> Container(Key key)
            => _parents.Find(key).Bind(parent => Rowed(parent.Role).Pattern == Some((int)PatternInterface.Selection) ? _peers.Find(parent.Key) : Container(parent.Key));

        internal Rect Screened(SKRect frame)
            => PresentationSource.FromVisual(this) switch {
                null => Rect.Empty,
                _ => new Rect(PointToScreen(new Point(frame.Left, frame.Top)), PointToScreen(new Point(frame.Right, frame.Bottom))),
            };

        protected override AutomationPeer OnCreateAutomationPeer() => new SurfacePeer(this);

        private Unit Posted(AccessibilityNotice notice)
            => notice switch {
                AccessibilityNotice.Announced announced => Raised(announced.Element, AutomationEvents.Notification, peer => peer.RaiseNotificationEvent(
                    AutomationNotificationKind.Other,
                    announced.Live.Interrupts ? AutomationNotificationProcessing.ImportantMostRecent : AutomationNotificationProcessing.MostRecent,
                    announced.Text,
                    nameof(AccessibilityNotice.Announced))),
                AccessibilityNotice.Changed changed => _peers.Find(changed.Element).Iter(peer => ignore(peer.Changed(changed.Change))),
                AccessibilityNotice.FocusChanged focus => Raised(focus.Element, AutomationEvents.AutomationFocusChanged, static peer => peer.RaiseAutomationEvent(AutomationEvents.AutomationFocusChanged)),
                AccessibilityNotice.LayoutChanged => Raised(Option<Key>.None, AutomationEvents.StructureChanged, static peer => {
                    peer.ResetChildrenCache();
                    peer.RaiseAutomationEvent(AutomationEvents.StructureChanged);
                }),
                AccessibilityNotice.Detent => unit,
            };

        private Unit Raised(Option<Key> element, AutomationEvents raised, Action<AutomationPeer> raise)
            => AutomationPeer.ListenerExists(raised) switch {
                true => Optional(element.Bind(_peers.Find).Map(static AutomationPeer (peer) => peer).IfNone(() => UIElementAutomationPeer.CreatePeerForElement(this))).Iter(raise),
                false => unit,
            };
    }

    // --- [PEERS]

    [SupportedOSPlatform("windows")]
    private sealed class SurfacePeer : FrameworkElementAutomationPeer {
        private readonly Surface _surface;

        internal SurfacePeer(Surface surface) : base(surface) => _surface = surface;

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Roots;

        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Pane;

        protected override string GetClassNameCore() => nameof(Surface);
    }

    [SupportedOSPlatform("windows")]
    private sealed class NodePeer(Surface surface, AccessibilityNode node)
        : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider, ISelectionProvider, ISelectionItemProvider, IScrollProvider {

        // --- [STATE]

        private AccessibilityNode _node = node;
        private AccessibilityNode _prior = node;

        internal NodePeer Updated(AccessibilityNode next) {
            (_prior, _node) = (_node, next);
            return this;
        }

        // --- [CHANGES]

        internal Unit Changed(ElementChange change) {
            Seq<(NodePeer Peer, AutomationProperty Property, object? Before, object? After)> changed = change.Map<Func<Seq<(NodePeer Peer, AutomationProperty Property, object? Before, object? After)>>>(
                value: () => Seq<(AutomationProperty Property, object? Before, object? After)>(
                        (ValuePatternIdentifiers.ValueProperty, Texted(_prior), Texted(_node)),
                        (RangeValuePatternIdentifiers.ValueProperty, Ranged(_prior).Map(static range => range.Value).IfNone(double.NaN), Ranged(_node).Map(static range => range.Value).IfNone(double.NaN)),
                        (TogglePatternIdentifiers.ToggleStateProperty, Toggled(_prior), Toggled(_node)),
                        (ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, Expansion(_prior), Expansion(_node)),
                        (AutomationElementIdentifiers.IsEnabledProperty, !_prior.Phase.Has(StyleState.Disabled), !_node.Phase.Has(StyleState.Disabled)))
                    .Filter(static row => !object.Equals(row.Before, row.After))
                    .Map(row => (Peer: this, row.Property, row.Before, row.After)),
                selection: () => _node.Children.Choose(child => surface.Peer(child.Key))
                    .Filter(static peer => peer._prior.Phase.Has(StyleState.Chosen) != peer._node.Phase.Has(StyleState.Chosen))
                    .Map(static peer => (Peer: peer, Property: SelectionItemPatternIdentifiers.IsSelectedProperty, Before: (object?)peer._prior.Phase.Has(StyleState.Chosen), After: (object?)peer._node.Phase.Has(StyleState.Chosen))))();
            changed.Iter(static row => row.Peer.RaisePropertyChangedEvent(row.Property, row.Before, row.After));
            return (change == ElementChange.Selection && ListenerExists(AutomationEvents.SelectionPatternOnInvalidated)) switch {
                true => Raised(AutomationEvents.SelectionPatternOnInvalidated),
                false => unit,
            };
        }

        private Unit Raised(AutomationEvents raised) {
            RaiseAutomationEvent(raised);
            return unit;
        }

        // --- [ELEMENT]

        protected override string? GetAcceleratorKeyCore() => _node.Accelerator.ValueUnsafe();

        protected override string GetAccessKeyCore() => "";

        protected override AutomationControlType GetAutomationControlTypeCore() => (AutomationControlType)Rowed(_node.Role).Control;

        protected override string GetAutomationIdCore() => _node.Key.ToString();

        protected override Rect GetBoundingRectangleCore() => surface.Screened(_node.Frame);

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => surface.Children(_node.Children);

        protected override string GetClassNameCore() => nameof(NodePeer);

        protected override Point GetClickablePointCore()
            => surface.Screened(_node.Frame) switch {
                { IsEmpty: true } => new Point(double.NaN, double.NaN),
                var bounds => new Point(bounds.Left + bounds.Width / 2d, bounds.Top + bounds.Height / 2d),
            };

        protected override string? GetHelpTextCore() => _node.Spoken.Help.ValueUnsafe();

        protected override string GetItemStatusCore() => "";

        protected override string GetItemTypeCore() => "";

        protected override AutomationPeer? GetLabeledByCore() => null;

        protected override string? GetNameCore() => _node.Spoken.Label.ValueUnsafe();

        protected override AutomationOrientation GetOrientationCore()
            => _node.Spoken.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical)).IfNone(AutomationOrientation.None);

        protected override AutomationLiveSetting GetLiveSettingCore()
            => _node.Spoken.Live.Map(inherited: AutomationLiveSetting.Off, polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive);

        protected override bool HasKeyboardFocusCore() => _node.Phase.Has(StyleState.Focused);

        protected override bool IsContentElementCore() => true;

        protected override bool IsControlElementCore() => true;

        protected override bool IsDialogCore() => _node.Role == AccessRole.Dialog;

        protected override bool IsEnabledCore() => !_node.Phase.Has(StyleState.Disabled);

        protected override bool IsKeyboardFocusableCore() => !_node.Actions.IsEmpty;

        protected override bool IsOffscreenCore() => !surface.IsVisible;

        protected override bool IsPasswordCore() => _node.Secret(surface.Entering);

        protected override bool IsRequiredForFormCore() => false;

        protected override void SetFocusCore() => ignore(surface.Focused());

        public override object? GetPattern(PatternInterface patternInterface) => Patterned(_node).Exists(pattern => pattern == (int)patternInterface) ? this : null;

        // --- [PATTERNS]

        void IInvokeProvider.Invoke() => ignore(Sent(_node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.Confirm, KeyModifiers.None));

        ToggleState IToggleProvider.ToggleState => Toggled(_node);

        void IToggleProvider.Toggle() => ignore(Sent(Act.Press, KeyModifiers.None));

        double IRangeValueProvider.Value => Ranged(_node).Map(static range => range.Value).IfNone(double.NaN);

        double IRangeValueProvider.Minimum => Ranged(_node).Map(static range => range.Min).IfNone(double.NaN);

        double IRangeValueProvider.Maximum => Ranged(_node).Map(static range => range.Max).IfNone(double.NaN);

        double IRangeValueProvider.SmallChange => double.NaN;

        double IRangeValueProvider.LargeChange => double.NaN;

        bool IRangeValueProvider.IsReadOnly => !_node.Actions.Exists(static act => act == Act.Increment || act == Act.Decrement);

        void IRangeValueProvider.SetValue(double value)
            => ignore(Ranged(_node).Bind(range => value.CompareTo(range.Value) switch {
                > 0 => Some(Act.Increment),
                < 0 => Some(Act.Decrement),
                _ => Option<Act>.None,
            }).Map(act => Sent(act, KeyModifiers.None)));

        string IValueProvider.Value => Texted(_node) ?? throw new InvalidOperationException(nameof(IsPasswordCore));

        bool IValueProvider.IsReadOnly => true;

        void IValueProvider.SetValue(string value) => throw new InvalidOperationException($"{_node.Key} takes no typed value");

        ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(_node);

        void IExpandCollapseProvider.Expand() => ignore(_node.Spoken.Expanded.Filter(static open => !open).Map(_ => Sent(Opener, KeyModifiers.None)));

        void IExpandCollapseProvider.Collapse() => ignore(_node.Spoken.Expanded.Filter(static open => open).Map(_ => Sent(Opener, KeyModifiers.None)));

        IRawElementProviderSimple[] ISelectionProvider.GetSelection()
            => [.. _node.Children.Filter(static child => child.Phase.Has(StyleState.Chosen)).Choose(child => surface.Peer(child.Key)).Map(peer => ProviderFromPeer(peer))];

        bool ISelectionProvider.CanSelectMultiple => !Exclusive(_node.Role);

        bool ISelectionProvider.IsSelectionRequired => Exclusive(_node.Role);

        bool ISelectionItemProvider.IsSelected => _node.Phase.Has(StyleState.Chosen);

        IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer => surface.Container(_node.Key).Map(peer => ProviderFromPeer(peer)).ValueUnsafe();

        void ISelectionItemProvider.Select() => ignore(_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.None));

        void ISelectionItemProvider.AddToSelection() => ignore(_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.Primary));

        void ISelectionItemProvider.RemoveFromSelection() => ignore(!_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.Primary));

        bool IScrollProvider.HorizontallyScrollable => Scrolls(PhysicalAxis.Horizontal);

        bool IScrollProvider.VerticallyScrollable => Scrolls(PhysicalAxis.Vertical);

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

        void IScrollProvider.SetScrollPercent(double horizontalPercent, double verticalPercent)
            => ignore(_node.Spoken.Orientation.Bind(along => (along.Map(horizontal: horizontalPercent, vertical: verticalPercent), Percent(along)) switch {
                ( < 0d, _) => Option<Act>.None,
                (0d, _) => Some(along.Map(horizontal: Act.Home, vertical: Act.Top)),
                ( >= 100d, _) => Some(along.Map(horizontal: Act.End, vertical: Act.Bottom)),
                (var wanted, var now) when wanted > now => Some(along.Map(horizontal: Act.Right, vertical: Act.PageDown)),
                (var wanted, var now) when wanted < now => Some(along.Map(horizontal: Act.Left, vertical: Act.PageUp)),
                _ => Option<Act>.None,
            }).Map(act => Sent(act, KeyModifiers.None)));

        // --- [READS]

        private Act Opener => _node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.ShowMenu;

        private bool Sent(Act act, KeyModifiers modifiers) => surface.Sent(_node.Key, act, modifiers);

        private Option<AccessValue.Ranged> Ranged(AccessibilityNode held) => held.Value(surface.Entering).Bind(static value => value.Range);

        private string? Texted(AccessibilityNode held) => held.Value(surface.Entering).Map(value => value.Spoken(surface.Format)).ValueUnsafe();

        private bool Scrolls(PhysicalAxis axis) => _node.Spoken.Orientation == Some(axis) && Ranged(_node).IsSome;

        private double Percent(PhysicalAxis axis)
            => Ranged(_node).Filter(_ => Scrolls(axis)).Map(static range => (range.Max - range.Min) switch {
                > 0d and var span => (range.Value - range.Min) / span * 100d,
                _ => 0d,
            }).IfNone(ScrollPatternIdentifiers.NoScroll);

        private double Viewed(PhysicalAxis axis)
            => Ranged(_node).Filter(_ => Scrolls(axis)).Map(range => (double)axis.Map(horizontal: _node.Frame.Width, vertical: _node.Frame.Height) switch {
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
}
