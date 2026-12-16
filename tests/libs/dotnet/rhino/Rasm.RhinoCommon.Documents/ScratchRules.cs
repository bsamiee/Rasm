using System.Drawing;
using System.Runtime.InteropServices;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ScratchRules(Fixtures fixtures) {
    private static void Seen(string rule, string text) {
        string line = $"[{rule}] {text}";
        Console.WriteLine(line);
        TestContext.Current.TestOutputHelper?.WriteLine(line);
        TestContext.Current.SendDiagnosticMessage(line);
    }

    private static async Task Probe(string rule, Func<Task<string>> body) {
        try {
            Seen(rule, await body().WaitAsync(TimeSpan.FromMinutes(1), TestContext.Current.CancellationToken));
        } catch (Exception error) {
            Seen(rule, $"threw {error.GetType().Name}: {error.Message}");
        }
    }

    private static Task<string> OnMain(Func<string> body) => RhinoHost.RunAsync(IO.lift(body).OnMainThread);

    // --- [TRZ2007] SetDisplayModeOverride result and the mode the object then draws with

    [Fact]
    public async Task DisplayModeOverride() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await Probe("TRZ2007", () => OnMain(() => {
            Guid id = doc.Objects.AddPoint(Point3d.Origin);
            RhinoObject held = doc.Objects.FindId(id);
            DisplayModeDescription shaded = DisplayModeDescription.FindByName("Shaded") ?? DisplayModeDescription.GetDisplayModes()[0];
            ObjectAttributes attributes = held.Attributes.Duplicate();
            bool set = attributes.SetDisplayModeOverride(shaded);
            bool modified = doc.Objects.ModifyAttributes(id, attributes, quiet: true);
            ObjectAttributes stored = doc.Objects.FindId(id).Attributes;
            _ = doc.Objects.Delete(id, quiet: true);
            return $"set={set} modified={modified} has={stored.HasDisplayModeOverride(Guid.Empty)} mode={stored.GetDisplayModeOverride(Guid.Empty)} wanted={shaded.Id}";
        }));
    }

    // --- [TRZ2008] macOS behavior of named-view aspect restore, docking, command line, and RhinoDoc.Open

    [Fact]
    public async Task MacGuard() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string path = Path.Combine(Path.GetTempPath(), $"ScratchRules-{Guid.NewGuid():N}.3dm");
        (string Text, RhinoDoc? Opened) seen = (string.Empty, null);
        await Probe("TRZ2008", async () => {
            seen = await RhinoHost.RunAsync(IO.lift(() => {
                RhinoView view = doc.Views.Add("ScratchRules", DefinedViewportProjection.Perspective, new Rectangle(0, 0, 320, 240), floating: true);
                int named = doc.NamedViews.Add("ScratchRules", view.ActiveViewportID);
                bool restored = doc.NamedViews.RestoreWithAspectRatio(named, view.ActiveViewport);
                view.Floating = false;
                bool floating = view.Floating;
                bool written = doc.Write3dmFile(path, new FileWriteOptions { SuppressDialogBoxes = true });
                RhinoDoc? opened = RhinoDoc.Open(path, out bool already);
                _ = view.Close();
                return ($"os={RuntimeInformation.OSDescription} restoredWithAspect={restored} floatingAfterDock={floating} commandLine=[{string.Join(' ', Environment.GetCommandLineArgs())}] "
                    + $"written={written} openReturnedNull={opened is null} alreadyOpen={already} openedFound={RhinoDoc.OpenDocuments().Any(held => string.Equals(held.Path, path, StringComparison.Ordinal))}", opened);
            }).OnMainThread);
            return seen.Text;
        });
        if (seen.Opened is { } opened) _ = await RhinoHost.RunSafeAsync(RhinoProcess.Closed(opened).OnMainThread);
        File.Delete(path);
    }

    // --- [TRZ2016] Empty and null string-table writes: entry count and stored value

    [Fact]
    public Task EmptyStringDelete()
        => Probe("TRZ2016", () => RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
            _ = doc.Strings.SetString("ScratchRules", "held");
            int held = doc.Strings.Count;
            _ = doc.Strings.SetString("ScratchRules", "");
            (int Count, string? Value) empty = (doc.Strings.Count, doc.Strings.GetValue("ScratchRules"));
            _ = doc.Strings.SetString("ScratchRules", null);
            (int Count, string? Value) cleared = (doc.Strings.Count, doc.Strings.GetValue("ScratchRules"));
            using File3dm file = new();
            _ = file.Strings.SetString("ScratchRules", "held");
            int fileHeld = file.Strings.Count;
            _ = file.Strings.SetString("ScratchRules", "");
            (int Count, string? Value) fileEmpty = (file.Strings.Count, file.Strings.GetValue("ScratchRules"));
            return $"document held={held} empty={empty} null={cleared}; file held={fileHeld} empty={fileEmpty}";
        }))));

    // --- [TRZ2018] Camera location set before and after a two-point projection

    [Fact]
    public async Task LocationBeforeTwoPoint() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await Probe("TRZ2018", () => OnMain(() => {
            Point3d camera = new(10d, -10d, 7d);
            ViewportInfo before = new();
            bool locatedFirst = before.SetCameraLocation(camera);
            bool projectedSecond = before.ChangeToTwoPointPerspectiveProjection(50d, Vector3d.ZAxis, 50d);
            ViewportInfo after = new();
            bool projectedFirst = after.ChangeToTwoPointPerspectiveProjection(50d, Vector3d.ZAxis, 50d);
            bool locatedSecond = after.SetCameraLocation(camera);
            RhinoView view = doc.Views.Add("ScratchRules", DefinedViewportProjection.Perspective, new Rectangle(0, 0, 320, 240), floating: true);
            view.ActiveViewport.SetCameraLocation(camera, updateTargetLocation: false);
            bool viewProjected = view.ActiveViewport.ChangeToTwoPointPerspectiveProjection(50d);
            Point3d viewCamera = view.ActiveViewport.CameraLocation;
            _ = view.Close();
            return $"asked={camera} infoLocateThenProject=({locatedFirst},{projectedSecond}) {before.CameraLocation} infoProjectThenLocate=({projectedFirst},{locatedSecond}) {after.CameraLocation} "
                + $"viewportLocateThenProject={viewProjected} {viewCamera}";
        }));
    }

    // --- [TRZ2020] Display effects set in PreDrawObject: values at the next object and the next frame

    [Fact]
    public async Task OpenHostState() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await Probe("TRZ2020", () => OnMain(() => {
            Guid first = doc.Objects.AddSphere(new Sphere(new Point3d(-3d, 0d, 0d), 1d));
            Guid second = doc.Objects.AddSphere(new Sphere(new Point3d(3d, 0d, 0d), 1d));
            RhinoView view = doc.Views.Add("ScratchRules", DefinedViewportProjection.Top, new Rectangle(0, 0, 320, 240), floating: true);
            _ = view.ActiveViewport.ZoomExtents();
            List<string> seen = [];
            int frame = 0;
            EventHandler<DrawObjectEventArgs> pre = (_, args) => {
                DisplayPipelineAttributes attributes = args.Display.DisplayPipelineAttributes;
                attributes.GetColorFadeEffect(out Color fade, out float amount);
                attributes.GetDiagonalHatchEffect(out float strength, out float width);
                string which = args.RhinoObject.Id == first ? "first" : args.RhinoObject.Id == second ? "second" : "other";
                seen.Add($"frame{frame}:{which} fade={fade.ToArgb():X8}/{amount} hatch={strength}/{width}");
                if (frame == 0 && args.RhinoObject.Id == first) {
                    attributes.SetColorFadeEffect(Color.Red, 0.5f);
                    attributes.SetDitherTransparencyEffect(0.5f);
                    attributes.SetDiagonalHatchEffect(0.5f, 2f);
                }
            };
            DisplayPipeline.PreDrawObject += pre;
            try {
                using Bitmap one = view.CaptureToBitmap(new Size(320, 240));
                frame = 1;
                using Bitmap two = view.CaptureToBitmap(new Size(320, 240));
            } finally {
                DisplayPipeline.PreDrawObject -= pre;
                _ = view.Close();
                _ = doc.Objects.Delete([first, second], quiet: true);
            }

            return string.Join(" | ", seen);
        }));
    }

    // --- [TRZ2024] InvokeRequired and IsOnMainThread on the main thread and on a worker, in this in-process host

    [Fact]
    public Task MainThreadDispatch()
        => Probe("TRZ2024", async () => {
            string main = await OnMain(static () => $"main invokeRequired={RhinoApp.InvokeRequired} isOnMainThread={RhinoApp.IsOnMainThread}");
            string worker = await Task.Run(static () => $"worker invokeRequired={RhinoApp.InvokeRequired} isOnMainThread={RhinoApp.IsOnMainThread}");
            return $"{main} {worker} rhinoInside={HostUtils.RunningAsRhinoInside}";
        });

    // --- [TRZ2026] One plug-in loaded by path twice: result and id of each call

    [Fact]
    public Task LoadedPlugInId()
        => Probe("TRZ2026", () => OnMain(static () => {
            (Guid Id, string Name) loaded = PlugIn.GetInstalledPlugIns()
                .Select(static pair => (Id: pair.Key, Name: pair.Value))
                .First(static row => PlugIn.PlugInExists(row.Id, out bool held, out bool _) && held && PlugIn.PathFromId(row.Id) is { Length: > 0 });
            string path = PlugIn.PathFromId(loaded.Id);
            LoadPlugInResult first = PlugIn.LoadPlugIn(path, out Guid firstId);
            LoadPlugInResult second = PlugIn.LoadPlugIn(path, out Guid secondId);
            return $"plugIn={loaded.Name} installedId={loaded.Id} path={path} first={first}/{firstId} second={second}/{secondId}";
        }));
}
