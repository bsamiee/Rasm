using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.EnvironmentVariables;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;
using Rasm.Telemetry;

namespace Rasm.Hosting;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class ProcessEntry {

    // --- [ENTRY]

    public static int Run(
        TimeProvider time,
        Func<(IConfigurationRoot Settings, ILoggerFactory Loggers, ActivitySource Activities), IO<int>> program,
        Seq<string> instrumentation = default,
        Action<IOpenTelemetryBuilder>? configure = null) {
        string name = AppDomain.CurrentDomain.FriendlyName;
        Assembly? entry = Assembly.GetEntryAssembly();
        using ActivitySource activities = new(name, entry?.GetName().Version?.ToString());
        using ConfigurationRoot settings = new([new EnvironmentVariablesConfigurationProvider(ProcessEnvironment.Key(Some(name), ""))]);
        using ConfigurationManager configuration = new();
        configuration.AddEnvironmentVariables().AddConfiguration(settings);
        Baggage previous = Baggage.Current;
        TextMapPropagator propagator = Propagators.DefaultTextMapPropagator;
        try {
            using OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => {
                builder.Services.AddSingleton<IConfiguration>(configuration);
                Configure(builder, configuration, settings, name, activities.Version, instrumentation, configure);
            });
            ILoggerFactory loggers = sdk.GetLoggerFactory();
            ILogger logger = loggers.CreateLogger(entry?.EntryPoint?.DeclaringType ?? typeof(ProcessEntry));
            using Terminations terminations = new Terminations(logger, [sdk.LoggerProvider], [sdk.TracerProvider], [sdk.MeterProvider], time).Started();
            using Activity? active = activities.StartActivity($"{name}.{nameof(Run)}", ActivityKind.Internal, ProcessEnvironment.Extract(None));
            return IO.lift(() => program((settings, loggers, activities))).Flatten().RunSafe().IfFail(error => {
                logger.Failed(error, name);
                return 1;
            });
        } finally {
            Baggage.Current = previous;
            Sdk.SetDefaultTextMapPropagator(propagator);
        }
    }

    extension(IHostApplicationBuilder builder) {
        public IHostApplicationBuilder AddTelemetry(Seq<string> instrumentation = default, Action<IOpenTelemetryBuilder>? configure = null) {
            string name = builder.Environment.ApplicationName;
            builder.Configuration.AddEnvironmentVariables(ProcessEnvironment.Key(Some(name), ""));
            builder.Logging.ClearProviders();
            Configure(
                builder.Services.AddOpenTelemetry().WithTracing(static tracing => tracing.AddSource("System.Net.Http", "Microsoft.AspNetCore")),
                builder.Configuration, builder.Configuration, name, Assembly.GetEntryAssembly()?.GetName().Version?.ToString(), instrumentation, configure);
            builder.Services
                .ConfigureOpenTelemetryMeterProvider(static metrics => metrics.AddMeter(
                    "System.Net.Http", "System.Net.NameResolution", "Microsoft.AspNetCore.Hosting", "Microsoft.AspNetCore.Server.Kestrel"))
                .AddHostedService(static services => new Terminations(
                    services.GetRequiredService<ILogger<Terminations>>(),
                    services.GetServices<LoggerProvider>(), services.GetServices<TracerProvider>(), services.GetServices<MeterProvider>(),
                    services.GetRequiredService<TimeProvider>()));
            return builder;
        }
    }

    // --- [SIGNALS]

    private static void Configure(
        IOpenTelemetryBuilder builder, IConfiguration configuration, IConfiguration settings,
        string name, string? version, Seq<string> instrumentation, Action<IOpenTelemetryBuilder>? configure) {
        string[] sources = [.. instrumentation.Prepend(name).Distinct(StringComparer.Ordinal)];
        Resource resource = ResourceBuilder.CreateEmpty().AddService(name, serviceVersion: version)
            .AddContainerDetector().AddHostDetector().AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector().Build();
        builder.ConfigureResource(target => target.AddAttributes(resource.Attributes))
            .WithTracing(tracing => tracing.AddSource(sources))
            .UseConfiguredExporters(configuration, Exporters.Otlp)
            .Services
            .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter(["System.Runtime", .. sources]).AddProcessInstrumentation())
            .AddLogging(logging => logging.AddJsonLines(settings, name, [name], resource, mirror: LogLevel.Warning));
        configure?.Invoke(builder);
    }

    // --- [TERMINATION]

    private sealed class Terminations(
        ILogger logger, IEnumerable<LoggerProvider> logs, IEnumerable<TracerProvider> traces, IEnumerable<MeterProvider> metrics, TimeProvider time)
        : IHostedService, IDisposable {
        private readonly Lock _gate = new();
        private bool _subscribed;

        public Terminations Started() {
            lock (_gate) {
                if (!_subscribed) {
                    AppDomain.CurrentDomain.UnhandledException += Crashed;
                    TaskScheduler.UnobservedTaskException += Faulted;
                    _subscribed = true;
                }
            }

            return this;
        }

        public void Dispose() {
            lock (_gate) {
                if (_subscribed) {
                    AppDomain.CurrentDomain.UnhandledException -= Crashed;
                    TaskScheduler.UnobservedTaskException -= Faulted;
                    _subscribed = false;
                }
            }
        }

        Task IHostedService.StartAsync(CancellationToken cancellationToken) {
            cancellationToken.ThrowIfCancellationRequested();
            _ = Started();
            return Task.CompletedTask;
        }

        Task IHostedService.StopAsync(CancellationToken cancellationToken) {
            Dispose();
            return Task.CompletedTask;
        }

        private void Crashed(object sender, UnhandledExceptionEventArgs args) {
            _ = Try.lift(() => Optional(args.ExceptionObject as Exception).Iter(exception => Unhandled(logger, exception))).Run();
            if (!args.IsTerminating)
                return;

            long started = time.GetTimestamp();
            TimeSpan budget = TimeSpan.FromSeconds(1);
            IEnumerable<Func<int, bool>> flushes = logs.Select(static provider => new Func<int, bool>(provider.ForceFlush))
                .Concat(traces.Select(static provider => new Func<int, bool>(provider.ForceFlush)))
                .Concat(metrics.Select(static provider => new Func<int, bool>(provider.ForceFlush)));
            foreach (Func<int, bool> flush in flushes) {
                TimeSpan remaining = budget - time.GetElapsedTime(started);
                if (remaining <= TimeSpan.Zero)
                    break;
                _ = Try.lift(() => flush((int)Math.Ceiling(remaining.TotalMilliseconds))).Run();
            }
        }

        private void Faulted(object? sender, UnobservedTaskExceptionEventArgs args) => ignore(Try.lift(() => Unobserved(logger, args.Exception)).Run());
    }

    // --- [RECORDS]

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unhandled exception")]
    private static partial void Unhandled(ILogger logger, Exception exception);

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unobserved task exception")]
    private static partial void Unobserved(ILogger logger, Exception exception);
}
