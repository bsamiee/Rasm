using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register("RasmAppKitHostView")]
internal sealed class AppKitHostView : NSView {

    // --- [STATE]

    private static readonly NSString s_occluded = new("NSWindowDidChangeOcclusionStateNotification");

    private readonly Option<AppKitPaneHost> _host;
    private readonly NSGlassEffectContainerView _merged = new() { AutoresizingMask = NSViewResizingMask.WidthSizable | NSViewResizingMask.HeightSizable };
    private Option<CADisplayLink> _link;
    private Option<EnvIO> _watched;
    private bool _frames;

    internal AppKitHostView(AppKitPaneHost host) : base(CGRect.Empty) {
        _host = host;
        _merged.ContentView = Content;
        AddSubview(_merged);
    }

    internal AppKitHostView(NativeHandle handle) : base(handle) { }

    internal NSView Content { get; } = new();

    internal Activity Activity
        => (IsHiddenOrHasHiddenAncestor || Optional(Window).ForAll(static window => window.IsMiniaturized || !window.OcclusionState.HasFlag(NSWindowOcclusionState.Visible)),
            Optional(Window).Exists(static window => window.IsKeyWindow)) switch {
                (true, _) => Activity.Hidden,
                (false, false) => Activity.Inactive,
                (false, true) => Activity.Active,
            };

    public override bool IsFlipped => true;

    internal Unit Spaced(float spacing) => ignore(_merged.Spacing = spacing);

    // --- [FRAMES]

    internal Unit Running(bool frames) {
        _frames = frames;
        return _link.Iter(link => link.Paused = !frames);
    }

    [Export("ticked:")]
    public void Ticked(CADisplayLink link) => _host.Iter(host => host.Ticked(link.TargetTimestamp));

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        _watched.Iter(static held => held.Dispose());
        _link.Iter(static held => held.Invalidate());
        _watched = Optional(Window).Map(window => {
            EnvIO scope = EnvIO.New(token: CancellationToken.None);
            ignore(Seq(NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification, NSWindow.DidMiniaturizeNotification, NSWindow.DidDeminiaturizeNotification, NSWindow.DidChangeBackingPropertiesNotification, s_occluded)
                .Traverse(name => use(() => NSNotificationCenter.DefaultCenter.AddObserver(name, _ => Staged(), window))).As().Run(scope));
            return scope;
        });
        _link = Optional(Window).Map(_ => {
            CADisplayLink link = GetDisplayLink(this, new Selector("ticked:"));
            link.Paused = !_frames;
            link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
            return link;
        });
        Staged();
    }

    // --- [ACTIVITY]

    public override void ViewDidHide() {
        base.ViewDidHide();
        Staged();
    }

    public override void ViewDidUnhide() {
        base.ViewDidUnhide();
        Staged();
    }

    public override void ViewDidChangeEffectiveAppearance() {
        base.ViewDidChangeEffectiveAppearance();
        _host.Iter(static host => host.Appeared());
    }

    private Unit Staged() => _host.Iter(static host => host.Staged());

    // --- [INPUT]

    public override NSView? HitTest(CGPoint aPoint)
        => _host.Bind(static host => Optional(NSApplication.SharedApplication.CurrentEvent).Map(current => (Host: host, Current: current))).Match(
            Some: held => held.Host.Scrolled(held.Current, () => Tested(aPoint)),
            None: () => Tested(aPoint));

    private NSView? Tested(CGPoint aPoint)
        => base.HitTest(aPoint) switch {
            AppKitPaneView pane when pane.Takes(
                pane.ConvertPointFromView(aPoint, Superview),
                Optional(NSApplication.SharedApplication.CurrentEvent).Map(static held => held.Type switch {
                    NSEventType.LeftMouseDown => PointerButton.Primary.Takes,
                    NSEventType.RightMouseDown => PointerButton.Secondary.Takes,
                    NSEventType.OtherMouseDown => PointerButton.Auxiliary.Takes,
                    NSEventType.ScrollWheel => Touches.Scroll,
                    NSEventType.Magnify or NSEventType.SmartMagnify or NSEventType.Rotate or NSEventType.BeginGesture or NSEventType.EndGesture => Touches.Magnify,
                    _ => Touches.None,
                }).IfNone(Touches.None)) => pane,
            AppKitPaneView => null,
            NSView found when Paned(found) => found,
            _ => null,
        };

    public override bool PerformKeyEquivalent(NSEvent theEvent) => _host.Exists(host => host.Chorded(this, theEvent)) || base.PerformKeyEquivalent(theEvent);

    private static bool Paned(NSView found) => Optional(found.Superview).Exists(static parent => parent is AppKitPaneView || Paned(parent));

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        _watched.Iter(static held => held.Dispose());
        _link.Iter(static held => held.Invalidate());
        (_watched, _link) = (None, None);
        base.Dispose(disposing);
    }
}
