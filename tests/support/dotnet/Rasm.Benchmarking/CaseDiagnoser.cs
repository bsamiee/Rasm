using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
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

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public ImmutableArray<long> Operations { get; init; }

    public CaseReading Total(string metric, double value) => this with { Totals = Totals.SetItem(metric, value) };

    public CaseReading Sampled(string series, Seq<double> samples) => this with { Series = Series.SetItem(series, [.. samples]) };

    public CaseReading Placed(string fact, double value) => this with { Host = Host.SetItem(fact, value) };

    public string Encode() => JsonSerializer.Serialize(this, ReadingJson.Default.CaseReading);
}

internal sealed record SampleEntry(
    ImmutableSortedDictionary<string, ImmutableArray<double>> Series,
    ImmutableSortedDictionary<string, double> Host,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] ImmutableArray<int> Launches = default,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Error = null) {
    internal static SampleEntry Failed(string error)
        => new(ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty, ImmutableSortedDictionary<string, double>.Empty, Error: error);
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(bool))]
[JsonSerializable(typeof(CaseReading))]
[JsonSerializable(typeof(ImmutableSortedDictionary<string, SampleEntry>), TypeInfoPropertyName = "SampleFile")]
internal sealed partial class ReadingJson : JsonSerializerContext;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class CaseDiagnoser(string id) : IInProcessDiagnoser {
    private readonly ConcurrentDictionary<BenchmarkCase, (CaseReading Reading, IReadOnlyList<Measurement>? Measurements)> _readings = [];

    public IEnumerable<string> Ids => [id];

    public virtual IEnumerable<IExporter> Exporters => field ??= [new IterationSampleExporter(id, Samples)];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results)
        => _readings.TryGetValue(results.BenchmarkCase, out (CaseReading Reading, IReadOnlyList<Measurement>? Measurements) held)
            && held.Measurements is null && _readings.TryUpdate(results.BenchmarkCase, (held.Reading, results.Measurements), held)
            ? Metrics(held.Reading) : [];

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
        => _readings[benchmarkCase] = (
            JsonSerializer.Deserialize(serializedResults, ReadingJson.Default.CaseReading)
                ?? throw new InvalidDataException($"{id} sent no reading for {FullNameProvider.GetBenchmarkName(benchmarkCase)}."),
            null);

    private protected virtual IEnumerable<Metric> Metrics(CaseReading reading) => [];

    private Option<SampleEntry> Samples(BenchmarkReport report) {
        if (!_readings.TryGetValue(report.BenchmarkCase, out (CaseReading Reading, IReadOnlyList<Measurement>? Measurements) held) || held.Measurements is null
            || !ReferenceEquals(held.Measurements, report.ExecuteResults.LastOrDefault()?.Measurements))
            return GetHandlerData(report.BenchmarkCase).HandlerType is null
                ? None
                : SampleEntry.Failed($"{id} did not produce a reading for the final benchmark launch.");

        if (held.Reading.Series.IsEmpty && held.Reading.Host.IsEmpty)
            return None;

        ImmutableArray<int> launches = [.. report.ExecuteResults
            .Select(static launch => launch.Measurements.Count(CaseReading.Measured)).Where(static count => count > 0)];
        IEnumerable<Measurement> measured = held.Measurements.Where(CaseReading.Measured);
        int expected = measured.Count();
        string[] mismatches = [.. held.Reading.Series
            .Where(series => series.Value.Length != expected)
            .Select(static series => string.Create(CultureInfo.InvariantCulture, $"{series.Key}={series.Value.Length}"))];
        return (expected, mismatches.Length) switch {
            (0, _) => SampleEntry.Failed($"{id} produced a reading for a final launch with no actual workload iterations."),
            (_, _) when !held.Reading.Operations.IsDefault && !held.Reading.Operations.SequenceEqual(measured.Select(static row => row.Operations))
                => SampleEntry.Failed($"{id} recorded operation counts that differ from the final benchmark launch."),
            (_, 0) => new SampleEntry(held.Reading.Series, held.Reading.Host, launches.Length > 1 ? launches : default),
            _ => SampleEntry.Failed(string.Create(CultureInfo.InvariantCulture,
                $"{id} reported {string.Join(", ", mismatches)} samples for {expected} actual workload iterations in the final launch.")),
        };
    }
}

file sealed class IterationSampleExporter(string source, Func<BenchmarkReport, Option<SampleEntry>> samplesFor) : IExporter {
    public string Name => $"{nameof(IterationSampleExporter)}-{source}";

    public async ValueTask ExportAsync(Summary summary, ILogger logger, CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        ImmutableSortedDictionary<string, SampleEntry> samples = summary.Reports.Where(static report => report.Success)
            .SelectMany(report => samplesFor(report).ToSeq(), static (report, sample) => (Name: FullNameProvider.GetBenchmarkName(report.BenchmarkCase), Sample: sample))
            .ToImmutableSortedDictionary(static row => row.Name, static row => row.Sample, StringComparer.Ordinal);

        cancellationToken.ThrowIfCancellationRequested();
        string path = Path.Combine(summary.ResultsDirectoryPath, $"{summary.Title}-samples-{source}.json");
        if (samples.IsEmpty) {
            File.Delete(path);
            return;
        }

        string staging = Path.Combine(summary.ResultsDirectoryPath, $"{Guid.NewGuid():N}.tmp");
        try {
            await using (FileStream stream = new(staging, new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Options = FileOptions.Asynchronous }))
                await JsonSerializer.SerializeAsync(stream, samples, ReadingJson.Default.SampleFile, cancellationToken).ConfigureAwait(false);

            cancellationToken.ThrowIfCancellationRequested();
            File.Move(staging, path, overwrite: true);
        } finally {
            File.Delete(staging);
        }

        toSeq(samples).Iter(entry => Optional(entry.Value.Error).Iter(error => logger.WriteLineError($"{entry.Key}: {error}")));
        logger.WriteLineInfo($"  {path}");
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class IterationEngineFactory : IEngineFactory {
    public IEngine Create(EngineParameters engineParameters) => new IterationEngine(engineParameters, interactive: false);
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class InteractiveEngineFactory : IEngineFactory {
    public IEngine Create(EngineParameters engineParameters) => new IterationEngine(engineParameters, interactive: true);
}

file sealed class IterationEngine(EngineParameters parameters, bool interactive) : IEngine {
    private static readonly AsyncLocal<IterationEngine?> s_active = new();
    private readonly IEngine _engine = new EngineFactory().Create(parameters);
    private readonly bool _usesHostThread = BenchProfile.UsesHostThread(parameters.TargetJob);
    private readonly List<IDisposable> _recorders = [];

    internal static IterationEngine? Current => s_active.Value;

    internal void Track(IDisposable recorder) => _recorders.Add(recorder);

    public ValueTask<RunResults> RunAsync() => _usesHostThread ? ValueTask.FromResult(RunOnHostThread()) : RunCoreAsync();

    private RunResults RunOnHostThread() {
        using BenchmarkSynchronizationContext context = BenchmarkSynchronizationContext.CreateAndSetCurrent();
        return context.ExecuteUntilComplete(RunCoreAsync());
    }

    private async ValueTask<RunResults> RunCoreAsync() {
        using IDisposable? qos = interactive && OperatingSystem.IsMacOS() ? DarwinKernel.OverrideThreadQos() : null;
        IterationEngine? parent = s_active.Value;
        s_active.Value = this;
        try {
            return await _engine.RunAsync().ConfigureAwait(false);
        } finally {
            s_active.Value = parent;
            _recorders.ForEach(static recorder => recorder.Dispose());
            _recorders.Clear();
        }
    }
}

internal sealed class EngineListener(Action<EventWrittenEventArgs> written) : EventListener {
    private volatile EngineEventSource? _engine;

    internal void Listen() => EnableEvents(_engine ?? throw new InvalidOperationException(
        $"{EngineEventSource.SourceName} is unavailable. The runtime must enable diagnostics."), EventLevel.Informational);

    protected override void OnEventSourceCreated(EventSource eventSource) {
        if (eventSource is EngineEventSource engine)
            _engine = engine;
    }

    protected override void OnEventWritten(EventWrittenEventArgs eventData) => written(eventData);
}

internal interface IIterationRecorder : IDisposable {
    public ValueTask HandleAsync(BenchmarkSignal signal, CancellationToken cancellationToken);

    public string SerializeResults();
}

[EditorBrowsable(EditorBrowsableState.Never)]
public abstract class IterationHandler : IInProcessDiagnoserHandler, IDisposable {
    private IIterationRecorder? _recorder;

    private protected IterationHandler() { }

    private protected abstract IIterationRecorder? Open(string? serializedConfig);

    public void Initialize(string? serializedConfig) {
        _recorder?.Dispose();
        _recorder = Open(serializedConfig);
    }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => _recorder?.HandleAsync(signal, cancellationToken) ?? ValueTask.CompletedTask;

    public string SerializeResults() => _recorder?.SerializeResults() ?? new CaseReading().Encode();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            Interlocked.Exchange(ref _recorder, value: null)?.Dispose();
    }
}

internal sealed class IterationRecorder<TMark>(
    Func<Fin<TMark>> mark,
    Func<Seq<(TMark Start, TMark Stop, long Operations)>, CancellationToken, ValueTask<CaseReading>> closed,
    Func<CancellationToken, ValueTask>? opened = null
) : IIterationRecorder {
    private Fin<(Option<(TMark Mark, long Operations)> Open, Seq<(TMark Start, TMark Stop, long Operations)> Windows)> _iterations = (None, []);
    private (EngineListener Listener, CancellationTokenRegistration Cancellation)? _active;
    private CaseReading? _stopped;
    private (CaseReading Reading, CancellationToken Cancellation)? _completed;

    public ValueTask HandleAsync(BenchmarkSignal signal, CancellationToken cancellationToken)
        => signal switch {
            BenchmarkSignal.BeforeActualRun => StartAsync(cancellationToken),
            BenchmarkSignal.AfterActualRun => StopAsync(cancellationToken),
            BenchmarkSignal.AfterEngine => CompleteAsync(cancellationToken),
            _ => ValueTask.CompletedTask,
        };

    public string SerializeResults() {
        (CaseReading reading, CancellationToken cancellation) = _completed ?? throw new InvalidOperationException("The iteration recorder has no completed launch.");
        cancellation.ThrowIfCancellationRequested();
        return reading.Encode();
    }

    public void Dispose() {
        if (_active is not { } active)
            return;

        _active = null;
        active.Cancellation.Dispose();
        active.Listener.Dispose();
    }

    private async ValueTask StartAsync(CancellationToken cancellationToken) {
        if (_active is not null || _stopped is not null || _completed is not null)
            throw new InvalidOperationException("The iteration recorder received more than one actual workload start.");

        cancellationToken.ThrowIfCancellationRequested();
        if (opened is not null)
            await opened(cancellationToken).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();
        IterationEngine? owner = IterationEngine.Current;
        EngineListener listener = new(written => {
            if (ReferenceEquals(owner, IterationEngine.Current))
                Record(written);
        });
        try {
            listener.Listen();
            owner?.Track(this);
            _active = (listener, cancellationToken.Register(listener.Dispose));
        } catch {
            listener.Dispose();
            throw;
        }
    }

    private async ValueTask StopAsync(CancellationToken cancellationToken) {
        if (_active is null)
            throw new InvalidOperationException("The iteration recorder received an actual workload stop without an open stage.");

        Dispose();
        cancellationToken.ThrowIfCancellationRequested();
        Seq<(TMark Start, TMark Stop, long Operations)> windows = _iterations.ThrowIfFail() switch {
            { Open.IsSome: true } => throw new InvalidDataException("The actual stage ended with an unfinished iteration."),
            { Windows.IsEmpty: true } => throw new InvalidDataException("The actual stage emitted no iteration windows."),
            { Windows: var recorded } => recorded,
        };
        CaseReading reading = await closed(windows, cancellationToken).ConfigureAwait(false);
        _stopped = reading.Series.IsEmpty && reading.Host.IsEmpty
            ? reading
            : reading with { Operations = [.. windows.Map(static window => window.Operations)] };
    }

    private ValueTask CompleteAsync(CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        _completed = (_stopped ?? throw new InvalidOperationException("The iteration recorder did not finish the actual workload."), cancellationToken);
        _stopped = null;
        return ValueTask.CompletedTask;
    }

    private void Record(EventWrittenEventArgs eventData)
        => _iterations = (eventData.EventId, eventData.Payload) switch {
            (EngineEventSource.WorkloadActualStartEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.IsSome
                    ? Error.New("An iteration started before the preceding iteration stopped.")
                    : mark().Map(start => (Some((start, operations)), held.Windows))),
            (EngineEventSource.WorkloadActualStopEventId, [long operations]) when operations > 0L =>
                _iterations.Bind(held => held.Open.Match(
                    Some: open => open.Operations == operations
                        ? mark().Map(stop => (Option<(TMark, long)>.None, held.Windows.Add((open.Mark, stop, operations))))
                        : Error.New("The actual iteration started and stopped with different operation counts."),
                    None: static () => Error.New("An iteration stopped without a matching start."))),
            (EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId, _) =>
                _iterations.IsFail ? _iterations : Error.New("An actual iteration event supplied no positive operation count."),
            _ => _iterations,
        };
}
