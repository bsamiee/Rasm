using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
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

    internal static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashSet<Key>, Unit> Spoke, Action Released)> Provided(
        PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused)
        => Optional(layout.ControlObject as System.Windows.Controls.Panel)
            .Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashSet<Key>, Unit> Spoke, Action Released)>(panel => {
                Surface surface = new(sent, focused) { IsHitTestVisible = false, Focusable = false };
                ignore(panel.Children.Add(surface));
                return (surface.Spoke, () => panel.Children.Remove(surface));
            });

    // --- [SURFACE]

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
            HashMap<Key, NodePeer> kept = toHashMap(tree.Flattened.Map(node =>
                (node.Key, _peers.Find(node.Key).Map(peer => peer.Updated(node)).IfNone(() => new NodePeer(this, node)))));
            (_tree, _parents, _peers, _placed, Entering) = (tree, tree.Parents, kept, placed, entering);
            return notices.Iter(notice => ignore(Posted(notice)));
        }

        internal bool Sent(Key key, Act act, KeyModifiers modifiers) => sent(new InputEvent.Perform(act, new Target.Element(key)) { Modifiers = modifiers });

        internal Unit Focused(Key key) {
            ignore(focused());
            return ignore(sent(new InputEvent.FocusRequested(key)));
        }

        internal bool Requested(InputEvent input) => sent(input);

        internal System.Collections.Generic.List<AutomationPeer> Children(Seq<AccessibilityNode> nodes)
            => [.. nodes.Filter(node => !_placed.Contains(node.Key)).Choose(node => _peers.Find(node.Key)).Map(static AutomationPeer (peer) => peer)];

        internal System.Collections.Generic.List<AutomationPeer> Roots => Children(_tree.Roots);

        internal Option<NodePeer> Peer(Key key) => _peers.Find(key);

        internal Option<NodePeer> Container(Key key)
            => _parents.Find(key).Bind(parent => Rowed(parent.Role).Pattern == Some(PatternInterface.Selection) ? _peers.Find(parent.Key) : Container(parent.Key));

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
                AccessibilityNotice.FocusChanged focus => Raised(focus.Element, AutomationEvents.AutomationFocusChanged,
                    static peer => peer.RaiseAutomationEvent(AutomationEvents.AutomationFocusChanged)),
                AccessibilityNotice.LayoutChanged => Raised(Option<Key>.None, AutomationEvents.StructureChanged, static peer => {
                    peer.ResetChildrenCache();
                    peer.RaiseAutomationEvent(AutomationEvents.StructureChanged);
                }),
                AccessibilityNotice.Detent(_, _) => unit,
            };

        private Unit Raised(Option<Key> element, AutomationEvents raised, Action<AutomationPeer> raise)
            => AutomationPeer.ListenerExists(raised) switch {
                true => (element.Bind(_peers.Find).Map(static AutomationPeer (peer) => peer) || Optional(UIElementAutomationPeer.CreatePeerForElement(this))).Iter(raise),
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
    }

    private sealed class NodePeer(Surface surface, AccessibilityNode node)
        : AutomationPeer, IInvokeProvider, IToggleProvider, IRangeValueProvider, IValueProvider, IExpandCollapseProvider, ISelectionProvider, ISelectionItemProvider,
        IScrollProvider {

        // --- [STATE]

        private readonly Surface _surface = surface;
        private AccessibilityNode _node = node;
        private AccessibilityNode _prior = node;

        private bool Exclusive => _node.Role == AccessRole.RadioGroup || _node.Role == AccessRole.TabList;

        internal NodePeer Updated(AccessibilityNode next) {
            (_prior, _node) = (_node, next);
            return this;
        }

        // --- [CHANGES]

        internal Unit Changed(ElementChange change)
            => change.Switch(
                this,
                value: static peer => Seq<(AutomationProperty Property, object? Before, object? After)>(
                        (ValuePatternIdentifiers.ValueProperty, peer.Texted(peer._prior), peer.Texted(peer._node)),
                        (RangeValuePatternIdentifiers.ValueProperty, peer.Ranged(peer._prior).Map(static range => range.Value).IfNone(double.NaN),
                            peer.Ranged(peer._node).Map(static range => range.Value).IfNone(double.NaN)),
                        (RangeValuePatternIdentifiers.IsReadOnlyProperty, !peer.Writable(peer._prior), !peer.Writable(peer._node)),
                        (TogglePatternIdentifiers.ToggleStateProperty, Toggled(peer._prior), Toggled(peer._node)),
                        (ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty, Expansion(peer._prior), Expansion(peer._node)),
                        (AutomationElementIdentifiers.IsEnabledProperty, !peer._prior.Phase.Has(StyleState.Disabled), !peer._node.Phase.Has(StyleState.Disabled)))
                    .Filter(static row => !Equals(row.Before, row.After))
                    .Iter(row => peer.RaisePropertyChangedEvent(row.Property, row.Before, row.After)),
                selection: static peer => {
                    peer._node.Children.Choose(child => peer._surface.Peer(child.Key))
                        .Map(static child => (Peer: child, Before: child._prior.Phase.Has(StyleState.Chosen), After: child._node.Phase.Has(StyleState.Chosen)))
                        .Filter(static row => row.Before != row.After)
                        .Iter(static row => row.Peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, row.Before, row.After));
                    if (ListenerExists(AutomationEvents.SelectionPatternOnInvalidated)) peer.RaiseAutomationEvent(AutomationEvents.SelectionPatternOnInvalidated);
                    return unit;
                });

        // --- [ELEMENT]

        protected override string? GetAcceleratorKeyCore() => _node.Accelerator.ValueUnsafe();

        protected override string GetAccessKeyCore() => "";

        protected override AutomationControlType GetAutomationControlTypeCore() => Rowed(_node.Role).Control;

        protected override string GetAutomationIdCore() => _node.Key.ToString();

        protected override Rect GetBoundingRectangleCore() => _surface.Screened(_node.Frame);

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(_node.Children);

        protected override string GetClassNameCore() => nameof(NodePeer);

        protected override Point GetClickablePointCore()
            => _node.VisibleFrame.Map(_surface.Screened).IfNone(Rect.Empty) switch {
                { IsEmpty: true } => new Point(double.NaN, double.NaN),
                var bounds => new Point(bounds.Left + bounds.Width / 2d, bounds.Top + bounds.Height / 2d),
            };

        protected override string? GetHelpTextCore() => _node.Spoken.Help.ValueUnsafe();

        protected override string GetItemStatusCore() => "";

        protected override string GetItemTypeCore() => "";

        protected override AutomationPeer? GetLabeledByCore() => _node.Spoken.LabelledBy.Bind(_surface.Peer).Map(static AutomationPeer (peer) => peer).ValueUnsafe();

        protected override string? GetNameCore() => _node.Spoken.Label.ValueUnsafe() ?? (_node.Role == AccessRole.Text ? Texted(_node) : null);

        protected override AutomationOrientation GetOrientationCore()
            => _node.Spoken.Orientation.Map(static along => along.Map(horizontal: AutomationOrientation.Horizontal, vertical: AutomationOrientation.Vertical))
                .IfNone(AutomationOrientation.None);

        protected override AutomationLiveSetting GetLiveSettingCore()
            => _node.Spoken.Live.Map(inherited: AutomationLiveSetting.Off, polite: AutomationLiveSetting.Polite, assertive: AutomationLiveSetting.Assertive);

        protected override bool HasKeyboardFocusCore() => _node.Phase.Has(StyleState.Focused);

        protected override bool IsContentElementCore() => true;

        protected override bool IsControlElementCore() => true;

        protected override bool IsDialogCore() => _node.Role == AccessRole.Dialog;

        protected override bool IsEnabledCore() => !_node.Phase.Has(StyleState.Disabled);

        protected override bool IsKeyboardFocusableCore() => !_node.Actions.IsEmpty;

        protected override bool IsOffscreenCore() => !_surface.IsVisible || _node.VisibleFrame.IsNone;

        protected override bool IsPasswordCore() => _node.Secret(_surface.Entering);

        protected override bool IsRequiredForFormCore() => false;

        protected override void SetFocusCore() => ignore(_surface.Focused(_node.Key));

        public override object? GetPattern(PatternInterface patternInterface) {
            Option<PatternInterface> implied = Rowed(_node.Role).Pattern;
            bool supported = patternInterface switch {
                PatternInterface.Invoke => implied.IsNone && _node.Actions.Exists(static act => act == Act.Press || act == Act.Confirm),
                PatternInterface.RangeValue => implied != Some(PatternInterface.Scroll) && Ranged(_node).IsSome,
                PatternInterface.Scroll => implied == Some(PatternInterface.Scroll) && Ranged(_node).IsSome,
                PatternInterface.Value => _node.Value(_surface.Entering).Exists(static value => value is not AccessValue.Ranged),
                PatternInterface.ExpandCollapse => _node.Spoken.Expanded.IsSome,
                _ => implied == Some(patternInterface),
            };
            return supported ? this : null;
        }

        // --- [PATTERNS]

        void IInvokeProvider.Invoke() => ignore(Sent(_node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.Confirm, KeyModifiers.None));

        ToggleState IToggleProvider.ToggleState => Toggled(_node);

        void IToggleProvider.Toggle() => ignore(Sent(Act.Press, KeyModifiers.None));

        double IRangeValueProvider.Value => Ranged(_node).Map(static range => range.Value).IfNone(double.NaN);

        double IRangeValueProvider.Minimum => Ranged(_node).Map(static range => range.Min).IfNone(double.NaN);

        double IRangeValueProvider.Maximum => Ranged(_node).Map(static range => range.Max).IfNone(double.NaN);

        double IRangeValueProvider.SmallChange => double.NaN;

        double IRangeValueProvider.LargeChange => double.NaN;

        bool IRangeValueProvider.IsReadOnly => !Writable(_node);

        void IRangeValueProvider.SetValue(double value) {
            if (_node.Phase.Has(StyleState.Disabled)) throw new ElementNotEnabledException();
            AccessValue.Ranged range = Ranged(_node).Filter(static range => range.Settable)
                .IfNone(static () => throw new InvalidOperationException(nameof(IRangeValueProvider.IsReadOnly)));
            if (!double.IsFinite(value) || value < range.Min || value > range.Max) throw new ArgumentOutOfRangeException(nameof(value));
            ignore(_surface.Requested(new InputEvent.Assign(_node.Key, value)));
        }

        string IValueProvider.Value => Texted(_node) ?? throw new InvalidOperationException(nameof(IsPasswordCore));

        bool IValueProvider.IsReadOnly => true;

        void IValueProvider.SetValue(string value) => throw new InvalidOperationException($"{_node.Key} takes no typed value");

        ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState => Expansion(_node);

        void IExpandCollapseProvider.Expand() => Expanded(wanted: true);

        void IExpandCollapseProvider.Collapse() => Expanded(wanted: false);

        IRawElementProviderSimple[] ISelectionProvider.GetSelection()
            => [.. _node.Children.Filter(static child => child.Phase.Has(StyleState.Chosen)).Choose(child => _surface.Peer(child.Key)).Map(ProviderFromPeer)];

        bool ISelectionProvider.CanSelectMultiple => !Exclusive;

        bool ISelectionProvider.IsSelectionRequired => Exclusive;

        bool ISelectionItemProvider.IsSelected => _node.Phase.Has(StyleState.Chosen);

        IRawElementProviderSimple? ISelectionItemProvider.SelectionContainer => _surface.Container(_node.Key).Map(ProviderFromPeer).ValueUnsafe();

        void ISelectionItemProvider.Select() => ignore(_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.None));

        void ISelectionItemProvider.AddToSelection() => ignore(_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.Primary));

        void ISelectionItemProvider.RemoveFromSelection() => ignore(!_node.Phase.Has(StyleState.Chosen) || Sent(Act.Press, KeyModifiers.Primary));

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
                ignore(_surface.Requested(new InputEvent.ScrollPosition(_node.Key, Fraction.Clamped((float)(wanted / 100d)))));

            static bool ScrollPercent(double percent) => percent is ScrollPatternIdentifiers.NoScroll or (>= 0d and <= 100d);
        }

        // --- [READS]

        private void Expanded(bool wanted)
            => _node.Spoken.Expanded.Filter(open => open != wanted)
                .Iter(_ => ignore(Sent(_node.Actions.Exists(static act => act == Act.Press) ? Act.Press : Act.ShowMenu, KeyModifiers.None)));

        private bool Sent(Act act, KeyModifiers modifiers) => _surface.Sent(_node.Key, act, modifiers);

        private Option<AccessValue.Ranged> Ranged(AccessibilityNode held) => held.Value(_surface.Entering).Bind(static value => value is AccessValue.Ranged range ? Some(range) : None);

        private bool Writable(AccessibilityNode held) => !held.Phase.Has(StyleState.Disabled) && Ranged(held).Exists(static range => range.Settable);

        private string? Texted(AccessibilityNode held) => held.Value(_surface.Entering).Map(value => value.Spoken(_surface.Format)).ValueUnsafe();

        private Option<AccessValue.Ranged> Along(PhysicalAxis axis) => _node.Spoken.Orientation.Filter(held => held == axis).Bind(_ => Ranged(_node));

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
    }
}
