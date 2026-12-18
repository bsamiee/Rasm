using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ProcessContext(
    string Name,
    IConfigurationRoot Settings,
    ILoggerFactory Loggers,
    ILogger Logger,
    ActivitySource Activities,
    TimeProvider Time,
    Option<TextMapPropagator> Propagator = default);

public sealed record TelemetryOptions {
    public Seq<string> Instrumentation { get; init; }
    public NodaTime.Duration CrashFlushBudget { get; init; } = NodaTime.Duration.FromSeconds(1);
    public Action<IOpenTelemetryBuilder>? Configure { get; init; }
}

public sealed record ProcessOptions {
    public Option<string> Name { get; init; }
    public bool CancelOnSignals { get; init; } = true;
    public CancellationToken CancellationToken { get; init; }
    public TelemetryOptions Telemetry { get; init; } = new();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class ProcessEntry {

    // --- [ENTRY]

    public static int Run(TimeProvider time, Func<ProcessContext, IO<int>> program, ProcessOptions? options = null)
        => IO.liftVAsync(() => RunAsync(time, program, options)).Run();

    public static ValueTask<int> RunAsync(TimeProvider time, Func<ProcessContext, IO<int>> program, ProcessOptions? options = null) {
        ProcessOptions selected = options ?? new();
        return ValidatedName(selected).Match<ValueTask<int>>(
            Succ: name => IO.liftVAsync(() => RunLifetimeAsync(time, program, selected, name)).Try().runFin.As()
                .Map(outcome => outcome.IfFail(ReportStartup)).RunAsync(CancellationToken.None),
            Fail: static error => ValueTask.FromResult(ReportStartup(error)));
    }

    private static async ValueTask<int> RunLifetimeAsync(TimeProvider time, Func<ProcessContext, IO<int>> program, ProcessOptions options, string name) {
        using Interruptions interrupts = new(options);
        using PosixSignalRegistration? interrupt = interrupts.Listen(PosixSignal.SIGINT);
        using PosixSignalRegistration? quit = interrupts.Listen(PosixSignal.SIGQUIT);
        using PosixSignalRegistration? terminate = interrupts.Listen(PosixSignal.SIGTERM);
        Assembly? entry = Assembly.GetEntryAssembly();
        using ActivitySource activities = new(name, entry?.GetName().Version?.ToString());
        using ConfigurationRoot settings = new([new EnvironmentVariablesConfigurationProvider(ProcessEnvironment.Key(Some(name), ""))]);
        using ConfigurationManager configuration = new();
        configuration.AddEnvironmentVariables().AddConfiguration(settings);
        ExportPlan exporters = Exporters.Plan(configuration, Exporters.OtlpExporter);
        using OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => {
            builder.Services.AddSingleton<IConfiguration>(configuration);
            Configure(builder, settings, name, activities.Version, options.Telemetry, exporters);
        });
        ILoggerFactory loggers = sdk.GetLoggerFactory();
        ILogger logger = loggers.CreateLogger(entry?.EntryPoint?.DeclaringType ?? typeof(ProcessEntry));
        using Terminations terminations = new(logger, [sdk.LoggerProvider.ForceFlush, sdk.TracerProvider.ForceFlush, sdk.MeterProvider.ForceFlush], time, options.Telemetry.CrashFlushBudget);
        terminations.Start();
        ProcessContext context = new(name, settings, loggers, logger, activities, time, exporters.Propagator);
        return await IO.liftVAsync(() => ProcessEnvironment.Inherited(None, parent => IO.liftVAsync(async environment => {
            using Activity? active = activities.StartActivity($"{name}.{nameof(Run)}", ActivityKind.Internal, parent.IfNone(default(ActivityContext)));
            using EnvIO reporting = EnvIO.New(environment.Resources, CancellationToken.None, environment.Source, environment.SyncContext);
            return await IO.liftVAsync(() => program(context).RunAsync(environment)).Try().runFin.As()
                .Map(result => result.IfFail(error => error.IsCancellation ? interrupts.ExitCode : Report(error, context, active)))
                .RunAsync(reporting).ConfigureAwait(false);
        }), propagator: context.Propagator).RunAsync(interrupts.Token)).Try().runFin.As()
            .Map(result => result.IfFail(error => error.IsCancellation ? interrupts.ExitCode : ReportStartup(error)))
            .RunAsync(CancellationToken.None).ConfigureAwait(false);
    }

    private static int ReportStartup(Error error) {
        Console.Error.WriteLine(error.Messages());
        return 1;
    }

    private static Fin<string> ValidatedName(ProcessOptions options) {
        string name = options.Name.IfNone(static () => AppDomain.CurrentDomain.FriendlyName);
        return from named in guard<Error>(!string.IsNullOrWhiteSpace(name), static () => new HostingReason.Invalid(nameof(ProcessOptions.Name), "must not be blank")).ToFin()
               from budget in guard<Error>(
                   options.Telemetry.CrashFlushBudget >= NodaTime.Duration.Zero,
                   static () => new HostingReason.Invalid(nameof(TelemetryOptions.CrashFlushBudget), "must be non-negative")).ToFin()
               select name.Trim();
    }

    private static int Report(Error error, ProcessContext context, Activity? activity) {
        activity?.SetStatus(ActivityStatusCode.Error, error.Message);
        context.Logger.Failed(error, context.Name);
        return 1;
    }

    extension(IHostApplicationBuilder builder) {
        public IHostApplicationBuilder AddTelemetry(TelemetryOptions? options = null) {
            TelemetryOptions selected = options ?? new();
            ArgumentOutOfRangeException.ThrowIfLessThan(selected.CrashFlushBudget, NodaTime.Duration.Zero, nameof(options));
            string name = builder.Environment.ApplicationName;
            builder.Configuration.AddEnvironmentVariables(ProcessEnvironment.Key(Some(name), ""));
            builder.Logging.ClearProviders();
            Configure(
                builder.Services.AddOpenTelemetry().WithTracing(static tracing => tracing.AddSource("System.Net.Http", "Microsoft.AspNetCore")),
                builder.Configuration, name, Assembly.GetEntryAssembly()?.GetName().Version?.ToString(), selected, Exporters.Plan(builder.Configuration, Exporters.OtlpExporter));
            builder.Services
                .ConfigureOpenTelemetryMeterProvider(static metrics => metrics.AddMeter(
                    "System.Net.Http", "System.Net.NameResolution", "Microsoft.AspNetCore.Hosting", "Microsoft.AspNetCore.Server.Kestrel"))
                .AddHostedService(services => new Terminations(
                    services.GetRequiredService<ILogger<Terminations>>(),
                    Flushes(services.GetServices<LoggerProvider>(), services.GetServices<TracerProvider>(), services.GetServices<MeterProvider>()),
                    services.GetRequiredService<TimeProvider>(),
                    selected.CrashFlushBudget));
            return builder;
        }
    }

    // --- [SIGNALS]

    private static void Configure(
        IOpenTelemetryBuilder builder, IConfiguration settings, string name, string? version, TelemetryOptions options, ExportPlan exporters) {
        string[] sources = [.. options.Instrumentation.Prepend(name).Distinct(StringComparer.Ordinal)];
        Resource resource = ResourceBuilder.CreateEmpty()
            .AddTelemetrySdk()
            .AddService(name, serviceVersion: version)
            .AddContainerDetector()
            .AddHostDetector()
            .AddOperatingSystemDetector()
            .AddProcessDetector()
            .AddProcessRuntimeDetector()
            .AddEnvironmentVariableDetector()
            .Build();
        builder.ConfigureResource(target => target.AddAttributes(resource.Attributes))
            .WithTracing(tracing => tracing.AddSource(sources))
            .Apply(exporters)
            .Services
            .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter(["System.Runtime", .. sources]).AddProcessInstrumentation())
            .AddLogging(logging => logging.AddJsonLines(settings, name, [name], resource, mirror: LogLevel.Warning));
        options.Configure?.Invoke(builder);
    }

    private static Seq<Func<int, bool>> Flushes(IEnumerable<LoggerProvider> logs, IEnumerable<TracerProvider> traces, IEnumerable<MeterProvider> metrics)
        => [
            .. logs.Select(static provider => new Func<int, bool>(provider.ForceFlush)),
            .. traces.Select(static provider => new Func<int, bool>(provider.ForceFlush)),
            .. metrics.Select(static provider => new Func<int, bool>(provider.ForceFlush)),
        ];

    // --- [INTERRUPTIONS]

    private sealed class Interruptions(ProcessOptions options) : IDisposable {
        private const int Interrupted = 130;
        private readonly CancellationTokenSource? _source = options.CancelOnSignals ? CancellationTokenSource.CreateLinkedTokenSource(options.CancellationToken) : null;
        private int _status;

        internal CancellationToken Token => _source?.Token ?? options.CancellationToken;

        internal int ExitCode => Volatile.Read(ref _status) switch { 0 => Interrupted, var status => status };

        internal PosixSignalRegistration? Listen(PosixSignal signal)
            => _source is { } source ? PosixSignalRegistration.Create(signal, context => Received(source, context)) : null;

        public void Dispose() => _source?.Dispose();

        private void Received(CancellationTokenSource source, PosixSignalContext context) {
            int status = context.Signal switch {
                PosixSignal.SIGINT => Interrupted,
                PosixSignal.SIGQUIT => 131,
                PosixSignal.SIGTERM => 143,
                _ => Interrupted,
            };
            bool first = Interlocked.CompareExchange(ref _status, status, comparand: 0) is 0;
            context.Cancel |= first;
            ignore(when(first, IO.lift(() => ignore(Try.lift(source.Cancel).Run()))).As().RunSafe());
        }
    }

    // --- [TERMINATION]

    private sealed class Terminations(ILogger logger, Seq<Func<int, bool>> flushes, TimeProvider time, NodaTime.Duration flushBudget) : IHostedService, IDisposable {
        private readonly Lock _subscriptions = new();

        internal void Start() {
            lock (_subscriptions) {
                Unsubscribe();
                AppDomain.CurrentDomain.UnhandledException += Crashed;
                TaskScheduler.UnobservedTaskException += Faulted;
            }
        }

        public void Dispose() {
            lock (_subscriptions)
                Unsubscribe();
        }

        Task IHostedService.StartAsync(CancellationToken cancellationToken) {
            cancellationToken.ThrowIfCancellationRequested();
            Start();
            return Task.CompletedTask;
        }

        Task IHostedService.StopAsync(CancellationToken cancellationToken) {
            Dispose();
            return Task.CompletedTask;
        }

        private void Unsubscribe() {
            AppDomain.CurrentDomain.UnhandledException -= Crashed;
            TaskScheduler.UnobservedTaskException -= Faulted;
        }

        private void Crashed(object sender, UnhandledExceptionEventArgs args)
            => ignore((
                (args.ExceptionObject switch {
                    Exception exception => IO.lift(() => Unhandled(logger, exception)),
                    { } value => IO.lift(() => UnhandledObject(logger, string.Create(CultureInfo.InvariantCulture, $"{value}"))),
                    null => unitIO,
                } | @catch(static error => !error.Is(Errors.Cancelled), static _ => unitIO))
                >> when(args.IsTerminating, IO.lift(() => {
                    long started = time.GetTimestamp();
                    _ = flushes.FoldWhile(
                        flushBudget,
                        (remaining, flush) => {
                            _ = Try.lift(() => flush(int.CreateSaturating(double.Ceiling(remaining.TotalMilliseconds)))).Run();
                            return flushBudget - time.GetElapsedTime(started).ToDuration();
                        },
                        static pair => pair.State > NodaTime.Duration.Zero);
                })).As()).RunSafe());

        private void Faulted(object? sender, UnobservedTaskExceptionEventArgs args) => ignore(Try.lift(() => Unobserved(logger, args.Exception)).Run());
    }

    // --- [RECORDS]

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unhandled exception")]
    private static partial void Unhandled(ILogger logger, Exception exception);

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unhandled exception object: {Value}")]
    private static partial void UnhandledObject(ILogger logger, string value);

    [LoggerMessage(Level = LogLevel.Critical, Message = "Unobserved task exception")]
    private static partial void Unobserved(ILogger logger, Exception exception);
}
