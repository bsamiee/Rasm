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
    private Seq<AppKitPaneView> _front;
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

    internal void Stack(Seq<AppKitPaneView> panes) {
        Seq<NSView> views = panes.Bind(static pane => pane.Glass.Add(pane)).Strict();
        if (!_content.Subviews.SequenceEqual(views)) _content.Subviews = [.. views];
        _front = panes.Rev().Strict();
        _merged.Spacing = panes.Map(static pane => pane.Spacing).Max(0f);
    }

    // --- [PACING]

    internal bool CanTick => _link.IsSome && Phase != StagePhase.Hidden;

    internal void Scheduled(bool running) => _link.Iter(link => link.Paused = !running || Phase == StagePhase.Hidden);

    [Export(nameof(Ticked) + ":")]
    public void Ticked(CADisplayLink link) => _host.Filter(_ => _link == Some(link)).Iter(host => host.Ticked(this, link.TargetTimestamp));

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Detached();
        _watched = Optional(Window).Map(window => Seq<(Action Update, Seq<NSString> Notifications)>(
                (Appeared, [NSWindow.DidChangeScreenNotification, NSWindow.DidChangeScreenProfileNotification, NSWindow.DidChangeBackingPropertiesNotification]),
                (Moved, [NSWindow.DidBecomeKeyNotification, NSWindow.DidResignKeyNotification,
                    NSWindow.DidMiniaturizeNotification, NSWindow.DidDeminiaturizeNotification, NSWindow.DidEndLiveResizeNotification, s_occluded]))
            .Bind(row => row.Notifications.Map(name => (Name: name, row.Update)))
            .Traverse(row => AppKitAppearance.Observing(row.Name, _ => row.Update(), window)).As()
            .Bind(_ => use(() => GetDisplayLink(this, new Selector(nameof(Ticked) + ":")), static link => {
                using (link) link.Invalidate();
            })).Map(link => {
                link.Paused = true;
                link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common);
                return _link = link;
            }).Retained.Run());
        Appeared();
    }

    private void Moved() => _host.Iter(static host => ignore(host.Moved()));

    private void Appeared() => _host.Iter(host => {
        _ = host.Appeared(this);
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
            ? _front.Choose(pane => Optional(pane.Hit(_content, local, needed))).Head.ValueUnsafe()
            : null;
    }

    public override bool PerformKeyEquivalent(NSEvent theEvent) => _host.Exists(host => host.Struck(theEvent, this)) || base.PerformKeyEquivalent(theEvent);

    // --- [CLEANUP]

    private void Detached() {
        Option<IDisposable> watched = _watched;
        (_watched, _link) = (None, None);
        watched.Iter(static held => held.Dispose());
    }

    protected override void Dispose(bool disposing) {
        try {
            if (!disposing) return;
            _front = [];
            _ = Seq(IO.lift(Detached), IO.lift(() => { _merged.ContentView = null; }), IO.lift(_content.Dispose), IO.lift(_merged.Dispose)).RunEvery().Run();
        } finally {
            base.Dispose(disposing);
        }
    }
}
