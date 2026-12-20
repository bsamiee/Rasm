using System.Reflection;
using Microsoft.VisualStudio.Threading;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SessionRegistration(Option<Either<Skin, PlugIn>> host, Assembly assembly, Fin<Guid> product) {
    private closed record Lifecycle {
        internal sealed record Opening(bool Cancelled) : Lifecycle;
        internal sealed record Live(HostSession Owner) : Lifecycle;
        internal sealed record Closing(Lazy<JoinableTask<Fin<Unit>>> Completion) : Lifecycle;
        internal sealed record Closed : Lifecycle;
    }

    private static readonly Lifecycle s_closed = new Lifecycle.Closed();
    private Lifecycle _state = new Lifecycle.Opening(Cancelled: false);
    private int _enqueuing;
    private readonly AsyncManualResetEvent _drained = new(initialState: true);

    internal bool IsSkin => host.Exists(static registered => registered.IsLeft);

    internal (bool Unbound, bool Skin) Priority => (host.IsNone, IsSkin);

    internal Assembly Assembly { get; } = assembly;

    internal Fin<Guid> Product { get; } = product;

    internal bool IsLive => _state is Lifecycle.Live;

    internal bool IsClosingOrOpening => _state is Lifecycle.Opening or Lifecycle.Closing;

    internal HostSession? LiveSession => (_state as Lifecycle.Live)?.Owner;

    internal bool TryPublish(HostSession session)
        => (_state = _state switch {
            Lifecycle.Opening { Cancelled: false } => new Lifecycle.Live(session),
            Lifecycle.Opening => s_closed,
            Lifecycle.Live or Lifecycle.Closing or Lifecycle.Closed => _state,
        }) is Lifecycle.Live { Owner: var published } && ReferenceEquals(published, session);

    internal bool AbortOpening() {
        bool opening = _state is Lifecycle.Opening;
        _state = opening ? s_closed : _state;
        return opening;
    }

    internal Option<Lazy<JoinableTask<Fin<Unit>>>> BeginClosing(Func<SessionRegistration, HostSession, JoinableTask<Fin<Unit>>> start) {
        _state = _state switch {
            Lifecycle.Opening { Cancelled: false } => new Lifecycle.Opening(Cancelled: true),
            Lifecycle.Live { Owner: var owner } => new Lifecycle.Closing(new(() => start(this, owner))),
            Lifecycle.Opening or Lifecycle.Closing or Lifecycle.Closed => _state,
        };
        return Optional((_state as Lifecycle.Closing)?.Completion);
    }

    internal void MarkClosed() => _state = s_closed;

    internal Option<HostSession> BeginStart()
        => Optional(LiveSession).Map(owner => {
            _enqueuing++;
            _drained.Reset();
            return owner;
        });

    internal void EndStart() {
        _enqueuing--;
        Conversions.Present(_enqueuing is 0, _drained).Iter(static signal => signal.Set());
    }

    internal Task WaitForEnqueuingAsync() => _drained.WaitAsync(CancellationToken.None);
}
