using BitFaster.Caching;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TemporalHistory : IDisposable {
    private readonly Lock _gate = new();
    private Option<ImmutableList<(object Key, IDisposable State)>> _steps = Some(ImmutableList<(object Key, IDisposable State)>.Empty);
    private int _taken;
    private bool _whole;

    internal Fin<TemporalFrame> Begin(int steps, bool reset) {
        lock (_gate)
            return _steps.ToFin(Error.New(new ObjectDisposedException(nameof(TemporalHistory)))).Map(_ => {
                bool continues = _whole && !reset && steps == _taken;
                (_taken, _whole) = (steps, true);
                return new TemporalFrame(this, continues);
            });
    }

    internal Fin<(Lifetime<T> State, bool Kept)> Step<TKey, T>(int index, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable {
        lock (_gate)
            return _steps.ToFin(Error.New(new ObjectDisposedException(nameof(TemporalHistory)))).Bind(steps =>
                index < steps.Count && steps[index] is { State: Scoped<T> held } step && key.Equals(step.Key)
                    ? Fin.Succ((held.CreateLifetime(), true))
                    : create(key).Map(made => {
                        Scoped<T> state = new(made);
                        toSeq(steps.Skip(index)).Iter(static replaced => replaced.State.Dispose());
                        _steps = Some(steps.GetRange(0, index).Add((key, state)));
                        return (state.CreateLifetime(), false);
                    }));
    }

    internal Unit Ended(bool completed) {
        lock (_gate)
            _whole &= completed;
        return unit;
    }

    public void Dispose() {
        Option<ImmutableList<(object Key, IDisposable State)>> held;
        lock (_gate)
            (held, _steps) = (_steps, None);
        held.Iter(static steps => toSeq(steps).Iter(static step => step.State.Dispose()));
    }
}

internal sealed class TemporalFrame(TemporalHistory history, bool continues) {
    private int _step;

    internal Fin<(Lifetime<T> State, bool Continues)> Step<TKey, T>(TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => history.Step(_step++, key, create).Map(found => (found.State, found.Kept && continues));

    internal Unit Ended(bool completed) => history.Ended(completed);
}
