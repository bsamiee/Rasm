using System.Runtime.InteropServices;
using BenchmarkDotNet.Filters;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

public static class RhinoBenchHost {
    internal sealed class Scope(CancellationTokenSource cancellation) {
        private readonly EnvIO _environment = EnvIO.New(token: cancellation.Token, source: cancellation);

        internal CancellationToken Token => _environment.Token;

        internal T Run<T>(IO<T> work) => RhinoBenchHost.Run(IO.liftVAsync(() => RanAsync(work, cancellation)));

        internal IO<T> Within<T>(IO<T> work) => work.Scoped(Some(_environment));

        internal IO<Unit> Released => IO.lift(_environment.DisposeResources).OnMainThread.Ensuring(IO.lift(cancellation.Dispose));
    }

    public static T Run<T>(IO<T> effect, CancellationToken cancellationToken = default)
        => Session.Run(cancellationToken.CanBeCanceled ? IO.liftVAsync(() => RanAsync(effect, cancellationToken)) : effect).ThrowIfFail();

    private static async ValueTask<T> RanAsync<T>(IO<T> effect, CancellationToken cancellationToken) {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        return await RanAsync(effect, cancellation).ConfigureAwait(false);
    }

    private static async ValueTask<T> RanAsync<T>(IO<T> effect, CancellationTokenSource cancellation) {
        using EnvIO environment = EnvIO.New(token: cancellation.Token, source: cancellation);
        return await effect.RunAsync(environment).ConfigureAwait(false);
    }

    public static T OnMainThread<T>(Func<T> body) => Run(IO.lift(body).OnMainThread);

    public static Unit OnMainThread(Action body) => Run(IO.lift(body).OnMainThread);

    public static IO<Unit> Native => RhinoProcess.Native.OnMainThread;

    internal static (T Value, Scope Scope) OpenSession<T>(CancellationToken cancellationToken, IO<T> setup, Action<T, CancellationToken>? validate = null) {
        Scope scope = new(CancellationTokenSource.CreateLinkedTokenSource(cancellationToken));
        try {
            T value = Run(scope.Within(setup.OnMainThread));
            scope.Token.ThrowIfCancellationRequested();
            validate?.Invoke(value, scope.Token);
            scope.Token.ThrowIfCancellationRequested();
            return (value, scope);
        } catch (Exception setupFailure) {
            try {
                _ = Run(scope.Released);
            } catch (Exception releaseFailure) {
                throw new AggregateException(setupFailure, releaseFailure);
            }
            throw;
        }
    }

    internal static void CloseSession(ref Scope? scope, IO<Unit>? verify = null)
        => Optional(Interlocked.Exchange(ref scope, value: null)).Iter(held => Run(
            verify is { } check && !held.Token.IsCancellationRequested ? held.Within(check).Ensuring(held.Released) : held.Released));

    internal static IO<RhinoDoc> HeadlessDocument
        => Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Headless), RhinoProcess.Closed).OnMainThread;
}

internal static partial class RhinoProcess {
    internal const string HostKind = "benchmark";

    private static async partial Task<int> RunAsync(string[] args, string launchDirectory) {
        using CancellationTokenSource cancellation = new();
        TaskCompletionSource<bool> interrupted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        ConsoleCancelEventHandler interrupt = (_, signal) =>
            signal.Cancel |= interrupted.TrySetResult(true) || interrupted.Task.GetAwaiter().GetResult();
        Task forwarding = ForwardedAsync();
        Console.CancelKeyPress += interrupt;
        try {
            return await BenchmarkEntry.RunAsync(typeof(RhinoBenchHost).Assembly, args, BenchHost.Rhino, launchDirectory,
                new SimpleFilter(static benchmark =>
                    (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                    (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))),
                static work => Boot.Bind(_ => Finished(work, "after benchmarks", Console.Error.WriteLine)),
                cancellationToken: cancellation.Token).ConfigureAwait(false);
        } finally {
            Console.CancelKeyPress -= interrupt;
            _ = interrupted.TrySetResult(false);
            await forwarding.ConfigureAwait(false);
        }

        async Task ForwardedAsync() {
            try {
                await (await interrupted.Task.ConfigureAwait(false) ? cancellation.CancelAsync() : Task.CompletedTask).ConfigureAwait(false);
            } catch (AggregateException error) {
                Console.Error.WriteLine(error);
            }
        }
    }
}
