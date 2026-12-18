using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics.Tracing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CaseReading {
    internal static bool Measured(Measurement measurement) => measurement is { IterationMode: IterationMode.Workload, IterationStage: IterationStage.Actual };

    public string? Benchmark { get; init; }

    public ImmutableSortedDictionary<string, double> Totals { get; init; } = ImmutableSortedDictionary.Create<string, double>(StringComparer.Ordinal);

    public ImmutableSortedDictionary<string, ImmutableArray<double>> Series { get; init; } =
        ImmutableSortedDictionary.Create<string, ImmutableArray<double>>(StringComparer.Ordinal);

    public ImmutableSortedDictionary<string, double> Host { get; init; } = ImmutableSortedDictionary.Create<string, double>(StringComparer.Ordinal);

    public CaseReading Total(string metric, double value) => this with { Totals = Totals.SetItem(metric, value) };

    public CaseReading Sampled(string series, Seq<double> samples) => this with { Series = Series.SetItem(series, [.. samples]) };

    public CaseReading Placed(string fact, double value) => this with { Host = Host.SetItem(fact, value) };

    public string Encode() => JsonSerializer.Serialize(this, ReadingJson.Default.CaseReading);
}

internal sealed record SampleEntry(
    ImmutableSortedDictionary<string, ImmutableArray<double>> Series,
    ImmutableSortedDictionary<string, double> Host,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Error);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(bool))]
[JsonSerializable(typeof(CaseReading))]
[JsonSerializable(typeof(ImmutableSortedDictionary<string, SampleEntry>), TypeInfoPropertyName = "SampleFile")]
internal sealed partial class ReadingJson : JsonSerializerContext;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class CaseDiagnoser(string id) : IInProcessDiagnoser {
    private readonly ConcurrentDictionary<BenchmarkCase, CaseReading> _readings = [];

    public IEnumerable<string> Ids => [id];

    public virtual IEnumerable<IExporter> Exporters => field ??= [new IterationSampleExporter(id, benchmarkCase => Optional(_readings.GetValueOrDefault(benchmarkCase)))];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) => Optional(_readings.GetValueOrDefault(results.BenchmarkCase)).Map(Metrics).IfNone([]);

    public void DisplayResults(ILogger logger) { }

    public virtual IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => FullNameProvider.GetBenchmarkName(benchmark), StringComparer.Ordinal)
            .Where(static cases => cases.Skip(1).Any())
            .Select(cases => new BenchmarkDotNet.Validators.ValidationError(
                isCritical: true, $"{id} keys samples by full name, and {cases.Key} runs under {cases.Count()} jobs.", cases.First()))
            .ToAsyncEnumerable();

    public abstract InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase);

    public virtual void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults)
        => _ = _readings.AddOrUpdate(
            benchmarkCase,
            static (_, launch) => launch,
            static (_, held, launch) => new CaseReading {
                Totals = Joined(held.Totals, launch.Totals, double.Max),
                Series = Joined(held.Series, launch.Series, static (prior, next) => prior.AddRange(next)),
                Host = Joined(held.Host, launch.Host, double.Min),
            },
            JsonSerializer.Deserialize(serializedResults, ReadingJson.Default.CaseReading)
                ?? throw new InvalidDataException($"Diagnoser handler sent no reading: '{serializedResults}'."));

    private protected virtual IEnumerable<Metric> Metrics(CaseReading reading) => [];

    private static ImmutableSortedDictionary<string, T> Joined<T>(
        ImmutableSortedDictionary<string, T> held, ImmutableSortedDictionary<string, T> launch, Func<T, T, T> join)
        => launch.Aggregate(held, (joined, entry) => joined.SetItem(entry.Key, joined.TryGetValue(entry.Key, out T? prior) ? join(prior, entry.Value) : entry.Value));
}

file sealed class IterationSampleExporter(string source, Func<BenchmarkCase, Option<CaseReading>> reading) : IExporter {
    public string Name => $"{nameof(IterationSampleExporter)}-{source}";

    public async ValueTask ExportAsync(Summary summary, ILogger logger, CancellationToken cancellationToken) {
        ImmutableSortedDictionary<string, SampleEntry> samples = summary.Reports
            .SelectMany(report => reading(report.BenchmarkCase).Filter(static held => !held.Series.IsEmpty || !held.Host.IsEmpty).ToSeq()
                .Map(held => (Name: FullNameProvider.GetBenchmarkName(report.BenchmarkCase), Reading: held, Iterations: report.AllMeasurements.Count(CaseReading.Measured))))
            .ToImmutableSortedDictionary(static row => row.Name, row => {
                CaseReading held = row.Reading;
                string[] mismatches = [.. held.Series.Where(series => series.Value.Length != row.Iterations)
                    .Select(static series => string.Create(CultureInfo.InvariantCulture, $"{series.Key}={series.Value.Length}"))];
                return mismatches.Length is 0
                    ? new SampleEntry(held.Series, held.Host, Error: null)
                    : new SampleEntry(ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty, ImmutableSortedDictionary<string, double>.Empty,
                        string.Create(CultureInfo.InvariantCulture, $"{source} reported {string.Join(", ", mismatches)} samples for {row.Iterations} actual iterations"));
            }, StringComparer.Ordinal);

        await when(!samples.IsEmpty, IO.liftAsync(async () => {
            toSeq(samples).Iter(entry => Optional(entry.Value.Error).Iter(error => logger.WriteLineError($"{entry.Key}: {error}")));
            string path = Path.Combine(summary.ResultsDirectoryPath, $"{summary.Title}-samples-{source}.json");
            await using FileStream stream = File.Create(path);
            await JsonSerializer.SerializeAsync(stream, samples, ReadingJson.Default.SampleFile, cancellationToken).ConfigureAwait(false);
            logger.WriteLineInfo($"  {path}");
            return unit;
        })).As().RunAsync(cancellationToken).ConfigureAwait(false);
    }
}

internal sealed class EngineListener(Action<EventWrittenEventArgs> written) : EventListener {
    private volatile EngineEventSource? _engine;

    internal bool Available => _engine is not null;

    internal Unit Listen() => Optional(_engine).Iter(engine => EnableEvents(engine, EventLevel.Informational));

    internal Unit Mute() => Optional(_engine).Iter(DisableEvents);

    protected override void OnEventSourceCreated(EventSource eventSource) => _engine = eventSource as EngineEventSource ?? _engine;

    protected override void OnEventWritten(EventWrittenEventArgs eventData) => written(eventData);
}

internal sealed class IterationRecorder<TMark> : IDisposable {
    private readonly Func<Fin<TMark>> _mark;
    private readonly Func<Seq<(TMark Start, TMark Stop, long Operations)>, CancellationToken, ValueTask<CaseReading>> _closed;
    private readonly Func<CancellationToken, ValueTask> _opened;
    private readonly EngineListener _listener;

    private Fin<(Option<(TMark Mark, long Operations)> Open, Seq<(TMark Start, TMark Stop, long Operations)> Windows)> _iterations = (None, []);
    private CaseReading _reading = new();

    internal IterationRecorder(
        Func<Fin<TMark>> mark,
        Func<Seq<(TMark Start, TMark Stop, long Operations)>, CancellationToken, ValueTask<CaseReading>> closed,
        Func<CancellationToken, ValueTask>? opened = null) {
        (_mark, _closed, _opened) = (mark, closed, opened ?? (static _ => ValueTask.CompletedTask));
        _listener = new EngineListener(Record);
    }

    internal ValueTask HandleAsync(BenchmarkSignal signal, CancellationToken cancellationToken)
        => signal switch {
            BenchmarkSignal.BeforeActualRun => StartAsync(cancellationToken),
            BenchmarkSignal.AfterActualRun => StopAsync(cancellationToken),
            BenchmarkSignal.AfterEngine => CompleteAsync(),
            _ => ValueTask.CompletedTask,
        };

    internal string SerializeResults() => _reading.Encode();

    public void Dispose() => _listener.Dispose();

    private async ValueTask StartAsync(CancellationToken cancellationToken) {
        await _opened(cancellationToken).ConfigureAwait(false);
        _iterations = (None, []);
        _ = _listener.Available
            ? _listener.Listen()
            : throw new InvalidOperationException($"{EngineEventSource.SourceName} is unavailable. The runtime must enable diagnostics.");
    }

    private async ValueTask StopAsync(CancellationToken cancellationToken) {
        _ = _listener.Mute();
        _reading = await _closed(_iterations.ThrowIfFail() switch {
            { Open.IsSome: true } => throw new InvalidDataException("The actual stage ended with an unfinished iteration."),
            { Windows.IsEmpty: true } => throw new InvalidDataException("The actual stage emitted no iteration windows."),
            { Windows: var windows } => windows,
        }, cancellationToken).ConfigureAwait(false);
    }

    private ValueTask CompleteAsync() {
        Dispose();
        return ValueTask.CompletedTask;
    }

    private void Record(EventWrittenEventArgs eventData)
        => _iterations = (eventData.EventId, eventData.Payload) switch {
            (EngineEventSource.WorkloadActualStartEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.IsSome
                    ? Error.New("An iteration started before the preceding iteration stopped.")
                    : _mark().Map(mark => (Some((mark, operations)), held.Windows))),
            (EngineEventSource.WorkloadActualStopEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.Match(
                    Some: open => open.Operations == operations
                        ? _mark().Map(mark => (Option<(TMark, long)>.None, held.Windows.Add((open.Mark, mark, operations))))
                        : Error.New("The actual iteration started and stopped with different operation counts."),
                    None: static () => Error.New("An iteration stopped without a matching start."))),
            (EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, _) =>
                _iterations.IsFail ? _iterations : Error.New("An actual iteration event supplied no positive operation count."),
            _ => _iterations,
        };
}
