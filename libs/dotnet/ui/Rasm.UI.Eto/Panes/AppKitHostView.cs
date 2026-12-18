using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitHostView : NSView {

    // --- [STATE]

    private static readonly NSString s_occluded = new("NSWindowDidChangeOcclusionStateNotification");

    private readonly Option<AppKitPaneHost> _host;
    private readonly NSGlassEffectContainerView _merged = new() { AutoresizingMask = NSViewResizingMask.WidthSizable | NSViewResizingMask.HeightSizable };
    private Option<CADisplayLink> _link;
    private Option<EnvIO> _watched;

    internal AppKitHostView(AppKitPaneHost host) : base(CGRect.Empty) {
        _host = host;
        _merged.ContentView = Content;
        AddSubview(_merged);
    }

    internal AppKitHostView(NativeHandle handle) : base(handle) { }

    internal NSView Content { get; } = new();

    internal Activity Activity
        => (IsHiddenOrHasHiddenAncestor, Window) switch {
            (true, _) or (false, null or { IsMiniaturized: true }) => Activity.Hidden,
            (false, { OcclusionState: var state }) when !state.HasFlag(NSWindowOcclusionState.Visible) => Activity.Hidden,
            (false, { IsKeyWindow: true }) when NSApplication.SharedApplication.Active => Activity.Active,
            _ => Activity.Inactive,
        };

    public override bool IsFlipped => true;

    internal Unit Spaced(float spacing) => ignore(_merged.Spacing = spacing);

    // --- [FRAMES]

    internal bool CanTick => _link.IsSome && Activity != Activity.Hidden;

    internal void Scheduled(bool running) => _link.Iter(link => link.Paused = !running);

    [Export(nameof(Ticked) + ":")]
    public void Ticked(CADisplayLink link) => _host.Iter(host => host.Ticked(this, link.TargetTimestamp));

    private void Detached() {
        _watched.Iter(static held => held.Dispose());
        _link.Iter(static held => {
            held.Invalidate();
            held.Dispose();
        });
        (_watched, _link) = (None, None);
    }

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Detached();
        Option<NSWindow> windowed = Optional(Window);
        _watched = windowed.Map(window => {
            EnvIO scope = EnvIO.New(token: CancellationToken.None);
            NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
            ignore(AppKitAppearance.Observing(center, NSWindow.DidChangeScreenNotification, _ => {
                _host.Iter(static host => host.Appeared());
                Staged();
            }, window).Run(scope));
            ignore(Seq(NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification, NSWindow.DidMiniaturizeNotification,
                NSWindow.DidDeminiaturizeNotification, NSWindow.DidChangeBackingPropertiesNotification, s_occluded)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), window)).As().Run(scope));
            return scope;
        });
        _link = windowed.Map(_ => {
            CADisplayLink link = GetDisplayLink(this, new Selector(nameof(Ticked) + ":"));
            link.Paused = true;
            link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
            return link;
        });
        Staged();
    }

    // --- [ACTIVITY]

    public override void SetFrameSize(CGSize newSize) {
        bool changed = Frame.Size != newSize;
        base.SetFrameSize(newSize);
        if (changed) _host.Iter(host => host.Resized(this));
    }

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

    public override NSView? HitTest(CGPoint aPoint) {
        NSEvent? current = NSApplication.SharedApplication.CurrentEvent;
        Touches needed = current?.Type switch {
            NSEventType.LeftMouseDown => PointerButton.Primary.Takes,
            NSEventType.RightMouseDown => PointerButton.Secondary.Takes,
            NSEventType.OtherMouseDown => PointerButton.Auxiliary.Takes,
            NSEventType.ScrollWheel => Touches.Scroll,
            NSEventType.Magnify or NSEventType.SmartMagnify or NSEventType.Rotate or NSEventType.BeginGesture or NSEventType.EndGesture => Touches.Magnify,
            _ => Touches.None,
        };
        NSView? Tested() {
            CGPoint local = Content.ConvertPointFromView(aPoint, Superview);
            return Content.Bounds.Contains(local)
                ? Content.Subviews.Reverse().Select(root => root switch {
                    AppKitPaneView pane => pane.Hit(Content, local, needed),
                    NSGlassEffectView { ContentView: AppKitPaneView pane } => pane.Hit(Content, local, needed),
                    _ => null,
                }).FirstOrDefault(static found => found is not null)
                : null;
        }

        return current is { Type: NSEventType.ScrollWheel }
            ? _host.Match(Some: host => host.Scrolled(current, Tested), None: Tested)
            : Tested();
    }

    public override bool PerformKeyEquivalent(NSEvent theEvent) => _host.Exists(host => host.Chorded(theEvent, this)) || base.PerformKeyEquivalent(theEvent);

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        when(disposing, IO.lift(Detached)).As().Run();
        base.Dispose(disposing);
    }
}
