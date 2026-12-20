using System.Collections.Generic;

namespace Rasm.Skia.Rendering;

public sealed class ResourceLease : IDisposable {
    private readonly Lock _gate = new();
    private Dictionary<object, IDisposable>? _held = [with(ReferenceEqualityComparer.Instance)];

    internal void Pin(IDisposable resource) => Pin(resource, resource);

    internal void Pin(IDisposable resource, object identity) => Rejected(resource, identity)?.Dispose();

    private IDisposable? Rejected(IDisposable resource, object identity) {
        lock (_gate)
            return _held switch {
                null => resource,
                var held when held.TryAdd(identity, resource) || ReferenceEquals(held[identity], resource) => null,
                _ => resource,
            };
    }

    public void Dispose() {
        Dictionary<object, IDisposable>? held;
        lock (_gate) {
            held = _held;
            _held = null;
        }

        Optional(held).Iter(static resources => toSeq(resources.Values).Traverse(static resource => Try.lift(resource.Dispose).Run()).As().ThrowIfFail());
    }
}
