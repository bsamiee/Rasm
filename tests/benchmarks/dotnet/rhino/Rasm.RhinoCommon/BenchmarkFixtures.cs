using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Benchmarks;

// --- [FIXTURES] ------------------------------------------------------------------------

public abstract class OperationBenchmark<T> : RhinoBenchmark {
    private (IO<T>? Work, IO<Unit>? Verify) _prepared;

    private protected void PrepareWork(IO<(IO<T> Work, IO<Unit> Verify)> setup)
        => _prepared = Open(setup);

    private protected void PrepareWork(IO<T> work, Action<T> validate, CancellationToken cancellationToken) {
        validate(Run(work, cancellationToken));
        _prepared = (work, work.Bind(value => IO.lift(() => validate(value))));
    }

    private protected void PrepareWork(IO<T> work, string operation, Func<T, ulong> digest, CancellationToken cancellationToken) {
        ulong expected = digest(Run(work, cancellationToken));
        _prepared = (work, work.Bind(value => IO.lift(() => DigestValidator.RequireEqual(operation, expected, digest(value)))));
    }

    private protected T Measure() => Run(DigestValidator.Required(_prepared.Work));

    [GlobalCleanup]
    public void Verify() => CloseSession(_prepared.Verify);
}

public abstract class GeometryBenchmark<T> : RhinoBenchmark where T : class, IDisposable {
    private T? _result;

    private protected IO<T>? Work { get; set; }

    private protected void PrepareWork(IO<IO<T>> setup, Action<T>? capture = null)
        => Work = Open(setup, (work, cancellation) => {
            using T probe = Run(work, cancellation);
            (capture ?? Validate)(probe);
        });

    private protected T Measure() => _result = Run(DigestValidator.Required(Work));
    private protected T Measure(CancellationToken cancellationToken) => _result = Run(DigestValidator.Required(Work), cancellationToken);

    private protected abstract void Validate(T result);

    [IterationCleanup]
    public void Verify() {
        using T measured = DigestValidator.Required(Interlocked.Exchange(ref _result, value: null));
        Validate(measured);
    }

    [GlobalCleanup]
    public void Release() {
        try {
            Interlocked.Exchange(ref _result, value: null)?.Dispose();
        } finally {
            CloseSession();
        }
    }
}
