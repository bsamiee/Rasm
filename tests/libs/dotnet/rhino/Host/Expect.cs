using Xunit.Sdk;

namespace Rasm.Rhino.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect<E> where E : Error {
    public static async Task<E> FailAsync<T>(IO<T> effect) => Failed(await RhinoHost.RunSafeAsync(effect).ConfigureAwait(false));

    public static E Failed<T>(Fin<T> result) =>
        result switch {
            Fin<T>.Fail { Error: E fault } => fault,
            var other => throw FailException.ForFailure($"expected a {typeof(E).Name}, the effect gave {other}"),
        };
}
