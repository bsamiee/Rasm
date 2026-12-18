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

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Hosting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProcessEntryTests(Fixtures fixtures) {

    // --- [PROCESS]

    [Fact]
    public async Task AFailedProgramFlushesItsCauseWithTheProcessSpanBeforeReturningFailure() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string name = AppDomain.CurrentDomain.FriendlyName;
        string variable = ProcessEnvironment.Key(Some(name), "OUTPUT_DIR");
        string? prior = Environment.GetEnvironmentVariable(variable);
        Baggage baggage = Baggage.Current;
        TextMapPropagator propagator = Propagators.DefaultTextMapPropagator;
        List<Activity> stopped = [];
        using ActivityListener listener = new() {
            ShouldListenTo = source => string.Equals(source.Name, name, StringComparison.Ordinal),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
            ActivityStopped = stopped.Add,
        };
        ActivitySource.AddActivityListener(listener);
        Activity? parent = Activity.Current;
        try {
            Environment.SetEnvironmentVariable(variable, folder.FullName);
            int status = ProcessEntry.Run(TimeProvider.System, static _ => IO.fail<int>(Error.New(409, "sheet number taken")));

            Assert.Equal(1, status);
            Assert.Same(parent, Activity.Current);
            Activity failed = Assert.Single(stopped);
            string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", $"{name}.log"), TestContext.Current.CancellationToken);
            JsonElement row = Assert.Single(lines.Select(static line => JsonElement.Parse(line)), static entry => entry.GetProperty("severity_number").GetInt32() is 17);
            Assert.Equal(failed.SpanId.ToHexString(), row.GetProperty("span_id").GetString());
            Assert.Equal("sheet number taken", row.GetProperty("attributes").GetProperty("error.message").GetString());
        } finally {
            Environment.SetEnvironmentVariable(variable, prior);
            Baggage.Current = baggage;
            Sdk.SetDefaultTextMapPropagator(propagator);
        }
    }

    // --- [HOST]

    [Fact]
    public async Task TheApplicationOverrideRedirectsTheFinalHostErrorWithoutTouchingTheDefaultDirectory() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        const string Variable = "PLOT_HOST_OUTPUT_DIR";
        string? prior = Environment.GetEnvironmentVariable(Variable);
        string fallback = Path.Join(folder.FullName, "default");
        TextMapPropagator propagator = Propagators.DefaultTextMapPropagator;
        try {
            Environment.SetEnvironmentVariable(Variable, folder.FullName);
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

            string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", "plot-host.log"), TestContext.Current.CancellationToken);
            JsonElement row = Assert.Single(lines.Select(static line => JsonElement.Parse(line)), static entry => entry.GetProperty("scope").ValueEquals("plot-host.work"));
            Assert.Equal("unavailable printer", row.GetProperty("attributes").GetProperty("error.message").GetString());
            Assert.False(Directory.Exists(fallback));
        } finally {
            Environment.SetEnvironmentVariable(Variable, prior);
            Sdk.SetDefaultTextMapPropagator(propagator);
        }
    }
}
