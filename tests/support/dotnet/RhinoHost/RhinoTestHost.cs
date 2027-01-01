using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {
    private static readonly ConcurrentBag<object> s_abandonedFixtures = [];
    private static readonly Atom<Option<string>> s_abandoned = Atom(Option<string>.None);

    internal static IO<Fixture<RhinoDoc>> Document
        => Usable >> RhinoProcess.Opened(RhinoPlatform.Mode)
            .Transferring(static doc => IO.lift(() => {
                uint serial = doc.RuntimeSerialNumber;
                return OwnedFixture(doc, result =>
                    when(IO.lift(() => result is TestResult.Failed || RhinoProcess.Faults.Pending), Attached(serial)).As()
                        .Ensuring(WithLiveDocument(serial, _ => RhinoProcess.Closed(doc)).Map(unit)));
            }), static doc => RhinoProcess.Closed(doc).OnMainThread).OnMainThread;

    private static IO<Unit> Usable
        => IO.lift(static () => s_abandoned.Value.Match(
            Some: static name => Fin.Fail<Unit>(Error.New(new InvalidOperationException(
                $"The runner cancelled {name} while it could still hold Rhino's main thread. No further tests can use this host."))),
            None: static () => unit));

    public async ValueTask InitializeAsync() {
        _ = await RhinoProcess.BootAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoPlatform.Mode} mode.");
    }

    public async ValueTask OnTestStartingAsync(IXunitTest test)
        => _ = await (Usable >> RhinoProcess.Faults.Checked($"before {test.TestDisplayName}", Diagnose)).RunTestAsync().ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test)
        => _ = await (MayStillBeRunning(test, TestContext.Current.CancellationToken)
                ? IO.lift(() => ignore(s_abandoned.Swap(held => held | Some(test.TestDisplayName))))
                : RhinoProcess.Faults.Checked($"during {test.TestDisplayName}", static line => TestContext.Current.TestOutputHelper?.Write(line)))
            .RunAsync(CancellationToken.None).ConfigureAwait(false);

    internal static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Expect.RunSafeAsync(Usable >> effect);
    internal static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();
    internal static Task<T> RunOnMainThreadAsync<T>(IO<T> work) => RunAsync(work.Bracket().OnMainThread);
    internal static IO<T> Bound<T>(IO<T> body) => InSession(RhinoProcess.Bound(), body);
    internal static IO<T> Native<T>(IO<T> body) => InSession(RhinoProcess.Native, body);

    private static IO<T> InSession<T>(IO<Unit> session, IO<T> body) => (session.OnMainThread >> body.OnMainThread).Bracket();

    internal static async Task<T> InDocumentAsync<T>(Fixtures fixtures, Func<RhinoDoc, IO<T>> body, IO<Unit>? session = null) {
        IO<T> work = body(await fixtures.TakeAsync(Document).ConfigureAwait(false));
        return await (session is null ? RunOnMainThreadAsync(work) : RunAsync(InSession(session, work))).ConfigureAwait(false);
    }

    internal static IO<Unit> Applied<TDefinition>() where TDefinition : IDefined<PlugInDefinition>
        => RhinoProcess.Applied(typeof(TDefinition).Assembly, TDefinition.Definition.Apply());

    internal static IO<T> Observed<T>(HostEvent<T> notice, IO<Unit> trigger)
        => IO.env.Bind(caller =>
            (from raised in IO.lift(static () => new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously))
             from scope in Scopes.Acquired(IO.lift(static () => EnvIO.New(token: CancellationToken.None)), static held => IO.lift(held.Dispose).OnMainThread)
             from subscribed in notice.Subscribe(value => ignore(raised.TrySetResult(value))).Scoped(scope.Resources).OnMainThread
             from started in trigger.Scoped(Some(caller)).OnMainThread
             from received in raised.Task.IsCompletedSuccessfully ? IO.liftAsync(env => raised.Task.WaitAsync(env.Token)) : Session.Waited(raised.Task.WaitAsync, notice.Label)
             select received).Bracket());

    internal static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => new DocumentSource.Headless().Use(doc => body(doc).OnMainThread);

    internal static void PointsClose(Point3d expected, Point3d actual, double tolerance, [CallerArgumentExpression(nameof(actual))] string context = "")
        => Expect.Close(expected, actual, tolerance, static (first, second) => first.IsValid && second.IsValid ? first.DistanceTo(second) : double.NaN, context);

    internal static IO<Unit> Write(RhinoDoc doc, string path)
        => IO.lift(() => {
            using FileWriteOptions options = new() { SuppressDialogBoxes = true, UpdateDocumentPath = false, WriteUserData = true };
            return Fault.Unless(doc.Write3dmFile(path, options), RhinoReason.Declined, path);
        }).OnMainThread;

    internal static IO<Unit> CancelBeforeResume(CancellationTokenSource source)
        => IO.liftAsync(async () => {
            await source.CancelAsync();
            await Task.Yield();
            return unit;
        });

    internal static Fixture<T> OwnedFixture<T>(T value, Func<TestResult, IO<Unit>> settle) {
        ITestContext context = TestContext.Current;
        ITest? test = context.Test;
        CancellationToken cancellation = context.CancellationToken;
        return new Fixture<T>(value, result => IO.lift(() => s_abandoned.Value.IsSome || MayStillBeRunning(test, cancellation))
            .Bind(abandoned => abandoned ? IO.lift(() => s_abandonedFixtures.Add((value, settle))) : settle(result)));
    }

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    private static bool MayStillBeRunning(ITest? test, CancellationToken cancellation)
        => test is IXunitTest { Timeout: > 0 } && cancellation.IsCancellationRequested;

    private static IO<Option<T>> WithLiveDocument<T>(uint serial, Func<RhinoDoc, IO<T>> body)
        => IO.lift(() => RhinoDoc.Live(serial)).Bind(live => live.Traverse(body).As()).OnMainThread;

    private static IO<Unit> Attached(uint serial)
        => (from folder in use(static () => new TemporaryFolder())
            let name = $"{serial}.3dm"
            let file = Path.Join(folder.Root.FullName, name)
            from written in WithLiveDocument(serial, doc => Write(doc, file))
            from attached in when(written.IsSome, IO.liftAsync(environment => File.ReadAllBytesAsync(file, environment.Token))
                .Bind(bytes => IO.lift(() => TestContext.Current.AddAttachment(name, bytes)))).As()
            select unit).Bracket();

    public async ValueTask DisposeAsync()
        => _ = await (s_abandoned.Value.IsSome ? RhinoProcess.StopRequested >> Usable : RhinoProcess.Finished("after the last test", Diagnose))
            .RunAsync(CancellationToken.None).ConfigureAwait(false);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    internal static async ValueTask<FilePath> FileAsync(this Fixtures fixtures, string name)
        => FilePath.From(await fixtures.PathAsync(name).ConfigureAwait(false)).ThrowIfFail();

    private static partial Task<int> RunAsync(string[] args)
        => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments));
}
