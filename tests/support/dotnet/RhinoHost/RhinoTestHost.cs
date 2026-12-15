using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {

    // --- [CHECKS]

    public async ValueTask InitializeAsync() {
        _ = await RhinoProcess.Boot.RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoPlatform.Mode} mode.");
    }

    public async ValueTask DisposeAsync()
        => _ = await when(RhinoProcess.Booted, RhinoProcess.Finished(IO.pure(unit), "after the last test", Diagnose)).As().RunAsync(CancellationToken.None).ConfigureAwait(false);

    public async ValueTask OnTestStartingAsync(IXunitTest test)
        => _ = await RhinoFaults.Current.Checked($"before {test.TestDisplayName}", Diagnose).RunAsync(CancellationToken.None).ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test)
        => _ = await RhinoFaults.Current.Checked($"during {test.TestDisplayName}", static line => TestContext.Current.TestOutputHelper?.Write(line)).RunAsync(CancellationToken.None).ConfigureAwait(false);

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    // --- [EFFECTS]

    private sealed class TestSkin : Skin;

    public static async Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) {
        using EnvIO environment = EnvIO.New(token: TestContext.Current.CancellationToken);
        return await effect.RunSafeAsync(environment).ConfigureAwait(false);
    }

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body)
        => use(Session.Bind(new TestSkin(), typeof(RhinoHost).Assembly, NullLogger.Instance), static _ => Session.Close)
            .Bind(_ => body).Bracket().OnMainThread;

    public static IO<T> Native<T>(IO<T> body)
        => (from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            from loaded in Products.Accepted(() => PlugIn.LoadPlugIn(id))
            from plugIn in IO.lift(() => Conversions.Required(PlugIn.Find(id)))
            from session in use(Session.Bind(plugIn, typeof(RhinoHost).Assembly, NullLogger.Instance), static _ => Session.Close)
            from result in body
            select result).Bracket().OnMainThread;

    internal static IO<Unit> CancelBeforeResume(CancellationTokenSource source)
        => IO.liftAsync(async () => {
            await source.CancelAsync();
            await Task.Yield();
            return unit;
        });

    // --- [DOCUMENTS]

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        from doc in RhinoProcess.Opened.OnMainThread
        select new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Finally(RhinoProcess.Closed(doc)).OnMainThread);

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => new DocumentSource.Headless().Use(doc => body(doc).OnMainThread);

    public static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    private static IO<Unit> Attached(RhinoDoc doc)
        => (from folder in use(static () => Directory.CreateTempSubdirectory(), static folder => IO.lift(() => folder.Delete(recursive: true)))
            let file = Path.Combine(folder.FullName, $"{doc.RuntimeSerialNumber}.3dm")
            from written in Products.Accepted(() => doc.Write3dmFile(file, new FileWriteOptions { SuppressDialogBoxes = true }))
            from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
            select unit).Bracket();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoProcess {

    internal const string HostKind = "test";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments));
}
