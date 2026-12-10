using System.Collections.Generic;
using System.Diagnostics;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.Memory;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Primitives;
using NLog.Targets;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Telemetry.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class ReloadableSettings(LogSettings initial) : IOptionsMonitor<LogSettings> {
    private readonly List<Action<LogSettings, string?>> _listeners = [];

    public LogSettings CurrentValue { get; private set; } = initial;

    public LogSettings Get(string? name) => CurrentValue;

    public IDisposable OnChange(Action<LogSettings, string?> listener) {
        lock (_listeners) _listeners.Add(listener);
        return new Subscription(_listeners, listener);
    }

    public void Update(LogSettings next) {
        CurrentValue = next;
        Action<LogSettings, string?>[] snapshot;
        lock (_listeners) snapshot = [.. _listeners];
        foreach (Action<LogSettings, string?> listener in snapshot) listener(next, Options.DefaultName);
    }

    private sealed class Subscription(List<Action<LogSettings, string?>> listeners, Action<LogSettings, string?> listener) : IDisposable {
        public void Dispose() {
            lock (listeners) _ = listeners.Remove(listener);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial class LoggingTests(Fixtures fixtures) {

    // --- [SETTINGS_PARSING]

    [Theory]
    [InlineData("trace", LogLevel.Trace)]
    [InlineData("debug", LogLevel.Debug)]
    [InlineData("info", LogLevel.Information)]
    [InlineData("information", LogLevel.Information)]
    [InlineData("warn", LogLevel.Warning)]
    [InlineData("warning", LogLevel.Warning)]
    [InlineData("error", LogLevel.Error)]
    [InlineData("fatal", LogLevel.Critical)]
    [InlineData("critical", LogLevel.Critical)]
    [InlineData("off", LogLevel.None)]
    [InlineData("none", LogLevel.None)]
    public void LogLevelAliasesMapToExpectedMinimumLevel(string alias, LogLevel expected) {
        IConfiguration config = BuildConfig([("LOG_LEVEL", alias)]);
        LogSettings read = LogSettings.Read(config, "app", ["App.Core"]);
        Assert.Empty(read.Rejected);
        Assert.Contains(read.Rules, rule => rule.CategoryName is "App.Core" && rule.LogLevel == expected);
    }

    [Fact]
    public void InvalidLogLevelProducesExactlyOneRejectionRegardlessOfRootCount() {
        IConfiguration config = BuildConfig([("LOG_LEVEL", "bogus")]);

        LogSettings emptyRoots = LogSettings.Read(config, "my-app", []);
        SettingRejection singleFromEmpty = Assert.Single(emptyRoots.Rejected);
        Assert.Equal("MY_APP_LOG_LEVEL", singleFromEmpty.Setting);
        Assert.Equal("bogus", singleFromEmpty.Value);

        LogSettings multiRoots = LogSettings.Read(config, "my-app", ["A", "B", "C"]);
        SettingRejection singleFromMulti = Assert.Single(multiRoots.Rejected);
        Assert.Equal("MY_APP_LOG_LEVEL", singleFromMulti.Setting);
        Assert.Equal("bogus", singleFromMulti.Value);
    }

    [Fact]
    public void LogAgeRejectsNumericEnumValuesAndAcceptsNamedPeriods() {
        LogSettings numeric = LogSettings.Read(BuildConfig([("LOG_AGE", "1")]), "app", ["App"]);
        SettingRejection rejection = Assert.Single(numeric.Rejected);
        Assert.Equal("APP_LOG_AGE", rejection.Setting);
        Assert.Equal("1", rejection.Value);
        Assert.Equal(FileArchivePeriod.Day, numeric.File.Age);

        LogSettings named = LogSettings.Read(BuildConfig([("LOG_AGE", "hour")]), "app", ["App"]);
        Assert.Empty(named.Rejected);
        Assert.Equal(FileArchivePeriod.Hour, named.File.Age);
    }

    [Fact]
    public void LogFileRowsAndWildcardFiltersParseValidAndRejectInvalidValues() {
        IConfiguration valid = BuildConfig([
            ("LOG_TARGET", "stderr"),
            ("LOG_SIZE", "4096"),
            ("LOG_FILES", "3"),
            ("LOG_FILTER", "=debug, My.Ns=warn"),
        ]);
        LogSettings parsed = LogSettings.Read(valid, "svc", ["Svc"]);
        Assert.Empty(parsed.Rejected);
        Assert.Equal(LogTarget.Stderr, parsed.File.Target);
        Assert.Equal(4096L, parsed.File.Size);
        Assert.Equal(3, parsed.File.Files);
        Assert.Contains(parsed.Rules, static rule => rule.CategoryName is "" && rule.LogLevel is LogLevel.Debug);
        Assert.Contains(parsed.Rules, static rule => rule.CategoryName is "My.Ns" && rule.LogLevel is LogLevel.Warning);

        IConfiguration invalid = BuildConfig([
            ("LOG_TARGET", "socket"),
            ("LOG_SIZE", "0"),
            ("LOG_FILES", "-2"),
            ("LOG_FILTER", "malformed, Scope=nope"),
        ]);
        LogSettings rejected = LogSettings.Read(invalid, "svc", ["Svc"]);
        Assert.Equal(5, rejected.Rejected.Count);
        Assert.Equal(LogFile.Default(parsed.File.Directory).Target, rejected.File.Target);
        Assert.Equal(8L << 20, rejected.File.Size);
        Assert.Equal(7, rejected.File.Files);
    }

    // --- [JSON_LINES_OUTPUT]

    [Fact]
    public async Task JsonLinesLoggerWritesOtelSchemaSeveritiesTraceContextStackTraceAndDeduplicatesRejections() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        IConfigurationRoot config = new ConfigurationBuilder()
            .Add(new MemoryConfigurationSource {
                InitialData = new Dictionary<string, string?>(StringComparer.Ordinal) {
                    ["OUTPUT_DIR"] = folder.FullName,
                    ["LOG_LEVEL"] = "trace",
                    ["LOG_SIZE"] = "not-a-size",
                },
            })
            .Build();
        MemoryConfigurationProvider provider = Assert.IsType<MemoryConfigurationProvider>(Assert.Single(config.Providers));

        ServiceCollection services = new();
        services.AddSingleton(new SettingRejection("STARTUP_VAR", "bad", "good"));
        services.AddLogging(logging => logging.ClearProviders().AddJsonLines(config, "probe", Some("1.2.3"), ["Probe"]));

        string traceHex;
        string spanHex;
        await using (ServiceProvider built = services.BuildServiceProvider()) {
            ILogger logger = built.GetRequiredService<ILoggerFactory>().CreateLogger("Probe.Work");
            using Activity activity = new("work");
            _ = activity.SetIdFormat(ActivityIdFormat.W3C);
            activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            _ = activity.Start();
            traceHex = activity.TraceId.ToHexString();
            spanHex = activity.SpanId.ToHexString();

            TraceMessage(logger);
            DebugMessage(logger);
            InfoMessage(logger, 7);
            WarnMessage(logger, new InvalidOperationException("warn-ex"));
            ErrorMessage(logger, new InvalidOperationException("err-ex"));
            CriticalMessage(logger);

            provider.Set("LOG_FILES", "5");
            config.Reload();
            activity.Stop();
        }

        string logFile = Path.Join(folder.FullName, "log", "probe.log");
        Assert.True(File.Exists(logFile));
        Seq<JsonElement> rows = toSeq((await File.ReadAllLinesAsync(logFile, TestContext.Current.CancellationToken))
            .Where(static line => !string.IsNullOrWhiteSpace(line))
            .Select(static line => JsonElement.Parse(line))).Strict();

        Seq<JsonElement> rejectionRows = rows.Filter(static row => row.GetProperty("body").GetString() is { } body && body.Contains("Setting refused", StringComparison.Ordinal)).Strict();
        Assert.Equal(2, rejectionRows.Count);

        Seq<JsonElement> probeRows = rows.Filter(static row => row.GetProperty("scope").GetString() is "Probe.Work").Strict();
        Assert.Equal<(int, string?)>(
            [(1, "TRACE"), (5, "DEBUG"), (9, "INFO"), (13, "WARN"), (17, "ERROR"), (21, "FATAL")],
            probeRows.Map(static row => (row.GetProperty("severity_number").GetInt32(), row.GetProperty("severity_text").GetString())));

        JsonElement info = probeRows[2];
        Assert.Equal(traceHex, info.GetProperty("trace_id").GetString());
        Assert.Equal(spanHex, info.GetProperty("span_id").GetString());
        Assert.Equal("01", info.GetProperty("trace_flags").GetString());
        Assert.Equal(7, info.GetProperty("attributes").GetProperty("Extra").GetInt32());
        Assert.Equal("probe", info.GetProperty("resource").GetProperty("service.name").GetString());
        Assert.Equal("1.2.3", info.GetProperty("resource").GetProperty("service.version").GetString());

        JsonElement warn = probeRows[3];
        Assert.Equal("warn-ex", warn.GetProperty("attributes").GetProperty("exception.message").GetString());
        Assert.False(warn.GetProperty("attributes").TryGetProperty("exception.stacktrace", out _));

        JsonElement error = probeRows[4];
        string? stacktrace = error.GetProperty("attributes").GetProperty("exception.stacktrace").GetString();
        Assert.NotNull(stacktrace);
        Assert.Contains("err-ex", stacktrace, StringComparison.Ordinal);
    }

    // --- [RELOADER]

    [Fact]
    public async Task LogFilterReloaderNotifiesOnReloadAndSurvivesConcurrentReloadAndDispose() {
        LogSettings initial = LogSettings.Read(BuildConfig([]), "svc", ["Svc"]);
        ReloadableSettings monitor = new(initial);
        using LogFilterReloader reloader = new(monitor);

        IChangeToken first = reloader.GetChangeToken();
        int notified = 0;
        using IDisposable callback = first.RegisterChangeCallback(_ => Interlocked.Increment(ref notified), state: null);
        Assert.False(first.HasChanged);

        monitor.Update(initial);
        Assert.True(first.HasChanged);
        Assert.Equal(1, Volatile.Read(ref notified));

        IChangeToken second = reloader.GetChangeToken();
        Assert.False(second.HasChanged);

        int lateNotified = 0;
        using IDisposable lateCallback = first.RegisterChangeCallback(_ => Interlocked.Increment(ref lateNotified), state: null);
        Assert.Equal(1, Volatile.Read(ref lateNotified));

        await Parallel.ForEachAsync(Enumerable.Range(0, 64), TestContext.Current.CancellationToken, async (_, cancellationToken) => {
            ReloadableSettings localMonitor = new(initial);
            LogFilterReloader localReloader = new(localMonitor);
            using ManualResetEventSlim gate = new(initialState: false);
            Task updater = Task.Run(() => {
                gate.Wait(cancellationToken);
                for (int i = 0; i < 64; i++) localMonitor.Update(initial);
            }, cancellationToken);
            Task reader = Task.Run(() => {
                gate.Wait(cancellationToken);
                for (int i = 0; i < 64; i++) {
                    IChangeToken token = localReloader.GetChangeToken();
                    using IDisposable reg = token.RegisterChangeCallback(static _ => { }, state: null);
                }
            }, cancellationToken);
            Task disposer = Task.Run(() => {
                gate.Wait(cancellationToken);
                localReloader.Dispose();
            }, cancellationToken);
            gate.Set();
            await Task.WhenAll(updater, reader, disposer).ConfigureAwait(false);
        });
    }

    // --- [HELPERS]

    private static IConfiguration BuildConfig(Seq<(string Key, string? Value)> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values.Map(static pair => new KeyValuePair<string, string?>(pair.Key, pair.Value))).Build();

    [LoggerMessage(Level = LogLevel.Trace, Message = "t")]
    private static partial void TraceMessage(ILogger logger);

    [LoggerMessage(Level = LogLevel.Debug, Message = "d")]
    private static partial void DebugMessage(ILogger logger);

    [LoggerMessage(Level = LogLevel.Information, Message = "i {Extra}")]
    private static partial void InfoMessage(ILogger logger, int extra);

    [LoggerMessage(Level = LogLevel.Warning, Message = "w")]
    private static partial void WarnMessage(ILogger logger, Exception exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "e")]
    private static partial void ErrorMessage(ILogger logger, Exception exception);

    [LoggerMessage(Level = LogLevel.Critical, Message = "c")]
    private static partial void CriticalMessage(ILogger logger);
}
