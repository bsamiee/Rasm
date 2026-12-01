using System.Net;
using System.Net.Http.Json;
using Darkroom.Chain;
using NtfyCator.Messages;
using Rasm.Rhino;
using Rasm.Telemetry;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record NoticeSettings(Uri Server, Option<string> Topic);

[Union]
internal abstract partial record QueueEvent {
    private readonly string title;

    private QueueEvent(NtfyPriority priority, Option<string> tag, string title) => (Priority, Tag, this.title) = (priority, tag, title);

    public NtfyPriority Priority { get; }
    public Option<string> Tag { get; }

    public string Title => LocalText.Of(title, Session.PlugIn.Name).Local;

    public abstract string Description(DateTimeZone zone);

    public sealed record Started(int Entries, long Frames) : QueueEvent(NtfyPriority.Default, "racehorse", "{0} render queue started") {
        public override string Description(DateTimeZone zone) => LocalText.Of("{0} frames across {1} entries", Frames, Entries).Local;
    }

    public sealed record Submitted(Uri Job) : QueueEvent(NtfyPriority.Default, None, "{0} render queue sent to Flamenco") {
        public override string Description(DateTimeZone zone) => LocalText.Of("Flamenco job {0}", Job).Local;
    }

    public sealed record Estimate(QueueEstimate Reading) : QueueEvent(NtfyPriority.Default, "hourglass", "{0} render queue estimate") {
        public override string Description(DateTimeZone zone) => Reading.Description(zone);
    }

    public sealed record Complete(long Frames, Duration Elapsed) : QueueEvent(NtfyPriority.Default, "white_check_mark", "{0} render queue finished") {
        public override string Description(DateTimeZone zone) => LocalText.Of("{0} frames in {1:-H:mm:ss}", Frames, Elapsed).Local;
    }

    public sealed record Stopped(long Frames) : QueueEvent(NtfyPriority.High, "warning", "{0} render queue stopped") {
        public override string Description(DateTimeZone zone) => LocalText.Of("{0} frames rendered", Frames).Local;
    }

    public sealed record Failed(Error Error) : QueueEvent(NtfyPriority.Max, "x", "{0} render queue failed") {
        public override string Description(DateTimeZone zone) => Error.Messages();
    }

    public sealed record RetriesExhausted(int Retries) : QueueEvent(NtfyPriority.Max, "x", "{0} render queue gave up") {
        public override string Description(DateTimeZone zone) => LocalText.Of("Crashed after {0} restarts", Retries).Local;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class NoticeSender : IDisposable {

    // --- [STATE]

    private readonly HttpClient client = new() { Timeout = Duration.FromSeconds(10).ToTimeSpan() };
    private readonly IO<NoticeSettings> settings;
    private readonly TimeProvider clock;

    // --- [ACQUISITION]

    private NoticeSender(IO<NoticeSettings> settings, TimeProvider clock) => (this.settings, this.clock) = (settings, clock);

    public static IO<NoticeSender> Acquire(IO<NoticeSettings> settings, TimeProvider clock) => use(() => new NoticeSender(settings, clock));

    // --- [DELIVERY]

    public IO<Unit> Notify(QueueEvent queued) =>
        (from description in IO.lift(() => queued.Description(clock.ToZonedClock().Zone))
         from logged in IO.lift(() => Noticed(Session.Logger, queued.Title, description))
         from held in settings
         from sent in held.Topic.Traverse(topic => Sent(held.Server, topic, queued, description)).As()
         select unit)
            | @catch(static error => !error.IsCancellation, static error => IO.lift(() => Session.Failed(error)));

    private IO<Unit> Sent(Uri server, string topic, QueueEvent queued, string description) =>
        IO.liftAsync(async environment => {
            using JsonContent content = JsonContent.Create(new NtfyMessage { Topic = topic, Title = queued.Title, Body = description, Priority = queued.Priority, Tags = [.. queued.Tag.ToSeq()] });
            using HttpResponseMessage response = await client.PostAsync(server, content, environment.Token).ConfigureAwait(false);
            return response.StatusCode is HttpStatusCode.OK ? Fin.Succ(unit) : Fault.Of(DarkroomReason.Refused, (server, response.StatusCode));
        }).Bind(IO.lift)
        | @catch(static error => error.HasException<HttpRequestException>(), error => IO.fail<Unit>(Fault.Of(DarkroomReason.Request, server, inner: error)))
        | @catch(static error => error.Is(Errors.Cancelled), static error => cancelToken.Bind(token => IO.fail<Unit>(token.IsCancellationRequested ? error : Errors.TimedOut)));

    [LoggerMessage(Level = LogLevel.Information, Message = "{Title}: {Description}")]
    private static partial void Noticed(ILogger logger, string title, string description);

    // --- [RELEASE]

    public void Dispose() => client.Dispose();
}
