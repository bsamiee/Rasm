using System.Collections.Generic;
using System.Diagnostics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Telemetry.Api.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ErrorDiagnosticsTests {

    // --- [CAUSES]

    [Fact]
    public void NestedCausesStayBesideTheirParentBeforeTheNextFailedOperation() {
        Error rejected = Error.New("plan", Error.Many(Error.New("paper"), Error.New("scale")));
        Error thrown = Error.New("section", Error.New(new IOException("disk full")));

        Assert.Equal(string.Join(Environment.NewLine, ["plan", "paper", "scale", "section", "disk full", "elevation"]),
            Error.Many(rejected, thrown, Error.New("elevation")).Messages());
    }

    [Fact]
    public void CancellationCannotMaskAnotherFailedOperation() => Assert.False(Error.Many(Errors.Cancelled, Error.New("save failed")).IsCancellation);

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

        Seq<ErrorCause> causes = combined.Causes();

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
        Assert.Equal(None, ErrorDiagnostics.Stated(Array.Empty<KeyValuePair<string, object?>>(), exception: null));
    }

    // --- [SPANS]

    [Fact]
    public void UnlistenedSpanReturnsTheOriginalEffectWithoutWrapping() {
        using ActivitySource source = new(nameof(UnlistenedSpanReturnsTheOriginalEffectWithoutWrapping));
        IO<int> effect = IO.pure(42);

        Assert.Same(effect, source.Span("noop", effect));
        Assert.Same(effect, source.Span("noop", new SpanOptions { Kind = ActivityKind.Client }, effect));
    }

    [Theory]
    [InlineData(ActivitySamplingResult.AllDataAndRecorded, true)]
    [InlineData(ActivitySamplingResult.PropagationData, false)]
    public async Task SpanOptionsApplyParentTagsLinksAndEnrichOnlyWhenRecordingData(ActivitySamplingResult sampling, bool enriched) {
        using ActivitySource source = new(nameof(SpanOptionsApplyParentTagsLinksAndEnrichOnlyWhenRecordingData));
        List<Activity> stopped = [];
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = (ref _) => sampling,
            ActivityStopped = stopped.Add,
        };
        ActivitySource.AddActivityListener(listener);
        ActivityContext parent = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded, isRemote: true);
        ActivityLink link = new(new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded));
        int enrichCalls = 0;
        SpanOptions options = new() {
            Kind = ActivityKind.Consumer,
            Parent = parent,
            Tags = [new KeyValuePair<string, object?>("batch.size", 3)],
            Links = [link],
            Enrich = Some<Action<Activity>>(span => {
                enrichCalls++;
                _ = span.SetTag("enriched", true);
            }),
        };

        int outcome = await source.Span("consume", options, IO.pure(9)).RequireSuccessAsync();

        Assert.Equal(9, outcome);
        Assert.Equal(enriched ? 1 : 0, enrichCalls);
        Activity span = Assert.Single(stopped);
        Assert.Equal(ActivityKind.Consumer, span.Kind);
        Assert.Equal(parent.TraceId, span.TraceId);
        Assert.Equal(parent.SpanId, span.ParentSpanId);
        Assert.Equal(enriched ? true : null, span.GetTagItem("enriched"));
        Assert.Equal(enriched ? 3 : null, span.GetTagItem("batch.size"));
        Assert.Equal(enriched ? [link] : [], span.Links);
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
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = (ref _) => sampling,
            ActivityStopped = stopped.Add,
        };
        ActivitySource.AddActivityListener(listener);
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
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
            ActivityStopped = stopped.Add,
        };
        ActivitySource.AddActivityListener(listener);

        Error cancellation = await source.Span("plot", IO.fail<int>(Errors.Cancelled)).RequireFailureAsync();

        Assert.True(cancellation.Is(Errors.Cancelled));
        Activity span = Assert.Single(stopped);
        Assert.Equal(ActivityStatusCode.Unset, span.Status);
        Assert.Null(span.GetTagItem("error.type"));
    }
}
