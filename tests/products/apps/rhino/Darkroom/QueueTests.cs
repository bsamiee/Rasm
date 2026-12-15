using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Records;
using Rasm.RhinoCommon.Render.Sessions;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueueTests {
    [Fact]
    public void DelayedRelaunchOfACompletedJobDoesNotReopenItsDeletedPackage() {
        Instant started = Instant.FromUnixTimeSeconds(100);
        WorkItem<QueueJob, QueueProgress> ended = new(
            WorkId.Create(Guid.CreateVersion7()), nameof(QueueJob), WorkStatus.Completed, new QueueJob(None, 17u, [], OutputCapture.Default),
            Some(new QueueProgress(started, new BatchProgress([]))), Some(new WorkerId("studio", 123, started)), Some(started), Attempts: 1, MaxAttempts: 1);

        RunReading reading = new(Some(ended), Alive: false, None, new RenderFindings([]));

        Assert.False(reading.Interrupted);
    }
}
