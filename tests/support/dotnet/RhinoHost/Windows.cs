using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using System.Windows.Interop;
using System.Windows.Threading;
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

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        DispatcherFrame frame = new();
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => frame.Continue = false);
        _ = use(() => {
            EventHandler idle = (_, _) => _ = Idled(core).RunAsync(CancellationToken.None).AsTask();
            ComponentDispatcher.ThreadIdle += idle;
            return idle;
        }, static idle => IO.lift(() => ComponentDispatcher.ThreadIdle -= idle))
            .Bind(_ => IO.lift(() => Dispatcher.PushFrame(frame)))
            .Bracket()
            .Bind(_ => when(!work.IsCompleted, IO.fail<Unit>(Error.New(new InvalidOperationException($"The Rhino dispatcher shut down before the {hostKind} run completed.")))).As())
            .Run();
    }

    private static IO<Unit> Idled(RhinoCore core)
        => Monad.recur(unit, _ => IO.lift(core.DoIdle).Bind(static more => more switch {
            true => IO.liftVAsync(static async () => {
                await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
                return Next.Loop<Unit, Unit>(unit);
            }),
            false => IO.pure(Next.Done<Unit, Unit>(unit)),
        })).As()
            .Catch(static error => IO.lift(() => RhinoFaults.Current.Reported($"{nameof(RhinoCore)}.{nameof(RhinoCore.DoIdle)}", error.ToException()))).As();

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
