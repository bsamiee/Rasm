using System.Runtime.InteropServices;
using BenchmarkDotNet.Filters;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

public static class RhinoBenchHost {
    internal sealed class Scope(CancellationToken cancellationToken) {
        private readonly EnvIO _environment = EnvIO.New(token: cancellationToken);

        internal CancellationToken Token => _environment.Token;

        internal T Run<T>(IO<T> work) => Session.Run(IO.liftVAsync(() => RanAsync(work))).ThrowIfFail();

        internal IO<T> Within<T>(IO<T> work) => work.Scoped(Some(_environment));

        internal IO<Unit> Released => IO.lift(_environment.DisposeResources).OnMainThread.Ensuring(IO.lift(_environment.DisposeNonResources));

        private async ValueTask<T> RanAsync<T>(IO<T> work) {
            using EnvIO environment = EnvIO.New(token: Token, source: _environment.Source);
            return await work.RunAsync(environment).ConfigureAwait(false);
        }
    }

    public static T Run<T>(IO<T> effect, CancellationToken cancellationToken)
        => Session.Run(cancellationToken.CanBeCanceled ? IO.liftVAsync(() => effect.RunAsync(cancellationToken)) : effect).ThrowIfFail();

    public static IO<Unit> Native => RhinoProcess.Native.OnMainThread;

    internal static (T Value, Scope Scope) OpenSession<T>(IO<T> setup, Action<T, CancellationToken>? validate = null, CancellationToken cancellationToken = default) {
        Scope scope = new(cancellationToken);
        try {
            T value = Session.Run(scope.Within(setup.OnMainThread)).ThrowIfFail();
            scope.Token.ThrowIfCancellationRequested();
            validate?.Invoke(value, scope.Token);
            scope.Token.ThrowIfCancellationRequested();
            return (value, scope);
        } catch (Exception setupFailure) {
            try {
                _ = Session.Run(scope.Released).ThrowIfFail();
            } catch (Exception releaseFailure) {
                throw new AggregateException(setupFailure, releaseFailure);
            }

            throw;
        }
    }

    internal static void CloseSession(ref Scope? scope, IO<Unit>? verify = null)
        => Optional(Interlocked.Exchange(ref scope, value: null)).Iter(held => Session.Run(
            verify is { } check && !held.Token.IsCancellationRequested ? held.Within(check).Ensuring(held.Released) : held.Released).ThrowIfFail());

    internal static IO<RhinoDoc> HeadlessDocument
        => Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Headless), RhinoProcess.Closed).OnMainThread;
}

internal static partial class RhinoProcess {
    internal const string HostKind = "benchmark";

    private static partial Task<int> RunAsync(string[] args, string launchDirectory)
        => BenchmarkEntry.RunConsoleAsync(typeof(RhinoBenchHost).Assembly, args, BenchHost.Rhino, launchDirectory,
            new SimpleFilter(static benchmark =>
                (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))),
            static work => Boot.Bind(_ => Finished(work, "after benchmarks", Console.Error.WriteLine)));
}
