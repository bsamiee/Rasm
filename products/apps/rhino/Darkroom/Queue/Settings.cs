using Rasm.Rhino;
using Rasm.Rhino.Persistence;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(Duration Interval, int Misses) {
    public Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings(int Retries, Duration Delay, bool SampleEstimate, bool KeepAwake, bool ShutDownAfterSuccess, QueueHeartbeat Heartbeat, NoticeSettings Notices) {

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
             Notified(node))
            .Apply(static (retries, delay, sample, awake, shutDown, beat, misses, notices) => new QueueSettings(
                retries, Duration.FromSeconds(delay), sample, awake, shutDown, new QueueHeartbeat(Duration.FromSeconds(beat), misses), notices))
            .As());

    private static IO<NoticeSettings> Notified(SettingsNode node) =>
        (Preferences.Setting(node, "NoticeServer", "https://ntfy.sh").Read, Preferences.Setting(node, "NoticeTopic").Read)
            .Apply(static (server, topic) => Uri.TryCreate(server, UriKind.Absolute, out Uri? uri)
                ? Fin.Succ(new NoticeSettings(uri, topic))
                : Fault.Of(DarkroomReason.Address, server))
            .As()
            .Bind(IO.lift);
}
