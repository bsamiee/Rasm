namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HeldResource<T>(Func<Fin<T>> create) : IDisposable where T : IDisposable {
    private readonly Lock _gate = new();
    private Option<Fin<T>> _held;

    internal Fin<T> Value {
        get {
            lock (_gate)
                return _held.IfNone(() => create().Map(resource => {
                    _held = Some(Fin.Succ(resource));
                    return resource;
                }));
        }
    }

    public void Dispose() {
        lock (_gate) {
            Option<Fin<T>> held = _held;
            _held = Some(Fin.Fail<T>(Error.New(new ObjectDisposedException(typeof(T).Name))));
            held.Iter(static opened => opened.IfSucc(static resource => resource.Dispose()));
        }
    }
}
