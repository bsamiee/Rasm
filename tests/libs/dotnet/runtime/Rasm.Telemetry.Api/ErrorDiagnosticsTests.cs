using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Telemetry.Api.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DiagnosticReason(string Message) : IFaultReason {
    public static readonly DiagnosticReason Broken = new("broken");
}

internal sealed record LogEntry(LogLevel Level, string Message, Exception? Exception);

internal sealed class RecordingLogger : ILogger {
    private readonly List<LogEntry> _entries = [];

    public Seq<LogEntry> Entries => toSeq(_entries);

    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel) => true;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => _entries.Add(new LogEntry(logLevel, formatter(state, exception), exception));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ErrorDiagnosticsTests {

    // --- [CAUSES]

    [Fact]
    public void IsCancellationMatchesOnlySingleCancelledError() {
        Assert.True(Errors.Cancelled.IsCancellation);
        Assert.False(Errors.TimedOut.IsCancellation);
        Assert.False(Error.Many(Errors.Cancelled, Errors.Cancelled).IsCancellation);
        Assert.False(Error.Many(Errors.Cancelled, Error.New("other")).IsCancellation);
    }

    [Fact]
    public void MessagesTraversesNestedManyErrorsAndInnerChainsDepthFirst() {
        Error leafA = Error.New("leaf-a");
        Error outerA = Error.New("outer-a", Error.Many(leafA, Error.New("leaf-c")));
        Error leafB = Error.New(new InvalidOperationException("ex-b"));
        Error outerB = Error.New("outer-b", leafB);
        Error combined = Error.Many(outerA, Error.Many(outerB, Error.New("leaf-d")));

        Assert.Equal(
            string.Join(Environment.NewLine, ["outer-a", "leaf-a", "leaf-c", "outer-b", "ex-b", "leaf-d"]),
            combined.Messages());
    }

    // --- [SPANS]

    [Fact]
    public void ActivityFailedRecordsStatusTagAndExceptionWhenRecordingAndSkipsCancellationAndUnrecorded() {
        string sourceName = $"Rasm.Telemetry.Api.Tests.{Guid.NewGuid():N}";
        using ActivitySource source = new(sourceName);
        using ActivityListener recorded = new() {
            ShouldListenTo = candidate => string.Equals(candidate.Name, sourceName, StringComparison.Ordinal),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
        };
        ActivitySource.AddActivityListener(recorded);

        using (Activity? activity = source.StartActivity("expected")) {
            Assert.NotNull(activity);
            activity.Failed(Fault.Of(DiagnosticReason.Broken, "item"));
            Assert.Equal(ActivityStatusCode.Error, activity.Status);
            Assert.Equal("item broken", activity.StatusDescription);
            Assert.Equal(typeof(Fault<DiagnosticReason>).ToString(), activity.GetTagItem("error.type"));
            Assert.Empty(activity.Events);
        }

        using (Activity? activity = source.StartActivity("exceptional")) {
            Assert.NotNull(activity);
            InvalidOperationException thrown = new("boom");
            activity.Failed(Error.New(thrown));
            Assert.Equal(ActivityStatusCode.Error, activity.Status);
            Assert.Equal(typeof(InvalidOperationException).ToString(), activity.GetTagItem("error.type"));
            Assert.Single(activity.Events, static entry => entry.Name is "exception");
        }

        using (Activity? activity = source.StartActivity("cancelled")) {
            Assert.NotNull(activity);
            activity.Failed(Errors.Cancelled);
            Assert.Equal(ActivityStatusCode.Unset, activity.Status);
            Assert.Null(activity.GetTagItem("error.type"));
        }

        string propagationOnly = $"Rasm.Telemetry.Api.Tests.Prop.{Guid.NewGuid():N}";
        using ActivitySource propSource = new(propagationOnly);
        using ActivityListener propListener = new() {
            ShouldListenTo = candidate => string.Equals(candidate.Name, propagationOnly, StringComparison.Ordinal),
            Sample = static (ref _) => ActivitySamplingResult.PropagationData,
        };
        ActivitySource.AddActivityListener(propListener);

        using Activity? unrecorded = propSource.StartActivity("prop");
        Assert.NotNull(unrecorded);
        Assert.False(unrecorded.IsAllDataRequested);
        unrecorded.Failed(Error.New(500, "ignored"));
        Assert.Equal(ActivityStatusCode.Unset, unrecorded.Status);
    }

    [Fact]
    public async Task ActivitySourceSpanRecordsExpectedExceptionalAndCancelledOutcomes() {
        string sourceName = $"Rasm.Telemetry.Api.Tests.Span.{Guid.NewGuid():N}";
        List<Activity> stopped = [];
        using ActivitySource source = new(sourceName);
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => string.Equals(candidate.Name, sourceName, StringComparison.Ordinal),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
            ActivityStopped = stopped.Add,
        };
        ActivitySource.AddActivityListener(listener);

        int value = await source.Span("ok", IO.pure(42)).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(42, value);
        Assert.Equal(ActivityStatusCode.Unset, stopped[^1].Status);

        Fault<DiagnosticReason> fault = (await source.Span("fail-expected", IO.fail<int>(Fault.Of(DiagnosticReason.Broken, "slot"))).RequireFailureAsync()).Single<Fault<DiagnosticReason>>();
        Assert.Equal(Some(DiagnosticReason.Broken), fault.Reason);
        Assert.Equal(ActivityStatusCode.Error, stopped[^1].Status);
        Assert.Equal("slot broken", stopped[^1].StatusDescription);

        Error exceptional = (await source.Span("fail-ex", IO.lift<int>(static () => throw new InvalidOperationException("bad arg"))).RequireFailureAsync()).Single<Error>();
        Assert.True(exceptional.HasException<InvalidOperationException>());
        Assert.Equal(ActivityStatusCode.Error, stopped[^1].Status);
        Assert.Single(stopped[^1].Events, static entry => entry.Name is "exception");

        Error cancelled = (await source.Span("cancel", IO.fail<int>(Errors.Cancelled)).RequireFailureAsync()).Single<Error>();
        Assert.True(cancelled.IsCancellation);
        Assert.Equal(ActivityStatusCode.Unset, stopped[^1].Status);
    }

    // --- [LOGGING]

    [Fact]
    public async Task LoggerFailedPreservesTheOrderOfThousandsOfAccumulatedErrors() {
        string[] expected = [.. Enumerable.Range(0, 4_096).Select(static index => index.ToString(CultureInfo.InvariantCulture))];
        Error accumulated = Error.Many(toSeq(expected.Select(static message => Error.New(message))));
        RecordingLogger logger = new();
        _ = await Task.Run(() => logger.Failed(accumulated), TestContext.Current.CancellationToken);

        Assert.EndsWith(string.Join(Environment.NewLine, expected), Assert.Single(logger.Entries).Message, StringComparison.Ordinal);
    }

    [Fact]
    public void LoggerFailedDispatchesCanceledExpectedExceptionalAndAggregateErrors() {
        RecordingLogger logger = new();

        logger.Failed(Errors.Cancelled, "OpCancel");
        logger.Failed(Error.New(404, "missing entry"), "OpExpected");
        InvalidOperationException boom = new("exploded");
        logger.Failed(Error.New(boom), "OpThrown");
        InvalidOperationException first = new("first");
        FormatException second = new("second");
        logger.Failed(Error.Many(Error.New(first), Error.New(second)), "OpManyThrown");
        logger.Failed(Error.New(""), "OpBlankExpected");

        Assert.Equal(5, logger.Entries.Count);

        Assert.Equal(LogLevel.Debug, logger.Entries[0].Level);
        Assert.Contains("OpCancel canceled", logger.Entries[0].Message, StringComparison.Ordinal);

        Assert.Equal(LogLevel.Error, logger.Entries[1].Level);
        Assert.Null(logger.Entries[1].Exception);
        Assert.Contains("404", logger.Entries[1].Message, StringComparison.Ordinal);
        Assert.Contains("missing entry", logger.Entries[1].Message, StringComparison.Ordinal);

        Assert.Equal(LogLevel.Error, logger.Entries[2].Level);
        Assert.Same(boom, logger.Entries[2].Exception);
        Assert.Contains("OpThrown failed with System.InvalidOperationException", logger.Entries[2].Message, StringComparison.Ordinal);

        Assert.Equal(LogLevel.Error, logger.Entries[3].Level);
        AggregateException aggregate = Assert.IsType<AggregateException>(logger.Entries[3].Exception);
        Assert.Equal<Exception>([first, second], aggregate.InnerExceptions);

        Assert.Equal(LogLevel.Error, logger.Entries[4].Level);
        Assert.Null(logger.Entries[4].Exception);
        Assert.Contains("OpBlankExpected failed with", logger.Entries[4].Message, StringComparison.Ordinal);
        Assert.DoesNotContain(": ", logger.Entries[4].Message, StringComparison.Ordinal);
    }
}
