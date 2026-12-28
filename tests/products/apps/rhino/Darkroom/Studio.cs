using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Render.Queues;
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

    internal static IO<Unit> DisableAutoSave => Scopes.Changed(SupportOptions.AutoSaveRenderings, SupportOptions.SetAutoSaveRenderings, value: false);

    internal static QueuedRender Shot(string name) => QueuedRender.Of(new RenderView.Active()) with { Name = Some(name) };

    internal static QueuedRender Film(string name)
        => Shot(name) with {
            Series = Some(new AnimationSeries(new AnimationSequence(new AnimationKind.Orbit(Point3d.Origin, Vector3d.ZAxis, double.Tau), 4, None, None, None, AnimationQuality.Draft))),
        };

    internal static Workspace Room(RhinoDoc doc)
        => new(doc, EffectCatalog.Standard.Initial, None, LookLibrary.Empty, ViewList.Empty, new RunReading(None, new RenderFindings([]), []),
            DeliveryReading.Idle, new PictureReading(None), new WorkspaceView());

    internal static ViewRun Run(params Seq<(QueuedRender Entry, JobState State, int Saved)> views) {
        Guid submission = Guid.CreateVersion7();
        EncodedBytes grade = ViewWork.Encoded(EffectCatalog.Standard.Initial).ThrowIfFail();
        return new(submission, views.Map(view => {
            ViewWork work = new(submission, view.Entry, grade, OutputCapture.Default);
            Instant opened = Instant.FromUnixTimeSeconds(0);
            return new ViewJob(ViewRendering.Program.Job(view.Entry.Label, view.Entry.Frames, work).ThrowIfFail() with {
                Id = Guid.CreateVersion7(),
                Submission = submission,
                State = view.State,
                Started = Conversions.Present(view.Saved > 0, opened),
                Rendered = toSeq(Range(0, view.Saved)).Map(index => new QueuedFrame(SequenceNumber.From(index).ThrowIfFail(), new WorkerId("studio", 1, opened), opened)).Strict(),
            }, work, []);
        }).Strict());
    }

    internal static IO<Fixture<Seq<QueuedRender>>> Prints(params Seq<QueuedRender> entries)
        => IO.lift(() => RhinoHost.OwnedFixture(entries, _ => KeptFrames.Drop(entries.Map(static entry => entry.Id)).OnMainThread));

    internal static IO<GradedFrame> Opened(RhinoDoc doc, KeptGeneration kept, KeptSize? size = null)
        => KeptFrames.Find(doc, kept, size ?? KeptSize.Print).Bind(found => use(IO.lift(found.ToFin(Fault.Of(FinishingReason.Missing, kept)))));

    internal async Task<(FolderPath Folder, OutputCapture Capture)> PlacedAsync(params Seq<OutputTarget> targets) {
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        return (folder, new OutputCapture(targets, new OutputFolder.Absolute(folder), new Stem.Literal(NamePart.Create("Study")), Overwrite: false));
    }

    internal async Task<(RhinoDoc Document, CameraView Camera, Seq<KeptGeneration> Kept)> PhotographAsync(params Seq<QueuedRender> entries) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Prints(entries));
        (CameraView camera, Seq<KeptGeneration> kept) = await RhinoHost.RunAsync((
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
            from picture in scene.Run(doc, session =>
                (from view in session.Camera
                 from frame in use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), session, view))
                 from saved in shots.MapM(entry => KeptFrames.Save(entry.Id, SequenceNumber.MinValue, frame, 32, Some(stamp)))
                 select (View: view, Saved: saved)).Bracket())
            from printed in IO.lift(picture.View.Cropped(new Rectangle(12, 8, 96, 64)))
            select (printed, picture.Saved)).OnMainThread);
        return (doc, camera, kept);
    }
}
