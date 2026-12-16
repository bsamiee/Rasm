using System.Drawing;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry;
using Rhino.PlugIns;
using Xunit;

namespace Darkroom.Tests;

[CollectionDefinition]
public sealed class RenderCollection : ICollectionFixture<Studio>;

public sealed class Studio : IAsyncLifetime {
    public async ValueTask InitializeAsync() {
        string shell = Assert.IsType<string>(AppContext.GetData("RhinoPlugIn"));
        FilePath path = FilePath.From(shell).ThrowIfFail();
        _ = await RhinoHost.RunAsync(InstalledPlugIns.Load(new PlugInReference.Located(path), new LoadOptions()).OnMainThread);
    }

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    internal static IO<Fixture<Seq<QueuedRender>>> Prints(Seq<QueuedRender> entries)
        => IO.pure(new Fixture<Seq<QueuedRender>>(entries, _ => KeptFrames.Drop(entries.Map(static entry => entry.Id))));

    internal static IO<CameraView> Photograph(RhinoDoc doc, Seq<QueuedRender> entries)
        => from scene in IO.lift(() => {
               _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
               doc.Views.ActiveView.ActiveViewport.SetCameraLocations(Point3d.Origin, new Point3d(12, -20, 8));
               return new RenderJob {
                   Renderer = new Renderer.Installed(PlugIn.IdFromName("Rhino Render")),
                   Size = Some<RenderSize>(new RenderSize.Fixed(new Size(96, 64))),
                   Overscan = 0.125,
               };
           })
           from included in ChannelRequest.Include(doc, toSeq(GuideRole.Items).Map(static RenderChannel (role) => role.Channel))
           from stamp in DocumentEvents.Stamp(doc)
           from camera in scene.Run(doc, session =>
               (from view in new CameraSource.Rendered().Read(doc)
                from frame in use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), session, view))
                from saved in entries.MapM(entry => KeptFrames.Keep(entry.Id, 0, frame, 32, Some(stamp)))
                select view).Bracket())
           select camera;
}
