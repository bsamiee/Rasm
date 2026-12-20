using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Runtime.CompilerServices;
using OpenTelemetry.Metrics;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OperationMetrics(
    Histogram<double> duration,
    TimeProvider time,
    Func<TimeSpan, double> convertDuration,
    Counter<long>? count = null,
    ImmutableArray<KeyValuePair<string, object?>> attributes = default) {
    private readonly ImmutableArray<KeyValuePair<string, object?>> _attributes = attributes.IsDefault ? [] : attributes;

    public OperationMetrics(
        Meter meter, TimeProvider time, string durationName, Counter<long>? count = null, InstrumentAdvice<double>? advice = null,
        string? description = null, ImmutableArray<KeyValuePair<string, object?>> attributes = default)
        : this(meter.CreateHistogram(durationName, "s", description, tags: null, advice: advice), time, static elapsed => elapsed.TotalSeconds, count, attributes) { }

    private bool Enabled => duration.Enabled || count is { Enabled: true };

    public MeterProviderBuilder Configure(
        MeterProviderBuilder provider, MetricStreamConfiguration? durationView = null, MetricStreamConfiguration? countView = null) {
        string meter = duration.Meter.Name;
        MeterProviderBuilder configured = provider.AddMeter(count is { Meter.Name: var counterMeter } && !string.Equals(meter, counterMeter, StringComparison.Ordinal)
            ? [meter, counterMeter] : [meter]);
        return durationView is null && (count is null || countView is null) ? configured
            : configured.AddView(instrument => ReferenceEquals(instrument, duration) ? durationView : ReferenceEquals(instrument, count) ? countView : null);
    }

    public void Record(
        TimeSpan? elapsed = null, ImmutableArray<KeyValuePair<string, object?>> tags = default, Option<Error> failure = default, TagList outcome = default) {
        if (count?.Enabled is not true && (elapsed is null || !duration.Enabled))
            return;

        ReadOnlySpan<KeyValuePair<string, object?>> supplied = tags.AsSpan();
        ReadOnlySpan<KeyValuePair<string, object?>> dimensions = _attributes.IsEmpty && supplied.Length <= 1 && failure.IsNone && outcome.Count is 0 ? supplied : [
            .. _attributes.Concat(tags.IsDefault ? [] : tags)
                .Concat(failure.Map(static error => KeyValuePair.Create<string, object?>("error.type", error.ErrorType)).ToSeq())
                .Concat(outcome)
                .AggregateBy(static tag => tag.Key, default(object?), static (_, tag) => tag.Value, StringComparer.Ordinal),
        ];
        count?.Add(1, dimensions);
        if (elapsed is { } value && duration.Enabled)
            duration.Record(convertDuration(value), dimensions);
    }

    public IO<T> Measure<T>(IO<T> operation, ImmutableArray<KeyValuePair<string, object?>> tags = default, Func<Fin<T>, TagList>? outcome = null)
        => IO.liftVAsync(environment => MeasureAsync(() => operation.RunAsync(environment), tags, outcome));

    public async ValueTask<T> MeasureAsync<T>(
        Func<ValueTask<T>> operation, ImmutableArray<KeyValuePair<string, object?>> tags = default, Func<Fin<T>, TagList>? outcome = null) {
        if (!Enabled)
            return await operation().ConfigureAwait(false);

        long started = time.GetTimestamp();
        T result;
        try {
            result = await operation().ConfigureAwait(false);
        } catch (Exception exception) {
            Complete(started, tags, outcome, Error.New(exception), exception);
            throw;
        }

        Complete(started, tags, outcome, result);
        return result;
    }

    public async IAsyncEnumerable<T> MeasureStreamAsync<T>(
        IAsyncEnumerable<T> source, ImmutableArray<KeyValuePair<string, object?>> tags = default, Func<Fin<Unit>, TagList>? outcome = null,
        [EnumeratorCancellation] CancellationToken cancellationToken = default) {
        Option<long> started = Enabled ? Some(time.GetTimestamp()) : None;
        Exception? failure = null;
        bool completed = false;
        IAsyncEnumerator<T>? reader = null;
        try {
            while (true) {
                T item;
                try {
                    reader ??= source.GetAsyncEnumerator(cancellationToken);
                    completed = !await reader.MoveNextAsync().ConfigureAwait(false);
                    if (completed)
                        break;

                    item = reader.Current;
                } catch (Exception exception) {
                    failure = exception;
                    throw;
                }

                yield return item;
            }
        } finally {
            await FinishAsync().ConfigureAwait(false);
        }

        async ValueTask FinishAsync() {
            try {
                if (reader is not null)
                    await reader.DisposeAsync().ConfigureAwait(false);
            } catch (Exception disposal) when (failure is { } read) {
                AggregateException terminal = new(read, disposal);
                failure = terminal;
                throw terminal;
            } catch (Exception disposal) {
                failure = disposal;
                throw;
            } finally {
                _ = started.Iter(timestamp => Complete(timestamp, tags, outcome, failure switch {
                    { } exception => Error.New(exception),
                    null when !completed && cancellationToken.IsCancellationRequested => Errors.Cancelled,
                    null => unit,
                }, failure));
            }
        }
    }

    private void Complete<T>(
        long started, ImmutableArray<KeyValuePair<string, object?>> tags, Func<Fin<T>, TagList>? outcome,
        Fin<T> exit, Exception? failure = null) {
        try {
            Record(time.GetElapsedTime(started), tags, exit.Match(Succ: static _ => None, Fail: Some), outcome?.Invoke(exit) ?? default);
        } catch (Exception observation) when (failure is not null) {
            throw new AggregateException(failure, observation);
        }
    }
}
