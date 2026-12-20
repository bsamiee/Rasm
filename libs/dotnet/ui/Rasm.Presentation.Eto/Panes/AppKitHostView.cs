using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Presentation.Eto.Styling;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Layout;

namespace Rasm.Presentation.Eto.Panes;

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

    internal void Scheduled(bool running) => _link.Iter(link => link.Paused = !running || Activity == Activity.Hidden);

    [Export(nameof(Ticked) + ":")]
    public void Ticked(CADisplayLink link) => _host.Iter(host => host.Ticked(this, link.TargetTimestamp));

    private void Detached() {
        _watched.Iter(static held => held.Dispose());
        _link.Iter(static held => {
            held.Paused = true;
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
            ignore(Seq(NSWindow.DidChangeScreenNotification, NSWindow.DidChangeScreenProfileNotification)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => {
                    ignore(AppKitAppearance.Invalidate());
                    _host.Iter(host => {
                        ignore(host.DisplayChanged(this));
                        ignore(host.Appeared());
                        ignore(host.Staged());
                    });
                }, window)).As().Run(scope));
            ignore(AppKitAppearance.Observing(center, NSWindow.DidChangeBackingPropertiesNotification, _ => _host.Iter(host => {
                ignore(host.DisplayChanged(this));
                ignore(host.Staged());
            }), window).Run(scope));
            ignore(Seq(NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification, NSWindow.DidMiniaturizeNotification,
                NSWindow.DidDeminiaturizeNotification, NSWindow.DidEndLiveResizeNotification, s_occluded)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), window)).As().Run(scope));
            return scope;
        });
        _link = windowed.Map(_ => {
            CADisplayLink link = GetDisplayLink(this, new Selector(nameof(Ticked) + ":"));
            link.Paused = true;
            link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
            return link;
        });
        _host.Iter(host => ignore(host.DisplayChanged(this)));
        ignore(Staged());
    }

    // --- [ACTIVITY]

    public override void SetFrameSize(CGSize newSize) {
        bool changed = Frame.Size != newSize;
        base.SetFrameSize(newSize);
        if (changed) _host.Iter(host => host.Resized(this));
    }

    public override void ViewDidHide() {
        base.ViewDidHide();
        Scheduled(running: false);
        ignore(Staged());
    }

    public override void ViewDidUnhide() {
        base.ViewDidUnhide();
        ignore(Staged());
    }

    public override void ViewDidChangeEffectiveAppearance() {
        base.ViewDidChangeEffectiveAppearance();
        _ = AppKitAppearance.Invalidate();
        _host.Iter(static host => ignore(host.Appeared()));
    }

    private Unit Staged() => _host.Iter(static host => ignore(host.Staged()));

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
                ? Content.Subviews.Reverse()
                    .Select(root => AppKitBackdrop.ContentOf(root).Map(pane => pane.Hit(Content, local, needed)).ValueUnsafe())
                    .FirstOrDefault(static found => found is not null)
                : null;
        }

        return current is { Type: NSEventType.ScrollWheel }
            ? _host.Match(Some: host => host.Scrolled(current, Tested), None: Tested)
            : Tested();
    }

    public override bool PerformKeyEquivalent(NSEvent theEvent) => _host.Exists(host => host.Chorded(theEvent, this)) || base.PerformKeyEquivalent(theEvent);

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        if (disposing) Detached();
        base.Dispose(disposing);
    }
}
