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
    private async Task WithOutputAsync(string program, Func<DirectoryInfo, Task> run, params (string Key, string Value)[] context) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        (string Key, string Value)[] settings = [("OUTPUT_DIR", folder.FullName), .. context];
        string Variable(string key) => TraceEnvironment.Key(Some(program), key);
        (string Key, string? Value)[] prior = [.. settings.Select(pair => (pair.Key, Environment.GetEnvironmentVariable(Variable(pair.Key))))];
        Baggage baggage = Baggage.Current;
        TextMapPropagator propagator = ProcessEnvironment.Propagator;
        try {
            foreach ((string key, string value) in settings)
                Environment.SetEnvironmentVariable(Variable(key), value);
            await run(folder);
        } finally {
            foreach ((string key, string? value) in prior)
                Environment.SetEnvironmentVariable(Variable(key), value);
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
        return WithOutputAsync(name, async folder => {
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
        ActivityTraceId trace = ActivityTraceId.CreateRandom();
        return WithOutputAsync(Name, async folder => {
            Baggage baggage = Baggage.Current;
            TextMapPropagator propagator = ProcessEnvironment.Propagator;
            Activity? parent = Activity.Current;
            int status = await ProcessEntry.RunAsync(
                TimeProvider.System,
                static context => IO.lift(() => {
                    Assert.Equal(Name, context.Name);
                    Assert.Same(TimeProvider.System, context.Time);
                    Assert.Equal("studio", Baggage.Current.GetBaggage("tenant"));
                    context.Logger.Failed(Error.New("handled diagnostic"));
                    return 0;
                }),
                new ProcessOptions { Name = Some(Name), CancelOnSignals = false });

            Assert.Equal(0, status);
            Assert.Same(parent, Activity.Current);
            Assert.Equal(baggage, Baggage.Current);
            Assert.Same(propagator, Propagators.DefaultTextMapPropagator);
            JsonElement row = await RecordAsync(folder, Name, IsError);
            Assert.Equal(trace.ToHexString(), row.GetProperty("trace_id").GetString());
            Assert.Equal("handled diagnostic", row.GetProperty("attributes").GetProperty("error.message").GetString());
        }, ("TRACEPARENT", $"00-{trace}-{ActivitySpanId.CreateRandom()}-01"), ("BAGGAGE", "tenant=studio"), ("OTEL_PROPAGATORS", "tracecontext,baggage"));
    }

    [Fact]
    public Task RunAsyncCancelsThroughCallerTokenAndReturnsCancellationExitCode() {
        const string Name = "cancel-worker";
        return WithOutputAsync(Name, static async _ => {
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
        => WithOutputAsync("plot-host", static async folder => {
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
