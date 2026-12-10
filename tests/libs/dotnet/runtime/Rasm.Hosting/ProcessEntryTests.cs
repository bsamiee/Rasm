using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.Metrics;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using Rasm.Telemetry;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Hosting.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

[CollectionDefinition(nameof(HostingProcessGlobals), DisableParallelization = true)]
public sealed class HostingProcessGlobals;

internal sealed class ProbeHostApplicationBuilder(string applicationName) : IHostApplicationBuilder, IHostEnvironment, ILoggingBuilder, IMetricsBuilder {
    public IDictionary<object, object> Properties { get; } = new Dictionary<object, object>();
    public IConfigurationManager Configuration { get; } = new ConfigurationManager();
    public IServiceCollection Services { get; } = new ServiceCollection().AddLogging();
    public IHostEnvironment Environment => this;
    public ILoggingBuilder Logging => this;
    public IMetricsBuilder Metrics => this;

    string IHostEnvironment.EnvironmentName { get; set; } = "Development";
    string IHostEnvironment.ApplicationName { get; set; } = applicationName;
    string IHostEnvironment.ContentRootPath { get; set; } = Path.GetTempPath();
    IFileProvider IHostEnvironment.ContentRootFileProvider { get; set; } = new NullFileProvider();

    public void ConfigureContainer<TContainerBuilder>(IServiceProviderFactory<TContainerBuilder> factory, Action<TContainerBuilder>? configure = null) where TContainerBuilder : notnull { }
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
        Baggage priorBaggage = Baggage.Current;
        TextMapPropagator priorPropagator = Propagators.DefaultTextMapPropagator;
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
            Baggage.Current = priorBaggage;
            Sdk.SetDefaultTextMapPropagator(priorPropagator);
            Environment.SetEnvironmentVariable(outputKey, priorOutput);
        }
    }

    [Fact]
    public async Task SynchronousThrowFromProgramDelegateDoesNotLeakTerminationHandlers() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string prefix = ProcessEnvironment.Key(Some(AppDomain.CurrentDomain.FriendlyName), "");
        string outputKey = $"{prefix}OUTPUT_DIR";
        string? priorOutput = Environment.GetEnvironmentVariable(outputKey);
        Baggage priorBaggage = Baggage.Current;
        TextMapPropagator priorPropagator = Propagators.DefaultTextMapPropagator;
        try {
            Environment.SetEnvironmentVariable(outputKey, folder.FullName);
            WeakReference leaked = RunThrowingDelegate();
            for (int cycle = 0; cycle < 5 && leaked.IsAlive; cycle++) {
                GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
                GC.WaitForPendingFinalizers();
            }
            Assert.False(leaked.IsAlive);
        } finally {
            Baggage.Current = priorBaggage;
            Sdk.SetDefaultTextMapPropagator(priorPropagator);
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
    public async Task AddTelemetryLogsToPrefixedEnvironmentOverride() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        const string EnvKey = "PROBE_HOST_OUTPUT_DIR";
        string? priorEnv = Environment.GetEnvironmentVariable(EnvKey);
        TextMapPropagator priorPropagator = Propagators.DefaultTextMapPropagator;
        try {
            Environment.SetEnvironmentVariable(EnvKey, folder.FullName);

            ProbeHostApplicationBuilder builder = new("probe-host");
            _ = builder.Configuration.AddInMemoryCollection([new KeyValuePair<string, string?>("OUTPUT_DIR", Path.Join(folder.FullName, "default"))]);
            _ = builder.AddTelemetry();

            Assert.Equal(folder.FullName, builder.Configuration["OUTPUT_DIR"]);

            await using (ServiceProvider services = builder.Services.BuildServiceProvider()) {
                IHostedService[] hosted = [.. services.GetServices<IHostedService>()];
                foreach (IHostedService service in hosted)
                    await service.StartAsync(TestContext.Current.CancellationToken);
                try {
                    services.GetRequiredService<ILoggerFactory>().CreateLogger("probe-host.work").Failed(Error.New("hosted failure"));
                } finally {
                    foreach (IHostedService service in hosted.Reverse())
                        await service.StopAsync(CancellationToken.None);
                }
            }

            string content = await File.ReadAllTextAsync(Path.Join(folder.FullName, "log", "probe-host.log"), TestContext.Current.CancellationToken);
            Assert.Contains("hosted failure", content, StringComparison.Ordinal);
            Assert.False(Directory.Exists(Path.Join(folder.FullName, "default")));
        } finally {
            Sdk.SetDefaultTextMapPropagator(priorPropagator);
            Environment.SetEnvironmentVariable(EnvKey, priorEnv);
        }
    }
}
