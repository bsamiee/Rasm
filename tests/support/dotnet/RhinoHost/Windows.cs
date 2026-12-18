using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using System.Windows.Interop;
using System.Windows.Threading;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

internal static partial class RhinoPlatform {
    internal static partial string? AlertLog => null;

    internal static partial void Prepare(string application) {
        Resolver.Initialize(new FileInfo(application) switch {
            { Exists: false } => throw new FileNotFoundException("Rhino core DLL is missing.", application),
            { DirectoryName: { } parent } => parent,
            _ => throw new InvalidOperationException($"Rhino core DLL has no parent folder: {application}."),
        });
        Lazy<string[]> runtimes = new(static () => PlugInRuntimes(Resolver.RhinoSystemDirectory));
        AssemblyLoadContext.Default.Resolving += (context, name) =>
            runtimes.Value.Select(folder => AssemblyPath(folder, name)).FirstOrDefault(static path => path is not null) is { } path
                ? context.LoadFromAssemblyPath(path)
                : null;
    }

    private static string[] PlugInRuntimes(string system) {
        const string PlugIns = "Plug-ins";
        string[] roots = [Path.Join(system, PlugIns), Path.GetFullPath(Path.Join(system, "..", PlugIns))];
        EnumerationOptions search = new() {
            RecurseSubdirectories = true,
            AttributesToSkip = FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint,
        };
        return [.. roots.Where(Directory.Exists)
            .SelectMany(root => Directory.EnumerateDirectories(root, "net*.*", search))
            .Select(static folder => (Folder: folder, Version: RuntimeVersion(folder)))
            .Where(static runtime => runtime.Version is not { } version || version <= Environment.Version)
            .OrderByDescending(static runtime => runtime.Version)
            .ThenBy(static runtime => runtime.Folder, StringComparer.OrdinalIgnoreCase)
            .Select(static runtime => runtime.Folder)];
    }

    private static Version? RuntimeVersion(string folder) {
        string framework = Path.GetFileName(folder).Split('-', 2)[0];
        const string Net = "net";
        return framework.StartsWith(Net, StringComparison.OrdinalIgnoreCase) && Version.TryParse(framework.AsSpan(Net.Length), out Version? version)
            ? version
            : null;
    }

    private static string? AssemblyPath(string folder, AssemblyName requested) {
        string path = Path.Join(folder, requested.CultureName, $"{requested.Name}.dll");
        if (!File.Exists(path))
            return null;

        try {
            AssemblyName candidate = AssemblyName.GetAssemblyName(path);
            return AssemblyName.ReferenceMatchesDefinition(requested, candidate) &&
                   StringComparer.OrdinalIgnoreCase.Equals(requested.CultureName ?? string.Empty, candidate.CultureName ?? string.Empty) &&
                   (requested.Version is null || candidate.Version >= requested.Version) &&
                   (requested.GetPublicKeyToken() is not { } token || candidate.GetPublicKeyToken().AsSpan().SequenceEqual(token))
                ? path
                : null;
        } catch (BadImageFormatException) {
            return null;
        }
    }

    internal static partial IDisposable? Profile(string hostKind) => null;

    internal static partial void RequestWindowedLicense() { }

    internal static partial void EndHostedProcess(int status) { }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        if (work.IsCompleted)
            return;

        DispatcherFrame frame = new();
        DispatcherOperation? pending = null;
        bool invoking = false;
        EventHandler idle = (_, _) => {
            if (pending is null)
                Idle();
        };
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => frame.Continue = false);
        ComponentDispatcher.ThreadIdle += idle;
        try {
            pending = frame.Dispatcher.InvokeAsync(Idle, DispatcherPriority.ApplicationIdle);
            Dispatcher.PushFrame(frame);
        } finally {
            ComponentDispatcher.ThreadIdle -= idle;
            _ = pending?.Abort();
        }

        if (!work.IsCompleted)
            throw new InvalidOperationException($"The Rhino dispatcher exited before the {hostKind} run completed.");

        void Idle() {
            if (invoking || work.IsCompleted || !frame.Continue)
                return;

            pending = null;
            invoking = true;
            try {
                if (core.DoIdle())
                    pending = frame.Dispatcher.InvokeAsync(Idle, DispatcherPriority.ApplicationIdle);
            } catch (Exception error) {
                RhinoFaults.Current.Reported($"{nameof(RhinoCore)}.{nameof(RhinoCore.DoIdle)}", error);
            } finally {
                invoking = false;
            }
        }
    }

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(RhinoDoc doc, string hostKind) {
        uint serial = doc.RuntimeSerialNumber;
        if (RhinoDoc.FromRuntimeSerialNumber(serial) is null || doc.IsClosing)
            return;

        if (RhinoDoc.ActiveDoc?.RuntimeSerialNumber != serial)
            throw new InvalidOperationException($"Rhino cannot replace viewed {hostKind} document {serial} while another document is active.");

        doc.Modified = false;
        _ = Untitled() ?? throw new InvalidOperationException($"Rhino could not create the replacement {hostKind} document for {serial}.");
        if (RhinoDoc.FromRuntimeSerialNumber(serial) is not null)
            throw new InvalidOperationException($"Rhino did not close the replaced viewed {hostKind} document {serial}.");
    }
}
