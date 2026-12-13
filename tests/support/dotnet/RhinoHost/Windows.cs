using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Eto.Forms;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    // --- [LIFETIME]

    internal static partial string? AlertLog => null;

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind) {
        Resolver.Initialize(new FileInfo(application) switch {
            { Exists: false } => throw new FileNotFoundException("Rhino core DLL is missing.", application),
            { DirectoryName: { } parent } => parent,
            _ => throw new InvalidOperationException($"Rhino core DLL has no parent folder: {application}."),
        });
        ImmutableArray<string> runtimes = [.. Directory.EnumerateDirectories(
            Path.GetFullPath(Path.Join(Resolver.RhinoSystemDirectory, "..", "Plug-ins")), "net*.*", new EnumerationOptions { RecurseSubdirectories = true, MatchType = MatchType.Simple })];
        AssemblyLoadContext.Default.Resolving += (context, name) =>
            runtimes
                .Select(folder => Path.Combine(folder, $"{name.Name}.dll"))
                .Where(File.Exists)
                .Select(context.LoadFromAssemblyPath)
                .FirstOrDefault();
        return null;
    }

    internal static partial IDisposable? Reserve(string hostKind) => null;

    internal static partial void RequestWindowedLicense() { }

    internal static partial void EndHostedProcess(int status) { }

    // --- [PUMP]

    private const uint Infinite = uint.MaxValue;
    private const uint AllInput = 0x04FF;
    private const uint InputAvailable = 0x0004;
    private const uint Completed = 0x0000;
    private const uint Queued = Completed + 1u;
    private const uint Drained = 0x0102;

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        using WaitHandle completed = ((IAsyncResult)work).AsyncWaitHandle;
        nint handle = completed.SafeWaitHandle.DangerousGetHandle();
        IO<Next<uint, Unit>> idle = IO.lift(() => Next.Loop<uint, Unit>(core.DoIdle() ? 0u : Infinite));
        _ = Monad.recur(0u, milliseconds =>
            IO.lift(() => Wait(count: 1u, in handle, milliseconds, AllInput, InputAvailable)).Bind(signal => signal switch {
                Completed => IO.pure(Next.Done<uint, Unit>(unit)),
                Queued => IO.lift(() => {
                    _ = core.DoEvents();
                    Application.Instance?.RunIteration();
                    return Next.Loop<uint, Unit>(0u);
                }),
                Drained => idle,
                _ => throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Rhino could not wait on window messages and the {hostKind} run."),
            })).As().Run();
    }

    [LibraryImport("user32", EntryPoint = "MsgWaitForMultipleObjectsEx", SetLastError = true)]
    private static partial uint Wait(uint count, in nint handles, uint milliseconds, uint wakeMask, uint flags);

    // --- [DOCUMENTS]

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(RhinoDoc doc, string hostKind)
        => _ = (doc switch {
            { IsHeadless: true } => IO.lift(doc.Dispose),
            _ => (from serial in IO.lift(() => {
                doc.Modified = false;
                return doc.RuntimeSerialNumber;
            })
                  from replacement in use(static () => RhinoDoc.Create(modelTemplateFileName: null), static replacement => IO.lift(replacement.Dispose))
                  select serial)
                .Bind(serial => when(RhinoDoc.OpenDocuments().Any(open => open.RuntimeSerialNumber == serial),
                    IO.fail<Unit>(Error.New(new InvalidOperationException($"Rhino did not close the replaced viewed {hostKind} document.")))).As())
                .Bracket(),
        }).Run();
}
