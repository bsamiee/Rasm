using System.Reflection;
using System.Threading.Channels;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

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
