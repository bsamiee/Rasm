using System.Net.Http;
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

    internal sealed record Complete(long Frames, NodaTime.Duration Elapsed) : QueueNotice;

    internal sealed record Stopped(long Frames) : QueueNotice;

    internal sealed record Failed(Error Reason) : QueueNotice;

    internal sealed record RetriesExhausted(int Retries) : QueueNotice;

    // --- [FACE]

    public NtfyPriority Priority => Row.Priority;

    public string Tag => Row.Tag;

    public string Title => LocalText.Of(Row.Title, Session.PlugIn.Map(static plugIn => plugIn.Name).IfFail(nameof(Darkroom))).Local;

    public string Description(DateTimeZone zone)
        => this switch {
            Started { Entries: var entries, Frames: var frames } => LocalText.Of("{0} frames across {1} entries", frames, entries).Local,
            Estimate { Reading: var reading } => reading.Description(zone),
            Complete { Frames: var frames, Elapsed: var elapsed } => LocalText.Of("{0} frames in {1:-H:mm:ss}", frames, elapsed).Local,
            Stopped { Frames: var frames } => LocalText.Of("{0} frames rendered", frames).Local,
            Failed { Reason: var reason } => reason.Message,
            RetriesExhausted { Retries: var retries } => LocalText.Of("Crashed after {0} restarts", retries).Local,
        };

    private (NtfyPriority Priority, string Tag, string Title) Row
        => this switch {
            Started => (NtfyPriority.Default, "racehorse", "{0} render queue started"),
            Estimate => (NtfyPriority.Default, "hourglass", "{0} render queue estimate"),
            Complete => (NtfyPriority.Default, "white_check_mark", "{0} render queue finished"),
            Stopped => (NtfyPriority.High, "warning", "{0} render queue stopped"),
            Failed => (NtfyPriority.Max, "x", "{0} render queue failed"),
            RetriesExhausted => (NtfyPriority.Max, "x", "{0} render queue gave up"),
        };
}

internal sealed record NoticeSettings(Uri Server, Option<string> Topic) {
    public bool Here { get; init; } = true;

    public static NoticeSettings Default { get; } = new(new Uri(Defaults.ServerUri), None);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class NoticeSender {
    private static readonly HttpClient s_client = new();
    private static readonly TimeSpan s_wait = TimeSpan.FromSeconds(10);

    // --- [DELIVERY]

    public static IO<Unit> Notify(NoticeSettings settings, QueueNotice notice, Option<(string Caption, IO<Unit> Run)> action = default)
        => (from description in IO.lift(() => notice.Description(BclDateTimeZone.FromTimeZoneInfo(DarkroomPlugIn.Clock.LocalTimeZone)))
            from logged in IO.lift(() => Session.Logger.Iter(logger => Noticed(logger, notice.Title, description)))
            from shown in when(settings.Here, Posted(notice, description, action)).As()
            from sent in settings.Topic.Traverse(topic => Sent(settings.Server, topic, notice, description)).As()
            select unit)
            | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)));

    private static IO<Unit> Posted(QueueNotice notice, string description, Option<(string Caption, IO<Unit> Run)> action)
        => (from posted in new Notice.Posted(raised => Written(raised, notice, description, action)) { Reveals = Some(DarkroomPanel.Interface.Panel) }.Show().Scoped()
            from active in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
            from told in active.Traverse(doc => iff(
                DarkroomPanel.Interface.Panel.Host.Visible(selected: true),
                DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Tell(new Toast(description) { Action = action })),
                new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()), description).Show().Map(static _ => unit)).As()).As()
            select unit).OnMainThread;

    private static Unit Written(Notification raised, QueueNotice notice, string description, Option<(string Caption, IO<Unit> Run)> action)
        => ignore((raised.Title, raised.Message, raised.SeverityLevel) = (notice.Title, description, notice.Priority switch {
            NtfyPriority.Max => Notification.Severity.Serious,
            NtfyPriority.High => Notification.Severity.Warning,
            _ => Notification.Severity.Info,
        }))
            .Return(action.Iter(held => (raised.ConfirmButtonTitle, raised.ButtonClicked) = (held.Caption, clicked => ignore(
                Conversions.Present(clicked.ButtonClicked is ButtonType.Confirm, held.Run).Map(static run => Session.StartAsync(run))))));

    private static IO<Unit> Sent(Uri server, string topic, QueueNotice notice, string description)
        => (from absolute in IO.lift(Fault.Unless(server.IsAbsoluteUri, DarkroomReason.Address, server))
            from sent in IO.liftAsync(environment => NotificatorFactory.CreateNotificator(s_client, new NtfyCatorOptions { Uri = server.AbsoluteUri })
                .NotifyTopic(topic)
                .WithTitle(notice.Title)
                .WithBody(description)
                .WithPriority(notice.Priority)
                .WithTag(notice.Tag)
                .SendAsync(environment.Token)
                .ToUnit())
            select unit)
            .Timeout(s_wait)
            | @catch(static error => error.HasException<NtfyException>(), error => IO.fail<Unit>(error.Exception
                .Bind(static thrown => Optional((thrown as NtfyException)?.StatusCode))
                .Match(
                    Some: status => (Error)Fault.Of(DarkroomReason.Refused, (server, status), inner: error),
                    None: () => Fault.Of(DarkroomReason.Request, server, inner: error))));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Information, Message = "{Title}: {Description}")]
    private static partial void Noticed(ILogger logger, string title, string description);
}
