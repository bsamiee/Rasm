using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Attachment<T>(Func<T, IO<Unit>> open) where T : class {
    private sealed record Mount(T? Target, Owned<Unit>? Work = null);

    private readonly Ref<Mount> _active = Ref(new Mount(Target: null));

    internal IO<Unit> Set(T? target)
        => IO.lift(() => new Mount(target)).Bind(next => _active.Exchange(held => ReferenceEquals(held.Target, target) ? held : next)
            .Bind(prior => ReferenceEquals(prior.Target, target) ? unitIO
                : ((prior.Work?.Release ?? unitIO) >> Open(next))
                    .Ensuring(result => result.IsFail
                        ? _active.Exchange(held => ReferenceEquals(held, next) ? new Mount(Target: null) : held).Map(unit)
                        : unitIO))).Uninterrupted;

    private IO<Unit> Open(Mount next)
        => IO.lift(() => ReferenceEquals(_active.Value, next) ? next.Target : null).Bind(target => target is null ? unitIO
            : Scopes.Owned(IO.lift(() => open(target)).Flatten()).Bind(work =>
                _active.Exchange(held => ReferenceEquals(held, next) ? next with { Work = work } : held)
                    .Bind(prior => ReferenceEquals(prior, next) ? unitIO : work.Release)));
}
