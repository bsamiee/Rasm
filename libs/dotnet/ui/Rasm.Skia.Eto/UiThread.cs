using Eto.Forms;

namespace Rasm.Skia.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class UiThread {
    internal static T Run<T>(Func<T> action)
        => Application.Instance is { IsUIThread: false } app ? app.Invoke(action) : action();

    internal static Unit Run(Action action) => Run(fun(action));

    internal static Unit Post(Action action)
        => Application.Instance is { } app ? fun(() => app.AsyncInvoke(action))() : fun(action)();

    internal static async ValueTask<T> RunAsync<T>(Func<ValueTask<T>> action)
        => Application.Instance is { IsUIThread: false } app
            ? await (await app.InvokeAsync(() => action().AsTask()).ConfigureAwait(false)).ConfigureAwait(false)
            : await action().ConfigureAwait(true);
}
