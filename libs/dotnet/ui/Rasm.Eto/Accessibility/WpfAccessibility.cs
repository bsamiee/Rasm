using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using Eto.Forms;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static class WpfAccessibility {

    // --- [TABLES]

    internal static (AutomationControlType Control, Option<PatternInterface> Pattern) RolePattern(AccessRole role)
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

    internal static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> PublishAccessibility, Action Released)> Provided(
        PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering)
        => Optional(layout.ControlObject as System.Windows.Controls.Panel)
            .Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> PublishAccessibility, Action Released)>(panel => {
                Surface surface = new(sent, focused, entering) { IsHitTestVisible = false, Focusable = false };
                ignore(panel.Children.Add(surface));
                return (surface.PublishAccessibility, () => {
                    surface.Cleared();
                    panel.Children.Remove(surface);
                }
                );
            });

    // --- [SURFACE]

    internal sealed class Surface(Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering) : FrameworkElement {
        private AccessibilityPeers<WpfElementPeer> _elements = AccessibilityPeers<WpfElementPeer>.Empty;
        private HashMap<Key, Control> _placed;

        internal Option<TextSession> Entering => entering();

        internal QuantityFormat Format => _elements.Tree.Format;

        internal Unit Cleared() {
            (_elements, _placed) = (AccessibilityPeers<WpfElementPeer>.Empty, []);
            return unit;
        }

        internal Unit PublishAccessibility(SKRect seat, AccessibilityTree tree, Seq<AccessibilityNotice> notices, HashMap<Key, Control> placed) {
            System.Windows.Controls.Canvas.SetLeft(this, seat.Left);
            System.Windows.Controls.Canvas.SetTop(this, seat.Top);
            (Width, Height) = (seat.Width, seat.Height);
            AccessibilityPeers<WpfElementPeer> next = _elements.Reconcile(tree,
                node => node.NativeIn(placed).Exists(static control => control.ControlObject is UIElement), node => new WpfElementPeer(this, node));
            bool structureChanged = _elements.Tree.Roots.Map(static root => root.FullPath) != tree.Roots.Map(static root => root.FullPath)
                || _placed.Count != placed.Count
                || placed.Exists((key, control) => _placed.Find(key).ForAll(prior => !ReferenceEquals(prior, control)));
            (_elements, _placed) = (next, placed);
            if (structureChanged) Optional(UIElementAutomationPeer.FromElement(this)).Iter(static peer => peer.ResetChildrenCache());
            tree.Flattened.Iter(node => _elements.Peers.Find(node.FullPath).Iter(peer => ignore(peer.Updated(node).RefreshIfChanged())));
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

        internal System.Collections.Generic.List<AutomationPeer> Roots => Children(_elements.Tree.Roots);

        internal Option<AutomationPeer> PeerForNode(AccessibilityNode node)
            => node.NativeIn(_placed)
                .Bind(static control => Optional(control.ControlObject as UIElement))
                .Bind(static element => Optional(UIElementAutomationPeer.CreatePeerForElement(element)))
                || _elements.Peers.Find(node.FullPath).Map(static AutomationPeer (peer) => peer);

        internal Option<WpfElementPeer> Peer(Key key) => _elements.Find(key);

        internal Option<AutomationPeer> AnyPeer(Key key)
            => _elements.Tree.Find(key).Bind(PeerForNode);

        internal Option<WpfElementPeer> Container(Key path)
            => Ancestor(path, static node => RolePattern(node.Role).Pattern == Some(PatternInterface.Selection))
                .Bind(parent => _elements.Peers.Find(parent.FullPath));

        internal Option<WpfElementPeer> GridOf(Key path)
            => Ancestor(path, static node => node.Role == AccessRole.Grid).Bind(parent => _elements.Peers.Find(parent.FullPath));

        internal bool HasScrollAncestor(Key path)
            => Ancestor(path, static node => node.Role == AccessRole.ScrollArea).IsSome;

        private Option<AccessibilityNode> Ancestor(Key path, Func<AccessibilityNode, bool> matches)
            => toSeq(LanguageExt.List.unfold(path, at => _elements.Tree.Parents.Find(at).Map(parent => (parent, parent.FullPath)))).Find(matches);

        internal Option<AutomationPeer> HitPeer(Point screenPoint)
            => HitNodes(_elements.Tree.Roots, screenPoint);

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
}
