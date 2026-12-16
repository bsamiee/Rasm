using Darkroom.Interface;
using NodaTime;
using NodaTime.TimeZones;
using NtfyCator;
using NtfyCator.Communications.Exceptions;
using NtfyCator.Messages;
using NtfyCator.Options;
using NtfyCator.Resources;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Runtime.Notifications;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record QueueNotice {
    internal sealed record Started(int Entries, long Frames) : QueueNotice;

    internal sealed record Estimate(QueueEstimate Reading) : QueueNotice;

    internal sealed record Complete(long Frames, NodaTime.Duration Elapsed, Seq<(string Entry, string Reason)> Skipped) : QueueNotice;

    internal sealed record Stopped(long Frames) : QueueNotice;

    internal sealed record Failed(Error Reason) : QueueNotice;

    internal sealed record RetriesExhausted(int Retries, string Reason) : QueueNotice;

    // --- [FACE]

    public NtfyPriority Priority => Row.Priority;

    public string Tag => Row.Tag;

    public string Title => LocalText.Of(Row.Title, Session.PlugIn.Map(static plugIn => plugIn.Name).IfFail(nameof(Darkroom))).Local;

    public string Description(DateTimeZone zone)
        => this switch {
            Started { Entries: var entries, Frames: var frames } => LocalText.Of("{0} frames across {1} entries", frames, entries).Local,
            Estimate { Reading: var reading } => reading.Description(zone),
            Complete { Frames: var frames, Elapsed: var elapsed, Skipped.IsEmpty: true } => LocalText.Of("{0} frames in {1:-H:mm:ss}", frames, elapsed).Local,
            Complete { Frames: var frames, Elapsed: var elapsed, Skipped: var skipped } => LocalText.Of("{0} frames in {1:-H:mm:ss}, skipped {2}", frames, elapsed,
                string.Join("; ", skipped.Map(static row => LocalText.Of("{0}: {1}", row.Entry, row.Reason).Local))).Local,
            Stopped { Frames: var frames } => LocalText.Of("{0} frames rendered", frames).Local,
            Failed { Reason: var reason } => reason.Message,
            RetriesExhausted { Retries: var retries, Reason: var reason } => LocalText.Of("Crashed after {0} restarts: {1}", retries, reason).Local,
        };

    private (NtfyPriority Priority, string Tag, string Title) Row
        => this switch {
            Started => (NtfyPriority.Default, "racehorse", "{0} render queue started"),
            Estimate => (NtfyPriority.Default, "hourglass", "{0} render queue estimate"),
            Complete { Skipped.IsEmpty: true } => (NtfyPriority.Default, "white_check_mark", "{0} render queue finished"),
            Complete => (NtfyPriority.High, "warning", "{0} render queue finished with skipped views"),
            Stopped => (NtfyPriority.High, "warning", "{0} render queue stopped"),
            Failed => (NtfyPriority.Max, "x", "{0} render queue failed"),
            RetriesExhausted => (NtfyPriority.Max, "x", "{0} render queue gave up"),
        };
}

internal sealed record NoticeSettings(Uri Server, Option<string> Topic) {
    public bool Here { get; init; } = true;
    public NodaTime.Duration Wait { get; init; } = NodaTime.Duration.FromSeconds(10);

    public static NoticeSettings Default { get; } = new(new Uri(Defaults.ServerUri), None);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class NoticeSender {
    private static readonly HttpClient s_client = new();

    // --- [DELIVERY]

    public static IO<Unit> Notify(NoticeSettings settings, QueueNotice notice, Option<(string Caption, IO<Unit> Run)> action = default)
        => (from description in IO.lift(() => notice.Description(BclDateTimeZone.FromTimeZoneInfo(DarkroomPlugIn.Clock.LocalTimeZone)))
            from logged in IO.lift(() => Session.Logger.Iter(logger => Noticed(logger, notice.Title, description)))
            from shown in when(settings.Here, Posted(notice, description, action)).As()
            from sent in settings.Topic.Traverse(topic => Sent(settings, topic, notice, description)).As()
            select unit)
            | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)));

    private static IO<Unit> Posted(QueueNotice notice, string description, Option<(string Caption, IO<Unit> Run)> action)
        => (from posted in new Notice.Posted(raised => ignore((
                (raised.Title, raised.Message, raised.SeverityLevel) = (notice.Title, description, notice.Priority switch {
                    NtfyPriority.Max => Notification.Severity.Serious,
                    NtfyPriority.High => Notification.Severity.Warning,
                    _ => Notification.Severity.Info,
                }),
                action.Iter(held => (raised.ConfirmButtonTitle, raised.ButtonClicked) = (held.Caption, clicked => ignore(
                    Conversions.Present(clicked is ButtonType.Confirm, held.Run).Map(static run => Session.StartAsync(run)))))))) { Reveals = Some(DarkroomPanel.Definition) }.Show().Scoped()
            from active in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
            from told in active.Traverse(doc => iff(
                DarkroomPanel.Definition.Host.Visible(isSelectedTab: true),
                DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Tell(new Toast(description) { Action = action })),
                new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()), description).Show().Map(static _ => unit)).As()).As()
            select unit).OnMainThread;

    private static IO<Unit> Sent(NoticeSettings settings, string topic, QueueNotice notice, string description)
        => (from absolute in IO.lift(Fault.Unless(settings.Server.IsAbsoluteUri, DarkroomReason.Address, settings.Server))
            from sent in IO.liftAsync(environment => NotificatorFactory.CreateNotificator(s_client, new NtfyCatorOptions { Uri = settings.Server.AbsoluteUri })
                .NotifyTopic(topic)
                .WithTitle(notice.Title)
                .WithBody(description)
                .WithPriority(notice.Priority)
                .WithTag(notice.Tag)
                .SendAsync(environment.Token)
                .ToUnit())
            select unit)
            .Timeout(settings.Wait.ToTimeSpan())
            | @catch(static error => error.HasException<NtfyException>(), error => IO.fail<Unit>(error.Exception
                .Bind(static thrown => Optional((thrown as NtfyException)?.StatusCode))
                .Match(
                    Some: status => (Error)Fault.Of(DarkroomReason.Refused, (settings.Server, status), inner: error),
                    None: () => Fault.Of(DarkroomReason.Request, settings.Server, inner: error))));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Information, Message = "{Title}: {Description}")]
    private static partial void Noticed(ILogger logger, string title, string description);
}
