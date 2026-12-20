using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using Eto.Forms;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static class WpfAccessibility {

    // --- [PROVIDER]

    internal static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> PublishAccessibility, Action Released)> Provided(
        PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering)
        => layout.ControlObject is System.Windows.Controls.Panel hosted ? Some(hosted)
            .Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> PublishAccessibility, Action Released)>(panel => {
                Surface surface = new(sent, focused, entering) { IsHitTestVisible = false, Focusable = false };
                ignore(panel.Children.Add(surface));
                return (surface.PublishAccessibility, Release);

                void Release() {
                    surface.Cleared();
                    panel.Children.Remove(surface);
                }
            })
            : None;

    internal static string RequiredText(string? value) => value ?? "";

    // --- [SURFACE]

    internal sealed class Surface(Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering) : FrameworkElement {
        private AccessibilityPeers<WpfElementPeer> _elements = AccessibilityPeers<WpfElementPeer>.Empty;
        private HashMap<Key, Control> _placed;

        internal Option<TextSession> Entering => entering();

        internal AccessibilityTree Tree => _elements.Tree;

        internal void Cleared() {
            (_elements, _placed) = (AccessibilityPeers<WpfElementPeer>.Empty, []);
            UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        }

        internal Unit PublishAccessibility(SKRect seat, AccessibilityTree tree, Seq<AccessibilityNotice> notices, HashMap<Key, Control> placed) {
            System.Windows.Controls.Canvas.SetLeft(this, seat.Left);
            System.Windows.Controls.Canvas.SetTop(this, seat.Top);
            (Width, Height) = (seat.Width, seat.Height);
            AccessibilityPeers<WpfElementPeer> prior = _elements;
            bool placementChanged = _placed.PlacementsChanged(placed);
            if (placementChanged || !ReferenceEquals(prior.Tree, tree)) {
                AccessibilityPeers<WpfElementPeer> next = prior.Reconcile(tree,
                    node => NativePeer(node, placed).IsSome, node => new WpfElementPeer(this, node.FullPath));
                bool structureChanged = placementChanged || Tree.Roots.ChildIdentities() != tree.Roots.ChildIdentities();
                (_elements, _placed) = (next, placed);
                Optional(UIElementAutomationPeer.FromElement(this)).Filter(_ => structureChanged).Iter(static peer => peer.ResetChildrenCache());
                next.Peers.Iter((key, peer) => prior.Current(key, peer).Iter(node => ignore(peer.Revised(node, placementChanged))));
            }

            return notices.Iter(notice => ignore(Posted(notice, prior)));
        }

        internal bool Send(InputEvent input) => input is InputEvent.FocusRequested ? (focused(), sent(input)).Item2 : sent(input);

        internal System.Collections.Generic.List<AutomationPeer> Children(Seq<AccessibilityNode> nodes)
            => [.. nodes.Choose(PeerForNode)];

        internal Option<AutomationPeer> PeerForNode(AccessibilityNode node)
            => NativePeer(node, _placed)
                || _elements.Peers.Find(node.FullPath).Map(static AutomationPeer (peer) => peer);

        private static Option<AutomationPeer> NativePeer(AccessibilityNode node, HashMap<Key, Control> placed)
            => node.NativeIn(placed).Bind(static control => control.ControlObject is UIElement element
                ? Optional(UIElementAutomationPeer.CreatePeerForElement(element)) : None);

        internal Option<AccessibilityNode> Current(Key key, WpfElementPeer peer) => _elements.Current(key, peer);

        internal Option<AutomationPeer> AnyPeer(Key key) => Tree.Find(key).Bind(PeerForNode);

        internal Option<AutomationPeer> HitPeer(Point screenPoint, Option<Key> root = default)
            => LocalFromScreen(screenPoint).Filter(_ => IsVisible).Bind(point => Tree.HitTest(point, root,
                node => node.NativeIn(_placed).ForAll(static control => control.ControlObject is not UIElement { IsVisible: false })
                    && NativePeer(node, _placed).ForAll(peer => !peer.IsOffscreen() && peer.GetBoundingRectangle().Contains(screenPoint)))).Bind(PeerForNode)
                .Map(peer => peer is WpfElementPeer ? peer : peer.GetPeerFromPoint(screenPoint) ?? peer);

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

        private Unit Posted(AccessibilityNotice notice, AccessibilityPeers<WpfElementPeer> prior)
            => notice switch {
                AccessibilityNotice.Announced announced => Raised(announced.Element, AutomationEvents.Notification, peer => peer.RaiseNotificationEvent(
                    AutomationNotificationKind.Other,
                    announced.Live.Interrupts ? AutomationNotificationProcessing.ImportantMostRecent : AutomationNotificationProcessing.MostRecent,
                    announced.Text,
                    nameof(AccessibilityNotice.Announced))),
                AccessibilityNotice.Changed changed => _elements.Find(changed.Element).Iter(peer =>
                    prior.Tree.Find(changed.Element).Iter(node => ignore(peer.Changed(node, prior.Tree.Format, changed.Details)))),
                AccessibilityNotice.FocusChanged focus => Raised(focus.Element, AutomationEvents.AutomationFocusChanged,
                    static peer => peer.RaiseAutomationEvent(AutomationEvents.AutomationFocusChanged)),
                AccessibilityNotice.LayoutChanged layout when layout.Details.Includes(AccessChangeKind.Structure | AccessChangeKind.Role)
                    => Raised(layout.Element, AutomationEvents.StructureChanged, StructureChanged),
                AccessibilityNotice.LayoutChanged layout => (AnyPeer(layout.Element) || Optional(UIElementAutomationPeer.FromElement(this)))
                    .Iter(static peer => peer.InvalidatePeer()),
                AccessibilityNotice.Detent(_, _) => unit,
            };

        private static void StructureChanged(AutomationPeer peer) {
            peer.ResetChildrenCache();
            peer.InvalidatePeer();
            peer.RaiseAutomationEvent(AutomationEvents.StructureChanged);
        }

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

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(_surface.Tree.Roots);

        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Pane;

        protected override string GetClassNameCore() => nameof(Surface);

        protected override AutomationPeer? GetPeerFromPointCore(Point point)
            => _surface.HitPeer(point).ValueUnsafe() ?? (!IsOffscreen() && GetBoundingRectangle().Contains(point) ? this : null);
    }
}
