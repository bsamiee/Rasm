using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.Metrics;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Rasm.Telemetry;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Hosting.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

[CollectionDefinition(nameof(HostingProcessGlobals), DisableParallelization = true)]
public sealed class HostingProcessGlobals;

internal sealed class FakeHostApplicationBuilder(string appName) : IHostApplicationBuilder {
    public IDictionary<object, object> Properties { get; } = new Dictionary<object, object>();
    public IConfigurationManager Configuration { get; } = new ConfigurationManager();
    public IHostEnvironment Environment { get; } = new FakeHostEnvironment(appName);
    public ILoggingBuilder Logging { get; } = new FakeLoggingBuilder();
    public IMetricsBuilder Metrics { get; } = new FakeMetricsBuilder();
    public IServiceCollection Services { get; } = new ServiceCollection();

    public FakeHostApplicationBuilder() : this("probe-host") {
        _ = Services.AddLogging();
        Logging = new FakeLoggingBuilder(Services);
        Metrics = new FakeMetricsBuilder(Services);
    }

    public void ConfigureContainer<TContainerBuilder>(IServiceProviderFactory<TContainerBuilder> factory, Action<TContainerBuilder>? configure = null) where TContainerBuilder : notnull { }

    private sealed class FakeHostEnvironment(string name) : IHostEnvironment {
        private string _environmentName = "Development";
        private string _applicationName = name;
        private string _contentRootPath = Path.GetTempPath();
        private IFileProvider _contentRootFileProvider = new NullFileProvider();

        string IHostEnvironment.EnvironmentName { get => _environmentName; set => _environmentName = value; }
        string IHostEnvironment.ApplicationName { get => _applicationName; set => _applicationName = value; }
        string IHostEnvironment.ContentRootPath { get => _contentRootPath; set => _contentRootPath = value; }
        IFileProvider IHostEnvironment.ContentRootFileProvider { get => _contentRootFileProvider; set => _contentRootFileProvider = value; }
    }

    private sealed class FakeLoggingBuilder(IServiceCollection? services = null) : ILoggingBuilder {
        public IServiceCollection Services { get; } = services ?? new ServiceCollection();
    }

    private sealed class FakeMetricsBuilder(IServiceCollection? services = null) : IMetricsBuilder {
        public IServiceCollection Services { get; } = services ?? new ServiceCollection();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(HostingProcessGlobals))]
public sealed class ProcessEntryTests(Fixtures fixtures) {

    // --- [RUN]

    [Fact]
    public async Task RunReturnsProgramCodeOpensRootActivityAndMapsIoFailureToExitCodeOne() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string prefix = ProcessEnvironment.Key(Some(AppDomain.CurrentDomain.FriendlyName), "");
        string outputKey = $"{prefix}OUTPUT_DIR";
        string? priorOutput = Environment.GetEnvironmentVariable(outputKey);
        try {
            Environment.SetEnvironmentVariable(outputKey, folder.FullName);

            Activity? observed = null;
            string observedName = "";
            using ActivityListener listener = new() {
                ShouldListenTo = static source => string.Equals(source.Name, AppDomain.CurrentDomain.FriendlyName, StringComparison.Ordinal),
                Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
            };
            ActivitySource.AddActivityListener(listener);

            int ok = ProcessEntry.Run(services => IO.lift(() => {
                observed = Activity.Current;
                observedName = services.Name;
                return 0;
            }));
            Assert.Equal(0, ok);
            Assert.Equal(AppDomain.CurrentDomain.FriendlyName, observedName);
            Assert.NotNull(observed);
            Assert.Equal($"{AppDomain.CurrentDomain.FriendlyName}.Run", observed.OperationName);

            int custom = ProcessEntry.Run(static _ => IO.pure(7));
            Assert.Equal(7, custom);

            int failed = ProcessEntry.Run(static _ => IO.fail<int>(Error.New("expected refusal")));
            Assert.Equal(1, failed);

            string logPath = Path.Join(folder.FullName, "log", $"{AppDomain.CurrentDomain.FriendlyName}.log");
            Assert.True(File.Exists(logPath));
            string content = await File.ReadAllTextAsync(logPath, TestContext.Current.CancellationToken);
            Assert.Contains("expected refusal", content, StringComparison.Ordinal);
        } finally {
            Environment.SetEnvironmentVariable(outputKey, priorOutput);
        }
    }

    [Fact]
    public async Task SynchronousThrowFromProgramDelegateDoesNotLeakTerminationHandlers() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string prefix = ProcessEnvironment.Key(Some(AppDomain.CurrentDomain.FriendlyName), "");
        string outputKey = $"{prefix}OUTPUT_DIR";
        string? priorOutput = Environment.GetEnvironmentVariable(outputKey);
        try {
            Environment.SetEnvironmentVariable(outputKey, folder.FullName);
            WeakReference leaked = RunThrowingDelegate();
            for (int cycle = 0; cycle < 5 && leaked.IsAlive; cycle++) {
                GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
                GC.WaitForPendingFinalizers();
            }
            Assert.False(leaked.IsAlive);
        } finally {
            Environment.SetEnvironmentVariable(outputKey, priorOutput);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static WeakReference RunThrowingDelegate() {
        WeakReference? held = null;
        InvalidOperationException thrown = Assert.Throws<InvalidOperationException>(() => ProcessEntry.Run(services => {
            held = new WeakReference(services.Settings);
            throw new InvalidOperationException("sync-boom");
        }));
        Assert.Equal("sync-boom", thrown.Message);
        Assert.NotNull(held);
        return held;
    }

    // --- [ADD_TELEMETRY]

    [Fact]
    public async Task AddTelemetryWiresJsonLinesTerminationsSamplerAndPrefixedEnvOverrides() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        const string EnvKey = "PROBE_HOST_OUTPUT_DIR";
        const string ContainerKey = "DOTNET_RUNNING_IN_CONTAINER";
        string? priorEnv = Environment.GetEnvironmentVariable(EnvKey);
        string? priorContainer = Environment.GetEnvironmentVariable(ContainerKey);
        try {
            Environment.SetEnvironmentVariable(EnvKey, folder.FullName);
            Environment.SetEnvironmentVariable(ContainerKey, "true");

            FakeHostApplicationBuilder builder = new();
            _ = builder.Configuration.AddInMemoryCollection([
                new KeyValuePair<string, string?>("RandomProbabilisticSampler:Probability", "1.0"),
            ]);
            _ = builder.AddTelemetry();

            Assert.Equal(folder.FullName, builder.Configuration["OUTPUT_DIR"]);

            await using ServiceProvider services = builder.Services.BuildServiceProvider();
            Assert.Contains(services.GetServices<ILoggerProvider>(), static p => p is JsonLinesLoggerProvider);
            IHostedService terminations = Assert.Single(services.GetServices<IHostedService>(), static s => s.GetType().Name is "Terminations");
            await terminations.StartAsync(TestContext.Current.CancellationToken);
            await terminations.StopAsync(TestContext.Current.CancellationToken);

            Assert.NotNull(services.GetService<TracerProvider>());
            Assert.Null(services.GetService<MeterProvider>());
            Assert.Null(services.GetService<LoggerProvider>());
        } finally {
            Environment.SetEnvironmentVariable(EnvKey, priorEnv);
            Environment.SetEnvironmentVariable(ContainerKey, priorContainer);
        }
    }
}
