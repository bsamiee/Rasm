using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderBatchTests(Fixtures fixtures) {

    // --- [RUNS]

    [Fact]
    public async Task PreflightKeepsRefusalsInCheckOrderWithTheirJobNumbersAndExcludesCautionsFromFailure() {
        RenderView absent = new RenderView.Named(Guid.NewGuid().ToString());
        RenderJob view = new() { View = Some(absent) };
        RenderJob snapshot = new() { View = Some<RenderView>(new RenderView.Snapshot(Guid.NewGuid().ToString())), Overscan = 0.1d };
        Error caution = Fault.Of(RhinoReason.Unavailable, typeof(RenderJob));
        RenderCheck advice = new(_ => IO.pure(Seq(new RenderFinding(CheckGrade.Caution, caution))));
        RenderFindings findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            RenderFindings.Of(new RenderPlan(doc, [new RenderJob(), view, snapshot], []),
                Some(Seq(StandardCheck.OverscanPossible.Check(), advice, StandardCheck.ViewExists.Check())))));

        Assert.Equal(Seq(Some(2), Option<int>.None, Some(1), Some(2)), findings.Found.Map(static finding => finding.Job));
        Assert.Equal(Seq(Some(RhinoReason.Unsupported), Some(RhinoReason.Missing), Some(RhinoReason.Missing)),
            findings.Accepted.RequireFailure().Failures<Fault<RhinoReason>>().Map(static error => error.Reason));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ResumingSkipsTheInterruptedFrameOnlyWhenItsSealedOutputWasPublished(bool sealedBeforeInterruption) {
        DirectoryInfo directory = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath folder = FolderPath.From(directory.FullName).ThrowIfFail();
        string destination = Path.Combine(directory.FullName, "frame.png");
        string name = Path.GetFileName(destination);
        byte[] payload = Guid.NewGuid().ToByteArray();
        StageManifest pending = await new FolderAddress(folder).Use(IO.pure(Instant.FromUnixTimeSeconds(1)), store =>
            from stage in store.Run(StagedSet.Prepare(Guid.NewGuid(), nameof(RenderBatch), [(name, name)]))
            from written in IO.lift(() => File.WriteAllBytes(Path.Combine(directory.FullName, stage.Entries[0].StagedKey), payload))
            from manifest in sealedBeforeInterruption ? store.Run(stage.Seal(DigestKind.Xxh128)) : IO.pure(stage)
            select manifest).RunAsync(TestContext.Current.CancellationToken);

        RenderMoment first = new(Some(SequenceNumber.MinValue), None);
        RenderMoment second = new(Some(SequenceNumber.From(1).ThrowIfFail()), None);
        FileOutput output = new(new OutputFolder.Absolute(folder), Stem.Validated("frame").ThrowIfFail());
        FrameSave.Image image = new(FileExtension.From(Path.GetExtension(destination)).ThrowIfFail());
        RenderTake take = new(Guid.NewGuid(), new RenderJob(), output, frame => IO.pure(Seq(image.Staged(frame.Session.Frame)))) {
            Moments = [first, second],
        };
        RenderBatch batch = new([take]) { Clock = TimeProvider.System };
        BatchProgress interrupted = new([new TakeProgress(take.Id) {
            Destination = Some(new OutputAddress(folder, output.Stem.Of(None).ThrowIfFail())), Pending = Some(new StagedShot(first.Number, output.Mode, pending)),
        }]);

        Fault<RhinoReason> stopped = await Expect.FailReasonAsync(RhinoHost.Headless(doc => batch.Run(doc, notice => notice switch {
            BatchEvent.Rendering rendering => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, rendering.Moment)),
            BatchEvent.Saved or BatchEvent.Deferred or BatchEvent.Skipped or BatchEvent.Progressed => unitIO,
        }, Some(interrupted))), RhinoReason.Declined);

        Assert.False(File.Exists(Path.Combine(directory.FullName, pending.Entries[0].StagedKey)));
        Assert.Equal(sealedBeforeInterruption ? payload : null,
            File.Exists(destination) ? await File.ReadAllBytesAsync(destination, TestContext.Current.CancellationToken) : null);
        Assert.Equal(sealedBeforeInterruption ? second : first, stopped.Subject);
    }

    [Fact]
    public async Task ExhaustingTheRetryBudgetSkipsTheRestOfThatTakeAndResetsTheBudgetForTheNext() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FileOutput output = new(OutputFolder.Validated(folder.FullName).ThrowIfFail(), Stem.Validated("proof").ThrowIfFail());
        RenderMoment first = new(Some(SequenceNumber.MinValue), None);
        RenderTake take = new(Guid.NewGuid(), new RenderJob(), output, static _ => throw new InvalidOperationException()) {
            Moments = [first, new(Some(SequenceNumber.From(1).ThrowIfFail()), None)],
        };
        RenderBatch batch = new([take, take with { Id = Guid.NewGuid() }]) { Clock = TimeProvider.System, Failure = new TakeFailure.Skip { Retries = 1 } };
        Atom<Seq<BatchEvent>> events = Atom(Seq<BatchEvent>());
        BatchProgress progress = await RhinoHost.RunAsync(RhinoHost.Headless(doc => batch.Run(doc, notice =>
            events.SwapIO(prior => prior.Add(notice)).Bind(_ => notice is BatchEvent.Rendering shot
                ? IO.fail<Unit>(Fault.Of(RhinoReason.Declined, shot.Take))
                : unitIO))));

        Assert.Equal(Seq(0, 0, 1, 1), toSeq(events.Value.OfType<BatchEvent.Rendering>()).Map(static shot => shot.Take));
        Assert.Equal(Seq((0, first), (1, first)), toSeq(events.Value.OfType<BatchEvent.Skipped>()).Map(static skip => (skip.Take, skip.Moment)));
        Assert.All(progress.Takes, static row => Assert.True(row.Skipped.IsSome && row.Last.IsNone && row.Pending.IsNone));
        Assert.Equal(0L, progress.Completed);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellationOrLostWriteAccessRestoresRedrawWithoutRetryingSkippingOrStartingAnotherTake(bool lostAccess) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FileOutput output = new(OutputFolder.Validated(folder.FullName).ThrowIfFail(), Stem.Validated("study").ThrowIfFail());
        RenderTake take = new(Guid.NewGuid(), new RenderJob(), output, static frame => IO.pure(Seq(new FrameSave.Frame().Staged(frame.Session.Frame))));
        RenderBatch batch = new([take, take with { Id = Guid.NewGuid() }]) { Clock = TimeProvider.System, Failure = new TakeFailure.Skip { Retries = 2 } };
        Atom<Seq<BatchEvent>> notices = Atom(Seq<BatchEvent>());
        bool enabled = await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread);

        Error stop = lostAccess
            ? Fault.Of(RhinoReason.Unwritable, output, inner: Fault.Of(StorageReason.Fenced, folder.FullName))
            : Errors.Cancelled;
        Error failure = await batch.Run(doc, notice =>
            notices.SwapIO(held => held.Add(notice)).Bind(_ => notice is BatchEvent.Rendering ? IO.fail<Unit>(stop) : unitIO))
            .OnMainThread.RequireFailureAsync();

        Assert.True(stop.Is(failure));
        Assert.Equal(0, Assert.IsType<BatchEvent.Rendering>(Assert.Single(notices.Value)).Take);
        Assert.Equal(enabled, await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread));
    }

    // --- [MOMENTS]

    [Theory]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NaN)]
    [InlineData(0d)]
    [InlineData(-1d)]
    public Task APlaybackRateMustBeFiniteAndAdvanceTime(double rate)
        => RhinoHost.RunAsync(IO.lift(static () => SunWindow.Season(new LocalDate(2024, 2, 28), new LocalDate(2024, 3, 1), new LocalTime(12, 0), Period.FromDays(1)))
            .Bind(study => IO.lift(() => {
                Expect.FailedReason(RenderMoment.Of(study, rate), RhinoReason.OutOfRange);
            })).OnMainThread);

    [Fact]
    public Task AStudySteppingAcrossLeapDayKeepsFrameNumbersAndPlaybackTimeIndependentOfCalendarTime() {
        LocalDate start = new(2024, 2, 27);
        LocalTime noon = new(12, 0);
        return RhinoHost.RunAsync((
            from window in IO.lift(() => SunWindow.Season(start, new LocalDate(2024, 3, 3), noon, Period.FromDays(2)))
            from shots in IO.lift(RenderMoment.Of(window, 2d))
            from observed in IO.lift(() => {
                Assert.Equal(Seq(start.At(noon), new LocalDate(2024, 2, 29).At(noon), new LocalDate(2024, 3, 2).At(noon)), window.Frames);
                Assert.Equal(Seq(0, 1, 2).Map(static index => Some(SequenceNumber.From(index).ThrowIfFail())), shots.Map(static shot => shot.Number));
                Assert.Equal(Seq(0, 500, 1000).Map(static ms => Some(NodaTime.Duration.FromMilliseconds(ms))), shots.Map(static shot => shot.Time));
            })
            select unit).OnMainThread);
    }
}
