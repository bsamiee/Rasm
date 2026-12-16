using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SpanSampling {
    Unlistened = 0,
    PropagationOnly = 1,
    Recorded = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct SpanCase(SpanSampling Sampling, int RejectedSheets) {
    public override string ToString() => RejectedSheets is 0 ? Sampling.ToString() : string.Create(CultureInfo.InvariantCulture, $"{Sampling}-{RejectedSheets}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("ErrorDiagnostics")]
public class ErrorDiagnosticsBenchmarks : IDisposable {
    private ActivitySource? _source;
    private ActivityListener? _listener;
    private Activity? _stopped;
    private IO<int> _edit = IO.pure(0);
    private string _expectedStatus = string.Empty;

    [ParamsSource(nameof(Cases))]
    public SpanCase Case { get; init; }

    public static IEnumerable<SpanCase> Cases
        => [
            new(SpanSampling.Unlistened, 0),
            new(SpanSampling.PropagationOnly, 0),
            new(SpanSampling.Recorded, 0),
            new(SpanSampling.Recorded, 1),
            new(SpanSampling.Recorded, 32),
            new(SpanSampling.Recorded, 512),
        ];

    [GlobalSetup]
    public void Prepare() {
        try {
            ActivitySource source = new(nameof(ErrorDiagnosticsBenchmarks));
            _source = source;
            _listener = Case.Sampling switch {
                SpanSampling.Unlistened => null,
                SpanSampling.PropagationOnly or SpanSampling.Recorded => new ActivityListener {
                    ShouldListenTo = candidate => ReferenceEquals(candidate, source),
                    Sample = Case.Sampling is SpanSampling.Recorded
                        ? static (ref _) => ActivitySamplingResult.AllDataAndRecorded
                        : static (ref _) => ActivitySamplingResult.PropagationData,
                    ActivityStopped = activity => _stopped = activity,
                },
            };
            Optional(_listener).Iter(ActivitySource.AddActivityListener);
            ImmutableArray<string> messages = new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate(Case.RejectedSheets, static (rng, index) => {
                (int storey, DeterministicLcg next) = rng.NextInt(1, 32);
                return (string.Create(CultureInfo.InvariantCulture, $"Sheet L{storey:D2}-{index + 1:D3} has an unresolved detail view"), next);
            }).Items;
            _expectedStatus = string.Join(Environment.NewLine, messages);
            _edit = messages switch {
                [] => IO.pure(1),
                [var message] => IO.fail<int>(Error.New(message)),
                _ => IO.fail<int>(Error.Many(toSeq(messages.Select(static message => Error.New(message))))),
            };
            Fin<int> outcome = TraceDocumentEdit();
            DigestValidator.Require(nameof(TraceDocumentEdit), Matched(outcome) && Observed);
            _stopped = null;
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<int> TraceDocumentEdit() => DigestValidator.Required(_source).Span(nameof(TraceDocumentEdit), _edit).RunSafe();

    [GlobalCleanup]
    public void Verify() {
        try {
            _stopped = null;
            Fin<int> outcome = TraceDocumentEdit();
            DigestValidator.Require(nameof(TraceDocumentEdit), Matched(outcome) && Observed);
        } finally {
            Dispose();
        }
    }

    private bool Matched(Fin<int> outcome)
        => outcome.Match(
            Succ: edits => Case.RejectedSheets is 0 && edits == 1,
            Fail: error => Case.RejectedSheets > 0 && string.Equals(_expectedStatus, error.Messages(), StringComparison.Ordinal));

    private bool Observed
        => (Case, _stopped) switch {
            ( { Sampling: SpanSampling.Unlistened }, null) => true,
            ( { Sampling: SpanSampling.PropagationOnly }, { IsAllDataRequested: false, Status: ActivityStatusCode.Unset }) => true,
            ( { Sampling: SpanSampling.Recorded, RejectedSheets: 0 }, { Recorded: true, Status: ActivityStatusCode.Unset }) => true,
            ( { Sampling: SpanSampling.Recorded, RejectedSheets: > 0 }, { Recorded: true, Status: ActivityStatusCode.Error, StatusDescription: var status })
                => string.Equals(_expectedStatus, status, StringComparison.Ordinal),
            _ => false,
        };

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using ActivitySource? source = disposing ? Interlocked.Exchange(ref _source, value: null) : null;
        using ActivityListener? listener = disposing ? Interlocked.Exchange(ref _listener, value: null) : null;
    }
}
