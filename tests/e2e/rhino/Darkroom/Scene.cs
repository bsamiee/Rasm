using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Security.Cryptography;
using System.Text.Json;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Render;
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public static partial class Scene {
    internal const int FrameCount = 5;
    internal const string SuccessReceipt = "Success\n";
    internal const string CyclesReceiptPrefix = "Darkroom completed Cycles render ";
    internal const string CyclesSeed = "seed";
    internal const string CyclesProfiling = "CYCLES_METAL_PROFILING";
    internal const string QueueFolder = "jobs";
    internal const string ReplayFolder = "replay";
    private const string CyclesDevicePrefix = "\nDarkroom Cycles render device ";
    private const string CyclesCore = "RhinoCyclesCore.Core.RcCore, RhinoCyclesCore";
    private const string CyclesAllSettings = "RhinoCyclesCore.Settings.ApplicationAndDocumentSettings, RhinoCyclesCore";
    private const string CyclesDevice = "ccl.Device, csycles";
    internal const string NativeRhino = "librasm-rhino.dylib";

    internal static bool ProfileRequested => Environment.GetEnvironmentVariable(CyclesProfiling) is "1";

    public static void Start() {
        string root = Variable("DARKROOM_TEST_ROOT");
        string home = Variable("HOME");
        string support = Path.Combine(home, "Library", "Application Support");
        string mode = Variable("DARKROOM_TEST_MODE");
        string[] shells = JsonSerializer.Deserialize<string[]>(Variable("DARKROOM_TEST_SHELLS")) ?? throw new InvalidOperationException("Missing Yak packages");
        string[] libraries = [];
        AssemblyLoadContext fixture = AssemblyLoadContext.GetLoadContext(typeof(Scene).Assembly) ?? throw new InvalidOperationException("The scene assembly has no load context.");
        AssemblyLoadContext? installed = null;
        string scene = Path.Combine(root, mode + ".3dm");
        string report = Path.Combine(root, mode + ".report");
        Lock reports = new();
        Guid rhinoRender = PlugIn.IdFromName("Rhino Render");
        Require(rhinoRender != Guid.Empty, "Rhino Render is not installed.");
        bool replay = Environment.GetEnvironmentVariable("DARKROOM_RENDER_QUEUE") is not null;
        const string Save = "SaveAs";
        const string Output = "DarkroomOutput";
        const string Queue = "DarkroomQueue";
        ImmutableQueue<(string Name, Guid Id, EventHandler? Next)> commands = [];
        uint serial = 0;
        int unformedFrame = -1;
        ImmutableHashSet<Guid> saved = [];
        const int Samples = 16;
        const int Seed = 128;
        Size extent = new(80, 64);

        FileSystemWatcher? model = null;
        bool released = false;
        RhinoApp.Closing += Closing;
        HostUtils.OnExceptionReport += ReportHostFault;
        RhinoApp.Idle += Setup;

        Assembly? Resolve(AssemblyLoadContext context, AssemblyName name) => installed?.LoadFromAssemblyName(name);

        void Closing(object? sender, EventArgs args) {
            RhinoApp.Closing -= Closing;
            RhinoApp.Idle -= Setup;
            RhinoApp.Idle -= Send;
            RhinoApp.Idle -= Submit;
            RhinoApp.Idle -= RenderFolder;
            RhinoApp.Idle -= Quit;
            model?.Dispose();
            ImageFile.Saved -= ReadUnformed;
            Command.EndCommand -= Completed;
            fixture.Resolving -= Resolve;
            HostUtils.OnExceptionReport -= ReportHostFault;
        }

        void Quit(object? sender, EventArgs args) {
            if (!Volatile.Read(ref released))
                return;
            RhinoApp.Idle -= Quit;
            System.Array.ForEach(RhinoDoc.OpenDocuments(), static document => document.Modified = false);
            RhinoApp.Exit(allowCancel: false);
        }

        void Setup(object? sender, EventArgs args) {
            RhinoApp.Idle -= Setup;
            InHost(() => {
                Version sdkBuild = Version.Parse(Variable("DARKROOM_TEST_SDK_BUILD"));
                Version hostBuild = RhinoApp.Version;
                Require(hostBuild.Major == sdkBuild.Major && hostBuild >= sdkBuild,
                    string.Create(CultureInfo.InvariantCulture,
                        $"Rhino {hostBuild} is incompatible with RhinoCommon {sdkBuild}. Tests require Rhino {sdkBuild.Major} at or above {sdkBuild}."));
                Require(RhinoApp.CanSave, $"Rhino has no saving license ({RhinoApp.NodeType}, validated {RhinoApp.IsLicenseValidated})");
                string applicationData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                Require(string.Equals(Canonical(applicationData), Canonical(support), StringComparison.Ordinal), $"Rhino application data resolved to {applicationData}, expected {support}.");
                (PlugIn Product, AssemblyLoadContext Context, string Library) first = Installed(shells[0]);
                string[] before = LoadedRhinoLibraries();
                Require(before is [] || before.SequenceEqual([first.Library], StringComparer.Ordinal),
                    $"Expected any native mapping before loading the second Yak to come from {first.Library}. Actual: {string.Join(", ", before)}");
                byte[] firstBytes = File.ReadAllBytes(first.Library);
                string digest = Convert.ToHexString(SHA256.HashData(firstBytes));
                (PlugIn Product, AssemblyLoadContext Context, string Library)[] packages = [first, .. shells.Skip(1).Select(path => {
                    string name = Path.GetFileName(path);
                    Guid deferredId = PlugIn.IdFromFileName(name);
                    Require(deferredId == Guid.Empty || PlugIn.Find(deferredId) is null, $"Rhino loaded {path} before its Yak installation became visible.");
                    Directory.Move(Path.Join(home, name), Path.GetDirectoryName(path)!);
                    LoadPlugInResult loaded = PlugIn.LoadPlugIn(path, out Guid loadedId);
                    Require(loaded is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded && loadedId == PlugIn.IdFromFileName(name),
                        $"Rhino returned {loaded} for {loadedId} loading {path}.");
                    (PlugIn Product, AssemblyLoadContext Context, string Library) package = Installed(path);
                    byte[] bytes = File.ReadAllBytes(package.Library);
                    return firstBytes.AsSpan().SequenceEqual(bytes)
                        ? package
                        : throw new InvalidOperationException($"The installed Yak libraries differed. {first.Library} SHA-256 {digest}, "
                            + $"{package.Library} SHA-256 {Convert.ToHexString(SHA256.HashData(bytes))}.");
                })];

                libraries = [.. packages.Select(static package => package.Library)];
                Guid darkroom = PlugIn.IdFromName("Darkroom");
                (PlugIn product, installed, _) = packages.Single(package => package.Product.Id == darkroom);
                FrozenDictionary<string, Command> registered = product.GetCommands().ToFrozenDictionary(static command => command.EnglishName, StringComparer.Ordinal);
                Guid Registered(string name) => registered.TryGetValue(name, out Command? command) && command.Id != Guid.Empty
                    ? command.Id : throw new InvalidOperationException($"Darkroom did not register {name}.");
                Guid queue = Registered(Queue);
                if (!replay)
                    commands = commands.Enqueue((Save, Command.LookupCommandId(Save, searchForEnglishName: true), Submit))
                        .Enqueue((Output, Registered(Output), null)).Enqueue((Queue, queue, RenderFolder));
                commands = commands.Enqueue((Queue, queue, null));
                fixture.Resolving += Resolve;
                string settingsDirectory = product.SettingsDirectory;
                Require(DirectoryUnder(support, settingsDirectory), "Darkroom settings directory escaped the scratch profile at " + settingsDirectory);
                string renderer = PlugIn.GetPlugInInfo(rhinoRender)?.Name ?? rhinoRender.ToString("D", CultureInfo.InvariantCulture);
                string outcome = $"Rhino {hostBuild}, renderer {renderer}, saving license {RhinoApp.NodeType}, validated {RhinoApp.IsLicenseValidated}, "
                    + $"application data {applicationData}\nYak load order {string.Join(", then ", shells)}\nShared SHA-256 {digest}";
                Publish(Path.Combine(root, mode + ".host"),
                    string.Create(CultureInfo.InvariantCulture, $"{Environment.ProcessId}\n{settingsDirectory}\n{outcome}"));
                if (ProfileRequested)
                    PrepareMetal();
                else
                    Render();
            });
        }

        void Render()
            => InHost(() => {
                Require(Utilities.SetDefaultRenderPlugIn(rhinoRender), "Rhino Render could not be selected in the isolated profile.");
                Require(Utilities.DefaultRenderPlugInId == rhinoRender, "Rhino did not activate the requested render plug-in.");
                RhinoDoc doc = RhinoDoc.ActiveDoc ?? throw new InvalidOperationException("Missing active scratch document");
                serial = doc.RuntimeSerialNumber;
                RhinoApp.CommandWindowCaptureEnabled = true;
                Command.EndCommand += Completed;
                if (replay) {
                    ImageFile.Saved += ReadUnformed;
                    Require(RhinoApp.RunScript(serial, $"_{Queue} _RenderFolder", echo: true), "Rhino refused to render the queue folder");
                    return;
                }

                Require(string.IsNullOrEmpty(doc.Path) && !doc.Modified, "Expected an unmodified new document");
                doc.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.NeverUpdate;
                Require(doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)) != Guid.Empty, "Sphere was not added");
                RhinoViewport view = (doc.Views.ActiveView ?? throw new InvalidOperationException("Missing active scratch view")).ActiveViewport;
                _ = view.ChangeToPerspectiveProjection(targetDistance: 40d, symmetricFrustum: true, lensLength: 50d);
                view.SetCameraLocations(Point3d.Origin, new Point3d(12d, -16d, 10d));
                view.ZoomExtents();
                using (RenderSettings settings = doc.RenderSettings) {
                    Require(settings.UserDictionary.Set(nameof(RenderQuality.UseDocumentSamples), val: true)
                        && settings.UserDictionary.Set(nameof(RenderQuality.Samples), Samples)
                        && settings.UserDictionary.Set(nameof(RenderQuality.Seed), Seed)
                        && settings.UserDictionary.Set(nameof(CyclesSettings.UseAdaptiveSampling), val: false), "Rhino refused the document Cycles settings.");
                    settings.UseViewportSize = false;
                    settings.ImageSize = extent;
                    settings.RenderSource = RenderSettings.RenderingSources.ActiveViewport;
                    using (GroundPlane ground = settings.GroundPlane)
                        ground.Enabled = false;
                    using Sun sun = settings.Sun;
                    sun.Enabled = false;
                }

                _ = (new RenderJob { Renderer = rhinoRender }.Run(doc, static _ => unitIO).Bind(_ => IO.lift(FinishScene).OnMainThread)
                    | @catch(error => IO.lift(() => Published(error.ToString())))).RunAsync(CancellationToken.None).AsTask();
            });

        void PrepareMetal() {
            Guid cyclesId = PlugIn.IdFromName("RhinoCycles");
            Require(cyclesId != Guid.Empty && PlugIn.LoadPlugIn(cyclesId), "RhinoCycles could not be loaded in the scratch profile.");
            PlugIn cycles = PlugIn.Find(cyclesId) ?? throw new InvalidOperationException("RhinoCycles did not load.");
            Require(DirectoryUnder(support, cycles.SettingsDirectory), "RhinoCycles settings escaped the scratch profile at " + cycles.SettingsDirectory);
            RhinoView[] views = [.. RhinoDoc.OpenDocuments().SelectMany(static document => document.Views.GetViewList(ViewTypeFilter.All))];
            using (DisplayModeDescription display = DisplayModeDescription.GetDisplayMode(DisplayModeDescription.WireframeId))
                System.Array.ForEach(views, view => view.ActiveViewport.DisplayMode = display);
            Require(views.All(static view => view.RealtimeDisplayMode is null), "A Cycles viewport could contaminate the render receipt.");
            PrepareMetalWhenReady(Render, Published);
        }

        void FinishScene()
            => InHost(() => {
                RhinoDoc doc = RhinoDoc.FromRuntimeSerialNumber(serial) ?? throw new InvalidOperationException("Missing rendered scratch document");
                if (ProfileRequested)
                    ProfileLine(CyclesReceiptPrefix + CyclesSeed);
                RhinoView shown = doc.Views.ActiveView ?? throw new InvalidOperationException("Missing active scratch view");
                Publish(Path.Combine(root, mode + ".viewport"), shown.DisplayPipeline.Technology.ToString());
                using (RenderSettings settings = doc.RenderSettings)
                using (PostEffectCollection effects = settings.PostEffects)
                using (PostEffectData data = effects.SingleOrDefault(static item => item.LocalName is "Darkroom")
                           ?? throw new InvalidOperationException("Darkroom was absent from the document post effects after Rhino Render initialized them.")) {
                    Require(settings.UserDictionary.TryGetBool(nameof(RenderQuality.UseDocumentSamples), out bool documentSamples) && documentSamples
                        && settings.UserDictionary.TryGetInteger(nameof(RenderQuality.Samples), out int samples) && samples == Samples
                        && settings.UserDictionary.TryGetInteger(nameof(RenderQuality.Seed), out int seed) && seed == Seed
                        && settings.UserDictionary.TryGetBool(nameof(CyclesSettings.UseAdaptiveSampling), out bool adaptive) && !adaptive,
                        "Rhino did not retain the requested Cycles settings.");
                    data.On = true;
                    data.Shown = true;
                    Require(data.SetParameter("state", Variable("DARKROOM_TEST_GRADE")), "Rhino refused the stripe effect state");
                }

                using (Rhino.DocObjects.AnimationProperties animation = doc.AnimationProperties) {
                    animation.CaptureType = Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy;
                    (animation.StartYear, animation.EndYear) = (2026, 2026);
                    (animation.StartMonth, animation.EndMonth) = (6, 6);
                    (animation.StartDay, animation.EndDay) = (21, 21);
                    (animation.StartHour, animation.EndHour) = (12, 12);
                    animation.StartMinutes = 0;
                    animation.EndMinutes = FrameCount - 1;
                    (animation.StartSeconds, animation.EndSeconds) = (0, 0);
                    animation.MinutesBetweenFrames = 1;
                    doc.AnimationProperties = animation;
                }

                RhinoApp.Idle += Send;
            });

        void Send(object? sender, EventArgs args) {
            RhinoApp.Idle -= Send;
            InHost(() => Require(RhinoApp.RunScript(serial, $"_-{Save} \"{scene}\"", echo: true), $"Rhino refused to save {scene}"));
        }

        void Submit(object? sender, EventArgs args) {
            RhinoApp.Idle -= Submit;
            InHost(() => {
                RhinoDoc doc = RhinoDoc.FromRuntimeSerialNumber(serial) ?? throw new InvalidOperationException("Missing scratch document after save");
                Require(File.Exists(scene) && !string.IsNullOrEmpty(doc.Path)
                    && string.Equals(Canonical(doc.Path), Canonical(scene), StringComparison.Ordinal), $"Rhino retained {doc.Path} after saving {scene}.");
                ImageFile.Saved += ReadUnformed;
                Require(RhinoApp.RunScript(serial, $"_{Output} _Add=_Exr _Enter _{Queue} _{nameof(Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy)} _Start=_OtherFolder", echo: true),
                    "Rhino refused to save the views to a folder");
            });
        }

        void RenderFolder(object? sender, EventArgs args) {
            RhinoApp.Idle -= RenderFolder;
            InHost(() => {
                string queue = Path.Combine(root, QueueFolder);
                CopyFolder(queue, Path.Combine(root, ReplayFolder));
                string attached = Directory.EnumerateFiles(queue, "*.3dm", SearchOption.AllDirectories).Single();
                model = new FileSystemWatcher(Path.GetDirectoryName(attached)!, Path.GetFileName(attached));
                model.Deleted += (_, _) => Volatile.Write(ref released, true);
                model.Error += (_, error) => Published(error.GetException().ToString());
                model.EnableRaisingEvents = true;
                Require(RhinoApp.RunScript(serial, $"_{Queue} _RenderFolder \"{queue}\"", echo: true), "Rhino refused to render the queue folder");
                RhinoApp.Idle += Quit;
            });
        }

        void ReadUnformed(object? sender, ImageFileEventArgs args) {
            if (!ImmutableInterlocked.Update(ref saved, static (sessions, id) => sessions.Add(id), args.SessionId))
                return;
            try {
                Require(args.RenderEngineId == rhinoRender, $"Unexpected renderer {args.RenderEngineId} in saved session {args.SessionId}.");
                using RenderWindow window = RenderWindow.FromSessionId(args.SessionId)
                    ?? throw new InvalidOperationException($"No render window for saved session {args.SessionId}");
                Require(window.SessionId == args.SessionId, $"The saved session {args.SessionId} resolved to render window {window.SessionId}.");
                using RenderWindow.Channel rgba = window.OpenChannel(RenderWindow.StandardChannels.RGBA)
                    ?? throw new InvalidOperationException($"No RGBA channel for saved session {args.SessionId}");
                Require(new Size(rgba.Width, rgba.Height) == extent,
                    string.Create(CultureInfo.InvariantCulture, $"Unexpected native render extent {rgba.Width} x {rgba.Height}"));
                float[] samples = new float[rgba.Width * rgba.Height * 4];
                rgba.GetValues(new Rectangle(0, 0, rgba.Width, rgba.Height), rgba.Width * 4 * sizeof(float), ComponentOrders.RGBA, ref samples);
                int frame = Interlocked.Increment(ref unformedFrame);
                string stem = Path.Combine(root, string.Create(CultureInfo.InvariantCulture, $"{mode}.{frame}"));
                using (FileStream artifact = File.Create(stem + ".rgba"))
                    artifact.Write(MemoryMarshal.AsBytes(samples.AsSpan()));
                string session = window.SessionId.ToString("D", CultureInfo.InvariantCulture);
                Publish(stem + ".session", session);
                if (ProfileRequested)
                    ProfileLine(CyclesReceiptPrefix + session);
            } catch (Exception error) when (HostFailure(error)) {
                Published($"Cannot read unformed RGBA from {args.SessionId}: {error}");
            }
        }

        void Completed(object? sender, CommandEventArgs args) {
            if (args.CommandEnglishName is not (Save or Output or Queue))
                return;
            commands = commands.Dequeue(out (string Name, Guid Id, EventHandler? Next) next);
            bool accepted = args.CommandId == next.Id && args.DocumentRuntimeSerialNumber == serial && args.RunMode is RunMode.Scripted
                && string.Equals(args.CommandEnglishName, next.Name, StringComparison.Ordinal) && args.CommandResult is Result.Success;
            if (accepted && !commands.IsEmpty) {
                RhinoApp.Idle += next.Next;
                return;
            }

            Command.EndCommand -= Completed;
            string history = string.Join(Environment.NewLine, RhinoApp.CapturedCommandWindowStrings(clearBuffer: true));
            string[] mapped = LoadedRhinoLibraries();
            Published(accepted switch {
                false => $"{args.CommandEnglishName} ({args.CommandId}, {args.RunMode}) returned {args.CommandResult} in {args.DocumentRuntimeSerialNumber} while waiting for {next.Name} ({next.Id}) in {serial}\n{history}",
                true when mapped is [var library] && libraries.Take(2).Contains(library, StringComparer.Ordinal) => $"{SuccessReceipt}Shared native mapping {library}\n{history}",
                _ => $"Expected one shared native mapping from {string.Join(", ", libraries.Take(2))}. Actual: {string.Join(", ", mapped)}\n{history}",
            });
        }

        void ReportHostFault(string source, Exception error) => Published($"{source}: {error}");

        void InHost(Action work) {
            try {
                work();
            } catch (Exception error) when (HostFailure(error)) {
                Published(error.ToString());
            }
        }

        void Published(string receipt) {
            lock (reports) {
                if (File.Exists(report) && (receipt.StartsWith(SuccessReceipt, StringComparison.Ordinal)
                    || !File.ReadAllText(report).StartsWith(SuccessReceipt, StringComparison.Ordinal)))
                    return;
                Publish(report, receipt);
            }
        }

        static void CopyFolder(string from, string to) {
            _ = Directory.CreateDirectory(to);
            System.Array.ForEach(Directory.GetDirectories(from, "*", SearchOption.AllDirectories), folder => Directory.CreateDirectory(Path.Combine(to, Path.GetRelativePath(from, folder))));
            System.Array.ForEach(Directory.GetFiles(from, "*", SearchOption.AllDirectories), file => File.Copy(file, Path.Combine(to, Path.GetRelativePath(from, file))));
        }

        static (PlugIn Product, AssemblyLoadContext Context, string Library) Installed(string path) {
            Guid id = PlugIn.IdFromFileName(Path.GetFileName(path));
            Require(id != Guid.Empty && PlugIn.PlugInExists(id, out _, out _), path + " is not registered from its Yak installation");
            Require(PlugIn.LoadPlugIn(id), path + " failed to load");
            PlugIn plugin = PlugIn.Find(id) ?? throw new InvalidOperationException(path + " did not load");
            Assembly shell = plugin.Assembly;
            Require(string.Equals(Canonical(shell.Location), Canonical(path), StringComparison.Ordinal), $"Expected the installed Yak at {path}, actual {shell.Location}");
            Require(shell.GetCustomAttribute<GuidAttribute>() is { Value: var value } && Guid.Parse(value) == id && id == plugin.Id,
                $"Rhino registered {path} under a different product id.");
            string folder = Path.GetDirectoryName(path)!;
            string name = Path.GetFileNameWithoutExtension(path);
            AssemblyLoadContext owner = AssemblyLoadContext.All.Single(context => string.Equals(context.Name, name, StringComparison.Ordinal));
            Assembly loaded = owner.Assemblies.Single(assembly => string.Equals(assembly.GetName().Name, name, StringComparison.Ordinal));
            string location = Canonical(loaded.Location);
            Require(owner != AssemblyLoadContext.Default && owner != AssemblyLoadContext.GetLoadContext(shell)
                && DirectoryUnder(folder, location) && string.Equals(location, Canonical(Path.ChangeExtension(path, ".dll")), StringComparison.Ordinal),
                $"Expected a private body from {path}, found {location} in {owner}.");
            string icon = shell.GetCustomAttributes<PlugInDescriptionAttribute>().Single(static item => item.DescriptionType is DescriptionType.Icon).Value;
            int[] sizes = [16, 24, 32, 48, 256];
            System.Array.ForEach(sizes, size => {
                using Bitmap? loaded = DrawingUtilities.LoadBitmapWithScaleDown(icon, size, shell);
                Require(loaded is { } bitmap && Enumerable.Range(0, bitmap.Width * bitmap.Height).Any(pixel => bitmap.GetPixel(pixel % bitmap.Width, pixel / bitmap.Width).A > 0),
                    string.Create(CultureInfo.InvariantCulture, $"Invisible Yak icon in {path} at {size}px"));
            });
            return (plugin, owner, Canonical(Directory.EnumerateFiles(folder, NativeRhino, SearchOption.AllDirectories).Single()));
        }

        static void Require([DoesNotReturnIf(false)] bool condition, string detail) {
            if (!condition)
                throw new InvalidOperationException(detail);
        }

        static string Variable(string name) => Environment.GetEnvironmentVariable(name) ?? throw new InvalidOperationException($"Missing {name}");
    }

    private static bool HostFailure(Exception error)
        => error is InvalidOperationException or IOException or UnauthorizedAccessException or ArgumentException
            or ApplicationException or TypeLoadException or MissingMemberException or TypeInitializationException;

    // --- [PATHS]

    internal static bool DirectoryUnder(string directory, string path) {
        string full = Path.GetFullPath(path);
        if (!Path.Exists(full))
            return Path.GetDirectoryName(full) is { } parent && DirectoryUnder(directory, parent);
        string relative = Path.GetRelativePath(Canonical(directory), Canonical(full));
        return !Path.IsPathRooted(relative) && relative is not ".." && !relative.StartsWith(".." + Path.DirectorySeparatorChar, StringComparison.Ordinal);
    }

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

    // --- [CYCLES]

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void PrepareMetalWhenReady(Action render, Action<string> failed) {
        object core = Core(owner: null);
        object settings = AllSettings(core);
        MethodInfo deviceReady = core.GetType().GetMethod("IsDeviceReady") ?? throw new MissingMethodException(CyclesCore, "IsDeviceReady");
        SetSkipPreview(settings, value: true);
        int pending = 1;
        AddInitialisationCompleted(core, Changed);
        AddDeviceKernelReady(core, Changed);
        RhinoApp.Idle += Ready;
        RhinoApp.Closing += Closing;

        void Closing(object? sender, EventArgs args) => Finish();

        void Changed(object? _, EventArgs __) => Volatile.Write(ref pending, 1);

        void Ready(object? _, EventArgs __) {
            try {
                if (InitialisationFailed(core) || CompileProcessError(core))
                    throw new InvalidOperationException(GetFormattedCompileLog(core));
                if (Interlocked.Exchange(ref pending, 0) is 0 || !Initialised(core))
                    return;
                object metal = ((IEnumerable<object>)Devices(owner: null)).FirstOrDefault(IsMetal)
                    ?? throw new InvalidOperationException("RhinoCycles did not enumerate a Metal render device.");
                if (deviceReady.Invoke(core, BindingFlags.DoNotWrapExceptions, binder: null, [metal], CultureInfo.InvariantCulture) is not (true, { } actual))
                    return;
                Finish();
                SetSelectedDevice(settings, DeviceString(actual));
                ProfileLine(CyclesDevicePrefix + NiceName(actual));
                render();
            } catch (Exception error) when (HostFailure(error)) {
                Finish();
                failed(error.ToString());
            }
        }

        void Finish() {
            RhinoApp.Closing -= Closing;
            RhinoApp.Idle -= Ready;
            RemoveInitialisationCompleted(core, Changed);
            RemoveDeviceKernelReady(core, Changed);
        }
    }

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_It")]
    [return: UnsafeAccessorType(CyclesCore)]
    private static extern object Core([UnsafeAccessorType(CyclesCore)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_AllSettings")]
    [return: UnsafeAccessorType(CyclesAllSettings)]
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
    private static extern void SetSkipPreview([UnsafeAccessorType(CyclesAllSettings)] object settings, bool value);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_SelectedDeviceStr")]
    private static extern void SetSelectedDevice([UnsafeAccessorType(CyclesAllSettings)] object settings, string value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_Devices")]
    [return: UnsafeAccessorType("System.Collections.Generic.IEnumerable`1[[" + CyclesDevice + "]], System.Private.CoreLib")]
    private static extern object Devices([UnsafeAccessorType(CyclesDevice)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_IsMetal")]
    private static extern bool IsMetal([UnsafeAccessorType(CyclesDevice)] object device);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_DeviceString")]
    private static extern string DeviceString([UnsafeAccessorType(CyclesDevice)] object device);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_NiceName")]
    private static extern string NiceName([UnsafeAccessorType(CyclesDevice)] object device);

    // --- [RECEIPTS]

    internal static (string Device, string Output) ReadDeviceReceipt(string output)
        => output.Split(CyclesDevicePrefix, StringSplitOptions.None) switch {
            [_, var selected] when selected.IndexOf('\n', StringComparison.Ordinal) is var lineEnd && lineEnd >= 0
                && selected[..lineEnd].Trim() is { Length: > 0 } device => (device, selected[lineEnd..]),
            [_, _] => throw new InvalidDataException("Missing device name in the Cycles device marker."),
            _ => throw new InvalidDataException("Expected one Cycles device marker."),
        };

    private static void Publish(string path, string text) {
        string temporary = path + ".tmp";
        File.WriteAllText(temporary, text);
        File.Move(temporary, path, overwrite: true);
    }

    private static void ProfileLine(string message) {
        _ = PutLine(message);
        _ = Flush(nint.Zero);
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "fflush")]
    private static partial int Flush(nint stream);

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "puts", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int PutLine(string line);

    // --- [NATIVE_LIBRARIES]

    private static string[] LoadedRhinoLibraries()
        => [.. Enumerable.Range(0, checked((int)ImageCount()))
        .Select(static index => Marshal.PtrToStringUTF8(ImageName((uint)index)))
        .OfType<string>()
        .Where(static path => string.Equals(Path.GetFileName(path), NativeRhino, StringComparison.Ordinal))
        .Select(Canonical)];

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "_dyld_image_count")]
    private static partial uint ImageCount();

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "_dyld_get_image_name")]
    private static partial nint ImageName(uint index);
}
