using System.Collections.Generic;
using System.Diagnostics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Diagnostics.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ErrorDiagnosticsTests {
    private static ActivityListener Listen(ActivitySource source, Action<Activity> stopped, ActivitySamplingResult sampling) {
        ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = (ref _) => sampling,
            ActivityStopped = stopped,
        };
        ActivitySource.AddActivityListener(listener);
        return listener;
    }

    // --- [CAUSES]

    [Fact]
    public void NestedCausesStayBesideTheirParentBeforeTheNextFailedOperation() {
        Error rejected = Error.New("plan", Error.Many(Error.New("paper"), Error.New("scale")));
        Error thrown = Error.New("section", Error.New(new IOException("disk full")));

        Assert.Equal(string.Join(Environment.NewLine, ["plan", "paper", "scale", "section", "disk full", "elevation"]),
            Error.Many(rejected, thrown, Error.New("elevation")).Messages());
    }

    [Fact]
    public void CancellationCannotMaskAnotherFailedOperation() {
        Error failure = Error.Many(Errors.Cancelled, Error.New(409, "save failed"));

        Assert.Equal((false, "409"), (failure.IsCancellation, failure.ErrorType));
    }

    [Fact]
    public void MultiLeafCancellationIsRecognizedWhileEmptyErrorsAreNeitherCancelledNorPopulated() {
        Error combined = Error.Many(Errors.Cancelled, Error.Many(Errors.Cancelled));

        Assert.True(combined.IsCancellation);
        Assert.False(Errors.None.IsCancellation);
        Assert.Equal("", Errors.None.Messages());
        Assert.Empty(Errors.None.Causes());
    }

    [Fact]
    public void CausesExposeStructuredMessagesAndExceptionsInCausalOrder() {
        IOException io = new("disk full");
        Error combined = Error.Many(Fault.Of(ValidationReason.Positive, -1), Error.New("flush", Error.New(io)));

        Seq<(string Message, Option<Exception> Exception)> causes = combined.Causes();

        Assert.Equal(3, causes.Count);
        Assert.Equal("-1 must be positive", causes[0].Message);
        Assert.Equal(None, causes[0].Exception);
        Assert.Equal("flush", causes[1].Message);
        Assert.Equal(None, causes[1].Exception);
        Assert.Equal("disk full", causes[2].Message);
        Assert.Equal(Some<Exception>(io), causes[2].Exception);
    }

    [Fact]
    public void StatedExtractsOnlyNonExceptionalErrorMessages() {
        KeyValuePair<string, object?>[] tags = [
            new("code.function.name", "Save"),
            new("error.message", "disk quota reached"),
        ];

        Assert.Equal(Some("disk quota reached"), ErrorDiagnostics.Stated(tags, exception: null));
        Assert.Equal(None, ErrorDiagnostics.Stated(tags, new IOException("ignored")));
        Assert.Equal(None, ErrorDiagnostics.Stated<KeyValuePair<string, object?>[]>([], exception: null));
    }

    // --- [SPANS]

    [Theory]
    [InlineData(ActivitySamplingResult.AllDataAndRecorded, true)]
    [InlineData(ActivitySamplingResult.PropagationData, false)]
    public async Task SpansApplyParentTagsLinksAndEnrichOnlyWhenRecordingData(ActivitySamplingResult sampling, bool enriched) {
        using ActivitySource source = new(nameof(SpansApplyParentTagsLinksAndEnrichOnlyWhenRecordingData));
        ActivityContext parent = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded, isRemote: true);
        ActivityLink link = new(new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded));
        int enrichCalls = 0;
        IO<int> observed = source.Span("consume", IO.pure(9), ActivityKind.Consumer, parent,
            tags: [new KeyValuePair<string, object?>("batch.size", 3)], links: [link], enrich: span => {
                enrichCalls++;
                _ = span.SetTag("enriched", value: true);
            });

        List<Activity> stopped = [];
        using ActivityListener listener = Listen(source, stopped.Add, sampling);
        int outcome = await observed.RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(9, outcome);
        Assert.Equal(enriched ? 1 : 0, enrichCalls);
        Activity span = Assert.Single(stopped);
        Assert.Equal(ActivityKind.Consumer, span.Kind);
        Assert.Equal(parent.TraceId, span.TraceId);
        Assert.Equal(parent.SpanId, span.ParentSpanId);
        Assert.Equal(enriched ? true : null, span.GetTagItem("enriched"));
        Assert.Equal(3, span.GetTagItem("batch.size"));
        Assert.Equal([link], span.Links);
    }

    [Fact]
    public void ActivityFailedUsesTypedFaultReasonAsErrorTypeWithoutGenericMangling() {
        using Activity span = new("validate");
        span.IsAllDataRequested = true;
        _ = span.Start();

        _ = span.Failed(Fault.Of(ValidationReason.Positive, -5));

        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Equal(typeof(ValidationReason).ToString(), span.GetTagItem("error.type"));
        Assert.Equal("-5 must be positive", span.StatusDescription);
    }

    [Theory]
    [InlineData(ActivitySamplingResult.AllDataAndRecorded, ActivityStatusCode.Error)]
    [InlineData(ActivitySamplingResult.PropagationData, ActivityStatusCode.Unset)]
    public async Task AThrownEffectReachesTheCallerButOnlyARecordingSpanCollectsTheException(ActivitySamplingResult sampling, ActivityStatusCode status) {
        using ActivitySource source = new(nameof(AThrownEffectReachesTheCallerButOnlyARecordingSpanCollectsTheException));
        List<Activity> stopped = [];
        using ActivityListener listener = Listen(source, stopped.Add, sampling);
        IOException full = new("disk full");
        Activity? parent = Activity.Current;

        Error failure = await source.Span("save", IO.lift<int>(() => throw full)).RequireFailureAsync();

        Assert.Same(full, failure.Single<Error>().ToException());
        Assert.Same(parent, Activity.Current);
        Activity span = Assert.Single(stopped);
        Assert.Equal(status, span.Status);
        Assert.Equal(status is ActivityStatusCode.Error ? ["exception"] : [], span.Events.Select(static entry => entry.Name), StringComparer.Ordinal);
    }

    [Fact]
    public async Task ACancelledOperationEndsItsSpanWithoutReportingAnError() {
        using ActivitySource source = new(nameof(ACancelledOperationEndsItsSpanWithoutReportingAnError));
        List<Activity> stopped = [];
        using ActivityListener listener = Listen(source, stopped.Add, ActivitySamplingResult.AllDataAndRecorded);

        Error cancellation = await source.Span("plot", IO.fail<int>(Errors.Cancelled)).RequireFailureAsync();

        Assert.True(cancellation.Is(Errors.Cancelled));
        Activity span = Assert.Single(stopped);
        Assert.Equal(ActivityStatusCode.Unset, span.Status);
        Assert.Null(span.GetTagItem("error.type"));
    }

    [Fact(Timeout = 15000)]
    public async Task CancellingSuspendedWorkCompletesTheLiveSpanOnceBeforeItStops() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        using ActivitySource source = new(nameof(CancellingSuspendedWorkCompletesTheLiveSpanOnceBeforeItStops));
        List<Activity> stopped = [];
        List<(Activity Span, Fin<int> Outcome, bool Stopped)> completed = [];
        using ActivityListener listener = Listen(source, stopped.Add, ActivitySamplingResult.AllDataAndRecorded);
        Activity? parent = Activity.Current;
        TaskCompletionSource<Activity?> entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<int> work = IO.liftAsync(async env => {
            entered.SetResult(Activity.Current);
            await Task.Delay(Timeout.InfiniteTimeSpan, TimeProvider.System, env.Token);
            return 0;
        });
        Task<int> pending = source.Span("plot", work, complete: (span, outcome) => completed.Add((span, outcome, span.IsStopped))).RunAsync(stop.Token).AsTask();
        Activity? running = await entered.Task.WaitAsync(token);
        await stop.CancelAsync();
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => pending.WaitAsync(token));

        (Activity span, Fin<int> outcome, bool ended) = Assert.Single(completed);
        Assert.Same(running, span);
        Assert.False(ended);
        Assert.True(outcome.RequireFailure().IsCancellation);
        Assert.Same(span, Assert.Single(stopped));
        Assert.Equal(ActivityStatusCode.Unset, span.Status);
        Assert.Empty(span.Events);
        Assert.Same(parent, Activity.Current);
    }
}
