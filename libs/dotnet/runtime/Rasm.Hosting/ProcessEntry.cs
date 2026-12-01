using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging.Abstractions;
using NLog.Extensions.Logging;
using NLog.Targets;
using OpenTelemetry;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;
using Rasm.Telemetry;
using static NLog.SetupBuilderExtensions;
using static NLog.SetupLoadConfigurationExtensions;

namespace Rasm.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ProcessServices(string Name, IConfigurationRoot Settings, ILoggerFactory Loggers, ActivitySource Activities);

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class ProcessEntry {

    // --- [BOUNDS]

    private const int ExportMilliseconds = 1000;

    // --- [HOST_SOURCES]

    private static readonly Seq<string> HostSources = ["System.Net.Http", "Microsoft.AspNetCore"];
    private static readonly Seq<string> HostMeters = ["System.Net.Http", "System.Net.NameResolution", "Microsoft.AspNetCore.Hosting", "Microsoft.AspNetCore.Server.Kestrel"];

    // --- [ENTRY]

    public static int Run(Func<ProcessServices, IO<int>> program) {
        string name = AppDomain.CurrentDomain.FriendlyName;
        IConfigurationRoot settings = new ConfigurationBuilder().AddEnvironmentVariables(ProcessEnvironment.Key(Some(name), "")).Build();
        IConfigurationRoot configuration = new ConfigurationBuilder().AddEnvironmentVariables().AddConfiguration(settings).Build();
        using ActivitySource activities = new(name, Version);
        using OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(sdk => Exported(sdk, configuration, name, [], [])
            .AddSingleton<IConfiguration>(configuration)
            .AddLogging(logging => Logged(logging, settings, name)));
        ILoggerFactory loggers = sdk.GetLoggerFactory();
        ILogger logger = loggers.CreateLogger(Assembly.GetEntryAssembly()?.EntryPoint?.DeclaringType ?? typeof(ProcessEntry));
        Terminations terminations = new(logger, [sdk.LoggerProvider], [sdk.TracerProvider], [sdk.MeterProvider]);
        terminations.Start();
        int code;
        using (activities.StartActivity($"{name}.{nameof(Run)}", ActivityKind.Internal, ProcessEnvironment.Extract(None)))
            code = program(new ProcessServices(name, settings, loggers, activities)).RunSafe().IfFail(error => {
                logger.Failed(error, name);
                return 1;
            });
        terminations.Stop();
        return code;
    }

    extension(IHostApplicationBuilder builder) {
        public IHostApplicationBuilder AddTelemetry() {
            string name = builder.Environment.ApplicationName;
            builder.Configuration.AddEnvironmentVariables(ProcessEnvironment.Key(Some(name), ""));
            Logged(builder.Logging.ClearProviders(), builder.Configuration, name);
            Exported(builder.Services.AddOpenTelemetry(), builder.Configuration, name, HostSources, HostMeters).AddHostedService(static services => new Terminations(
                services.GetRequiredService<ILogger<Terminations>>(), services.GetServices<LoggerProvider>(), services.GetServices<TracerProvider>(), services.GetServices<MeterProvider>()));
            return builder;
        }
    }

    // --- [PARTS]

    private static string? Version => Assembly.GetEntryAssembly()?.GetName().Version?.ToString();

    private static IServiceCollection Exported(IOpenTelemetryBuilder sdk, IConfiguration configuration, string name, Seq<string> sources, Seq<string> meters) =>
        sdk.WithTracing(tracing => tracing.AddSource([name, .. sources]))
            .UseConfiguredExporters(
                configuration,
                SignalExporter.Known.Map(static exporter => exporter with {
                    Traces = exporter.Traces.Map(static traces => new Action<TracerProviderBuilder>(
                        tracing => traces(tracing.ConfigureServices(static services => services.AddLogging(static logging => logging.AddTraceBasedSampler()))))),
                }),
                resource => (bool.TryParse(configuration["DOTNET_RUNNING_IN_CONTAINER"], out bool contained) && contained ? resource.AddContainerDetector() : resource)
                    .AddService(name, serviceVersion: Version)
                    .AddHostDetector().AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector())
            .Services
            .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter(["System.Runtime", .. meters]).AddProcessInstrumentation());

    private static void Logged(ILoggingBuilder logging, IConfiguration settings, string name) {
        logging.AddJsonLines(settings, name, Optional(Version), [name]);
        if (settings.GetSection("RandomProbabilisticSampler").Exists()) logging.AddRandomProbabilisticSampler(settings);
        logging.Services.AddSingleton<ILoggerProvider>(_ =>
            LogSettings.Read(settings, name, [name]).File.Target == LogTarget.Stderr
                ? NullLoggerProvider.Instance
                : new NLogLoggerProvider(
                    new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, IncludeScopes = false, ShutdownOnDispose = true },
                    new NLog.LogFactory { AutoShutdown = false }.Setup().LoadConfiguration(static terminal => terminal.ForLogger().FilterMinLevel(NLog.LogLevel.Warn)
                        .WriteTo(new ConsoleTarget { StdErr = true, Layout = "${message}${onexception:inner=\\: ${exception:format=Message}}" })).LogFactory));
    }

    // --- [TERMINATION]

    private sealed class Terminations(ILogger logger, IEnumerable<LoggerProvider> logs, IEnumerable<TracerProvider> traces, IEnumerable<MeterProvider> metrics) : IHostedService {
        public void Start() {
            AppDomain.CurrentDomain.UnhandledException += Crashed;
            TaskScheduler.UnobservedTaskException += Faulted;
        }

        public void Stop() {
            AppDomain.CurrentDomain.UnhandledException -= Crashed;
            TaskScheduler.UnobservedTaskException -= Faulted;
            Shutdown();
        }

        Task IHostedService.StartAsync(CancellationToken cancellationToken) {
            Start();
            return Task.CompletedTask;
        }

        Task IHostedService.StopAsync(CancellationToken cancellationToken) {
            Stop();
            return Task.CompletedTask;
        }

        private void Shutdown() =>
            Parallel.Invoke([
                .. logs.Select(static provider => new Action(() => provider.Shutdown(ExportMilliseconds))),
                .. traces.Select(static provider => new Action(() => provider.Shutdown(ExportMilliseconds))),
                .. metrics.Select(static provider => new Action(() => provider.Shutdown(ExportMilliseconds))),
            ]);

        private void Crashed(object sender, UnhandledExceptionEventArgs args) {
            if (args.ExceptionObject is Exception exception) Unhandled(logger, exception);
            Shutdown();
        }

        private void Faulted(object? sender, UnobservedTaskExceptionEventArgs args) => Unobserved(logger, args.Exception);
    }

    // --- [RECORDS]

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unhandled exception")]
    private static partial void Unhandled(ILogger logger, Exception exception);

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unobserved task exception")]
    private static partial void Unobserved(ILogger logger, Exception exception);
}
