using System.Diagnostics.Metrics;
using System.Diagnostics.Tracing;
using System.Globalization;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Completion(double GpuSeconds, double ScheduleSeconds);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MetalGpuDiagnoser : CaseDiagnoser {
    private MetalGpuDiagnoser() : base(nameof(MetalGpuDiagnoser)) => _ = CommandBuffers.Listener;

    public static MetalGpuDiagnoser Default { get; } = new();

    public static void ExpectCommandBuffers(int count = 1) => CommandBuffers.Expect(count);

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(MetalGpuHandler), serializedConfig: null);
}

public sealed class MetalGpuHandler : IterationHandler<long> {
    private (long Expected, long Failures) _base;

    protected override Fin<long> Mark(EventOpcode edge) => CommandBuffers.Expected;

    private protected override async ValueTask Opened(CancellationToken cancellationToken) {
        await CommandBuffers.Drained(exact: false, cancellationToken).ConfigureAwait(false);
        _base = CommandBuffers.Rebased();
    }

    private protected override async ValueTask<CaseReading> Closed(Seq<(long Start, long Stop, long Operations)> windows, CancellationToken cancellationToken) {
        await CommandBuffers.Drained(exact: true, cancellationToken).ConfigureAwait(false);
        Seq<Completion> completions = CommandBuffers.Taken();
        return (CommandBuffers.Failures - _base.Failures, windows.Count(static window => window.Stop <= window.Start)) switch {
            ( > 0L and var failures, _) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failures} Metal command buffers failed during the actual stage.")),
            (_, var idle) when idle == windows.Count => CaseReading.Empty,
            (_, > 0) => throw new InvalidDataException("An actual iteration committed no command buffer it reported through ExpectCommandBuffers, while others did."),
            _ => CaseReading.Empty
                .Sampled("gpu_ns", Windowed(windows, completions, static completion => completion.GpuSeconds))
                .Sampled("schedule_ns", Windowed(windows, completions, static completion => completion.ScheduleSeconds)),
        };
    }

    private Seq<double> Windowed(Seq<(long Start, long Stop, long Operations)> windows, Seq<Completion> completions, Func<Completion, double> seconds) =>
        windows.Map(window => completions.Skip((int)(window.Start - _base.Expected)).Take((int)(window.Stop - window.Start)).Sum(seconds) * 1e9d / window.Operations);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandBuffers {

    // --- [CONSTANTS]

    private const string MeterName = "Rasm.Metal";
    private const string GpuDuration = "rasm.metal.gpu.duration";
    private const string ScheduleDuration = "rasm.metal.schedule.duration";
    private const string GpuFailures = "rasm.metal.gpu.failures";

    private static readonly TimeSpan s_drainTimeout = TimeSpan.FromSeconds(30);
    private static readonly Lock s_gate = new();

    private static long s_expected;
    private static long s_completed;
    private static long s_failures;
    private static Seq<Completion> s_completions = [];
    private static Option<(long Target, TaskCompletionSource Reached)> s_waiter;

    [ThreadStatic]
    private static double t_gpuSeconds;

    internal static MeterListener Listener { get; } = Listening();

    // --- [LEDGER]

    internal static long Expected => Interlocked.Read(ref s_expected);

    internal static long Failures => Interlocked.Read(ref s_failures);

    internal static Unit Expect(int count) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count);
        _ = Interlocked.Add(ref s_expected, count);
        return unit;
    }

    internal static async ValueTask Drained(bool exact, CancellationToken cancellationToken) {
        (long target, Task reached) = Awaited(Expected);
        try {
            await reached.WaitAsync(s_drainTimeout, TimeProvider.System, cancellationToken).ConfigureAwait(false);
        } catch (TimeoutException error) {
            throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal completions stopped at {Completed} of {target} expected command buffers."), error);
        }
        _ = (exact, Completed) switch {
            (true, var completed) when completed != target => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                $"Metal completed {completed} command buffers where benchmarks expected {target}; a measured path commits without ExpectCommandBuffers.")),
            _ => unit,
        };
    }

    internal static (long Expected, long Failures) Rebased() {
        lock (s_gate) {
            (s_completions, s_completed) = ([], Expected);
            return (s_completed, Failures);
        }
    }

    internal static Seq<Completion> Taken() {
        lock (s_gate) {
            (Seq<Completion> taken, s_completions) = (s_completions, []);
            return taken;
        }
    }

    private static long Completed {
        get {
            lock (s_gate)
                return s_completed;
        }
    }

    private static (long Target, Task Reached) Awaited(long target) {
        lock (s_gate) {
            s_waiter = s_completed >= target ? None : Some((target, new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)));
            return (target, s_waiter.Map(static waiter => waiter.Reached.Task).IfNone(Task.CompletedTask));
        }
    }

    // --- [MEASUREMENTS]

    private static MeterListener Listening() {
        MeterListener listener = new() {
            InstrumentPublished = static (instrument, listener) => _ = instrument.Meter.Name is MeterName ? Enabled(listener, instrument) : unit,
        };
        listener.SetMeasurementEventCallback<double>(static (instrument, value, _, _) => Measured(instrument.Name, value));
        listener.SetMeasurementEventCallback<long>(static (instrument, value, _, _) => _ = instrument.Name is GpuFailures ? Interlocked.Add(ref s_failures, value) : 0L);
        listener.Start();
        return listener;
    }

    private static Unit Enabled(MeterListener listener, Instrument instrument) {
        listener.EnableMeasurementEvents(instrument);
        return unit;
    }

    private static void Measured(string instrument, double seconds) =>
        _ = instrument switch {
            GpuDuration => Held(seconds),
            ScheduleDuration => Recorded(new Completion(t_gpuSeconds, seconds)),
            _ => unit,
        };

    private static Unit Held(double seconds) {
        t_gpuSeconds = seconds;
        return unit;
    }

    private static Unit Recorded(Completion completion) {
        lock (s_gate) {
            (s_completions, s_completed) = (s_completions.Add(completion), s_completed + 1L);
            s_waiter = s_waiter.Bind(static waiter => s_completed >= waiter.Target && waiter.Reached.TrySetResult() ? None : Some(waiter));
        }
        return unit;
    }
}
