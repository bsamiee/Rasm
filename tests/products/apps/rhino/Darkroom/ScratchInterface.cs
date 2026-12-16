using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.RegularExpressions;
using AppKit;
using CoreGraphics;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Foundation;
using Metal;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.PlugIns;
using Rhino.Render;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputRoute {
    ViewHandlers = 0,
    WindowEvents = 1,
    ApplicationEvents = 2,
    QueuedEvents = 3,
}

public enum RenderPath {
    Picture = 0,
    Night = 1,
}

public enum DepthRoute {
    Overlay = 0,
    Foreground = 1,
    Metal = 2,
}

// --- [PROBES] --------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ScratchInterface(Fixtures fixtures) {
    internal const string Root = "/private/tmp/claude-501/s/544295536387/scratchpad/darkroom-probes";

    // Sizes in points from design.md [04]: panel 292 wide inset 14, nine patches on a 26 high track, film 170 by 115, strip frames 64 high, chosen 168 wide, others 58
    private const float TrackWidth = 292f - 2f * 14f;
    private const float TrackHeight = 26f;
    private const float FilmWidth = 170f;
    private const float FilmHeight = 115f;
    private const float FrameHeight = 64f;
    private const float ChosenWidth = 168f;
    private const float FrameWidth = 58f;
    private const double FrameAt60 = 1000d / 60d;
    private const double FrameAt120 = 1000d / 120d;

    private static readonly TimeSpan s_gap = TimeSpan.FromMilliseconds(250);
    private static readonly Stroke s_backslash = new("\\", "\\", "\\", 42, 0xDC, default);
    private static readonly Stroke s_z = new("Option Z", "Ω", "z", 6, 0x5A, NSEventModifierMask.AlternateKeyMask);
    private static readonly Stroke s_option = new("Option", "", "", 58, 0x12, NSEventModifierMask.AlternateKeyMask);
    private static readonly Stroke s_escape = new("Escape", "\u001b", "\u001b", 53, 0x1B, default);
    private static readonly NSRunLoopMode[] s_modes = [NSRunLoopMode.Common, NSRunLoopMode.EventTracking, NSRunLoopMode.ModalPanel];
    private static int s_events;

    // --- [01] do panes and overlays move while the same Rhino renders

    [Theory]
    [InlineData(RenderPath.Picture)]
    [InlineData(RenderPath.Night)]
    public async Task PanesAndOverlaysWhileThisRhinoRenders(RenderPath path) {
        Journal journal = new("01-panes-and-overlays-while-rendering");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.High, furnished: true, crowd: 0));
            journal.Say($"case {path}: {(path is RenderPath.Picture ? "the Render tile, RunAct.Now through RenderJob" : "a night of one view, RunAct.Start(Here) through RenderBatch, which holds viewport redraw off")}; Rhino Render at High quality, viewport size; {await OnRhino(() => Described(view))}");
            Fin<string> ran = await Hosted(journal, async () => {
                ShownInterface<DarkroomState> shown = await RhinoHost.RunAsync(Viewed(doc));
                journal.Say($"Darkroom panes mounted: {await Panes(shown)}");
                string folder = Folder("01-night-files");
                _ = await RhinoHost.RunAsync(RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Probe", queue => queue with {
                    Entries = [QueuedRender.Of(new RenderView.Active())],
                    Output = OutputCapture.Default with { Folder = new OutputFolder.Absolute(FolderPath.From(folder).ThrowIfFail()), Overwrite = true },
                })).OnMainThread);
                Pulse pulse = await OnRhino(() => Pulse.Started(view, journal));
                await Task.Delay(TimeSpan.FromSeconds(3));
                pulse.Phase("rendering");
                Option<Guid> before = await LatestSession();
                long started = Stamp();
                Fin<Unit> asked = await RhinoHost.RunSafeAsync((path switch {
                    RenderPath.Picture => QueueRun.Act(doc, new RunAct.Now(QueuedRender.Of(new RenderView.Active()))),
                    RenderPath.Night => QueueRun.Act(doc, new RunAct.Start(new QueueTarget.Here())),
                }).OnMainThread);
                journal.Say($"render asked in {Since(started):0.0} ms: {asked.Match(Succ: static _ => "accepted", Fail: static error => $"refused, {error.Message}")}");
                Seq<(double At, int Samples)> passes = [];
                Seq<string> captured = [];
                bool seenRunning = false;
                Option<Guid> session = None;
                while (Since(started) < TimeSpan.FromMinutes(5).TotalMilliseconds) {
                    await Task.Delay(TimeSpan.FromMilliseconds(250));
                    session = session || (await LatestSession()).Filter(id => before != Some(id));
                    Option<(int Samples, int Most, string State)> read = await OnRhino(() => session.Bind(Passes));
                    passes = read.Map(held => passes.Add((Since(started), held.Samples))).IfNone(passes);
                    bool running = await Running(doc, path, session);
                    seenRunning |= running;
                    double at = Since(started);
                    captured = (captured.Count, at) switch {
                        (0, > 2000d) or (1, > 8000d) => captured.Add(await Captured(journal, view, shown, $"01-{path}-during-{captured.Count + 1}")),
                        _ => captured,
                    };
                    if (seenRunning && !running || !seenRunning && at > 30000d)
                        break;
                }
                journal.Say($"render seen running {seenRunning}, ended after {Since(started):0} ms; Rhino Render samples over time [{string.Join(", ", passes.Map(static row => row.Samples).Distinct().Map(sample => $"{sample} at {passes.Find(row => row.Samples == sample).Map(static row => row.At).IfNone(0d):0} ms"))}]");
                pulse.Phase("after");
                await Task.Delay(TimeSpan.FromSeconds(3));
                captured = captured.Add(await Captured(journal, view, shown, $"01-{path}-after"));
                string said = await OnRhino(pulse.Stopped);
                journal.Say(said);
                return "read the rendering row against idle: overlays per second near the heartbeat rate and gaps under 17 ms mean both move; overlays near zero or gaps of whole passes mean the strip and clock change once per pass";
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private static async Task<bool> Running(RhinoDoc doc, RenderPath path, Option<Guid> session)
        => path switch {
            RenderPath.Picture => await session.Match(
                Some: async id => (await RhinoHost.RunSafeAsync(RenderSession.Find(id).Bind(static found => found.Traverse(static held => held.State).As()).OnMainThread))
                    .Map(static state => state.Exists(static held => held.Status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Waiting))
                    .IfFail(false),
                None: static () => Task.FromResult(true)),
            RenderPath.Night => (await RhinoHost.RunSafeAsync(QueueRun.Reading.State(doc).Read.OnMainThread)).Map(static reading => reading.Running).IfFail(false),
        };

    // --- [02] can an overlay test depth, so a picture stays on surfaces

    [Fact]
    public async Task OverlayTestsDepth() {
        Journal journal = new("02-overlay-depth");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            Fin<string> ran = await Hosted(journal, async () => {
                (RhinoView view, Guid box, Mesh behind) = await OnRhino(() => {
                    RhinoView framed = Framed(doc, DefinedViewportProjection.Front, new BoundingBox(-10d, -5d, -10d, 10d, 5d, 10d));
                    Guid solid = doc.Objects.AddBrep(Brep.CreateFromBox(new BoundingBox(-2d, -1d, -2d, 2d, 1d, 2d)));
                    Mesh plane = Mesh.CreateFromPlane(new Plane(new Point3d(0d, 4d, 0d), Vector3d.XAxis, Vector3d.ZAxis), new Interval(-9d, 9d), new Interval(-9d, 9d), 1, 1);
                    framed.Redraw();
                    return (framed, solid, plane);
                });
                journal.Say($"Front view looks along +Y; a box spans x and z from -2 to 2 at y -1 to 1; a magenta plane stands behind it at y 4 for the RhinoCommon routes, and a magenta quad at a fixed depth covers the whole view for the Metal route. Depth works where magenta is gone over the box and present beside it. {await OnRhino(() => Described(view))}");
                DepthProbe probe = await OnRhino(() => new DepthProbe(doc, behind) { Enabled = true });
                Seq<DisplayModeDescription> modes = await OnRhino(static () => toSeq(DisplayModeDescription.GetDisplayModes()).Filter(static mode => mode.Id != DisplayModeDescription.RaytracedId).Strict());
                Seq<(MTLCompareFunction Compare, float Depth)> sweep = Seq(MTLCompareFunction.Less, MTLCompareFunction.Greater)
                    .Bind(compare => Seq(0.0001f, 0.1f, 0.5f, 0.9f, 0.99f, 0.9999f).Map(depth => (compare, depth))).Strict();
                Seq<(DepthRoute Route, MTLCompareFunction Compare, float Depth)> rows =
                    Seq<(DepthRoute Route, MTLCompareFunction Compare, float Depth)>((DepthRoute.Overlay, MTLCompareFunction.Always, 0f), (DepthRoute.Foreground, MTLCompareFunction.Always, 0f)) + sweep.Map(static row => (Route: DepthRoute.Metal, Compare: row.Compare, Depth: row.Depth));
                foreach (DisplayModeDescription mode in modes) {
                    foreach ((DepthRoute route, MTLCompareFunction compare, float depth) in rows) {
                        string shot = (string.Equals(mode.EnglishName, "Shaded", StringComparison.Ordinal), route, depth) switch {
                            (true, DepthRoute.Metal, 0.5f) => $"02-Shaded-Metal-{compare}",
                            (true, DepthRoute.Overlay or DepthRoute.Foreground, _) => $"02-Shaded-{route}",
                            _ => "",
                        };
                        _ = await OnRhino(() => {
                            (probe.Route, probe.Compare, probe.Depth) = (route, compare, depth);
                            view.ActiveViewport.DisplayMode = mode;
                            view.Redraw();
                            return unit;
                        });
                        _ = await RhinoHost.RunAsync(MainLoop.Turn);
                        journal.Say(await OnRhino(() => DepthRead(view, mode, route, compare, depth, probe, shot)));
                    }
                }
                _ = await OnRhino(() => {
                    probe.Enabled = false;
                    _ = doc.Objects.Delete(box, quiet: true);
                    doc.Views.Redraw();
                    return unit;
                });
                return "Metal rows: a depth at which one compare clears magenta over the box but keeps it beside means the overlay encoder holds Rhino's scene depth; magenta everywhere or nowhere at every depth means it does not, and the picture stands as a plane at its camera";
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private static string DepthRead(RhinoView view, DisplayModeDescription mode, DepthRoute route, MTLCompareFunction compare, float depth, DepthProbe probe, string shot) {
        RhinoViewport port = view.ActiveViewport;
        using Bitmap? frame = view.DisplayPipeline.FrameBuffer;
        if (frame is null)
            return $"{mode.EnglishName} {route}: no frame buffer";
        Shot taken = Shot.Of(frame);
        double scale = taken.Width / (double)port.Size.Width;
        Rectangle over = Projected(port, new BoundingBox(-1.2d, -1d, -1.2d, 1.2d, 1d, 1.2d), scale);
        Rectangle beside = Projected(port, new BoundingBox(4d, 4d, 4d, 7d, 4d, 7d), scale);
        string saved = shot.Length switch {
            0 => "",
            _ => $"; capture {Saved(frame, shot)}",
        };
        return $"{mode.EnglishName} {route}{(route is DepthRoute.Metal ? $" compare {compare} depth {depth}" : "")}: magenta over the box {taken.Magenta(over):P1}, beside it {taken.Magenta(beside):P1}; {probe.Taken()}{saved}";
    }

    // --- [03] does a click reach an object under the picture

    [Theory]
    [InlineData(InputRoute.ViewHandlers)]
    [InlineData(InputRoute.WindowEvents)]
    [InlineData(InputRoute.ApplicationEvents)]
    [InlineData(InputRoute.QueuedEvents)]
    public async Task ClickReachesTheObjectUnderThePicture(InputRoute route) {
        Journal journal = new("03-click-under-picture");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                Standing standing = await Stood(journal, doc, view, $"03-{route}");
                (Point2d sofa, Point2d ground) = await OnRhino(() => (view.ActiveViewport.WorldToClient(new Point3d(0d, 0d, 5d)), view.ActiveViewport.WorldToClient(new Point3d(-20d, 20d, 0d))));
                foreach ((string label, Point2d at) in Seq(("the sofa sphere at the view's middle", sofa), ("the ground far behind", ground))) {
                    _ = await OnRhino(() => {
                        _ = doc.Objects.UnselectAll();
                        doc.Views.Redraw();
                        return unit;
                    });
                    Hooks hooks = await OnRhino(() => new Hooks(journal));
                    string ended = await Played(journal, doc, view, route, [
                        Pointed($"move onto {label}", view, route, Pointing.Move, at),
                        Pointed("press", view, route, Pointing.Down, at),
                        Pointed("release", view, route, Pointing.Up, at)]);
                    journal.Say(await OnRhino(() => {
                        _ = hooks.Released();
                        string selected = string.Join(", ", doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false).Select(static found => found.Attributes.Name ?? found.ShortDescription(plural: false)));
                        return $"{route}, click on {label}: selected [{(selected.Length is 0 ? "nothing" : selected)}]; the script ended with {ended}";
                    }));
                }
                journal.Say($"picture still stands after the clicks: {await OnRhino(() => Shot.Of(view).Differed(standing.Bare)):0.000} mean difference from the bare model (it read {standing.Difference:0.000} when it first stood)");
                return "the sofa row naming Sofa means a click goes through the picture to Rhino's own selection; nothing selected means Darkroom selects by the object id of the pixel";
            });
            journal.Say(Outcome(ran));
            journal.Say("person: in Rhino with Darkroom open and a picture standing in Perspective, click an object you see in the picture; look for Rhino's yellow selection on that object and its name in the command line");
        } finally {
            journal.Flush();
        }
    }

    // --- [04] do object and material channels name document objects, blocks included

    [Fact]
    public async Task ChannelsNameDocumentObjects() {
        Journal journal = new("04-object-and-material-channels");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            (RhinoView view, Seq<Target> targets) = await OnRhino(() => {
                RhinoView staged = Staged(doc, AntialiasLevel.Draft, furnished: false, crowd: 0);
                Seq<Target> built = Assembled(doc, journal);
                RhinoViewport port = staged.ActiveViewport;
                _ = port.ChangeToPerspectiveProjection(targetDistance: 30d, symmetricFrustum: true, lensLength: 50d);
                port.SetCameraLocations(new Point3d(3d, 0d, 1d), new Point3d(3d, -34d, 9d));
                staged.Redraw();
                return (staged, built);
            });
            Fin<string> ran = await Hosted(journal, async () => {
                _ = await RhinoHost.RunAsync(ChannelRequest.Include(doc, toSeq(GuideRole.Items).Map(static RenderChannel (role) => role.Channel)).OnMainThread);
                return await RhinoHost.RunAsync(new RenderJob { Renderer = new Renderer.Installed(RhinoRender) }.Run(doc, session =>
                    (from run in DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty)
                     from camera in new CameraSource.Rendered().Read(doc)
                     from graded in use(GradedFrame.Open(run, session, camera))
                     from read in IO.lift(() => Sampled(journal, doc, view, graded, targets))
                     from pictures in Seq<(RenderWindow.StandardChannels Channel, string Name)>((RenderWindow.StandardChannels.ObjectIds, "04-object-ids"), (RenderWindow.StandardChannels.MaterialIds, "04-material-ids"))
                         .MapM(row => (from texture in use(graded.Shown(new RenderChannel.Standard(row.Channel), graded.Extent))
                                       from image in RenderPicture.Read(texture.Texture, new SKSizeI(graded.Extent.Width, graded.Extent.Height))
                                       select Png(image, row.Name)).Bracket()
                             .Catch(static _ => true, error => IO.pure($"{row.Name} not drawn: {error.Message}")))
                     select $"{read}; channel pictures {string.Join(", ", pictures)}").Bracket()));
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private sealed record Target(string Name, Point3d At, Guid TopLevel, Option<Guid> Part, string Expected);

    private static Seq<Target> Assembled(RhinoDoc doc, Journal journal) {
        int stone = doc.Materials.Add(new Rhino.DocObjects.Material { Name = "Stone", DiffuseColor = Color.FromArgb(150, 140, 130) });
        int brass = doc.Materials.Add(new Rhino.DocObjects.Material { Name = "Brass", DiffuseColor = Color.FromArgb(200, 160, 60) });
        int glass = doc.Materials.Add(new Rhino.DocObjects.Material { Name = "Lit glass", DiffuseColor = Color.FromArgb(220, 230, 255) });
        int walls = doc.Layers.Add(new Layer { Name = "Walls", RenderMaterialIndex = stone });
        ObjectAttributes Attributed(string name, ObjectMaterialSource source, int material, int layer)
            => new() { Name = name, MaterialSource = source, MaterialIndex = material, LayerIndex = layer };
        Guid wall = doc.Objects.AddBrep(Brep.CreateFromBox(new BoundingBox(-12d, -1d, 0d, -8d, 1d, 4d)), Attributed("Wall", ObjectMaterialSource.MaterialFromLayer, -1, walls));
        Guid sofa = doc.Objects.AddSphere(new Sphere(new Point3d(-3d, 0d, 1.5d), 1.5d), Attributed("Sofa", ObjectMaterialSource.MaterialFromObject, brass, 0));
        int pendant = doc.InstanceDefinitions.Add("Pendant", "probe block", Point3d.Origin,
            [new Cylinder(new Circle(new Plane(new Point3d(-0.8d, 0d, 0d), Vector3d.ZAxis), 0.5d), 2d).ToBrep(capBottom: true, capTop: true), new Sphere(new Point3d(0.8d, 0d, 1d), 0.6d).ToBrep()],
            [Attributed("Pendant glass", ObjectMaterialSource.MaterialFromObject, glass, 0), Attributed("Pendant shade", ObjectMaterialSource.MaterialFromParent, -1, 0)]);
        Guid pendantId = doc.InstanceDefinitions[pendant].Id;
        int cluster = doc.InstanceDefinitions.Add("Cluster", "nested probe block", Point3d.Origin,
            [new InstanceReferenceGeometry(pendantId, Transform.Identity), Brep.CreateFromBox(new BoundingBox(2d, -0.5d, 0d, 3d, 0.5d, 1d))],
            [Attributed("Cluster pendant", ObjectMaterialSource.MaterialFromParent, -1, 0), Attributed("Cluster box", ObjectMaterialSource.MaterialFromParent, -1, 0)]);
        Guid first = doc.Objects.AddInstanceObject(pendant, Transform.Translation(3d, 0d, 0d), Attributed("Pendant A", ObjectMaterialSource.MaterialFromObject, brass, 0));
        Guid second = doc.Objects.AddInstanceObject(pendant, Transform.Translation(8d, 0d, 0d), Attributed("Pendant B", ObjectMaterialSource.MaterialFromLayer, -1, walls));
        Guid nested = doc.Objects.AddInstanceObject(cluster, Transform.Translation(14d, 0d, 0d), Attributed("Cluster", ObjectMaterialSource.MaterialFromObject, glass, 0));
        Option<Guid> Part(int definition, int index) => Optional(doc.InstanceDefinitions[definition].GetObjects()).Bind(parts => toSeq(parts).At(index)).Map(static part => part.Id);
        journal.Say($"materials Stone {stone}, Brass {brass}, Lit glass {glass}; layer Walls takes Stone; Pendant holds a glass cylinder by object and a shade by parent; Cluster nests a Pendant and a box by parent; render material ids by table index: {string.Join(", ", Seq(stone, brass, glass).Map(index => $"{doc.Materials[index].Name} {doc.Materials[index].RenderMaterialInstanceId}"))}");
        return [
            new("Wall, by layer", new Point3d(-10d, -1d, 2d), wall, None, "Wall, Stone"),
            new("Sofa, by object", new Point3d(-3d, -1.5d, 1.5d), sofa, None, "Sofa, Brass"),
            new("Pendant A glass, by object inside the block", new Point3d(2.2d, -0.5d, 1d), first, Part(pendant, 0), "Pendant A, Lit glass"),
            new("Pendant A shade, by parent", new Point3d(3.8d, -0.6d, 1d), first, Part(pendant, 1), "Pendant A, Brass"),
            new("Pendant B glass", new Point3d(7.2d, -0.5d, 1d), second, Part(pendant, 0), "Pendant B, Lit glass"),
            new("Pendant B shade, parent by layer", new Point3d(8.8d, -0.6d, 1d), second, Part(pendant, 1), "Pendant B, Stone"),
            new("Cluster's pendant glass, two blocks deep", new Point3d(13.2d, -0.5d, 1d), nested, Part(pendant, 0), "Cluster, Lit glass"),
            new("Cluster's pendant shade, parent of parent", new Point3d(14.8d, -0.6d, 1d), nested, Part(pendant, 1), "Cluster, Lit glass"),
            new("Cluster box, by parent", new Point3d(16.5d, -0.5d, 0.5d), nested, Part(cluster, 1), "Cluster, Lit glass"),
        ];
    }

    private static string Sampled(Journal journal, RhinoDoc doc, RhinoView view, GradedFrame graded, Seq<Target> targets) {
        RhinoViewport port = view.ActiveViewport;
        journal.Say($"render {graded.Extent.Width}x{graded.Extent.Height}, channels [{string.Join(", ", graded.Channels.Map(static channel => channel.ToString()))}], view {port.Size.Width}x{port.Size.Height}");
        string Named(Option<Guid> id)
            => id.Match(
                Some: held => Optional(doc.Objects.FindId(held)).Map(found => $"{found.Attributes.Name ?? found.ShortDescription(plural: false)} ({(found.IsInstanceDefinitionGeometry ? "a block definition part" : "a document object")})")
                    .IfNone(() => Optional(doc.RenderMaterials.Find(held)).Map(static material => $"material {material.DisplayName}")
                        .IfNone(() => Optional(doc.Materials.FindId(held)).Map(static material => $"material {material.Name}").IfNone($"{held} which names nothing in the document"))),
                None: static () => "none");
        int named = 0;
        foreach (Target target in targets) {
            Point2d client = port.WorldToClient(target.At);
            UnitPoint at = new(Fraction.Clamped((float)(client.X / port.Size.Width)), Fraction.Clamped((float)(client.Y / port.Size.Height)));
            Option<FrameSample> sample = graded.At(at);
            Option<Guid> objectId = sample.Bind(static held => held.Object);
            Option<Guid> materialId = sample.Bind(static held => held.Material);
            string raw = Safely(() => {
                Rectangle pixel = new((int)((float)at.X * (graded.Extent.Width - 1)), (int)((float)at.Y * (graded.Extent.Height - 1)), 1, 1);
                float[,] objects = graded.Read(RenderWindow.StandardChannels.ObjectIds, Some(pixel)).Run().ToArray();
                float[,] materials = graded.Read(RenderWindow.StandardChannels.MaterialIds, Some(pixel)).Run().ToArray();
                return $"raw object channel {objects[0, 0]}, raw material channel {materials[0, 0]}";
            });
            string relation = objectId.Match(
                Some: id => id == target.TopLevel ? "the top-level object the person clicks" : target.Part.Exists(part => part == id) ? "the part inside the block definition" : "another id",
                None: static () => "no id");
            named += objectId.Exists(id => id == target.TopLevel) ? 1 : 0;
            journal.Say($"{target.Name}, expected {target.Expected}: object {Named(objectId)}, which is {relation}; material {Named(materialId)}; {raw}");
        }
        return $"{named} of {targets.Count} points name the top-level document object";
    }

    // --- [05] does a region render join a kept frame with no seam

    [Theory]
    [InlineData(RegionOutput.Window, false)]
    [InlineData(RegionOutput.Viewport, false)]
    [InlineData(RegionOutput.Enlarged, false)]
    [InlineData(RegionOutput.Window, true)]
    public async Task RegionRenderJoinsAKeptFrame(RegionOutput output, bool moved) {
        Journal journal = new("05-region-seam");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string label = $"05-{output}-{(moved ? "sofa-moved" : "unchanged")}";
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Good, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                UnitRect area = new(new UnitPoint(Fraction.Clamped(0.35f), Fraction.Clamped(0.3f)), new UnitPoint(Fraction.Clamped(0.65f), Fraction.Clamped(0.7f)));
                long fullStarted = Stamp();
                Lighted kept = await RhinoHost.RunAsync(Lit(doc, new RenderJob { Renderer = new Renderer.Installed(RhinoRender), Size = Some<RenderSize>(new RenderSize.Viewport()) }));
                double full = Since(fullStarted);
                string change = moved
                    ? await OnRhino(() => Optional(doc.Objects.FindByFilter(new ObjectEnumeratorSettings { NameFilter = "Sofa" })).Bind(static found => toSeq(found).Head)
                        .Map(sofa => doc.Objects.Transform(sofa.Id, Transform.Translation(1.5d, 0d, 0d), deleteOriginal: true) != Guid.Empty ? "sofa moved 1.5 to the right inside the region" : "sofa move refused")
                        .IfNone("no sofa found to move"))
                    : "nothing changed between the renders";
                long regionStarted = Stamp();
                Lighted region = await RhinoHost.RunAsync(Lit(doc, new RenderJob {
                    Renderer = new Renderer.Installed(RhinoRender),
                    Size = Some<RenderSize>(new RenderSize.Viewport()),
                    Start = new RenderStart.Region(new ViewportTarget.Active(), new RenderRegion.Share(area), output),
                }));
                double part = Since(regionStarted);
                journal.Say($"{label}: whole frame {kept.Width}x{kept.Height} in {full:0} ms, data window {kept.Window}; {change}; region output {output} gave a frame {region.Width}x{region.Height}, data window {region.Window}, in {part:0} ms ({part / full:P0} of the whole)");
                return Joined(kept, region, area, label);
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private sealed record Lighted(int Width, int Height, float[,] Rgba, Rectangle Window) {
        public double Light(int x, int y) => 0.2126d * Rgba[y, x * 4] + 0.7152d * Rgba[y, x * 4 + 1] + 0.0722d * Rgba[y, x * 4 + 2];
    }

    private static IO<Lighted> Lit(RhinoDoc doc, RenderJob job)
        => job.Run(doc, session =>
            (from run in DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty)
             from camera in new CameraSource.Rendered().Read(doc)
             from graded in use(GradedFrame.Open(run, session, camera))
             from read in graded.Read(RenderWindow.StandardChannels.RGBA)
             select new Lighted(graded.Extent.Width, graded.Extent.Height, read.ToArray(), session.DataWindow)).Bracket());

    private static string Joined(Lighted kept, Lighted region, UnitRect area, string label) {
        Rectangle box = Rectangle.FromLTRB((int)((float)area.Low.X * kept.Width), (int)((float)area.Low.Y * kept.Height), (int)((float)area.High.X * kept.Width), (int)((float)area.High.Y * kept.Height));
        Option<System.Drawing.Point> offset = (region.Width, region.Height) switch {
            var (width, height) when width == kept.Width && height == kept.Height => Some(System.Drawing.Point.Empty),
            var (width, height) when width == box.Width && height == box.Height => Some(new System.Drawing.Point(-box.X, -box.Y)),
            _ => None,
        };
        return offset.Match(
            None: () => $"{label}: the region frame is {region.Width}x{region.Height}, neither the whole {kept.Width}x{kept.Height} nor the box {box.Width}x{box.Height}, so no seam was measured",
            Some: shift => {
                double Inside(int x, int y) => region.Light(x + shift.X, y + shift.Y);
                const double Floor = 1e-3d;
                double Stops(double a, double b) => double.Abs(double.Log2((a + Floor) / (b + Floor)));
                Seq<(int X, int Y)> interior = toSeq(Enumerable.Range(box.Top + 2, box.Height - 4)).Bind(y => toSeq(Enumerable.Range(box.Left + 2, box.Width - 4)).Map(x => (x, y))).Strict();
                double noise = Enumerable.Average(interior, at => double.Abs(Inside(at.X, at.Y) - kept.Light(at.X, at.Y)));
                double noiseStops = Enumerable.Average(interior, at => Stops(Inside(at.X, at.Y), kept.Light(at.X, at.Y)));
                Seq<((int X, int Y) In, (int X, int Y) Out)> edge =
                    toSeq(Enumerable.Range(box.Left, box.Width)).Bind(x => Seq<((int X, int Y) In, (int X, int Y) Out)>(((x, box.Top), (x, box.Top - 1)), ((x, box.Bottom - 1), (x, box.Bottom))))
                    + toSeq(Enumerable.Range(box.Top, box.Height)).Bind(y => Seq<((int X, int Y) In, (int X, int Y) Out)>(((box.Left, y), (box.Left - 1, y)), ((box.Right - 1, y), (box.Right, y))));
                Seq<((int X, int Y) In, (int X, int Y) Out)> held = edge.Filter(pair => pair.Out.X >= 0 && pair.Out.Y >= 0 && pair.Out.X < kept.Width && pair.Out.Y < kept.Height).Strict();
                double joined = Enumerable.Average(held, pair => double.Abs(Inside(pair.In.X, pair.In.Y) - kept.Light(pair.Out.X, pair.Out.Y)));
                double natural = Enumerable.Average(held, pair => double.Abs(kept.Light(pair.In.X, pair.In.Y) - kept.Light(pair.Out.X, pair.Out.Y)));
                double joinedStops = Enumerable.Average(held, pair => Stops(Inside(pair.In.X, pair.In.Y), kept.Light(pair.Out.X, pair.Out.Y)));
                double naturalStops = Enumerable.Average(held, pair => Stops(kept.Light(pair.In.X, pair.In.Y), kept.Light(pair.Out.X, pair.Out.Y)));
                double outside = shift == System.Drawing.Point.Empty
                    ? Enumerable.Average(toSeq(Enumerable.Range(0, region.Height / 8)).Bind(y => toSeq(Enumerable.Range(0, region.Width / 8)).Map(x => (X: x * 8, Y: y * 8))).Filter(at => !box.Contains(at.X, at.Y)), at => region.Light(at.X, at.Y))
                    : double.NaN;
                float[,] composite = (float[,])kept.Rgba.Clone();
                interior.Iter(at => Enumerable.Range(0, 4).ToList().ForEach(channel => composite[at.Y, at.X * 4 + channel] = region.Rgba[at.Y + shift.Y, (at.X + shift.X) * 4 + channel]));
                held.Iter(pair => Enumerable.Range(0, 4).ToList().ForEach(channel => composite[pair.In.Y, pair.In.X * 4 + channel] = region.Rgba[pair.In.Y + shift.Y, (pair.In.X + shift.X) * 4 + channel]));
                string files = string.Join(", ", Seq(
                    Toned(kept.Rgba, kept.Width, kept.Height, 1f, $"{label}-kept"),
                    Toned(region.Rgba, region.Width, region.Height, 1f, $"{label}-region"),
                    Toned(composite, kept.Width, kept.Height, 1f, $"{label}-joined"),
                    Toned(Differenced(composite, kept.Rgba), kept.Width, kept.Height, 8f, $"{label}-difference-x8")));
                return $"{label}: across the region's edge the joined picture steps {joined:0.0000} in light ({joinedStops:0.000} stops) where the kept frame steps {natural:0.0000} ({naturalStops:0.000} stops), a seam of {joined - natural:+0.0000;-0.0000} ({joinedStops - naturalStops:+0.000;-0.000} stops); inside, the two renders differ by {noise:0.0000} ({noiseStops:0.000} stops), which is their noise; the region frame outside its box reads {outside:0.0000}; pictures {files}. A seam above the noise asks for the 32 pixel grown and faded edge";
            });
    }

    private static float[,] Differenced(float[,] first, float[,] second) {
        float[,] difference = new float[first.GetLength(0), first.GetLength(1)];
        for (int y = 0; y < first.GetLength(0); y++) {
            for (int x = 0; x < first.GetLength(1); x++)
                difference[y, x] = x % 4 == 3 ? 1f : float.Abs(first[y, x] - second[y, x]);
        }
        return difference;
    }

    // --- [06] does a held \ or Option Z reach Darkroom while the view has focus

    [Theory]
    [InlineData(InputRoute.ViewHandlers)]
    [InlineData(InputRoute.WindowEvents)]
    [InlineData(InputRoute.ApplicationEvents)]
    [InlineData(InputRoute.QueuedEvents)]
    public async Task HeldKeysReachDarkroom(InputRoute route) {
        Journal journal = new("06-held-keys");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                _ = await RhinoHost.RunAsync(Stacked(doc, static chain => Exposed(chain, 3f)));
                Standing standing = await Stood(journal, doc, view, $"06-{route}");
                Point2d middle = await OnRhino(() => new Point2d(view.ActiveViewport.Size.Width / 2d, view.ActiveViewport.Size.Height / 2d));
                Hooks hooks = await OnRhino(() => new Hooks(journal));
                Step Read(string moment) => new(moment, () => $"frame mean light {Shot.Of(view).Light:0.000} (bare model {standing.Bare.Light:0.000}, graded picture {standing.Shot.Light:0.000}); panes [{PanesNow(standing.Shown)}]; command line [{string.Join(" | ", RhinoApp.CapturedCommandWindowStrings(clearBuffer: true))}]");
                Step Waited() => new("wait for the picture", static () => "waited");
                _ = await OnRhino(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true).Length);
                string ended = await Played(journal, doc, view, route, [
                    Pointed("move to the view's middle", view, route, Pointing.Move, middle),
                    Read("before any key"),
                    Keyed("press \\ and hold it", view, route, s_backslash, KeyPhase.Down),
                    Waited(), Waited(), Waited(),
                    Read("while \\ is held, Plain should show the render as Rhino made it"),
                    Keyed("release \\", view, route, s_backslash, KeyPhase.Up),
                    Waited(), Waited(), Waited(),
                    Read("after \\ is released"),
                    Keyed("press Option", view, route, s_option, KeyPhase.Down),
                    Keyed("press Z with Option held", view, route, s_z, KeyPhase.Down),
                    Waited(), Waited(), Waited(),
                    Read("while Option Z is held, a Loupe pane should be mounted"),
                    Keyed("release Z", view, route, s_z, KeyPhase.Up),
                    Keyed("release Option", view, route, s_option, KeyPhase.Up),
                    Waited(), Waited(),
                    Read("after Option Z is released")]);
                _ = await OnRhino(hooks.Released);
                return $"{route}: the script ended with {ended}. Light changing while \\ is held and returning on release, and Loupe mounted only while Option Z is held, mean the keys reach Darkroom; unchanged readings mean the two words go in the rail's menu";
            });
            journal.Say(Outcome(ran));
            journal.Say("person: in Rhino with Darkroom open, a look that brightens the picture, and Perspective clicked once, hold \\ then hold Option Z; look for the render as Rhino made it while \\ is held and the loupe at the pointer while Option Z is held, each gone on release, and nothing typed into the command line");
        } finally {
            journal.Flush();
        }
    }

    // --- [07] does a right drag start while the picture stands, with Rhino's own orbit

    [Theory]
    [InlineData(InputRoute.ViewHandlers)]
    [InlineData(InputRoute.WindowEvents)]
    [InlineData(InputRoute.ApplicationEvents)]
    [InlineData(InputRoute.QueuedEvents)]
    public async Task RightDragOrbitsOverThePicture(InputRoute route) {
        Journal journal = new("07-right-drag-orbit");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                Standing standing = await Stood(journal, doc, view, $"07-{route}");
                (ViewportInfo saved, Point2d middle) = await OnRhino(() => (new ViewportInfo(view.ActiveViewport), new Point2d(view.ActiveViewport.Size.Width / 2d, view.ActiveViewport.Size.Height / 2d)));
                Hooks hooks = await OnRhino(() => new Hooks(journal));
                Seq<Step> drags = toSeq(Enumerable.Range(1, 8)).Map(index => Pointed($"right drag {index * 20} px right", view, route, Pointing.RightDrag, Shifted(middle, index * 20d, 0d))).Strict();
                string ended = await Played(journal, doc, view, route, [
                    Pointed("move to the view's middle", view, route, Pointing.Move, middle),
                    Pointed("right press", view, route, Pointing.RightDown, middle),
                    .. drags,
                    Pointed("right release", view, route, Pointing.RightUp, Shifted(middle, 160d, 0d))]);
                string read = await OnRhino(() => {
                    _ = hooks.Released();
                    RhinoViewport port = view.ActiveViewport;
                    double turned = Vector3d.VectorAngle(saved.CameraDirection, port.CameraDirection) * 180d / double.Pi;
                    string capture = Saved(view.DisplayPipeline.FrameBuffer, $"07-{route}-after-drag");
                    return $"camera turned {turned:0.00} degrees and moved {saved.CameraLocation.DistanceTo(port.CameraLocation):0.000} units; frame differs from the standing picture by {Shot.Of(view).Differed(standing.Shot):0.000} and from the bare model by {Shot.Of(view).Differed(standing.Bare):0.000}; capture {capture}";
                });
                _ = await OnRhino(() => {
                    _ = view.ActiveViewport.SetViewProjection(saved, updateTargetLocation: true);
                    view.Redraw();
                    return unit;
                });
                return $"{route}: {read}; the script ended with {ended}. A turn above zero means Rhino's own orbit starts over the standing picture; zero means Darkroom reads the camera and draws, never orbits";
            });
            journal.Say(Outcome(ran));
            journal.Say("person: in Rhino with Darkroom open and a picture standing in Perspective, right drag across the picture; look for Rhino's orbit starting at once with the bare model where the picture left, and whether the picture comes back when Esc or Back returns the camera");
        } finally {
            journal.Flush();
        }
    }

    // --- [08] how long do nine patches, six frames, and one film take at their sizes

    [Fact]
    public async Task NinePatchesSixFramesOneFilm() {
        Journal journal = new("08-small-picture-costs");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                _ = await RhinoHost.RunAsync(Stacked(doc, static chain => Exposed(chain, 0.5f).Bind(exposed => exposed.Applied(
                    new EffectEdit.Insert(Kind<Bloom>() with { Id = Guid.CreateVersion7() }),
                    new EffectEdit.Insert(Kind<FilmGrain>() with { Id = Guid.CreateVersion7() })))));
                Standing standing = await Stood(journal, doc, view, "08");
                DarkroomState room = (await RhinoHost.RunAsync(DarkroomState.Of(doc).Read.OnMainThread)).Head.IfNone(static () => throw new InvalidOperationException("Darkroom read no state"));
                GradedFrame frame = room.Picture.Frame.IfNone(static () => throw new InvalidOperationException("no graded frame stands after the render"));
                double scale = await OnRhino(() => Scaled(view));
                SKSizeI Pixels(float width, float height) => new((int)float.Round(width * (float)scale), (int)float.Round(height * (float)scale));
                journal.Say($"source frame {frame.Extent.Width}x{frame.Extent.Height}, backing scale {scale}; sizes in pixels: patch {Pixels(TrackWidth / 9f, TrackHeight)}, chosen frame {Pixels(ChosenWidth, FrameHeight)}, frame {Pixels(FrameWidth, FrameHeight)}, film {Pixels(FilmWidth, FilmHeight)}; stack [{string.Join(", ", room.Stack.Effects.Map(static effect => effect.Kind.Name))}]");
                Seq<Effect> probed = room.Stack.Effects.Filter(static effect => effect is Effect<SceneExposure> or Effect<Bloom> or Effect<FilmGrain>).Strict();
                foreach (Effect effect in probed) {
                    Seq<Fin<EffectChain>> steps = effect.Kind.Around(effect, 9).Map(step => room.Stack.Applied(new EffectEdit.Replace(step))).Strict();
                    Seq<double> patches = await Rounds(5, () => steps.Map(chain => RenderPicture.Of(room, chain, Pixels(TrackWidth / 9f, TrackHeight)).Map(static image => Dropped(image))));
                    Seq<double> whole = await Rounds(3, () => steps.Map(chain => IO.lift(chain).Bind(held => frame.Run(held, frame.Extent, [])).Map(static ran => Dropped(ran.Picture))));
                    Seq<double> film = await Rounds(5, () => Seq(RenderPicture.Film(room, effect, Pixels(FilmWidth, FilmHeight)).Map(static image => Dropped(image))));
                    journal.Say($"{effect.Kind.Name}: nine patches as small whole pictures take {Median(patches):0.0} ms median ({Most(patches):0.0} slowest, first round {patches.Head.IfNone(0d):0.0}); nine runs at the source size, the cost of cutting a spot after the chain, take {Median(whole):0.0} ms; one film takes {Median(film):0.0} ms ({Most(film):0.0} slowest); one frame lasts {FrameAt60:0.0} ms at 60 Hz and {FrameAt120:0.0} ms at 120 Hz");
                }
                Seq<Look> looks = room.Looks.Looks.Take(6).Strict();
                Seq<double> frames = await Rounds(5, () => looks.Map((look, index) => RenderPicture.Of(room, look.On(room.Stack), index is 0 ? Pixels(ChosenWidth, FrameHeight) : Pixels(FrameWidth, FrameHeight)).Map(static image => Dropped(image))));
                journal.Say($"six strip frames of looks [{string.Join(", ", looks.Map(static look => look.Name))}], one chosen and five narrow, take {Median(frames):0.0} ms median ({Most(frames):0.0} slowest); drawn 4 a frame they need {double.Ceiling(Median(frames) / 6d * 4d / FrameAt60):0} frames of 60 Hz per 4");
                SKImage sample = await RhinoHost.RunAsync(RenderPicture.Of(room, room.Stack.Applied(), Pixels(ChosenWidth, FrameHeight)));
                journal.Say($"a chosen frame as drawn: {Png(sample, "08-chosen-frame")}; standing picture differed from bare by {standing.Difference:0.000}");
                return "patches under one frame mean they follow the hand; above it, patches draw at rest and the needle alone moves while held";
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private static async Task<Seq<double>> Rounds(int count, Func<Seq<IO<Unit>>> pictures) {
        Seq<double> rounds = [];
        for (int round = 0; round < count; round++) {
            long started = Stamp();
            foreach (IO<Unit> picture in pictures())
                _ = await RhinoHost.RunAsync(picture);
            rounds = rounds.Add(Since(started));
        }
        return rounds;
    }

    // --- [09] does a second Rhino open a job with no window in front

    [Fact]
    public async Task SecondRhinoOpensAJob() {
        Journal journal = new("09-second-rhino-job");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            _ = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                string folder = Folder("09-job");
                OutputFolder output = new OutputFolder.Absolute(FolderPath.From(folder).ThrowIfFail());
                _ = await RhinoHost.RunAsync(RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Probe", queue => queue with {
                    Entries = [QueuedRender.Of(new RenderView.Active())],
                    Output = OutputCapture.Default with { Folder = output, Overwrite = true },
                })).OnMainThread);
                RenderQueue queue = (await RhinoHost.RunAsync(RenderQueue.Of(doc).Read.OnMainThread)).Head.IfNone(RenderQueue.Empty);
                QueueJob job = await RhinoHost.RunAsync(QueueJob.Of(doc, queue).OnMainThread);
                (QueueJob packed, FilePath file) = await RhinoHost.RunAsync(job.Packed(doc, QueueTarget.Jobs(output), new Stem.Literal(NamePart.From("darkroom-probe").ThrowIfFail())).OnMainThread);
                Fin<QueueJob> reread = await RhinoHost.RunSafeAsync(QueueJob.Read(file));
                string macro = Macro.Of(QueueCommands.RenderJob).Text.IfFail(static error => $"(macro refused: {error.Message})");
                journal.Say($"job written to {file.To()} with model {packed.Model.Map(static model => model.To()).IfNone("none")}, {packed.Entries.Count} view, reads back {reread.Match(Succ: static held => $"with {held.Entries.Count} view", Fail: static error => $"refused, {error.Message}")}; output goes to {folder}");
                return $"person: quit this test and every Rhino, install Darkroom (nx install Darkroom), bring another app to the front, then run  open -n -g -a \"Rhino 9\" --args -nosplash \"-runscript={macro} \\\"{file.To()}\\\"\"  and look for files appearing in {folder} while Rhino stays behind, with no window, dialog, or Dock bounce coming forward; a prompt or a window in front means the job waits for a person, as a file";
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    // --- [10] does a technical capture of a view finish within a frame

    [Theory]
    [InlineData(0)]
    [InlineData(600)]
    public async Task TechnicalCaptureWithinAFrame(int crowd) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Journal journal = new("10-technical-capture");
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.Draft, furnished: true, crowd: crowd));
            double scale = await OnRhino(() => Scaled(view));
            System.Drawing.Size Pixels(double width, double height) => new((int)double.Round(width * scale), (int)double.Round(height * scale));
            System.Drawing.Size whole = await OnRhino(() => view.ActiveViewport.Size);
            Seq<(string Name, System.Drawing.Size Size)> sizes = [
                ("narrow strip frame", Pixels(FrameWidth, FrameHeight)),
                ("chosen strip frame", Pixels(ChosenWidth, FrameHeight)),
                ("wall cell of four views", Pixels(whole.Width / 2d, whole.Height / 2d)),
                ("whole view", Pixels(whole.Width, whole.Height)),
            ];
            Seq<DisplayModeDescription> modes = await OnRhino(static () => toSeq(DisplayModeDescription.GetDisplayModes())
                .Filter(static mode => mode.EnglishName is "Technical" or "Pen" or "Wireframe" or "Shaded" or "Arctic").Strict());
            journal.Say($"{crowd} boxes beside the staged model, {await OnRhino(() => doc.Objects.Count)} objects; backing scale {scale}; modes [{string.Join(", ", modes.Map(static mode => mode.EnglishName))}]; on Rhino's main thread, one capture warms each pair then eight are timed");
            foreach (DisplayModeDescription mode in modes) {
                foreach ((string name, System.Drawing.Size size) in sizes) {
                    journal.Say(await OnRhino(() => {
                        _ = Safely(() => {
                            using Bitmap? warm = view.CaptureToBitmap(size, mode);
                            return "";
                        });
                        Seq<double> times = toSeq(Enumerable.Range(0, 8).Select(_ => {
                            long started = Stamp();
                            using Bitmap? taken = view.CaptureToBitmap(size, mode);
                            return Since(started);
                        })).Strict();
                        string capture = (mode.EnglishName, name) switch {
                            ("Technical", "chosen strip frame" or "wall cell of four views") => $"; capture {Saved(view.CaptureToBitmap(size, mode), $"10-{crowd}-technical-{name.Replace(' ', '-')}")}",
                            _ => "",
                        };
                        return $"{mode.EnglishName}, {name} {size.Width}x{size.Height}: {Median(times):0.0} ms median, {Most(times):0.0} slowest{capture}";
                    }));
                }
            }
            journal.Say($"a {FrameAt60:0.0} ms frame at 60 Hz or {FrameAt120:0.0} ms at 120 Hz: Technical strip frames under it can be captured on the main thread as views change; above it, line drawings come from a thread and names stand first");
        } finally {
            journal.Flush();
        }
    }

    // --- [11] can a render pause after a pass and go on an hour later

    [Theory]
    [InlineData(120)]
    public async Task RenderPausesAndGoesOnLater(int seconds) {
        Journal journal = new("11-pause-and-resume");
        journal.Say(await OnRhino(Prepared));
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        try {
            RhinoView view = await OnRhino(() => Staged(doc, AntialiasLevel.High, furnished: true, crowd: 0));
            Fin<string> ran = await Hosted(journal, async () => {
                Option<Guid> before = await LatestSession();
                Task<Fin<Unit>> rendering = RhinoHost.RunSafeAsync(new RenderJob { Renderer = new Renderer.Installed(RhinoRender), Size = Some<RenderSize>(new RenderSize.Viewport()), Closes = false }
                    .Run(doc, static _ => IO.pure(unit)));
                long started = Stamp();
                Option<Guid> session = None;
                Option<(int Samples, int Most, string State)> read = None;
                while (Since(started) < TimeSpan.FromMinutes(3).TotalMilliseconds && !read.Exists(static held => held.Samples >= 3)) {
                    await Task.Delay(TimeSpan.FromMilliseconds(200));
                    session = session || (await LatestSession()).Filter(id => before != Some(id));
                    read = await OnRhino(() => session.Bind(Passes));
                }
                journal.Say($"hold {seconds} s; session {session}; before the pause Rhino Render reached {read} after {Since(started):0} ms");
                Guid id = session.IfNone(static () => throw new InvalidOperationException("no new render session appeared"));
                (bool supports, Shot atPause) = await OnRhino(() => Pipeline(id).Match(
                    Some: pipeline => {
                        bool held = pipeline.SupportsPause();
                        pipeline.PauseRendering();
                        return (held, Windowed(id));
                    },
                    None: () => throw new InvalidOperationException("no render pipeline holds the session")));
                int paused = (await OnRhino(() => Passes(id))).Map(static held => held.Samples).IfNone(-1);
                journal.Say($"SupportsPause {supports}; paused at sample {paused}; session status {await Status(id)}");
                long holding = Stamp();
                while (Since(holding) < seconds * 1000d) {
                    await Task.Delay(TimeSpan.FromSeconds(double.Min(30d, seconds / 4d)));
                    journal.Say($"held {Since(holding) / 1000d:0} s: samples {(await OnRhino(() => Passes(id))).Map(static held => $"{held.Samples} of {held.Most}, engine {held.State}").IfNone("unread")}, session {await Status(id)}, render task {(rendering.IsCompleted ? "ended" : "waiting")}");
                }
                _ = await OnRhino(() => Pipeline(id).Map(static pipeline => {
                    pipeline.ResumeRendering();
                    return unit;
                }));
                long resumed = Stamp();
                Seq<(double At, int Samples)> after = [];
                while (Since(resumed) < 60000d && !after.Exists(row => row.Samples >= paused + 2)) {
                    await Task.Delay(TimeSpan.FromMilliseconds(250));
                    after = (await OnRhino(() => Passes(id))).Map(held => after.Add((Since(resumed), held.Samples))).IfNone(after);
                }
                Shot later = await OnRhino(() => Windowed(id));
                journal.Say($"after resume samples [{string.Join(", ", after.Map(static row => row.Samples).Distinct().Map(sample => $"{sample} at {after.Find(row => row.Samples == sample).Map(static row => row.At).IfNone(0d):0} ms"))}]; picture at resume differs from the one at pause by {later.Differed(atPause):0.000}; captures {Saved(atPause, "11-at-pause")}, {Saved(later, "11-after-resume")}");
                _ = await RhinoHost.RunSafeAsync(RenderSession.Find(id).Bind(static found => found.Traverse(static held => held.Stop).As()).OnMainThread);
                Fin<Unit> ended = await rendering.WaitAsync(TimeSpan.FromMinutes(2));
                return $"render task ended {ended.Match(Succ: static _ => "normally", Fail: static error => $"with {error.Message}")}. Samples going on from {paused} mean the render continues from its pass; samples restarting near zero, a dead session, or a failed resume mean Pause says which view starts again from its first pass";
            });
            journal.Say(Outcome(ran));
        } finally {
            journal.Flush();
        }
    }

    private static async Task<string> Status(Guid id)
        => (await RhinoHost.RunSafeAsync(RenderSession.Find(id).Bind(static found => found.Traverse(static held => held.State).As()).OnMainThread))
            .Match(Succ: static state => state.Map(static held => $"{held.Status}, elapsed {held.Elapsed}").IfNone("gone"), Fail: static error => $"unread, {error.Message}");

    // --- [HOSTING]

    private static Guid RhinoRender => PlugIn.IdFromName("Rhino Render");

    // The test host runs on the dotnet that Rhino bundles, linked against the macOS 15.5 SDK, so macOS reports 16.0 to it and Rasm's native gate
    // (OperatingSystem.IsMacOSVersionAtLeast(27) in NativeSession.Open and Native.Available) refuses every native event, conduit, and frame. The probe reads
    // the true version from SystemVersion.plist and sets the runtime's cached OSVersion to it before any session binds, then registers Darkroom's post
    // effect from this load context before the document opens. The Darkroom plug-in is never loaded: its shell loads a second copy of Darkroom and Rasm
    // in its own context, whose post effect and session this test cannot reach.
    private static bool s_registered;

    private static string Prepared() {
        Version reported = System.Environment.OSVersion.Version;
        Option<Version> actual = Optional(Regex.Match(File.ReadAllText("/System/Library/CoreServices/SystemVersion.plist"), @"<key>ProductVersion</key>\s*<string>([^<]+)</string>"))
            .Filter(static found => found.Success)
            .Bind(static found => Optional(Version.TryParse(found.Groups[1].Value, out Version? parsed) ? parsed : null));
        Option<FieldInfo> cached = Optional(typeof(System.Environment).GetField("s_osVersion", BindingFlags.NonPublic | BindingFlags.Static));
        string set = (actual, cached) switch {
            ({ IsSome: true }, { IsSome: true }) when reported.Major < 27 => Safely(() => {
                cached.Iter(field => actual.Iter(version => field.SetValue(null, new OperatingSystem(PlatformID.Unix, version))));
                return $"set the cached OS version to {System.Environment.OSVersion.Version}";
            }),
            (_, _) when reported.Major >= 27 => "left the OS version alone",
            ({ IsNone: true }, _) => "found no ProductVersion in SystemVersion.plist",
            (_, _) => "found no Environment.s_osVersion field to set",
        };
        Guid grasshopper = PlugIn.IdFromName("Grasshopper2");
        bool loaded = PlugIn.LoadPlugIn(grasshopper);
        string registered = s_registered
            ? "Darkroom's post effect was registered by an earlier probe"
            : Safely(() => {
                Type[] types = Rhino.Render.PostEffects.PostEffect.RegisterPostEffect(typeof(DarkroomEffect).Assembly, grasshopper);
                s_registered = true;
                return $"registered post effects [{string.Join(", ", types.Select(static type => $"{type.Name} {type.GUID}"))}] from this load context under Grasshopper 2 ({(loaded ? "loaded" : "not loaded")})";
            });
        return $"host process {System.Environment.ProcessPath} sees macOS {reported} through .NET, {actual.Map(static version => version.ToString()).IfNone("unread")} on disk; {set}; IsMacOSVersionAtLeast(27) now {OperatingSystem.IsMacOSVersionAtLeast(27)}; {registered}";
    }

    private static async Task<Fin<string>> Hosted(Journal journal, Func<Task<string>> body) {
        return await RhinoHost.RunSafeAsync(RhinoHost.Native(IO.lift(static () => (Available: Native.Available, Host: Session.PlugIn.Map(static plugIn => plugIn.Name).IfFail("none"))).Bind(held => {
            journal.Say($"Rasm session bound under {held.Host}; native session available {held.Available}; .NET reports macOS {System.Environment.OSVersion.Version}");
            return held.Available switch {
                true => IO.liftAsync(body),
                false => IO.pure($"cannot be asked in this host: Rasm's native session did not open under {held.Host} while .NET reports macOS {System.Environment.OSVersion.Version} (IsMacOSVersionAtLeast(27) {OperatingSystem.IsMacOSVersionAtLeast(27)}), and render events, overlay frames, the viewport panes, and the picture in the view all need it"),
            };
        })));
    }

    private static IO<ShownInterface<DarkroomState>> Viewed(RhinoDoc doc)
        => IO.lift(() => Optional(typeof(RhinoInterface<DarkroomState>).GetMethod("Shown", BindingFlags.NonPublic | BindingFlags.Instance)?.Invoke(DarkroomPanel.Interface, [doc]) as IO<ShownInterface<DarkroomState>>)
                .ToFin(Error.New("RhinoInterface<T>.Shown is absent, so Darkroom's viewport panes cannot open without its docked panel, which only the plug-in registers")))
            .Bind(static shown => shown)
            .OnMainThread;

    private static Task<T> OnRhino<T>(Func<T> body) => RhinoHost.RunAsync(IO.lift(body).OnMainThread);

    private static string Outcome(Fin<string> ran) => ran.Match(Succ: static said => said, Fail: static error => $"the probe failed: {error}");

    private static string Folder(string name) => Directory.CreateDirectory(Path.Combine(Root, name)).FullName;

    private static string Safely(Func<string> read) {
        try {
            return read();
        } catch (Exception error) {
            return $"threw {error.GetType().Name}: {error.Message}";
        }
    }

    private static long Stamp() => TimeProvider.System.GetTimestamp();

    private static double Since(long start) => TimeProvider.System.GetElapsedTime(start).TotalMilliseconds;

    private static double Between(long start, long end) => TimeProvider.System.GetElapsedTime(start, end).TotalMilliseconds;

    private static double Median(IEnumerable<double> values) {
        double[] sorted = [.. values.Order()];
        return sorted.Length is 0 ? double.NaN : sorted[sorted.Length / 2];
    }

    private static double Most(IEnumerable<double> values) => Enumerable.Max(values.DefaultIfEmpty(double.NaN));

    private static double Share(IEnumerable<double> values, double rank) {
        double[] sorted = [.. values.Order()];
        return sorted.Length is 0 ? double.NaN : sorted[(int)double.Round(rank * (sorted.Length - 1))];
    }

    private static Unit Dropped(IDisposable held) {
        held.Dispose();
        return unit;
    }

    // --- [SCENES]

    private static RhinoView Staged(RhinoDoc doc, AntialiasLevel quality, bool furnished, int crowd) {
        RhinoDoc.ActiveDoc = doc;
        doc.UndoRecordingEnabled = true;
        RhinoApp.CommandWindowCaptureEnabled = true;
        _ = Rhino.Render.Utilities.SetDefaultRenderPlugIn(RhinoRender);
        _ = doc.Objects.AddBrep(Brep.CreateFromBox(new BoundingBox(-30d, -30d, -1d, 30d, 30d, 0d)), new ObjectAttributes { Name = "Ground" });
        if (furnished) {
            _ = doc.Objects.AddSphere(new Sphere(new Point3d(0d, 0d, 5d), 5d), new ObjectAttributes { Name = "Sofa" });
            _ = doc.Objects.AddBrep(Brep.CreateFromBox(new BoundingBox(new Point3d(8d, -4d, 0d), new Point3d(14d, 4d, 12d))), new ObjectAttributes { Name = "Bench" });
        }
        for (int index = 0; index < crowd; index++) {
            (double x, double y) = (-28d + index % 30 * 1.9d, 12d + index / 30 * 1.9d);
            _ = doc.Objects.AddBrep(Brep.CreateFromBox(new BoundingBox(x, y, 0d, x + 1d, y + 1d, 1d + index % 7)), new ObjectAttributes { Name = $"Crowd {index}" });
        }
        _ = doc.Lights.Add(new Light { LightStyle = LightStyle.WorldPoint, Location = new Point3d(-10d, -10d, 20d), Diffuse = Color.White, Intensity = 1d });
        RhinoView view = doc.Views.ActiveView ?? throw new InvalidOperationException("The probe document has no active view.");
        view.Maximized = true;
        RhinoViewport port = view.ActiveViewport;
        _ = port.ChangeToPerspectiveProjection(targetDistance: 40d, symmetricFrustum: true, lensLength: 50d);
        port.SetCameraLocations(new Point3d(0d, 0d, 5d), new Point3d(18d, -30d, 14d));
        using Rhino.Render.RenderSettings settings = doc.RenderSettings;
        (settings.AntialiasLevel, settings.UseViewportSize) = (quality, true);
        doc.RenderSettings = settings;
        view.Redraw();
        return view;
    }

    private static RhinoView Framed(RhinoDoc doc, DefinedViewportProjection projection, BoundingBox box) {
        RhinoDoc.ActiveDoc = doc;
        RhinoView view = doc.Views.ActiveView ?? throw new InvalidOperationException("The probe document has no active view.");
        view.Maximized = true;
        _ = view.ActiveViewport.SetProjection(projection, projection.ToString(), updateConstructionPlane: true);
        _ = view.ActiveViewport.ZoomBoundingBox(box);
        view.Redraw();
        return view;
    }

    private static double Scaled(RhinoView view) => (double)(Surface(view)?.Window?.BackingScaleFactor ?? 1);

    private static Rectangle Projected(RhinoViewport port, BoundingBox box, double scale) {
        Seq<Point2d> corners = toSeq(box.GetCorners()).Map(corner => port.WorldToClient(corner)).Strict();
        Seq<double> across = corners.Map(static corner => corner.X).Strict();
        Seq<double> down = corners.Map(static corner => corner.Y).Strict();
        return Rectangle.FromLTRB(
            (int)(across.Fold(double.PositiveInfinity, double.Min) * scale),
            (int)(down.Fold(double.PositiveInfinity, double.Min) * scale),
            (int)(across.Fold(double.NegativeInfinity, double.Max) * scale),
            (int)(down.Fold(double.NegativeInfinity, double.Max) * scale));
    }

    // --- [DARKROOM]

    private sealed record Standing(ShownInterface<DarkroomState> Shown, Shot Bare, Shot Shot, double Difference);

    private static async Task<Standing> Stood(Journal journal, RhinoDoc doc, RhinoView view, string name) {
        _ = await OnRhino(() => {
            view.Redraw();
            return unit;
        });
        _ = await RhinoHost.RunAsync(MainLoop.Turn);
        Shot bare = await OnRhino(() => Shot.Of(view));
        ShownInterface<DarkroomState> shown = await RhinoHost.RunAsync(Viewed(doc));
        Option<Guid> before = await LatestSession();
        long started = Stamp();
        Fin<Unit> asked = await RhinoHost.RunSafeAsync(QueueRun.Act(doc, new RunAct.Now(QueuedRender.Of(new RenderView.Active()))).OnMainThread);
        Option<Guid> session = None;
        Option<RenderStatus> last = None;
        Seq<string> story = [];
        while (Since(started) < TimeSpan.FromMinutes(4).TotalMilliseconds) {
            await Task.Delay(TimeSpan.FromMilliseconds(250));
            session = session || (await LatestSession()).Filter(id => before != Some(id));
            Option<RenderStatus> status = (await session.Match(Some: id => StateOf(id), None: static () => Task.FromResult(Option<RenderSessionState>.None))).Map(static state => state.Status);
            story = status == last ? story : story.Add($"{status.Map(static held => held.ToString()).IfNone("no session")} at {Since(started):0} ms");
            last = status;
            if (status.Exists(static held => held is not (RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Waiting or RenderStatus.Reusing)))
                break;
        }
        await Task.Delay(TimeSpan.FromSeconds(2.5));
        _ = await OnRhino(() => {
            view.Redraw();
            return unit;
        });
        _ = await RhinoHost.RunAsync(MainLoop.Turn);
        Shot standing = await OnRhino(() => Shot.Of(view));
        double difference = standing.Differed(bare);
        journal.Say($"{name}: Render tile {asked.Match(Succ: static _ => "accepted", Fail: static error => $"refused, {error.Message}")}; session {session} went [{string.Join(", ", story)}]; Darkroom panes [{await Panes(shown)}]; the frame after the render differs from the bare model by {difference:0.000} of full scale (zero means no picture drew); captures {Saved(bare, $"{name}-bare")}, {Saved(standing, $"{name}-picture-standing")}");
        return new(shown, bare, standing, difference);
    }

    private static async Task<Option<Guid>> LatestSession()
        => (await RhinoHost.RunSafeAsync(RenderSession.Latest(new Renderer.Current()).OnMainThread)).Map(static found => found.Map(static held => held.Id)).IfFail(Option<Guid>.None);

    private static async Task<Option<RenderSessionState>> StateOf(Guid id)
        => (await RhinoHost.RunSafeAsync(RenderSession.Find(id).Bind(static found => found.Traverse(static held => held.State).As()).OnMainThread)).IfFail(Option<RenderSessionState>.None);

    private static Option<Rhino.Render.RenderPipeline> Pipeline(Guid session)
        => Optional(typeof(Rhino.Render.RenderPipeline).GetField("m_all_render_pipelines", BindingFlags.NonPublic | BindingFlags.Static)?.GetValue(null) as System.Collections.IDictionary)
            .Bind(all => toSeq(all.Values.Cast<Rhino.Render.RenderPipeline>()).Find(pipeline => pipeline.RenderSessionId == session));

    private static Option<(int Samples, int Most, string State)> Passes(Guid session)
        => Pipeline(session)
            .Bind(static pipeline => Optional(pipeline.GetType().GetField("cyclesEngine", BindingFlags.NonPublic | BindingFlags.Instance)?.GetValue(pipeline)))
            .Map(static engine => (Counted(engine, "RenderedSamples"), Counted(engine, "MaxSamples"), engine.GetType().GetProperty("State")?.GetValue(engine)?.ToString() ?? "unread"));

    private static int Counted(object engine, string name) => engine.GetType().GetProperty(name)?.GetValue(engine) is int value ? value : -1;

    private static IO<Unit> Stacked(RhinoDoc doc, Func<EffectChain, Fin<EffectChain>> change)
        => StackEffect.Of<DarkroomEffect>(doc).Write(new Commit<EffectChain>("Probe", change)).OnMainThread;

    private static Fin<EffectChain> Exposed(EffectChain chain, float stops)
        => chain.Effects.Choose(static effect => effect is Effect<SceneExposure> held ? Some(held) : None).Head.Match(
            Some: held => chain.Applied(new EffectEdit.Replace(held with { State = new SceneExposure(stops) })),
            None: () => EffectCatalog.Standard.Kinds.Choose(static kind => kind.First is Effect<SceneExposure> first ? Some(first) : None).Head
                .ToFin(Error.New("the effect catalog holds no SceneExposure"))
                .Bind(first => chain.Applied(new EffectEdit.Insert(first with { Id = Guid.CreateVersion7(), State = new SceneExposure(stops) }))));

    private static Effect Kind<T>() where T : class, IEffect<T>
        => EffectCatalog.Standard.Kinds.Find(static kind => kind.StateType == typeof(T)).Map(static kind => kind.First).IfNone(static () => throw new InvalidOperationException(typeof(T).Name));

    private static async Task<string> Panes(ShownInterface<DarkroomState> shown) => await OnRhino(() => PanesNow(shown));

    private static string PanesNow(ShownInterface<DarkroomState> shown)
        => shown.Session.Mounted.RunSafe().Match(
            Succ: static mount => string.Join(", ", mount.Panes.Map(static pane => $"{pane.Pane.Identifier} {pane.Plane} {pane.Frame.Width:0}x{pane.Frame.Height:0} at {pane.Opacity:0.00}")),
            Fail: static error => $"unmounted, {error.Message}");

    private static async Task<string> Captured(Journal journal, RhinoView view, ShownInterface<DarkroomState> shown, string name) {
        string frame = await OnRhino(() => Saved(view.DisplayPipeline.FrameBuffer, $"{name}-frame"));
        Fin<SKImage> panes = await RhinoHost.RunSafeAsync(IO.lift(() => new ViewCaptureSettings(view, view.ActiveViewport.Size, 72d)).Bind(settings => shown.Picture(settings)).OnMainThread);
        string composed = panes.Match(Succ: image => Png(image, $"{name}-with-panes"), Fail: static error => $"panes not captured, {error.Message}");
        journal.Say($"{name}: screen frame {frame}; view with Darkroom's panes {composed}");
        return frame;
    }

    // --- [PICTURES]

    private sealed record Shot(int Width, int Height, int[] Pixels) {
        public static Shot Of(RhinoView view) {
            using Bitmap? frame = view.DisplayPipeline.FrameBuffer;
            return frame is null ? new Shot(0, 0, []) : Of(frame);
        }

        // Rhino's System.Drawing on macOS locks no rectangle but its physical dimension, which bitmaps made from a CGImage leave empty, so the whole
        // image is encoded once and decoded into ARGB words
        public static Shot Of(Bitmap image) {
            using MemoryStream encoded = new();
            image.Save(encoded, ImageFormat.Png);
            using SKBitmap? decoded = SKBitmap.Decode(encoded.ToArray());
            return decoded is null ? new Shot(0, 0, []) : new Shot(decoded.Width, decoded.Height, [.. decoded.Pixels.Select(static color => unchecked((int)(uint)color))]);
        }

        public double Light => Pixels.Length is 0 ? double.NaN : Pixels.Average(static pixel => Luma(pixel)) / 255d;

        public double Differed(Shot other) {
            if ((Width, Height) != (other.Width, other.Height) || Pixels.Length is 0)
                return double.NaN;
            double sum = 0d;
            for (int index = 0; index < Pixels.Length; index++) {
                (int a, int b) = (Pixels[index], other.Pixels[index]);
                sum += (int.Abs(((a >> 16) & 0xFF) - ((b >> 16) & 0xFF)) + int.Abs(((a >> 8) & 0xFF) - ((b >> 8) & 0xFF)) + int.Abs((a & 0xFF) - (b & 0xFF))) / 3d;
            }
            return sum / Pixels.Length / 255d;
        }

        public double Magenta(Rectangle area) {
            Rectangle held = Rectangle.Intersect(area, new Rectangle(0, 0, Width, Height));
            int counted = 0;
            for (int y = held.Top; y < held.Bottom; y++) {
                for (int x = held.Left; x < held.Right; x++) {
                    int pixel = Pixels[y * Width + x];
                    counted += ((pixel >> 16) & 0xFF) > 200 && ((pixel >> 8) & 0xFF) < 60 && (pixel & 0xFF) > 200 ? 1 : 0;
                }
            }
            return held.Width * held.Height is 0 ? double.NaN : counted / (double)(held.Width * held.Height);
        }

        private static double Luma(int argb) => 0.2126d * ((argb >> 16) & 0xFF) + 0.7152d * ((argb >> 8) & 0xFF) + 0.0722d * (argb & 0xFF);
    }

    private static Shot Windowed(Guid session) {
        using RenderWindow? window = RenderWindow.FromSessionId(session);
        using Bitmap? image = window?.GetBitmap();
        return image is null ? new Shot(0, 0, []) : Shot.Of(image);
    }

    private static string Saved(Bitmap? image, string name) {
        using Bitmap? held = image;
        return held is null
            ? "no picture"
            : Safely(() => {
                string path = Path.Combine(Folder(""), $"{name}.png");
                held.Save(path, ImageFormat.Png);
                return path;
            });
    }

    private static string Saved(Shot shot, string name)
        => shot.Pixels.Length is 0
            ? "no picture"
            : Safely(() => {
                using SKBitmap bitmap = new(shot.Width, shot.Height, SKColorType.Bgra8888, SKAlphaType.Unpremul);
                Marshal.Copy(shot.Pixels, 0, bitmap.GetPixels(), shot.Pixels.Length);
                using SKImage image = SKImage.FromBitmap(bitmap);
                return Png(image, name);
            });

    private static string Png(SKImage image, string name)
        => Safely(() => {
            string path = Path.Combine(Folder(""), $"{name}.png");
            using SKData data = image.Encode(SKEncodedImageFormat.Png, 100);
            File.WriteAllBytes(path, data.ToArray());
            return path;
        });

    private static string Toned(float[,] rgba, int width, int height, float gain, string name)
        => Safely(() => {
            byte[] bytes = new byte[width * height * 4];
            for (int y = 0; y < height; y++) {
                for (int x = 0; x < width; x++) {
                    for (int channel = 0; channel < 3; channel++)
                        bytes[(y * width + x) * 4 + channel] = (byte)(255f * float.Clamp(float.Pow(float.Max(rgba[y, x * 4 + channel] * gain, 0f), 1f / 2.2f), 0f, 1f));
                    bytes[(y * width + x) * 4 + 3] = byte.MaxValue;
                }
            }
            using SKBitmap bitmap = new(width, height, SKColorType.Rgba8888, SKAlphaType.Unpremul);
            Marshal.Copy(bytes, 0, bitmap.GetPixels(), bytes.Length);
            using SKImage image = SKImage.FromBitmap(bitmap);
            return Png(image, name);
        });

    // --- [01_PULSE]

    [SupportedOSPlatform("macos")]
    private sealed class Pulse : DisplayConduit {
        private readonly ConcurrentQueue<long> _ticks = new();
        private readonly ConcurrentQueue<long> _overlays = new();
        private readonly ConcurrentQueue<(string Name, long At)> _phases = new();
        private readonly RhinoView _view;
        private readonly Beacon _beacon = new(new CGRect(12, 12, 40, 40));
        private readonly NSTimer _timer;

        private Pulse(RhinoView view) {
            _view = view;
            _phases.Enqueue(("idle", Stamp()));
            _timer = NSTimer.CreateRepeatingTimer(TimeSpan.FromMilliseconds(FrameAt60), _ => Tick());
        }

        public static Pulse Started(RhinoView view, Journal journal) {
            Pulse pulse = new(view) { Enabled = true };
            Optional(Surface(view)).Iter(surface => surface.AddSubview(pulse._beacon));
            foreach (NSRunLoopMode mode in s_modes)
                NSRunLoop.Main.AddTimer(pulse._timer, mode);
            journal.Say("heartbeat started: a 60 Hz main run loop timer asks RedrawOverlays and flips a 40 point layer-backed AppKit view over the viewport each tick, as a pane moves");
            return pulse;
        }

        public Unit Phase(string name) {
            _phases.Enqueue((name, Stamp()));
            return unit;
        }

        protected override void DrawOverlay(DrawEventArgs e) => _overlays.Enqueue(Stamp());

        private void Tick() {
            _ticks.Enqueue(Stamp());
            _view.RedrawOverlays();
            _beacon.NeedsDisplay = true;
        }

        public string Stopped() {
            _timer.Invalidate();
            Enabled = false;
            _beacon.RemoveFromSuperview();
            long end = Stamp();
            Seq<(string Name, long At)> phases = toSeq(_phases).Strict();
            Seq<string> rows = phases.Zip(phases.Tail.Map(static phase => phase.At).Add(end), static (phase, to) => (phase.Name, From: phase.At, To: to))
                .Map(window => Summary(window.Name, window.From, window.To));
            return $"per phase: {string.Join("; ", rows)}";
        }

        private string Summary(string name, long from, long to) {
            double seconds = Between(from, to) / 1000d;
            Seq<long> ticks = toSeq(_ticks).Filter(at => at >= from && at < to).Strict();
            Seq<double> gaps = ticks.Zip(ticks.Tail, static (first, next) => Between(first, next)).Strict();
            int overlays = _overlays.Count(at => at >= from && at < to);
            int updates = _beacon.Updates.Count(at => at >= from && at < to);
            return $"{name} {seconds:0.0} s: main thread ticks {ticks.Count / seconds:0.0} per s (60 asked), gaps median {Median(gaps):0.0} ms, 95th {Share(gaps, 0.95d):0.0} ms, longest {Most(gaps):0.0} ms; overlay draws {overlays / seconds:0.0} per s; AppKit layer updates {updates / seconds:0.0} per s";
        }
    }

    [SupportedOSPlatform("macos")]
    private sealed class Beacon : NSView {
        private readonly ConcurrentQueue<long> _updates = new();
        private bool _lit;

        public Beacon(CGRect frame) : base(frame) => WantsLayer = true;

        public Seq<long> Updates => toSeq(_updates).Strict();

        public override bool WantsUpdateLayer => true;

        public override void UpdateLayer() {
            _updates.Enqueue(Stamp());
            _lit = !_lit;
            Optional(Layer).Iter(layer => layer.BackgroundColor = (_lit ? NSColor.SystemPink : NSColor.SystemTeal).CGColor);
        }
    }

    // --- [02_DEPTH]

    [SupportedOSPlatform("macos")]
    private sealed class DepthProbe(RhinoDoc doc, Mesh behind) : DisplayConduit {
        private const string Shader = """
            #include <metal_stdlib>
            using namespace metal;
            struct Placed { float4 position [[position]]; };
            vertex Placed probe_vertex(uint corner [[vertex_id]], constant float& depth [[buffer(0)]]) {
                float2 corners[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };
                Placed placed;
                placed.position = float4(corners[corner], depth, 1.0);
                return placed;
            }
            fragment half4 probe_fragment(Placed placed [[stage_in]]) { return half4(1.0h, 0.0h, 1.0h, 1.0h); }
            """;

        private static readonly DisplayMaterial s_magenta = new(Color.FromArgb(255, 0, 255)) { Emission = Color.FromArgb(255, 0, 255) };
        private static Option<(IMTLRenderPipelineState State, string Formats)> s_pipeline;
        private static string s_refused = "";
        private readonly ConcurrentQueue<string> _seen = new();

        public DepthRoute Route { get; set; }
        public MTLCompareFunction Compare { get; set; }
        public float Depth { get; set; }

        public string Taken() {
            string said = string.Join(" / ", _seen.Distinct());
            _seen.Clear();
            return said.Length is 0 ? "no Metal note" : said;
        }

        protected override void DrawForeground(DrawEventArgs e) {
            if (Route is DepthRoute.Foreground)
                Shaded(e);
        }

        protected override void DrawOverlay(DrawEventArgs e) {
            switch (Route) {
                case DepthRoute.Overlay:
                    Shaded(e);
                    break;
                case DepthRoute.Metal:
                    _seen.Enqueue(Encoded(e));
                    break;
                case DepthRoute.Foreground:
                    break;
            }
        }

        private void Shaded(DrawEventArgs e) {
            e.Display.PushDepthTesting(true);
            e.Display.PushDepthWriting(false);
            e.Display.DrawMeshShaded(behind, s_magenta);
            e.Display.PopDepthWriting();
            e.Display.PopDepthTesting();
            _seen.Enqueue($"RhinoCommon {Route} drew the plane with depth testing on");
        }

        private string Encoded(DrawEventArgs e)
            => MetalFrame.Read(e.Display, doc.ModelAbsoluteTolerance).RunSafe().Match(
                Succ: frame => (from encoder in frame.Encoder from device in frame.Device select (Encoder: encoder, Device: device)).Match(
                    Some: held => Pipelined(held.Device, frame).Match(
                        Some: state => Drawn(held.Encoder, held.Device, state, e.Display.FrameSize, frame),
                        None: static () => $"no pipeline, {s_refused}"),
                    None: static () => "the overlay frame lends no encoder or device"),
                Fail: static error => $"MetalFrame refused: {error.Message}");

        private static Option<IMTLRenderPipelineState> Pipelined(IMTLDevice device, MetalFrame frame) {
            string formats = $"{frame.ColorFormats} {frame.DepthFormat} {frame.StencilFormat} x{frame.SampleCount}";
            return s_pipeline.Filter(held => string.Equals(held.Formats, formats, StringComparison.Ordinal)).Map(static held => held.State) || Compiled(device, frame, formats);
        }

        private static Option<IMTLRenderPipelineState> Compiled(IMTLDevice device, MetalFrame frame, string formats) {
            using MTLCompileOptions options = new();
            IMTLLibrary? library = device.CreateLibrary(Shader, options, out NSError? error);
            if (library is null) {
                s_refused = $"shader refused: {error?.LocalizedDescription}";
                return None;
            }
            using MTLRenderPipelineDescriptor descriptor = new() { VertexFunction = library.CreateFunction("probe_vertex"), FragmentFunction = library.CreateFunction("probe_fragment") };
            frame.Describe(descriptor);
            if (frame.ColorFormats.Second is not MTLPixelFormat.Invalid)
                descriptor.ColorAttachments[1].WriteMask = MTLColorWriteMask.None;
            IMTLRenderPipelineState? state = device.CreateRenderPipelineState(descriptor, out NSError? failed);
            s_refused = state is null ? $"pipeline refused for {formats}: {failed?.LocalizedDescription}" : "";
            s_pipeline = Optional(state).Map(held => (held, formats));
            return Optional(state);
        }

        private string Drawn(IMTLRenderCommandEncoder encoder, IMTLDevice device, IMTLRenderPipelineState state, System.Drawing.Size size, MetalFrame frame) {
            using MTLDepthStencilDescriptor described = new() { DepthCompareFunction = Compare, DepthWriteEnabled = false };
            IMTLDepthStencilState? depth = device.CreateDepthStencilState(described);
            encoder.SetRenderPipelineState(state);
            if (depth is not null)
                encoder.SetDepthStencilState(depth);
            encoder.SetViewport(new MTLViewport(0d, 0d, size.Width, size.Height, 0d, 1d));
            Pushed(encoder, Depth);
            encoder.DrawPrimitives(MTLPrimitiveType.TriangleStrip, 0, 4);
            return $"Metal overlay quad at depth {Depth} with {Compare}: depth attachment {frame.DepthFormat}, stencil {frame.StencilFormat}, colors {frame.ColorFormats}, samples {frame.SampleCount}, overlay redraw {frame.OverlayRedraw}, depth state {(depth is null ? "refused" : "made")}";
        }

        private static unsafe void Pushed(IMTLRenderCommandEncoder encoder, float depth) => encoder.SetVertexBytes((nint)(&depth), sizeof(float), 0);
    }

    // --- [SCRIPTS]

    private sealed record Step(string Name, Func<string> Act);

    private static async Task<string> Played(Journal journal, RhinoDoc doc, RhinoView view, InputRoute route, Seq<Step> steps) {
        Script script = await OnRhino(() => Script.Armed(journal, doc, view, route, steps));
        string ended = await script.Ended;
        _ = await OnRhino(script.Disarm);
        return ended;
    }

    [SupportedOSPlatform("macos")]
    private sealed class Script {
        private readonly TaskCompletionSource<string> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly ConcurrentQueue<NSTimer> _timers = new();
        private readonly Journal _journal;

        private Script(Journal journal) => _journal = journal;

        public Task<string> Ended => _ended.Task;

        public static Script Armed(Journal journal, RhinoDoc doc, RhinoView view, InputRoute route, Seq<Step> steps) {
            Script script = new(journal);
            Seq<Step> all = [new Step("describe the view", () => Described(view)), .. steps];
            TimeSpan limit = s_gap * (all.Count + 4) + TimeSpan.FromSeconds(10);
            for (int index = 0; index < all.Count; index++) {
                Step step = all[index];
                script.At(s_gap * (index + 1), () => script.Ran(step));
            }
            script.At(s_gap * (all.Count + 2), () => {
                journal.Say(route is InputRoute.QueuedEvents ? $"every step ran; queued events never dequeued and now discarded: {Drained()}" : "every step ran");
                int running = RhinoApp.InCommand;
                if (running > 0) {
                    journal.Say($"{running} command still running after the last step, so the script cancels it");
                    Cancelled(doc, view);
                }
                _ = script._ended.TrySetResult("every step run");
            });
            script.At(limit, () => {
                journal.Say("watchdog fired: posting a cancel to Rhino, a custom message to any getter, and Escape to the view");
                Cancelled(doc, view);
                _ = script._ended.TrySetResult("the watchdog");
            });
            _ = Task.Run(async () => {
                await Task.Delay(limit + TimeSpan.FromSeconds(8), TimeProvider.System);
                if (!script._ended.Task.IsCompleted) {
                    journal.Say("Rhino's main thread never ran the watchdog timer, so a worker thread posts a mouse release and Escape into the application queue");
                    journal.Say(Safely(Rescued));
                    _ = script._ended.TrySetResult("a main thread held past the watchdog");
                }
            });
            return script;
        }

        public Unit Disarm() {
            while (_timers.TryDequeue(out NSTimer? timer))
                timer.Invalidate();
            return unit;
        }

        private void At(TimeSpan delay, Action act) {
            NSTimer timer = NSTimer.CreateTimer(delay, _ => {
                try {
                    act();
                } catch (Exception error) {
                    _journal.Say($"a timer threw {error.GetType().Name}: {error.Message}");
                }
            });
            foreach (NSRunLoopMode mode in s_modes)
                NSRunLoop.Main.AddTimer(timer, mode);
            _timers.Enqueue(timer);
        }

        private Unit Ran(Step step) => _journal.Say($"{step.Name}: {Safely(step.Act)}");
    }

    private static void Cancelled(RhinoDoc doc, RhinoView view) {
        RhinoApp.PostCancelEvent(doc.RuntimeSerialNumber);
        GetBaseClass.PostCustomMessage("watchdog");
        _ = KeyedIn(view, InputRoute.ViewHandlers, s_escape, KeyPhase.Down);
    }

    private static string Rescued() {
        NSApplication.CheckForIllegalCrossThreadCalls = false;
        NSApplication application = NSApplication.SharedApplication;
        application.PostEvent(NSEvent.MouseEvent(NSEventType.LeftMouseUp, CGPoint.Empty, 0, NSProcessInfo.ProcessInfo.SystemUptime, 0, null, 0, 1, 0f), atStart: false);
        application.PostEvent(NSEvent.MouseEvent(NSEventType.RightMouseUp, CGPoint.Empty, 0, NSProcessInfo.ProcessInfo.SystemUptime, 0, null, 0, 1, 0f), atStart: false);
        application.PostEvent(NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, 0, NSProcessInfo.ProcessInfo.SystemUptime, 0, null, "\u001b", "\u001b", isARepeat: false, 53), atStart: false);
        return "posted mouse releases and Escape";
    }

    private static int Drained() {
        int count = 0;
        const NSEventMask Ours = NSEventMask.LeftMouseDown | NSEventMask.LeftMouseUp | NSEventMask.LeftMouseDragged | NSEventMask.RightMouseDown | NSEventMask.RightMouseUp
            | NSEventMask.RightMouseDragged | NSEventMask.MouseMoved | NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged;
        while (count < 1000 && NSApplication.SharedApplication.NextEvent(Ours, NSDate.DistantPast, NSRunLoopMode.Default, deqFlag: true) is not null)
            count++;
        return count;
    }

    private sealed class Hooks {
        private readonly PointerWatch _pointer;
        private readonly RhinoApp.KeyboardHookEvent _keys;

        public Hooks(Journal journal) {
            _pointer = new PointerWatch(journal) { Enabled = true };
            _keys = key => journal.Say($"Rhino's keyboard hook saw key {key}");
            RhinoApp.KeyboardEvent += _keys;
        }

        public Unit Released() {
            _pointer.Enabled = false;
            RhinoApp.KeyboardEvent -= _keys;
            return unit;
        }
    }

    private sealed class PointerWatch(Journal journal) : Rhino.UI.MouseCallback {
        protected override void OnMouseDown(Rhino.UI.MouseCallbackEventArgs e)
            => journal.Say($"Rhino's mouse callback saw a press at {e.ViewportPoint.X},{e.ViewportPoint.Y}, button {e.MouseButton}");

        protected override void OnMouseMove(Rhino.UI.MouseCallbackEventArgs e) => journal.Say($"Rhino's mouse callback saw a move to {e.ViewportPoint.X},{e.ViewportPoint.Y}, button {e.MouseButton}");

        protected override void OnMouseUp(Rhino.UI.MouseCallbackEventArgs e) => journal.Say($"Rhino's mouse callback saw a release at {e.ViewportPoint.X},{e.ViewportPoint.Y}, button {e.MouseButton}");
    }

    // --- [POINTER]

    private enum Pointing {
        Move = 0,
        Down = 1,
        Drag = 2,
        Up = 3,
        RightDown = 4,
        RightDrag = 5,
        RightUp = 6,
    }

    private enum KeyPhase {
        Down = 0,
        Up = 1,
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ClientPoint {
        public int X;
        public int Y;
    }

    private static unsafe class ViewCalls {
        private static readonly nint s_core = NativeLibrary.Load(Path.Combine(
            AppContext.GetData("RhinoApplication") as string ?? "/Applications/Rhino 9.app", "Contents", "Frameworks", "RhCore.framework", "Versions", "A", "RhCore"));
        private static readonly nint s_view = Export("_ZN10CRhinoView23FromRuntimeSerialNumberEj");
        private static readonly nint s_down = Export("_ZN10CRhinoView13OnLButtonDownEjRK10ON_2iPoint");
        private static readonly nint s_up = Export("_ZN10CRhinoView11OnLButtonUpEjRK10ON_2iPoint");
        private static readonly nint s_rightDown = Export("_ZN10CRhinoView13OnRButtonDownEjRK10ON_2iPoint");
        private static readonly nint s_rightUp = Export("_ZN10CRhinoView11OnRButtonUpEjRK10ON_2iPoint");
        private static readonly nint s_move = Export("_ZN10CRhinoView11OnMouseMoveEjRK10ON_2iPoint");
        private static readonly nint s_char = Export("_ZN10CRhinoView6OnCharEjjj");
        private static readonly nint s_keyDown = Export("_ZN10CRhinoView9OnKeyDownEjjj");
        private static readonly nint s_keyUp = Export("_ZN10CRhinoView7OnKeyUpEjjj");
        private static readonly nint s_content = Export("_ZNK10CRhinoView7OSXViewEv");

        private static nint Export(string name) => NativeLibrary.TryGetExport(s_core, name, out nint found) ? found : 0;

        internal static nint View(uint serial) => s_view is 0 ? 0 : ((delegate* unmanaged<uint, nint>)s_view)(serial);

        internal static nint Content(nint view) => s_content is 0 || view is 0 ? 0 : ((delegate* unmanaged<nint, nint>)s_content)(view);

        internal static string Pointed(nint view, Pointing act, ClientPoint at) {
            (nint entry, uint flags, string name) = act switch {
                Pointing.Move => (s_move, 0u, "CRhinoView::OnMouseMove"),
                Pointing.Drag => (s_move, 1u, "CRhinoView::OnMouseMove with the left button"),
                Pointing.Down => (s_down, 1u, "CRhinoView::OnLButtonDown"),
                Pointing.Up => (s_up, 0u, "CRhinoView::OnLButtonUp"),
                Pointing.RightDown => (s_rightDown, 2u, "CRhinoView::OnRButtonDown"),
                Pointing.RightDrag => (s_move, 2u, "CRhinoView::OnMouseMove with the right button"),
                Pointing.RightUp => (s_rightUp, 0u, "CRhinoView::OnRButtonUp"),
            };
            if (entry is 0)
                return $"RhCore exports no {name}";
            ((delegate* unmanaged<nint, uint, ClientPoint*, void>)entry)(view, flags, &at);
            return $"{name}({at.X}, {at.Y})";
        }

        internal static string Keyed(nint view, Stroke stroke, KeyPhase phase) {
            (nint entry, string name) = phase switch {
                KeyPhase.Down => (s_keyDown, "CRhinoView::OnKeyDown"),
                KeyPhase.Up => (s_keyUp, "CRhinoView::OnKeyUp"),
            };
            if (entry is 0)
                return $"RhCore exports no {name}";
            ((delegate* unmanaged<nint, uint, uint, uint, void>)entry)(view, stroke.WindowsKey, 1u, 0u);
            bool typed = phase is KeyPhase.Down && stroke.Unmodified.Length > 0 && s_char is not 0;
            if (typed)
                ((delegate* unmanaged<nint, uint, uint, uint, void>)s_char)(view, stroke.Unmodified[0], 1u, 0u);
            return $"{name}({stroke.Name}){(typed ? " and CRhinoView::OnChar" : "")}";
        }
    }

    private static Step Pointed(string name, RhinoView view, InputRoute route, Pointing act, Point2d at) => new(name, () => Pointer(view, route, act, at));

    private static Step Keyed(string name, RhinoView view, InputRoute route, Stroke stroke, KeyPhase phase) => new(name, () => KeyedIn(view, route, stroke, phase));

    private static Point2d Shifted(Point2d at, double right, double down) => new(at.X + right, at.Y + down);

    private static string Pointer(RhinoView view, InputRoute route, Pointing act, Point2d at) {
        if (route is InputRoute.ViewHandlers) {
            nint native = ViewCalls.View(view.RuntimeSerialNumber);
            return native is 0 ? "no CRhinoView answers this view's serial number" : ViewCalls.Pointed(native, act, new ClientPoint { X = (int)double.Round(at.X), Y = (int)double.Round(at.Y) });
        }
        NSView? surface = Surface(view);
        NSWindow? window = surface?.Window;
        if (surface is null || window is null)
            return $"CRhinoView::OSXView gave no NSView with a window for view {view.RuntimeSerialNumber}";
        CGPoint local = surface.IsFlipped ? new CGPoint(at.X, at.Y) : new CGPoint(at.X, surface.Bounds.Height - at.Y);
        CGPoint location = surface.ConvertPointToView(local, null);
        (NSEventType type, float pressure) = act switch {
            Pointing.Move => (NSEventType.MouseMoved, 0f),
            Pointing.Drag => (NSEventType.LeftMouseDragged, 1f),
            Pointing.Down => (NSEventType.LeftMouseDown, 1f),
            Pointing.Up => (NSEventType.LeftMouseUp, 0f),
            Pointing.RightDown => (NSEventType.RightMouseDown, 1f),
            Pointing.RightDrag => (NSEventType.RightMouseDragged, 1f),
            Pointing.RightUp => (NSEventType.RightMouseUp, 0f),
        };
        _ = window.MakeFirstResponder(surface);
        Delivered(window, route, NSEvent.MouseEvent(type, location, 0, NSProcessInfo.ProcessInfo.SystemUptime, window.WindowNumber, null, Interlocked.Increment(ref s_events), 1, pressure));
        return $"{type} at window point {location.X:0.#},{location.Y:0.#} through {route}";
    }

    private sealed record Stroke(string Name, string Characters, string Unmodified, ushort MacCode, uint WindowsKey, NSEventModifierMask Modifiers);

    private static string KeyedIn(RhinoView view, InputRoute route, Stroke stroke, KeyPhase phase) {
        if (route is InputRoute.ViewHandlers) {
            nint native = ViewCalls.View(view.RuntimeSerialNumber);
            return native is 0 ? "no CRhinoView answers this view's serial number" : ViewCalls.Keyed(native, stroke, phase);
        }
        NSView? surface = Surface(view);
        NSWindow? window = surface?.Window;
        if (surface is null || window is null)
            return $"CRhinoView::OSXView gave no NSView with a window for view {view.RuntimeSerialNumber}";
        bool modifier = stroke.Characters.Length is 0;
        (NSEventType type, NSEventModifierMask flags) = (modifier, phase) switch {
            (true, KeyPhase.Down) => (NSEventType.FlagsChanged, stroke.Modifiers),
            (true, KeyPhase.Up) => (NSEventType.FlagsChanged, default(NSEventModifierMask)),
            (false, KeyPhase.Down) => (NSEventType.KeyDown, stroke.Modifiers),
            (false, KeyPhase.Up) => (NSEventType.KeyUp, stroke.Modifiers),
        };
        _ = window.MakeFirstResponder(surface);
        Delivered(window, route, NSEvent.KeyEvent(type, CGPoint.Empty, flags, NSProcessInfo.ProcessInfo.SystemUptime, window.WindowNumber, null, stroke.Characters, stroke.Unmodified, isARepeat: false, stroke.MacCode));
        return $"{type} of {stroke.Name} with flags {flags} through {route}; key window {NSApplication.SharedApplication.KeyWindow?.WindowNumber}, view window {window.WindowNumber}, first responder {window.FirstResponder?.Class.Name}";
    }

    private static void Delivered(NSWindow window, InputRoute route, NSEvent raised) {
        switch (route) {
            case InputRoute.WindowEvents:
                window.SendEvent(raised);
                break;
            case InputRoute.ApplicationEvents:
                NSApplication.SharedApplication.SendEvent(raised);
                break;
            case InputRoute.QueuedEvents:
                NSApplication.SharedApplication.PostEvent(raised, atStart: false);
                break;
            case InputRoute.ViewHandlers:
                break;
        }
    }

    private static NSView? Surface(RhinoView view)
        => ViewCalls.Content(ViewCalls.View(view.RuntimeSerialNumber)) switch {
            0 => null,
            var content => ObjCRuntime.Runtime.GetNSObject<NSView>(content),
        };

    private static string Described(RhinoView view) {
        NSView? surface = Surface(view);
        NSWindow? window = surface?.Window;
        return $"CRhinoView at 0x{ViewCalls.View(view.RuntimeSerialNumber):x}; its OSXView is {surface?.Class.Name ?? "no NSView"} with bounds {surface?.Bounds}, flipped {surface?.IsFlipped}; "
            + $"window {window?.WindowNumber} visible {window?.IsVisible} alpha {window?.AlphaValue} key {window?.IsKeyWindow} backing scale {window?.BackingScaleFactor}; "
            + $"application active {NSApplication.SharedApplication.Active}; Rhino client rectangle {view.ClientRectangle}, viewport size {view.ActiveViewport.Size}, display mode {view.ActiveViewport.DisplayMode.EnglishName}";
    }

    // --- [SHARED]

    [SupportedOSPlatform("macos")]
    private sealed class Journal {
        private static readonly Lock s_file = new();
        private readonly ConcurrentQueue<string> _lines = new();
        private readonly long _start = TimeProvider.System.GetTimestamp();
        private readonly string _probe;

        public Journal(string probe) {
            _probe = probe;
            Say($"run started at {TimeProvider.System.GetLocalNow():O}");
        }

        public Unit Say(string line) {
            string stamped = string.Create(CultureInfo.InvariantCulture, $"[{_probe} {TimeProvider.System.GetElapsedTime(_start).TotalMilliseconds,9:0.0} ms] {line}");
            _lines.Enqueue(stamped);
            lock (s_file) {
                _ = Directory.CreateDirectory(Root);
                File.AppendAllText(Path.Combine(Root, $"{_probe}.txt"), stamped + System.Environment.NewLine);
            }
            return unit;
        }

        public void Flush() {
            while (_lines.TryDequeue(out string? line))
                TestContext.Current.TestOutputHelper?.WriteLine(line);
        }
    }
}
