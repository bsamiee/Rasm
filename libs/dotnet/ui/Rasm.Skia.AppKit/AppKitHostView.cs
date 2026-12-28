using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.AppKit.Input;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;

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
        _watched = windowed.Bind(window => Watched(window).RunSafe()
            .MapFail(error => MainThread.Recorded(nameof(Watched), error, _host.Map(static Action<Error> (host) => host.ReportFailure)).Return(error))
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
        return AppKitAppearance.Observed(Seq<(Action Update, Seq<NSString> Notifications)>(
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

    private static Option<KeyModifiers> Tabbed => Optional(NSApplication.SharedApplication.CurrentEvent).Bind(static current => current.Tabbed);

    public override bool AcceptsFirstResponder() => Tabbed.IsSome && _host.Exists(host => host.Enterable(this));

    public override bool BecomeFirstResponder() {
        bool became = base.BecomeFirstResponder();
        if (became) _host.Iter(host => Tabbed.Iter(shift => ignore(host.Entered(this, shift))));
        return became;
    }

    public override NSView? HitTest(CGPoint aPoint) {
        NSEvent? current = NSApplication.SharedApplication.CurrentEvent;
        Touches needed = current?.Needed ?? Touches.None;
        return current is { Type: NSEventType.ScrollWheel }
            ? _host.Match(Some: host => host.Scrolled(current, Tested), None: Tested)
            : Tested();

        NSView? Tested() {
            CGPoint local = _content.ConvertPointFromView(aPoint, Superview);
            return _content.Bounds.Contains(local)
                ? _content.Subviews.Reverse().OfType<AppKitPaneView>().Select(pane => pane.Hit(_content, local, needed)).FirstOrDefault(static found => found is not null)
                : null;
        }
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
