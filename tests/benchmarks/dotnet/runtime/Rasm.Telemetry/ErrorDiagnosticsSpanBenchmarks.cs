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
    private Option<ActivityListener> _listener;
    private Activity? _stopped;
    private IO<int> _effect = IO.pure(0);
    private ulong _expected;

    [ParamsAllValues]
    public SpanRegime Regime { get; init; }

    [ParamsAllValues]
    public SpanOutcome Outcome { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ActivitySource source = new(nameof(ErrorDiagnosticsSpanBenchmarks));
        _listener = Regime switch {
            SpanRegime.Unlistened => None,
            SpanRegime.Recorded => Some(new ActivityListener {
                ShouldListenTo = candidate => ReferenceEquals(candidate, source),
                Sample = static (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
                ActivityStopped = activity => _stopped = activity,
            }),
        };
        _listener.Iter(ActivitySource.AddActivityListener);
        (_source, _effect) = (source, Outcome switch {
            SpanOutcome.Success => IO.pure(1),
            SpanOutcome.Failure => IO.fail<int>(Fault.Of(TelemetryFixtures.Reason, "frame 12")),
        });
        _expected = Digest();
    }

    [Benchmark]
    public Fin<int> Span() => ProceduralFixtures.Required(_source).Span("frame.encode", _effect).RunSafe();

    [GlobalCleanup]
    public void Verify() {
        DigestValidator.RequireEqual(Label, _expected, Digest());
        _listener.Iter(static listener => listener.Dispose());
        ProceduralFixtures.Required(_source).Dispose();
    }

    private string Label => $"ErrorDiagnostics.Span {Regime} {Outcome}";

    private ulong Digest() {
        Fin<int> outcome = Span();
        DigestValidator.Require(Label, (Regime, Outcome, _stopped?.Status) is (SpanRegime.Unlistened, _, null) or (SpanRegime.Recorded, SpanOutcome.Success, ActivityStatusCode.Unset) or (SpanRegime.Recorded, SpanOutcome.Failure, ActivityStatusCode.Error));
        return TelemetryFixtures.Digest(Label, string.Create(CultureInfo.InvariantCulture, $"{outcome} {_stopped?.StatusDescription} {_stopped?.GetTagItem("error.type")}"));
    }
}
