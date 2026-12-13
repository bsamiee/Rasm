using System.Diagnostics;
using System.Drawing;
using System.Text.Json;
using CsCheck;
using Darkroom.Queue;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Testing;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueuePlanningAndEstimationTests {

    // --- [FRAMING]

    [Fact]
    public void AStillNamesNoFrameButAnAnimationNamesEveryInclusiveFrame() {
        FrameSpan still = FrameSpan.Of(None).ThrowIfFail();
        Assert.Equal(Seq(0), still.Numbers.Map(static number => (int)number));
        Assert.Equal(Option<SequenceNumber>.None, still.Named(still.Numbers[0]));

        SunWindow window = SunWindow.Day(new LocalDate(2026, 3, 21), new LocalTime(7, 15), new LocalTime(8, 5), Period.FromMinutes(20)).ThrowIfFail();
        FrameSpan animated = FrameSpan.Of(Some(window)).ThrowIfFail();

        Assert.Equal(Seq(0, 1, 2), animated.Numbers.Map(static number => (int)number));
        Assert.Equal(Seq(0, 1, 2), animated.Numbers.Map(number => (int)animated.Named(number).IfNone(static () => throw new InvalidOperationException("unnamed animation frame"))));

        SunWindow instant = SunWindow.Day(new LocalDate(2026, 3, 21), new LocalTime(7, 15), new LocalTime(7, 15), Period.FromMinutes(20)).ThrowIfFail();
        FrameSpan sampled = FrameSpan.Of(Some(instant)).ThrowIfFail();

        Assert.Equal(Seq(0), sampled.Numbers.Map(static number => (int)number));
        Assert.Equal(Some(SequenceNumber.MinValue), sampled.Named(sampled.Numbers[0]));
    }

    [Theory]
    [InlineData(10, 14, 0.25, 2, 4)]
    [InlineData(12, 20, 0.125, 2, 2)]
    [InlineData(13, 7, 0, 0, 0)]
    [InlineData(9, 17, 0.2, 2, 3)]
    public void OverscanAddsEqualIntegerMarginsRoundedToEven(int width, int height, double overscan, int padX, int padY) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        OverscanFrame framed = OverscanFrame.Around(extent, overscan).ThrowIfFail();

        Assert.Equal(extent, framed.Frame);
        Assert.Equal((padX, padY), (framed.Pad.Width, framed.Pad.Height));
        Assert.Equal(new Rectangle(-padX, -padY, width + (2 * padX), height + (2 * padY)), framed.DataWindow);
    }

    [Fact]
    public void OverscanCentersTheDisplayWindowForAsymmetricExtents()
        => Gen.Int[1, 1000].Select(Gen.Int[1, 1000], Gen.Int[0, 50]).Sample(static (width, height, percent) => {
            PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
            double ratio = percent / 100d;
            OverscanFrame frame = OverscanFrame.Around(extent, ratio).ThrowIfFail();

            Assert.Equal(width, frame.DataWindow.Left + frame.DataWindow.Right);
            Assert.Equal(height, frame.DataWindow.Top + frame.DataWindow.Bottom);
            Assert.InRange(Math.Abs(frame.Pad.Width - (width * ratio)), 0, 0.500000001);
            Assert.InRange(Math.Abs(frame.Pad.Height - (height * ratio)), 0, 0.500000001);
        });

    [Fact]
    public void OverscanCannotTurnAnExtentIntoAnUnallocatableFrame() {
        PixelExtent extent = PixelExtent.Validated(20_000, 20_000).ThrowIfFail();

        Expect.FailedReason(OverscanFrame.Around(extent, 1d), ImagingReason.Range);
    }

    // --- [PLANNING]

    [Theory]
    [InlineData("dwaa", "zip")]
    [InlineData("dwab", "zip")]
    [InlineData("piz", "piz")]
    public async Task PackagedJobReadsOldExrCompressionWithoutChangingItsOutputIdentity(string codec, string expected) {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            string path = Path.Join(folder.FullName, "job.json");
            string json = $$"""
                {
                  "RhinoVersion": 9,
                  "Copy": "building.3dm",
                  "Entries": [{
                    "Queued": {"Renders":true,"Source":"NamedView","View":"Atrium","Extent":{"Width":120,"Height":80},"Clay":null,"Overscan":0.0,"Region":null,"Sun":null},
                    "Folder":"out",
                    "Stem":"building",
                    "Overwrite":false,
                    "Outputs":[{
                      "Frame":0,
                      "Target":{"FileFormat":"exr","Alpha":true,"ColorDepth":"float16","Codec":"{{codec}}","Reader":null,"Position":false,"Quality":81},
                      "Scope":["Atrium"],"Version":4,"Parts":["2"]
                    }]
                  }]
                }
                """;
            await File.WriteAllTextAsync(path, json, TestContext.Current.CancellationToken);

            QueueJob job = await QueueJob.Read(path).RunAsync(TestContext.Current.CancellationToken);

            Assert.Equal((9, "building.3dm"), (job.RhinoVersion, job.Copy));
            QueueJob.Entry entry = Assert.Single(job.Entries);
            Assert.Equal(Queued("Atrium") with { Extent = new(120, 80) }, entry.Queued);
            Assert.Equal(("out", "building", false), (entry.Folder, (string)entry.Stem, entry.Overwrite));
            QueueJob.Output output = Assert.Single(entry.Outputs);
            Assert.Equal((0, "exr", "float16", expected, true, 81), ((int)output.Frame, output.Target.FileFormat.Key, output.Target.ColorDepth.Key, output.Target.Codec.Key, output.Target.Alpha, output.Target.Quality));
            Assert.Equal(4, (int)output.Version.IfNone(static () => throw new InvalidOperationException("missing version")));
            Assert.Equal(["Atrium"], output.Scope.Map(static part => (string)part), StringComparer.Ordinal);
            Assert.Equal(["2"], output.Parts.Map(static part => (string)part), StringComparer.Ordinal);
            Assert.Equal(job, JsonSerializer.Deserialize(JsonSerializer.Serialize(job, QueueJob.s_info), QueueJob.s_info));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    // --- [DESTINATIONS_AND_RECOVERY]

    [Fact]
    public void PackagedJobLocationRequiresTheSameSavedDocumentAsItsRelativeOutput() {
        OutputFolder source = new OutputFolder.BesideDocument([NamePart.Create("renders")]);
        OutputFolder jobs = QueueTarget.Jobs(source);
        Option<string> saved = Some(Path.GetFullPath(Path.Join("project", "building.3dm")));

        Assert.Equal(Path.GetFullPath(Path.Join("project", "renders", "jobs")), jobs.Of(saved).ThrowIfFail());
        Expect.FailedReason(jobs.Of(None), RhinoReason.Missing);
    }

    [Fact]
    public void ObservedRequiresBothProcessIdentityAndALiveHeartbeat()
        => Assert.All(Seq<(bool SameStart, bool Ended, int Age, Func<int, RunState> Expected)>(
            (true, false, 9, static pid => new RunState.Active(pid)),
            (true, false, 10, static _ => new RunState.Crashed()),
            (false, false, 1, static _ => new RunState.Crashed()),
            (true, true, 30, static _ => new RunState.Idle())),
            static row => {
                DirectoryInfo folder = Directory.CreateTempSubdirectory();
                try {
                    using Process process = Process.GetCurrentProcess();
                    Instant started = process.StartTime.ToUniversalTime().ToInstant();
                    DateTimeOffset now = new(2026, 12, 1, 12, 0, 0, TimeSpan.Zero);
                    QueueProgress record = new(None, process.Id, row.SameStart ? started : started - NodaTime.Duration.FromSeconds(1), 1, NodaTime.Duration.Zero,
                        row.Ended ? Some(RunEnd.Stopped) : None, []);
                    QueueContext context = Context(folder, new FakeTimeProvider(now), static _ => IO.pure(unit));
                    Assert.IsType<RunState.Idle>(QueueProgress.Observed(context).Run().State);

                    QueueProgress.Write(context.Record, record).Run();
                    File.SetLastWriteTimeUtc(context.Record, now.AddSeconds(-row.Age).UtcDateTime);

                    Assert.Equal(row.Expected(process.Id), QueueProgress.Observed(context).Run().State);
                } finally {
                    folder.Delete(recursive: true);
                }
            });

    [Fact]
    public void CrashedPackagedWorkConsumesItsRetryBudgetThenRecordsFailureAndNotifiesOnce() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            using Process process = Process.GetCurrentProcess();
            Instant now = Instant.FromUnixTimeSeconds(1_000_000);
            Atom<Seq<QueueEvent>> notices = Atom(Seq<QueueEvent>());
            QueueContext context = Context(folder, new FakeTimeProvider(now.ToDateTimeOffset()), notice => IO.lift(() => ignore(notices.Swap(held => held.Add(notice)))));
            QueueProgress crashed = new(Some(Path.Join(folder.FullName, "job.json")), process.Id, now, 1, NodaTime.Duration.FromSeconds(2), None, []);
            QueueProgress.Write(context.Record, crashed).Run();

            Option<Relaunch> first = QueueRuns.Resumable(context).Run();
            Assert.Equal(Some(new Relaunch(Path.Join(folder.FullName, "job.json"), crashed with { Retries = 0 })), first);
            Assert.Equal(Some(crashed with { Retries = 0 }), QueueProgress.Read(context.Record).Run());
            Assert.Empty(notices.Value);

            Assert.True(QueueRuns.Resumable(context).Run().IsNone);
            Assert.Equal(Some(crashed with { Retries = 0, Ended = Some(RunEnd.Failed) }), QueueProgress.Read(context.Record).Run());
            Assert.Equal(new QueueEvent.RetriesExhausted(1), Assert.Single(notices.Value));
            Assert.True(QueueRuns.Resumable(context).Run().IsNone);
            Assert.Single(notices.Value);
        } finally {
            folder.Delete(recursive: true);
        }
    }

    // --- [FIXTURES]

    private static QueuedEntry Queued(string view) => new(Renders: true, RenderSettings.RenderingSources.NamedView, Some(view), new(120, 80));

    private static QueueContext Context(DirectoryInfo folder, TimeProvider clock, Func<QueueEvent, IO<Unit>> notify)
        => new(OutputPath.Of(Path.Join(folder.FullName, "progress.json")).ThrowIfFail(),
            IO.pure(new QueueSettings(1, NodaTime.Duration.FromSeconds(2), SampleEstimate: true, KeepAwake: false, ShutDownAfterSuccess: false, new QueueHeartbeat(NodaTime.Duration.FromSeconds(5), 2), new NoticeSettings(new Uri("https://example.invalid"), None))),
            clock, notify);
}
