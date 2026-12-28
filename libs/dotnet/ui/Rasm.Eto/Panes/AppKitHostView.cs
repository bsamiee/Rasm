using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Eto.Styling;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;

namespace Rasm.Eto.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitHostView : NSView {
    private static readonly NSString s_occluded = new("NSWindowDidChangeOcclusionStateNotification");

    private readonly Option<AppKitPaneHost> _host;
    private readonly NSGlassEffectContainerView _merged = new() { AutoresizingMask = NSViewResizingMask.WidthSizable | NSViewResizingMask.HeightSizable };
    private Option<CADisplayLink> _link;
    private Option<IDisposable> _watched;

    internal NSView Content { get; } = new();

    internal AppKitHostView(AppKitPaneHost host) : base(CGRect.Empty) {
        _host = host;
        _merged.ContentView = Content;
        AddSubview(_merged);
    }

    internal AppKitHostView(NativeHandle handle) : base(handle) { }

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

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Detached();
        Option<NSWindow> windowed = Optional(Window);
        _watched = windowed.Bind(window => Watched(window).RunSafe()
            .MapFail(error => PaneHost.Recorded(nameof(Watched), error, _host.Map(static Action<Error> (host) => host.ReportFailure)).Return(error))
            .ToOption());
        _link = windowed.Map(_ => {
            CADisplayLink link = GetDisplayLink(this, new Selector(nameof(Ticked) + ":"));
            link.Paused = true;
            link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
            return link;
        });
        _host.Iter(host => ignore(host.DisplayChanged(this)));
        ignore(Staged());
    }

    private IO<IDisposable> Watched(NSWindow window) {
        NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
        return EtoAppearance.Observed(Seq<(Action Update, Seq<NSString> Notifications)>(
            (() => DisplayChanged(appearance: true), [NSWindow.DidChangeScreenNotification, NSWindow.DidChangeScreenProfileNotification]),
            (() => DisplayChanged(appearance: false), [NSWindow.DidChangeBackingPropertiesNotification]),
            (() => ignore(Staged()), [NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification,
                NSWindow.DidMiniaturizeNotification, NSWindow.DidDeminiaturizeNotification, NSWindow.DidEndLiveResizeNotification, s_occluded]))
            .Bind(row => row.Notifications.Map(name => AppKitAppearance.Observing(center, name, _ => row.Update(), window)))
            .Traverse(static watching => watching).As());
    }

    private void DisplayChanged(bool appearance) {
        if (appearance) ignore(AppKitAppearance.Invalidate());
        _host.Iter(host => {
            _ = appearance ? host.Appeared() : host.DisplayChanged(this);
            ignore(host.Staged());
        });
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

    private static Option<KeyModifiers> Tabbed => Optional(NSApplication.SharedApplication.CurrentEvent).Bind(KeyGuardContext.Tabbed);

    public override bool AcceptsFirstResponder() => Tabbed.IsSome && _host.Exists(host => host.Enterable(this));

    public override bool BecomeFirstResponder() {
        bool became = base.BecomeFirstResponder();
        if (became) _host.Iter(host => Tabbed.Iter(shift => ignore(host.Entered(this, shift))));
        return became;
    }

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

    // --- [CLEANUP]

    private void Detached() {
        _watched.Iter(static held => held.Dispose());
        _link.Iter(static held => {
            held.Paused = true;
            held.Invalidate();
            held.Dispose();
        });
        (_watched, _link) = (None, None);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) Detached();
        base.Dispose(disposing);
    }
}
