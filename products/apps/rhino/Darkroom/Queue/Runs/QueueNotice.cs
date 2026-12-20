using Rasm.RhinoCommon.Render.Sessions;
using System.Globalization;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Text;
using Darkroom.Interface;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Interfaces;
using Rhino.Runtime.Notifications;
using Rhino;

namespace Darkroom.Queue.Runs;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record QueueNotice {
    internal sealed record Started(int Entries, long Frames) : QueueNotice;

    internal sealed record Estimate(QueueEstimate Reading) : QueueNotice;

    internal sealed record Complete(int CompletedViews, int TotalViews, Seq<(string Entry, string Reason)> Skipped,
        Option<(string Filename, ReadOnlyMemory<byte> Picture)> FirstPrint) : QueueNotice;

    internal sealed record Stopped(long Done, long Total, Option<string> NextView) : QueueNotice {
        internal static Stopped Of(QueueJob job, QueueProgress progress) {
            Seq<(QueuedRender Entry, Option<TakeProgress> Take)> entries = job.Entries.Map(entry => (Entry: entry, Take: progress.Take(entry.Id)));
            Seq<(QueuedRender Entry, Option<TakeProgress> Take)> pending = entries.Filter(static row => !row.Take.Exists(take => take.SkippedAt.IsSome || take.Frames.Count >= row.Entry.Frames));
            Option<(QueuedRender Entry, Option<TakeProgress> Take)> next = pending.Find(row => progress.Rendering == Some(row.Entry.Id)) || pending.Head;
            return new(entries.Filter(static row => row.Take.Exists(take => take.Frames.Count >= row.Entry.Frames)).Count, entries.Count,
                next.Map(static row => row.Entry.Frames is 1 ? row.Entry.Label : DarkroomWords.Write(LocalText.Culture, "Run.Next",
                    ("frame", row.Take.Map(static take => take.Frames.Count + 1).IfNone(1)), ("view", row.Entry.Label))));
        }
    }

    internal sealed record Failed(Error Reason) : QueueNotice;

    internal sealed record RetriesExhausted(int Retries, string Reason) : QueueNotice;

    // --- [FACE]

    public Notification.Severity Severity => Row.Severity;
    public string Tag => Row.Tag;

    public string Title(CultureInfo culture) => DarkroomWords.Write(culture, Row.Title, ("owner", Session.PlugIn.Map(static plugin => plugin.Name).IfFail(nameof(Darkroom))));

    public string Description(DateTimeZone zone, CultureInfo culture)
        => this switch {
            Started start => DarkroomWords.Write(culture, "Notice.Queue.Start", ("frames", start.Frames), ("views", start.Entries)),
            Estimate estimate => estimate.Reading.Description(zone, culture),
            Complete done => DarkroomWords.Write(culture, done.Skipped.IsEmpty ? "Notice.Phone.All" : "Notice.Phone.Short",
                ("done", done.CompletedViews), ("total", done.TotalViews),
                ("skipped", DarkroomWords.FormatList(done.Skipped.Map(row => DarkroomWords.Write(culture, "Notice.Queue.Omitted",
                    ("view", row.Entry), ("reason", row.Reason))), culture))),
            Stopped stop => stop.NextView.Match(
                Some: next => DarkroomWords.Write(culture, "Run.StoppedToast", ("done", stop.Done), ("total", stop.Total), ("next", next)),
                None: () => DarkroomWords.Write(culture, "Run.Stopped", ("done", stop.Done), ("total", stop.Total))),
            Failed failed => failed.Reason.Message,
            RetriesExhausted exhausted => DarkroomWords.Write(culture, "Notice.Queue.Exhausted", ("retries", exhausted.Retries), ("reason", exhausted.Reason)),
        };

    private (Notification.Severity Severity, string Tag, string Title) Row
        => this switch {
            Started => (Notification.Severity.Info, "racehorse", "Notice.Queue.Started"),
            Estimate => (Notification.Severity.Info, "hourglass", "Notice.Queue.Estimate"),
            Complete { Skipped.IsEmpty: true } => (Notification.Severity.Info, "white_check_mark", "Notice.Queue.Complete"),
            Complete => (Notification.Severity.Warning, "warning", "Notice.Queue.Short"),
            Stopped => (Notification.Severity.Warning, "warning", "Notice.Queue.Stopped"),
            Failed => (Notification.Severity.Serious, "x", "Notice.Queue.Failed"),
            RetriesExhausted => (Notification.Severity.Serious, "x", "Notice.Queue.GaveUp"),
        };
}

internal sealed record NoticeSettings(Uri Server, Option<string> Topic) {
    public bool Phone { get; init; } = true;
    public bool Here { get; init; } = true;
    public NodaTime.Duration Wait { get; init; } = NodaTime.Duration.FromSeconds(10);

    public static NoticeSettings Default { get; } = new(new Uri("https://ntfy.sh"), None);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class NoticeSender(HttpClient client) {
    public static NoticeSender Default { get; } = new(new HttpClient(new SocketsHttpHandler { RequestHeaderEncodingSelector = static (_, _) => Encoding.UTF8 }));

    // --- [DELIVERY]

    public IO<Unit> Notify(NoticeSettings settings, QueueNotice notice, Option<(string Caption, IO<Unit> Run)> action = default,
        Option<RhinoDoc> document = default)
        => Reported(from culture in IO.lift(static () => LocalText.Culture)
                    let title = notice.Title(culture)
                    let description = notice.Description(DarkroomPlugIn.Zone, culture)
                    from logged in IO.lift(() => Session.Logger.Iter(logger => Noticed(logger, title, description)))
                    from shown in when(settings.Here, Reported(Posted(notice, title, description, action, document))).As()
                    from sent in settings.Topic.Filter(_ => settings.Phone && notice is QueueNotice.Complete or QueueNotice.Stopped
                            or QueueNotice.Failed or QueueNotice.RetriesExhausted)
                        .Traverse(topic => Sent(settings, topic, notice, title, description)).As()
                    select unit);

    private static IO<Unit> Reported(IO<Unit> delivery)
        => delivery | @catch(static error => !error.Is(Errors.Cancelled) && !error.IsCancellation, static error => IO.lift(() => Session.Failed(error)));

    private static IO<Unit> Posted(QueueNotice notice, string title, string description, Option<(string Caption, IO<Unit> Run)> action, Option<RhinoDoc> document)
        => from posted in new Notice.Posted(raised => {
            (raised.Title, raised.Message, raised.SeverityLevel) = (title, description, notice.Severity);
            action.Iter(held => {
                raised.ConfirmButtonTitle = held.Caption;
                raised.ButtonClicked = clicked => Conversions.Present(clicked is ButtonType.Confirm, held.Run)
                    .Iter(static run => ignore(Session.StartAsync(run)));
            });
        }) { Reveals = Some(DarkroomPanel.Definition) }.Show().Scoped().OnMainThread
           from active in IO.lift(() => document.Bind(doc => Optional(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber)))).OnMainThread
           from told in active.Traverse(doc => iff(
               IO.lift(() => RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber).OnMainThread
                   .Bind(static current => current ? DarkroomPanel.Definition.Host.Visible(isSelectedTab: true).OnMainThread : IO.pure(value: false)),
               DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Tell(new Toast(description) { Action = action })),
               new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()), description).Show().Map(static _ => unit)).As()).As()
           select unit;

    private IO<Unit> Sent(NoticeSettings settings, string topic, QueueNotice notice, string title, string description)
        => (from absolute in IO.lift(Fault.Unless(settings.Server.IsAbsoluteUri, DarkroomReason.Address, settings.Server))
            let uri = new Uri(settings.Server, Uri.EscapeDataString(topic))
            let picture = notice is QueueNotice.Complete complete ? complete.FirstPrint : None
            from request in use(() => picture.Match(
                Some: image => new HttpRequestMessage(HttpMethod.Put, uri) {
                    Content = new ReadOnlyMemoryContent(image.Picture) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Image.Jpeg) } },
                    Headers = { { "Filename", image.Filename }, { "Message", description.ReplaceLineEndings(" ") } },
                },
                None: () => new HttpRequestMessage(HttpMethod.Post, uri) { Content = new StringContent(description, Encoding.UTF8) }))
            from headers in IO.lift(() => {
                request.Headers.Add("Title", title);
                request.Headers.Add("Tags", notice.Tag);
                request.Headers.Add("Priority", notice.Severity switch {
                    Notification.Severity.Serious => "urgent",
                    Notification.Severity.Warning => "high",
                    _ => "default",
                });
            })
            from response in use(IO.liftAsync(environment => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, environment.Token)))
            from accepted in IO.lift(Fault.Unless(response.IsSuccessStatusCode, DarkroomReason.Refused, (settings.Server, response.StatusCode)))
            select unit).Bracket().Timeout(settings.Wait.ToTimeSpan())
            .MapFail(error => error.Is(Errors.Cancelled) || error.IsType<Fault<DarkroomReason>>() ? error : Fault.Of(DarkroomReason.Request, settings.Server, inner: error));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Information, Message = "{Title}: {Description}")]
    private static partial void Noticed(ILogger logger, string title, string description);
}
