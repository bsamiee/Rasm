using Rasm.Rhino;
using Rasm.Rhino.Persistence;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(Duration Interval, int Misses) {
    public Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings(int Retries, Duration Delay, bool SampleEstimate, bool KeepAwake, bool ShutDownAfterSuccess, QueueHeartbeat Heartbeat, NoticeSettings Notices, FlamencoSettings Flamenco) {

    // --- [SETTINGS]

    public static IO<QueueSettings> Read =>
        IO.lift(static () => new SettingsNode(new SettingsRoot.PlugInNode(Session.PlugIn.Id)).Child("Queue")).Bind(static node =>
            (Preferences.Setting(node, "Retries", 3, Some<Func<int, bool>>(static count => count >= 0)).Read,
             Preferences.Setting(node, "DelaySeconds", 1d, Some<Func<double, bool>>(static seconds => seconds >= 0d)).Read,
             Preferences.Setting(node, "SampleEstimate", fallback: true).Read,
             Preferences.Setting(node, "KeepAwake", fallback: true).Read,
             Preferences.Setting(node, "ShutDownAfterSuccess", fallback: false).Read,
             Preferences.Setting(node, "HeartbeatSeconds", 3d, Some<Func<double, bool>>(static seconds => seconds > 0d)).Read,
             Preferences.Setting(node, "HeartbeatMisses", 10, Some<Func<int, bool>>(static misses => misses > 0)).Read,
             Notified(node),
             Farmed(node))
            .Apply(static (retries, delay, sample, awake, shutDown, beat, misses, notices, farm) => new QueueSettings(
                retries, Duration.FromSeconds(delay), sample, awake, shutDown, new QueueHeartbeat(Duration.FromSeconds(beat), misses), notices, farm))
            .As());

    private static IO<NoticeSettings> Notified(SettingsNode node) =>
        (Preferences.Setting(node, "NoticeServer", "https://ntfy.sh").Read, Preferences.Setting(node, "NoticeTopic").Read)
            .Apply(static (server, topic) => Located(server).Map(located => new NoticeSettings(located, topic)))
            .As()
            .Bind(IO.lift);

    private static IO<FlamencoSettings> Farmed(SettingsNode node) =>
        (Preferences.Setting(node, "FlamencoManager", "http://localhost:8080").Read,
         Preferences.Setting(node, "FlamencoPriority", 50, Some<Func<int, bool>>(static priority => priority is >= 0 and <= 100)).Read,
         Preferences.Setting(node, "FlamencoScripts").Read,
         Preferences.Setting(node, "FlamencoWorkerTag").Read)
            .Apply(static (manager, priority, scripts, tag) => (
                    Located(manager),
                    tag.Traverse(static text => Guid.TryParse(text, out Guid id) ? Fin.Succ(id) : Fault.Of(DarkroomReason.WorkerTag, text)).As())
                .Apply((located, workerTag) => new FlamencoSettings(located, priority, scripts, workerTag))
                .As())
            .As()
            .Bind(IO.lift);

    private static Fin<Uri> Located(string text) => Uri.TryCreate(text, UriKind.Absolute, out Uri? uri) ? uri : Fault.Of(DarkroomReason.Address, text);
}
