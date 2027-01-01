using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Diagnostics.Benchmarks;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum SpanSampling {
    Unlistened = 0,
    PropagationOnly = 1,
    Recorded = 2,
}

public readonly record struct TraceWorkload(SpanSampling Sampling, int RejectedSheets) {
    public override string ToString() => RejectedSheets is 0 ? Sampling.ToString() : string.Create(CultureInfo.InvariantCulture, $"{Sampling}-{RejectedSheets}");
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("ErrorDiagnostics")]
public class ErrorDiagnosticsBenchmarks : IDisposable {
    public static IEnumerable<TraceWorkload> Workloads
        => [
            new(SpanSampling.Unlistened, 0),
            new(SpanSampling.PropagationOnly, 32),
            new(SpanSampling.Recorded, 512),
        ];

    private ActivitySource? _source;
    private ActivityListener? _listener;
    private Activity? _stopped;
    private IO<int> _edit = IO.pure(0);
    private string _expectedStatus = "";

    [ParamsSource(nameof(Workloads))]
    public TraceWorkload Workload { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            ActivitySource source = new(nameof(ErrorDiagnosticsBenchmarks));
            _source = source;
            _listener = Workload.Sampling switch {
                SpanSampling.Unlistened => null,
                SpanSampling.PropagationOnly or SpanSampling.Recorded => new ActivityListener {
                    ShouldListenTo = candidate => ReferenceEquals(candidate, source),
                    Sample = Workload.Sampling is SpanSampling.Recorded
                        ? static (ref _) => ActivitySamplingResult.AllDataAndRecorded
                        : static (ref _) => ActivitySamplingResult.PropagationData,
                    ActivityStopped = activity => _stopped = activity,
                },
            };
            Optional(_listener).Iter(ActivitySource.AddActivityListener);
            Random random = new(0);
            ImmutableArray<string> messages = [.. Enumerable.Range(1, Workload.RejectedSheets).Select(sheet =>
                string.Create(CultureInfo.InvariantCulture, $"Sheet L{random.Next(1, 32):D2}-{sheet:D3} has an unresolved detail view"))];
            _expectedStatus = string.Join(Environment.NewLine, messages);
            _edit = messages switch {
                [] => IO.pure(1),
                _ => IO.fail<int>(Error.Many(toSeq(messages.Select(static message => Error.New(message))))),
            };
            VerifySpan();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<int> Span() => DigestValidator.Required(_source).Span(nameof(Span), _edit).RunSafe();

    private void VerifySpan() {
        Activity? parent = Activity.Current;
        Activity? prior = _stopped;
        Fin<int> outcome = Span();
        DigestValidator.Require(nameof(Span), ReferenceEquals(parent, Activity.Current) && outcome.Match(
            Succ: edits => Workload.RejectedSheets is 0 && edits is 1,
            Fail: error => Workload.RejectedSheets > 0 && string.Equals(_expectedStatus, error.Messages(), StringComparison.Ordinal)));
        DigestValidator.Require(nameof(Workload), _stopped is null or { IsStopped: true, OperationName: nameof(Span) });
        DigestValidator.Require(nameof(Workload), (Workload.Sampling, _stopped) switch {
            (SpanSampling.Unlistened, null) => !DigestValidator.Required(_source).HasListeners(),
            (_, var span) when ReferenceEquals(span, prior) => false,
            (SpanSampling.PropagationOnly, { IsAllDataRequested: false, Status: ActivityStatusCode.Unset }) => true,
            (SpanSampling.Recorded, { Recorded: true, Status: ActivityStatusCode.Error, StatusDescription: var status })
                => string.Equals(_expectedStatus, status, StringComparison.Ordinal),
            _ => false,
        });
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            VerifySpan();
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using ActivitySource? source = disposing ? Interlocked.Exchange(ref _source, value: null) : null;
        using ActivityListener? listener = disposing ? Interlocked.Exchange(ref _listener, value: null) : null;
    }
}
