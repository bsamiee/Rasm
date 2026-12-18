using System.Runtime.InteropServices;
using BenchmarkDotNet.Filters;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

public static class RhinoBenchHost {
    private static readonly AsyncLocal<CancellationToken> s_cancellation = new();

    public static T Run<T>(IO<T> effect, CancellationToken cancellationToken = default)
        => Session.Run(cancellationToken.CanBeCanceled ? IO.liftVAsync(() => effect.RunAsync(cancellationToken)) : effect).ThrowIfFail();

    public static T OnMainThread<T>(Func<T> body) => Run(IO.lift(body).OnMainThread);

    public static Unit OnMainThread(Action body) => Run(IO.lift(body).OnMainThread);

    public static IO<Unit> Native => RhinoProcess.Native.OnMainThread;

    public static (T Value, EnvIO Scope) OpenSession<T>(IO<T> setup, Action<T, CancellationToken>? validate = null,
        CancellationToken cancellationToken = default) {
        EnvIO scope = EnvIO.New(token: cancellationToken.CanBeCanceled ? cancellationToken : s_cancellation.Value);
        try {
            T value = Run(setup.OnMainThread.Scoped(Some(scope)));
            scope.Token.ThrowIfCancellationRequested();
            validate?.Invoke(value, scope.Token);
            scope.Token.ThrowIfCancellationRequested();
            return (value, scope);
        } catch (Exception setupFailure) {
            try {
                _ = Run(Released(scope));
            } catch (Exception releaseFailure) {
                throw new AggregateException(setupFailure, releaseFailure);
            }
            throw;
        }
    }

    internal static void CloseSession(ref EnvIO? scope, IO<Unit>? verify = null)
        => Optional(Interlocked.Exchange(ref scope, value: null))
            .Iter(held => Run((held.Token.IsCancellationRequested ? unitIO : verify ?? unitIO).Ensuring(Released(held))));

    internal static IO<RhinoDoc> HeadlessDocument
        => Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Headless), RhinoProcess.Closed).OnMainThread;

    private static IO<Unit> Released(EnvIO scope)
        => IO.lift(scope.DisposeResources).Ensuring(IO.lift(scope.DisposeNonResources)).OnMainThread;

    internal static IO<T> Cancellable<T>(IO<T> work)
        => IO.liftVAsync(async environment => {
            CancellationToken previous = s_cancellation.Value;
            s_cancellation.Value = environment.Token;
            try {
                return await work.RunAsync(environment).ConfigureAwait(false);
            } finally {
                s_cancellation.Value = previous;
            }
        });
}

internal static partial class RhinoProcess {
    internal const string HostKind = "benchmark";

    private static async partial Task<int> RunAsync(string[] args, string launchDirectory) {
        using CancellationTokenSource cancellation = new();
        ConsoleCancelEventHandler interrupt = (_, signal) => {
            signal.Cancel = true;
            _ = cancellation.CancelAsync();
        };
        Console.CancelKeyPress += interrupt;
        try {
            return await BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, BenchHost.Rhino, launchDirectory,
                new SimpleFilter(static benchmark =>
                    (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                    (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))),
                static work => Boot.Bind(_ => Finished(RhinoBenchHost.Cancellable(work), "after benchmarks", Console.Error.WriteLine)),
                cancellationToken: cancellation.Token).ConfigureAwait(false);
        } finally {
            Console.CancelKeyPress -= interrupt;
        }
    }
}
