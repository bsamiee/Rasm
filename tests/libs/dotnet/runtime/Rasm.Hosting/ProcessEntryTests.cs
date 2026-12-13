using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.DependencyInjection;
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

            TaskCompletionSource<(string Name, Activity? Span)> observed = new(TaskCreationOptions.RunContinuationsAsynchronously);
            using ActivityListener listener = new() {
                ShouldListenTo = static source => string.Equals(source.Name, AppDomain.CurrentDomain.FriendlyName, StringComparison.Ordinal),
                Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
            };
            ActivitySource.AddActivityListener(listener);

            int ok = ProcessEntry.Run(services => IO.lift(() => {
                observed.SetResult((services.Name, Activity.Current));
                return 0;
            }));
            Assert.Equal(0, ok);
            (string observedName, Activity? span) = await observed.Task.WaitAsync(TestContext.Current.CancellationToken);
            Assert.Equal(AppDomain.CurrentDomain.FriendlyName, observedName);
            Assert.NotNull(span);
            Assert.Equal($"{AppDomain.CurrentDomain.FriendlyName}.Run", span.OperationName);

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
            WeakReference leaked = await RunThrowingDelegateAsync().WaitAsync(TestContext.Current.CancellationToken);
            toSeq(Enumerable.Range(0, 5)).TakeWhile(_ => leaked.IsAlive).Iter(static _ => {
                GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
                GC.WaitForPendingFinalizers();
            });

            Assert.False(leaked.IsAlive);
        } finally {
            Baggage.Current = priorBaggage;
            Sdk.SetDefaultTextMapPropagator(priorPropagator);
            Environment.SetEnvironmentVariable(outputKey, priorOutput);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Task<WeakReference> RunThrowingDelegateAsync() {
        TaskCompletionSource<WeakReference> held = new(TaskCreationOptions.RunContinuationsAsynchronously);
        InvalidOperationException thrown = Assert.Throws<InvalidOperationException>(() => ProcessEntry.Run(services => {
            held.SetResult(new WeakReference(services.Settings));
            throw new InvalidOperationException("sync-boom");
        }));
        Assert.Equal("sync-boom", thrown.Message);
        return held.Task;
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

            HostApplicationBuilder builder = Host.CreateEmptyApplicationBuilder(new HostApplicationBuilderSettings {
                ApplicationName = "probe-host",
                ContentRootPath = folder.FullName,
            });
            builder.Configuration["OUTPUT_DIR"] = Path.Join(folder.FullName, "default");
            _ = builder.AddTelemetry();

            Assert.Equal(folder.FullName, builder.Configuration["OUTPUT_DIR"]);

            using (IHost host = builder.Build()) {
                try {
                    await host.StartAsync(TestContext.Current.CancellationToken);
                    host.Services.GetRequiredService<ILoggerFactory>().CreateLogger("probe-host.work").Failed(Error.New("hosted failure"));
                } finally {
                    await host.StopAsync(CancellationToken.None);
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
