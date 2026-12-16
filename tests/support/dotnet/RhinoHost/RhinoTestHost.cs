using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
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

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {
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

    private sealed class TestSkin : Skin;

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Expect.RunSafeAsync(effect);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body) => RhinoProcess.Bound(new TestSkin()).Bind(_ => body).Bracket().OnMainThread;

    public static IO<T> Native<T>(IO<T> body) => RhinoProcess.Native.Bind(_ => body).Bracket().OnMainThread;

    public static IO<T> Observed<T>(HostEvent<T> notice, IO<Unit> trigger, TimeSpan timeout)
        => (from raised in IO.lift(static () => new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously))
            from subscribed in notice.Subscribe(value => ignore(raised.TrySetResult(value))).OnMainThread
            from started in trigger.OnMainThread
            from received in Session.Waited(token => RhinoProcess.WaitForAsync(raised.Task, notice.Label, timeout, token), notice.Label)
            select received).Bracket();

    internal static IO<Unit> CancelBeforeResume(CancellationTokenSource source)
        => IO.liftAsync(async () => {
            await source.CancelAsync();
            await Task.Yield();
            return unit;
        });

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        from doc in RhinoProcess.Opened(RhinoPlatform.Mode).OnMainThread
        select new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Ensuring(RhinoProcess.Closed(doc)).OnMainThread);

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => new DocumentSource.Headless().Use(doc => body(doc).OnMainThread);

    public static (bool Valid, string Log) Audit(RhinoDoc doc) => RhinoProcess.Audit(doc);

    public static IO<RhinoView> View(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size)
        => Products.Acquired(IO.lift(() => RhinoProcess.Floating(doc, title, projection, size)).OnMainThread,
            static view => Products.Accepted(view.Close).OnMainThread);

    public static void PointsClose(Point3d expected, Point3d actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Expect.Close(expected, actual, tolerance, static (first, second) => first.IsValid && second.IsValid ? first.DistanceTo(second) : double.NaN, context);

    public static IO<Unit> Write(RhinoDoc doc, string path)
        => (from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false, WriteUserData = true })
            from saved in Products.Accepted(() => doc.Write3dmFile(path, options))
            select saved).Bracket().OnMainThread;

    private static IO<Unit> Attached(RhinoDoc doc)
        => (from folder in use(Fixtures.Folder, static owned => owned.Settle(TestResult.Failed))
            let file = Path.Combine(folder.Value.FullName, $"{doc.RuntimeSerialNumber}.3dm")
            from written in Write(doc, file)
            from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
            select unit).Bracket();
}

internal static partial class RhinoProcess {
    internal const string HostKind = "test";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments));
}
