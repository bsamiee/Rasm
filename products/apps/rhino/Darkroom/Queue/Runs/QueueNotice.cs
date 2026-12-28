using System.ComponentModel;
using System.Globalization;
using NodaTime;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Skia.Panels;
using Rhino;
using Rhino.Runtime.Notifications;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record QueueNotice {
    internal sealed record Started(int Views, long Frames) : QueueNotice;

    internal sealed record Estimate(NodaTime.Duration Left, Instant Finish) : QueueNotice;

    internal sealed record Complete(int CompletedViews, int TotalViews, Seq<(string View, string Reason)> Skipped, Option<PushAttachment> FirstPrint) : QueueNotice;

    internal sealed record Stopped(long Done, long Total, Option<string> NextView) : QueueNotice {
        internal static Stopped Of(ViewRun run)
            => new(run.Jobs.Count(static job => job.Job.Saved >= job.Job.Frames), run.Jobs.Count,
                (run.Active || run.Jobs.Find(static job => job.Job.Saved < job.Job.Frames)).Map(static job => job.Job.Frames is 1 ? job.Entry.Label
                    : Wording.Write(LocalText.Culture, "Run.Next", ("frame", job.Job.Saved + 1), ("view", job.Entry.Label))));
    }

    internal sealed record Failed(Error Reason) : QueueNotice;

    public Notification.Severity Severity => Row.Severity;
    public string Tag => Row.Tag;

    public string Title(CultureInfo culture) => Wording.Write(culture, Row.Title, ("owner", Session.PlugIn.Map(static plugin => plugin.Name).IfFail(nameof(Darkroom))));

    public string Description(DateTimeZone zone, CultureInfo culture)
        => this switch {
            Started start => Wording.Write(culture, "Notice.Queue.Start", ("frames", start.Frames), ("views", start.Views)),
            Estimate estimate => Wording.Write(culture, "Run.Ready", ("span", Wording.FormatSpan(estimate.Left, culture)), ("clock", Wording.FormatClock(estimate.Finish, zone, culture))),
            Complete done => Wording.Write(culture, done.Skipped.IsEmpty ? "Notice.Phone.All" : "Notice.Phone.Short",
                ("done", done.CompletedViews), ("total", done.TotalViews),
                ("skipped", Wording.FormatList(done.Skipped.Map(row => Wording.Write(culture, "Notice.Queue.Omitted",
                    ("view", row.View), ("reason", row.Reason))), culture))),
            Stopped stop => stop.NextView.Match(
                Some: next => Wording.Write(culture, "Run.StoppedToast", ("done", stop.Done), ("total", stop.Total), ("next", next)),
                None: () => Wording.Write(culture, "Run.Stopped", ("done", stop.Done), ("total", stop.Total))),
            Failed failed => failed.Reason.Message,
        };

    private (Notification.Severity Severity, string Tag, string Title) Row
        => this switch {
            Started => (Notification.Severity.Info, "racehorse", "Notice.Queue.Started"),
            Estimate => (Notification.Severity.Info, "hourglass", "Notice.Queue.Estimate"),
            Complete { Skipped.IsEmpty: true } => (Notification.Severity.Info, "white_check_mark", "Notice.Queue.Complete"),
            Complete => (Notification.Severity.Warning, "warning", "Notice.Queue.Short"),
            Stopped => (Notification.Severity.Warning, "warning", "Notice.Queue.Stopped"),
            Failed => (Notification.Severity.Serious, "x", "Notice.Queue.Failed"),
        };

    internal PushMessage Pushed(string title, string text)
        => new(title, text) {
            Tags = [Tag],
            Priority = Severity switch {
                Notification.Severity.Serious => PushPriority.Urgent,
                Notification.Severity.Warning => PushPriority.High,
                _ => PushPriority.Standard,
            },
            Attachment = this is Complete done ? done.FirstPrint : None,
        };
}

internal sealed record NoticeSettings(
    [property: DisplayName("Server that reaches my phone (ntfy)")] Uri Server,
    [property: DisplayName("Topic my phone subscribes to")] Option<string> Topic) {
    [DisplayName("Tell my phone")] public bool Phone { get; init; } = true;
    [DisplayName("Tell me in Rhino")] public bool Here { get; init; } = true;
    [DisplayName("Give the server this long to answer")] public NodaTime.Duration Wait { get; init; } = NodaTime.Duration.FromSeconds(10);

    public static NoticeSettings Default { get; } = new(new Uri("https://ntfy.sh"), None);
}

internal static partial class NoticeSender {
    public static IO<Unit> Notify(NoticeSettings settings, QueueNotice notice, Option<(string Caption, IO<Unit> Run)> action = default,
        Option<RhinoDoc> document = default, Option<HttpClient> client = default)
        => Reported(from culture in IO.lift(static () => LocalText.Culture)
                    let title = notice.Title(culture)
                    let description = notice.Description(DarkroomPlugIn.Zone, culture)
                    from logged in IO.lift(() => Session.Logger.Iter(logger => Noticed(logger, title, description)))
                    from shown in when(settings.Here, Reported(Posted(notice, title, description, action, document))).As()
                    from sent in settings.Topic.Filter(_ => settings.Phone && notice is QueueNotice.Complete or QueueNotice.Stopped or QueueNotice.Failed)
                        .Traverse(topic => (new PushTopic(settings.Server, topic) { Timeout = settings.Wait }).Send(notice.Pushed(title, description), DarkroomPlugIn.Clock, client)).As()
                    select unit);

    private static IO<Unit> Reported(IO<Unit> delivery)
        => delivery | @catch(static error => !error.Is(Errors.Cancelled) && !error.IsCancellation, static error => IO.lift(() => Session.Failed(error)));

    private static IO<Unit> Posted(QueueNotice notice, string title, string description, Option<(string Caption, IO<Unit> Run)> action, Option<RhinoDoc> document)
        => from posted in Notice.Post(raised => {
            (raised.Title, raised.Message, raised.SeverityLevel) = (title, description, notice.Severity);
            action.Iter(held => {
                raised.ConfirmButtonTitle = held.Caption;
                raised.ButtonClicked = clicked => Conversions.Present(clicked is ButtonType.Confirm, held.Run)
                    .Iter(static run => ignore(Session.StartAsync(run)));
            });
        }, reveals: FinishingPanel.Definition).Scoped().OnMainThread
           from active in IO.lift(() => document.Bind(doc => Optional(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber)))).OnMainThread
           from told in active.Traverse(doc => iff(
               IO.lift(() => RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber).OnMainThread
                   .Bind(static current => current ? FinishingPanel.Definition.Host.Visible(isSelectedTab: true).OnMainThread : IO.pure(value: false)),
               FinishingPanel.Interface.Show(doc).Bind(shown => shown.Session.Tell(new Toast(description) { Action = action })),
               Notice.Toast(doc, description)).As()).As()
           select unit;

    [LoggerMessage(Level = LogLevel.Information, Message = "{Title}: {Description}")]
    private static partial void Noticed(ILogger logger, string title, string description);
}
