using Darkroom.Catalog;
using Darkroom.Chain;
using Darkroom.Queue;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.Testing;
using Rhino.Commands;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueueTests {
    [Theory]
    [InlineData(true, true)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void EarlierUnobservedSessionCannotResolveTheCurrentFrame(bool succeeded, bool tagged) {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Option<Guid> pastFrame = tagged ? Some(Guid.NewGuid()) : None;
        Guid stale = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Finish(stale, 17, succeeded)
            .Save(stale, pastFrame, 11)
            .End(command, 17, Result.Success);

        Assert.False(events.Resolved);
        Assert.Equal(Some(DarkroomReason.Unsaved), Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<FrameReceipt>.Fail>(events.Receipt("Perspective", 1)).Error).Reason);

        FrameEvents matched = events.Finish(rendered, 17, succeeded: true).Save(rendered, Some(frame), 18);

        Assert.True(matched.Resolved);
        Assert.Equal(new FrameReceipt(rendered, 10, 18), matched.Receipt("Perspective", 1).ThrowIfFail());
    }

    [Fact]
    public void ReorderedCallbacksKeepTheSaveFromTheCompletedSession() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        Guid stale = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Save(rendered, Some(frame), 15)
            .Finish(rendered, 17, succeeded: true)
            .Save(stale, Option<Guid>.None, 17)
            .End(command, 17, Result.Success);

        Assert.Equal(rendered, events.Receipt("Perspective", 0).ThrowIfFail().Session);
        Assert.Equal(15, events.Receipt("Perspective", 0).ThrowIfFail().Saved);
    }

    [Fact]
    public void SaveWithoutSuccessfulCompletionCannotAdvanceProgress() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Save(Guid.NewGuid(), Some(frame), 15)
            .End(command, 17, Result.Success);

        Assert.False(events.Resolved);
        Expect.FailedReason(events.Receipt("Perspective", 0), DarkroomReason.Unsaved);
    }

    [Fact]
    public void FailureOfTheProvenRenderCannotAdvanceProgress() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Finish(rendered, 17, succeeded: false)
            .Save(rendered, Some(frame), 15)
            .End(command, 17, Result.Success);

        Assert.True(events.Resolved);
        Assert.Equal(Some(DarkroomReason.Unrendered), Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<FrameReceipt>.Fail>(events.Receipt("Perspective", 0)).Error).Reason);
    }

    [Theory]
    [InlineData(21u, 17u, 17u)]
    [InlineData(17u, 21u, 17u)]
    [InlineData(17u, 17u, 21u)]
    public void ForeignDocumentCallbacksCannotResolveThisFrame(uint began, uint finished, uint ended) {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, began, 10)
            .Finish(rendered, finished, succeeded: true)
            .Save(rendered, Some(frame), 15)
            .End(command, ended, Result.Success);

        Assert.False(events.Resolved);
        Expect.FailedReason(events.Receipt("Perspective", 0), DarkroomReason.Unsaved);
    }

    [Theory]
    [InlineData(9, false)]
    [InlineData(15, true)]
    public void SaveCannotResolveWithoutAValidSessionAndCurrentTimestamp(long at, bool emptySession) {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid session = emptySession ? Guid.Empty : Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Finish(session, 17, succeeded: true)
            .Save(session, Some(frame), at)
            .End(command, 17, Result.Success);

        Assert.False(events.Resolved);
        Expect.FailedReason(events.Receipt("Perspective", 0), DarkroomReason.Unsaved);
    }

    [Theory]
    [InlineData(2, 1)]
    [InlineData(1, 2)]
    public void RepeatedCommandCallbacksInvalidateEvenAProvenSession(int begins, int ends) {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid session = Guid.NewGuid();
        FrameEvents began = Enumerable.Range(0, begins).Aggregate(new FrameEvents(17, command, frame),
            (events, _) => events.Begin(command, 17, 10));
        FrameEvents saved = began.Finish(session, 17, succeeded: true).Save(session, Some(frame), 15);
        FrameEvents events = Enumerable.Range(0, ends).Aggregate(saved, (current, _) => current.End(command, 17, Result.Success));

        Assert.True(events.Resolved);
        Expect.FailedReason(events.Receipt("Perspective", 0), DarkroomReason.Unsaved);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void AFailedCompletionCannotBeOverwrittenByAnotherCallback(bool first, bool second) {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid session = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Finish(session, 17, first)
            .Finish(session, 17, second)
            .Save(session, Some(frame), 15)
            .End(command, 17, Result.Success);

        Assert.True(events.Resolved);
        Expect.FailedReason(events.Receipt("Perspective", 0), DarkroomReason.Unrendered);
    }

    [Fact]
    public void RenderCancellationNeedsNoSavedFile() {
        Guid command = Guid.NewGuid();
        FrameEvents events = new FrameEvents(17, command, Guid.NewGuid())
            .Begin(command, 17, 10)
            .End(command, 17, Result.Cancel);

        Assert.True(events.Resolved);
        Assert.True(Assert.IsType<Fin<FrameReceipt>.Fail>(events.Receipt("Perspective", 0)).Error.Is(Errors.Cancelled));
    }

    [Fact]
    public void RenderEndedBeforeTheMatchingSaveStillUsesThatSession() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        FrameEvents ended = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .End(command, 17, Result.Success);
        FrameEvents unrelated = ended.Save(Guid.NewGuid(), Option<Guid>.None, 15);
        FrameEvents events = unrelated
            .Save(rendered, Some(frame), 16)
            .Finish(rendered, 17, succeeded: true);

        Assert.False(ended.Resolved);
        Assert.False(unrelated.Resolved);
        Assert.True(events.Resolved);
        Assert.Equal(new FrameReceipt(rendered, 10, 16), events.Receipt("Perspective", 0).ThrowIfFail());
    }

    [Fact]
    public void TwoSessionsWithTheCurrentFrameBindingCannotPublish() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid first = Guid.NewGuid();
        Guid second = Guid.NewGuid();
        FrameEvents sessions = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Save(first, Some(frame), 11)
            .Finish(first, 17, succeeded: true)
            .Save(second, Some(frame), 15)
            .End(command, 17, Result.Success);

        Assert.True(sessions.Resolved);
        Assert.Equal(Some(DarkroomReason.Unsaved), Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<FrameReceipt>.Fail>(sessions.Receipt("Perspective", 1)).Error).Reason);
    }

    [Fact]
    public void UnreadableSaveIsReportedIfNoProvenReceiptArrives() {
        Guid command = Guid.NewGuid();
        Guid frame = Guid.NewGuid();
        Guid unreadable = Guid.NewGuid();
        Guid rendered = Guid.NewGuid();
        Error error = Error.New("incomplete Rimage header");
        FrameEvents failed = new FrameEvents(17, command, frame)
            .Begin(command, 17, 10)
            .Save(unreadable, error, 11)
            .Finish(unreadable, 17, succeeded: true)
            .End(command, 17, Result.Success);

        Assert.True(failed.Completed);
        Assert.False(failed.Resolved);
        Fault<DarkroomReason> fault = Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<FrameReceipt>.Fail>(failed.Receipt("Perspective", 1)).Error);
        Assert.Equal((Some(DarkroomReason.Unsaved), Some(error)), (fault.Reason, fault.Inner));

        FrameEvents matched = failed.Save(rendered, Some(frame), 15).Finish(rendered, 17, succeeded: true);

        Assert.True(matched.Resolved);
        Assert.Equal(new FrameReceipt(rendered, 10, 15), matched.Receipt("Perspective", 1).ThrowIfFail());
    }

    [Fact]
    public void PackagedResumeRequiresTheSameDocumentCopy() {
        QueueDocument previous = new(Some("/work/copy.3dm"), 17);
        Option<string> job = Some("/work/job.json");
        Instant start = Instant.FromUnixTimeSeconds(100);
        QueueProgress record = new(job, 123, start, 0, NodaTime.Duration.Zero, Some(RunEnd.Stopped), []) { Document = Some(previous) };

        Assert.True(record.Resumes(job, previous with { Serial = 23 }, 321, start));
        Assert.False(record.Resumes(job, new QueueDocument(Some("/other/copy.3dm"), 17), 321, start));
    }

    [Fact]
    public void DelayedRelaunchOfACompletedJobDoesNotReopenItsDeletedPackage() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            OutputPath progress = OutputPath.Of(Path.Join(folder.FullName, "progress.json")).ThrowIfFail();
            QueueProgress crashed = new(Some(Path.Join(folder.FullName, "deleted-job.json")), 123,
                Instant.FromUnixTimeSeconds(100), 0, NodaTime.Duration.Zero, None, []);
            QueueProgress completed = crashed with { Ended = Some(RunEnd.Succeeded) };
            QueueProgress.Write(progress, completed).Run();
            QueueSettings settings = new(0, NodaTime.Duration.Zero, SampleEstimate: false, KeepAwake: false, ShutDownAfterSuccess: false,
                new QueueHeartbeat(NodaTime.Duration.FromSeconds(1), 1), new NoticeSettings(new Uri("https://example.com"), None));
            QueueContext context = new(progress, IO.pure(settings), new FakeTimeProvider(),
                static _ => IO.fail<Unit>(Error.New("A superseded relaunch cannot issue notices")));
            Relaunch pending = crashed.Relaunch.IfNone(static () => throw new InvalidOperationException("missing relaunch"));

            Fin<Unit> replayed = Dispatch.Relaunched(context, pending).RunSafe();

            Assert.True(replayed.IsSucc, replayed.ToString());
            Assert.Equal(Some(completed), QueueProgress.Read(progress).Run());
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void IdenticalEffectsReadOnlyTheTimeOfTheirOwnFrameBinding() {
        ChainState state = new([], ValueSet.Of([]));
        ChainFrame first = new(state, new ChainScene { Time = Some(NodaTime.Duration.FromSeconds(2)) }, [], None);
        ChainFrame second = first with { Scene = new ChainScene { Time = Some(NodaTime.Duration.FromSeconds(5)) } };
        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();

        (Option<NodaTime.Duration> earlier, Option<NodaTime.Duration> later) = first.Scoped(firstKey => second.Scoped(secondKey =>
            from later in ChainFrame.Bound(state with { Frame = Some(secondKey) }, extent)
            from earlier in ChainFrame.Bound(state with { Frame = Some(firstKey) }, extent)
            select (Earlier: earlier.Scene.Time, Later: later.Scene.Time))).Run();

        Assert.Equal(Some(NodaTime.Duration.FromSeconds(2)), earlier);
        Assert.Equal(Some(NodaTime.Duration.FromSeconds(5)), later);
    }

    [Fact]
    public void AReleasedFrameKeepsItsEffectSettingsWithoutTakingAnotherFramesScene() {
        Guid formation = EffectKinds.s_imageFormation.Id;
        ChainState state = new([new(formation, On: false, 1f)], ValueSet.Fields(EntryKey.TypeOwner(formation), new ImageFormation(new ToneMapping.Reinhard(), Display.DisplayP3)));
        ChainFrame first = new(state, new ChainScene { Time = Some(NodaTime.Duration.FromSeconds(2)) }, [], None);
        Guid expired = first.Scoped(IO.pure).Run();
        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();

        ChainFrame recovered = first.Scoped(_ => ChainFrame.Bound(state with { Frame = Some(expired) }, extent)).Run();

        Assert.Equal((state.Entries, state.Values), (recovered.State.Entries, recovered.State.Values));
        Assert.True(recovered.Scene.Time.IsNone);
    }

    [Fact]
    public void LocalResumeCannotReuseTheProgressOfAnIdenticalOpenDocument() {
        QueueDocument previous = new(Some("/work/model.3dm"), 17);
        QueueDocument current = previous with { Serial = 19 };

        Assert.False(previous.Matches(current, sameProcess: true));
        Assert.True(previous.Matches(current, sameProcess: false));
        Assert.False(previous.Matches(current with { Path = Some("/other/model.3dm") }, sameProcess: false));
    }

    [Fact]
    public void ResumePreservesItsPublishedOutputAndRefusesAReplacedOutput() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            OutputPath destination = OutputPath.Of(Path.Join(folder.FullName, "seat.png")).ThrowIfFail();
            FramePublication staged = new(SequenceNumber.MinValue, Guid.NewGuid(), [(string)destination]);
            OutputPath pixels = staged.Staged(destination);
            Directory.CreateDirectory(pixels.Folder);
            File.WriteAllText(pixels, "original pixels");
            FramePublication publication = staged.Encoded(Guid.NewGuid(), NodaTime.Duration.FromSeconds(2)).Run();

            publication.Published(overwrite: false).Run();
            Assert.Equal(NodaTime.Duration.FromSeconds(2), publication.Published(overwrite: false).Run());
            Assert.Equal("original pixels", File.ReadAllText(destination));

            string replacement = Path.Join(folder.FullName, "replacement.png");
            File.WriteAllText(replacement, "unrelated pixels");
            File.Move(replacement, destination, overwrite: true);

            Fin<NodaTime.Duration> refused = publication.Published(overwrite: false).RunSafe();
            Assert.Equal(Some(RhinoReason.Taken), Assert.IsType<Fault<RhinoReason>>(Assert.IsType<Fin<NodaTime.Duration>.Fail>(refused).Error).Reason);
            Assert.Equal("unrelated pixels", File.ReadAllText(destination));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void AllOutputsOfTheRecordedRenderCanResumeAfterTheFirstPublication() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            OutputPath destination = OutputPath.Of(Path.Join(folder.FullName, "seat.png")).ThrowIfFail();
            OutputPath second = OutputPath.Of(Path.Join(folder.FullName, "seat.exr")).ThrowIfFail();
            OutputPath progress = OutputPath.Of(Path.Join(folder.FullName, "progress.json")).ThrowIfFail();
            UInt128 entry = 19;
            FramePublication reserved = new(SequenceNumber.MinValue, Guid.NewGuid(), [(string)destination, (string)second]);
            OutputPath firstStage = reserved.Staged(destination);
            Directory.CreateDirectory(firstStage.Folder);
            File.WriteAllText(firstStage, "display pixels");
            File.WriteAllText(reserved.Staged(second), "linear pixels");
            Guid session = Guid.NewGuid();
            FramePublication publication = reserved.Encoded(session, NodaTime.Duration.FromSeconds(2)).Run();
            QueueProgress.Write(progress, new QueueProgress(None, 123, Instant.FromUnixTimeSeconds(100), 0, NodaTime.Duration.Zero, None,
                HashMap<UInt128, EntryProgress>().Add(entry, EntryProgress.Unstarted with { Pending = Some(publication) }))).Run();
            File.Move(firstStage, destination);
            QueueProgress restored = QueueProgress.Read(progress).Run().IfNone(static () => throw new InvalidOperationException("missing checkpoint"));
            FramePublication stored = restored.Entries[entry].Pending.IfNone(static () => throw new InvalidOperationException("missing frame"));
            Assert.Equal(Some(session), stored.Rendered.Map(static rendered => rendered.Session));

            Assert.Equal(NodaTime.Duration.FromSeconds(2), stored.Published(overwrite: false).Run());

            Assert.Equal("display pixels", File.ReadAllText(destination));
            Assert.Equal("linear pixels", File.ReadAllText(second));
            Assert.False(Directory.Exists(firstStage.Folder));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void ReplayRefusesAnEditedOutputWithItsOriginalLengthAndTimestamp() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            DirectoryInfo linear = folder.CreateSubdirectory("linear");
            OutputPath destination = OutputPath.Of(Path.Join(folder.FullName, "seat.png")).ThrowIfFail();
            OutputPath second = OutputPath.Of(Path.Join(linear.FullName, "seat.exr")).ThrowIfFail();
            FramePublication reserved = new(SequenceNumber.MinValue, Guid.NewGuid(), [(string)destination, (string)second]);
            OutputPath staged = reserved.Staged(destination);
            DateTime written = new(2025, 1, 1, 0, 0, 0, DateTimeKind.Utc);
            reserved.Open().Run();
            File.WriteAllText(staged, "rendered pixels");
            File.SetLastWriteTimeUtc(staged, written);
            File.WriteAllText(reserved.Staged(second), "linear pixels");
            FramePublication publication = reserved.Encoded(Guid.NewGuid(), NodaTime.Duration.FromSeconds(2)).Run();
            UnixFileMode mode = File.GetUnixFileMode(linear.FullName);
            try {
                File.SetUnixFileMode(linear.FullName, mode & ~UnixFileMode.UserWrite);
                Fin<NodaTime.Duration> interrupted = publication.Published(overwrite: false).RunSafe();
                Assert.Equal(Some(RhinoReason.Unwritable), Assert.IsType<Fault<RhinoReason>>(Assert.IsType<Fin<NodaTime.Duration>.Fail>(interrupted).Error).Reason);
                Assert.Equal("rendered pixels", File.ReadAllText(destination));
            } finally {
                File.SetUnixFileMode(linear.FullName, mode);
            }

            File.WriteAllText(destination, "modified pixels");
            File.SetLastWriteTimeUtc(destination, written);

            Fin<NodaTime.Duration> refused = publication.Published(overwrite: false).RunSafe();

            Assert.Equal(Some(RhinoReason.Taken), Assert.IsType<Fault<RhinoReason>>(Assert.IsType<Fin<NodaTime.Duration>.Fail>(refused).Error).Reason);
            Assert.Equal("modified pixels", File.ReadAllText(destination));
            Assert.Equal("linear pixels", File.ReadAllText(reserved.Staged(second)));
            Assert.False(File.Exists(second));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void IncompleteStageCleanupPreservesUnrelatedFiles() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            OutputPath destination = OutputPath.Of(Path.Join(folder.FullName, "seat.png")).ThrowIfFail();
            FramePublication reserved = new(SequenceNumber.MinValue, Guid.NewGuid(), [(string)destination]);
            OutputPath staged = reserved.Staged(destination);
            string unrelated = Path.Join(staged.Folder, "notes.txt");
            reserved.Open().Run();
            File.WriteAllText(staged, "incomplete pixels");
            File.WriteAllText(unrelated, "unrelated notes");

            reserved.Clear().Run();

            Assert.False(File.Exists(staged));
            Assert.Equal("unrelated notes", File.ReadAllText(unrelated));
        } finally {
            folder.Delete(recursive: true);
        }
    }
}
