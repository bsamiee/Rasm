using System.Runtime.InteropServices;
using Rasm.Rhino.Document.Files;
using Rhino;
using Rhino.FileIO;
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {

    // --- [CHECKS]

    public async ValueTask InitializeAsync() {
        _ = await RhinoProcess.Boot.RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoPlatform.Mode} mode.");
    }

    public async ValueTask DisposeAsync() =>
        _ = await when(RhinoProcess.Booted, RhinoProcess.Finished(IO.pure(unit), "after the last test", Diagnose)).As().RunAsync(CancellationToken.None).ConfigureAwait(false);

    public async ValueTask OnTestStartingAsync(IXunitTest test) =>
        _ = await RhinoFaults.Current.Checked($"before {test.TestDisplayName}", Diagnose).RunAsync(CancellationToken.None).ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test) =>
        _ = await RhinoFaults.Current.Checked($"during {test.TestDisplayName}", static line => TestContext.Current.TestOutputHelper?.Write(line)).RunAsync(CancellationToken.None).ConfigureAwait(false);

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    // --- [EFFECTS]

    private sealed class TestSkin : Skin;

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Session.RunSafeAsync(effect, TestContext.Current.CancellationToken);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body) =>
        (from session in use(Session.Bind(new TestSkin(), typeof(RhinoHost)), static _ => Session.Close)
         from result in body
         select result).Bracket().OnUiThread();

    // --- [DOCUMENTS]

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        from doc in RhinoProcess.Opened.OnUiThread()
        select new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Finally(RhinoProcess.Closed(doc)).OnUiThread());

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => Documents.With(new DocumentSource.Headless(None), doc => body(doc).OnUiThread());

    public static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    private static IO<Unit> Attached(RhinoDoc doc) =>
        (from folder in use(static () => Directory.CreateTempSubdirectory(), static folder => IO.lift(() => folder.Delete(recursive: true)))
         let file = Path.Combine(folder.FullName, $"{doc.RuntimeSerialNumber}.3dm")
         from written in Products.Accepted(() => doc.Write3dmFile(file, new FileWriteOptions { SuppressDialogBoxes = true }))
         from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
         select unit).Bracket();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoProcess {

    internal const string HostKind = "test";

    [STAThread]
    private static int Main(string[] args) =>
        Run(args, static arguments => TestPlatformTestFramework.RunAsync(arguments, TestExtensions.AddSelfRegisteredExtensions));
}
