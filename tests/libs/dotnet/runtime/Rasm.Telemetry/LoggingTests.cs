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
    private readonly Atom<ImmutableList<Subscription>> _listeners = Atom(ImmutableList<Subscription>.Empty);

    public LogSettings CurrentValue { get; private set; } = initial;

    public LogSettings Get(string? name) => CurrentValue;

    public IDisposable OnChange(Action<LogSettings, string?> listener) {
        Subscription subscription = new(_listeners, listener);
        _listeners.Swap(listeners => listeners.Add(subscription));
        return subscription;
    }

    public Action PendingUpdate(LogSettings next) {
        CurrentValue = next;
        ImmutableList<Subscription> snapshot = _listeners.Value;
        return () => snapshot.ForEach(subscription => subscription.Listener(next, Options.DefaultName));
    }

    private sealed class Subscription(Atom<ImmutableList<Subscription>> listeners, Action<LogSettings, string?> listener) : IDisposable {
        public Action<LogSettings, string?> Listener { get; } = listener;

        public void Dispose() => listeners.Swap(active => active.Remove(this));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(OpenTelemetryGlobals))]
public sealed partial class LoggingTests(Fixtures fixtures) {

    // --- [SETTINGS_PARSING]

    [Theory]
    [InlineData("trace", LogLevel.Trace)]
    [InlineData("DEBUG", LogLevel.Debug)]
    [InlineData("Info", LogLevel.Information)]
    [InlineData("information", LogLevel.Information)]
    [InlineData("Warn", LogLevel.Warning)]
    [InlineData("warning", LogLevel.Warning)]
    [InlineData("ERROR", LogLevel.Error)]
    [InlineData("fatal", LogLevel.Critical)]
    [InlineData("Critical", LogLevel.Critical)]
    [InlineData("OFF", LogLevel.None)]
    [InlineData("none", LogLevel.None)]
    public void LogLevelAliasesMapToExpectedMinimumLevel(string alias, LogLevel expected) {
        IConfiguration config = FoldersTests.Configuration([("LOG_LEVEL", alias)]);
        LogSettings read = LogSettings.Read(config, "app", ["App.Core"]);
        Assert.Empty(read.Rejected);
        Assert.Equal(expected, read.Rules.Last(static rule => rule.CategoryName is "App.Core").LogLevel);
    }

    [Fact]
    public void InvalidLogLevelProducesExactlyOneRejectionRegardlessOfRootCount() {
        IConfiguration config = FoldersTests.Configuration([("LOG_LEVEL", "bogus")]);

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
        LogSettings numeric = LogSettings.Read(FoldersTests.Configuration([("LOG_AGE", "1")]), "app", ["App"]);
        SettingRejection rejection = Assert.Single(numeric.Rejected);
        Assert.Equal("APP_LOG_AGE", rejection.Setting);
        Assert.Equal("1", rejection.Value);
        Assert.Equal(FileArchivePeriod.Day, numeric.File.Age);

        LogSettings named = LogSettings.Read(FoldersTests.Configuration([("LOG_AGE", "hour")]), "app", ["App"]);
        Assert.Empty(named.Rejected);
        Assert.Equal(FileArchivePeriod.Hour, named.File.Age);
    }

    [Fact]
    public void LogFileRowsAndWildcardFiltersParseValidAndRejectInvalidValues() {
        IConfiguration valid = FoldersTests.Configuration([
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

        IConfiguration invalid = FoldersTests.Configuration([
            ("LOG_TARGET", "socket"),
            ("LOG_SIZE", "0"),
            ("LOG_FILES", "-2"),
            ("LOG_FILTER", "malformed, Scope=nope"),
        ]);
        LogSettings rejected = LogSettings.Read(invalid, "svc", ["Svc"]);
        Assert.Equal(5, rejected.Rejected.Count);
        Assert.Equal(
            Set(("SVC_LOG_TARGET", "socket"), ("SVC_LOG_SIZE", "0"), ("SVC_LOG_FILES", "-2"), ("SVC_LOG_FILTER", "malformed"), ("SVC_LOG_FILTER", "Scope=nope")),
            toSet(rejected.Rejected.Map(static rejection => (rejection.Setting, rejection.Value))));
        Assert.Equal(LogTarget.File, rejected.File.Target);
        Assert.Equal(8L << 20, rejected.File.Size);
        Assert.Equal(7, rejected.File.Files);
    }

    // --- [JSON_LINES_OUTPUT]

    [Fact]
    public async Task JsonLinesLoggerRecordsOtelFieldsAndAppliesReloadedFiltering() {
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

        using Activity activity = new("work");
        _ = activity.SetIdFormat(ActivityIdFormat.W3C);
        activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        await using (ServiceProvider built = services.BuildServiceProvider())
        {
            ILogger logger = built.GetRequiredService<ILoggerFactory>().CreateLogger("Probe.Work");
            _ = activity.Start();

            TraceMessage(logger);
            DebugMessage(logger);
            InfoMessage(logger, 7);
            WarnMessage(logger, new InvalidOperationException("warn-ex"));
            ErrorMessage(logger, new InvalidOperationException("err-ex"));
            CriticalMessage(logger);

            provider.Set("LOG_FILTER", "Probe.Work=error");
            config.Reload();
            InfoMessage(logger, 97);
            ErrorMessage(logger, new InvalidOperationException("after-reload"));
            activity.Stop();
        }

        string logFile = Path.Join(folder.FullName, "log", "probe.log");
        Assert.True(File.Exists(logFile));
        Seq<JsonElement> rows = toSeq((await File.ReadAllLinesAsync(logFile, TestContext.Current.CancellationToken))
            .Where(static line => !string.IsNullOrWhiteSpace(line))
            .Select(static line => JsonElement.Parse(line))).Strict();

        Assert.Equal<(string? Setting, string? Value)>(
            [("PROBE_LOG_SIZE", "not-a-size"), ("STARTUP_VAR", "bad")],
            rows.Choose(static row => row.TryGetProperty("attributes", out JsonElement attributes) && attributes.TryGetProperty("variable", out JsonElement setting)
                ? Some((Setting: setting.GetString(), Value: attributes.GetProperty("value").GetString()))
                : None).OrderBy(static rejection => rejection.Setting, StringComparer.Ordinal));

        Seq<JsonElement> probeRows = rows.Filter(static row => row.GetProperty("scope").GetString() is "Probe.Work").Strict();
        Assert.Equal<(int, string?)>(
            [(1, "TRACE"), (5, "DEBUG"), (9, "INFO"), (13, "WARN"), (17, "ERROR"), (21, "FATAL"), (17, "ERROR")],
            probeRows.Map(static row => (row.GetProperty("severity_number").GetInt32(), row.GetProperty("severity_text").GetString())));

        JsonElement info = probeRows[2];
        Assert.Equal(activity.TraceId.ToHexString(), info.GetProperty("trace_id").GetString());
        Assert.Equal(activity.SpanId.ToHexString(), info.GetProperty("span_id").GetString());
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
        Assert.Equal("after-reload", probeRows[^1].GetProperty("attributes").GetProperty("exception.message").GetString());
    }

    [Fact]
    public async Task IndependentFileWritersAppendWithoutOverwritingEachOther() {
        const string Service = "append-probe";
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        IConfiguration config = FoldersTests.Configuration([("OUTPUT_DIR", folder.FullName)]);
        Action<ILoggingBuilder> configure = builder => builder.AddJsonLines(config, Service, None, [Service]);
        using (ILoggerFactory first = LoggerFactory.Create(configure))
        using (ILoggerFactory second = LoggerFactory.Create(configure))
        {
            ILogger left = first.CreateLogger(Service);
            ILogger right = second.CreateLogger(Service);
            InfoMessage(left, 12);
            InfoMessage(right, 23);
            InfoMessage(left, 47);
        }

        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", $"{Service}.log"), TestContext.Current.CancellationToken);
        Assert.Equal([12, 23, 47], lines.Select(static line => JsonElement.Parse(line).GetProperty("attributes").GetProperty("Extra").GetInt32()));
    }

    // --- [RELOADER]

    [Fact]
    public void LogFilterReloaderNotifiesOnReloadAndIgnoresPendingReloadAfterDisposal() {
        LogSettings initial = LogSettings.Read(FoldersTests.Configuration([]), "svc", ["Svc"]);
        ReloadableSettings monitor = new(initial);
        using LogFilterReloader reloader = new(monitor);

        IChangeToken first = reloader.GetChangeToken();
        int notified = 0;
        using IDisposable callback = first.RegisterChangeCallback(_ => Interlocked.Increment(ref notified), state: null);
        Assert.False(first.HasChanged);

        monitor.PendingUpdate(initial)();
        Assert.True(first.HasChanged);
        Assert.Equal(1, Volatile.Read(ref notified));

        IChangeToken second = reloader.GetChangeToken();
        Assert.False(second.HasChanged);

        int lateNotified = 0;
        using IDisposable lateCallback = first.RegisterChangeCallback(_ => Interlocked.Increment(ref lateNotified), state: null);
        Assert.Equal(1, Volatile.Read(ref lateNotified));

        Action pending = monitor.PendingUpdate(initial);
        reloader.Dispose();
        pending();
        Assert.False(second.HasChanged);
    }

    // --- [HELPERS]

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
