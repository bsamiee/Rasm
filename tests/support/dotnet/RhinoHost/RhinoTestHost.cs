using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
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

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {
    private readonly Atom<Option<string>> _abandoned = Atom(Option<string>.None);

    private IO<Unit> Usable
        => IO.lift(() => _abandoned.Value.Match(
            Some: static name => Fin.Fail<Unit>(Error.New(new InvalidOperationException(
                $"The runner cancelled {name} while it could still hold Rhino's main thread. No further tests can use this host."))),
            None: static () => unit));

    public async ValueTask InitializeAsync() {
        _ = await RhinoProcess.Boot.RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoPlatform.Mode} mode.");
    }

    public async ValueTask DisposeAsync()
        => _ = await when(RhinoProcess.Booted, _abandoned.Value.IsSome
                ? RhinoProcess.Stopped >> Usable
                : RhinoProcess.Finished(unitIO, "after the last test", Diagnose)).As()
            .RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);

    public async ValueTask OnTestStartingAsync(IXunitTest test)
        => _ = await (Usable >> RhinoFaults.Current.Checked($"before {test.TestDisplayName}", Diagnose)).RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test) {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        _ = _abandoned.Swap(held => cancellation.IsCancellationRequested ? held | Some(test.TestDisplayName) : held);
        _ = await RhinoFaults.Current.Checked($"during {test.TestDisplayName}", static line => TestContext.Current.TestOutputHelper?.Write(line))
            .RunAsync(cancellation).ConfigureAwait(false);
    }

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Expect.RunSafeAsync(effect);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body) => RhinoProcess.Bound(new RhinoProcess.HostSkin()).Bind(_ => body).Bracket().OnMainThread;

    public static IO<T> Native<T>(IO<T> body) => RhinoProcess.Native.Bind(_ => body).Bracket().OnMainThread;

    public static IO<Unit> Applied<TDefinition>(Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => RhinoProcess.Applied(typeof(TDefinition).Assembly, TDefinition.Definition.Apply(registered));

    public static IO<T> Observed<T>(HostEvent<T> notice, IO<Unit> trigger)
        => (from raised in IO.lift(static () => new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously))
            from subscribed in notice.Subscribe(value => ignore(raised.TrySetResult(value))).OnMainThread
            from started in trigger.OnMainThread
            from received in Session.Waited(raised.Task.WaitAsync, notice.Label)
            select received).Bracket();

    internal static IO<Unit> CancelBeforeResume(CancellationTokenSource source)
        => IO.liftAsync(async () => {
            await source.CancelAsync();
            await Task.Yield();
            return unit;
        });

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        RhinoProcess.Opened(RhinoPlatform.Mode).Map(static doc => new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Ensuring(RhinoProcess.Closed(doc)).OnMainThread)).Uninterrupted.OnMainThread;

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => new DocumentSource.Headless().Use(doc => body(doc).OnMainThread);

    public static (bool Valid, string Log) Audit(RhinoDoc doc) => RhinoProcess.Audit(doc);

    public static IO<RhinoView> View(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size) => RhinoProcess.Floating(doc, title, projection, size);

    public static void PointsClose(Point3d expected, Point3d actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Expect.Close(expected, actual, tolerance, static (first, second) => first.IsValid && second.IsValid ? first.DistanceTo(second) : double.NaN, context);

    public static IO<Unit> Write(RhinoDoc doc, string path)
        => use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false, WriteUserData = true })
            .Bind(options => Calls.Accepted(() => doc.Write3dmFile(path, options))).Bracket().OnMainThread;

    private static IO<Unit> Attached(RhinoDoc doc)
        => (from folder in use(Fixtures.Folder, static owned => owned.Settle(TestResult.Failed))
            let file = Path.Combine(folder.Value.FullName, $"{doc.RuntimeSerialNumber}.3dm")
            from written in Write(doc, file)
            from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
            select unit).Bracket();
}

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    private const string Bundle = "RhinoDLR_Python.rhp";

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(Calls.Accepted(static () => PythonScript.Create() is not null
            || (OperatingSystem.IsMacOS()
                && (PlugIn.LoadPlugIn(Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Bundle, Bundle), out Guid _)
                    is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded)
                && PythonScript.Create() is not null)).OnMainThread).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

internal static partial class RhinoProcess {
    internal const string HostKind = "test";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments));
}
