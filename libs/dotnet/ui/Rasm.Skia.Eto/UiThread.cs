using System.Diagnostics;
using Eto.Forms;

namespace Rasm.Skia.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class UiThread {
    private static readonly ActivitySource s_activities = new(typeof(UiThread).Namespace ?? nameof(UiThread), typeof(UiThread).Assembly.GetName().Version?.ToString());

    // --- [DISPATCH]

    internal static T Run<T>(Func<T> action)
        => Application.Instance is { IsUIThread: false } app ? app.Invoke(action) : action();

    internal static Unit Run(Action action) => Run(fun(action));

    internal static Unit Post(Action action)
        => Application.Instance is { } app ? fun(() => app.AsyncInvoke(action))() : fun(action)();

    internal static async ValueTask<T> RunAsync<T>(Func<ValueTask<T>> action)
        => Application.Instance is { IsUIThread: false } app
            ? await (await app.InvokeAsync(() => action().AsTask()).ConfigureAwait(false)).ConfigureAwait(false)
            : await action().ConfigureAwait(true);

    // --- [FAILURES]

    internal static Unit Recorded(string operation, Error error, Option<Action<Error>> faulted) {
        if (!error.IsCancellation) {
            using Activity? span = s_activities.StartActivity(operation);
            _ = span.Failed(error);
            faulted.Iter(log => log(error));
        }

        return unit;
    }

    internal static Fin<T> Observed<T>(Fin<T> result, string operation, Option<Action<Error>> faulted)
        => result.MapFail(error => Recorded(operation, error, faulted).Return(error));

    internal static Unit Observed(Fin<Unit> result, string operation, Option<Action<Error>> faulted)
        => result.IfFail(error => Recorded(operation, error, faulted));
}
