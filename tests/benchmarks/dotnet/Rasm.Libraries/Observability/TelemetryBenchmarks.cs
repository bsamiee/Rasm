using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using BenchmarkDotNet.Attributes;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Trace;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Rasm.Benchmarking;
using Rasm.Telemetry;

namespace Rasm.Libraries.Benchmarks.Observability;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ExporterRegime { Disabled = 0, BatchTracesAndMetrics = 1, MixedSignalConfiguration = 2 }

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CountingSpanExporter : BaseExporter<Activity> {
    private long _spans;
    private long _batches;

    public long Spans => Interlocked.Read(ref _spans);
    public long Batches => Interlocked.Read(ref _batches);

    public override ExportResult Export(in Batch<Activity> batch) {
        foreach (Activity span in batch) {
            if (span.OperationName.Equals("frame.encode", StringComparison.Ordinal) && span.Duration >= TimeSpan.Zero)
                Interlocked.Increment(ref _spans);
        }
        Interlocked.Increment(ref _batches);
        return ExportResult.Success;
    }
}

internal sealed class CountingMetricExporter : BaseExporter<Metric> {
    private long _measurements;
    private long _histogramCount;

    public long Measurements => Interlocked.Read(ref _measurements);
    public long HistogramCount => Interlocked.Read(ref _histogramCount);

    public override ExportResult Export(in Batch<Metric> batch) {
        foreach (Metric metric in batch) {
            long total = 0;
            switch (metric.Name) {
                case "rasm.bench.ops":
                    foreach (ref readonly MetricPoint point in metric.GetMetricPoints())
                        total += point.GetSumLong();
                    Interlocked.Exchange(ref _measurements, total);
                    break;
                case "rasm.bench.latency":
                    foreach (ref readonly MetricPoint point in metric.GetMetricPoints())
                        total += point.GetHistogramCount();
                    Interlocked.Exchange(ref _histogramCount, total);
                    break;
                default:
                    continue;
            }
        }
        return ExportResult.Success;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Runtime")]
public class TelemetryBenchmarks : IDisposable {

    // --- [FIXTURES]

    private readonly ActivitySource _disabledSource = new("Rasm.Benchmarks.Disabled", "0.1.0");
    private readonly ActivitySource _activeSource = new("Rasm.Benchmarks.Active", "0.1.0");
    private readonly Meter _meter = new("Rasm.Benchmarks.Active", "0.1.0");
    private readonly Counter<long> _counter;
    private readonly Histogram<double> _histogram;
    private readonly ILoggerFactory _loggerFactory = LoggerFactory.Create(static builder => builder.SetMinimumLevel(LogLevel.Warning));
    private readonly CountingSpanExporter _exporter = new();
    private readonly CountingMetricExporter _metricExporter = new();
    private readonly ILogger _logger;
    private readonly OpenTelemetrySdk _sdk;
    private static readonly IO<int> s_frame = IO.pure(1);

    public TelemetryBenchmarks() {
        _logger = _loggerFactory.CreateLogger<TelemetryBenchmarks>();
        _counter = _meter.CreateCounter<long>("rasm.bench.ops");
        _histogram = _meter.CreateHistogram<double>("rasm.bench.latency", "ms");
        HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter> exporters = HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter>(
            ("batch", new SignalExporter(Some<Action<TracerProviderBuilder>>(tracing => tracing.AddProcessor(new BatchActivityExportProcessor(_exporter, maxQueueSize: 8_192, scheduledDelayMilliseconds: 1_000, maxExportBatchSize: 256))),
                Some<Action<MeterProviderBuilder>>(metrics => metrics.AddMeter(_meter.Name).AddReader(new PeriodicExportingMetricReader(_metricExporter, exportIntervalMilliseconds: 60_000))), None)));
        _sdk = OpenTelemetrySdk.Create(sdk => sdk.WithTracing(tracing => tracing.AddSource(_activeSource.Name))
            .UseConfiguredExporters(Configuration(ExporterRegime.BatchTracesAndMetrics), exporters, static resource => resource.AddService("rasm-benchmark")));
    }

    [GlobalSetup]
    public void VerifyOracles() {
        DigestValidator.RequireEqual("Runtime.DisabledTelemetry.Easy", 1_000, DisabledSpanAndCancellationLog(1_000));
        DigestValidator.RequireEqual("Runtime.DisabledTelemetry.Hard", 10_000, DisabledSpanAndCancellationLog(10_000));
        long priorBatches = _exporter.Batches;
        DigestValidator.RequireEqual("Runtime.Export.Easy", 256L, CreateSpansAndFlushBatch(256));
        DigestValidator.RequireEqual("Runtime.Export.Hard", 4_096L, CreateSpansAndFlushBatch(4_096));
        DigestValidator.Require("Runtime.Export.Batches", _exporter.Batches >= priorBatches + 17L);
        DigestValidator.RequireEqual("Runtime.MetricRecording.Single", 16_384L, ConcurrentMetricRecordingAndExport(1));
        DigestValidator.RequireEqual("Runtime.MetricRecording.Parallel", 16_384L, ConcurrentMetricRecordingAndExport(8));
        DigestValidator.RequireEqual("Runtime.MetricRecording.Histogram", 32_768L, _metricExporter.HistogramCount);
        DigestValidator.Require("Runtime.ConfigureDisabledExporters", ConfigureExporters(ExporterRegime.Disabled) > 0);
        DigestValidator.Require("Runtime.ConfigureMixedExporters", ConfigureExporters(ExporterRegime.MixedSignalConfiguration) > 0);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _sdk.Dispose();
        _activeSource.Dispose();
        _disabledSource.Dispose();
        _meter.Dispose();
        _loggerFactory.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(1_000)]
    [Arguments(10_000)]
    public int DisabledSpanAndCancellationLog(int count) {
        IO<int> span = _disabledSource.Span("frame.encode", s_frame);
        int completed = 0;
        for (int index = 0; index < count; index++) {
            completed += span.Run();
            _ = _logger.Failed(Errors.Cancelled);
        }
        return completed;
    }

    [Benchmark]
    [Arguments(256)]
    [Arguments(4_096)]
    public long CreateSpansAndFlushBatch(int count) {
        long before = _exporter.Spans;
        IO<int> span = _activeSource.Span("frame.encode", s_frame);
        for (int index = 0; index < count; index++)
            _ = span.Run();
        return _sdk.TracerProvider.ForceFlush() ? _exporter.Spans - before : throw new InvalidOperationException("Trace export did not flush.");
    }

    [Benchmark]
    [Arguments(1)]
    [Arguments(8)]
    public long ConcurrentMetricRecordingAndExport(int threads) {
        const int TotalOps = 16_384;
        long before = _metricExporter.Measurements;
        _ = Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, worker => {
            TagList tags = new() { { "worker", worker } };
            for (int index = 0; index < TotalOps / threads; index++) {
                _counter.Add(1L, in tags);
                _histogram.Record((index & 63) * 0.125d, in tags);
            }
        });
        return _sdk.MeterProvider.ForceFlush() ? _metricExporter.Measurements - before : throw new InvalidOperationException("Metric export did not flush.");
    }

    [Benchmark]
    [Arguments(ExporterRegime.Disabled)]
    [Arguments(ExporterRegime.MixedSignalConfiguration)]
    public int ConfigureExporters(ExporterRegime regime) {
        ServiceCollection services = new();
        _ = services.AddOpenTelemetry().UseConfiguredExporters(Configuration(regime), SignalExporter.Known, static _ => { });
        return services.Count;
    }

    private static IConfiguration Configuration(ExporterRegime regime) {
        Seq<(string Key, string? Value)> settings = regime switch {
            ExporterRegime.Disabled => [("OTEL_SDK_DISABLED", "true")],
            ExporterRegime.BatchTracesAndMetrics => [("OTEL_TRACES_EXPORTER", "batch"), ("OTEL_METRICS_EXPORTER", "batch")],
            ExporterRegime.MixedSignalConfiguration => [("OTEL_TRACES_EXPORTER", "otlp, missing, none"), ("OTEL_METRICS_EXPORTER", "otlp"), ("OTEL_LOGS_EXPORTER", "otlp")],

        };
        return new ConfigurationBuilder().AddInMemoryCollection(settings.Map(static row => new KeyValuePair<string, string?>(row.Key, row.Value))).Build();
    }
}
