using System.Reflection;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SessionLogger : ILogger, IDisposable {
    private readonly EnvIO _scope;
    private readonly Lazy<Fin<ILogger>> _composed;

    internal SessionLogger(IO<ILogger> compose) {
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        (_scope, _composed) = (scope, new Lazy<Fin<ILogger>>(() => compose.RunSafe(scope)));
    }

    internal Fin<ILogger> Composed => _composed.Value;

    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => Composed.Match(Succ: held => held.BeginScope(state), Fail: static _ => null);

    public bool IsEnabled(LogLevel logLevel) => Composed.Exists(held => held.IsEnabled(logLevel));

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => ignore(Composed.Iter(held => held.Log(logLevel, eventId, state, exception, formatter)));

    public void Dispose() => _scope.Dispose();

    internal static Fin<HostSession> Open(Either<Skin, PlugIn> host, Assembly assembly, IO<ILogger> compose, Func<HostSession, IO<Unit>> configure)
        => Session.Run(Scopes.Transfer(() => new SessionLogger(compose), logger => Session.Open(host, assembly, logger)), nameof(Session.Open))
            .Bind(owner => owner.Run(configure(owner).Scoped(), nameof(Session.Open)).Match(
                Succ: _ => owner,
                Fail: error => owner.Shutdown().Match<Fin<HostSession>>(Succ: _ => error, Fail: cleanup => error + cleanup)));

    internal static IO<Unit> Realized
        => IO.lift(static () => Session.Logger.Bind(static logger => Conversions.Cast<SessionLogger>(logger)).Bind(static held => held.Composed)).Map(unit);
}
