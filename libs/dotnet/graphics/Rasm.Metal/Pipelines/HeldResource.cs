namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HeldResource<T>(Func<Fin<T>> create) : IDisposable where T : IDisposable {
    private readonly Lock _gate = new();
    private Option<Fin<T>> _held;

    internal Fin<T> Value {
        get {
            lock (_gate)
                return _held.IfNone(() => {
                    Fin<T> opened = create();
                    opened.IfSucc(_ => _held = Some(opened));
                    return opened;
                });
        }
    }

    public void Dispose() {
        Option<Fin<T>> held;
        lock (_gate) {
            held = _held;
            _held = Some(Fin.Fail<T>(Error.New(new ObjectDisposedException(typeof(T).Name))));
        }

        held.Iter(static opened => opened.IfSucc(static resource => resource.Dispose()));
    }
}
