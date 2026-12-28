using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Traversals;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitHostView : NSView {
    private static readonly NSString s_occluded = new("NSWindowDidChangeOcclusionStateNotification");

    private readonly Option<AppKitPaneHost> _host;
    private readonly NSView _content = new();
    private readonly NSGlassEffectContainerView _merged = new() { AutoresizingMask = NSViewResizingMask.WidthSizable | NSViewResizingMask.HeightSizable };
    private Option<CADisplayLink> _link;
    private Option<IDisposable> _watched;

    internal AppKitHostView(AppKitPaneHost host) : base(CGRect.Empty) {
        _host = host;
        _merged.ContentView = _content;
        AddSubview(_merged);
    }

    internal AppKitHostView(NativeHandle handle) : base(handle) { }

    internal StagePhase Phase
        => (IsHiddenOrHasHiddenAncestor, Window) switch {
            (true, _) or (false, null or { IsMiniaturized: true }) => StagePhase.Hidden,
            (false, { OcclusionState: var state }) when !state.HasFlag(NSWindowOcclusionState.Visible) => StagePhase.Hidden,
            (false, { IsKeyWindow: true }) when NSApplication.SharedApplication.Active => StagePhase.Active,
            _ => StagePhase.Inactive,
        };

    public override bool IsFlipped => true;

    internal Unit Stack(Seq<AppKitPaneView> panes) {
        Seq<NSView> views = panes.Bind(static pane => pane.Glass.Add(pane)).Strict();
        if (!_content.Subviews.SequenceEqual(views)) _content.Subviews = [.. views];
        return ignore(_merged.Spacing = panes.Map(static pane => pane.Spacing).Max(0f));
    }

    // --- [FRAMES]

    internal bool CanTick => _link.IsSome && Phase != StagePhase.Hidden;

    internal void Scheduled(bool running) => _link.Iter(link => link.Paused = !running || Phase == StagePhase.Hidden);

    [Export(nameof(Ticked) + ":")]
    public void Ticked(CADisplayLink link) => _host.Iter(host => host.Ticked(this, link.TargetTimestamp));

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Detached();
        Option<NSWindow> windowed = Optional(Window);
        _watched = windowed.Map(window => Seq<(Action Update, Seq<NSString> Notifications)>(
                (Appeared, [NSWindow.DidChangeScreenNotification, NSWindow.DidChangeScreenProfileNotification, NSWindow.DidChangeBackingPropertiesNotification]),
                (Moved, [NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification,
                    NSWindow.DidMiniaturizeNotification, NSWindow.DidDeminiaturizeNotification, NSWindow.DidEndLiveResizeNotification, s_occluded]))
            .Bind(row => row.Notifications.Map(name => AppKitAppearance.Observing(name, _ => row.Update(), window)))
            .Traverse(static watching => watching).As().Retained.Run());
        _link = windowed.Map(_ => {
            CADisplayLink link = GetDisplayLink(this, new Selector(nameof(Ticked) + ":"));
            link.Paused = true;
            link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
            return link;
        });
        Appeared();
    }

    private void Moved() => _host.Iter(static host => ignore(host.Moved()));

    private void Appeared() => _host.Iter(static host => {
        _ = host.Appeared();
        _ = host.Moved();
    });

    // --- [ACTIVITY]

    public override void SetFrameSize(CGSize newSize) {
        bool changed = Frame.Size != newSize;
        base.SetFrameSize(newSize);
        if (changed) _host.Iter(host => {
            if (ReferenceEquals(host.Docked, this)) _ = host.Moved();
        });
    }

    public override void ViewDidHide() {
        base.ViewDidHide();
        Scheduled(running: false);
        Moved();
    }

    public override void ViewDidUnhide() {
        base.ViewDidUnhide();
        Moved();
    }

    public override void ViewDidChangeEffectiveAppearance() {
        base.ViewDidChangeEffectiveAppearance();
        Appeared();
    }

    // --- [INPUT]

    private static Option<KeyModifiers> Tabbed => Optional(NSApplication.SharedApplication.CurrentEvent).Bind(static current => current.Tabbed);

    public override bool AcceptsFirstResponder() => Tabbed.IsSome && _host.Exists(host => host.Enterable(this));

    public override bool BecomeFirstResponder() {
        bool became = base.BecomeFirstResponder();
        if (became) _host.Iter(host => Tabbed.Iter(shift => host.Entered(this, shift)));
        return became;
    }

    public override NSView? HitTest(CGPoint aPoint) {
        Touches needed = NSApplication.SharedApplication.CurrentEvent?.Needed ?? Touches.None;
        CGPoint local = _content.ConvertPointFromView(aPoint, Superview);
        return _content.Bounds.Contains(local)
            ? _content.Subviews.Reverse().OfType<AppKitPaneView>().Select(pane => pane.Hit(_content, local, needed)).FirstOrDefault(static found => found is not null)
            : null;
    }

    public override bool PerformKeyEquivalent(NSEvent theEvent) => _host.Exists(host => host.Struck(theEvent, this)) || base.PerformKeyEquivalent(theEvent);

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
