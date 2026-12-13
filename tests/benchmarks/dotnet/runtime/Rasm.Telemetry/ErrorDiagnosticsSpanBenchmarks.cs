using System.Diagnostics;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SpanRegime {
    Unlistened = 0,
    Recorded = 1,
}

public enum SpanOutcome {
    Success = 0,
    Failure = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("ErrorDiagnostics")]
public class ErrorDiagnosticsSpanBenchmarks {
    private ActivitySource? _source;
    private ActivityListener? _listener;
    private Activity? _stopped;
    private IO<int> _effect = IO.pure(0);
    private ulong _expected;

    [ParamsAllValues]
    public SpanRegime Regime { get; init; }

    [ParamsAllValues]
    public SpanOutcome Outcome { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            _source = new ActivitySource(nameof(ErrorDiagnosticsSpanBenchmarks));
            _listener = Regime switch {
                SpanRegime.Unlistened => null,
                SpanRegime.Recorded => new ActivityListener {
                    ShouldListenTo = candidate => ReferenceEquals(candidate, _source),
                    Sample = static (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
                    ActivityStopped = activity => _stopped = activity,
                },
            };
            Optional(_listener).Iter(ActivitySource.AddActivityListener);
            _effect = Outcome switch {
                SpanOutcome.Success => IO.pure(1),
                SpanOutcome.Failure => IO.fail<int>(Fault.Of(TelemetryFixtures.Reason, "frame 12")),
            };
            _expected = Digest();
            _stopped = null;
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public Fin<int> Span() => ProceduralFixtures.Required(_source).Span("frame.encode", _effect).RunSafe();

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.Require(Label, ObservedSpan);
            DigestValidator.RequireEqual(Label, _expected, Digest());
        } finally {
            Release();
        }
    }

    private string Label => $"ErrorDiagnostics.Span {Regime} {Outcome}";

    private bool ObservedSpan => (Regime, Outcome, _stopped?.Status) is
        (SpanRegime.Unlistened, _, null) or
        (SpanRegime.Recorded, SpanOutcome.Success, ActivityStatusCode.Unset) or
        (SpanRegime.Recorded, SpanOutcome.Failure, ActivityStatusCode.Error);

    private ulong Digest() {
        Fin<int> outcome = Span();
        DigestValidator.Require(Label, ObservedSpan && (Outcome, outcome) is (SpanOutcome.Success, Fin<int>.Succ { Value: 1 }) or (SpanOutcome.Failure, Fin<int>.Fail));
        return TelemetryFixtures.Digest(Label, string.Create(CultureInfo.InvariantCulture, $"{outcome} {_stopped?.StatusDescription} {_stopped?.GetTagItem("error.type")}"));
    }

    private void Release() {
        using ActivitySource? source = _source;
        _listener?.Dispose();
    }
}
