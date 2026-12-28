using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using System.Windows.Interop;
using System.Windows.Threading;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial void Prepare(string application) {
        Resolver.Initialize(new FileInfo(application) switch {
            { Exists: false } => throw new FileNotFoundException("Rhino core DLL is missing.", application),
            { DirectoryName: { } parent } => parent,
            _ => throw new InvalidOperationException($"Rhino core DLL has no parent folder: {application}."),
        });
        Func<AssemblyName, string?> path = PlugInAssemblyPath(Resolver.RhinoSystemDirectory);
        AssemblyLoadContext.Default.Resolving += Resolve;

        Assembly? Resolve(AssemblyLoadContext context, AssemblyName name) => path(name) is { } found ? context.LoadFromAssemblyPath(found) : null;
    }

    internal static Func<AssemblyName, string?> PlugInAssemblyPath(string system) {
        Lazy<string[]> runtimes = new(() => PlugInRuntimes(system, Environment.Version, Environment.OSVersion.Version));
        return requested => {
            string file = $"{requested.Name}.dll";
            byte[]? token = requested.GetPublicKeyToken();
            return runtimes.Value.Select(folder => Path.Join(folder, requested.CultureName, file))
                .Where(File.Exists)
                .FirstOrDefault(path => ReadAssemblyName(path) is { } candidate &&
                    AssemblyName.ReferenceMatchesDefinition(requested, candidate) &&
                    requested.CultureName.AsSpan().Equals(candidate.CultureName, StringComparison.OrdinalIgnoreCase) &&
                    (requested.Version is null || candidate.Version >= requested.Version) &&
                    (token is null || candidate.GetPublicKeyToken().AsSpan().SequenceEqual(token)));
        };
    }

    private static string[] PlugInRuntimes(string system, Version runtime, Version windows) {
        const string PlugIns = "Plug-ins";
        string[] roots = [Path.Join(system, PlugIns), Path.GetFullPath(Path.Join(system, "..", PlugIns))];
        EnumerationOptions search = new() {
            RecurseSubdirectories = true,
            AttributesToSkip = FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint,
        };
        return [.. roots.Where(Directory.Exists)
            .SelectMany(root => Directory.EnumerateDirectories(root, "net*.*", search))
            .Select(folder => (Folder: folder, Runtime: CompatibleRuntime(folder, runtime, windows)))
            .Where(static candidate => candidate.Runtime is not null)
            .OrderByDescending(static candidate => candidate.Runtime?.Framework)
            .ThenByDescending(static candidate => candidate.Runtime?.Windows)
            .ThenBy(static candidate => candidate.Folder, StringComparer.OrdinalIgnoreCase)
            .Select(static candidate => candidate.Folder)];
    }

    private static (Version Framework, Version? Windows)? CompatibleRuntime(string folder, Version runtime, Version windows) {
        string[] framework = Path.GetFileName(folder).Split('-', 2);
        const string Net = "net";
        const string Windows = "windows";
        return framework[0].StartsWith(Net, StringComparison.OrdinalIgnoreCase) &&
               Version.TryParse(framework[0].AsSpan(Net.Length), out Version? version) && version <= runtime
            ? framework switch {
                [_] => (version, null),
                [_, var platform] when platform.Equals(Windows, StringComparison.OrdinalIgnoreCase) => (version, new Version()),
                [_, var platform] when platform.StartsWith(Windows, StringComparison.OrdinalIgnoreCase) &&
                    Version.TryParse(platform.AsSpan(Windows.Length), out Version? minimum) && minimum <= windows => (version, minimum),
                _ => null,
            }
            : null;
    }

    private static AssemblyName? ReadAssemblyName(string path) {
        try {
            return AssemblyName.GetAssemblyName(path);
        } catch (Exception error) when (error is BadImageFormatException or FileNotFoundException or DirectoryNotFoundException) {
            return null;
        }
    }

    internal static partial string[] Enter(DirectoryInfo home) {
        string temporary = home.CreateSubdirectory("Temp").FullName;
        Environment.SetEnvironmentVariable("HOME", home.FullName);
        Environment.SetEnvironmentVariable("USERPROFILE", home.FullName);
        Environment.SetEnvironmentVariable("TEMP", temporary);
        Environment.SetEnvironmentVariable("TMP", temporary);
        Environment.SetEnvironmentVariable("APPDATA", home.CreateSubdirectory(Path.Join("AppData", "Roaming")).FullName);
        Environment.SetEnvironmentVariable("LOCALAPPDATA", home.CreateSubdirectory(Path.Join("AppData", "Local")).FullName);
        return ["/notemplate", $"/scheme={home.Name}"];
    }

    internal static partial void RequestWindowedLicense() { }

    internal static partial void EndHostedProcess(int status) { }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work) {
        _ = unless(work.IsCompleted, IO.lift(Dispatch)).As().Run();

        void Dispatch() {
            DispatcherFrame frame = new();
            DispatcherTimer wake = new(DispatcherPriority.ApplicationIdle, frame.Dispatcher);
            bool invoking = false;
            Action run = ProcessIdle;
            EventHandler idle = (sender, _) => (!invoking && !work.IsCompleted && frame.Continue && (sender == wake || !wake.IsEnabled) ? run : null)?.Invoke();
            wake.Tick += idle;
            work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => frame.Continue = false);
            ComponentDispatcher.ThreadIdle += idle;
            try {
                wake.Start();
                Dispatcher.PushFrame(frame);
            } finally {
                ComponentDispatcher.ThreadIdle -= idle;
                wake.Stop();
            }

            _ = guard<Error>(work.IsCompleted, () => Error.New(new InvalidOperationException(
                "The Rhino dispatcher exited before the run completed."))).ToFin().ThrowIfFail();

            void ProcessIdle() {
                invoking = true;
                wake.Stop();
                wake.IsEnabled = Try.lift(core.DoIdle).Run().IfFail(static error => {
                    RhinoFaults.Reported($"{nameof(RhinoCore)}.{nameof(RhinoCore.DoIdle)}", error.ToException());
                    return false;
                }) && !work.IsCompleted && frame.Continue;
                invoking = false;
            }
        }
    }

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(uint serial) {
        uint? active = RhinoDoc.ActiveDoc?.RuntimeSerialNumber;
        _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static current => !current.IsClosing).Iter(Replace);

        void Replace(RhinoDoc current) {
            _ = guard<Error>(active == serial, () => Error.New(new InvalidOperationException(
                $"Rhino cannot replace viewed document {serial} while the active document is {active?.ToString(CultureInfo.InvariantCulture) ?? "missing"}."))).ToFin().ThrowIfFail();

            bool modified = current.Modified;
            current.Modified = false;
            try {
                _ = Untitled() ?? throw new InvalidOperationException($"Rhino could not create the replacement document for {serial}.");
                _ = guard<Error>(RhinoDoc.FromRuntimeSerialNumber(serial) is null, () => Error.New(new InvalidOperationException(
                    $"Rhino did not close the replaced viewed document {serial}."))).ToFin().ThrowIfFail();
            } catch {
                _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(remaining => modified && !remaining.IsClosing)
                    .Iter(static remaining => remaining.Modified = true);
                throw;
            }
        }
    }
}
