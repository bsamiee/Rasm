using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.Filters;
using BenchmarkDotNet.Validators;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoBenchHost {
    internal sealed class Scope(CancellationToken cancellationToken) {
        private readonly EnvIO _environment = EnvIO.New(token: cancellationToken);

        internal CancellationToken Token => _environment.Token;

        internal T Run<T>(IO<T> work) => Session.Run(IO.liftVAsync(() => RanAsync(work))).ThrowIfFail();

        internal IO<T> Within<T>(IO<T> work) => work.Scoped(Some(_environment));

        internal IO<Unit> Released => IO.lift(_environment.DisposeResources).OnMainThread.Ensuring(IO.lift(_environment.DisposeNonResources));

        private async ValueTask<T> RanAsync<T>(IO<T> work) {
            using EnvIO environment = _environment.LocalResources;
            return await work.RunAsync(environment).ConfigureAwait(false);
        }
    }

    public static T Run<T>(IO<T> effect, CancellationToken cancellationToken)
        => Session.Run(cancellationToken.CanBeCanceled ? IO.liftVAsync(() => effect.RunAsync(cancellationToken)) : effect).ThrowIfFail();

    public static IO<Unit> Native => RhinoProcess.Native.OnMainThread;

    internal static (T Value, Scope Scope) OpenSession<T>(IO<T> setup, Action<T, CancellationToken>? validate = null, CancellationToken cancellationToken = default) {
        Scope scope = new(cancellationToken);
        return Session.Run(scope.Within(setup.OnMainThread)).Bind(value => Try.lift(() => {
            validate?.Invoke(value, scope.Token);
            return (value, scope);
        }).Run()).MapFail(failure => Session.Run(scope.Released).Match(Succ: _ => failure, Fail: release => failure + release)).ThrowIfFail();
    }

    internal static void CloseSession(ref Scope? scope, IO<Unit>? verify = null)
        => Optional(Interlocked.Exchange(ref scope, value: null)).Iter(held => Session.Run(
            verify is { } check && !held.Token.IsCancellationRequested ? held.Within(check).Ensuring(held.Released) : held.Released).ThrowIfFail());

    internal static IO<RhinoDoc> HeadlessDocument
        => Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Headless), RhinoProcess.Closed).OnMainThread;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    private static async partial Task<int> RunAsync(string[] args) {
        try {
            return BenchmarkEntry.Run(typeof(RhinoBenchHost).Assembly, args, new BenchHost.Rhino(), ManualConfig.CreateEmpty()
                .AddValidator(new LicenseValidator())
                .AddFilter(new SimpleFilter(static benchmark =>
                    (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                    (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS")))));
        } finally {
            _ = await Finished("after benchmarks", Console.Error.WriteLine).RunAsync(CancellationToken.None).ConfigureAwait(false);
        }
    }

    private sealed class LicenseValidator : IValidator {
        public bool TreatsWarningsAsErrors => true;

        public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters) => LicensedAsync(CancellationToken.None);

        private static async IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> LicensedAsync([EnumeratorCancellation] CancellationToken cancellationToken) {
            _ = await BootAsync(cancellationToken).ConfigureAwait(false);
            yield break;
        }
    }
}
