using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using Rasm.Rhino.Render.Settings;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.Geometry;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.Runtime;
using Rhino.UI;

namespace Darkroom.Installed.Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class Scene {
    internal const string CyclesReceiptPrefix = "Darkroom completed Cycles render ";
    internal const string CyclesSeed = "seed";
    internal const string CyclesProfiling = "CYCLES_METAL_PROFILING";
    private const string CyclesDevicePrefix = "\nDarkroom Cycles render device ";
    private const string NativeRhino = "librasm-rhino.dylib";
    private static readonly Guid s_imageFormationId = new(0x72433230u, 0x65e7, 0x4c28, 0xb1, 0xa9, 0x0a, 0xfa, 0x4e, 0x6f, 0x32, 0xe2);
    private static readonly Guid s_stripesId = new(0x45ae93a8u, 0x0400, 0x486a, 0xaf, 0x24, 0xb7, 0x0e, 0x9f, 0x05, 0x59, 0x8d);

    internal static bool ProfileRequested => Environment.GetEnvironmentVariable(CyclesProfiling) is "1";

    public static void Start() {
        string root = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_ROOT") ?? throw new InvalidOperationException("Missing desktop test directory");
        string home = Environment.GetEnvironmentVariable("HOME") ?? throw new InvalidOperationException("Missing desktop scratch home");
        string support = Path.Combine(home, "Library", "Application Support");
        string mode = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_MODE") ?? throw new InvalidOperationException("Missing desktop test mode");
        string scene = Path.Combine(root, mode + ".3dm");
        string report = Path.Combine(root, mode + ".report");
        Guid rhinoRender = PlugIn.IdFromName("Rhino Render");
        Require(rhinoRender != Guid.Empty, "Rhino Render is not installed.");
        bool frozen = mode is "frozen";
        bool replay = mode is "job";
        bool profiling = ProfileRequested;
        string[] expected = replay ? ["DarkroomRenderJob"] :
            frozen ? ["DarkroomOutput", "DarkroomQueue"] : ["DarkroomOutput", "DarkroomQueue", "DarkroomQueue"];
        int commandIndex = 0;
        int unformedFrame = -1;
        ConcurrentDictionary<Guid, byte> saved = new();
        ConcurrentQueue<Guid> profiled = new();
        bool seedClosed = replay;
        Lock reportGate = new();
        bool failed = false;

        HostUtils.OnExceptionReport += ReportHostFault;

        Task quitRequested = replay ? Task.CompletedTask : WatchQuitAsync();
        if (!replay)
            RhinoApp.Idle += Quit;
        RhinoApp.Idle += Setup;

        async Task WatchQuitAsync() {
            TaskCompletionSource requested = new(TaskCreationOptions.RunContinuationsAsynchronously);
            using FileSystemWatcher signal = new(root, mode + ".quit");
            signal.Created += (_, _) => requested.TrySetResult();
            signal.Error += (_, args) => requested.TrySetException(args.GetException());
            signal.EnableRaisingEvents = true;
            await requested.Task.ConfigureAwait(false);
        }

        void Quit(object? sender, EventArgs args) {
            if (!quitRequested.IsCompleted)
                return;
            RhinoApp.Idle -= Quit;
            if (quitRequested.Exception is { } error)
                ReportFailure(error.ToString());
            ImageFile.Saved -= ReadUnformed;
            foreach (RhinoDoc document in RhinoDoc.OpenDocuments())
                document.Modified = false;
            RhinoApp.Exit(allowCancel: false);
            HostUtils.OnExceptionReport -= ReportHostFault;
        }

        void Setup(object? sender, EventArgs args) {
            RhinoApp.Idle -= Setup;
            try {
                Version sdkBuild = Version.Parse(Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_SDK_BUILD") ?? throw new InvalidOperationException("Missing Rhino SDK build"));
                Version hostBuild = RhinoApp.Version;
                Require(hostBuild.Major == sdkBuild.Major && hostBuild >= sdkBuild,
                    string.Create(CultureInfo.InvariantCulture, $"Rhino {hostBuild} is incompatible with RhinoCommon {sdkBuild}. Tests require Rhino {sdkBuild.Major} at or above {sdkBuild}."));
                Require(RhinoApp.CanSave, $"Rhino has no saving license ({RhinoApp.NodeType}, validated {RhinoApp.IsLicenseValidated})");
                string applicationData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                Require(string.Equals(applicationData, support, StringComparison.Ordinal), "Rhino application data resolved to " + applicationData);
                string first = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_FIRST_SHELL") ?? throw new InvalidOperationException("Missing first Yak plug-in path");
                string second = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_SECOND_SHELL") ?? throw new InvalidOperationException("Missing second Yak plug-in path");
                string deferred = Environment.GetEnvironmentVariable("RASM_DARKROOM_TEST_DEFERRED") ?? throw new InvalidOperationException("Missing deferred Yak package directory");
                Guid firstId = PlugIn.IdFromFileName(Path.GetFileName(first));
                _ = Installed(firstId, first);
                Guid deferredId = PlugIn.IdFromFileName(Path.GetFileName(second));
                Require(deferredId == Guid.Empty || PlugIn.Find(deferredId) is null, $"Rhino loaded {second} before its Yak installation became visible.");
                string[] before = LoadedRhinoLibraries();
                string firstDirectory = Path.GetDirectoryName(first) ?? throw new InvalidOperationException("First Yak has no parent directory");
                string secondDirectory = Path.GetDirectoryName(second) ?? throw new InvalidOperationException("Second Yak has no parent directory");
                string firstLibrary = Canonical(Path.Combine(firstDirectory, "lib", NativeRhino));
                Require(before.SequenceEqual([firstLibrary], StringComparer.Ordinal), $"Expected only {firstLibrary} mapped before loading the second Yak. Actual: {string.Join(", ", before)}");

                Directory.Move(deferred, secondDirectory);
                LoadPlugInResult loaded = PlugIn.LoadPlugIn(second, out _);
                Require(loaded is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded, $"Rhino returned {loaded} loading {second}.");
                _ = Installed(PlugIn.IdFromFileName(Path.GetFileName(second)), second);
                string secondLibrary = Canonical(Path.Combine(secondDirectory, "lib", NativeRhino));
                string[] mapped = LoadedRhinoLibraries();
                Require(mapped.SequenceEqual([firstLibrary, secondLibrary], StringComparer.Ordinal), $"Expected {firstLibrary}, then {secondLibrary}. Actual: {string.Join(", ", mapped)}");
                byte[] firstBytes = File.ReadAllBytes(firstLibrary);
                byte[] secondBytes = File.ReadAllBytes(secondLibrary);
                byte[] digest = SHA256.HashData(firstBytes);
                Require(firstBytes.AsSpan().SequenceEqual(secondBytes),
                    $"The installed Yak libraries differed. {firstLibrary} SHA-256 {Convert.ToHexString(digest)}, {secondLibrary} SHA-256 {Convert.ToHexString(SHA256.HashData(secondBytes))}.");

                PlugIn product = PlugIn.Find(PlugIn.IdFromName("Darkroom")) ?? throw new InvalidOperationException("Darkroom was not loaded.");
                CheckIcon(product.GetType().Assembly);
                string settingsDirectory = product.SettingsDirectory;
                Require(DirectoryUnder(support, settingsDirectory), "Darkroom settings directory escaped the scratch profile at " + settingsDirectory);
                string renderer = PlugIn.GetPlugInInfo(rhinoRender)?.Name ?? rhinoRender.ToString("D", CultureInfo.InvariantCulture);
                string outcome = $"Rhino {hostBuild}, renderer {renderer}, saving license {RhinoApp.NodeType}, validated {RhinoApp.IsLicenseValidated}, application data {applicationData}\nYak load order {first}, then {second}\nMapped {firstLibrary}, then {secondLibrary}\nShared SHA-256 {Convert.ToHexString(digest)}";
                Publish(Path.Combine(root, mode + ".host"), string.Create(CultureInfo.InvariantCulture, $"{Environment.ProcessId}\n{Path.Combine(settingsDirectory, "QueueProgress.json")}\n{outcome}"));
                if (!profiling) {
                    Render();
                    return;
                }

                PrepareMetal();
            } catch (Exception error) when (HostFailure(error)) {
                ReportFailure(error.ToString());
            }
        }

        void Render() {
            try {
                Require(Utilities.SetDefaultRenderPlugIn(rhinoRender), "Rhino Render could not be selected in the isolated profile.");
                Require(Utilities.DefaultRenderPlugInId == rhinoRender, "Rhino did not activate the requested render plug-in.");
                RhinoApp.CommandWindowCaptureEnabled = true;
                Command.EndCommand += Completed;
                if (profiling)
                    Command.EndCommand += ProfileClosed;
                if (replay) {
                    ImageFile.Saved += ReadUnformed;
                    Require(RhinoApp.RunScript("_DarkroomRenderJob", echo: true), "Rhino refused the exported-job macro");
                    return;
                }

                RhinoDoc doc = RhinoDoc.ActiveDoc ?? throw new InvalidOperationException("Missing active scratch document");
                Require(string.IsNullOrEmpty(doc.Path) && !doc.Modified, "Expected an unmodified new document");
                doc.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.NeverUpdate;
                Require(doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)) != Guid.Empty, "Sphere was not added");
                RhinoViewport view = doc.Views.ActiveView.ActiveViewport;
                _ = view.ChangeToPerspectiveProjection(targetDistance: 40d, symmetricFrustum: true, lensLength: 50d);
                view.SetCameraLocations(Point3d.Origin, new Point3d(12d, -16d, 10d));
                view.ZoomExtents();
                using (RenderSettings settings = doc.RenderSettings) {
                    Require(settings.UserDictionary.Set(nameof(Cycles.UseDocumentSamples), val: true)
                        && settings.UserDictionary.Set(nameof(Cycles.Samples), 16)
                        && settings.UserDictionary.Set(nameof(Cycles.Seed), 128)
                        && settings.UserDictionary.Set(nameof(Cycles.UseAdaptiveSampling), val: false), "Rhino refused the document Cycles settings.");
                    settings.UseViewportSize = false;
                    settings.ImageSize = new Size(80, 64);
                    settings.RenderSource = RenderSettings.RenderingSources.ActiveViewport;
                    using (GroundPlane ground = settings.GroundPlane)
                        ground.Enabled = false;
                    using Sun sun = settings.Sun;
                    sun.Enabled = false;
                }

                Command.EndCommand += InitialRenderEnded;
                Require(RhinoApp.RunScript(doc.RuntimeSerialNumber, "_-Render", echo: false), "Rhino refused the initial render that populates document post effects");
            } catch (Exception error) when (HostFailure(error)) {
                ReportFailure(error.ToString());
            }
        }

        void PrepareMetal() {
            Guid cyclesId = PlugIn.IdFromName("RhinoCycles");
            Require(cyclesId != Guid.Empty && PlugIn.LoadPlugIn(cyclesId), "RhinoCycles could not be loaded in the scratch profile.");
            PlugIn cycles = PlugIn.Find(cyclesId) ?? throw new InvalidOperationException("RhinoCycles did not load.");
            Require(DirectoryUnder(support, cycles.SettingsDirectory), "RhinoCycles settings escaped the scratch profile at " + cycles.SettingsDirectory);
            using (DisplayModeDescription display = DisplayModeDescription.GetDisplayMode(DisplayModeDescription.WireframeId)) {
                foreach (RhinoDoc document in RhinoDoc.OpenDocuments())
                    foreach (RhinoView view in document.Views)
                        view.ActiveViewport.DisplayMode = display;
            }

            Require(RhinoDoc.OpenDocuments().All(static document => document.Views.Cast<RhinoView>().All(static view => view.RealtimeDisplayMode is null)),
                "A Cycles viewport could contaminate the render receipt.");

            PrepareMetalWhenReady(Render, ReportFailure);
        }

        void InitialRenderEnded(object? sender, CommandEventArgs args) {
            if (args.CommandEnglishName is not "Render")
                return;
            Command.EndCommand -= InitialRenderEnded;
            if (args.CommandResult is not Result.Success) {
                ReportFailure($"Rhino returned {args.CommandResult} from the initial render.");
                return;
            }

            RhinoApp.Idle += CloseInitialRender;
        }

        void CloseInitialRender(object? sender, EventArgs args) {
            RhinoApp.Idle -= CloseInitialRender;
            Command.EndCommand += InitialRenderClosed;
            if (RhinoApp.RunScript("_CloseRenderWindow", echo: false))
                return;
            Command.EndCommand -= InitialRenderClosed;
            ReportFailure("Rhino refused to close the initial render window.");
        }

        void InitialRenderClosed(object? sender, CommandEventArgs args) {
            if (args.CommandEnglishName is not "CloseRenderWindow")
                return;
            Command.EndCommand -= InitialRenderClosed;
            if (args.CommandResult is not Result.Success) {
                ReportFailure($"Rhino returned {args.CommandResult} closing the initial render window.");
                return;
            }

            RhinoApp.Idle += FinishScene;
        }

        void ProfileClosed(object? sender, CommandEventArgs args) {
            if (args.CommandEnglishName is not "CloseRenderWindow" || args.CommandResult is not Result.Success)
                return;
            if (!seedClosed) {
                seedClosed = true;
                ProfileLine(CyclesReceiptPrefix + CyclesSeed);
            } else if (profiled.TryDequeue(out Guid session)) {
                ProfileLine(CyclesReceiptPrefix + session.ToString("D", CultureInfo.InvariantCulture));
            }
        }

        void FinishScene(object? sender, EventArgs args) {
            RhinoApp.Idle -= FinishScene;
            try {
                RhinoDoc doc = RhinoDoc.ActiveDoc ?? throw new InvalidOperationException("Missing active scratch document");
                Publish(Path.Combine(root, mode + ".viewport"), doc.Views.ActiveView.DisplayPipeline.Technology.ToString());
                using (RenderSettings settings = doc.RenderSettings)
                using (PostEffectCollection effects = settings.PostEffects)
                using (PostEffectData data = effects.SingleOrDefault(static item => item.LocalName is "Darkroom")
                           ?? throw new InvalidOperationException("Darkroom was absent from the document post effects after Rhino Render initialized them.")) {
                    Require(settings.UserDictionary.TryGetBool(nameof(Cycles.UseDocumentSamples), out bool documentSamples) && documentSamples
                        && settings.UserDictionary.TryGetInteger(nameof(Cycles.Samples), out int samples) && samples is 16
                        && settings.UserDictionary.TryGetInteger(nameof(Cycles.Seed), out int seed) && seed is 128
                        && settings.UserDictionary.TryGetBool(nameof(Cycles.UseAdaptiveSampling), out bool adaptive) && !adaptive, "Rhino did not retain the requested Cycles settings.");
                    data.On = true;
                    data.Shown = true;
                    string state = JsonSerializer.Serialize(new {
                        Entries = new[] { new { Kind = s_imageFormationId, On = true, Mix = 1 }, new { Kind = s_stripesId, On = true, Mix = 1 } },
                        Values = new Dictionary<Guid, object> {
                            [s_stripesId] = new { Speed = frozen ? 0 : 6, Phase = 0.125, Wavelength = 0.25 },
                        },
                    });
                    Require(data.SetParameter("state", state), "Rhino refused the stripe effect state");
                }

                using (Rhino.DocObjects.AnimationProperties animation = doc.AnimationProperties) {
                    animation.CaptureType = Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy;
                    (animation.StartYear, animation.EndYear) = (2026, 2026);
                    (animation.StartMonth, animation.EndMonth) = (6, 6);
                    (animation.StartDay, animation.EndDay) = (21, 21);
                    (animation.StartHour, animation.EndHour) = (12, 12);
                    animation.StartMinutes = 0;
                    animation.EndMinutes = 4;
                    (animation.StartSeconds, animation.EndSeconds) = (0, 0);
                    animation.MinutesBetweenFrames = 1;
                    doc.AnimationProperties = animation;
                }

                Require(doc.SaveAs(scene), "Could not save the scratch scene");
                RhinoDoc.EndOpenDocument += Opened;
                RhinoDoc existing = RhinoDoc.Open(Canonical(scene), out bool alreadyOpen)
                    ?? throw new InvalidOperationException($"Rhino refused to open {scene}.");
                if (alreadyOpen)
                    Queue(existing.RuntimeSerialNumber);
            } catch (Exception error) when (HostFailure(error)) {
                ReportFailure(error.ToString());
            }
        }

        void Opened(object? sender, DocumentOpenEventArgs args) {
            if (args.Merge || args.Reference || !string.Equals(Path.GetFileName(args.FileName), Path.GetFileName(scene), StringComparison.Ordinal))
                return;
            Queue(args.DocumentSerialNumber);
        }

        void Queue(uint documentSerial) {
            RhinoDoc.EndOpenDocument -= Opened;
            RhinoApp.Idle += Send;

            void Send(object? _, EventArgs __) {
                RhinoApp.Idle -= Send;
                try {
                    ImageFile.Saved += ReadUnformed;
                    string send = frozen ? "_Local" : "_JobFile _DarkroomQueue _Send=_Local";
                    Require(RhinoApp.RunScript(documentSerial, "_DarkroomOutput _Add=_exr _Enter _DarkroomQueue _SunStudy _Send=" + send, echo: true), "Rhino refused the queue macro");
                } catch (Exception error) when (HostFailure(error)) {
                    ReportFailure(error.ToString());
                }
            }
        }

        void ReadUnformed(object? sender, ImageFileEventArgs args) {
            if (!saved.TryAdd(args.SessionId, value: 0))
                return;
            try {
                Require(args.RenderEngineId == rhinoRender, $"Unexpected renderer {args.RenderEngineId} in saved session {args.SessionId}.");
                using RenderWindow window = RenderWindow.FromSessionId(args.SessionId)
                    ?? throw new InvalidOperationException($"No render window for saved session {args.SessionId}");
                Require(window.SessionId == args.SessionId, $"The saved session {args.SessionId} resolved to render window {window.SessionId}.");
                using RenderWindow.Channel rgba = window.OpenChannel(RenderWindow.StandardChannels.RGBA)
                    ?? throw new InvalidOperationException($"No RGBA channel for saved session {args.SessionId}");
                Require(rgba.Width is 80 && rgba.Height is 64, string.Create(CultureInfo.InvariantCulture, $"Unexpected native render extent {rgba.Width} x {rgba.Height}"));
                float[] samples = new float[rgba.Width * rgba.Height * 4];
                rgba.GetValues(new Rectangle(0, 0, rgba.Width, rgba.Height), rgba.Width * 4 * sizeof(float), ComponentOrders.RGBA, ref samples);
                int frame = Interlocked.Increment(ref unformedFrame);
                string stem = Path.Combine(root, string.Create(CultureInfo.InvariantCulture, $"{mode}.{frame}"));
                using (FileStream artifact = File.Create(stem + ".rgba"))
                    artifact.Write(MemoryMarshal.AsBytes(samples.AsSpan()));
                Publish(stem + ".session", window.SessionId.ToString("D", CultureInfo.InvariantCulture));
                if (profiling)
                    profiled.Enqueue(window.SessionId);
            } catch (Exception error) when (HostFailure(error)) {
                ReportFailure($"Cannot read unformed RGBA from {args.SessionId}: {error}");
            }
        }

        void Completed(object? sender, CommandEventArgs args) {
            if (!expected.Contains(args.CommandEnglishName, StringComparer.Ordinal))
                return;
            bool accepted = string.Equals(args.CommandEnglishName, expected[commandIndex], StringComparison.Ordinal) && args.CommandResult is Result.Success;
            if (accepted && ++commandIndex < expected.Length)
                return;
            Command.EndCommand -= Completed;
            string history = string.Join(Environment.NewLine, RhinoApp.CapturedCommandWindowStrings(clearBuffer: true));
            if (!accepted) {
                ReportFailure($"{args.CommandEnglishName} returned {args.CommandResult} while waiting for {expected[commandIndex]}\n{history}");
                return;
            }

            lock (reportGate) {
                if (!failed)
                    Publish(report, "Success\n" + history);
            }
        }

        void ReportHostFault(string source, Exception error) => ReportFailure($"{source}: {error}");

        void ReportFailure(string detail) {
            lock (reportGate) {
                if (failed)
                    return;
                Publish(report, detail);
                failed = true;
            }
        }

        static PlugIn Installed(Guid id, string path) {
            Require(id != Guid.Empty && PlugIn.PlugInExists(id, out _, out _), path + " is not registered from its Yak installation");
            Require(PlugIn.LoadPlugIn(id), path + " failed to load");
            PlugIn plugin = PlugIn.Find(id) ?? throw new InvalidOperationException(path + " did not load");
            Require(string.Equals(Canonical(plugin.GetType().Assembly.Location), Canonical(path), StringComparison.Ordinal),
                $"Expected the installed Yak at {path}, actual {plugin.GetType().Assembly.Location}");
            return plugin;
        }

        static void CheckIcon(Assembly shell) {
            string icon = shell.GetCustomAttributes<PlugInDescriptionAttribute>().Single(static item => item.DescriptionType is DescriptionType.Icon).Value;
            foreach (int size in new[] { 16, 24, 32, 48, 256 }) {
                using Bitmap bitmap = DrawingUtilities.LoadBitmapWithScaleDown(icon, size, shell);
                Require(bitmap.Size == new Size(size, size) && Enumerable.Range(0, size * size).Any(pixel => bitmap.GetPixel(pixel % size, pixel / size).A > 0),
                    string.Create(CultureInfo.InvariantCulture, $"Invisible Yak icon at {size}px"));
            }
        }

        static void Require(bool condition, string detail) {
            if (!condition)
                throw new InvalidOperationException(detail);
        }

        static bool DirectoryUnder(string directory, string path) {
            string relative = Path.GetRelativePath(directory, path);
            return !Path.IsPathRooted(relative) && relative is not ".." && !relative.StartsWith(".." + Path.DirectorySeparatorChar, StringComparison.Ordinal);
        }

        static void Publish(string path, string text) {
            string temporary = path + ".tmp";
            File.WriteAllText(temporary, text);
            File.Move(temporary, path, overwrite: true);
        }
    }

    // --- [CYCLES]

    private const string CyclesCore = "RhinoCyclesCore.Core.RcCore, RhinoCyclesCore";
    private const string CyclesSettings = "RhinoCyclesCore.Settings.ApplicationAndDocumentSettings, RhinoCyclesCore";
    private const string CyclesDevice = "ccl.Device, csycles";

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_It")]
    [return: UnsafeAccessorType(CyclesCore)]
    private static extern object Core([UnsafeAccessorType(CyclesCore)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_AllSettings")]
    [return: UnsafeAccessorType(CyclesSettings)]
    private static extern object AllSettings([UnsafeAccessorType(CyclesCore)] object core);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Initialised")]
    private static extern bool Initialised([UnsafeAccessorType(CyclesCore)] object core);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_InitialisationFailed")]
    private static extern bool InitialisationFailed([UnsafeAccessorType(CyclesCore)] object core);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CompileProcessError")]
    private static extern bool CompileProcessError([UnsafeAccessorType(CyclesCore)] object core);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern string GetFormattedCompileLog([UnsafeAccessorType(CyclesCore)] object core);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "add_InitialisationCompleted")]
    private static extern void AddInitialisationCompleted([UnsafeAccessorType(CyclesCore)] object core, EventHandler handler);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "remove_InitialisationCompleted")]
    private static extern void RemoveInitialisationCompleted([UnsafeAccessorType(CyclesCore)] object core, EventHandler handler);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "add_DeviceKernelReady")]
    private static extern void AddDeviceKernelReady([UnsafeAccessorType(CyclesCore)] object core, EventHandler handler);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "remove_DeviceKernelReady")]
    private static extern void RemoveDeviceKernelReady([UnsafeAccessorType(CyclesCore)] object core, EventHandler handler);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_SkipPreview")]
    private static extern void SetSkipPreview([UnsafeAccessorType(CyclesSettings)] object settings, bool value);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_SelectedDeviceStr")]
    private static extern void SetSelectedDevice([UnsafeAccessorType(CyclesSettings)] object settings, string value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_Devices")]
    [return: UnsafeAccessorType("System.Collections.Generic.IEnumerable`1[[" + CyclesDevice + "]], System.Private.CoreLib")]
    private static extern object Devices([UnsafeAccessorType(CyclesDevice)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_IsMetal")]
    private static extern bool IsMetal([UnsafeAccessorType(CyclesDevice)] object device);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_DeviceString")]
    private static extern string DeviceString([UnsafeAccessorType(CyclesDevice)] object device);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_NiceName")]
    private static extern string NiceName([UnsafeAccessorType(CyclesDevice)] object device);

    [MethodImpl(MethodImplOptions.NoInlining)] // Binds the RhinoCycles accessors only after the scratch profile has loaded RhinoCycles
    private static void PrepareMetalWhenReady(Action render, Action<string> failed) {
        object core = Core(owner: null);
        object settings = AllSettings(core);
        MethodInfo deviceReady = core.GetType().GetMethod("IsDeviceReady") ?? throw new MissingMethodException(CyclesCore, "IsDeviceReady"); // Returns a value tuple over ccl.Device, which UnsafeAccessorType cannot name
        SetSkipPreview(settings, value: true);
        int pending = 1;
        AddInitialisationCompleted(core, Changed);
        AddDeviceKernelReady(core, Changed);
        RhinoApp.Idle += Ready;

        void Changed(object? _, EventArgs __) => Volatile.Write(ref pending, 1);

        void Ready(object? _, EventArgs __) {
            try {
                if (InitialisationFailed(core) || CompileProcessError(core)) {
                    Finish();
                    failed(GetFormattedCompileLog(core));
                } else if (Interlocked.Exchange(ref pending, 0) is not 0 && Initialised(core)) {
                    if (((IEnumerable<object>)Devices(owner: null)).FirstOrDefault(IsMetal) is not { } metal) {
                        Finish();
                        failed("RhinoCycles did not enumerate a Metal render device.");
                    } else if (deviceReady.Invoke(core, BindingFlags.DoNotWrapExceptions, binder: null, [metal], CultureInfo.InvariantCulture) is (true, { } actual)) {
                        Finish();
                        SetSelectedDevice(settings, DeviceString(actual));
                        ProfileLine(CyclesDevicePrefix + NiceName(actual));
                        render();
                    }
                }
            } catch (Exception error) when (HostFailure(error)) {
                Finish();
                failed(error.ToString());
            }
        }

        void Finish() {
            RhinoApp.Idle -= Ready;
            RemoveInitialisationCompleted(core, Changed);
            RemoveDeviceKernelReady(core, Changed);
        }
    }

    private static bool HostFailure(Exception error)
        => error is InvalidOperationException or IOException or UnauthorizedAccessException or ArgumentException
            or ApplicationException or TypeLoadException or MissingMemberException or TypeInitializationException;

    internal static (string Device, string Output) ReadDeviceReceipt(string output)
        => output.Split(CyclesDevicePrefix, StringSplitOptions.None) switch {
            [_, var selected] when selected.IndexOf('\n', StringComparison.Ordinal) is var lineEnd && lineEnd >= 0
                && selected[..lineEnd].Trim() is { Length: > 0 } device => (device, selected[lineEnd..]),
            [_, _] => throw new InvalidDataException("Missing device name in the Cycles device marker."),
            _ => throw new InvalidDataException("Expected one Cycles device marker."),
        };

    private static void ProfileLine(string message) {
        _ = PutLine(message);
        _ = Flush(nint.Zero);
    }

    private static string[] LoadedRhinoLibraries() => [.. Enumerable.Range(0, checked((int)ImageCount()))
        .Select(static index => Marshal.PtrToStringUTF8(ImageName((uint)index)))
        .OfType<string>()
        .Where(static path => string.Equals(Path.GetFileName(path), NativeRhino, StringComparison.Ordinal))];

    internal static string Canonical(string path) {
        nint resolved = RealPath(path, nint.Zero) is not 0 and var pointer
            ? pointer
            : throw new IOException(string.Create(CultureInfo.InvariantCulture, $"Cannot resolve {path}. realpath errno {Marshal.GetLastPInvokeError()}."));
        try {
            return Marshal.PtrToStringUTF8(resolved) ?? throw new IOException($"Cannot decode resolved path for {path}.");
        } finally {
            Free(resolved);
        }
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "realpath", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial nint RealPath(string path, nint resolved);

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "free")]
    private static partial void Free(nint pointer);

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "_dyld_image_count")]
    private static partial uint ImageCount();

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "_dyld_get_image_name")]
    private static partial nint ImageName(uint index);

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "fflush")]
    private static partial int Flush(nint stream);

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "puts", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int PutLine(string line);
}
