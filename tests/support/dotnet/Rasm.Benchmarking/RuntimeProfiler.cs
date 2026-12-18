using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.Tracing;
using System.Globalization;
using System.Runtime;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Environments;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Extensions;
using BenchmarkDotNet.Helpers;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;
using Microsoft.Diagnostics.NETCore.Client;
using Microsoft.Diagnostics.Symbols;
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Etlx;
using Microsoft.Diagnostics.Tracing.EventPipe;
using Microsoft.Diagnostics.Tracing.Parsers;
using Microsoft.Diagnostics.Tracing.Parsers.Clr;
using Microsoft.Diagnostics.Tracing.Stacks;
using Microsoft.Diagnostics.Tracing.Stacks.Formats;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RuntimeCollector() : CaseDiagnoser("RuntimeDiagnoser") {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(RuntimeHandler), serializedConfig: null);
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class RuntimeHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly IterationRecorder<(TimeSpan Paused, TimeSpan Compiling, long Compilations)> _recorder = new(
        static () => (GC.GetTotalPauseDuration(), JitInfo.GetCompilationTime(), JitInfo.GetCompiledMethodCount()),
        static (windows, _) => ValueTask.FromResult(new CaseReading()
            .Sampled("gc_pause_ns", windows.Map(static window => (window.Stop.Paused - window.Start.Paused).TotalNanoseconds / window.Operations))
            .Sampled("jit_ns", windows.Map(static window => (window.Stop.Compiling - window.Start.Compiling).TotalNanoseconds / window.Operations))
            .Sampled("jit_methods", windows.Map(static window => (double)(window.Stop.Compilations - window.Start.Compilations) / window.Operations))));

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();
}

internal sealed class RuntimeProfiler(EventPipeProfile profile) : IDiagnoser, IAsyncDisposable {
    private Capture? _capture;

    public IEnumerable<string> Ids => [nameof(RuntimeProfiler)];

    public IEnumerable<IExporter> Exporters => [];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.ExtraRun;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .Where(static benchmark => benchmark.GetRuntime() is not CoreRuntime { Version.Major: >= 10 })
            .Select(static benchmark => new BenchmarkDotNet.Validators.ValidationError(
                isCritical: true, "Randomized EventPipe allocation sampling requires .NET 10 or later on CoreCLR.", benchmark))
            .ToAsyncEnumerable();

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) {
        ValueTask handled = signal switch {
            HostSignal.BeforeAnythingElse => StartAsync(parameters, cancellationToken),
            HostSignal.AfterAll => For(parameters.BenchmarkCase).FinishAsync(cancellationToken),
            HostSignal.AfterProcessExit when _capture is { Complete: false } capture && capture.BelongsTo(parameters) =>
                DisposeAsync(),
            _ => ValueTask.CompletedTask,
        };
        return BenchProfile.UsesHostThread(parameters.BenchmarkCase.Job) ? AwaitOnRunnerThread(handled) : handled;

        static ValueTask AwaitOnRunnerThread(ValueTask operation) {
            AwaitHelper.GetResult(operation);
            return ValueTask.CompletedTask;
        }
    }

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) {
        (string trace, double count) = For(results.BenchmarkCase).Publish(results, profile is EventPipeProfile.CpuSampling);
        results.BenchmarkCase.Config.GetCompositeLogger().WriteLineInfo($"  {trace}");
        return [new Metric(AllocationCount.Descriptor, count)];
    }

    public void DisplayResults(ILogger logger) { }

    public ValueTask DisposeAsync() => Interlocked.Exchange(ref _capture, null)?.DisposeAsync() ?? ValueTask.CompletedTask;

    private Capture For(BenchmarkCase benchmarkCase)
        => _capture is { } capture && ReferenceEquals(capture.BenchmarkCase, benchmarkCase)
            ? capture
            : throw new InvalidOperationException($"No EventPipe session belongs to {FullNameProvider.GetBenchmarkName(benchmarkCase)}.");

    private async ValueTask StartAsync(DiagnoserActionParameters parameters, CancellationToken cancellationToken) {
        await DisposeAsync().ConfigureAwait(false);
        ClrTraceEventParser.Keywords runtimeKeywords = ClrTraceEventParser.Keywords.AllocationSampling | ClrTraceEventParser.Keywords.Jit
            | ClrTraceEventParser.Keywords.GC | ClrTraceEventParser.Keywords.Loader | ClrTraceEventParser.Keywords.Type;
        EventPipeProvider[] runtime = [
            new(EngineEventSource.SourceName, EventLevel.Informational, long.MaxValue),
            new(ClrTraceEventParser.ProviderName, EventLevel.Verbose, (long)(runtimeKeywords
                | (profile is EventPipeProfile.CpuSampling ? ClrTraceEventParser.Keywords.Default : ClrTraceEventParser.Keywords.None))),
        ];
        _capture = await Capture.StartAsync(parameters, profile is EventPipeProfile.CpuSampling
            ? [.. runtime, new EventPipeProvider(SampleProfilerTraceEventParser.ProviderName, EventLevel.Informational)]
            : runtime, cancellationToken).ConfigureAwait(false);
    }

    private sealed class Capture(
        BenchmarkCase benchmarkCase, int benchmarkId, int processId, string directory, string staging, string trace,
        EventPipeSession session, CancellationToken cancellationToken
    ) : IAsyncDisposable {
        private static readonly TimeSpan s_ipcTimeout = TimeSpan.FromSeconds(30);

        private readonly Task _drain = CopyAsync(session.EventStream, trace, cancellationToken);

        internal BenchmarkCase BenchmarkCase => benchmarkCase;

        internal bool Complete { get; private set; }

        internal bool BelongsTo(DiagnoserActionParameters parameters)
            => ReferenceEquals(benchmarkCase, parameters.BenchmarkCase) && benchmarkId == parameters.BenchmarkId.Value;

        internal static async ValueTask<Capture> StartAsync(DiagnoserActionParameters parameters, EventPipeProvider[] providers, CancellationToken cancellationToken) {
            cancellationToken.ThrowIfCancellationRequested();
            int pid = parameters.ProcessId;
            int id = parameters.BenchmarkId.Value;
            string directory = Path.Combine(parameters.Config.ArtifactsPath, $"trace-{id}-{Guid.NewGuid():N}");
            string staging = Path.Combine(parameters.Config.ArtifactsPath, $".{Path.GetFileName(directory)}.tmp");
            string trace = Path.Combine(staging, Path.ChangeExtension(Path.GetFileName(directory), "nettrace"));
            using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            deadline.CancelAfter(s_ipcTimeout);
            Directory.CreateDirectory(staging);
            try {
                EventPipeSession session = await new DiagnosticsClient(pid).StartEventPipeSessionAsync(providers, requestRundown: true, token: deadline.Token)
                    .ConfigureAwait(false);
                return new Capture(parameters.BenchmarkCase, id, pid, directory, staging, trace, session, cancellationToken);
            } catch (Exception error) {
                DeleteStaging(staging);
                cancellationToken.ThrowIfCancellationRequested();
                _ = error is OperationCanceledException && deadline.IsCancellationRequested
                    ? throw new TimeoutException($"EventPipe did not start for process {pid} within {s_ipcTimeout}.", error)
                    : unit;
                throw;
            }
        }

        internal async ValueTask FinishAsync(CancellationToken token) {
            using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(s_ipcTimeout);
            try {
                await session.StopAsync(deadline.Token).ConfigureAwait(false);
                await _drain.WaitAsync(deadline.Token).ConfigureAwait(false);
                deadline.Token.ThrowIfCancellationRequested();
                Complete = true;
            } catch (OperationCanceledException error) when (deadline.IsCancellationRequested && !token.IsCancellationRequested) {
                throw new TimeoutException($"EventPipe did not finish for process {processId} within {s_ipcTimeout}.", error);
            } finally {
                session.Dispose();
                await _drain.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            }
        }

        internal (string Trace, double AllocationsPerOperation) Publish(DiagnoserResults results, bool sampleCpu) {
            cancellationToken.ThrowIfCancellationRequested();
            DigestValidator.Require("completed EventPipe session", Complete);
            (CaseReading reading, double count) = TraceReader.Read(trace, benchmarkId, processId, results, cancellationToken);
            WriteCpuProfile(sampleCpu);
            File.WriteAllText(Path.ChangeExtension(trace, "runtime.json"), reading.Encode());
            cancellationToken.ThrowIfCancellationRequested();
            Directory.Move(staging, directory);
            return (Path.Combine(directory, Path.GetFileName(trace)), count);
        }

        public async ValueTask DisposeAsync() {
            using CancellationTokenSource deadline = new(s_ipcTimeout);
            try {
                await session.StopAsync(deadline.Token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            } finally {
                session.Dispose();
                await _drain.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                DeleteStaging(staging);
            }
        }

        private static void DeleteStaging(string path) {
            try {
                Directory.Delete(path, recursive: true);
            } catch (DirectoryNotFoundException) when (!Path.Exists(path)) {
            }
        }

        private static async Task CopyAsync(Stream source, string path, CancellationToken token) {
            try {
                await using FileStream target = new(path, new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Options = FileOptions.Asynchronous });
                await source.CopyToAsync(target, token).ConfigureAwait(false);
            } catch {
                source.Dispose();
                throw;
            }
        }

        private void WriteCpuProfile(bool sampleCpu)
            => _ = Optional(sampleCpu ? trace : null).Iter(path => {
                cancellationToken.ThrowIfCancellationRequested();
                string etlx = Path.ChangeExtension(path, "etlx");
                try {
                    _ = TraceLog.CreateFromEventPipeDataFile(path, etlx);
                    cancellationToken.ThrowIfCancellationRequested();
                    using TraceLog log = new(etlx);
                    using SymbolReader symbols = new(TextWriter.Null);
                    MutableTraceEventStackSource stacks = new(log) { OnlyManagedCodeStacks = true };
                    new SampleProfilerThreadTimeComputer(log, symbols) { IncludeEventSourceEvents = false }.GenerateThreadTimeStacks(stacks);
                    cancellationToken.ThrowIfCancellationRequested();
                    SpeedScopeStackSourceWriter.WriteStackViewAsJson(stacks, Path.ChangeExtension(path, "speedscope.json"));
                } finally {
                    File.Delete(etlx);
                }
            });
    }

    internal sealed class AllocationCount : IMetricDescriptor {
        internal static AllocationCount Descriptor { get; } = new();

        public string Id => "alloc_count";
        public string DisplayName => Id;
        public string Legend => "Estimated managed object allocations per operation from randomized EventPipe samples";
        public string NumberFormat => "N3";
        public UnitType UnitType => UnitType.Dimensionless;
        public string Unit => "Count";
        public bool TheGreaterTheBetter => false;
        public int PriorityInCategory => 0;
        public bool GetIsAvailable(Metric metric) => true;
    }
}

file sealed class TraceReader(int benchmarkId, int processId) {
    private const double SamplingMeanBytes = 100d * 1_024d;
    private static readonly Guid s_engine = EventSource.GetGuid(typeof(EngineEventSource));

    private (string? Benchmark, Option<long> Open, Seq<long> Operations, bool Finished) _workload;
    private ImmutableDictionary<string, Allocation> _allocations = ImmutableDictionary.Create<string, Allocation>(StringComparer.Ordinal);
    private ImmutableDictionary<(bool Actual, OptimizationTier Tier), double> _jit = ImmutableDictionary<(bool, OptimizationTier), double>.Empty;

    internal static (CaseReading Details, double AllocationsPerOperation) Read(
        string path, int benchmarkId, int processId, DiagnoserResults results, CancellationToken cancellationToken
    ) {
        TraceReader reader = new(benchmarkId, processId);
        using EventPipeEventSource source = new(path);
        source.Dynamic.All += reader.Window;
        source.Clr.AllocationSampling += reader.Allocated;
        source.Clr.MethodLoadVerbose += reader.Compiled;
        using CancellationTokenRegistration registration = cancellationToken.Register(source.StopProcessing);
        bool complete = source.Process();
        cancellationToken.ThrowIfCancellationRequested();
        return (complete, source.EventsLost) switch {
            (true, 0) => reader.Reading(results),
            (_, int lost) => throw new InvalidDataException($"EventPipe trace did not finish cleanly ({lost} events lost)."),
        };
    }

    private (CaseReading Reading, double AllocationsPerOperation) Reading(DiagnoserResults results) {
        BenchmarkCase benchmarkCase = results.BenchmarkCase;
        string benchmark = FullNameProvider.GetBenchmarkName(benchmarkCase);
        var (recorded, _, operations, finished) = _workload;
        Measurement[] measured = [.. results.Measurements.Where(CaseReading.Measured)];
        int launch = measured.FirstOrDefault().LaunchIndex;
        DigestValidator.Require($"matching EventPipe workload iterations for {benchmark}",
            finished && recorded is { Length: > 0 } && !operations.IsEmpty
                && (string.Equals(recorded, benchmark, StringComparison.Ordinal) || IsShortenedBenchmarkName(benchmarkCase, benchmark, recorded))
                && (launch > 0 || launch == 0 && processId == Environment.ProcessId)
                && measured.All(measurement => measurement.LaunchIndex == launch)
                && operations.SequenceEqual(measured.Select(static measurement => measurement.Operations)));
        long operationCount = operations.Sum();
        double allocationCount = _allocations.Values.Sum(static allocation => allocation.Count);
        ImmutableSortedDictionary<string, double> totals = _allocations
            .SelectMany(static row => new (string Key, double Value)[] {
                ($"alloc_count/{row.Key}", row.Value.Count),
                ($"alloc_bytes/{row.Key}", row.Value.Bytes),
                ($"samples/{row.Key}", row.Value.Samples),
            })
            .Concat(_jit.Select(static row => ($"{(row.Key.Actual ? "actual" : "outside")}/jit_tier/{row.Key.Tier}", row.Value)))
            .ToImmutableSortedDictionary(static row => row.Item1, static row => row.Value, StringComparer.Ordinal);
        CaseReading reading = new CaseReading { Totals = totals, Benchmark = benchmark, Operations = [.. operations] }
            .Total(RuntimeProfiler.AllocationCount.Descriptor.Id, allocationCount)
            .Total("alloc_bytes", _allocations.Values.Sum(static allocation => allocation.Bytes))
            .Total("samples", _allocations.Values.Sum(static allocation => allocation.Samples))
            .Placed("benchmark_id", benchmarkId)
            .Placed("process_id", processId)
            .Placed("launch_index", launch)
            .Placed("operations", operationCount)
            .Placed("iterations", operations.Count)
            .Placed("sampling_mean_bytes", SamplingMeanBytes);
        return (reading, allocationCount / operationCount);
    }

    private bool IsShortenedBenchmarkName(BenchmarkCase benchmarkCase, string full, string recorded) {
        int arguments = full.IndexOf('(');
        ReadOnlySpan<char> qualifiedMethod = full.AsSpan(0, arguments < 0 ? full.Length : arguments);
        ReadOnlySpan<char> qualifiedType = qualifiedMethod[..^(benchmarkCase.Descriptor.WorkloadMethod.Name.Length + 1)];
        int typeStart = qualifiedType.LastIndexOfAny('.', '+') + 1;
        string method = $"{qualifiedMethod[typeStart..]}(";
        string prefix = $"{method}paramsHash_";
        return processId != Environment.ProcessId && full.Length >= 1024 && (benchmarkCase.HasParameters
            ? recorded.StartsWith(prefix, StringComparison.Ordinal) && recorded.EndsWith(')')
                && uint.TryParse(recorded.AsSpan(prefix.Length, recorded.Length - prefix.Length - 1), NumberStyles.None, CultureInfo.InvariantCulture, out _)
            : string.Equals(recorded, $"{method})", StringComparison.Ordinal));
    }

    private void Window(TraceEvent data)
        => _workload = (data.ProviderGuid == s_engine && data.ProcessID == processId, (int)data.ID) switch {
            (true, EngineEventSource.BenchmarkStartEventId) when _workload.Benchmark is null && data.PayloadValue(0) is string benchmark =>
                (benchmark, None, [], false),
            (true, EngineEventSource.WorkloadActualStartEventId) when _workload is { Benchmark: not null, Finished: false, Open.IsNone: true }
                && data.PayloadValue(0) is long count && count > 0L =>
                (_workload.Benchmark, Some(count), _workload.Operations, false),
            (true, EngineEventSource.WorkloadActualStopEventId) when !_workload.Finished && data.PayloadValue(0) is long count && _workload.Open == Some(count) =>
                (_workload.Benchmark, None, _workload.Operations.Add(count), false),
            (true, EngineEventSource.BenchmarkStopEventId) when _workload is { Benchmark: not null, Finished: false, Open.IsNone: true }
                && string.Equals(_workload.Benchmark, data.PayloadValue(0) as string, StringComparison.Ordinal) =>
                (_workload.Benchmark, None, _workload.Operations, true),
            (true, EngineEventSource.BenchmarkStartEventId or EngineEventSource.BenchmarkStopEventId
                or EngineEventSource.WorkloadActualStartEventId or EngineEventSource.WorkloadActualStopEventId) =>
                throw new InvalidDataException($"Unexpected EventPipe workload event {data.EventName}."),
            _ => _workload,
        };

    private void Allocated(AllocationSampledTraceData sample)
        => _allocations = sample.ProcessID == processId && _workload.Open.IsSome && sample.TypeName is { } type
            ? _allocations.SetItem(type, _allocations.GetValueOrDefault(type).Add(sample.ObjectSize, sample.SampledByteOffset))
            : _allocations;

    private void Compiled(MethodLoadUnloadVerboseTraceData method)
        => _jit = method.ProcessID == processId && method.IsJitted && (_workload.Open.IsSome, method.OptimizationTier) is var key
            ? _jit.SetItem(key, _jit.GetValueOrDefault(key) + 1d)
            : _jit;

    private readonly record struct Allocation(double Count, double Bytes, long Samples) {
        internal Allocation Add(long size, long offset)
            => (size, offset) switch {
                (> 0, >= 0) when offset < size => Weighted(size, 0.5d + 0.5d / double.Tanh(size / (2d * SamplingMeanBytes))),
                _ => throw new InvalidDataException($"Invalid EventPipe allocation sample with {size} bytes and offset {offset}."),
            };

        private Allocation Weighted(long size, double weight) => new(Count + weight, Bytes + size * weight, Samples + 1);
    }
}
