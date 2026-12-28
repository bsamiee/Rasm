using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static class WpfAccessibility {
    internal sealed class Surface(Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering) : FrameworkElement {
        private AccessibilityPeers<WpfElementPeer, Control> _elements = AccessibilityPeers<WpfElementPeer, Control>.Empty;

        internal Option<TextSession> Entering => entering();

        internal AccessibilityTree Tree => _elements.Tree;

        internal void Cleared() {
            _elements = AccessibilityPeers<WpfElementPeer, Control>.Empty;
            UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        }

        internal Unit Published(SKRect seat, AccessibilityTree tree, Seq<AccessibilityNotice> notices, HashMap<Key, Control> placed) {
            System.Windows.Controls.Canvas.SetLeft(this, seat.Left);
            System.Windows.Controls.Canvas.SetTop(this, seat.Top);
            (Width, Height) = (seat.Width, seat.Height);
            AccessibilityPeers<WpfElementPeer, Control> prior = _elements;
            prior.Reconciled(tree, placed, static control => NativePeer(control).IsSome, path => new WpfElementPeer(this, path)).Iter(held => {
                _elements = held.Next;
                bool replaced = prior.Controls != held.Next.Controls;
                Optional(UIElementAutomationPeer.FromElement(this)).Filter(_ => replaced || !AccessibilityNode.SameElements(prior.Tree.Roots, tree.Roots))
                    .Iter(static peer => peer.ResetChildrenCache());
                held.Next.Peers.Iter((key, peer) => prior.Current(key, peer).Iter(node => ignore(peer.Revised(node, replaced))));
            });

            return notices.Iter(notice => ignore(Posted(notice, prior)));
        }

        internal bool Send(InputEvent input) => input is InputEvent.Act { Action: InputAction act } && act == InputAction.Focus ? (focused(), sent(input)).Item2 : sent(input);

        internal System.Collections.Generic.List<AutomationPeer> Children(Seq<AccessibilityNode> nodes)
            => [.. nodes.Choose(PeerForNode)];

        internal Option<AutomationPeer> PeerForNode(AccessibilityNode node)
            => _elements.Control(node).Bind(NativePeer)
                || _elements.Peers.Find(node.FullPath).Map(static AutomationPeer (peer) => peer);

        private static Option<AutomationPeer> NativePeer(Control control)
            => control.ControlObject is UIElement element ? Optional(UIElementAutomationPeer.CreatePeerForElement(element)) : None;

        internal Option<AccessibilityNode> Current(Key key, WpfElementPeer peer) => _elements.Current(key, peer);

        internal Option<AutomationPeer> AnyPeer(Key key) => Tree.Find(key).Bind(PeerForNode);

        internal Option<AutomationPeer> HitPeer(Point screenPoint, Option<Key> root = default)
            => LocalFromScreen(screenPoint).Filter(_ => IsVisible).Bind(point => Tree.HitTest(point, root,
                node => _elements.Control(node).ForAll(control => control.ControlObject is not UIElement { IsVisible: false }
                    && NativePeer(control).ForAll(peer => !peer.IsOffscreen() && peer.GetBoundingRectangle().Contains(screenPoint))))).Bind(PeerForNode)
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

        private Unit Posted(AccessibilityNotice notice, AccessibilityPeers<WpfElementPeer, Control> prior)
            => notice switch {
                AccessibilityNotice.Announced(var element, var words, var live) => Raised(element, AutomationEvents.Notification, peer => peer.RaiseNotificationEvent(
                    AutomationNotificationKind.Other,
                    live.Map(polite: AutomationNotificationProcessing.MostRecent, assertive: AutomationNotificationProcessing.ImportantMostRecent),
                    words,
                    nameof(AccessibilityNotice.Announced))),
                AccessibilityNotice.Changed(var element, var details) => Changed(element, details, prior),
                AccessibilityNotice.FocusChanged(var element) => Raised(element, AutomationEvents.AutomationFocusChanged,
                    static peer => peer.RaiseAutomationEvent(AutomationEvents.AutomationFocusChanged)),
            };

        private Unit Changed(Option<Key> element, AccessibilityChangeKind details, AccessibilityPeers<WpfElementPeer, Control> prior) {
            element.Iter(key => ignore(from path in Tree.Find(key).Map(static node => node.FullPath)
                                       from peer in _elements.Peers.Find(path)
                                       from node in prior.Tree.FindByPath(path)
                                       select peer.Changed(node, prior.Tree.Format, details)));
            return (details & (AccessibilityChangeKind.Structure | AccessibilityChangeKind.Role)) is not AccessibilityChangeKind.None
                ? Raised(element, AutomationEvents.StructureChanged, static peer => {
                    peer.InvalidatePeer();
                    peer.RaiseAutomationEvent(AutomationEvents.StructureChanged);
                }) : details.HasFlag(AccessibilityChangeKind.Geometry) ? Optional(UIElementAutomationPeer.FromElement(this)).Iter(static peer => peer.InvalidatePeer()) : unit;
        }

        private Unit Raised(Option<Key> element, AutomationEvents raised, Action<AutomationPeer> raise)
            => AutomationPeer.ListenerExists(raised) switch {
                true => (element.Bind(AnyPeer) || Optional(UIElementAutomationPeer.CreatePeerForElement(this))).Iter(raise),
                false => unit,
            };
    }

    private sealed class SurfacePeer : FrameworkElementAutomationPeer {
        private readonly Surface _surface;

        internal SurfacePeer(Surface surface) : base(surface) => _surface = surface;

        protected override System.Collections.Generic.List<AutomationPeer> GetChildrenCore() => _surface.Children(_surface.Tree.Roots);

        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Pane;

        protected override string GetClassNameCore() => nameof(Surface);

        protected override AutomationPeer? GetPeerFromPointCore(Point point)
            => _surface.HitPeer(point).ValueUnsafe() ?? (!IsOffscreen() && GetBoundingRectangle().Contains(point) ? this : null);
    }

    internal static Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> Published, Action Released)> Provided(
        PixelLayout layout, Func<InputEvent, bool> sent, Func<Unit> focused, Func<Option<TextSession>> entering)
        => layout.ControlObject is System.Windows.Controls.Panel hosted ? Some(hosted)
            .Map<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> Published, Action Released)>(panel => {
                Surface surface = new(sent, focused, entering) { IsHitTestVisible = false, Focusable = false };
                ignore(panel.Children.Add(surface));
                return (surface.Published, Release);

                void Release() {
                    surface.Cleared();
                    panel.Children.Remove(surface);
                }
            })
            : None;
}
