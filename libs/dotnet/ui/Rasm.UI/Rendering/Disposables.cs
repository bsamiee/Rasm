namespace Rasm.UI.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Disposables {
    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
