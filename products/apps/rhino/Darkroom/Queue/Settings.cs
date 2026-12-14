using Rasm.RhinoCommon.Persistence;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(NodaTime.Duration Interval, int Misses) {
    public NodaTime.Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings(int Retries, NodaTime.Duration Delay, bool SampleEstimate, bool KeepAwake, bool ShutDownAfterSuccess, QueueHeartbeat Heartbeat, NoticeSettings Notices) {

    // --- [SETTINGS]

    public static IO<QueueSettings> Read
        => IO.lift(static () => SettingsNode.Current.Child("Queue")).Bind(static node =>
            (Preference.Setting(node, "Retries", 3, Some<Func<int, bool>>(static count => count >= 0)).Read,
             Preference.Setting(node, "DelaySeconds", 1d, Some<Func<double, bool>>(static seconds => seconds >= 0d)).Read,
             Preference.Setting(node, "SampleEstimate", fallback: true).Read,
             Preference.Setting(node, "KeepAwake", fallback: true).Read,
             Preference.Setting(node, "ShutDownAfterSuccess", fallback: false).Read,
             Preference.Setting(node, "HeartbeatSeconds", 3d, Some<Func<double, bool>>(static seconds => seconds > 0d)).Read,
             Preference.Setting(node, "HeartbeatMisses", 10, Some<Func<int, bool>>(static misses => misses > 0)).Read,
             Notified(node))
            .Apply(static (retries, delay, sample, awake, shutDown, beat, misses, notices) => new QueueSettings(
                retries, NodaTime.Duration.FromSeconds(delay), sample, awake, shutDown, new QueueHeartbeat(NodaTime.Duration.FromSeconds(beat), misses), notices))
            .As());

    private static IO<NoticeSettings> Notified(SettingsNode node)
        => (Preference.Setting(node, "NoticeServer", "https://ntfy.sh").Read, Preference.Stored<string>(node, "NoticeTopic").Read)
            .Apply(static (server, topic) => Uri.TryCreate(server, UriKind.Absolute, out Uri? uri)
                ? Fin.Succ(new NoticeSettings(uri, topic))
                : Fault.Of(DarkroomReason.Address, server))
            .As()
            .Bind(IO.lift);
}
