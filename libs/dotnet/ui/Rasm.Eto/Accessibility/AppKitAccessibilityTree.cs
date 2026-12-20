using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibilityTree(NSView pane, Func<InputEvent, bool> send) {
    private AccessibilityPeers<AppKitAccessibility> _elements = AccessibilityPeers<AppKitAccessibility>.Empty;
    private HashMap<Key, NSView> _native;
    private HashMap<Key, Seq<AccessibilityNode>> _titles;

    internal Option<TextSession> Entering { get; private set; }

    internal AccessibilityTree Tree => _elements.Tree;

    internal QuantityFormat Format => Tree.Format;

    internal Seq<NSObject> Children => Tree.Roots.Choose(Element);

    internal Seq<NSAccessibilityElement> Navigation => Ordered(Tree.Roots);

    internal Seq<NSAccessibilityElement> Ordered(Seq<AccessibilityNode> nodes)
        => toSeq(nodes.OrderBy(static node => node.LogicalOrder))
            .Choose(node => _elements.Peers.Find(node.FullPath).Map(static NSAccessibilityElement (element) => element));

    internal Option<NSObject> Element(AccessibilityNode node)
        => node.NativeIn(_native).Map(static NSObject (view) => view)
            || _elements.Peers.Find(node.FullPath).Map(static NSObject (element) => element);

    internal Option<NSObject> Find(Key key) => Tree.Find(key).Bind(Element);

    internal NSObject Parent(AccessibilityNode node) => Tree.Parents.Find(node.FullPath).Bind(Element).IfNone(pane);

    internal Seq<NSObject> Titles(Key key) => _titles.Find(key).IfNone([]).Choose(Element);

    internal Unit SyncText(Option<TextSession> session) {
        Option<TextSession> prior = Entering;
        Entering = session;
        return Seq(prior, session).Somes().Map(static held => held.Field).Distinct()
            .Choose(Tree.FindByPath)
            .Iter(node => ignore(_elements.Peers.Find(node.FullPath).Iter(peer => ignore(peer.Update(node, this)))));
    }

    internal Unit Publish(AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashMap<Key, NSView> native) {
        AccessibilityPeers<AppKitAccessibility> next = _elements.Reconcile(tree, node => node.NativeIn(native).IsSome,
            node => new AppKitAccessibility(pane, node.FullPath, node.Role, send));
        _elements.Peers.Filter((key, prior) => next.Peers.Find(key).ForAll(held => !ReferenceEquals(held, prior)))
            .Iter(static (_, peer) => peer.Dispose());
        (_elements, _native, Entering) = (next, native, entering);
        _titles = toHashMap(tree.Flattened.Choose(node => node.Spoken.LabelledBy.Bind(tree.Find).Map(label => (Label: label.FullPath, Node: node)))
            .GroupBy(static held => held.Label, static held => held.Node).Select(static group => (group.Key, toSeq(group).Strict())));
        tree.Flattened.Iter(node => _elements.Peers.Find(node.FullPath).Iter(peer => ignore(peer.Update(node, this))));
        return notices.Iter(notice => ignore(AppKitAccessibility.Posted(notice, pane, Find, tree.Find)));
    }

    internal Option<NSObject> HitTest(CGPoint point)
        => Optional(pane.Window).Bind(window => {
            CGPoint local = pane.ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null);
            return HitChildren(pane, Children, new SKPoint((float)local.X, (float)local.Y), point);
        });

    internal static Option<NSObject> HitChildren(NSView pane, Seq<NSObject> children, SKPoint local, CGPoint screen)
        => children.Rev().Choose(child => child switch {
            AppKitAccessibility element => element.HitTest(local, screen),
            NSView view when !view.IsHiddenOrHasHiddenAncestor && view.Bounds.Contains(view.ConvertPointFromView(new CGPoint(local.X, local.Y), pane))
                => Optional(view.GetAccessibilityHitTest(screen)) || Some<NSObject>(view),
            _ => Option<NSObject>.None,
        }).Head;

    internal void Clear() {
        AccessibilityPeers<AppKitAccessibility> prior = _elements;
        (_elements, _native, _titles, Entering) = (AccessibilityPeers<AppKitAccessibility>.Empty, [], [], None);
        prior.Peers.Iter(static (_, element) => element.Dispose());
    }
}
