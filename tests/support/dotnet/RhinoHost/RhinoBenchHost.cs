using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.Filters;
using BenchmarkDotNet.Validators;
using Rasm.Benchmarking;
using Rasm.Traversals;
using Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

public abstract class RhinoBenchmark {
    private EnvIO? _scope;

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    private protected bool IsActive => _scope is { Token.IsCancellationRequested: false };

    private protected static IO<RhinoDoc> HeadlessDocument
        => Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Headless), RhinoProcess.Closed).OnMainThread;

    internal static T Run<T>(IO<T> effect, CancellationToken cancellationToken)
        => Session.Run(cancellationToken.CanBeCanceled ? IO.liftVAsync(() => effect.RunAsync(cancellationToken)) : effect).ThrowIfFail();

    private protected T Open<T>(IO<T> setup, Action<T, CancellationToken>? validate = null) {
        EnvIO scope = EnvIO.New(token: Cancellation);
        T opened = Session.Run(setup.OnMainThread.Scoped(Some(scope))).Bind(value => Try.lift(() => {
            validate?.Invoke(value, scope.Token);
            return value;
        }).Run()).MapFail(failure => Session.Run(Released(scope)).Match(Succ: _ => failure, Fail: release => failure + release)).ThrowIfFail();
        _scope = scope;
        return opened;
    }

    private protected T RunScoped<T>(IO<T> work) {
        EnvIO scope = DigestValidator.Required(_scope);
        return Session.Run(IO.liftVAsync(RanAsync)).ThrowIfFail();

        async ValueTask<T> RanAsync() {
            using EnvIO environment = scope.LocalResources;
            return await work.RunAsync(environment).ConfigureAwait(false);
        }
    }

    private protected void CloseSession(IO<Unit>? verify = null)
        => Optional(Interlocked.Exchange(ref _scope, value: null)).Iter(held => Session.Run(
            verify is { } check && !held.Token.IsCancellationRequested ? check.Scoped(Some(held)).Ensuring(Released(held)) : Released(held)).ThrowIfFail());

    private static IO<Unit> Released(EnvIO scope)
        => IO.lift(scope.DisposeResources).OnMainThread.Ensuring(IO.lift(scope.DisposeNonResources));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    private sealed class LicenseValidator : IValidator {
        public bool TreatsWarningsAsErrors => true;

        public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) => LicensedAsync(CancellationToken.None);

        private static async IAsyncEnumerable<ValidationError> LicensedAsync([EnumeratorCancellation] CancellationToken cancellationToken) {
            _ = await BootAsync(cancellationToken).ConfigureAwait(false);
            yield break;
        }
    }

    private static async partial Task<int> RunAsync(string[] args) {
        try {
            return new BenchHost.Rhino().Run(typeof(RhinoProcess).Assembly, args, ManualConfig.CreateEmpty()
                .AddValidator(new LicenseValidator())
                .AddFilter(new SimpleFilter(static benchmark =>
                    (RhinoPlatform.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
                    (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS")))));
        } finally {
            _ = await Finished("after benchmarks", Console.Error.WriteLine).RunAsync(CancellationToken.None).ConfigureAwait(false);
        }
    }
}
