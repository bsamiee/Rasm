using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Forms;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class InterfaceControl : Panel {
    private readonly TimeProvider _clock;
    private readonly SemaphoreSlim _turn = new(1);
    private readonly CancellationTokenSource _closing = new();
    private IDisposable? _shown;

    public Func<Key, AccessibilityProperties, IO<Control>> Native { get; init; } = static (_, _) => IO.lift<Control>(static () => new Panel());
    public OverlayHost Host { get; }

    public InterfaceControl(TimeProvider clock, Func<NSEvent, Option<NSResponder>, bool>? interceptsKey = null) {
        _clock = clock;
        (Host, Content) = OperatingSystem.IsMacOS() && Platform.Instance.IsMac ? OnAppKit(interceptsKey) : OnEto();
    }

    public IO<InterfaceSession<Unit>> Show(View view) => Show(StateSource.Held(unit), _ => view);
    public IO<InterfaceSession<TState>> Show<TState>(StateSource<TState> state, Func<TState, View> view) where TState : notnull => Show(state, Interface.Of(view));

    public IO<InterfaceSession<TState>> Show<TState>(StateSource<TState> state, Interface<TState> declared, Option<StateSource<SessionLayout>> layout = default) where TState : notnull
        => Showing(declared.Open(Host, state, _clock, layout));

    public IO<InterfaceSession<TState>> Show<TState>(Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared) where TState : notnull
        => Showing(declared.Open(Host, store, layout, _clock));

    private IO<InterfaceSession<TState>> Showing<TState>(IO<InterfaceSession<TState>> open) where TState : notnull {
        return IO.liftVAsync(async environment => {
            _ = Opening().ThrowIfFail();
            using CancellationTokenSource stopping = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, _closing.Token);
            using EnvIO scope = EnvIO.New(environment.Resources, stopping.Token, stopping, environment.SyncContext);
            await _turn.WaitAsync(stopping.Token).ConfigureAwait(false);
            try {
                return await Host.Invoke(IO.lift(Closed).Bind(_ => open.Transferring(Show,
                    static session => IO.lift(session.Dispose)))).RunAsync(scope).ConfigureAwait(false);
            } finally {
                _turn.Release();
            }
        });

        Fin<Unit> Opening() => Fault.Unless(!_closing.IsCancellationRequested, SkiaReason.Refused, nameof(InterfaceControl));

        IO<InterfaceSession<TState>> Show(InterfaceSession<TState> session)
            => Host.Invoke(IO.lift(() => Opening().Map(_ => {
                _shown = session;
                return session;
            })));
    }

    private IO<Control> Placed(Key key, Option<AccessibilityNode> node) => Native(key, node.Map(static held => held.Properties).IfNone(AccessibilityProperties.Empty));

    private (OverlayHost Host, Control Docked) OnEto() {
        EtoPaneHost host = new(_clock) { Native = Placed };
        return (host, host.Docked);
    }

    [SupportedOSPlatform("macos")]
    private (OverlayHost Host, Control Docked) OnAppKit(Func<NSEvent, Option<NSResponder>, bool>? interceptsKey) {
        return Scopes.Transfer(() => new AppKitPaneHost(_clock) {
            Native = (key, node) => Placed(key, node).Bind(Attached),
            InterceptsKey = interceptsKey ?? AppKitPaneHost.OutsideText,
            FillsWindow = _ => Parent is Window,
        }, host => IO.lift(() => (host, new NativeControlHost(host.Docked)))).Run();

        static IO<(NSView View, IO<Unit> Removed)> Attached(Control control) {
            IO<Unit> detach = IO.lift(control.DetachNative);
            return IO.lift(control.AttachNative).Transferring(_ => IO.lift(() =>
                Optional(Runtime.GetNSObject<NSView>(control.NativeHandle)).ToFin(Fault.Of(SkiaReason.Refused, control.GetType().Name))
                    .Map(view => (view, detach))), _ => detach).Uninterrupted;
        }
    }

    private void Closed() => Interlocked.Exchange(ref _shown, value: null)?.Dispose();

    private async Task ReleaseAsync() {
        await _turn.WaitAsync(CancellationToken.None).ConfigureAwait(false);
        Fin<Unit> released = await Host.Invoke(IO.lift(Closed).Ensuring(IO.lift(Host.Dispose)))
            .Ensuring(IO.lift(() => Calls.Disposed<IDisposable>([_turn, _closing]))).RunSafeAsync().ConfigureAwait(false);
        _ = HostFaults.Observed(released, nameof(ReleaseAsync), Host.Faulted);
    }

    protected override void Dispose(bool disposing) {
        if (disposing && _closing.IsCancellationRequested) return;
        if (disposing) _ = HostFaults.Observed(IO.lift(_closing.Cancel)
            .Ensuring(IO.lift(() => { Content = null; }))
            .Ensuring(IO.lift(() => ignore(ReleaseAsync()))).RunSafe(), nameof(Dispose), Host.Faulted);
        base.Dispose(disposing);
    }
}
