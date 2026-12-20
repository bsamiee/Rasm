using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibilityTree(NSView pane, Func<InputEvent, bool> send) {
    private AccessibilityPeers<AppKitAccessibility> _elements = AccessibilityPeers<AppKitAccessibility>.Empty;
    private HashMap<Key, NSView> _native;

    internal Option<TextSession> Entering { get; private set; }

    internal AccessibilityTree Tree => _elements.Tree;

    internal Seq<NSObject> Children => ChildrenFor(Tree.Roots);

    internal NSAccessibilityElement[]? Navigation => NavigationFor(Tree.Roots);

    internal Option<NSObject> Focused
        => Entering.Bind(session => FocusFor(session.Field))
            || Tree.Flattened.Find(static node => node.Phase.Has(StyleState.Focused)).Bind(node => FocusFor(node.FullPath));

    internal Option<NSObject> FocusFor(Key key)
        => Tree.Find(key).Bind(node => node.Spoken.Relations.Bind(static relations => relations.ActiveDescendant).Bind(Find) || Element(node));

    internal Seq<NSObject> ChildrenFor(Seq<AccessibilityNode> nodes)
        => nodes.Choose(Element);

    internal NSAccessibilityElement[]? NavigationFor(Seq<AccessibilityNode> nodes)
        => nodes.Exists(node => node.NativeIn(_native).IsSome) ? null
            : [.. ChildrenFor(nodes).OfType<NSAccessibilityElement>()];

    internal Option<NSObject> Element(AccessibilityNode node)
        => node.NativeIn(_native).Map(static NSObject (view) => view)
            || _elements.Peers.Find(node.FullPath).Map(static NSObject (element) => element);

    internal Option<NSObject> Find(Key key) => Tree.Find(key).Bind(Element);

    internal Option<AccessibilityNode> Current(Key path, AppKitAccessibility peer)
        => _elements.Current(path, peer);

    internal bool Send(InputEvent input) => send(input);

    internal NSObject Parent(AccessibilityNode node) => Tree.ParentOf(node.FullPath).Bind(Element).IfNone(pane);

    internal Unit SyncText(Option<TextSession> session) {
        Entering = session;
        return unit;
    }

    internal Unit Publish(AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashMap<Key, NSView> native) {
        AccessibilityPeers<AppKitAccessibility> prior = _elements;
        Entering = entering;
        if (!ReferenceEquals(prior.Tree, tree) || _native.PlacementsChanged(native)) {
            AccessibilityPeers<AppKitAccessibility> next = prior.Reconcile(tree, node => node.NativeIn(native).IsSome,
                node => new AppKitAccessibility(this, node.FullPath));
            (_elements, _native) = (next, native);
            prior.Peers.Filter((key, peer) => next.Peers.Find(key).ForAll(held => !ReferenceEquals(held, peer)))
                .Iter(static (_, peer) => peer.Dispose());
            next.Peers.Iter((key, peer) => tree.FindByPath(key).Iter(node => ignore(peer.Update(node, this))));
        }

        return notices.Iter(notice => ignore(AppKitAccessibility.Posted(notice, pane, this)));
    }

    internal Option<NSObject> HitTest(CGPoint point)
        => LocalFromScreen(point).Bind(local => Tree.HitTest(local, eligible: node => node.NativeIn(_native)
            .ForAll(view => !view.IsHiddenOrHasHiddenAncestor && view.Bounds.Contains(view.ConvertPointFromView(new CGPoint(local.X, local.Y), pane)))))
            .Bind(Element).Map(element => element is NSView view ? view.GetAccessibilityHitTest(point) ?? view : element);

    internal Option<SKPoint> LocalFromScreen(CGPoint point)
        => Optional(pane.Window).Map(window => {
            CGPoint local = pane.ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null);
            return new SKPoint((float)local.X, (float)local.Y);
        });

    internal CGRect Screened(SKRect frame) => pane.Window is null
        ? CGRect.Empty : NSAccessibility.GetFrameInView(pane, new CGRect(frame.Left, frame.Top, frame.Width, frame.Height));

    internal void Clear() {
        AccessibilityPeers<AppKitAccessibility> prior = _elements;
        (_elements, _native, Entering) = (AccessibilityPeers<AppKitAccessibility>.Empty, [], None);
        prior.Peers.Iter(static (_, element) => element.Dispose());
    }
}
