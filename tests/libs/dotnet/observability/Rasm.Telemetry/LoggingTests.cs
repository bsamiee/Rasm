using System.Collections.Generic;
using System.Diagnostics;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using OpenTelemetry.Resources;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Telemetry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial class LoggingTests(Fixtures fixtures) {

    // --- [SETTINGS]

    [Theory]
    [InlineData("LOG_SIZE", "0")]
    [InlineData("LOG_SIZE", "9223372036854775808")]
    [InlineData("LOG_FILES", "-1")]
    [InlineData("LOG_AGE", "1")]
    [InlineData("LOG_LEVEL", "verbose")]
    [InlineData("LOG_TARGET", "syslog")]
    [InlineData("LOG_FILTER", "Plot.*.Frame*=debug")]
    public void AnInvalidSettingIsReportedOnceAcrossAllLoggingRoots(string key, string value) {
        using ConfigurationManager settings = new() { [key] = value };

        SettingRejection refusal = Assert.Single(LogSettings.Read(settings, "plot", ["Layout", "Render"]).Rejected);

        Assert.Equal(($"PLOT_{key}", value), (refusal.Setting, refusal.Value));
    }

    [Theory]
    [InlineData("LOG_SIZE", "1")]
    [InlineData("LOG_FILES", "1")]
    [InlineData("LOG_AGE", "month")]
    [InlineData("LOG_LEVEL", "warn")]
    [InlineData("LOG_TARGET", "stderr")]
    [InlineData("LOG_FILTER", "Plot.*=debug")]
    public void AValueAtTheEdgeOfWhatASettingAcceptsIsTakenWithoutARefusal(string key, string value) {
        using ConfigurationManager settings = new() { [key] = value };

        Assert.Empty(LogSettings.Read(settings, "plot", ["Plot"]).Rejected);
    }

    [Fact]
    public async Task LogTargetSelectsTypedDestinationWithoutAllocatingAFileWhenStderrIsChosen() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = folder.FullName, ["LOG_TARGET"] = " FILE ", ["LOG_FILES"] = "2", ["LOG_ARCHIVE_DAYS"] = "30" };

        LogDestination.File file = Assert.IsType<LogDestination.File>(LogSettings.Read(settings, "plot", ["Plot"]).Destination);
        settings["LOG_TARGET"] = "stderr";
        using ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddJsonLines(settings, "plot", ["Plot"]));
        _ = factory.CreateLogger("Plot");

        Assert.Equal((Path.Join(folder.FullName, "log", "plot.log"), 2, 30), (file.Path, file.MaxArchiveFiles, file.MaxArchiveDays));
        _ = Assert.IsType<LogDestination.StandardError>(LogSettings.Read(settings, "plot", ["Plot"]).Destination);
        Assert.Empty(folder.EnumerateFileSystemInfos());
    }

    [Fact]
    public async Task ReloadingAFaultyFilterRetainsValidRulesAndReportsOnlyNewRefusals() {
        const string Name = "plot";
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        using ConfigurationManager settings = new() {
            ["OUTPUT_DIR"] = folder.FullName,
            ["LOG_FILTER"] = "invalid, Plot.Work=off",
        };
        using (ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddJsonLines(settings, Name, static input => LogSettings.Read(input, Name, ["Plot"])))) {
            ILogger logger = factory.CreateLogger("Plot.Work");
            Saved(logger, 1);
            settings["LOG_FILTER"] = "invalid, Plot.Work=info, Plot=unknown";
            IConfigurationRoot root = settings;
            root.Reload();
            Saved(logger, 2);
        }

        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", $"{Name}.log"), TestContext.Current.CancellationToken);
        JsonElement[] attributes = [.. lines.Select(static line => JsonElement.Parse(line).GetProperty("attributes"))];
        Assert.Equal(["invalid", "Plot=unknown"],
            attributes.Where(static row => row.TryGetProperty("variable", out _)).Select(static row => row.GetProperty("value").GetString()), StringComparer.Ordinal);
        Assert.Equal(2, Assert.Single(attributes, static row => row.TryGetProperty("Frame", out _)).GetProperty("Frame").GetInt32());
    }

    // --- [RECORDS]

    [Fact]
    public async Task AnAggregateFailureRemainsOneCorrelatedRecordWithBothExceptionsAndTheStatedCause() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = folder.FullName };
        using Activity span = new("publish");
        span.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        span.Start();
        using (ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddJsonLines(settings, "plot", ["Plot"]))) {
            ILogger logger = factory.CreateLogger("Plot");
            logger.Failed(Error.Many(Error.New(409, "name taken"), Error.New(new IOException("disk full")), Error.New(new FormatException("invalid date"))));
        }

        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", "plot.log"), TestContext.Current.CancellationToken);
        JsonElement row = JsonElement.Parse(Assert.Single(lines));
        JsonElement attributes = row.GetProperty("attributes");
        Assert.Equal(17, row.GetProperty("severity_number").GetInt32());
        Assert.Equal(span.TraceId.ToHexString(), row.GetProperty("trace_id").GetString());
        Assert.Equal(span.SpanId.ToHexString(), row.GetProperty("span_id").GetString());
        Assert.Equal("01", row.GetProperty("trace_flags").GetString());
        Assert.Equal("409", attributes.GetProperty("error.type").GetString());
        Assert.Equal("name taken", attributes.GetProperty("error.message").GetString());
        string? details = attributes.GetProperty("exception.stacktrace").GetString();
        Assert.NotNull(details);
        Assert.Contains("disk full", details, StringComparison.Ordinal);
        Assert.Contains("invalid date", details, StringComparison.Ordinal);
    }

    [Fact]
    public async Task DuplicateResourceAttributesResolveLastValueWinsWithoutThrowing() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = folder.FullName, ["LOG_LEVEL"] = "debug" };
        Resource duplicated = new([
            new KeyValuePair<string, object>("service.name", "first"),
            new KeyValuePair<string, object>("service.name", "second"),
        ]);
        using Activity span = new("cancel-check");
        span.IsAllDataRequested = true;
        _ = span.Start();
        using (ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddJsonLines(settings, "plot", ["Plot"], resource: duplicated))) {
            ILogger logger = factory.CreateLogger("Plot");
            _ = logger.Failed(Errors.Cancelled);
        }

        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", "plot.log"), TestContext.Current.CancellationToken);
        JsonElement row = JsonElement.Parse(Assert.Single(lines));
        Assert.Equal("second", row.GetProperty("resource").GetProperty("service.name").GetString());
        Assert.Equal(5, row.GetProperty("severity_number").GetInt32());
        Assert.Equal(ActivityStatusCode.Unset, span.Status);
    }

    [Fact]
    public async Task ConcurrentAppendsPreserveEarlierRecordsAndEachWritersOrderExactlyOnce() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = folder.FullName, ["LOG_AGE"] = "None" };
        Action<ILoggingBuilder> configure = builder => builder.AddJsonLines(settings, "plot", ["Plot"]);
        using (ILoggerFactory previous = LoggerFactory.Create(configure)) {
            ILogger logger = previous.CreateLogger("Plot");
            Saved(logger, 0);
        }

        using (ILoggerFactory first = LoggerFactory.Create(configure))
        using (ILoggerFactory second = LoggerFactory.Create(configure)) {
            ILogger left = first.CreateLogger("Plot.Left");
            ILogger right = second.CreateLogger("Plot.Right");
            _ = await Fixtures.TogetherAsync(
                () => Task.FromResult(toSeq(Enumerable.Range(1, 64)).Iter(frame => Saved(left, frame))),
                () => Task.FromResult(toSeq(Enumerable.Range(1, 64)).Iter(frame => Saved(right, -frame))));
        }

        string[] lines = await File.ReadAllLinesAsync(Path.Join(folder.FullName, "log", "plot.log"), TestContext.Current.CancellationToken);
        int[] frames = [.. lines.Select(static line => JsonElement.Parse(line).GetProperty("attributes").GetProperty("Frame").GetInt32())];
        Assert.Equal(0, frames[0]);
        Assert.Equal(Enumerable.Range(-64, 129), frames.Order());
        Assert.Equal(Enumerable.Range(1, 64), frames.Where(static frame => frame > 0));
        Assert.Equal(Enumerable.Range(-64, 64).Reverse(), frames.Where(static frame => frame < 0));
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Saved frame {Frame}")]
    private static partial void Saved(ILogger logger, int frame);
}
