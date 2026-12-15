namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HeldResource<T>(Func<Fin<T>> create) : IDisposable where T : IDisposable {
    private readonly Lock _gate = new();
    private Option<T> _held;

    internal Fin<T> Value {
        get {
            lock (_gate) {
                Fin<T> opened = _held.Match(Fin.Succ, create);
                opened.IfSucc(resource => _held = resource);
                return opened;
            }
        }
    }

    public void Dispose() {
        lock (_gate) {
            _held.Iter(static resource => resource.Dispose());
            _held = None;
        }
    }
}
