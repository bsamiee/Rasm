using System.Collections.Generic;

namespace Rasm.Skia.Rendering;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ResourceLease : IDisposable {
    private readonly Lock _gate = new();
    private Dictionary<object, IDisposable>? _held = [with(ReferenceEqualityComparer.Instance)];

    internal void Pin(IDisposable resource) => Pin(resource, resource);

    internal void Pin(IDisposable resource, object identity) {
        IDisposable? rejected;
        lock (_gate)
            rejected = _held switch {
                null => resource,
                var held when held.TryAdd(identity, resource) || ReferenceEquals(held[identity], resource) => null,
                _ => resource,
            };

        rejected?.Dispose();
    }

    public void Dispose() {
        Dictionary<object, IDisposable>? held;
        lock (_gate)
            (held, _held) = (_held, null);

        Optional(held).Iter(static resources => Disposables.DisposeAll(toSeq(resources.Values).Map<Action>(static resource => resource.Dispose)));
    }
}
