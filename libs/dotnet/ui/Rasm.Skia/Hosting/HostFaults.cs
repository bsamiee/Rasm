using System.Diagnostics;

namespace Rasm.Skia.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostFaults {
    private static readonly ActivitySource s_activities = new(typeof(HostFaults).Namespace ?? nameof(HostFaults), typeof(HostFaults).Assembly.GetName().Version?.ToString());

    public static Unit Recorded(string operation, Error error, Option<Action<Error>> log) {
        if (!error.IsCancellation) {
            _ = Try.lift(() => {
                using Activity? span = s_activities.StartActivity(operation);
                _ = span.Failed(error);
            }).Run();
            log.Iter(write => { _ = Try.lift(() => write(error)).Run(); });
        }

        return unit;
    }

    public static Fin<T> Observed<T>(Fin<T> result, string operation, Option<Action<Error>> log)
        => result.MapFail(error => Recorded(operation, error, log).Return(error));

    public static Unit Observed(Fin<Unit> result, string operation, Option<Action<Error>> log)
        => result.IfFail(error => Recorded(operation, error, log));
}
