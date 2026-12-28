using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.PlugIns;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class Studio(Fixtures fixtures) : ICollectionFixture<Studio>, IAsyncLifetime {
    public async ValueTask InitializeAsync() => _ = await RhinoHost.RunAsync(RhinoHost.Applied<DarkroomPlugIn>([.. Registered.Registration]));

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    internal static Workspace Room(RhinoDoc doc)
        => new(doc, EffectCatalog.Standard.Initial, None, LookLibrary.Empty, ViewList.Empty, new RunReading(None, new RenderFindings([]), []),
            DeliveryReading.Idle, new PictureReading(None), new WorkspaceView());

    internal static ViewRun Run(params Seq<(QueuedRender Entry, JobState State, int Saved)> views) {
        Guid submission = Guid.CreateVersion7();
        EncodedBytes grade = ViewWork.Encoded(EffectCatalog.Standard.Initial).ThrowIfFail();
        return new(submission, views.Map(view => {
            ViewWork work = new(submission, view.Entry, grade, OutputCapture.Default);
            JobProgress progress = new(Instant.FromUnixTimeSeconds(0), toSeq(Range(0, view.Saved)).Map(static index => new FrameReceipt(SequenceNumber.From(index).ToOption(), None)).Strict());
            return new ViewJob(ViewRendering.Program.Job(view.Entry.Label, view.Entry.Frames, work).ThrowIfFail() with {
                Id = Guid.CreateVersion7(),
                Submission = submission,
                State = view.State,
                Progress = Conversions.Present(view.Saved > 0, progress),
            }, work, []);
        }).Strict());
    }

    internal static JobState Rendering { get; } = new JobState.Rendering(new WorkerId(nameof(Studio), 1, Instant.FromUnixTimeSeconds(0)));

    internal static IO<Fixture<Seq<QueuedRender>>> Prints(Seq<QueuedRender> entries)
        => IO.lift(() => RhinoHost.OwnedFixture(entries, _ => KeptFrames.Drop(entries.Map(static entry => entry.Id)).OnMainThread));

    internal static IO<Unit> DisableAutoSave => Scopes.Changed(SupportOptions.AutoSaveRenderings, SupportOptions.SetAutoSaveRenderings, value: false);

    internal async Task<(RhinoDoc Document, CameraView Camera)> PhotographAsync(params Seq<QueuedRender> entries) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Prints(entries));
        CameraView camera = await RhinoHost.RunAsync((
            from disabled in DisableAutoSave
            from scene in IO.lift(() => {
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
                RhinoView active = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
                active.ActiveViewport.SetCameraLocations(new Point3d(1, -1, 2), new Point3d(12, -20, 8));
                return new RenderJob {
                    Renderer = new Renderer.Installed(PlugIn.IdFromName("Rhino Render")),
                    Size = Some<RenderSize>(new RenderSize.Fixed(new Size(96, 64))),
                    Overscan = 0.125,
                };
            })
            from included in ChannelRequest.Include(doc, toSeq(RenderGuide.Items).Map(static RenderChannel (role) => role.Channel))
            from stamp in DocumentStamp.Of(doc)
            from source in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from picture in scene.Run(doc, session =>
                (from view in session.Camera
                 from matched in IO.lift(() => Assert.InRange(view.Pose.Frame.Origin.DistanceTo(source.Pose.Frame.Origin), 0d, doc.ModelAbsoluteTolerance))
                 from frame in use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), session, view))
                 from saved in shots.MapM(entry => KeptFrames.Keep(entry.Id, 0, frame, 32, Some(stamp)))
                 select view).Bracket())
            select picture).OnMainThread);
        return (doc, camera);
    }
}
