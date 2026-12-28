using System.ComponentModel;
using System.Reflection;
using System.Threading.Channels;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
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

    [Description("Goes to a log file. Rhino's command line shows warnings and errors alone")]
    internal static Unit Told(HostSession owner, string text)
        => fun(() => owner.Logger.Log(LogLevel.Information, default, text, exception: null, static (said, _) => said))();

    internal static IO<Unit> Realized
        => IO.lift(static () => Session.Logger.Bind(static logger => Conversions.Cast<SessionLogger>(logger)).Bind(static held => held.Composed)).Map(unit);
}

[ProviderAlias("CommandWindow")]
public sealed class CommandWindowLoggerProvider : ILoggerProvider {
    private readonly Channel<string> _lines = Channel.CreateBounded<string>(new BoundedChannelOptions(capacity: 256) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });
    private readonly Atom<bool> _closed = Atom(value: false);

    public CommandWindowLoggerProvider() {
        IO<Unit> pump = IO.env.Bind(environment => IO.liftVAsync(_ => Source.lift(_lines)
                .ReduceIO(unit, (_, line) => _closed.Value
                    ? Reduced.DoneIO(unit)
                    : IO.lift(() => RhinoApp.WriteLine(line)).OnMainThread.Map(static _ => Reduced.Continue(unit)))
                .RunAsync(environment.Token)))
            | @catch(static error => error.IsCancellation, static _ => unitIO);
        _ = Session.StartAsync(pump, nameof(CommandWindowLoggerProvider));
    }

    public ILogger CreateLogger(string categoryName) => new CommandWindowLogger(categoryName, _lines.Writer);

    public void Dispose() {
        _ = _closed.Swap(static _ => true);
        _ = _lines.Writer.TryComplete();
    }

    public static IO<ILogger> Logger(Assembly assembly)
        => from name in IO.lift(() => Conversions.Required(assembly.GetName().Name))
           from provider in use(static () => new CommandWindowLoggerProvider())
           select provider.CreateLogger(name);
}

file sealed class CommandWindowLogger(string category, ChannelWriter<string> lines) : ILogger {
    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel) => logLevel is >= LogLevel.Warning and not LogLevel.None;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => ignore(IsEnabled(logLevel)
            && lines.TryWrite(ErrorDiagnostics.Stated(state, exception).IfNone(() => exception switch {
                null => $"{category}: {formatter(state, exception)}",
                { Message: var message } => $"{category}: {formatter(state, exception)}: {message}",
            })));
}
