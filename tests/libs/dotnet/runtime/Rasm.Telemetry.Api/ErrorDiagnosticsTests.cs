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

    // --- [SPANS]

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
