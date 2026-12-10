using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using BenchmarkDotNet.Attributes;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using Rasm.Benchmarks.Harness;
using Rasm.Telemetry;

namespace Rasm.Core.Benchmarks.Runtime;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Runtime")]
public partial class TelemetryBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly ActivitySource s_disabledSource = new("Rasm.Benchmarks.Disabled", "0.1.0");
    private static readonly Meter s_activeMeter = new("Rasm.Benchmarks.Active", "0.1.0");
    private static readonly Counter<long> s_counter = s_activeMeter.CreateCounter<long>("rasm.bench.ops");
    private static readonly Histogram<double> s_histogram = s_activeMeter.CreateHistogram<double>("rasm.bench.latency", "ms");
    private static readonly IConfiguration s_disabledConfig = new ConfigurationBuilder()
        .AddInMemoryCollection([new KeyValuePair<string, string?>("OTEL_SDK_DISABLED", "true")])
        .Build();

    private readonly ILoggerFactory _loggerFactory = LoggerFactory.Create(static builder => builder.SetMinimumLevel(LogLevel.Warning));
    private readonly ILogger _logger;
    private readonly MeterProvider _meterProvider;

    public TelemetryBenchmarks() {
        _logger = _loggerFactory.CreateLogger<TelemetryBenchmarks>();
        _meterProvider = Sdk.CreateMeterProviderBuilder()
            .AddMeter(s_activeMeter.Name)
            .Build();
    }

    [GlobalSetup]
    public void VerifyOracles() {
        int easyDisabled = DisabledActivityAndLogFastPath(count: 10_000);
        int hardDisabled = DisabledActivityAndLogFastPath(count: 100_000);
        DigestValidator.RequireEqual("Runtime.DisabledTelemetry.Count", 10_000, easyDisabled);
        DigestValidator.RequireEqual("Runtime.DisabledTelemetry.HardCount", 100_000, hardDisabled);

        long singleThread = ConcurrentMetricRecording(threads: 1);
        long eightThreads = ConcurrentMetricRecording(threads: 8);
        DigestValidator.RequireEqual("Runtime.Metrics.SingleThread", 16_384L, singleThread);
        DigestValidator.RequireEqual("Runtime.Metrics.EightThreads", 16_384L, eightThreads);
        DigestValidator.Require("Runtime.ConfigureExporters", ConfigureDisabledExporters() > 0);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _meterProvider.Dispose();
        _loggerFactory.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(10_000)]
    [Arguments(100_000)]
    public int DisabledActivityAndLogFastPath(int count) {
        int completed = 0;
        for (int index = 0; index < count; index++) {
            using Activity? activity = s_disabledSource.StartActivity("frame.encode");
            LogFrameEncoded(_logger, index, 0.42d);
            completed++;
        }
        return completed;
    }

    [Benchmark]
    [Arguments(1)]
    [Arguments(8)]
    public long ConcurrentMetricRecording(int threads) {
        const int TotalOps = 16_384;
        int perThread = TotalOps / threads;
        long recorded = 0L;
        _ = Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, worker => {
            long local = 0L;
            TagList tags = new() { { "worker", worker } };
            for (int index = 0; index < perThread; index++) {
                s_counter.Add(1L, in tags);
                s_histogram.Record((index & 63) * 0.125d, in tags);
                local++;
            }
            _ = Interlocked.Add(ref recorded, local);
        });
        return recorded;
    }

    [Benchmark]
    public int ConfigureDisabledExporters() {
        ServiceCollection services = new();
        _ = services.AddOpenTelemetry().UseConfiguredExporters(s_disabledConfig, SignalExporter.Known, static _ => { });
        return services.Count;
    }

    [LoggerMessage(EventId = 1_001, Level = LogLevel.Debug, Message = "Encoded frame {FrameIndex} in {ElapsedMs} ms")]
    private static partial void LogFrameEncoded(ILogger logger, int frameIndex, double elapsedMs);
}
