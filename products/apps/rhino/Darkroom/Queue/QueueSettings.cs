using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using NodaTime;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Pixels;
using Rasm.Processes;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Skia.Panels;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Runtime.Notifications;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record QueueSettings : IDomains<QueueSettings> {
    private static readonly NamePart s_queue = NamePart.Create("Queue");

    public static Seq<DomainRule<QueueSettings>> Domains { get; } = [
        DomainRule.Of(static (QueueSettings settings) => settings.After,
            static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))),
        DomainRule.Of(static (QueueSettings settings) => settings.Folder, static _ => new FileRules(FileChoice.Folder)),
    ];

    [Display(Name = "Folder shared with other Macs")] public Option<FolderPath> Folder { get; init; }
    [Display(Name = "Render views other Macs queue")] public bool Stays { get; init; }
    [Display(Name = "When a view fails")] public JobFailure Failure { get; init; }
    [Display(Name = "Tries at a frame before its view is given up")] [Range(0, int.MaxValue)] public int FrameRetries { get; init; }
    [Display(Name = "Tries to open a model before a view is given up")] [Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    [Display(Name = "Wait before another try")] public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    [Display(Name = "Look for new work every")] public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(3);
    [Display(Name = "Take over a view when its Mac is silent for")] public NodaTime.Duration Silence { get; init; } = NodaTime.Duration.FromSeconds(30);
    [Display(Name = "Frames of every view to render first, for an estimate")] [Range(0, int.MaxValue)] public int Lead { get; init; } = 2;
    [Display(Name = "Keep this Mac awake while rendering")] public bool KeepAwake { get; init; } = true;
    [Display(Name = "After the last view")] public Option<MachinePower> After { get; init; }
    [Display(Name = "Notices")] public NoticeSettings Notices { get; init; } = NoticeSettings.Default;
    [Display(Name = "Disk space to leave free, in bytes")] public long FreeSpace { get; init; } = 256L << 20;
    [Display(Name = "Longest side of a kept preview, in pixels")] [Range(1, int.MaxValue)] public int PreviewSide { get; init; } = PixelExtent.Reference.Width;

    internal static IO<QueueSettings> Read => PlugInSettings.Stored.Read.Map(static settings => settings.Queue);

    internal IO<FolderPath> Location => IO.lift(() => Folder.Match(Some: Fin.Succ, None: static () => Session.PlugIn.Bind(static plugin => FolderPath.From(plugin.SettingsDirectory))));

    internal IO<RenderQueue> Queue => Location.Bind(static folder => IO.lift(() => folder.Subfolder([s_queue]))).Map(RenderQueue.In);
}

internal closed record QueueNotice {
    internal sealed record Started(int Views, long Frames) : QueueNotice;

    internal sealed record Estimate(NodaTime.Duration Left, Instant Finish) : QueueNotice;

    internal sealed record Complete(int CompletedViews, int TotalViews, Seq<(string View, string Reason)> Skipped, Option<PushAttachment> FirstPrint) : QueueNotice {
        [Description("Views whose pictures lack an effect")]
        public Seq<(string View, string Reason)> Lacking { get; init; }
    }

    internal sealed record Stopped(long Done, long Total, Option<string> NextView) : QueueNotice {
        internal static Stopped Of(ViewRun run)
            => new(run.Jobs.Count(static job => job.Job.Saved >= job.Job.Frames), run.Jobs.Count,
                (run.Active || run.Jobs.Find(static job => job.Job.Saved < job.Job.Frames)).Map(static job => job.Job.Frames is 1 ? job.Entry.Label
                    : Wording.Write(LocalText.Culture, "Run.Next", ("frame", job.Job.Saved + 1), ("view", job.Entry.Label))));
    }

    [Description("The files of a view cannot be written for now, and the queue waits for it")]
    internal sealed record Held(string View) : QueueNotice;

    internal sealed record Failed(Error Reason) : QueueNotice;

    public Notification.Severity Severity => Row.Severity;
    public string Tag => Row.Tag;

    public string Title(CultureInfo culture) => Wording.Write(culture, Row.Title, ("owner", Session.PlugIn.Map(static plugin => plugin.Name).IfFail(nameof(Darkroom))));

    public string Description(DateTimeZone zone, CultureInfo culture)
        => this switch {
            Started start => Wording.Write(culture, "Notice.Queue.Start", ("frames", start.Frames), ("views", start.Views)),
            Estimate estimate => Wording.Write(culture, "Run.Ready", ("span", Wording.FormatSpan(estimate.Left, culture)), ("clock", Wording.FormatClock(estimate.Finish, zone, culture))),
            Complete done => Wording.Write(culture, done.Skipped.IsEmpty && done.Lacking.IsEmpty ? "Notice.Phone.All" : "Notice.Phone.Short",
                ("done", done.CompletedViews), ("total", done.TotalViews),
                ("skipped", Wording.FormatList(done.Skipped.Map(row => Wording.Write(culture, "Notice.Queue.Omitted",
                    ("view", row.View), ("reason", row.Reason))) + done.Lacking.Map(row => Wording.Write(culture, "Notice.Queue.Lacks", ("view", row.View), ("reason", row.Reason))), culture))),
            Stopped stop => stop.NextView.Match(
                Some: next => Wording.Write(culture, "Run.StoppedToast", ("done", stop.Done), ("total", stop.Total), ("next", next)),
                None: () => Wording.Write(culture, "Run.Stopped", ("done", stop.Done), ("total", stop.Total))),
            Held held => Wording.Write(culture, "Notice.Queue.Unwritable", ("view", held.View)),
            Failed failed => failed.Reason.Message,
        };

    private (Notification.Severity Severity, string Tag, string Title) Row
        => this switch {
            Started => (Notification.Severity.Info, "racehorse", "Notice.Queue.Started"),
            Estimate => (Notification.Severity.Info, "hourglass", "Notice.Queue.Estimate"),
            Complete { Skipped.IsEmpty: true, Lacking.IsEmpty: true } => (Notification.Severity.Info, "white_check_mark", "Notice.Queue.Complete"),
            Complete { Skipped.IsEmpty: true } => (Notification.Severity.Warning, "warning", "Notice.Queue.Incomplete"),
            Complete => (Notification.Severity.Warning, "warning", "Notice.Queue.Short"),
            Stopped => (Notification.Severity.Warning, "warning", "Notice.Queue.Stopped"),
            Held => (Notification.Severity.Warning, "floppy_disk", "Notice.Queue.Held"),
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
    [property: Display(Name = "Server that reaches my phone (ntfy)")] Uri Server,
    [property: Display(Name = "Topic my phone subscribes to")] Option<string> Topic) {
    [Display(Name = "Tell my phone")] public bool Phone { get; init; } = true;
    [Display(Name = "Tell me in Rhino")] public bool Here { get; init; } = true;
    [Display(Name = "Give the server this long to answer")] public NodaTime.Duration Wait { get; init; } = NodaTime.Duration.FromSeconds(10);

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
                    from sent in settings.Topic.Filter(_ => settings.Phone && notice is QueueNotice.Complete or QueueNotice.Stopped or QueueNotice.Held or QueueNotice.Failed)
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
