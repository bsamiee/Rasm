using System.Drawing;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry;
using Rhino.PlugIns;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

[CollectionDefinition]
public sealed class RenderCollection : ICollectionFixture<Studio>;

public sealed class Studio(Fixtures fixtures) : IAsyncLifetime {
    private bool _autoSave;

    public async ValueTask InitializeAsync()
        => _autoSave = await RhinoHost.RunAsync(
            from loaded in RhinoPlugIn.Load
            from prior in IO.lift(SupportOptions.AutoSaveRenderings).OnMainThread
            from disabled in when(prior, IO.lift(static () => SupportOptions.SetAutoSaveRenderings(b: false))).As().OnMainThread
            select prior);

    public async ValueTask DisposeAsync()
        => _ = await when(_autoSave, IO.lift(static () => SupportOptions.SetAutoSaveRenderings(b: true))).As().OnMainThread.RunAsync(CancellationToken.None);

    internal static DarkroomState Room(RhinoDoc doc)
        => new(doc, EffectCatalog.Standard.Initial, None, LookLibrary.Empty, RenderQueue.Empty, new RunReading(None, false, None, new RenderFindings([])),
            DeliveryReading.Idle, new PictureReading(None), new DarkroomView());

    internal static WorkItem<QueueJob, QueueProgress> Work(WorkStatus status, Seq<QueuedRender> shots, Option<QueueProgress> checkpoint = default) {
        QueueJob job = new(None, 1, shots, OutputCapture.Default, 9);
        Instant started = Instant.FromUnixTimeSeconds(0);
        return new(WorkId.Create(Guid.NewGuid()), job.Partition.ThrowIfFail(), status, job, checkpoint, None, None, 1, 3, 0, started, started, None);
    }

    internal static IO<Fixture<Seq<QueuedRender>>> Prints(Seq<QueuedRender> entries)
        => IO.pure(new Fixture<Seq<QueuedRender>>(entries, _ => KeptFrames.Drop(entries.Map(static entry => entry.Id))));

    internal async Task<(RhinoDoc Document, CameraView Camera)> PhotographAsync(params Seq<QueuedRender> entries) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Prints(entries));
        CameraView camera = await RhinoHost.RunAsync((
            from scene in IO.lift(() => {
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
                doc.Views.ActiveView.ActiveViewport.SetCameraLocations(new Point3d(1, -1, 2), new Point3d(12, -20, 8));
                return new RenderJob {
                    Renderer = new Renderer.Installed(PlugIn.IdFromName("Rhino Render")),
                    Size = Some<RenderSize>(new RenderSize.Fixed(new Size(96, 64))),
                    Overscan = 0.125,
                };
            })
            from included in ChannelRequest.Include(doc, toSeq(GuideRole.Items).Map(static RenderChannel (role) => role.Channel))
            from stamp in DocumentEvents.Stamp(doc)
            from picture in scene.Run(doc, session =>
                (from view in new CameraSource.Rendered().Read(doc)
                 from frame in use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), session, view))
                 from saved in shots.MapM(entry => KeptFrames.Keep(entry.Id, 0, frame, 32, Some(stamp)))
                 select view).Bracket())
            select picture).OnMainThread);
        return (doc, camera);
    }
}
