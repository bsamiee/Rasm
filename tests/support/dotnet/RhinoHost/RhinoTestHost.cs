using System.Collections.Concurrent;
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
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {
    private static readonly ConcurrentBag<object> s_abandonedFixtures = [];
    private static readonly Atom<Option<string>> s_abandoned = Atom(Option<string>.None);

    private static IO<Unit> Usable
        => IO.lift(static () => s_abandoned.Value.Match(
            Some: static name => Fin.Fail<Unit>(Error.New(new InvalidOperationException(
                $"The runner cancelled {name} while it could still hold Rhino's main thread. No further tests can use this host."))),
            None: static () => unit));

    public async ValueTask InitializeAsync() {
        _ = await RhinoProcess.Boot.RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoPlatform.Mode} mode.");
    }

    public async ValueTask DisposeAsync()
        => _ = await when(RhinoProcess.Booted, s_abandoned.Value.IsSome
                ? RhinoProcess.StopRequested >> Usable
                : RhinoProcess.Finished(unitIO, "after the last test", Diagnose)).As()
            .RunAsync(CancellationToken.None).ConfigureAwait(false);

    public async ValueTask OnTestStartingAsync(IXunitTest test)
        => _ = await (Usable >> RhinoFaults.Current.Checked($"before {test.TestDisplayName}", Diagnose)).RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test)
        => _ = await (MayStillBeRunning(test, TestContext.Current.CancellationToken)
                ? IO.lift(() => ignore(s_abandoned.Swap(held => held | Some(test.TestDisplayName))))
                : RhinoFaults.Current.Checked($"during {test.TestDisplayName}", static line => TestContext.Current.TestOutputHelper?.Write(line)))
            .RunAsync(CancellationToken.None).ConfigureAwait(false);

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Expect.RunSafeAsync(Usable >> effect);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body) => (RhinoProcess.Bound().OnMainThread >> body.OnMainThread).Bracket();

    public static IO<T> Native<T>(IO<T> body) => (RhinoProcess.Native.OnMainThread >> body.OnMainThread).Bracket();

    public static IO<Unit> Applied<TDefinition>(Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => RhinoProcess.Applied(typeof(TDefinition).Assembly, TDefinition.Definition.Apply(registered));

    public static IO<T> Observed<T>(HostEvent<T> notice, IO<Unit> trigger)
        => IO.env.Bind(caller =>
            (from raised in IO.lift(static () => new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously))
             from scope in Scopes.Acquired(IO.lift(static () => EnvIO.New(token: CancellationToken.None)), static held => IO.lift(held.Dispose).OnMainThread)
             from subscribed in notice.Subscribe(value => ignore(raised.TrySetResult(value))).Scoped(scope.Resources).OnMainThread
             from started in trigger.Scoped(Some(caller)).OnMainThread
             from received in raised.Task.IsCompletedSuccessfully ? IO.liftAsync(env => raised.Task.WaitAsync(env.Token)) : Session.Waited(raised.Task.WaitAsync, notice.Label)
             select received).Bracket());

    internal static IO<Unit> CancelBeforeResume(CancellationTokenSource source)
        => IO.liftAsync(async () => {
            await source.CancelAsync();
            await Task.Yield();
            return unit;
        });

    public static IO<Fixture<RhinoDoc>> Document
        => Usable >> RhinoProcess.Opened(RhinoPlatform.Mode)
            .Transferring(static doc => IO.lift(() => {
                uint serial = doc.RuntimeSerialNumber;
                return OwnedFixture(doc, result =>
                    when(IO.lift(() => result is TestResult.Failed || RhinoFaults.Current.Pending), Attached(serial)).As()
                        .Ensuring(WithLiveDocument(serial, _ => RhinoProcess.Closed(doc)).Map(unit)));
            }), static doc => RhinoProcess.Closed(doc).OnMainThread).OnMainThread;

    internal static Fixture<T> OwnedFixture<T>(T value, Func<TestResult, IO<Unit>> settle) {
        ITestContext context = TestContext.Current;
        ITest? test = context.Test;
        CancellationToken cancellation = context.CancellationToken;
        return new Fixture<T>(value, result => IO.lift(() => s_abandoned.Value.IsSome || MayStillBeRunning(test, cancellation))
            .Bind(abandoned => abandoned ? IO.lift(() => s_abandonedFixtures.Add((value, settle))) : settle(result)));
    }

    private static bool MayStillBeRunning(ITest? test, CancellationToken cancellation)
        => test is IXunitTest { Timeout: > 0 } && cancellation.IsCancellationRequested;

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => new DocumentSource.Headless().Use(doc => body(doc).OnMainThread);

    public static (bool Valid, string Log) Audit(RhinoDoc doc) => RhinoProcess.Audit(doc);

    public static IO<RhinoView> View(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size) => RhinoProcess.Floating(doc, title, projection, size);

    public static void PointsClose(Point3d expected, Point3d actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Expect.Close(expected, actual, tolerance, static (first, second) => first.IsValid && second.IsValid ? first.DistanceTo(second) : double.NaN, context);

    public static IO<Unit> Write(RhinoDoc doc, string path)
        => IO.lift(() => {
            using FileWriteOptions options = new() { SuppressDialogBoxes = true, UpdateDocumentPath = false, WriteUserData = true };
            return Fault.Unless(doc.Write3dmFile(path, options), RhinoReason.Declined, path);
        }).OnMainThread;

    private static IO<Option<T>> WithLiveDocument<T>(uint serial, Func<RhinoDoc, IO<T>> body)
        => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Filter(static doc => !doc.IsClosing))
            .Bind(live => live.Traverse(body).As()).OnMainThread;

    private static IO<Unit> Attached(uint serial)
        => (from folder in use(static () => new TemporaryFolder())
            let name = $"{serial}.3dm"
            let file = Path.Join(folder.Root.FullName, name)
            from written in WithLiveDocument(serial, doc => Write(doc, file))
            from attached in when(written.IsSome, IO.liftAsync(environment => File.ReadAllBytesAsync(file, environment.Token))
                .Bind(bytes => IO.lift(() => TestContext.Current.AddAttachment(name, bytes)))).As()
            select unit).Bracket();
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    internal const string HostKind = "test";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments));
}
