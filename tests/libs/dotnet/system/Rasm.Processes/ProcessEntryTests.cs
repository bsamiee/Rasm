using System.Collections.Generic;
using System.Diagnostics;
using System.Text.Json;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using Rasm.Telemetry;
using Rasm.Testing;
using Xunit;

namespace Rasm.Processes.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProcessEntryTests(Fixtures fixtures) {
    private async Task WithOutputAsync(string variable, Func<DirectoryInfo, Task> run) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string? prior = Environment.GetEnvironmentVariable(variable);
        Baggage baggage = Baggage.Current;
        TextMapPropagator propagator = ProcessEnvironment.Propagator;
        try {
            Environment.SetEnvironmentVariable(variable, folder.FullName);
            await run(folder);
        } finally {
            Environment.SetEnvironmentVariable(variable, prior);
            Baggage.Current = baggage;
            Sdk.SetDefaultTextMapPropagator(propagator);
        }
    }

    private static async Task<JsonElement> RecordAsync(DirectoryInfo folder, string program, Predicate<JsonElement> match) {
        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", $"{program}.log"), TestContext.Current.CancellationToken);
        return Assert.Single(lines.Select(static line => JsonElement.Parse(line)), match);
    }

    private static bool IsError(JsonElement entry) => entry.GetProperty("severity_number").GetInt32() is 17;

    // --- [EXECUTION]

    [Fact]
    public Task AFailedProgramFlushesItsCauseWithTheProcessSpanBeforeReturningFailure() {
        string name = AppDomain.CurrentDomain.FriendlyName;
        return WithOutputAsync(TraceEnvironment.Key(Some(name), "OUTPUT_DIR"), async folder => {
            List<Activity> stopped = [];
            using ActivityListener listener = new() {
                ShouldListenTo = source => string.Equals(source.Name, name, StringComparison.Ordinal),
                Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
                ActivityStopped = stopped.Add,
            };
            ActivitySource.AddActivityListener(listener);
            Activity? parent = Activity.Current;
            int status = await ProcessEntry.RunAsync(TimeProvider.System, static _ => IO.fail<int>(Error.New(409, "sheet number taken")));

            Assert.Equal(1, status);
            Assert.Same(parent, Activity.Current);
            Activity failed = Assert.Single(stopped);
            Assert.Equal(ActivityStatusCode.Error, failed.Status);
            Assert.Equal("sheet number taken", failed.StatusDescription);
            Assert.Equal("409", failed.GetTagItem("error.type"));
            JsonElement row = await RecordAsync(folder, name, IsError);
            Assert.Equal(failed.SpanId.ToHexString(), row.GetProperty("span_id").GetString());
            Assert.Equal(failed.TraceId.ToHexString(), row.GetProperty("trace_id").GetString());
            Assert.Equal("sheet number taken", row.GetProperty("attributes").GetProperty("error.message").GetString());
        });
    }

    [Fact]
    public Task RunAsyncProvidesTypedContextHonorsCustomNameAndRestoresAmbientState() {
        const string Name = "custom-worker";
        return WithOutputAsync(TraceEnvironment.Key(Some(Name), "OUTPUT_DIR"), static async folder => {
            Baggage baggage = Baggage.Current;
            TextMapPropagator propagator = ProcessEnvironment.Propagator;
            Activity? parent = Activity.Current;
            int status = await ProcessEntry.RunAsync(
                TimeProvider.System,
                static context => IO.lift(() => {
                    Assert.Equal(Name, context.Name);
                    Assert.Same(TimeProvider.System, context.Time);
                    context.Logger.Failed(Error.New("handled diagnostic"));
                    return 0;
                }),
                new ProcessOptions { Name = Some(Name), CancelOnSignals = false });

            Assert.Equal(0, status);
            Assert.Same(parent, Activity.Current);
            Assert.Equal(baggage, Baggage.Current);
            Assert.Same(propagator, Propagators.DefaultTextMapPropagator);
            JsonElement row = await RecordAsync(folder, Name, IsError);
            Assert.Equal("handled diagnostic", row.GetProperty("attributes").GetProperty("error.message").GetString());
        });
    }

    [Fact]
    public Task RunAsyncCancelsThroughCallerTokenAndReturnsCancellationExitCode() {
        const string Name = "cancel-worker";
        return WithOutputAsync(TraceEnvironment.Key(Some(Name), "OUTPUT_DIR"), static async _ => {
            Activity? parent = Activity.Current;
            using CancellationTokenSource stop = new();
            await stop.CancelAsync();
            int status = await ProcessEntry.RunAsync(
                TimeProvider.System,
                static context => IO.liftAsync(environment => Task.Delay(Timeout.InfiniteTimeSpan, context.Time, environment.Token).ToUnit()).Map(static _ => 0),
                new ProcessOptions { Name = Some(Name), CancelOnSignals = false, CancellationToken = stop.Token });

            Assert.Equal(130, status);
            Assert.Same(parent, Activity.Current);
        });
    }

    [Fact]
    public void RunRejectsBlankNameAndNegativeShutdownTimeoutWithoutInvokingProgram() {
        Atom<bool> invoked = Atom(value: false);
        Func<ProcessContext, IO<int>> body = _ => invoked.SwapIO(static _ => true).Map(static _ => 0);

        Assert.Equal(1, ProcessEntry.Run(TimeProvider.System, body, new ProcessOptions { Name = Some("   "), CancelOnSignals = false }));
        Assert.Equal(1, ProcessEntry.Run(TimeProvider.System, body, new ProcessOptions {
            Telemetry = new() { ShutdownTimeout = -new TelemetryOptions().ShutdownTimeout },
            CancelOnSignals = false,
        }));
        Assert.False(invoked.Value);
    }

    // --- [TELEMETRY]

    [Fact]
    public Task TheApplicationOverrideRedirectsTheFinalHostErrorWithoutTouchingTheDefaultDirectory()
        => WithOutputAsync("PLOT_HOST_OUTPUT_DIR", static async folder => {
            string fallback = Path.Join(folder.FullName, "default");
            HostApplicationBuilder builder = Host.CreateEmptyApplicationBuilder(new HostApplicationBuilderSettings {
                ApplicationName = "plot-host",
                ContentRootPath = folder.FullName,
            });
            builder.Configuration["OUTPUT_DIR"] = fallback;
            builder.Services.AddSingleton(TimeProvider.System);
            _ = builder.AddTelemetry();
            using (IHost host = builder.Build()) {
                await host.StartAsync(TestContext.Current.CancellationToken);
                host.Services.GetRequiredService<ILoggerFactory>().CreateLogger("plot-host.work").Failed(Error.New("unavailable printer"));
                await host.StopAsync(TestContext.Current.CancellationToken);
            }

            JsonElement row = await RecordAsync(folder, "plot-host", static entry => entry.GetProperty("scope").ValueEquals("plot-host.work"));
            Assert.Equal("unavailable printer", row.GetProperty("attributes").GetProperty("error.message").GetString());
            Assert.False(Directory.Exists(fallback));
        });

    [Fact]
    public void AddTelemetryRejectsNegativeShutdownTimeout() {
        HostApplicationBuilder builder = Host.CreateEmptyApplicationBuilder(new HostApplicationBuilderSettings { ApplicationName = "budget-host" });

        _ = Assert.Throws<ArgumentOutOfRangeException>(() => builder.AddTelemetry(new TelemetryOptions { ShutdownTimeout = -new TelemetryOptions().ShutdownTimeout }));
    }
}
