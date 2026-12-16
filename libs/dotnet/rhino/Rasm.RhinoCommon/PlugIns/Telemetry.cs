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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Telemetry {

    // --- [BINDING]

    public static IO<Unit> Bind(Either<Skin, PlugIn> host, Assembly assembly, Seq<string> instrumentation)
        => IO.lift(() => new SessionLogger(() => Composed(host, assembly, instrumentation))).Bind(logger => Session.Bind(host, assembly, logger));

    internal static IO<Unit> Realized
        => IO.lift(static () => Session.Logger.Bind(static logger => Conversions.Cast<SessionLogger>(logger)).Bind(static held => held.Composed)).Map(static _ => unit);

    // --- [COMPOSITION]

    private static IO<ILogger> Composed(Either<Skin, PlugIn> host, Assembly assembly, Seq<string> instrumentation)
        => from name in IO.lift(() => Conversions.Required(assembly.GetName().Name))
           let version = Optional(assembly.GetName().Version).Map(static held => held.ToString())
           from node in IO.lift(() => host.Match(
               Left: static Fin<SettingsNode> (skin) => new SettingsNode(new SettingsRoot.SkinNode(skin)),
               Right: static plugIn => Conversions.Identified(plugIn.GetType().Assembly).Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)))))
           from settings in use(() => new ConfigurationRoot([
               new SettingsConfigurationProvider(node),
               new EnvironmentVariablesConfigurationProvider(ProcessEnvironment.Key(Some(name), "")),
           ]))
           from configuration in use(() => new ConfigurationRoot([
               new EnvironmentVariablesConfigurationProvider(),
               new ChainedConfigurationProvider(new ChainedConfigurationSource { Configuration = settings }),
           ]))
           from reloaded in node.Saved.Within(_ => IO.lift(settings.Reload).OnMainThread)
           from sdk in use(() => OpenTelemetrySdk.Create(sdk => sdk
               .WithTracing(tracing => tracing.AddSource([name, .. instrumentation]))
               .UseConfiguredExporters(configuration, RhinoApp.IsInternetAccessAllowed ? SignalExporter.Known : [], resource => resource
                   .AddService(name, serviceVersion: version.ValueUnsafe())
                   .AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector())
               .Services
               .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter([name, .. instrumentation]))
               .AddSingleton<IConfiguration>(configuration)
               .AddLogging(builder => builder.AddProvider(new CommandWindowLoggerProvider()).AddJsonLines(settings, name, version, [name]))))
           select sdk.GetLoggerFactory().CreateLogger(name);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SessionLogger : ILogger, IDisposable {
    private readonly EnvIO _scope;
    private readonly Lazy<Fin<ILogger>> _composed;

    internal SessionLogger(Func<IO<ILogger>> compose) {
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        (_scope, _composed) = (scope, new Lazy<Fin<ILogger>>(() => Try.lift(() => compose().Run(scope)).Run()));
    }

    internal Fin<ILogger> Composed => _composed.Value;

    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => Composed.Match(Succ: held => held.BeginScope(state), Fail: static _ => null);

    public bool IsEnabled(LogLevel logLevel) => Composed.Exists(held => held.IsEnabled(logLevel));

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => ignore(Composed.Iter(held => held.Log(logLevel, eventId, state, exception, formatter)));

    public void Dispose() => _scope.Dispose();
}

[ProviderAlias("CommandWindow")]
internal sealed class CommandWindowLoggerProvider : ILoggerProvider {

    // --- [STATE]

    private readonly Channel<string> _lines = Channel.CreateBounded<string>(new BoundedChannelOptions(capacity: 256) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });

    public CommandWindowLoggerProvider()
        => ignore(Source.lift(_lines)
            .ReduceIO(unit, static (_, line) => IO.lift(() => RhinoApp.WriteLine(line)).OnMainThread.Map(static _ => Reduced.Continue(unit)))
            .RunAsync(CancellationToken.None)
            .AsTask());

    // --- [LOGGERS]

    public ILogger CreateLogger(string categoryName) => new CommandWindowLogger(categoryName, _lines.Writer);

    // --- [RELEASE]

    public void Dispose() => ignore(_lines.Writer.TryComplete());
}

internal sealed class CommandWindowLogger(string category, ChannelWriter<string> lines) : ILogger {
    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel) => logLevel is >= LogLevel.Warning and not LogLevel.None;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => ignore(IsEnabled(logLevel)
            && lines.TryWrite(exception is null ? $"{category}: {formatter(state, exception)}" : $"{category}: {formatter(state, exception)}: {exception.Message}"));
}
