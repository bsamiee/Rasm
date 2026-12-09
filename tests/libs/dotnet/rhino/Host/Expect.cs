using Xunit.Sdk;

namespace Rasm.Rhino.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Expect<TError> where TError : Error {
    public static async Task<TError> FailAsync<T>(IO<T> effect) => Failed(await RhinoHost.RunSafeAsync(effect).ConfigureAwait(false));

    public static TError Failed<T>(Fin<T> result) =>
        result switch {
            Fin<T>.Fail { Error: TError fault } => fault,
            var other => throw FailException.ForFailure($"expected a {typeof(TError).Name}, the effect gave {other}"),
        };
}
