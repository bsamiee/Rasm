using System.Reflection;
using System.Threading.Channels;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.EnvironmentVariables;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Telemetry;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class SessionLogger : ILogger, IDisposable {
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
}

[ProviderAlias("CommandWindow")]
file sealed class CommandWindowLoggerProvider : ILoggerProvider {

    // --- [STATE]

    private readonly Channel<string> _lines = Channel.CreateBounded<string>(new BoundedChannelOptions(capacity: 256) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });
    private readonly CancellationTokenSource _stopping = new();
    private readonly Atom<(bool Cancelling, bool Cancelled, bool Ended, bool ClaimCancel, bool Release)> _lifecycle =
        Atom((Cancelling: false, Cancelled: false, Ended: false, ClaimCancel: false, Release: false));

    public CommandWindowLoggerProvider() {
        CancellationToken stopping = _stopping.Token;
        IO<Unit> pump = (from environment in IO.env
                         from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(environment.Token, stopping))
                         from drained in IO.liftVAsync(_ => Source.lift(_lines)
                             .ReduceIO(unit, static (_, line) => IO.lift(() => RhinoApp.WriteLine(line)).OnMainThread.Map(static _ => Reduced.Continue(unit)))
                             .RunAsync(linked.Token))
                         select drained).Bracket()
            | @catch(static error => error.IsCancellation, static _ => unitIO);
        _ = DrainAsync(pump);
    }

    // --- [LOGGERS]

    public ILogger CreateLogger(string categoryName) => new CommandWindowLogger(categoryName, _lines.Writer);

    // --- [RELEASE]

    public void Dispose() {
        _ = _lines.Writer.TryComplete();
        if (!_lifecycle.Swap(static prior => (Cancelling: true, prior.Cancelled, prior.Ended, ClaimCancel: !prior.Cancelling, Release: false)).ClaimCancel)
            return;

        _stopping.Cancel();
        if (_lifecycle.Swap(static prior => (prior.Cancelling, Cancelled: true, prior.Ended, ClaimCancel: false, Release: prior.Ended)).Release)
            _stopping.Dispose();
    }

    private void Complete() {
        if (_lifecycle.Swap(static prior => (prior.Cancelling, prior.Cancelled, Ended: true, ClaimCancel: false, Release: prior.Cancelled && !prior.Ended)).Release)
            _stopping.Dispose();
    }

    private async Task DrainAsync(IO<Unit> pump) {
        try {
            _ = await Session.StartAsync(pump, nameof(CommandWindowLoggerProvider)).ConfigureAwait(false);
        } finally {
            Complete();
        }
    }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Telemetry {

    // --- [BINDING]

    internal static Fin<HostSession> Open(Either<Skin, PlugIn> host, Assembly assembly, Seq<string> instrumentation, Func<HostSession, IO<Unit>> configure)
        => Session.Run(Scopes.Transfer(() => new SessionLogger(Composed(host, assembly.GetName(), instrumentation)),
                logger => Session.Open(host, assembly, logger)), nameof(Session.Open))
            .Bind(owner => owner.Run(configure(owner).Scoped(), nameof(Session.Open)).Match<Fin<HostSession>>(
                Succ: _ => owner,
                Fail: error => Session.Run(owner.Close).Match<Fin<HostSession>>(Succ: _ => error, Fail: cleanup => error + cleanup)));

    internal static IO<Unit> Realized => IO.lift(static () => Session.Logger.Bind(static logger => Conversions.Cast<SessionLogger>(logger)).Bind(static held => held.Composed)).Map(unit);

    // --- [COMPOSITION]

    private static IO<ILogger> Composed(Either<Skin, PlugIn> host, AssemblyName assembly, Seq<string> instrumentation)
        => from name in IO.lift(() => Conversions.Required(assembly.Name))
           let sources = instrumentation.Prepend(name).Distinct(StringComparer.Ordinal).ToArray()
           from node in IO.lift(() => host.Match(
               Left: static Fin<SettingsNode> (skin) => new SettingsNode(new SettingsRoot.SkinNode(skin)),
               Right: static _ => SettingsNode.Current))
           from provider in IO.lift(() => new SettingsConfigurationProvider(node))
           from seeded in provider.Refresh
           from settings in use(() => new ConfigurationRoot([
               provider,
               new EnvironmentVariablesConfigurationProvider(ProcessEnvironment.Key(Some(name), "")),
           ]))
           from configuration in use(() => new ConfigurationRoot([
               new EnvironmentVariablesConfigurationProvider(),
               new ChainedConfigurationProvider(new ChainedConfigurationSource { Configuration = settings }),
           ]))
           from reloaded in node.Saved.Within(_ => provider.Refresh >> IO.lift(settings.Reload).OnMainThread)
           from resource in IO.lift(() => ResourceBuilder.CreateEmpty().AddService(name, serviceVersion: assembly.Version?.ToString())
               .AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector().Build())
           from sdk in use(() => OpenTelemetrySdk.Create(sdk => sdk
               .ConfigureResource(target => target.AddAttributes(resource.Attributes))
               .WithTracing(tracing => tracing.AddSource(sources))
               .UseConfiguredExporters(configuration, RhinoApp.IsInternetAccessAllowed ? [Exporters.Otlp] : [])
               .Services
               .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter(sources))
               .AddSingleton<IConfiguration>(configuration)
               .AddSingleton<ILoggerProvider, CommandWindowLoggerProvider>()
               .AddLogging(builder => builder.AddJsonLines(settings, name, [name], resource))))
           select sdk.GetLoggerFactory().CreateLogger(name);
}
