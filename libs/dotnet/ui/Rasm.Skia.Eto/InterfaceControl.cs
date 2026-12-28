using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Forms;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Traversals;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class InterfaceControl : Panel {
    private readonly TimeProvider _clock;
    private readonly Lock _sessionGate = new();
    private readonly CancellationTokenSource _stopping = new();
    private Task _opening = Task.CompletedTask;
    private Option<IDisposable> _shown;
    private volatile bool _closed;
    private bool _detached;

    public Func<Key, AccessibilityProperties, IO<Control>> Native { get; init; } = static (_, _) => IO.lift<Control>(static () => new Panel());

    public IOverlayHost Host { get; }

    public InterfaceControl(TimeProvider clock, Func<NSEvent, Option<NSResponder>, bool>? interceptsKey = null) {
        _clock = clock;
        (Host, Content) = OperatingSystem.IsMacOS() && Platform.Instance.IsMac ? OnAppKit(interceptsKey) : OnEto();
    }

    private IO<Control> Placed(Key key, Option<AccessibilityNode> node) => Native(key, node.Map(static held => held.Properties).IfNone(AccessibilityProperties.Empty));

    private (IOverlayHost Host, Control Docked) OnEto() {
        EtoPaneHost host = new(_clock) { Native = Placed };
        return (host, host.Docked);
    }

    [SupportedOSPlatform("macos")]
    private (IOverlayHost Host, Control Docked) OnAppKit(Func<NSEvent, Option<NSResponder>, bool>? interceptsKey) {
        AppKitPaneHost host = new(_clock) {
            Native = (key, node) => Placed(key, node).Bind(Attached),
            InterceptsKey = interceptsKey ?? AppKitPaneHost.OutsideText,
            FillsWindow = _ => Parent is Window,
        };
        return (host, new NativeControlHost(host.Docked));

        static IO<(NSView View, IO<Unit> Removed)> Attached(Control control)
            => IO.lift(() => {
                control.AttachNative();
                return Optional(Runtime.GetNSObject<NSView>(control.NativeHandle)).ToFin(Fault.Of(SkiaReason.Refused, control.GetType().Name))
                    .Map(view => (view, IO.lift(control.DetachNative)));
            });
    }

    // --- [SESSION]

    public IO<InterfaceSession<Unit>> Show(View view) => Show(StateSource.Held(unit), _ => view);

    public IO<InterfaceSession<TState>> Show<TState>(StateSource<TState> state, Func<TState, View> view) where TState : notnull => Show(state, Interface.Of(view));

    public IO<InterfaceSession<TState>> Show<TState>(StateSource<TState> state, Interface<TState> declared, Option<StateSource<SessionLayout>> layout = default) where TState : notnull
        => Showing(declared.Open(Host, state, _clock, layout));

    public IO<InterfaceSession<TState>> Show<TState>(Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared) where TState : notnull
        => Showing(declared.Open(Host, store, layout, _clock));

    private IO<InterfaceSession<TState>> Showing<TState>(IO<InterfaceSession<TState>> open) where TState : notnull
        => IO.liftVAsync(environment => ShowAsync(open, environment)).Bind(static result => IO.lift(result));

    private async ValueTask<Fin<InterfaceSession<TState>>> ShowAsync<TState>(IO<InterfaceSession<TState>> open, EnvIO environment) where TState : notnull {
        TaskCompletionSource turn = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task predecessor;
        lock (_sessionGate) {
            if (_closed) return Fault.Of(SkiaReason.Refused, nameof(InterfaceControl));
            (predecessor, _opening) = (_opening, turn.Task);
        }

        try {
            await predecessor.ConfigureAwait(false);
            using CancellationTokenSource stopping = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, _stopping.Token);
            using EnvIO scope = EnvIO.New(environment.Resources, stopping.Token, stopping, environment.SyncContext);
            IO<InterfaceSession<TState>> showing = IO.lift(Started).Bind(_ => open.Transferring(Adopt, Abandon));
            return await UiThread.Run(() => showing.RunSafeAsync(scope).AsTask()).ConfigureAwait(false);
        } finally {
            bool release;
            lock (_sessionGate) {
                turn.SetResult();
                release = _detached && ReferenceEquals(_opening, turn.Task);
            }

            if (release) _ = UiThread.Run(Released);
        }

        Fin<Unit> Started() => Fault.Unless(!_closed, SkiaReason.Refused, nameof(InterfaceControl)).Map(_ => Closed());

        IO<InterfaceSession<TState>> Adopt(InterfaceSession<TState> session)
            => IO.lift(() => UiThread.Run(() => Adopted(session)));

        static IO<Unit> Abandon(InterfaceSession<TState> session) => IO.lift(() => UiThread.Run(session.Dispose));

        Fin<InterfaceSession<TState>> Adopted(InterfaceSession<TState> session)
            => Fault.Unless(!_closed, SkiaReason.Refused, nameof(InterfaceControl)).Map(_ => {
                _shown = Some<IDisposable>(session);
                return session;
            });
    }

    private Unit Closed() {
        Option<IDisposable> prior = _shown;
        _shown = None;
        return prior.Iter(static held => held.Dispose());
    }

    private Unit Released() {
        try {
            return Closed();
        } finally {
            _stopping.Dispose();
            Host.Dispose();
        }
    }

    protected override void Dispose(bool disposing) {
        if (!disposing) {
            base.Dispose(disposing);
            return;
        }

        lock (_sessionGate) {
            if (_closed) return;
            _closed = true;
        }

        try {
            _stopping.Cancel();
            Content = null;
        } finally {
            bool release;
            lock (_sessionGate) {
                _detached = true;
                release = _opening.IsCompleted;
            }

            try {
                if (release) _ = Released();
            } finally {
                base.Dispose(disposing);
            }
        }
    }
}
